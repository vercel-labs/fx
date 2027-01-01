//! The exec of one remote command (V6, V7), the reattach after a quiet close (V8), the stop
//! on a stop signal (V10), and the session extension while a command streams (V12). The run thread
//! reads the stream. A watch thread keeps the timers, the stop's kill steps, and the extension,
//! and it never allocates from the run's arena.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const api = @import("api.zig");
const credentials = @import("credentials.zig");
const reply = @import("reply.zig");
const sandbox = @import("sandbox.zig");
const attempt = @import("attempt.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const error_words = @import("../../shared/error_words.zig");
const stream = @import("stream.zig");
const test_server = @import("test_server.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;

/// The wrapper of V6, run by bash as `bash -c W fx STAMP C cmd`. It applies the local
/// deletions, stamps the start, makes the folder, and runs the command.
/// The wrapper's own refusal (V6, L6). A 125 that comes with this line means the command never ran.
const cwd_refused_line = "fx: did not run: the sandbox could not prepare the cwd";

pub const wrapper = "for f in .git/fx-delete-*; do [ -f \"$f\" ] || continue; { xargs -0 rm -f -- < \"$f\" && rm -f \"$f\"; } || echo \"fx: could not apply $f\" >&2; done; mkdir -p \"$2\" && touch \"$1\" && sleep 0.05 && cd \"$2\" || { echo '" ++ cwd_refused_line ++ "' >&2; exit 125; }; exec bash -c \"$3\"";

/// V6: the exec's timeout when the call set none (5 hours).
pub const default_timeout_ms: i64 = 18_000_000;
/// V7: the longest wait from the request being sent to its first command line.
pub const first_line_ms: i64 = 30_000;
/// V8: failed reattach attempts in a row before contact is lost (N4).
const reattach_failures_max: u8 = 3;
/// The pause before a reattach attempt that follows a failed one. V8 does not set it; it
/// paces the retries so a dead connection does not spin.
pub const reattach_pause_ms: i64 = 1_000;
/// V10: the stop budget is `grace_ms` less this margin.
const stop_margin_ms: i64 = 200;
/// V12: the extension cadence while a command streams (20 minutes).
pub const extend_every_ms: i64 = 20 * 60 * 1000;
const poll_ns: u64 = 10 * std.time.ns_per_ms;
/// The longest detail N23 carries: an HTTP status or an error in words.
const max_extend_detail_bytes: usize = 64;
/// The longest command id the runner accepts. A longer one is outside bytes (RULES H8).
const max_id_bytes: usize = 256;
/// The longest answer to `GET …/cmd/{id}?wait=true` the runner reads.
const max_wait_bytes: usize = 16 * 1024;

pub const Limits = struct {
    first_line_ms: i64 = first_line_ms,
    extend_every_ms: i64 = extend_every_ms,
    reattach_pause_ms: i64 = reattach_pause_ms,
};

pub const Pair = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    /// R: the repository root, which the body sends as `cwd` (V6).
    root: []const u8,
    /// C: the folder the command runs in. The wrapper's second argument.
    cwd: []const u8,
    /// `R/.git/fx-stamp-{run_id}`. The wrapper's first argument.
    stamp: []const u8,
    command: []const u8,
    /// The `--env` names that are set in fx's environment, with their values (V6).
    env: []const Pair,
    /// `--timeout-ms`, when the call set one. The exec's timeout is this plus the grace.
    timeout_ms: ?i64,
    /// `--grace-ms`. The stop budget is this less `stop_margin_ms` (V10).
    grace_ms: i64,
};

const Sinks = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

pub const Outcome = union(enum) {
    /// The command ran and exited with this code. The runner exits with it.
    exited: u8,
    /// The request was not sent in full, so the command did not run (V7, N21). Exit 125.
    not_sent: []const u8,
    /// A stop before the request was sent. Exit 143, and the request is never sent (V10).
    stopped_unsent,
    /// A stop after the command id. `confirmed` says the command's exit was seen after the
    /// stop, so the kill took effect (N5). Exit 143.
    stopped: bool,
    /// The command may have run and its result is unknown (V7, V8). Exit 255. The id is
    /// null when no command line came (N3), and set once one did (N4).
    unknown: ?[]const u8,
    /// The sandbox is gone while the command streams (V12, N13). Exit 255.
    gone,
    /// The sandbox answered the command request with 404 or 410 before any command line, and the run cannot
    /// resume it (V3, V6). The command did not run. Exit 125, with the failure's N1 detail.
    sandbox_refused: sandbox.Failure,
    /// The wrapper refused before the command ran: its own `fx:` line came with the 125 (L6).
    refused_by_wrapper,
};

const Chunk = struct {
    stream: []const u8,
    data: []const u8,
};

const Exit = struct {
    id: []const u8,
    code: i64,
};

const Line = union(enum) {
    output: Chunk,
    started: []const u8,
    exited: Exit,
};

/// One line of a command's stream: an output chunk, the command line that gives the id, or
/// the command line that gives the exit code. The line is outside bytes, so each field is
/// checked. An empty output chunk is allowed. The result is on `arena`.
pub fn parseLine(arena: Allocator, bytes: []const u8) reply.ParseError!Line {
    return reply.parseWiped(Line, arena, bytes, lineOf);
}

fn lineOf(scratch: Allocator, bytes: []const u8) reply.ParseError!Line {
    const object = try reply.objectOf(try reply.parseRoot(scratch, bytes));
    if (object.get("command")) |command_value| {
        const command = try reply.objectOf(command_value);
        var ignored: reply.Problem = .{};
        const id = try api.idField(scratch, command.get("id"), "command.id", max_id_bytes, &ignored);
        return switch (command.get("exitCode") orelse .null) {
            .integer => |code| .{ .exited = .{ .id = id, .code = code } },
            .null => .{ .started = id },
            else => error.BadReply,
        };
    }
    const name = switch (object.get("stream") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    const stream_name: []const u8 = if (std.mem.eql(u8, name, "stdout"))
        "stdout"
    else if (std.mem.eql(u8, name, "stderr"))
        "stderr"
    else
        return error.BadReply;
    const data = switch (object.get("data") orelse return error.BadReply) {
        .string => |text| text,
        else => return error.BadReply,
    };
    if (data.len > stream.max_log_line_bytes) return error.BadReply;
    return .{ .output = .{ .stream = stream_name, .data = data } };
}

/// The bytes of each stream that this run has written (V8 skips them on reattach).
const Written = struct {
    stdout: usize = 0,
    stderr: usize = 0,
};

const Seen = struct {
    written: Written = .{},
    code: ?i64 = null,
    /// The wrapper's refusal line came on stderr, so the command never ran (L6).
    wrapper_refused: bool = false,
};

/// The state the run thread and the watch thread share. The run thread writes the id, and
/// the watch thread reads it after the acquire load of `id_len`.
const Shared = struct {
    /// The stop flag: the runner's cancel, set by a stop signal (V10).
    stop: *std.atomic.Value(bool),
    /// Cancels the exec, reattach and send reads. The watch sets it; the run thread reads.
    stream_cancel: std.atomic.Value(bool) = .init(false),
    sent: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    id_len: std.atomic.Value(usize) = .init(0),
    id_buf: [max_id_bytes]u8 = undefined,
    /// Set once the command's exit code has been read, by any connection. The stop's kill steps
    /// end on it (V10).
    exit_seen: std.atomic.Value(bool) = .init(false),
    /// The extend calls that failed (V12). The run reports them once, after the watch ends.
    extend_failures: std.atomic.Value(usize) = .init(0),
    /// The detail of the first failed extend (N23). Only the watch thread writes it, before the join.
    extend_detail: [max_extend_detail_bytes]u8 = undefined,
    extend_detail_len: usize = 0,
    /// The record the watch marks as soon as a background extend answers 404 or 410 (V3, V12). Null for an isolated run.
    mark_dir: ?*io_mod.VerifiedDir = null,
    /// The send gate (V10). A stop closes it while the body has not begun.
    send_gate: std.atomic.Value(u8) = .init(stream.gate_open),
    base: transport.BaseUrl,
    token: credentials.Token,
    trace: credentials.Trace,
    team_id: []const u8,
    session_id: []const u8,
    stop_budget_ms: i64,
    limits: Limits,

    fn setId(self: *Shared, id: []const u8) void {
        if (id.len > max_id_bytes or self.id_len.load(.acquire) != 0) return;
        @memcpy(self.id_buf[0..id.len], id);
        self.id_len.store(id.len, .release);
    }

    fn knownId(self: *const Shared) ?[]const u8 {
        const len = self.id_len.load(.acquire);
        if (len == 0) return null;
        return self.id_buf[0..len];
    }
};

/// The stop budget for `grace_ms` (V10): the grace less the margin, and never negative.
fn stopBudget(grace_ms: i64) i64 {
    return @max(grace_ms - stop_margin_ms, 0);
}

const StopStage = enum { none, wait_id, end_after_15, end_after_9, cancelled };

/// One stop stage's timeout in ms: at most `quarter`, and at most `1 / shares` of the time
/// remaining before `deadline_ms`, so `kill 15` cannot starve `kill 9` or pass the stop budget (V10).
fn stageTimeoutMs(quarter: i64, now_ms: i64, deadline_ms: i64, shares: u8) i64 {
    return @min(@max(quarter, 0), @divFloor(@max(deadline_ms -| now_ms, 0), shares));
}

fn watchLoop(shared: *Shared, io: std.Io) error{Canceled}!void {
    const quarter = @divFloor(shared.stop_budget_ms, 4);
    var sent_at: ?i64 = null;
    var stop_deadline: ?i64 = null;
    var stage: StopStage = .none;
    var stage_deadline: i64 = 0;
    var next_extend: i64 = io_mod.addMillis(io_mod.awakeMilliTimestamp(), shared.limits.extend_every_ms);
    while (true) {
        // Read before the stop flag, so a stop that came before the run's end is seen on this pass.
        const run_over = shared.done.load(.seq_cst);
        const now = io_mod.awakeMilliTimestamp();
        if (shared.sent.load(.acquire)) {
            if (sent_at == null) sent_at = now;
            if (shared.knownId() == null and now - sent_at.? >= shared.limits.first_line_ms) {
                shared.stream_cancel.store(true, .seq_cst);
            }
        }
        if (stop_deadline == null and shared.stop.load(.seq_cst)) {
            stop_deadline = io_mod.addMillis(now, @max(shared.stop_budget_ms, 0));
            stage = .wait_id;
            stage_deadline = io_mod.addMillis(now, @max(quarter, 0));
        }
        if (stop_deadline) |deadline| {
            if (!shared.sent.load(.acquire)) {
                closeSendGate(shared);
            } else if (stage != .cancelled) {
                if (commandEnded(shared)) {
                    stage = .cancelled;
                } else if (now >= deadline) {
                    shared.stream_cancel.store(true, .seq_cst);
                    stage = .cancelled;
                } else switch (stage) {
                    .wait_id => if (shared.knownId()) |id| {
                        stage = startKillStage(shared, id, 15, quarter, now, deadline, 2, .end_after_15, &stage_deadline);
                    } else if (now >= stage_deadline) {
                        shared.stream_cancel.store(true, .seq_cst);
                        stage = .cancelled;
                    },
                    .end_after_15 => if (now >= stage_deadline) {
                        stage = startKillStage(shared, shared.knownId(), 9, quarter, now, deadline, 1, .end_after_9, &stage_deadline);
                    },
                    .end_after_9 => if (now >= stage_deadline) {
                        shared.stream_cancel.store(true, .seq_cst);
                        stage = .cancelled;
                    },
                    .none, .cancelled => {},
                }
            }
        } else if (!run_over and shared.knownId() != null and now >= next_extend) {
            extendOnWatch(shared);
            next_extend = io_mod.addMillis(io_mod.awakeMilliTimestamp(), shared.limits.extend_every_ms);
        }
        // Once the run has read its last stream, only a kill 9 still to send after kill 15 keeps the
        // watch: no id can come then, and the wait after kill 9 is for a stream to bring the exit (V10).
        if (run_over and stage != .end_after_15) return;
        // No event covers the cadence clock (V12) or the stop flag (V10), so the watch checks both every poll_ns.
        // The sleep is cancelable: a cancel of the watch task ends the loop at once.
        try io.sleep(.{ .nanoseconds = @intCast(poll_ns) }, .awake);
    }
}

fn startKillStage(shared: *Shared, id: ?[]const u8, signal: u8, quarter: i64, now: i64, deadline: i64, shares: u8, next: StopStage, stage_deadline: *i64) StopStage {
    const kill_ms = stageTimeoutMs(quarter, now, deadline, shares);
    if (kill_ms == 0) {
        shared.stream_cancel.store(true, .seq_cst);
        return .cancelled;
    }
    // Anchor before the call so slow connect and teardown share this stage's slice (V10).
    stage_deadline.* = io_mod.addMillis(now, kill_ms);
    if (id) |cmd_id| sendKill(shared, cmd_id, signal, kill_ms);
    if (io_mod.awakeMilliTimestamp() >= deadline) {
        shared.stream_cancel.store(true, .seq_cst);
        return .cancelled;
    }
    return next;
}

/// The stop waits for the command to end (V10), and only its exit code says that. A stream that
/// closes does not, and neither does a run that stops reading: after a stream closes, the run
/// reattaches and can wait on logs or the exit code with no deadline, and a reattach can fail. So the
/// kill steps go on until the exit is seen or the stop budget ends (`tests/tla/runner/RemoteRun.tla`
/// Kill, StopExitUnconfirmed).
fn commandEnded(shared: *const Shared) bool {
    return shared.exit_seen.load(.seq_cst);
}

/// A stop before the body begins closes the send gate, so the request never goes out. A body
/// that already began runs to its end, because a cut-off body may still reach the server.
fn closeSendGate(shared: *Shared) void {
    if (shared.send_gate.cmpxchgStrong(stream.gate_open, stream.gate_closed, .seq_cst, .seq_cst) == null) {
        shared.stream_cancel.store(true, .seq_cst);
    }
}

/// Waits `ms` milliseconds, or returns at once when the stop flag is set (V8, RULES D10).
fn pauseUnlessStopped(stop: *const std.atomic.Value(bool), ms: i64) void {
    const deadline = io_mod.milliTimestamp() + ms;
    while (!stop.load(.seq_cst) and io_mod.milliTimestamp() < deadline) io_mod.sleep(poll_ns);
}

/// One kill call (V10) on the watch thread, its connect included, within `total_ms`. Its own arena and
/// the page allocator, because the run's arena is not thread-safe. A failed kill is not retried here:
/// the later stop steps and the stream's end report the outcome.
fn sendKill(shared: *Shared, id: []const u8, signal: u8, total_ms: i64) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var never = std.atomic.Value(bool).init(false);
    // A kill that fails is not retried here. The stop stays unconfirmed until the command's exit is
    // seen, and the run reports that (V10).
    const status = sandbox.killCommand(
        arena.allocator(),
        &never,
        shared.base,
        shared.token,
        shared.trace,
        shared.team_id,
        shared.session_id,
        id,
        signal,
        .{ .total_ms = total_ms },
    ) catch |err| {
        debug_trace.logf("remote run", "event=kill_failed signal={d} reason={t}", .{ signal, err });
        return;
    };
    if (status < 200 or status > 299) {
        debug_trace.logf("remote run", "event=kill_refused signal={d} status={d}", .{ signal, status });
    }
}

/// One extend call (V12) on the watch thread. A failure is counted, and the run reports the count.
fn extendOnWatch(shared: *Shared) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var never = std.atomic.Value(bool).init(false);
    const status = sandbox.extendTime(arena.allocator(), &never, shared.base, shared.token, shared.trace, shared.team_id, shared.session_id) catch |err| {
        var words_buffer: [max_extend_detail_bytes]u8 = undefined;
        noteExtendFailure(shared, extendErrorWords(&words_buffer, err));
        return;
    };
    // The run thread is blocked in the stream, so it does not touch the record while this writes it (V3).
    if (status == 404 or status == 410) {
        if (shared.mark_dir) |dir| sandbox.markExpiredIn(dir, arena.allocator());
    }
    if (status < 200 or status > 299) {
        var detail: [max_extend_detail_bytes]u8 = undefined;
        const text = fmt_rt.bufPrint(&detail, "HTTP {d}", .{status}) catch return noteExtendFailure(shared, "HTTP status");
        noteExtendFailure(shared, text);
    }
}

/// A failed extend call's error in words, in `buffer`. Words longer than the
/// note's room are cut, as any detail is.
fn extendErrorWords(buffer: *[max_extend_detail_bytes]u8, err: anyerror) []const u8 {
    var words = std.Io.Writer.fixed(buffer);
    error_words.write(&words, @errorName(err)) catch {};
    return words.buffered();
}

/// Counts a failed extend and keeps the first one's detail for N23. Only the watch thread
/// calls it, and the run reads the detail only after the watch has joined.
fn noteExtendFailure(shared: *Shared, detail: []const u8) void {
    if (shared.extend_failures.load(.seq_cst) == 0) {
        const n = @min(detail.len, shared.extend_detail.len);
        @memcpy(shared.extend_detail[0..n], detail[0..n]);
        shared.extend_detail_len = n;
    }
    _ = shared.extend_failures.fetchAdd(1, .seq_cst);
}

/// N23: the sandbox time limit could not be extended. Written once per run, after the watch
/// ends, and the run continues.
pub fn writeExtendNote(stderr: *std.Io.Writer, detail: []const u8) void {
    fmt_rt.print(stderr, "fx: could not extend the sandbox time limit: {s}; the run continued\n", .{detail}) catch return;
    // No reader is left to tell when stderr fails; the run's exit code still reports the result.
    stderr.flush() catch {};
}

/// The exec with V3's recovery. A 404 or 410 before the command line did not run, so when the run's one
/// recovery is unused the session resumes and the request goes out once more. Otherwise the run is refused.
pub fn runRecovering(ctx: *sandbox.Context, session: *sandbox.Session, request: Request, sinks: Sinks, limits: Limits) Outcome {
    var outcome = run(ctx, session.state.session_id, request, sinks, limits);
    while (true) {
        const refused = switch (outcome) {
            .sandbox_refused => |failure| failure,
            else => return outcome,
        };
        switch (attempt.plan(.exec, ctx.mode, attempt.statusOutcome(refused.status), ctx.used)) {
            .resume_session => {
                ctx.used.recovered = true;
                sandbox.recover(ctx, session) catch |err| return refusedBy(ctx, err);
                outcome = run(ctx, session.state.session_id, request, sinks, limits);
            },
            else => return outcome,
        }
    }
}

fn refusedBy(ctx: *const sandbox.Context, err: anyerror) Outcome {
    if (err == error.Refused) return .{ .sandbox_refused = ctx.failure };
    return .{ .not_sent = error_words.text(ctx.alloc, err) catch "fx ran out of memory" };
}

/// Runs the exec once (V6). `ctx.cancel` is the stop flag (V10). A failed start is an unknown start,
/// and a lost stream is reattached by reading (RULES D5). `runRecovering` adds the one resend V3 allows.
fn run(ctx: *sandbox.Context, session_id: []const u8, request: Request, sinks: Sinks, limits: Limits) Outcome {
    if (ctx.cancel.load(.seq_cst)) return .stopped_unsent;
    const body = encodeBody(ctx.alloc, request) catch return .{ .not_sent = "out of memory" };
    const path = sandbox.commandPath(ctx, session_id) catch |err| return .{ .not_sent = api.pathErrorText(err) };
    var shared: Shared = .{
        .stop = ctx.cancel,
        .base = ctx.base,
        .token = ctx.token,
        .trace = ctx.trace,
        .team_id = ctx.team_id,
        .session_id = session_id,
        .stop_budget_ms = stopBudget(request.grace_ms),
        .limits = limits,
        .mark_dir = if (ctx.mode == .remote) ctx.state_dir else null,
    };
    const io = io_mod.getIo();
    var watch = io.concurrent(watchLoop, .{ &shared, io }) catch return .{ .not_sent = "a task could not start" };
    var seen: Seen = .{};
    const outcome = execOnce(ctx, path, body, &shared, sinks, &seen);
    shared.done.store(true, .seq_cst);
    watch.await(io) catch {};
    if (shared.extend_failures.load(.seq_cst) > 0) {
        writeExtendNote(sinks.stderr, shared.extend_detail[0..shared.extend_detail_len]);
    }
    return classifyRefusal(settle(ctx, &shared, outcome, seen), seen);
}

/// L6: a 125 with the wrapper's own line did not run the command. A command's own 125 stays `exited`.
fn classifyRefusal(outcome: Outcome, seen: Seen) Outcome {
    switch (outcome) {
        .exited => |code| return if (code == 125 and seen.wrapper_refused) .refused_by_wrapper else outcome,
        else => return outcome,
    }
}

/// The stop decides the result (V10): before the request, the stop is exit 143; with no id,
/// exit 255 (N3); with an id, exit 143 with N5, confirmed when the command's exit was seen.
fn settle(ctx: *sandbox.Context, shared: *Shared, outcome: Outcome, seen: Seen) Outcome {
    if (!ctx.cancel.load(.seq_cst)) return outcome;
    if (!shared.sent.load(.acquire)) {
        // A body that began and then failed did not run (V7, N21). Only a gate that never
        // began is the stop that N24 names, because then the request could not have reached it.
        if (shared.send_gate.load(.seq_cst) == stream.gate_began) return outcome;
        return .stopped_unsent;
    }
    if (shared.knownId() == null) return .{ .unknown = null };
    return .{ .stopped = seen.code != null };
}

/// The first pass: send the command and read its stream (V6), then reattach if it ended early (V8).
/// The ended stream is closed first: its buffers hold its last bytes, which can quote the token (RULES S3).
fn execOnce(ctx: *sandbox.Context, path: []const u8, body: []const u8, shared: *Shared, sinks: Sinks, seen: *Seen) Outcome {
    return sendAndRead(ctx, path, body, shared, sinks, seen) orelse reattach(ctx, shared, sinks, seen);
}

/// Sends the command and reads its stream. Null when the stream ended after the command id and
/// before its exit code, so the run reattaches.
fn sendAndRead(ctx: *sandbox.Context, path: []const u8, body: []const u8, shared: *Shared, sinks: Sinks, seen: *Seen) ?Outcome {
    var source: std.Io.Reader = .fixed(body);
    const line_stream = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "exec",
        .method = .POST,
        .path = path,
        .body = .{ .sized = .{ .len = body.len, .source = &source } },
        .limits = stream.exec_limits,
        .sent = &shared.sent,
        .send_gate = &shared.send_gate,
    }) catch |err| {
        if (!shared.sent.load(.acquire)) return .{ .not_sent = error_words.text(ctx.alloc, err) catch "fx ran out of memory" };
        return .{ .unknown = idText(ctx.alloc, shared) };
    };
    defer line_stream.close();
    if (line_stream.status == 404 or line_stream.status == 410) {
        sandbox.markGone(ctx);
        return .{ .sandbox_refused = .{ .step = "exec", .status = line_stream.status, .detail = sandbox.session_ended_detail } };
    }
    // V13 (D269): a 401 or 403 answer means the command line was not accepted, so the refusal is certain.
    if (attempt.loginRejected(line_stream.status)) {
        return .{ .sandbox_refused = .{ .step = "exec", .status = line_stream.status, .detail = sandbox.login_rejected_detail } };
    }
    if (line_stream.status != 200) return .{ .unknown = idText(ctx.alloc, shared) };
    _ = readLines(ctx.alloc, line_stream, shared, sinks, seen, .{});
    if (seen.code) |code| return exitOutcome(ctx.alloc, shared, code);
    if (shared.knownId() == null) return .{ .unknown = null };
    // A stop's kill steps go on until the exit is seen, and the reattach can still read it. Only the
    // cut at the end of the stop budget ends the reading (V10).
    if (shared.stream_cancel.load(.seq_cst)) return .{ .unknown = idText(ctx.alloc, shared) };
    return null;
}

/// The id as the outcome keeps it, copied out of the shared buffer. Out of memory leaves the
/// id out, so the run reports N3, which is the safe result.
fn idText(alloc: Allocator, shared: *const Shared) ?[]const u8 {
    const id = shared.knownId() orelse return null;
    return alloc.dupe(u8, id) catch null;
}

fn exitOutcome(alloc: Allocator, shared: *const Shared, code: i64) Outcome {
    if (code < 0 or code > 255) return .{ .unknown = idText(alloc, shared) };
    return .{ .exited = @intCast(code) };
}

/// Reads the lines of one answer (V6, V8). Output is written as it arrives, skipping the
/// bytes `skip` says were written already. Returns true when the body finished cleanly.
fn readLines(alloc: Allocator, line_stream: *stream.Stream, shared: *Shared, sinks: Sinks, seen: *Seen, skip: Written) bool {
    var remaining = skip;
    while (true) {
        const bytes = line_stream.nextLine() catch return false;
        const line = bytes orelse return true;
        switch (parseLine(alloc, line) catch return false) {
            .output => |chunk| emit(sinks, seen, &remaining, chunk),
            .started => |id| shared.setId(id),
            .exited => |exit| {
                shared.setId(exit.id);
                seen.code = exit.code;
                shared.exit_seen.store(true, .seq_cst);
            },
        }
    }
}

/// Writes one chunk and flushes it. Bytes within `remaining` were written already, so they are
/// skipped and not written again. A write that fails has no reader left, and the exit code
/// still reports the result.
fn emit(sinks: Sinks, seen: *Seen, remaining: *Written, chunk: Chunk) void {
    const is_stdout = std.mem.eql(u8, chunk.stream, "stdout");
    if (!is_stdout and std.mem.find(u8, chunk.data, cwd_refused_line) != null) seen.wrapper_refused = true;
    const skip_left: *usize = if (is_stdout) &remaining.stdout else &remaining.stderr;
    const skipped = @min(skip_left.*, chunk.data.len);
    skip_left.* -= skipped;
    const data = chunk.data[skipped..];
    if (data.len == 0) return;
    const writer = if (is_stdout) sinks.stdout else sinks.stderr;
    writer.writeAll(data) catch |err| debug_trace.logf("remote run", "event=output_dropped bytes={d} reason={t}", .{ data.len, err });
    writer.flush() catch |err| debug_trace.logf("remote run", "event=output_flush_failed reason={t}", .{err});
    if (is_stdout) seen.written.stdout += data.len else seen.written.stderr += data.len;
}

const Attempt = enum { done, gone, failed, pending };

/// Reattach (V8): read the logs, skipping what this run wrote, then wait for the exit code.
/// Attempts repeat while they connect. Three failed attempts in a row end the run as lost
/// contact (N4). A sandbox that answers 404 or 410 is gone (N13). A stop does not end the
/// attempts, because the exit they read confirms its kill: only the cut at the end of the stop
/// budget does (V10).
fn reattach(ctx: *sandbox.Context, shared: *Shared, sinks: Sinks, seen: *Seen) Outcome {
    const id = shared.knownId() orelse return .{ .unknown = null };
    var failures: u8 = 0;
    while (!shared.stream_cancel.load(.seq_cst)) {
        switch (reattachOnce(ctx, shared, sinks, seen, id)) {
            .done => return exitOutcome(ctx.alloc, shared, seen.code.?),
            .gone => return .gone,
            .pending => failures = 0,
            .failed => {
                failures += 1;
                if (failures >= reattach_failures_max) return .{ .unknown = idText(ctx.alloc, shared) };
                pauseUnlessStopped(ctx.cancel, shared.limits.reattach_pause_ms);
            },
        }
    }
    return .{ .unknown = idText(ctx.alloc, shared) };
}

/// The logs stream is closed before the wait opens, as in `execOnce`.
fn reattachOnce(ctx: *sandbox.Context, shared: *Shared, sinks: Sinks, seen: *Seen, id: []const u8) Attempt {
    return readLogs(ctx, shared, sinks, seen, id) orelse waitForExit(ctx, shared, seen, id);
}

/// Reads the logs, skipping what this run wrote. Null when they ended with no exit code, so the run waits for it.
fn readLogs(ctx: *sandbox.Context, shared: *Shared, sinks: Sinks, seen: *Seen, id: []const u8) ?Attempt {
    const logs_path = sandbox.commandIdPath(ctx.alloc, ctx.team_id, shared.session_id, id, "logs", "") catch return .failed;
    const logs = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "reattach",
        .method = .GET,
        .path = logs_path,
        .limits = stream.reattach_limits,
    }) catch return .failed;
    defer logs.close();
    if (logs.status == 404 or logs.status == 410) return .gone;
    if (logs.status != 200) return .failed;
    const logs_ended = readLines(ctx.alloc, logs, shared, sinks, seen, seen.written);
    if (!logs_ended) return .failed;
    if (seen.code != null) return .done;
    return null;
}

/// `GET …/cmd/{id}?wait=true` for the exit code (V8). It reads the answer whole, within a bound.
fn waitForExit(ctx: *sandbox.Context, shared: *Shared, seen: *Seen, id: []const u8) Attempt {
    const path = sandbox.commandIdPath(ctx.alloc, ctx.team_id, shared.session_id, id, "", "wait=true&") catch return .failed;
    const wait = stream.open(ctx.alloc, &shared.stream_cancel, ctx.base, ctx.token, ctx.trace, .{
        .step = "wait",
        .method = .GET,
        .path = path,
        .limits = stream.reattach_limits,
    }) catch return .failed;
    defer wait.close();
    if (wait.status == 404 or wait.status == 410) return .failed;
    if (wait.status != 200) return .failed;
    // An answer can quote the token the request sent, so it is read and freed wiped.
    var wiping: secret.Wiping = .init(ctx.alloc);
    var answer: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer answer.deinit();
    var chunk: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    while (true) {
        const count = wait.read(&chunk) catch return .failed;
        if (count == 0) break;
        if (answer.written().len + count > max_wait_bytes) return .failed;
        answer.writer.writeAll(chunk[0..count]) catch return .failed;
    }
    const code = exitCodeOf(ctx.alloc, answer.written()) catch return .failed;
    if (code) |value| {
        seen.code = value;
        shared.exit_seen.store(true, .seq_cst);
        return .done;
    }
    return .pending;
}

/// The `command.exitCode` of a wait answer, or null while the command runs.
fn exitCodeOf(arena: Allocator, bytes: []const u8) reply.ParseError!?i64 {
    return reply.parseWiped(?i64, arena, bytes, exitCodeIn);
}

fn exitCodeIn(scratch: Allocator, bytes: []const u8) reply.ParseError!?i64 {
    const object = try reply.objectOf(try reply.parseRoot(scratch, bytes));
    const command = try reply.objectOf(object.get("command") orelse return error.BadReply);
    return switch (command.get("exitCode") orelse .null) {
        .integer => |code| code,
        .null => null,
        else => error.BadReply,
    };
}

const Body = struct {
    command: []const u8 = "bash",
    args: []const []const u8,
    cwd: []const u8,
    env: std.json.Value,
    wait: bool = true,
    logs: bool = true,
    timeout: i64,
};

/// The exec body (V6): the wrapper with its four arguments, R as `cwd`, the set env names, and
/// `timeout` as `timeout_ms` plus the grace, or 5 hours when the call set none.
fn encodeBody(alloc: Allocator, request: Request) Allocator.Error![]u8 {
    var env: std.json.ObjectMap = .empty;
    for (request.env) |pair| {
        env.put(alloc, pair.name, .{ .string = pair.value }) catch return error.OutOfMemory;
    }
    const args = [_][]const u8{ "-c", wrapper, "fx", request.stamp, request.cwd, request.command };
    const timeout: i64 = if (request.timeout_ms) |ms| ms + request.grace_ms else default_timeout_ms;
    var out: std.Io.Writer.Allocating = .init(alloc);
    std.json.Stringify.value(Body{
        .args = &args,
        .cwd = request.root,
        .env = .{ .object = env },
        .timeout = timeout,
    }, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// One line of a command's NDJSON stream (V8), read as the bytes of the whole input.
fn fuzzStreamLine(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.alloc(u8, transport.max_response_bytes);
    const len = smith.slice(raw);
    const parsed = parseLine(arena, raw[0..len]) catch |err| return switch (err) {
        error.BadReply => {},
        error.OutOfMemory => error.OutOfMemory,
    };
    switch (parsed) {
        .output => |chunk| try testing.expect(std.mem.eql(u8, chunk.stream, "stdout") or std.mem.eql(u8, chunk.stream, "stderr")),
        .started => |id| try testing.expect(id.len > 0),
        .exited => |exit| try testing.expect(exit.id.len > 0),
    }
}

test "a command stream line parses or is refused, and a parsed line has a known stream or a non-empty id, on fuzzed bytes" {
    try testing.fuzz({}, fuzzStreamLine, .{
        .corpus = &@import("fuzz_corpus").vercel_exec_line.*,
    });
}

test "every saved input of the vercel_exec_line fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").vercel_exec_line, transport.max_response_bytes);
}

/// The wait answer (V7 to V8) read as the bytes of the whole answer: its exit code, or none while it runs.
fn fuzzWaitAnswer(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.alloc(u8, transport.max_response_bytes);
    const len = smith.slice(raw);
    const code = exitCodeOf(arena, raw[0..len]) catch |err| return switch (err) {
        error.BadReply => {},
        error.OutOfMemory => error.OutOfMemory,
    };
    const value = code orelse return;
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{{\"command\":{{\"id\":\"cmd_1\",\"exitCode\":{d}}}}}", .{value});
    const again = (try exitCodeOf(arena, out.written())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(value, again);
}

test "a wait answer parses or is refused, and a parsed exit code holds when it is written back, on fuzzed bytes" {
    try testing.fuzz({}, fuzzWaitAnswer, .{
        .corpus = &@import("fuzz_corpus").vercel_wait_answer.*,
    });
}

test "every saved input of the vercel_wait_answer fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").vercel_wait_answer, transport.max_response_bytes);
}

test "the wrapper's refusal line on stderr makes a 125 a refusal, and a command's own 125 stays its exit (L6)" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const sinks: Sinks = .{ .stdout = &out.writer, .stderr = &err.writer };
    var seen: Seen = .{};
    var remaining: Written = .{};
    emit(sinks, &seen, &remaining, .{ .stream = "stdout", .data = cwd_refused_line });
    try testing.expect(!seen.wrapper_refused);
    emit(sinks, &seen, &remaining, .{ .stream = "stderr", .data = cwd_refused_line ++ "\n" });
    try testing.expect(seen.wrapper_refused);
    try testing.expect(std.meta.activeTag(classifyRefusal(.{ .exited = 125 }, seen)) == .refused_by_wrapper);
    try testing.expect(std.meta.activeTag(classifyRefusal(.{ .exited = 1 }, seen)) == .exited);
    try testing.expect(std.meta.activeTag(classifyRefusal(.{ .exited = 125 }, .{})) == .exited);
}

test "the wrapper is pinned byte for byte (V6)" {
    try std.testing.expectEqualStrings(
        "for f in .git/fx-delete-*; do [ -f \"$f\" ] || continue; { xargs -0 rm -f -- < \"$f\" && rm -f \"$f\"; } || echo \"fx: could not apply $f\" >&2; done; mkdir -p \"$2\" && touch \"$1\" && sleep 0.05 && cd \"$2\" || { echo 'fx: did not run: the sandbox could not prepare the cwd' >&2; exit 125; }; exec bash -c \"$3\"",
        wrapper,
    );
}

const testing = std.testing;
const test_token = "vca_exec_fake";
const test_name = "fx-test";

fn baseFor(buffer: []u8, port: u16) !transport.BaseUrl {
    const origin = try std.mem.print(buffer, "http://127.0.0.1:{d}", .{port});
    return transport.resolveBaseUrl(origin);
}

fn execContext(arena: Allocator, cancel: *std.atomic.Value(bool), base: transport.BaseUrl, capture: *credentials.CaptureTrace, state_dir: *io_mod.VerifiedDir) sandbox.Context {
    return .{
        .alloc = arena,
        .cancel = cancel,
        .base = base,
        .token = .{ .value = test_token },
        .trace = capture.trace(),
        .team_id = "team_1",
        .project_id = "prj_1",
        .name = test_name,
        .repo_root = "/w/repo",
        .state_dir = state_dir,
    };
}

fn testRequest(env: []const Pair) Request {
    return .{
        .root = "/w/repo",
        .cwd = "/w/repo/app",
        .stamp = "/w/repo/.git/fx-stamp-run1",
        .command = "echo hi",
        .env = env,
        .timeout_ms = null,
        .grace_ms = 30_000,
    };
}

const test_limits: Limits = .{ .first_line_ms = 200, .extend_every_ms = 60 * 60 * 1000, .reattach_pause_ms = 1 };

test "the exec request carries the wrapper, the stamp, the folder, R, only the set env names, and the timeout (V6)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var server: test_server.Server = .{ .replies = &.{.{ .body = "{\"command\":{\"id\":\"cmd_1\",\"exitCode\":0}}\n" }}, .keep_body = true };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const env = [_]Pair{.{ .name = "FX_SET", .value = "yes" }};
    var request = testRequest(&env);
    request.timeout_ms = 5_000;
    request.grace_ms = 1_000;
    const outcome = run(&ctx, "sess_1", request, sinks, test_limits);
    try testing.expectEqual(@as(u8, 0), outcome.exited);
    server.close();
    try testing.expect(std.mem.find(u8, server.head(0), "POST /v2/sandboxes/sessions/sess_1/cmd?teamId=team_1 HTTP/1.1") != null);
    const body = server.kept[0..server.kept_len];
    try testing.expect(std.mem.find(u8, body, "\"command\":\"bash\"") != null);
    try testing.expect(std.mem.find(u8, body, "\"cwd\":\"/w/repo\"") != null);
    try testing.expect(std.mem.find(u8, body, "\"/w/repo/.git/fx-stamp-run1\",\"/w/repo/app\",\"echo hi\"") != null);
    try testing.expect(std.mem.find(u8, body, "\"env\":{\"FX_SET\":\"yes\"}") != null);
    try testing.expect(std.mem.find(u8, body, "\"wait\":true,\"logs\":true,\"timeout\":6000") != null);
    try testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "the exec timeout is 5 hours when the call sets none (V6)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const body = try encodeBody(arena_state.allocator(), testRequest(&.{}));
    try testing.expect(std.mem.find(u8, body, "\"timeout\":18000000") != null);
}

test "command output reaches its own sink as it arrives, and the exit code is the result (V6)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const lines =
        "{\"command\":{\"id\":\"cmd_2\",\"exitCode\":null}}\n" ++
        "{\"stream\":\"stdout\",\"data\":\"hi\\n\"}\n" ++
        "{\"stream\":\"stderr\",\"data\":\"err\\n\"}\n" ++
        "{\"stream\":\"stdout\",\"data\":\"\"}\n" ++
        "{\"command\":{\"id\":\"cmd_2\",\"exitCode\":7}}\n";
    var server: test_server.Server = .{ .replies = &.{.{ .mode = .lines_then_close, .body = lines }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expectEqual(@as(u8, 7), outcome.exited);
    try testing.expectEqualStrings("hi\n", out_stdout.written());
    try testing.expectEqualStrings("err\n", out_stderr.written());
}

test "a request that never gets a command line within the limit is cut, and sent once, as result unknown (V7)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var server: test_server.Server = .{ .replies = &.{.{ .mode = .hold }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expectEqual(@as(?[]const u8, null), outcome.unknown);
    try testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a stream that ends before any command line is result unknown with no id (V7, N3)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var server: test_server.Server = .{ .replies = &.{.{ .mode = .lines_then_close, .body = "" }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expectEqual(@as(?[]const u8, null), outcome.unknown);
}

test "a quiet close after the command id reattaches: logs skip the bytes already written, then the exit code is read (V8, AC-11)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const started = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":null}}\n{\"stream\":\"stdout\",\"data\":\"a\"}\n";
    const logs = "{\"stream\":\"stdout\",\"data\":\"a\"}\n{\"stream\":\"stdout\",\"data\":\"b\"}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_close, .body = started },
        .{ .mode = .lines_then_close, .body = logs },
        .{ .body = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":0}}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expectEqual(@as(u8, 0), outcome.exited);
    try testing.expectEqualStrings("ab", out_stdout.written());
    server.close();
    try testing.expectEqual(@as(usize, 3), server.servedCount());
    try testing.expect(std.mem.find(u8, server.head(1), "GET /v2/sandboxes/sessions/sess_1/cmd/cmd_11/logs?teamId=team_1 HTTP/1.1") != null);
    try testing.expect(std.mem.find(u8, server.head(2), "GET /v2/sandboxes/sessions/sess_1/cmd/cmd_11?wait=true&teamId=team_1 HTTP/1.1") != null);
}

test "a command line whose id is . or .. is refused, so the id is never put in a path (V6, V8)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.BadReply, parseLine(arena, "{\"command\":{\"id\":\".\",\"exitCode\":null}}"));
    try testing.expectError(error.BadReply, parseLine(arena, "{\"command\":{\"id\":\"..\",\"exitCode\":0}}"));
    try testing.expectEqualStrings("...", (try parseLine(arena, "{\"command\":{\"id\":\"...\",\"exitCode\":null}}")).started);
}

test "a stream that gives a command id of . or .. ends as result unknown with no id, and sends no reattach or kill (V8, N3)" {
    for ([_][]const u8{ ".", ".." }) |bad| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
        defer state_dir.close();

        const started = try arena.print("{{\"command\":{{\"id\":\"{s}\",\"exitCode\":null}}}}\n", .{bad});
        const broken: test_server.Reply = .{ .status = "500 Internal Server Error", .body = "{}" };
        var server: test_server.Server = .{ .replies = &.{ .{ .mode = .lines_then_close, .body = started }, broken, broken, broken } };
        try server.listen();
        try server.start();
        defer server.close();
        var buffer: [64]u8 = undefined;
        const base = try baseFor(&buffer, server.port());
        var cancel = std.atomic.Value(bool).init(false);
        var capture: credentials.CaptureTrace = .{};
        var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
        var out_stdout: std.Io.Writer.Allocating = .init(arena);
        var out_stderr: std.Io.Writer.Allocating = .init(arena);
        const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

        const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
        try testing.expectEqual(@as(?[]const u8, null), outcome.unknown);
        server.close();
        try testing.expectEqual(@as(usize, 1), server.servedCount());
    }
}

test "a session id of . or .. is not sent: the run says why and makes no request (V6)" {
    for ([_][]const u8{ ".", ".." }) |bad| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
        defer state_dir.close();

        var server: test_server.Server = .{ .replies = &.{.{ .body = "{\"command\":{\"id\":\"cmd_1\",\"exitCode\":0}}\n" }} };
        try server.listen();
        try server.start();
        defer server.close();
        var buffer: [64]u8 = undefined;
        const base = try baseFor(&buffer, server.port());
        var cancel = std.atomic.Value(bool).init(false);
        var capture: credentials.CaptureTrace = .{};
        var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
        var out_stdout: std.Io.Writer.Allocating = .init(arena);
        var out_stderr: std.Io.Writer.Allocating = .init(arena);
        const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

        const outcome = run(&ctx, bad, testRequest(&.{}), sinks, test_limits);
        try testing.expectEqualStrings(api.unsafe_segment_detail, outcome.not_sent);
        server.close();
        try testing.expectEqual(@as(usize, 0), server.servedCount());
    }
}

test "three failed reattach attempts in a row are lost contact, with the id (N4)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const started = "{\"command\":{\"id\":\"cmd_9\",\"exitCode\":null}}\n";
    const broken: test_server.Reply = .{ .status = "500 Internal Server Error", .body = "{}" };
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_close, .body = started },
        broken,
        broken,
        broken,
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expectEqualStrings("cmd_9", outcome.unknown.?);
    server.close();
    try testing.expectEqual(@as(usize, 4), server.servedCount());
}

test "V13: an exec answered 401 or 403 before its command line is refused with N11, sent once, and not recovered (V13, V7)" {
    try execLoginRejected("401 Unauthorized", 401);
    try execLoginRejected("403 Forbidden", 403);
}

fn execLoginRejected(status_line: []const u8, status: u16) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();
    var session: sandbox.Session = .{
        .state = .{ .name = "fx-test", .session_id = "sess_1", .expires_at_ms = 9_000_000_000_000, .vcpus = 4, .vcpus_requested = null },
        .generation = .kept,
        .size_note = .none,
    };

    var server: test_server.Server = .{ .replies = &.{
        .{ .status = status_line, .body = "{\"error\":{\"code\":\"forbidden\",\"message\":\"Not authorized\"}}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = runRecovering(&ctx, &session, testRequest(&.{}), sinks, test_limits);
    switch (outcome) {
        .sandbox_refused => |failure| try testing.expectEqual(status, failure.status),
        else => return error.TestExpectedSandboxRefused,
    }
    server.close();
    try testing.expectEqual(@as(usize, 1), server.servedCount());
}

test "a request that is not sent in full did not run: not_sent, never a second request (V7)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, 1);
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    try testing.expect(std.meta.activeTag(outcome) == .not_sent);
    // Its detail, which the run's note and the model read, is in words.
    try error_words.expectNoErrorName(outcome.not_sent);
}

test "a stop before the request is sent exits 143 and sends nothing (V10)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var server: test_server.Server = .{ .replies = &.{.{ .mode = .hold }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(true);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    try testing.expect(std.meta.activeTag(run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits)) == .stopped_unsent);
    server.close();
    try testing.expectEqual(@as(usize, 0), server.servedCount());
}

test "a stop after the command id sends one kill at 15, then one at 9, and ends 143 unconfirmed (V10)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var cancel = std.atomic.Value(bool).init(false);
    const started = "{\"command\":{\"id\":\"cmd_7\",\"exitCode\":null}}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_hold, .body = started, .cancel = &cancel },
        .{ .body = "{}" },
        .{ .body = "{}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    var request = testRequest(&.{});
    request.grace_ms = 1_000;
    try testing.expect(std.meta.activeTag(run(&ctx, "sess_1", request, sinks, test_limits)) == .stopped);
    server.close();
    try testing.expectEqual(@as(usize, 3), server.servedCount());
    try testing.expect(std.mem.find(u8, server.head(1), "POST /v2/sandboxes/sessions/sess_1/cmd/cmd_7/kill?teamId=team_1 HTTP/1.1") != null);
    try testing.expect(std.mem.find(u8, server.head(2), "POST /v2/sandboxes/sessions/sess_1/cmd/cmd_7/kill?teamId=team_1 HTTP/1.1") != null);
}

/// One run on its own thread, so a test can wait for the server while the run streams (V12).
const RunJob = struct {
    ctx: *sandbox.Context,
    sinks: Sinks,
    limits: Limits,
    grace_ms: i64 = 30_000,
    outcome: ?Outcome = null,
    /// Set once the run has returned.
    ended: std.Io.Event = .unset,

    fn go(job: *RunJob) void {
        var request = testRequest(&.{});
        request.grace_ms = job.grace_ms;
        job.outcome = run(job.ctx, "sess_1", request, job.sinks, job.limits);
        job.ended.set(io_mod.getIo());
    }

    /// True when the run returns within `ms`, so a test can fail a run that hangs instead of hanging.
    fn endsWithin(job: *RunJob, ms: i64) bool {
        const deadline = io_mod.milliTimestamp() + ms;
        while (!job.ended.isSet()) {
            const left = deadline - io_mod.milliTimestamp();
            if (left <= 0) return false;
            // A timeout here can also be a spurious wake, so the loop checks the event and the clock again.
            job.ended.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
        }
        return true;
    }
};

const Stall = enum { logs, wait };

/// The exec stream ends after the id, so the run reattaches. The stop comes while the run waits on a reply
/// that never comes: the next line of the logs, or the head of the wait answer. The stop must send kill 15,
/// then kill 9, cut the read, and end the run within the grace (V8, V10, RULES D6).
fn expectStopEndsStalledReattach(stall: Stall) !void {
    const started = "{\"command\":{\"id\":\"cmd_7\",\"exitCode\":null}}\n";
    const kill_line = "POST /v2/sandboxes/sessions/sess_1/cmd/cmd_7/kill?teamId=team_1 HTTP/1.1";
    const grace_ms: i64 = 1_000;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var cancel = std.atomic.Value(bool).init(false);
    const stalled_logs = [_]test_server.Reply{
        .{ .mode = .lines_then_close, .body = started },
        .{ .mode = .lines_then_hold, .body = "", .cancel = &cancel },
        .{ .body = "{}" },
        .{ .body = "{}" },
    };
    const stalled_wait = [_]test_server.Reply{
        .{ .mode = .lines_then_close, .body = started },
        .{ .mode = .lines_then_close, .body = "" },
        .{ .mode = .cancel_then_hold, .cancel = &cancel },
        .{ .body = "{}" },
        .{ .body = "{}" },
    };
    const replies: []const test_server.Reply = switch (stall) {
        .logs => &stalled_logs,
        .wait => &stalled_wait,
    };
    var server: test_server.Server = .{ .replies = replies, .keep_body = true };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

    var job: RunJob = .{ .ctx = &ctx, .sinks = sinks, .limits = test_limits, .grace_ms = grace_ms };
    // The run is a task this helper owns and awaits (RULES D7).
    var running = try testing.io.concurrent(RunJob.go, .{&job});
    const in_time = job.endsWithin(grace_ms);
    // Closing the server drops the held reply, so a run that missed the grace still ends.
    server.close();
    running.await(testing.io);

    try testing.expectEqual(true, in_time);
    try testing.expectEqualDeep(@as(?Outcome, .{ .stopped = false }), job.outcome);
    try testing.expectEqual(replies.len, server.servedCount());
    try testing.expect(std.mem.find(u8, server.head(replies.len - 2), kill_line) != null);
    try testing.expect(std.mem.find(u8, server.head(replies.len - 1), kill_line) != null);
    try testing.expect(std.mem.find(u8, server.kept[0..server.kept_len], "\"signal\":9") != null);
}

test "a stop while the reattach reads stalled logs sends kill 15, then 9, cuts the read, and ends within the grace (V8, V10, RULES D6)" {
    try expectStopEndsStalledReattach(.logs);
}

test "a stop while the reattach waits on a stalled exit code sends kill 15, then 9, cuts the wait, and ends within the grace (V8, V10, RULES D6)" {
    try expectStopEndsStalledReattach(.wait);
}

/// The id line of an exec stream that `quietCloseAfterStop` ends.
const quiet_close_id_line = "{\"command\":{\"id\":\"cmd_7\",\"exitCode\":null}}\n";

/// The exec stream sends the id, then the stop comes and the stream ends quietly at once, before the
/// watch can have sent a kill, as a close in the watch's poll gap does. The server's second reply
/// answers every request after the exec: the reattach's and the kills. Runs one exec with a 1 s
/// grace, a 200 ms quarter, and returns its outcome once the run and its watch have ended.
fn quietCloseAfterStop(arena: Allocator, server: *test_server.Server, cancel: *std.atomic.Value(bool), state_dir: *io_mod.VerifiedDir) !Outcome {
    try server.listen();
    try server.start();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, cancel, base, &capture, state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    var request = testRequest(&.{});
    request.grace_ms = 1_000;
    return run(&ctx, "sess_1", request, sinks, test_limits);
}

/// The kill requests `server` read, of the requests it kept the head of.
fn killsServed(server: *test_server.Server) usize {
    var kills: usize = 0;
    for (0..@min(server.servedCount(), test_server.max_recorded)) |index| {
        if (std.mem.find(u8, server.head(index), "POST /v2/sandboxes/sessions/sess_1/cmd/cmd_7/kill?teamId=team_1 HTTP/1.1") != null) kills += 1;
    }
    return kills;
}

test "a stop whose exec stream closes before the exit reattaches, and the exit the reattach reads confirms the stop (V8, V10)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var cancel = std.atomic.Value(bool).init(false);
    var server: test_server.Server = .{
        .replies = &.{
            .{ .mode = .lines_then_close, .body = quiet_close_id_line, .cancel = &cancel },
            // The reattach's logs give the exit of the killed command. A kill gets the same answer.
            .{ .body = "{\"command\":{\"id\":\"cmd_7\",\"exitCode\":143}}\n" },
        },
    };
    defer server.close();
    const outcome = try quietCloseAfterStop(arena, &server, &cancel, &state_dir);
    try testing.expectEqualDeep(Outcome{ .stopped = true }, outcome);
}

test "a stop whose reattach loses contact still sends kill 9 after kill 15, within the grace (V8, V10, N4)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var cancel = std.atomic.Value(bool).init(false);
    var server: test_server.Server = .{
        .replies = &.{
            .{ .mode = .lines_then_close, .body = quiet_close_id_line, .cancel = &cancel },
            // Logs that hold no line of a command fail each reattach. A kill gets the same answer.
            .{ .body = "{}" },
        },
    };
    defer server.close();
    const started_at = io_mod.milliTimestamp();
    const outcome = try quietCloseAfterStop(arena, &server, &cancel, &state_dir);
    const elapsed = io_mod.milliTimestamp() - started_at;
    server.close();
    try testing.expectEqualDeep(Outcome{ .stopped = false }, outcome);
    try testing.expectEqual(@as(usize, 2), killsServed(&server));
    try testing.expect(elapsed < 1_000);
}

test "a kill whose connect never completes gives up within its share of the stop budget, not the 10 s connect limit (V10, V11)" {
    stream.connect_hold.begin();
    defer stream.connect_hold.end();
    var buffer: [64]u8 = undefined;
    // Nothing listens here: the hold takes every connect before it reaches the address.
    const base = try baseFor(&buffer, 9);
    var stop = std.atomic.Value(bool).init(true);
    var capture: credentials.CaptureTrace = .{};
    var shared: Shared = .{
        .stop = &stop,
        .base = base,
        .token = .{ .value = test_token },
        .trace = capture.trace(),
        .team_id = "team_1",
        .session_id = "sess_1",
        .stop_budget_ms = stopBudget(1_000),
        .limits = test_limits,
    };
    const quarter = @divFloor(shared.stop_budget_ms, 4);
    const started_at = io_mod.milliTimestamp();
    sendKill(&shared, "cmd_7", 15, quarter);
    const elapsed = io_mod.milliTimestamp() - started_at;
    if (elapsed >= quarter + 2_000) {
        std.debug.print("the kill gave up after {d} ms, past its {d} ms share and the slack\n", .{ elapsed, quarter });
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.find(u8, capture.captured(), "step kill, failed ConnectTimeout") != null);
}

test "a stop whose kills both hang cancels inside the stop budget instead of stacking four full quarters (V10, V11)" {
    stream.connect_hold.begin();
    defer stream.connect_hold.end();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, 9);
    var stop = std.atomic.Value(bool).init(true);
    var capture: credentials.CaptureTrace = .{};
    const budget_ms = stopBudget(1_000);
    var shared: Shared = .{
        .stop = &stop,
        .base = base,
        .token = .{ .value = test_token },
        .trace = capture.trace(),
        .team_id = "team_1",
        .session_id = "sess_1",
        .stop_budget_ms = budget_ms,
        .limits = test_limits,
    };
    shared.sent.store(true, .release);
    shared.setId("cmd_7");
    const io = io_mod.getIo();
    const started = io_mod.awakeMilliTimestamp();
    var watch = try io.concurrent(watchLoop, .{ &shared, io });
    pauseUnlessStopped(&shared.stream_cancel, budget_ms + 2_000);
    const elapsed = io_mod.awakeMilliTimestamp() - started;
    const cancelled = shared.stream_cancel.load(.seq_cst);
    shared.done.store(true, .seq_cst);
    watch.await(io) catch {};

    try testing.expect(cancelled);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, capture.captured(), "step kill, failed ConnectTimeout"));
    if (elapsed >= budget_ms) {
        std.debug.print("watchLoop cancelled after {d} ms, past its {d} ms stop budget\n", .{ elapsed, budget_ms });
        return error.TestUnexpectedResult;
    }
}

test "a stop with zero stop budget cancels at once without sending a kill (V10)" {
    stream.connect_hold.begin();
    defer stream.connect_hold.end();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, 9);
    var stop = std.atomic.Value(bool).init(true);
    var capture: credentials.CaptureTrace = .{};
    var shared: Shared = .{
        .stop = &stop,
        .base = base,
        .token = .{ .value = test_token },
        .trace = capture.trace(),
        .team_id = "team_1",
        .session_id = "sess_1",
        .stop_budget_ms = stopBudget(instant_stop_grace_ms),
        .limits = test_limits,
    };
    shared.sent.store(true, .release);
    shared.done.store(true, .seq_cst);
    shared.setId("cmd_7");
    try watchLoop(&shared, io_mod.getIo());
    try testing.expect(shared.stream_cancel.load(.seq_cst));
    try testing.expectEqual(@as(usize, 0), capture.captured().len);
}

test "stageTimeoutMs clamps slow and overrun kills to the cumulative stop budget without starving kill 9 (V10)" {
    const budget = stopBudget(5_000);
    const quarter = @divFloor(budget, 4);
    try testing.expectEqual(@as(i64, 1_200), stageTimeoutMs(quarter, 0, budget, 2));
    // A kill 15 that overruns to 1,300 ms leaves 3,500 ms; kill 9 still gets a full quarter and ends at 2,500 ms.
    try testing.expectEqual(@as(i64, 1_200), stageTimeoutMs(quarter, 1_300, budget, 1));
    // A kill 15 that overruns to 4,000 ms clamps kill 9 to the remaining 800 ms instead of 1,200 ms.
    try testing.expectEqual(@as(i64, 800), stageTimeoutMs(quarter, 4_000, budget, 1));
    // At or past the deadline, no stage gets a positive timeout.
    try testing.expectEqual(@as(i64, 0), stageTimeoutMs(quarter, 4_800, budget, 1));
    try testing.expectEqual(@as(i64, 0), stageTimeoutMs(quarter, 4_900, budget, 1));
    // When less than two quarters remain before kill 15 (e.g. slow body send), kill 15 splits 50/50 with kill 9.
    try testing.expectEqual(@as(i64, 400), stageTimeoutMs(quarter, 4_000, budget, 2));
    try testing.expectEqual(@as(i64, 400), stageTimeoutMs(quarter, 4_400, budget, 1));
    try testing.expectEqual(@as(i64, 0), stageTimeoutMs(quarter, 4_799, budget, 2));
    // Extreme i64 values never overflow.
    const huge_budget = stopBudget(std.math.maxInt(i64));
    const huge_quarter = @divFloor(huge_budget, 4);
    const huge_deadline = io_mod.addMillis(1_000, huge_budget);
    try testing.expectEqual(std.math.maxInt(i64), huge_deadline);
    try testing.expectEqual(huge_quarter, stageTimeoutMs(huge_quarter, 1_000, huge_deadline, 2));
    try testing.expectEqual(@as(i64, 0), stageTimeoutMs(quarter, std.math.maxInt(i64), std.math.minInt(i64), 2));
}

test "laws: stageTimeoutMs stays within quarter, share, and cumulative deadline across random budgets (V10)" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    for (0..20_000) |iter| {
        const grace_ms: i64 = switch (iter % 5) {
            0 => random.intRangeAtMost(i64, 0, 210),
            1 => random.intRangeAtMost(i64, 211, 1_000),
            2 => random.intRangeAtMost(i64, 1_001, 60_000),
            3 => std.math.maxInt(i64) - random.intRangeAtMost(i64, 0, 10_000),
            else => random.intRangeAtMost(i64, 0, 1_000_000),
        };
        const budget = stopBudget(grace_ms);
        const quarter = @divFloor(budget, 4);
        const started: i64 = random.intRangeAtMost(i64, 0, 1_000_000_000);
        const deadline = io_mod.addMillis(started, budget);
        const shares: u8 = if (random.boolean()) 2 else 1;
        const offset: i64 = if (budget == 0)
            random.intRangeAtMost(i64, 0, 1_000)
        else
            random.intRangeAtMost(i64, 0, @min(budget, 2_000_000) + 1_000);
        const now = io_mod.addMillis(started, offset);
        const timeout = stageTimeoutMs(quarter, now, deadline, shares);
        const remaining: i128 = if (deadline > now) @as(i128, deadline) - @as(i128, now) else 0;
        try testing.expect(timeout >= 0);
        try testing.expect(timeout <= quarter);
        try testing.expect(@as(i128, timeout) * shares <= remaining);
        try testing.expect(io_mod.addMillis(now, timeout) <= @max(deadline, now));
        if (now >= deadline) try testing.expectEqual(@as(i64, 0), timeout);
        const later = io_mod.addMillis(now, random.intRangeAtMost(i64, 0, 10_000));
        try testing.expect(stageTimeoutMs(quarter, later, deadline, shares) <= timeout);
        // If kill 15 finishes within its budget (with no overrun), kill 9 gets at least as much time.
        const k15 = stageTimeoutMs(quarter, now, deadline, 2);
        const after_k15 = io_mod.addMillis(now, k15);
        const k9 = stageTimeoutMs(quarter, after_k15, deadline, 1);
        try testing.expect(k9 >= k15);
        try testing.expect(io_mod.addMillis(after_k15, k9) <= @max(deadline, now));
        // When id arrives within the first quarter, kill 15 keeps a full quarter and never starves kill 9.
        if (offset <= quarter) try testing.expectEqual(quarter, k15);
        // Even with an overrun on kill 15, kill 9 never schedules past the cumulative deadline.
        const overrun = io_mod.addMillis(after_k15, random.intRangeAtMost(i64, 0, 10_000));
        try testing.expect(io_mod.addMillis(overrun, stageTimeoutMs(quarter, overrun, deadline, 1)) <= @max(deadline, overrun));
    }
}

/// A grace of 200 ms leaves a stop budget of zero (V10), so a stop in these tests takes no time.
const instant_stop_grace_ms: i64 = 200;

test "a command that streams gets its session extended on the cadence, and the default cadence is 20 minutes (V12)" {
    try testing.expectEqual(@as(i64, 20 * 60 * 1000), extend_every_ms);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const started = "{\"command\":{\"id\":\"cmd_12\",\"exitCode\":null}}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_hold, .body = started },
        .{ .body = "{}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    var limits = test_limits;
    limits.extend_every_ms = 1;

    var job: RunJob = .{ .ctx = &ctx, .sinks = sinks, .limits = limits, .grace_ms = instant_stop_grace_ms };
    const thread = try std.Thread.spawn(.{}, RunJob.go, .{&job});
    server.waitServed(3) catch |err| {
        cancel.store(true, .seq_cst);
        thread.join();
        return err;
    };
    cancel.store(true, .seq_cst);
    thread.join();
    try testing.expect(std.meta.activeTag(job.outcome.?) == .stopped);
    server.close();
    try testing.expect(std.mem.find(u8, server.head(1), "POST /v2/sandboxes/sessions/sess_1/extend-timeout?teamId=team_1 HTTP/1.1") != null);
    try testing.expectEqualStrings("", out_stderr.written());
}

test "a failed extend is one N23 line with its detail, and the run continues (V12, N23)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const started = "{\"command\":{\"id\":\"cmd_13\",\"exitCode\":null}}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_hold, .body = started },
        .{ .status = "500 Internal Server Error", .body = "{}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    var limits = test_limits;
    limits.extend_every_ms = 1;

    var job: RunJob = .{ .ctx = &ctx, .sinks = sinks, .limits = limits, .grace_ms = instant_stop_grace_ms };
    const thread = try std.Thread.spawn(.{}, RunJob.go, .{&job});
    server.waitServed(3) catch |err| {
        cancel.store(true, .seq_cst);
        thread.join();
        return err;
    };
    cancel.store(true, .seq_cst);
    thread.join();
    try testing.expectEqualStrings(
        "fx: could not extend the sandbox time limit: HTTP 500; the run continued\n",
        out_stderr.written(),
    );
}

test "an extend that fails before any answer keeps its error in words, within the note's room (V12, N23)" {
    // A port that was just closed refuses the extend's connection.
    var closed: test_server.Server = .{ .replies = &.{} };
    try closed.listen();
    const port = closed.port();
    closed.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, port);
    var stop = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var shared: Shared = .{
        .stop = &stop,
        .base = base,
        .token = .{ .value = test_token },
        .trace = capture.trace(),
        .team_id = "team_1",
        .session_id = "sess_1",
        .stop_budget_ms = 0,
        .limits = test_limits,
    };
    extendOnWatch(&shared);
    try testing.expectEqual(@as(usize, 1), shared.extend_failures.load(.seq_cst));
    const detail = shared.extend_detail[0..shared.extend_detail_len];
    try testing.expect(detail.len > 0 and detail.len <= max_extend_detail_bytes);
    try testing.expect(!std.mem.startsWith(u8, detail, "HTTP"));
    try error_words.expectNoErrorName(detail);
}

test "an extend error whose words pass the note's room is cut to fit" {
    var buffer: [max_extend_detail_bytes]u8 = undefined;
    const words = extendErrorWords(&buffer, error.ThisErrorHasAVeryLongNameWhoseWordsRunWellPastTheSixtyFourBytesANoteHolds);
    try testing.expectEqual(max_extend_detail_bytes, words.len);
    try testing.expect(std.mem.startsWith(u8, words, "this error has a very long name"));
    try testing.expectEqualStrings("the connection was refused", extendErrorWords(&buffer, error.ConnectionRefused));
}

test "a 410 on the cadence extend marks the record at once, while the stream is still open (V12, V3)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();
    try io_mod.durableReplaceVerified(arena, &state_dir, "sandbox.json", "{\"name\":\"fx-test\",\"session_id\":\"sess_1\",\"expires_at_ms\":9000000000000,\"vcpus\":4,\"vcpus_requested\":null}");

    const started = "{\"command\":{\"id\":\"cmd_14\",\"exitCode\":null}}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_hold, .body = started },
        .{ .status = "410 Gone", .body = "{}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    var limits = test_limits;
    limits.extend_every_ms = 1;

    var job: RunJob = .{ .ctx = &ctx, .sinks = sinks, .limits = limits, .grace_ms = instant_stop_grace_ms };
    const thread = try std.Thread.spawn(.{}, RunJob.go, .{&job});
    server.waitServed(2) catch |err| {
        cancel.store(true, .seq_cst);
        thread.join();
        return err;
    };
    cancel.store(true, .seq_cst);
    thread.join();
    var file = try io_mod.openExistingReadOnlyRegularFile(state_dir.dir, "sandbox.json", .no_follow);
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(arena, &file, 64 * 1024);
    try testing.expect(std.mem.find(u8, text, "\"expires_at_ms\":0") != null);
}

fn setFlagNow(flag: *std.atomic.Value(bool)) void {
    flag.store(true, .seq_cst);
}

test "the reattach wait ends at once when the stop flag is set, and waits its full time otherwise (V8, RULES D10)" {
    var stop = std.atomic.Value(bool).init(false);
    const setter = try std.Thread.spawn(.{}, setFlagNow, .{&stop});
    const started_at = io_mod.milliTimestamp();
    pauseUnlessStopped(&stop, 60_000);
    setter.join();
    try testing.expect(io_mod.milliTimestamp() - started_at < 10_000);

    var never = std.atomic.Value(bool).init(false);
    const waited_at = io_mod.milliTimestamp();
    pauseUnlessStopped(&never, 30);
    try testing.expect(io_mod.milliTimestamp() - waited_at >= 30);
}

test "a closed send gate stops the request before any byte is sent (V10)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: test_server.Server = .{ .replies = &.{.{ .body = "{}" }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var gate = std.atomic.Value(u8).init(stream.gate_closed);
    var capture: credentials.CaptureTrace = .{};
    try testing.expectError(error.Cancelled, stream.open(arena, &cancel, base, .{ .value = test_token }, capture.trace(), .{
        .step = "exec",
        .method = .POST,
        .path = "/v2/sandboxes/sessions/sess_1/cmd",
        .send_gate = &gate,
    }));
    server.close();
    try testing.expectEqual(@as(usize, 0), server.servedCount());
}

test "the stop budget is the grace less 200 ms, and never negative (V10)" {
    try testing.expectEqual(@as(i64, 29_800), stopBudget(30_000));
    try testing.expectEqual(@as(i64, 0), stopBudget(100));
}

/// Tests only: counts the stream line buffers that are alive at once. Each open stream holds one
/// `stream.max_log_line_bytes` block, and its close wipes and frees it.
const LineBufferCount = struct {
    child: Allocator,
    live: usize = 0,
    most: usize = 0,
    /// Frees of a line buffer while none was alive: a stream closed twice.
    extra_frees: usize = 0,

    fn allocator(self: *LineBufferCount) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LineBufferCount = @ptrCast(@alignCast(ctx));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        if (len == stream.max_log_line_bytes) {
            self.live += 1;
            self.most = @max(self.most, self.live);
        }
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LineBufferCount = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LineBufferCount = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LineBufferCount = @ptrCast(@alignCast(ctx));
        if (memory.len == stream.max_log_line_bytes) {
            if (self.live == 0) self.extra_frees += 1 else self.live -= 1;
        }
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "an ended stream is closed once, before the next stream of the run opens (V8, RULES D7, RULES S3)" {
    // A stream's line buffer and transfer buffer hold its last bytes, which can quote the token,
    // so a reattach must not keep the stream before it alive.
    const started = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":null}}\n{\"stream\":\"stdout\",\"data\":\"a\"}\n";
    const logs = "{\"stream\":\"stdout\",\"data\":\"a\"}\n{\"stream\":\"stdout\",\"data\":\"b\"}\n";
    const logs_with_exit = logs ++ "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":0}}\n";
    const wait_exit = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":0}}";
    const Case = struct { replies: []const test_server.Reply, outcome: Outcome };
    const cases = [_]Case{
        // The exec stream ends before the exit, the logs end, and the wait gives the exit.
        .{ .replies = &.{
            .{ .mode = .lines_then_close, .body = started },
            .{ .mode = .lines_then_close, .body = logs },
            .{ .body = wait_exit },
        }, .outcome = .{ .exited = 0 } },
        // A failed logs call and a failed wait, then logs that give the exit.
        .{ .replies = &.{
            .{ .mode = .lines_then_close, .body = started },
            .{ .status = "500 Internal Server Error" },
            .{ .mode = .lines_then_close, .body = logs },
            .{ .status = "500 Internal Server Error" },
            .{ .mode = .lines_then_close, .body = logs_with_exit },
        }, .outcome = .{ .exited = 0 } },
        // The exec stream gives the exit itself.
        .{ .replies = &.{
            .{ .mode = .lines_then_close, .body = started ++ "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":3}}\n" },
        }, .outcome = .{ .exited = 3 } },
        // The sandbox is gone at the exec, and then at the reattach.
        .{ .replies = &.{.{ .status = "410 Gone" }}, .outcome = .{ .sandbox_refused = .{ .step = "exec", .status = 410, .detail = sandbox.session_ended_detail } } },
        .{ .replies = &.{
            .{ .mode = .lines_then_close, .body = started },
            .{ .status = "404 Not Found" },
        }, .outcome = .gone },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
        defer state_dir.close();
        var server: test_server.Server = .{ .replies = case.replies };
        try server.listen();
        try server.start();
        defer server.close();
        var buffer: [64]u8 = undefined;
        const base = try baseFor(&buffer, server.port());
        var cancel = std.atomic.Value(bool).init(false);
        var capture: credentials.CaptureTrace = .{};
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var count: LineBufferCount = .{ .child = arena_state.allocator() };
        var ctx = execContext(count.allocator(), &cancel, base, &capture, &state_dir);
        var out_stdout: std.Io.Writer.Allocating = .init(arena_state.allocator());
        var out_stderr: std.Io.Writer.Allocating = .init(arena_state.allocator());
        const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };

        const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
        try testing.expectEqualDeep(case.outcome, outcome);
        server.close();
        try testing.expectEqual(case.replies.len, server.servedCount());
        try testing.expectEqual(@as(usize, 1), count.most);
        try testing.expectEqual(@as(usize, 0), count.live);
        try testing.expectEqual(@as(usize, 0), count.extra_frees);
    }
}

// --- Wiped reply parses (RULES S3) ------------------------------------------------
// The token below is JSON-escaped, so the reply's bytes never hold it: only the parse that
// decodes it does. These pin that the parse is wiped, in ReleaseFast, where a free does not
// overwrite a block.

const escaped_token = "\\u0066" ++ transport.test_token[1..];
const quoted_escaped = "invalid token " ++ escaped_token;

test "exec, logs and wait answers that quote the token leave no decoded copy in the arena (V6, V8, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const started = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":null,\"note\":\"" ++ quoted_escaped ++ "\"}}\n" ++
        "{\"stream\":\"stdout\",\"data\":\"a\",\"note\":\"" ++ quoted_escaped ++ "\"}\n";
    const logs = "{\"stream\":\"stdout\",\"data\":\"a\"}\n{\"stream\":\"stdout\",\"data\":\"b\",\"note\":\"" ++ quoted_escaped ++ "\"}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_close, .body = started },
        .{ .mode = .lines_then_close, .body = logs },
        .{ .body = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":0,\"note\":\"" ++ quoted_escaped ++ "\"}}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const arena = arena_state.allocator();
    var ctx = execContext(arena, &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    const exited_zero = outcome == .exited and outcome.exited == 0;
    const kept_output = std.mem.eql(u8, "ab", out_stdout.written());
    arena_state.deinit();

    try testing.expect(exited_zero);
    try testing.expect(kept_output);
    try scan.expectWiped();
}

/// Tests only: `child` with every in-place growth refused, so each growth copies and gives its
/// old block back, as a run arena does once its node is full. Over an arena with room, the last
/// block grows in place and gives nothing back.
const MovingGrowth = struct {
    child: Allocator,

    fn allocator(self: *MovingGrowth) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MovingGrowth = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *MovingGrowth = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "a wait answer that quotes the token plain leaves no copy in the arena (V8, RULES S3)" {
    // Only the wait answer quotes the token, and it is read whole, not through the line buffer.
    // The filler after the token makes the answer's buffer grow after it holds the token, and
    // `MovingGrowth` makes each growth give a block back, so those blocks must be wiped too.
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const quoted_plain = "invalid token " ++ transport.test_token;
    const filler: [10_000]u8 = @splat('x');
    const started = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":null}}\n{\"stream\":\"stdout\",\"data\":\"a\"}\n";
    const logs = "{\"stream\":\"stdout\",\"data\":\"a\"}\n{\"stream\":\"stdout\",\"data\":\"b\"}\n";
    var server: test_server.Server = .{ .replies = &.{
        .{ .mode = .lines_then_close, .body = started },
        .{ .mode = .lines_then_close, .body = logs },
        .{ .body = "{\"command\":{\"id\":\"cmd_11\",\"exitCode\":0,\"note\":\"" ++ quoted_plain ++ "\",\"detail\":\"" ++ filler[0..] ++ "\"}}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const base = try baseFor(&buffer, server.port());
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const arena = arena_state.allocator();
    var moving: MovingGrowth = .{ .child = arena };
    var ctx = execContext(moving.allocator(), &cancel, base, &capture, &state_dir);
    var out_stdout: std.Io.Writer.Allocating = .init(arena);
    var out_stderr: std.Io.Writer.Allocating = .init(arena);
    const sinks: Sinks = .{ .stdout = &out_stdout.writer, .stderr = &out_stderr.writer };
    const outcome = run(&ctx, "sess_1", testRequest(&.{}), sinks, test_limits);
    const exited_zero = outcome == .exited and outcome.exited == 0;
    const kept_output = std.mem.eql(u8, "ab", out_stdout.written());
    arena_state.deinit();

    try testing.expect(exited_zero);
    try testing.expect(kept_output);
    try scan.expectWiped();
}

test "a command line refused for its exit code leaves no copy of its id in the arena (V8, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    inline for (.{ transport.test_token, escaped_token }) |token| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
        var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
        const line = parseLine(arena_state.allocator(), "{\"command\":{\"id\":\"invalid token " ++ token ++ "\",\"exitCode\":\"0\"}}");
        const refused = if (line) |_| false else |err| err == error.BadReply;
        arena_state.deinit();

        try scan.expectWiped();
        try testing.expect(refused);
    }
}

test "every field a command line or a wait answer gives stays readable after its parse is wiped (RULES S3)" {
    // Each value is JSON-escaped, so the parse decodes it into its own memory: a result that
    // still pointed there would read as wiped bytes.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output = try parseLine(arena, "{\"stream\":\"std\\u0065rr\",\"data\":\"\\u0068i\"}");
    const started = try parseLine(arena, "{\"command\":{\"id\":\"cmd_\\u0031\",\"exitCode\":null}}");
    const exited = try parseLine(arena, "{\"command\":{\"id\":\"cmd_\\u0032\",\"exitCode\":3}}");
    const code = try exitCodeOf(arena, "{\"command\":{\"id\":\"cmd_\\u0032\",\"exitCode\":4}}");

    try testing.expectEqualStrings("stderr", output.output.stream);
    try testing.expectEqualStrings("hi", output.output.data);
    try testing.expectEqualStrings("cmd_1", started.started);
    try testing.expectEqualStrings("cmd_2", exited.exited.id);
    try testing.expectEqual(@as(i64, 3), exited.exited.code);
    try testing.expectEqual(@as(?i64, 4), code);
}
