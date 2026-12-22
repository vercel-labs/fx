//! Runs one hook process for the hooks engine: a real process with a bounded
//! read loop, a deadline, and a kill that reaches everything it started.

const std = @import("std");
const builtin = @import("builtin");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const experiments = @import("../config/experiments.zig");
const env_secrets = @import("../config/env_secrets.zig");
const testing_hook_signal = if (builtin.is_test)
    @import("../shared/testing_hook_signal.zig")
else
    struct {};
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const poll_once = @import("../shared/poll_once.zig");
const process_group = @import("../shared/process_group.zig");
const text_utils = @import("../shared/text_utils.zig");
const close_latch = @import("../shared/close_latch.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const test_markers = @import("../shared/test_markers.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");

/// Why a hook run stopped before the process exited cleanly.
const Stop = enum { none, cancelled, timed_out, too_much_output, read_failed };

/// How much input fx writes in the calling task when it cannot start one.
const inline_stdin_bytes = 16 * 1024;

/// How long the read loop waits for data before it looks at the deadline and the cancel flag.
const poll_ms = 50;
/// Room the reader keeps free for each read of hook output, in bytes.
const read_room_bytes = 256;
/// Stack buffer capacity used to mask secret values before writing trace fields.
const trace_mask_bytes: usize = 256;

/// Runs one hook process to its end: writes `request.stdin`, reads stdout and
/// stderr up to their limits, and stops the whole process group on timeout,
/// cancel, or too much output. Buffers in the result are allocated with `alloc`.
/// `base_env` is the environment the hook starts from; null means fx's own. `owner` is the runtime that starts
/// the hook, so its group is stopped with that runtime and no other.
pub fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_env: ?*const std.process.Environ.Map,
    owner: process_group.Owner,
    request: hooks.host.ProcessRequest,
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    if (builtin.target.os.tag == .wasi or builtin.single_threaded) {
        return .{ .spawn_failed = try alloc.dupe(u8, "this fx build cannot run hook processes") };
    }
    if (request.cancel) |flag| {
        if (flag.load(.acquire)) return .cancelled;
    }
    if (request.argv.len == 0) {
        return .{ .spawn_failed = try alloc.dupe(u8, "fx could not start the hook: missing command") };
    }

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
    // Strip inherited secrets before applying fx's own variables, matching `command_runner.zig`.
    _ = env_secrets.removeFrom(&env);
    // The event agent's chat and names, as every program of that agent gets
    // them, so the ones fx inherited from an outer fx are removed.
    try child_env.apply(&env, .{
        .session_id = request.session_id,
        .agent = request.agent,
        .parent_session_id = session_layout.outerChat(base_env),
        .executable = self_exe.programPath(),
    }, .{ .identity = experiments.on(.child_cooperation) });
    for (request.env) |entry| try env.put(entry.name, entry.value);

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
    if (debug_trace.isScopeEnabled("hooks")) {
        var id_buf: [trace_mask_bytes]u8 = undefined;
        debug_trace.logf("hooks", "start event={s} hook_id={s} pid={d}", .{
            request.event_name,
            text_utils.maskSecretsCutShortInto(trace_mask_bytes, &id_buf, request.hook_id),
            pid,
        });
    }

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, request.timeout_ms);
    var stop: Stop = .none;
    var read_err: ?hooks.host.ReadFailureKind = null;

    const stdin_file = child.stdin.?;
    child.stdin = null;
    var tasks: std.Io.Group = .init;
    tasks.concurrent(io, writeInput, .{ io, stdin_file, request.stdin }) catch |err| {
        if (request.stdin.len <= inline_stdin_bytes) {
            stop = writeInputBounded(io, stdin_file, request.stdin, request.cancel, deadline);
            if (stop == .read_failed) read_err = .io_error;
        } else {
            stdin_file.close(io);
            const protection = io.swapCancelProtection(.blocked);
            var argv_buf: [trace_mask_bytes]u8 = undefined;
            const masked_argv0 = text_utils.maskSecretsCutShortInto(trace_mask_bytes, &argv_buf, request.argv[0]);
            process_group.killAndReap(&child, slot, masked_argv0);
            process_group.closePipes(io, &child);
            _ = io.swapCancelProtection(protection);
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

    var exit_term: ?std.process.Child.Term = null;
    var reaped = false;
    var check_exit = false;
    var next_exit_poll_ms = std.Io.Clock.awake.now(io).toMilliseconds() + poll_ms;

    if (stop == .none) {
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
            // Poll whether the leader exited on each timeout tick or poll interval so a background
            // descendant that inherited stdout/stderr without redirecting cannot hold the pipes open
            // until the deadline. Once the leader exits, its process group is killed and the loop
            // keeps draining `multi_reader` to EOF so buffered output is preserved.
            if (!reaped and (check_exit or now >= next_exit_poll_ms)) {
                check_exit = false;
                next_exit_poll_ms = now + poll_ms;
                if (process_group.reapIfExitedKillingGroup(&child, slot)) |maybe_term| {
                    if (maybe_term) |term| {
                        exit_term = term;
                        reaped = true;
                    }
                } else |err| switch (err) {
                    error.WaitFailed => {
                        debug_trace.logf("hooks", "could not poll hook process pid={d}", .{pid});
                        reaped = true;
                        stop = .read_failed;
                        read_err = .io_error;
                        break;
                    },
                }
            }
            const wait_ms = @min(poll_ms, deadline - now);
            multi_reader.fill(read_room_bytes, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(wait_ms),
            } }) catch |err| switch (err) {
                error.Timeout => {
                    check_exit = true;
                    continue;
                },
                error.EndOfStream => break,
                error.Canceled => {
                    stop = .cancelled;
                    break;
                },
                error.ConcurrencyUnavailable => {
                    stop = .read_failed;
                    read_err = .concurrency_unavailable;
                    break;
                },
            };
            if (stdout_reader.buffered().len > request.stdout_limit or
                stderr_reader.buffered().len > request.stderr_limit)
            {
                stop = .too_much_output;
                break;
            }
        }
        if (stop == .none and read_err == null) {
            multi_reader.checkAnyError() catch |err| switch (err) {
                error.Canceled => stop = .cancelled,
                error.OutOfMemory => {
                    stop = .read_failed;
                    read_err = .out_of_memory;
                },
                error.ConcurrencyUnavailable => {
                    stop = .read_failed;
                    read_err = .concurrency_unavailable;
                },
                else => {
                    debug_trace.logf("hooks", "could not read hook output err={s}", .{@errorName(err)});
                    stop = .read_failed;
                    read_err = .io_error;
                },
            };
        }
    }

    // Both streams ended cleanly, but the hook may still run. Watch its exit under
    // the same limits. Once it exits, `reapIfExitedKillingGroup` kills the group,
    // releases `slot`, and reaps `child`.
    if (stop == .none and read_err == null and !reaped) {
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
            if (process_group.reapIfExitedKillingGroup(&child, slot)) |maybe_term| {
                if (maybe_term) |term| {
                    exit_term = term;
                    reaped = true;
                    break;
                }
            } else |err| switch (err) {
                error.WaitFailed => {
                    // `reapIfExitedKillingGroup` already released the slot (and cleared `child.id`
                    // when the kernel auto-reaped the child), so do not call `killAndReap`.
                    debug_trace.logf("hooks", "could not poll hook process pid={d}", .{pid});
                    reaped = true;
                    stop = .read_failed;
                    read_err = .io_error;
                    break;
                },
            }
            const wait_ms = @min(poll_ms, deadline - now);
            io.sleep(.fromMilliseconds(wait_ms), .awake) catch {
                stop = .cancelled;
                break;
            };
        }
    }

    // Pending reads point into the reader buffers, so they must stop before the
    // buffers move and before the pipes close.
    {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        multi_reader.batch.cancel(io);
        if (!reaped) {
            var argv_buf: [trace_mask_bytes]u8 = undefined;
            const masked_argv0 = text_utils.maskSecretsCutShortInto(trace_mask_bytes, &argv_buf, request.argv[0]);
            process_group.killAndReap(&child, slot, masked_argv0);
        }
        process_group.closePipes(io, &child);
        tasks.cancel(io);
    }

    if (stop == .none and exit_term != null and exit_term.? != .exited) {
        if (request.cancel) |flag| {
            if (flag.load(.acquire)) stop = .cancelled;
        }
    }

    if (debug_trace.isScopeEnabled("hooks")) {
        const stdout_bytes = stdout_reader.buffered().len;
        const stderr_bytes = stderr_reader.buffered().len;
        if (stop != .none or (exit_term != null and exit_term.? != .exited)) {
            var id_buf: [trace_mask_bytes]u8 = undefined;
            var argv_buf: [trace_mask_bytes]u8 = undefined;
            const exit_code: i32 = if (exit_term) |t| switch (t) {
                .exited => |code| @intCast(code),
                else => -1,
            } else -1;
            const sig_num: u32 = if (exit_term) |t| switch (t) {
                .signal => |sig| @backingInt(sig),
                else => 0,
            } else 0;
            const reason: []const u8 = if (stop != .none) @tagName(stop) else "signaled";
            debug_trace.logf(
                "hooks",
                "stopped event={s} hook_id={s} argv0={s} pid={d} reason={s} exit={d} signal={d} stdout_bytes={d} stderr_bytes={d}",
                .{
                    request.event_name,
                    text_utils.maskSecretsCutShortInto(trace_mask_bytes, &id_buf, request.hook_id),
                    text_utils.maskSecretsCutShortInto(trace_mask_bytes, &argv_buf, request.argv[0]),
                    pid,
                    reason,
                    exit_code,
                    sig_num,
                    stdout_bytes,
                    stderr_bytes,
                },
            );
        }
    }

    switch (stop) {
        .timed_out => return .timed_out,
        .cancelled => return .cancelled,
        .read_failed => return .{ .read_failed = read_err orelse .io_error },
        .too_much_output => {
            const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
            return .{ .exited = .{
                .code = 0,
                .stdout = out.stdout,
                .stderr = out.stderr,
                .stdout_overflow = true,
            } };
        },
        .none => {},
    }

    const term = exit_term orelse return .{ .read_failed = .io_error };

    const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
    return switch (term) {
        .exited => |code| .{ .exited = .{ .code = code, .stdout = out.stdout, .stderr = out.stderr } },
        .signal => |sig| signaled: {
            const stdout_bytes = out.stdout.len;
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{
                .signal = @backingInt(sig),
                .stderr = out.stderr,
                .stdout_bytes = stdout_bytes,
            } };
        },
        .stopped, .unknown => signaled: {
            const stdout_bytes = out.stdout.len;
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{
                .signal = 0,
                .stderr = out.stderr,
                .stdout_bytes = stdout_bytes,
            } };
        },
    };
}

/// Writes every byte a hook asked for, then closes its stdin.
fn writeInput(io: std.Io, file: std.Io.File, stdin: []const u8) void {
    // A hook that exits without reading makes this write fail. Its exit status decides the outcome.
    file.writeStreamingAll(io, stdin) catch {};
    file.close(io);
}

/// Writes `stdin` to `stdin_file` inline without blocking past `deadline` or `cancel`.
/// Always closes `stdin_file`. A closed read end returns `.none` so the hook's exit code decides.
fn writeInputBounded(
    io: std.Io,
    stdin_file: std.Io.File,
    stdin: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    deadline: i64,
) Stop {
    if (stdin.len == 0) {
        stdin_file.close(io);
        return .none;
    }
    defer stdin_file.close(io);

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        io.checkCancel() catch return .cancelled;
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return .timed_out;
        stdin_file.writeStreamingAll(io, stdin) catch |err| return switch (err) {
            error.BrokenPipe => .none,
            error.Canceled => .cancelled,
            else => .read_failed,
        };
        return .none;
    }

    const fd = stdin_file.handle;
    if (!setNonBlocking(fd)) return .read_failed;
    var written: usize = 0;
    while (written < stdin.len) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        io.checkCancel() catch return .cancelled;
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) return .timed_out;

        const rest = stdin[written..];
        const rc = std.c.write(fd, rest.ptr, rest.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc <= 0) return .read_failed;
                written += @intCast(rc);
            },
            .INTR => {
                io.checkCancel() catch return .cancelled;
                continue;
            },
            .PIPE => return .none,
            .AGAIN => {
                const wait_ms = @min(poll_ms, deadline - now);
                var fds = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                switch (poll_once.pollOnce(&fds, wait_ms) catch return .read_failed) {
                    .timed_out => continue,
                    .interrupted => {
                        io.checkCancel() catch return .cancelled;
                        continue;
                    },
                    .ready => {
                        const revents = fds[0].revents;
                        if ((revents & std.posix.POLL.NVAL) != 0) return .read_failed;
                        if ((revents & (std.posix.POLL.ERR | std.posix.POLL.HUP)) != 0) return .none;
                    },
                }
            },
            else => |err| {
                debug_trace.logf("hooks", "could not write hook input err={s}", .{@tagName(err)});
                return .read_failed;
            },
        }
    }
    return .none;
}

/// Sets `O_NONBLOCK` on `fd`, retrying `EINTR`. Returns false when `fcntl` fails.
fn setNonBlocking(fd: std.posix.fd_t) bool {
    const current = while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return false,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, current | nonblock))) {
        .SUCCESS => return true,
        .INTR => continue,
        else => return false,
    };
}

/// The result for a hook that does not start because the registry is full. The trace gives the size of
/// the command, never its text (R3.8).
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

/// The output a finished hook left, each cut to its limit. The caller owns both slices.
const Outputs = struct { stdout: []u8, stderr: []u8 };

/// Takes the bytes the reader buffered for stdout and stderr, each cut to its limit.
/// `cutOwned` takes ownership of each raw slice and frees it on copy or failure.
fn takeOutputs(
    alloc: std.mem.Allocator,
    multi_reader: *std.Io.File.MultiReader,
    stdout_limit: usize,
    stderr_limit: usize,
) std.mem.Allocator.Error!Outputs {
    const raw_stdout = try multi_reader.toOwnedSlice(0);
    const stdout = try cutOwned(alloc, raw_stdout, stdout_limit);
    errdefer alloc.free(stdout);
    const raw_stderr = try multi_reader.toOwnedSlice(1);
    const stderr = try cutOwned(alloc, raw_stderr, stderr_limit);
    return .{ .stdout = stdout, .stderr = stderr };
}

/// Returns the first `limit` bytes of `bytes`, taking ownership of `bytes` and freeing it
/// when it must copy (including when allocation fails).
fn cutOwned(alloc: std.mem.Allocator, bytes: []u8, limit: usize) std.mem.Allocator.Error![]u8 {
    if (bytes.len <= limit) return bytes;
    defer alloc.free(bytes);
    return alloc.dupe(u8, bytes[0..limit]);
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
        .timed_out, .cancelled, .read_failed => {},
    }
}

/// How long a cancel test waits for its hook's pid line before it sets the cancel flag anyway.
const started_deadline_ms = 5000;

/// What a cancel test's canceller learns from its hook: the flag it sets, the signal it waits on, and the
/// hook's pid once a valid line arrives (null otherwise).
const StartWatch = struct {
    flag: *std.atomic.Value(bool),
    signal: *testing_hook_signal.Signal,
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
            const result = run(a, hook_io, hook_env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
        const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
        const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

test "while child_cooperation is off, a hook learns no chat, agent, outer chat, or fx path, not even inherited ones" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    experiments.forceForTest(.child_cooperation, false);
    defer experiments.forceForTest(.child_cooperation, true);
    var env = try testEnv(alloc);
    defer env.deinit();
    try env.put("FX_SESSION_ID", "outer-session");
    try env.put("FX_AGENT", "outer-agent");
    try env.put("FX_PARENT_SESSION_ID", "outer-parent");
    try env.put("FX_BIN", "/outer/fx");
    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

test "an already cancelled hook never starts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var flag = std.atomic.Value(bool).init(true);

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
    var pid_signal = try testing_hook_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 5", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const exited = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const timed_out = try run(alloc, io, &env, process_group.newOwner(), .{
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
    var pid_signal = try testing_hook_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("echo $$ > '{s}'; exec sleep 30", .{pid_signal.path});
    defer alloc.free(script);
    var flag = std.atomic.Value(bool).init(false);
    var watch: StartWatch = .{ .flag = &flag, .signal = &pid_signal };
    const canceller = try std.Thread.spawn(.{}, cancelWhenSignaled, .{&watch});
    defer canceller.join();
    const cancelled = try run(alloc, io, &env, process_group.newOwner(), .{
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
    return run(alloc, io, env, process_group.newOwner(), .{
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
    try std.testing.expect(testing_hook_signal.groupGone(try hookGroup(alloc, io, tmp.dir)));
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
    var pid_signal = try testing_hook_signal.Signal.create(alloc, dir, "pid");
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
    try std.testing.expect(testing_hook_signal.groupGone(watch.pid.?));
}

test "a hook that closes its output and exits at once keeps its exit code" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const started = io_mod.milliTimestamp();
    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

test "a background job that holds the output open is killed when the hook exits and output is preserved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const holding_started = std.Io.Clock.awake.now(io).toMilliseconds();
    const holding = try run(alloc, io, &env, process_group.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf '{\"decision\":\"block\",\"reason\":\"caught\"}'; sleep 20 & exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024 * 1024,
        .stderr_limit = 64 * 1024,
        .cancel = null,
    });
    const holding_elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - holding_started;
    defer freeResult(alloc, holding);
    try std.testing.expectEqual(@as(u8, 0), holding.exited.code);
    try std.testing.expectEqualStrings("{\"decision\":\"block\",\"reason\":\"caught\"}", holding.exited.stdout);
    try std.testing.expect(holding_elapsed < 1500);

    const started = io_mod.milliTimestamp();
    const closed = try run(alloc, io, &env, process_group.newOwner(), .{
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

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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

const test_fill_chunk_bytes = 4096;
const test_pipe_timeout_ms = 80;
const test_bound_ms = 2000;
const test_settle_ms = 3000;
const test_long_timeout_ms = 10_000;

/// Opens a POSIX pipe and writes until the kernel buffer rejects even 1 byte with `EAGAIN`.
fn openFullPipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    errdefer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    if (!setNonBlocking(fds[1])) return error.PipeFailed;
    const chunk: [test_fill_chunk_bytes]u8 = @splat('x');
    while (true) {
        const rc = std.c.write(fds[1], &chunk, chunk.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => if (rc <= 0) return error.PipeFailed,
            .INTR => continue,
            .AGAIN => break,
            else => return error.PipeFailed,
        }
    }
    // Fill any tail smaller than `PIPE_BUF` so even a 1-byte write blocks with `EAGAIN`.
    const one = [_]u8{'x'};
    while (true) {
        const rc = std.c.write(fds[1], &one, one.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => if (rc <= 0) return error.PipeFailed,
            .INTR => continue,
            .AGAIN => return fds,
            else => return error.PipeFailed,
        }
    }
}

test "a hook with empty argv fails cleanly with spawn_failed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
        .argv = &.{},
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
    try std.testing.expect(result.spawn_failed.len > 0);
}

test "a hook stopped by a signal records stdout_bytes before freeing stdout" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf hello; kill -9 $$" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);
    try std.testing.expect(result == .signaled);
    try std.testing.expectEqual(@as(u32, 9), result.signaled.signal);
    try std.testing.expectEqual(@as(usize, 5), result.signaled.stdout_bytes);
}

test "a hook loses inherited secret env vars while keeping allowed ones and fx variables" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    experiments.forceForTest(.remove_env_secrets, true);
    defer experiments.forceForTest(.remove_env_secrets, true);
    // An empty list allocates nothing, so restoring it cannot fail.
    defer env_secrets.setAllowed(&.{}) catch {};
    try env_secrets.setAllowed(&.{"ALLOWED_TOKEN"});

    var env = try testEnv(alloc);
    defer env.deinit();
    try env.put("NPM_TOKEN", "secret-npm");
    try env.put("ALLOWED_TOKEN", "kept-token");

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "printf %s \"${NPM_TOKEN-unset}/${ALLOWED_TOKEN-unset}/${AI_AGENT-unset}\"" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);
    try std.testing.expect(result == .exited);
    try std.testing.expectEqual(@as(u8, 0), result.exited.code);
    try std.testing.expectEqualStrings("unset/kept-token/fx", result.exited.stdout);
}

test "a hook that exits 0 kills a stdio-redirected grandchild in its process group" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const script = try alloc.print("sleep 20 >/dev/null 2>&1 </dev/null & echo $! > '{s}/pid'; exit 0", .{dir});
    defer alloc.free(script);

    var grandchild: ?std.posix.pid_t = null;
    var dead = false;
    defer if (!dead) {
        const target = grandchild orelse (hookGroup(alloc, io, tmp.dir) catch null);
        if (target) |child_pid| {
            // Cleanup on failure only; `testing_pid.parse` confirmed `child_pid > 1`.
            std.posix.kill(child_pid, .KILL) catch {};
        }
    };

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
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
    try std.testing.expect(result == .exited);
    try std.testing.expectEqual(@as(u8, 0), result.exited.code);

    const child_pid = try hookGroup(alloc, io, tmp.dir);
    grandchild = child_pid;
    const settle_deadline = std.Io.Clock.awake.now(io).toMilliseconds() + test_settle_ms;
    while (true) {
        if (std.posix.kill(child_pid, @fromBackingInt(@intCast(0)))) |_| {} else |err| switch (err) {
            error.ProcessNotFound => {
                dead = true;
                break;
            },
            error.PermissionDenied => {},
            else => return err,
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= settle_deadline) break;
        // A failed yield only makes this bounded check run again sooner.
        std.Thread.yield() catch {};
    }
    try std.testing.expect(dead);
}

test "a hook returns read_failed and releases its slot under ignored SIGCHLD" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    const before = process_group.listedCount();

    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.CHLD, &ignore, &previous);
    defer std.posix.sigaction(std.posix.SIG.CHLD, &previous, null);

    const result = try run(alloc, io, &env, process_group.newOwner(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = "",
        .cwd = "/tmp",
        .env = &.{},
        .timeout_ms = 5000,
        .stdout_limit = 1024,
        .stderr_limit = 1024,
        .cancel = null,
    });
    defer freeResult(alloc, result);
    try std.testing.expect(result == .read_failed);
    try std.testing.expectEqual(hooks.host.ReadFailureKind.io_error, result.read_failed);
    try std.testing.expectEqual(before, process_group.listedCount());
}

test "takeOutputs does not double-free or leak when truncation runs out of memory" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const Case = struct {
        fn runCase(fail_index: usize) !bool {
            const io = std.testing.io;
            var out_pipe: [2]std.posix.fd_t = undefined;
            if (std.c.pipe(&out_pipe) != 0) return error.PipeFailed;
            defer _ = std.c.close(out_pipe[0]);
            var out_write_open = true;
            defer if (out_write_open) {
                _ = std.c.close(out_pipe[1]);
            };

            var err_pipe: [2]std.posix.fd_t = undefined;
            if (std.c.pipe(&err_pipe) != 0) return error.PipeFailed;
            defer _ = std.c.close(err_pipe[0]);
            var err_write_open = true;
            defer if (err_write_open) {
                _ = std.c.close(err_pipe[1]);
            };

            const out_data = "stdout-payload-longer-than-limit";
            const err_data = "stderr-payload-longer-than-limit";
            try std.testing.expectEqual(@as(isize, out_data.len), std.c.write(out_pipe[1], out_data.ptr, out_data.len));
            _ = std.c.close(out_pipe[1]);
            out_write_open = false;
            try std.testing.expectEqual(@as(isize, err_data.len), std.c.write(err_pipe[1], err_data.ptr, err_data.len));
            _ = std.c.close(err_pipe[1]);
            err_write_open = false;

            const out_file: std.Io.File = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } };
            const err_file: std.Io.File = .{ .handle = err_pipe[0], .flags = .{ .nonblocking = false } };
            var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
            var multi_reader: std.Io.File.MultiReader = undefined;
            multi_reader.init(testing_allocator.no_resize, io, buffer.toStreams(), &.{ out_file, err_file });
            defer multi_reader.deinit();
            while (multi_reader.fill(read_room_bytes, .none)) |_| {} else |err| switch (err) {
                error.EndOfStream => {},
                else => return err,
            }
            try multi_reader.checkAnyError();

            var failing: testing_allocator.OneShotFailure = .{
                .child = testing_allocator.no_resize,
                .fail_index = fail_index,
            };
            const alloc = failing.allocator();
            multi_reader.gpa = alloc;
            defer multi_reader.gpa = testing_allocator.no_resize;

            if (takeOutputs(alloc, &multi_reader, 6, 6)) |out| {
                defer {
                    alloc.free(out.stdout);
                    alloc.free(out.stderr);
                }
                try std.testing.expectEqualStrings("stdout", out.stdout);
                try std.testing.expectEqualStrings("stderr", out.stderr);
                return false;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(failing.induced);
                return true;
            }
        }
    };
    var fail_index: usize = 0;
    var saw_oom = false;
    while (try Case.runCase(fail_index)) : (fail_index += 1) {
        saw_oom = true;
    }
    try std.testing.expect(saw_oom);
}

test "writeInputBounded times out on a full pipe without blocking" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const io = std.testing.io;
    const fds = try openFullPipe();
    defer _ = std.c.close(fds[0]);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    const result = writeInputBounded(io, writer, "more", null, started + test_pipe_timeout_ms);
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try std.testing.expectEqual(Stop.timed_out, result);
    try std.testing.expect(elapsed < test_bound_ms);
}

test "writeInputBounded stops when already cancelled or cancelled during poll on a full pipe" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const io = std.testing.io;

    const pre_fds = try openFullPipe();
    defer _ = std.c.close(pre_fds[0]);
    const pre_writer: std.Io.File = .{ .handle = pre_fds[1], .flags = .{ .nonblocking = true } };
    var pre_flag = std.atomic.Value(bool).init(true);
    const pre_started = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectEqual(Stop.cancelled, writeInputBounded(io, pre_writer, "more", &pre_flag, pre_started + test_long_timeout_ms));
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - pre_started < test_bound_ms);

    const live_fds = try openFullPipe();
    defer _ = std.c.close(live_fds[0]);
    var writer_owned = true;
    defer if (writer_owned) {
        _ = std.c.close(live_fds[1]);
    };
    const live_writer: std.Io.File = .{ .handle = live_fds[1], .flags = .{ .nonblocking = true } };
    var live_flag = std.atomic.Value(bool).init(false);
    var entered: std.Io.Event = .unset;
    const Writer = struct {
        fn go(task_io: std.Io, file: std.Io.File, cancel: *const std.atomic.Value(bool), ready: *std.Io.Event) Stop {
            ready.set(task_io);
            const deadline = std.Io.Clock.awake.now(task_io).toMilliseconds() + test_long_timeout_ms;
            return writeInputBounded(task_io, file, "more", cancel, deadline);
        }
    };
    const live_started = std.Io.Clock.awake.now(io).toMilliseconds();
    var future = try io.concurrent(Writer.go, .{ io, live_writer, &live_flag, &entered });
    writer_owned = false;
    entered.waitUncancelable(io);
    live_flag.store(true, .release);
    try std.testing.expectEqual(Stop.cancelled, future.await(io));
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - live_started < test_bound_ms);
}

test "writeInputBounded handles empty input and broken pipe without failing" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const io = std.testing.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;

    var empty_fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&empty_fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(empty_fds[0]);
    const empty_writer: std.Io.File = .{ .handle = empty_fds[1], .flags = .{ .nonblocking = false } };
    try std.testing.expectEqual(Stop.none, writeInputBounded(io, empty_writer, "", null, deadline));

    var broken_fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&broken_fds) != 0) return error.PipeFailed;
    _ = std.c.close(broken_fds[0]);
    const broken_writer: std.Io.File = .{ .handle = broken_fds[1], .flags = .{ .nonblocking = false } };
    try std.testing.expectEqual(Stop.none, writeInputBounded(io, broken_writer, "ignored", null, deadline));
}

test "cancelling the std.Io task stops a hook while polling its exit" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(alloc);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, dir, "pid");
    defer pid_signal.deinit(alloc);
    const script = try alloc.print("exec >/dev/null 2>&1; echo $$ > '{s}'; exec sleep 20", .{pid_signal.path});
    defer alloc.free(script);

    const Runner = struct {
        fn go(
            a: std.mem.Allocator,
            task_io: std.Io,
            base: *const std.process.Environ.Map,
            cmd: []const u8,
        ) std.mem.Allocator.Error!hooks.host.ProcessResult {
            return run(a, task_io, base, process_group.newOwner(), .{
                .argv = &.{ "/bin/sh", "-c", cmd },
                .stdin = "",
                .cwd = "/tmp",
                .env = &.{},
                .timeout_ms = test_long_timeout_ms,
                .stdout_limit = 1024,
                .stderr_limit = 1024,
                .cancel = null,
            });
        }
    };

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    var future = try io.concurrent(Runner.go, .{ alloc, io, &env, script });
    var hook_pid: ?std.posix.pid_t = null;
    var wait_err: ?anyerror = null;
    var buf: [64]u8 = undefined;
    if (pid_signal.waitLine(&buf, started_deadline_ms)) |line| {
        hook_pid = testing_pid.parse(line) catch |err| blk: {
            wait_err = err;
            break :blk null;
        };
    } else |err| {
        wait_err = err;
    }
    const result = try future.cancel(io);
    const elapsed = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    defer freeResult(alloc, result);
    if (wait_err) |err| return err;

    try std.testing.expect(result == .cancelled);
    try std.testing.expect(elapsed < test_settle_ms);
    try std.testing.expect(hook_pid != null);
    try std.testing.expect(testing_hook_signal.groupGone(hook_pid.?));
}
