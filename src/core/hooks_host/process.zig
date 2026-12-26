//! Runs one hook process for the hooks engine: a real process with a bounded
//! read loop, a deadline, and a kill that reaches everything it started.

const std = @import("std");
const builtin = @import("builtin");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const experiments = @import("../config/experiments.zig");
const test_signal = @import("test_signal.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");
const close_latch = @import("../shared/close_latch.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const test_markers = @import("../shared/test_markers.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");

/// Why the read loop stopped before both streams ended.
const Stop = enum { none, cancelled, timed_out, too_much_output };

/// How much input fx writes in the calling task when it cannot start one.
const inline_stdin_bytes = 16 * 1024;

/// How long the read loop waits for data before it looks at the deadline and the cancel flag.
const poll_ms = 50;
/// Room the reader keeps free for each read of hook output, in bytes.
const read_room_bytes = 256;

/// Runs one hook process to its end: writes `request.stdin`, reads stdout and
/// stderr up to their limits, and stops the whole process group on timeout,
/// cancel, or too much output. Buffers in the result are allocated with `alloc`.
const Clock = if (builtin.is_test) struct {
    ctx: *anyopaque,
    now_ms: *const fn (*anyopaque) i64,

    fn read(self: @This()) i64 {
        return self.now_ms(self.ctx);
    }
} else void;

const OptionalClock = if (builtin.is_test) ?Clock else void;
const default_clock: OptionalClock = if (builtin.is_test) null else {};

inline fn awakeMs(io: std.Io, clock: OptionalClock) i64 {
    if (comptime builtin.is_test) {
        if (clock) |override| return override.read();
    }
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// `base_env` is the environment the hook starts from; null means fx's own. `owner` is the runtime that starts
/// the hook, so its group is stopped with that runtime and no other.
pub fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_env: ?*const std.process.Environ.Map,
    owner: live_groups.Owner,
    request: hooks.host.ProcessRequest,
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    return runWithClock(alloc, io, base_env, owner, request, default_clock);
}

fn runWithClock(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_env: ?*const std.process.Environ.Map,
    owner: live_groups.Owner,
    request: hooks.host.ProcessRequest,
    clock: OptionalClock,
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    if (builtin.target.os.tag == .wasi or builtin.single_threaded) {
        return .{ .spawn_failed = try alloc.dupe(u8, "this fx build cannot run hook processes") };
    }
    if (request.cancel) |flag| {
        if (flag.load(.acquire)) return .cancelled;
    }
    const deadline = awakeMs(io, clock) + @as(i64, request.timeout_ms);

    // A hook that would be past the list's size does not start. The check is only a hint: the door decides below.
    if (!process_group.hasRoom()) return refuseFull(alloc, request.argv);

    var env = if (base_env) |map|
        try map.clone(alloc)
    else
        io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .spawn_failed = try alloc.dupe(u8, "fx could not read its environment") },
        };
    defer env.deinit();
    // The event agent's chat and names, as every program of that agent gets
    // them, so the ones fx inherited from an outer fx are removed.
    const tell_identity = experiments.on(.child_cooperation);
    try child_env.apply(&env, .{
        .session_id = request.session_id,
        .agent = request.agent,
        .parent_session_id = session_layout.outerChat(base_env),
        .executable = self_exe.programPath(),
    }, .{
        .identity = tell_identity,
        .agent = tell_identity or experiments.on(.walkie_talkie),
    });
    for (request.env) |entry| try env.put(entry.name, entry.value);
    if (awakeMs(io, clock) >= deadline) return .timed_out;

    // The door lists the group at once, so a signal handler or a close can
    // stop it, and from a close's save on no hook starts: not even the next
    // hook of a chain whose first one ended after the save
    // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose). fx does not
    // run a hook it could not stop.
    const spawned = process_group.spawn(io, .{
        .argv = request.argv,
        .cwd = .{ .path = request.cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .owner = owner }) catch |err| switch (err) {
        error.TooManyChildren => return refuseFull(alloc, request.argv),
        else => return .{ .spawn_failed = try alloc.print("{s}: {f}", .{ request.argv[0], error_words.of(err) }) },
    };
    var child = spawned.child;
    const slot = spawned.slot;
    const pid = child.id.?;

    const stdin_file = child.stdin.?;
    child.stdin = null;
    var tasks: std.Io.Group = .init;
    tasks.concurrent(io, writeInput, .{ io, stdin_file, request.stdin }) catch |err| {
        if (request.stdin.len <= inline_stdin_bytes) {
            writeInput(io, stdin_file, request.stdin);
        } else {
            stdin_file.close(io);
            stopGroup(pid, request.argv[0], "no task to write its input");
            process_group.release(slot);
            _ = reap(io, &child, &tasks);
            debug_trace.logf("hooks", "could not start a task to write hook input err={s}", .{@errorName(err)});
            return .{ .spawn_failed = try alloc.dupe(u8, "fx could not start a task to write the hook's input") };
        }
    };

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    var stop: Stop = .none;
    while (true) {
        if (request.cancel) |flag| {
            if (flag.load(.acquire)) {
                stop = .cancelled;
                break;
            }
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) {
            stop = .timed_out;
            break;
        }
        const wait_ms = @min(poll_ms, deadline - now);
        multi_reader.fill(read_room_bytes, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(wait_ms),
        } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            error.Canceled => {
                stop = .cancelled;
                break;
            },
            else => break,
        };
        if (stdout_reader.buffered().len > request.stdout_limit or
            stderr_reader.buffered().len > request.stderr_limit)
        {
            stop = .too_much_output;
            break;
        }
    }

    // Both streams ended, or a read failed, but the hook may still run. Watch its
    // exit under the same limits. The watch reaps the pid itself, so `reap` must
    // not wait for it again.
    var exit_term: ?std.process.Child.Term = null;
    var reaped = false;
    if (stop == .none) {
        stop = watchExit(io, pid, request.cancel, deadline, &exit_term);
        reaped = stop == .none;
    }
    if (stop != .none) {
        stopGroup(pid, request.argv[0], @tagName(stop));
    }
    // The group has ended or is about to be stopped, so the list lets go before the reap.
    process_group.release(slot);
    // Pending reads point into the reader buffers, so they must stop before the
    // buffers move and before the pipes close.
    multi_reader.batch.cancel(io);
    const term = if (reaped) finishPolled(io, &child, &tasks, exit_term) else reap(io, &child, &tasks);

    switch (stop) {
        .timed_out => return .timed_out,
        .cancelled => return .cancelled,
        .too_much_output => {
            const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
            return .{ .exited = .{
                .code = exitCodeOf(term),
                .stdout = out.stdout,
                .stderr = out.stderr,
                .stdout_overflow = true,
            } };
        },
        .none => {},
    }

    if (term == null) {
        return .{ .spawn_failed = try alloc.dupe(u8, "fx could not wait for the hook process") };
    }

    const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
    return switch (term.?) {
        .exited => |code| .{ .exited = .{ .code = code, .stdout = out.stdout, .stderr = out.stderr } },
        .signal => |sig| signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = @backingInt(sig), .stderr = out.stderr } };
        },
        .stopped, .unknown => signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = 0, .stderr = out.stderr } };
        },
    };
}

/// Writes every byte a hook asked for, then closes its stdin.
fn writeInput(io: std.Io, file: std.Io.File, stdin: []const u8) void {
    // A hook that exits without reading makes this write fail. Its exit status decides the outcome.
    file.writeStreamingAll(io, stdin) catch {};
    file.close(io);
}

/// Kills the hook's whole process group, or the process alone when the group is gone.
fn stopGroup(pid: std.posix.pid_t, argv0: []const u8, reason: []const u8) void {
    // Both kills fail only with ESRCH: the hook and its group have already exited, so there is nothing to stop.
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
    debug_trace.logf("hooks", "stopped hook process {s} pid={d}: {s}", .{ argv0, pid, reason });
}

/// The result for a hook that does not start because the registry is full. The trace gives the size of
/// the command, never its text (RULES D9).
fn refuseFull(alloc: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!hooks.host.ProcessResult {
    debug_trace.logf("hooks", "refused kind=hook process bytes={d} reason=too many live groups", .{argvBytes(argv)});
    return .{ .spawn_failed = try alloc.dupe(u8, "fx could not start the hook: too many hook processes are running") };
}

/// The bytes in a command's arguments. A trace reports this size, never the text.
pub fn argvBytes(argv: []const []const u8) usize {
    var total: usize = 0;
    for (argv) |arg| total += arg.len;
    return total;
}

/// Closes the pipes a child still holds, for a child that never reaches the readers. Each field is set
/// to null, so the reap that follows does not close it again.
fn closeChildPipes(io: std.Io, child: *std.process.Child) void {
    if (child.stdin) |file| file.close(io);
    child.stdin = null;
    if (child.stdout) |file| file.close(io);
    child.stdout = null;
    if (child.stderr) |file| file.close(io);
    child.stderr = null;
}

/// One non-blocking look at whether the hook has exited.
const Poll = union(enum) {
    running,
    exited: std.process.Child.Term,
    failed: std.posix.E,
};

/// Asks the kernel, without blocking, whether `pid` has exited. An exit reaps the
/// pid, so the caller must not wait for it again.
fn pollExit(pid: std.posix.pid_t) Poll {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const rc = std.posix.system.wait4(pid, &status, std.posix.W.NOHANG, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return .running;
                return .{ .exited = statusToTerm(@bitCast(status)) };
            },
            .INTR => continue,
            else => |err| return .{ .failed = err },
        }
    }
}

/// Reads a wait status the way the standard library's `Child.wait` does.
fn statusToTerm(status: u32) std.process.Child.Term {
    return if (std.posix.W.IFEXITED(status))
        .{ .exited = std.posix.W.EXITSTATUS(status) }
    else if (std.posix.W.IFSIGNALED(status))
        .{ .signal = std.posix.W.TERMSIG(status) }
    else if (std.posix.W.IFSTOPPED(status))
        .{ .stopped = std.posix.W.STOPSIG(status) }
    else
        .{ .unknown = status };
}

/// Watches the hook's exit after its output has ended. It checks the cancel flag
/// and the deadline every `poll_ms`. Returns `.none` once the hook has exited: the
/// poll reaped the pid, and `exit_term` holds its exit (null when the poll
/// failed). Returns `.cancelled` or `.timed_out` while the hook still runs, and
/// the caller then stops its group.
fn watchExit(
    io: std.Io,
    pid: std.posix.pid_t,
    cancel: ?*const std.atomic.Value(bool),
    deadline: i64,
    exit_term: *?std.process.Child.Term,
) Stop {
    while (true) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) return .timed_out;
        switch (pollExit(pid)) {
            .running => {},
            .exited => |term| {
                exit_term.* = term;
                return .none;
            },
            .failed => |err| {
                // The state of the pid is unknown, so no group signal is sent: after a
                // reap, the pid could belong to another process.
                debug_trace.logf("hooks", "could not poll hook process pid={d} err={s}", .{ pid, @tagName(err) });
                return .none;
            },
        }
        const wait_ms = @min(poll_ms, deadline - now);
        // Nothing signals this loop: the cancel flag is a plain atomic, and Child.wait has no timeout, so poll.
        io_mod.sleep(@as(u64, @intCast(wait_ms)) * std.time.ns_per_ms);
    }
}

/// Ends a child that `watchExit` reaped. It closes the pipes that `Child.wait`
/// would close, clears the child's id, and stops the input task. Stdin is already
/// with the input task, which closes it.
fn finishPolled(
    io: std.Io,
    child: *std.process.Child,
    tasks: *std.Io.Group,
    exit_term: ?std.process.Child.Term,
) ?std.process.Child.Term {
    if (child.stdout) |file| {
        file.close(io);
        child.stdout = null;
    }
    if (child.stderr) |file| {
        file.close(io);
        child.stderr = null;
    }
    child.id = null;
    tasks.cancel(io);
    return exit_term;
}

/// Waits for the hook without being cancelled, then stops its input task. The
/// task may be blocked writing to a pipe a background job still holds open, so
/// it is cancelled rather than awaited. `writeInput` closes the pipe either way.
fn reap(io: std.Io, child: *std.process.Child, tasks: *std.Io.Group) ?std.process.Child.Term {
    const protection = io.swapCancelProtection(.blocked);
    const term = child.wait(io) catch |err| blk: {
        debug_trace.logf("hooks", "could not wait for hook process err={s}", .{@errorName(err)});
        break :blk null;
    };
    _ = io.swapCancelProtection(protection);
    tasks.cancel(io);
    return term;
}

/// The output a finished hook left, each cut to its limit. The caller owns both slices.
const Outputs = struct { stdout: []u8, stderr: []u8 };

/// Takes the bytes the reader buffered for stdout and stderr, each cut to its limit. A failed
/// cut frees the bytes it was given, so an error leaves nothing behind.
fn takeOutputs(
    alloc: std.mem.Allocator,
    multi_reader: *std.Io.File.MultiReader,
    stdout_limit: usize,
    stderr_limit: usize,
) std.mem.Allocator.Error!Outputs {
    const raw_stdout = try multi_reader.toOwnedSlice(0);
    const stdout = cutOwned(alloc, raw_stdout, stdout_limit) catch |err| {
        alloc.free(raw_stdout);
        return err;
    };
    errdefer alloc.free(stdout);
    const raw_stderr = try multi_reader.toOwnedSlice(1);
    const stderr = cutOwned(alloc, raw_stderr, stderr_limit) catch |err| {
        alloc.free(raw_stderr);
        return err;
    };
    return .{ .stdout = stdout, .stderr = stderr };
}

/// Returns the first `limit` bytes of `bytes`, freeing `bytes` when it must copy.
fn cutOwned(alloc: std.mem.Allocator, bytes: []u8, limit: usize) std.mem.Allocator.Error![]u8 {
    if (bytes.len <= limit) return bytes;
    const short = alloc.dupe(u8, bytes[0..limit]) catch |err| {
        alloc.free(bytes);
        return err;
    };
    alloc.free(bytes);
    return short;
}

/// The exit code of a finished hook, or 0 when it did not exit.
fn exitCodeOf(term: ?std.process.Child.Term) u8 {
    const ended = term orelse return 0;
    return switch (ended) {
        .exited => |code| code,
        else => 0,
    };
}

/// An environment with only PATH, so tests do not depend on the runner's.
fn testEnv(alloc: std.mem.Allocator) std.mem.Allocator.Error!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn freeResult(alloc: std.mem.Allocator, result: hooks.host.ProcessResult) void {
    switch (result) {
        .exited => |exited| {
            alloc.free(exited.stdout);
            alloc.free(exited.stderr);
        },
        .signaled => |signaled| alloc.free(signaled.stderr),
        .spawn_failed => |text| alloc.free(text),
        .timed_out, .cancelled => {},
    }
}

/// How long a cancel test waits for its hook's pid line before it sets the cancel flag anyway.
const started_deadline_ms = 5000;

/// What a cancel test's canceller learns from its hook: the flag it sets, the signal it waits on, and the
/// hook's pid once a valid line arrives (null otherwise).
const StartWatch = struct {
    flag: *std.atomic.Value(bool),
    signal: *test_signal.Signal,
    pid: ?std.posix.pid_t = null,
};

/// Sets `watch.flag` once the hook has written its pid to `watch.signal`, which its script does before anything
/// else, and keeps that pid in `watch.pid`. It waits up to `started_deadline_ms`, so a hook that never starts
/// cannot hang the test.
fn cancelWhenSignaled(watch: *StartWatch) void {
    var buf: [64]u8 = undefined;
    const line = watch.signal.waitLine(&buf, started_deadline_ms) catch {
        // A timeout sets the flag too, so the test ends even when the hook never starts.
        watch.flag.store(true, .release);
        return;
    };
    watch.pid = parsePid(line);
    watch.flag.store(true, .release);
}

/// The pid on a hook's line, or null when it does not name one process (`testing_pid.parse`).
fn parsePid(line: []const u8) ?std.posix.pid_t {
    return testing_pid.parse(line) catch null;
}

test "a hook reads its input and both streams come back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "cat; printf err >&2; exit 3" },
        .stdin = "hello",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expectEqual(@as(u8, 3), exited.code);
    try std.testing.expectEqualStrings("hello", exited.stdout);
    try std.testing.expectEqualStrings("err", exited.stderr);
}

test "no hook process starts once a close saved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    var env = try testEnv(alloc);
    defer env.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, dir.dir, ".");
    defer alloc.free(dir_path);
    const marker = try std.Io.Dir.path.join(alloc, &.{ dir_path, "ran" });
    defer alloc.free(marker);
    const script = try alloc.print("touch '{s}'", .{marker});
    defer alloc.free(script);

    // The close saved before this hook, the second of a chain, reached its
    // start: it holds there and never runs until the latch goes.
    close_latch.close();
    const Hook = struct {
        fn start(a: std.mem.Allocator, hook_io: std.Io, hook_env: *const std.process.Environ.Map, argv: []const []const u8, done: *std.atomic.Value(bool)) void {
            const result = run(a, hook_io, hook_env, live_groups.newOwner(), .{
                .argv = argv,
                .stdin = "",
                .cwd = "/tmp",
                .env = &.{},
                .timeout_ms = 5000,
                .stdout_limit = 1024,
                .stderr_limit = 1024,
                .cancel = null,
            }) catch return;
            freeResult(a, result);
            done.store(true, .seq_cst);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    const thread = try std.Thread.spawn(.{}, Hook.start, .{ alloc, io, &env, &argv, &done });
    // A failed yield only makes this wait look again sooner.
    while (close_latch.heldForTest() == 0) std.Thread.yield() catch {};
    const ran_while_closing = test_markers.pathExists(marker);
    const returned_while_closing = done.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    try std.testing.expect(!ran_while_closing);
    try std.testing.expect(!returned_while_closing);
}

test "hook environment adds AI_AGENT and the request entries win" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf %s \"$FX_HOOK_EVENT:$AI_AGENT\"" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{.{ .name = "FX_HOOK_EVENT", .value = "PreToolUse" }},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqualStrings("PreToolUse:fx", result.exited.stdout);
}

test "a hook's outer chat comes from the environment it starts from" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const print_parent = [_][]const u8{ "/bin/sh", "-c", "printf %s \"${FX_PARENT_SESSION_ID-unset}\"" };
    const cases = [_]struct { inherited: ?[]const u8, expected: []const u8 }{
        .{ .inherited = "outer-chat-9", .expected = "outer-chat-9" },
        // A value that is not a session id names no outer chat.
        .{ .inherited = "bad/id", .expected = "unset" },
        .{ .inherited = null, .expected = "unset" },
    };
    for (cases) |case| {
        var env = try testEnv(alloc);
        defer env.deinit();
        try env.put("FX_PARENT_SESSION_ID", "stale-parent");
        if (case.inherited) |id| try env.put("FX_SESSION_ID", id);
        const result = try run(alloc, io, &env, live_groups.newOwner(), .{
            .argv = &print_parent,
            .stdin = "",
            .cwd = "/tmp",
            .env = &.{},
            .timeout_ms = 5000,
            .stdout_limit = 1024 * 1024,
            .stderr_limit = 64 * 1024,
            .cancel = null,
        });
        defer freeResult(alloc, result);
        try std.testing.expectEqualStrings(case.expected, result.exited.stdout);
    }
}

test "a hook sees the chat and the subagent its event names, never ones fx inherited" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    try env.put("FX_SESSION_ID", "outer-session");
    try env.put("FX_AGENT", "outer-agent");
    const print_ids = [_][]const u8{ "/bin/sh", "-c", "printf %s \"${FX_SESSION_ID-unset}/${FX_AGENT-unset}\"" };

    const cases = [_]struct { session_id: ?[]const u8, agent: ?[]const u8, expected: []const u8 }{
        .{ .session_id = null, .agent = null, .expected = "unset/unset" },
        .{ .session_id = "own-session", .agent = null, .expected = "own-session/unset" },
        .{ .session_id = "chat-1", .agent = "reviewer/helper", .expected = "chat-1/reviewer/helper" },
        // A subagent whose chat is not saved names no chat.
        .{ .session_id = "", .agent = "reviewer", .expected = "unset/reviewer" },
    };
    for (cases) |case| {
        const result = try run(alloc, io, &env, live_groups.newOwner(), .{
            .argv = &print_ids,
            .stdin = "",
            .cwd = "/tmp",
            .session_id = case.session_id,
            .agent = case.agent,
            .env = &.{},
            .timeout_ms = 5000,
            .stdout_limit = 1024 * 1024,
            .stderr_limit = 64 * 1024,
            .cancel = null,
        });
        defer freeResult(alloc, result);
        try std.testing.expectEqualStrings(case.expected, result.exited.stdout);
    }
}

test "while child_cooperation is off, a hook learns no chat, outer chat, or fx path, and learns FX_AGENT only while walkie_talkie is on" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const prev_child = experiments.on(.child_cooperation);
    const prev_wt = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.child_cooperation, prev_child);
    defer experiments.forceForTest(.walkie_talkie, prev_wt);
    experiments.forceForTest(.child_cooperation, false);
    experiments.forceForTest(.walkie_talkie, false);
    var env = try testEnv(alloc);
    defer env.deinit();
    try env.put("FX_SESSION_ID", "outer-session");
    try env.put("FX_AGENT", "outer-agent");
    try env.put("FX_PARENT_SESSION_ID", "outer-parent");
    try env.put("FX_BIN", "/outer/fx");
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf %s \"${FX_SESSION_ID-unset}/${FX_AGENT-unset}/${FX_PARENT_SESSION_ID-unset}/${FX_BIN-unset}\"" },
        .stdin = "",
        .cwd = "/tmp",
        .session_id = "chat-1",
        .agent = "reviewer",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);
    try std.testing.expectEqualStrings("unset/unset/unset/unset", result.exited.stdout);

    experiments.forceForTest(.walkie_talkie, true);
    const wt_result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf %s \"${FX_SESSION_ID-unset}/${FX_AGENT-unset}/${FX_PARENT_SESSION_ID-unset}/${FX_BIN-unset}\"" },
        .stdin = "",
        .cwd = "/tmp",
        .session_id = "chat-1",
        .agent = "reviewer",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, wt_result);
    try std.testing.expectEqualStrings("unset/reviewer/unset/unset", wt_result.exited.stdout);
}

test "a hook starts in the directory it is given" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/bin/pwd"},
        .stdin = "",
        .cwd = path,
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const expected = try alloc.print("{s}\n", .{path});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, result.exited.stdout);
}

test "a hook that runs too long is stopped" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 5" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 200,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
    try std.testing.expect(elapsed < 3000);
}

test "a hook whose timeout elapses before spawn returns timed_out without spawning" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    // With timeout_ms == 0, the deadline anchored at run() entry is already
    // reached at the post-env/pre-spawn check; a nonexistent executable proves
    // spawn was never attempted (otherwise run returns .spawn_failed).
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/nonexistent/fx-hook-zero-timeout"},
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 0,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
}

test "a positive timeout spent during environment setup returns timed_out without spawning" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const SteppingClock = struct {
        reads: usize = 0,

        fn nowMs(ctx: *anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const index = self.reads;
            self.reads += 1;
            // First read anchors deadline = 1000 + 50 = 1050; second read after
            // env cloning and child_env.apply crosses the deadline before spawn.
            return if (index == 0) 1000 else 1050;
        }
    };
    var stepping: SteppingClock = .{};
    const result = try runWithClock(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/nonexistent/fx-hook-post-env-timeout"},
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 50,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    }, .{ .ctx = &stepping, .now_ms = SteppingClock.nowMs });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
    try std.testing.expectEqual(@as(usize, 2), stepping.reads);
}

test "an already cancelled hook never starts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var flag = std.atomic.Value(bool).init(true);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = &flag,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
}

test "a hook is stopped when it is cancelled while running" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 5", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = &flag,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
    try std.testing.expect(elapsed < 3000);
    try std.testing.expect(watch.pid != null);
}

test "a hook that finds the list full does not start" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const marker = try alloc.print("{s}/started", .{dir});
    defer alloc.free(marker);
    const script = try alloc.print("touch '{s}'", .{marker});
    defer alloc.free(script);

    var taken: [process_group.capacity]process_group.Slot = undefined;
    const count = process_group.fillForTest(&taken);
    defer for (taken[0..count]) |slot| process_group.release(slot);

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expect(result == .spawn_failed);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, marker, .{}));
}

test "a hook run frees its group slot on success, on timeout, and on cancel" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const before = process_group.listedCount();

    const exited = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, exited);
    try std.testing.expect(exited == .exited);
    try std.testing.expectEqual(before, process_group.listedCount());

    const timed_out = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 300,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    try std.testing.expect(timed_out == .timed_out);
    try std.testing.expectEqual(before, process_group.listedCount());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 30", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();
    const cancelled = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = &flag,
    });
    try std.testing.expect(cancelled == .cancelled);
    try std.testing.expect(watch.pid != null);
    try std.testing.expectEqual(before, process_group.listedCount());
}

/// Runs a hook that writes its pid to `pid` in `dir`, closes its output, and then sleeps 5 s.
fn runOutputClosingHook(
    alloc: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    dir: []const u8,
    timeout_ms: u32,
    cancel: ?*std.atomic.Value(bool),
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    const script = try alloc.print("echo $$ > '{s}/pid'; exec >/dev/null 2>&1; exec sleep 5", .{dir});
    defer alloc.free(script);
    return run(alloc, io, env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = timeout_ms,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = cancel,
    });
}

/// The pid the hook wrote, which is also its process group id.
fn hookGroup(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.posix.pid_t {
    var file = try dir.openFile(io, "pid", .{});
    defer file.close(io);
    const bytes = try io_mod.readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    return testing_pid.parse(bytes);
}

test "a hook that closes its output is still stopped at its timeout" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const started = io_mod.milliTimestamp();
    const result = try runOutputClosingHook(alloc, io, &env, dir, 300, null);
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .timed_out);
    try std.testing.expect(elapsed < 2000);
    // The hook is one process, and reap has waited for it, so its group is empty once run returns.
    try std.testing.expect(test_signal.groupGone(try hookGroup(alloc, io, tmp.dir)));
}

test "a hook that closes its output is stopped by a cancel" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var flag = std.atomic.Value(bool).init(false);
    var pid_signal = try test_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();

    const started = io_mod.milliTimestamp();
    const result = try runOutputClosingHook(alloc, io, &env, dir, 10000, &flag);
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .cancelled);
    try std.testing.expect(elapsed < 2000);
    try std.testing.expect(watch.pid != null);
    try std.testing.expect(test_signal.groupGone(watch.pid.?));
}

test "a hook that closes its output and exits at once keeps its exit code" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exec >/dev/null 2>&1; exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, result);

    try std.testing.expect(result == .exited);
    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
    try std.testing.expect(elapsed < 2000);
}

test "too much stdout stops the hook and keeps the first bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "head -c 300000 /dev/zero" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 100000,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expect(exited.stdout_overflow);
    try std.testing.expectEqual(@as(usize, 100000), exited.stdout.len);
}

test "a hook that cannot start says why" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{"/nonexistent/fx-hook"},
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    // The program and why it did not start, in words (`error_words`).
    try std.testing.expectEqualStrings("/nonexistent/fx-hook: the file was not found", result.spawn_failed);
}

test "a hook that ignores a large input does not deadlock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const big = try alloc.alloc(u8, 200_000);
    defer alloc.free(big);
    @memset(big, 'a');

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = big,
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
}

test "a hook stopped by a signal says so" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "kill -9 $$" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u32, 9), result.signaled.signal);
}

test "a background job that holds the output open runs into the deadline" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const holding = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 & exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 300,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    defer freeResult(alloc, holding);
    try std.testing.expect(holding == .timed_out);

    const started = io_mod.milliTimestamp();
    const closed = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 >/dev/null 2>&1 & exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 2000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = io_mod.milliTimestamp() - started;
    defer freeResult(alloc, closed);
    try std.testing.expectEqual(@as(u8, 0), closed.exited.code);
    try std.testing.expect(elapsed < 1500);
}

test "too much stderr stops the hook and keeps the first bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "head -c 100000 /dev/zero >&2" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 10000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 20000,
        .cancel = null,
    });
    defer freeResult(alloc, result);

    const exited = result.exited;
    try std.testing.expect(exited.stdout_overflow);
    try std.testing.expectEqual(@as(usize, 20000), exited.stderr.len);
}

test "a background job that keeps stdin open does not hang the run" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const big = try alloc.alloc(u8, 300_000);
    defer alloc.free(big);
    @memset(big, 'a');

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    const result = try run(alloc, io, &env, live_groups.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 3 >/dev/null 2>&1 & exit 0" },
        .stdin = big,
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    defer freeResult(alloc, result);

    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
    try std.testing.expect(elapsed < 1500);
}
