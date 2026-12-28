//! Runs one hook process from start to end: a process of its own in its own
//! process group, the hook's input on stdin, bounded output, and the whole
//! group stopped when the hook's own process exits, times out, or is cancelled.

const std = @import("std");
const builtin = @import("builtin");
const hooks_lib = @import("libfx_hooks");
const net_connect = @import("../../core/shared/net_connect.zig");
const poll_once = @import("../../core/shared/poll_once.zig");
const process_group = @import("../../core/shared/process_group.zig");
const process_tree = @import("../../core/execution/process_tree.zig");

const Allocator = std.mem.Allocator;
const limits = hooks_lib.limits;

/// What one hook process is asked to do. All slices are borrowed for the call.
pub const Request = struct {
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: []const u8,
    environment: *const std.process.Environ.Map,
    input: []const u8 = "",
    timeout_seconds: u32,
    owner: process_group.Owner = 0,
};

/// How one hook process ended and what it printed. The output slices are
/// allocated in the arena passed to `runProcess`; the caller frees them by
/// freeing that arena.
pub const Finished = struct {
    exit: hooks_lib.Exit,
    output: hooks_lib.Output,
};

const empty_output: hooks_lib.Output = .{ .stdout = "" };

/// How long the loop waits on the pipes before it looks again at the hook
/// process, its deadline, and the cancel flag.
const poll_ms: i64 = 10;
/// The longest `runProcess` waits for the hook's process group to be empty
/// after the hook process itself has been collected.
const group_gone_wait_ms: i64 = 200;
/// How many bytes the loop reads from one pipe in one turn.
const read_chunk_bytes = 16 * 1024;

/// Runs one hook process to its end. A cancel before the start spawns nothing
/// and returns `.stopped`. On every path the function closes its pipes,
/// collects its process, and leaves no process of the hook's group alive.
pub fn runProcess(
    arena: Allocator,
    io: std.Io,
    request: Request,
    cancel: ?*const std.atomic.Value(bool),
) Allocator.Error!Finished {
    return runWithTimeout(arena, io, request, cancel, .fromSeconds(request.timeout_seconds));
}

fn runWithTimeout(
    arena: Allocator,
    io: std.Io,
    request: Request,
    cancel: ?*const std.atomic.Value(bool),
    timeout: std.Io.Duration,
) Allocator.Error!Finished {
    if (isCancelled(cancel)) return finished(.stopped);
    const deadline = std.Io.Clock.Timestamp.now(io, .awake)
        .addDuration(.{ .raw = timeout, .clock = .awake });
    if (!std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        return .{ .exit = .{ .timeout = request.timeout_seconds }, .output = empty_output };
    }

    const arg_count = std.math.add(usize, request.args.len, 1) catch return error.OutOfMemory;
    const argv = try arena.alloc([]const u8, arg_count);
    argv[0] = request.command;
    @memcpy(argv[1..], request.args);

    const spawned = process_group.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = request.cwd },
        .environ_map = request.environment,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .owner = request.owner }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return finished(.stopped),
        // A missing program and a script whose interpreter is missing are
        // both FileNotFound; a file without `#!`, a folder, and a file
        // without execute permission are AccessDenied or InvalidExe.
        error.FileNotFound => return startFailed(.{ .missing_program = request.command }),
        else => return startFailed(.{ .not_executable = request.command }),
    };
    var child = spawned.child;
    const slot = spawned.slot;
    const pid = child.id.?;

    var pipes = Pipes.take(&child);
    defer pipes.closeAll();
    var needs_cleanup = true;
    defer if (needs_cleanup) process_group.killAndReap(&child, slot, "hook");

    pipes.setNonblocking() catch return finished(.{ .code = 1 });
    var sigpipe: Sigpipe = .{};
    if (request.input.len > 0) {
        if (pipes.stdin) |fd| sigpipe = Sigpipe.init(fd) catch return finished(.{ .code = 1 });
    }
    defer sigpipe.deinit();
    if (request.input.len == 0) pipes.closeStdin();

    var collected: Collected = .{};
    var stdin_offset: usize = 0;
    var buffer: [read_chunk_bytes]u8 = undefined;
    const stop = while (true) {
        // The hook's own exit ends the result, also while a child holds the
        // output pipes open.
        if (!process_tree.childIsRunning(pid)) break Stop.exited;
        if (isCancelled(cancel)) break Stop.cancelled;
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if (!now.compare(.lt, deadline)) break Stop.timed_out;

        var fds: [3]std.posix.pollfd = undefined;
        var fd_count: usize = 0;
        var stdin_index: ?usize = null;
        var stdout_index: ?usize = null;
        var stderr_index: ?usize = null;
        if (pipes.stdin) |fd| {
            stdin_index = fd_count;
            fds[fd_count] = .{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 };
            fd_count += 1;
        }
        if (pipes.stdout) |fd| {
            stdout_index = fd_count;
            fds[fd_count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            fd_count += 1;
        }
        if (pipes.stderr) |fd| {
            stderr_index = fd_count;
            fds[fd_count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            fd_count += 1;
        }
        const outcome = poll_once.pollOnce(fds[0..fd_count], waitForMs(deadline, now)) catch break Stop.cancelled;
        if (outcome != .ready) continue;

        if (stdin_index) |index| {
            if (fds[index].revents & (std.posix.POLL.OUT | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                if (pipes.stdin) |fd| {
                    switch (writeSome(fd, request.input[stdin_offset..], &sigpipe)) {
                        .wrote => |written| {
                            stdin_offset += written;
                            if (stdin_offset == request.input.len) pipes.closeStdin();
                        },
                        .would_block => {},
                        .closed => pipes.closeStdin(),
                    }
                }
            }
        }
        if (stdout_index) |index| {
            if (fds[index].revents & ready_read_mask != 0) {
                if (pipes.stdout) |fd| {
                    if (try readOnce(arena, &collected, .stdout, fd, &buffer) == .eof) pipes.closeStdout();
                }
            }
        }
        if (stderr_index) |index| {
            if (fds[index].revents & ready_read_mask != 0) {
                if (pipes.stderr) |fd| {
                    if (try readOnce(arena, &collected, .stderr, fd, &buffer) == .eof) pipes.closeStderr();
                }
            }
        }
    };

    switch (stop) {
        .exited => {
            // Take what the hook left in the pipes, then stop the rest of its
            // group while the hook's pid still names the group.
            try drainAvailable(arena, &collected, &pipes, &buffer);
            const held = process_tree.childHeldUntilCollected(pid);
            if (held) process_group.stopChild(slot);
            const term = process_group.waitWithDeadline(&child, slot, deadline) catch {
                process_group.killAndReap(&child, slot, "hook");
                needs_cleanup = false;
                if (held) waitGroupGone(io, pid);
                return .{ .exit = .{ .code = 1 }, .output = collected.output() };
            };
            needs_cleanup = false;
            waitGroupGone(io, pid);
            return .{ .exit = exitFromTerm(term), .output = collected.output() };
        },
        .timed_out, .cancelled => {
            process_group.killAndReap(&child, slot, "hook");
            needs_cleanup = false;
            waitGroupGone(io, pid);
            if (stop == .timed_out) {
                return .{ .exit = .{ .timeout = request.timeout_seconds }, .output = empty_output };
            }
            return finished(.stopped);
        },
    }
}

const Stop = enum { exited, timed_out, cancelled };

const ready_read_mask = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;

fn finished(exit: hooks_lib.Exit) Finished {
    return .{ .exit = exit, .output = empty_output };
}

fn startFailed(why: hooks_lib.NotStarted) Finished {
    return .{ .exit = .{ .not_started = why }, .output = empty_output };
}

fn isCancelled(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.seq_cst);
}

fn exitFromTerm(term: std.process.Child.Term) hooks_lib.Exit {
    return switch (term) {
        .exited => |code| .{ .code = code },
        .signal => |signal| .{ .signal = @intCast(@backingInt(signal)) },
        .stopped, .unknown => .{ .signal = 0 },
    };
}

/// The milliseconds the loop may wait on the pipes before it looks at the
/// hook process, its deadline, and the cancel flag again.
fn waitForMs(deadline: std.Io.Clock.Timestamp, now: std.Io.Clock.Timestamp) i64 {
    const left_ns = now.raw.durationTo(deadline.raw).nanoseconds;
    if (left_ns <= 0) return 1;
    const rounded = @divTrunc(left_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(@max(1, @min(@as(i96, poll_ms), rounded)));
}

const Pipes = struct {
    stdin: ?std.posix.fd_t,
    stdout: ?std.posix.fd_t,
    stderr: ?std.posix.fd_t,

    fn take(child: *std.process.Child) Pipes {
        const stdin = if (child.stdin) |file| file.handle else null;
        const stdout = if (child.stdout) |file| file.handle else null;
        const stderr = if (child.stderr) |file| file.handle else null;
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        return .{ .stdin = stdin, .stdout = stdout, .stderr = stderr };
    }

    fn setNonblocking(self: *const Pipes) error{Unexpected}!void {
        if (self.stdin) |fd| try net_connect.setNonblocking(fd);
        if (self.stdout) |fd| try net_connect.setNonblocking(fd);
        if (self.stderr) |fd| try net_connect.setNonblocking(fd);
    }

    fn closeStdin(self: *Pipes) void {
        if (self.stdin) |fd| _ = std.c.close(fd);
        self.stdin = null;
    }

    fn closeStdout(self: *Pipes) void {
        if (self.stdout) |fd| _ = std.c.close(fd);
        self.stdout = null;
    }

    fn closeStderr(self: *Pipes) void {
        if (self.stderr) |fd| _ = std.c.close(fd);
        self.stderr = null;
    }

    fn closeAll(self: *Pipes) void {
        self.closeStdin();
        self.closeStdout();
        self.closeStderr();
    }
};

const Collected = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    stdout_over_limit: bool = false,

    fn takeStdout(self: *Collected, arena: Allocator, chunk: []const u8) Allocator.Error!void {
        if (chunk.len == 0) return;
        if (self.stdout.items.len >= limits.max_stdout_bytes) {
            self.stdout_over_limit = true;
            return;
        }
        const room = limits.max_stdout_bytes - self.stdout.items.len;
        const keep = @min(room, chunk.len);
        try self.stdout.appendSlice(arena, chunk[0..keep]);
        if (keep < chunk.len) self.stdout_over_limit = true;
    }

    fn takeStderr(self: *Collected, arena: Allocator, chunk: []const u8) Allocator.Error!void {
        if (chunk.len == 0 or self.stderr.items.len >= limits.max_stderr_bytes) return;
        const room = limits.max_stderr_bytes - self.stderr.items.len;
        const keep = @min(room, chunk.len);
        try self.stderr.appendSlice(arena, chunk[0..keep]);
    }

    fn output(self: *const Collected) hooks_lib.Output {
        return .{
            .stdout = self.stdout.items,
            .stderr = self.stderr.items,
            .stdout_over_limit = self.stdout_over_limit,
        };
    }
};

const Stream = enum { stdout, stderr };
const ReadOutcome = enum { data, eof, would_block };

/// Reads once from one output pipe. `eof` means the pipe is closed; a read
/// error leaves the kept bytes and closes the pipe too.
fn readOnce(
    arena: Allocator,
    collected: *Collected,
    stream: Stream,
    fd: std.posix.fd_t,
    buffer: []u8,
) Allocator.Error!ReadOutcome {
    while (true) {
        const rc = std.c.read(fd, buffer.ptr, buffer.len);
        if (rc > 0) {
            const chunk = buffer[0..@intCast(rc)];
            switch (stream) {
                .stdout => try collected.takeStdout(arena, chunk),
                .stderr => try collected.takeStderr(arena, chunk),
            }
            return .data;
        }
        if (rc == 0) return .eof;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            else => return .eof,
        }
    }
}

const WriteResult = union(enum) {
    wrote: usize,
    would_block,
    closed,
};

fn writeSome(fd: std.posix.fd_t, bytes: []const u8, sigpipe: *Sigpipe) WriteResult {
    while (true) {
        const rc = std.c.write(fd, bytes.ptr, bytes.len);
        if (rc > 0) return .{ .wrote = @intCast(rc) };
        if (rc == 0) return .closed;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return .would_block,
            .PIPE => {
                // The hook closed its stdin or exited: its exit decides the
                // result, not the failed write.
                sigpipe.consume();
                return .closed;
            },
            else => return .closed,
        }
    }
}

/// Takes the output already in the pipes when the hook process has exited,
/// and nothing that a later writer adds. Reading stops once stdout is over
/// its limit and stderr has its first 4 KiB.
fn drainAvailable(
    arena: Allocator,
    collected: *Collected,
    pipes: *Pipes,
    buffer: []u8,
) Allocator.Error!void {
    while (true) {
        var progress = false;
        if (pipes.stdout) |fd| {
            switch (try readOnce(arena, collected, .stdout, fd, buffer)) {
                .data => {
                    progress = true;
                    if (collected.stdout_over_limit) pipes.closeStdout();
                },
                .eof => pipes.closeStdout(),
                .would_block => {},
            }
        }
        if (pipes.stderr) |fd| {
            switch (try readOnce(arena, collected, .stderr, fd, buffer)) {
                .data => {
                    progress = true;
                    if (collected.stderr.items.len >= limits.max_stderr_bytes) pipes.closeStderr();
                },
                .eof => pipes.closeStderr(),
                .would_block => {},
            }
        }
        if (!progress) return;
    }
}

/// Keeps the thread that writes stdin from receiving SIGPIPE when a hook
/// closes its stdin early. macOS sets it on the descriptor; Linux blocks it
/// in this thread and consumes the one pending signal a failed write makes.
const LinuxSigpipe = struct {
    saved: std.posix.sigset_t = undefined,
    blocked: bool = false,

    fn init(fd: std.posix.fd_t) error{Unexpected}!LinuxSigpipe {
        _ = fd;
        var set = std.posix.sigemptyset();
        std.posix.sigaddset(&set, .PIPE);
        var old: std.posix.sigset_t = undefined;
        if (std.c.pthread_sigmask(std.posix.SIG.BLOCK, &set, &old) != 0) return error.Unexpected;
        return .{ .saved = old, .blocked = true };
    }

    fn consume(self: *LinuxSigpipe) void {
        if (!self.blocked) return;
        var set = std.posix.sigemptyset();
        std.posix.sigaddset(&set, .PIPE);
        const zero: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const rc = sigtimedwait(&set, null, &zero);
            if (rc >= 0) return;
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                else => return,
            }
        }
    }

    fn deinit(self: *LinuxSigpipe) void {
        if (!self.blocked) return;
        var unused: std.posix.sigset_t = undefined;
        _ = std.c.pthread_sigmask(std.posix.SIG.SETMASK, &self.saved, &unused);
        self.blocked = false;
    }
};

const MacSigpipe = struct {
    fn init(fd: std.posix.fd_t) error{Unexpected}!MacSigpipe {
        const rc = std.c.fcntl(fd, @as(c_int, std.c.F.SETNOSIGPIPE), @as(c_int, 1));
        if (rc == -1) return error.Unexpected;
        return .{};
    }

    fn consume(_: *MacSigpipe) void {}

    fn deinit(_: *MacSigpipe) void {}
};

const OtherSigpipe = struct {
    fn init(_: std.posix.fd_t) error{Unexpected}!OtherSigpipe {
        return .{};
    }

    fn consume(_: *OtherSigpipe) void {}

    fn deinit(_: *OtherSigpipe) void {}
};

const Sigpipe = if (builtin.target.os.tag == .linux)
    LinuxSigpipe
else if (builtin.target.os.tag == .macos)
    MacSigpipe
else
    OtherSigpipe;

extern "c" fn sigtimedwait(
    set: *const std.posix.sigset_t,
    info: ?*anyopaque,
    timeout: *const std.posix.timespec,
) c_int;

/// Waits, bounded, until the process group `pgid` has no member left.
fn waitGroupGone(io: std.Io, pgid: std.posix.pid_t) void {
    if (pgid <= 1) return;
    const deadline = std.Io.Clock.Timestamp.now(io, .awake)
        .addDuration(.{ .raw = .fromMilliseconds(group_gone_wait_ms), .clock = .awake });
    while (true) {
        if (!groupHasMember(pgid)) return;
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if (!now.compare(.lt, deadline)) return;
        var none: [0]std.posix.pollfd = .{};
        _ = poll_once.pollOnce(none[0..], 1) catch {};
    }
}

fn groupHasMember(pgid: std.posix.pid_t) bool {
    std.posix.kill(-pgid, @fromBackingInt(0)) catch |err| return switch (err) {
        error.ProcessNotFound => false,
        else => true,
    };
    return true;
}

const testing_fifo = @import("../../core/shared/testing_fifo.zig");
const testing_pid = @import("../../core/shared/testing_pid.zig");

fn testEnv(alloc: Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn runScriptCancel(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    script: []const u8,
    input: []const u8,
    timeout_seconds: u32,
    cancel: ?*const std.atomic.Value(bool),
) Allocator.Error!Finished {
    const args = [_][]const u8{ "-c", script };
    return runProcess(arena, std.testing.io, .{
        .command = "/bin/sh",
        .args = &args,
        .cwd = "/tmp",
        .environment = env,
        .input = input,
        .timeout_seconds = timeout_seconds,
    }, cancel);
}

fn runScript(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    script: []const u8,
    input: []const u8,
    timeout_seconds: u32,
) Allocator.Error!Finished {
    return runScriptCancel(arena, env, script, input, timeout_seconds, null);
}

fn runScriptWithin(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    script: []const u8,
    input: []const u8,
    timeout_seconds: u32,
    timeout: std.Io.Duration,
    cancel: ?*const std.atomic.Value(bool),
) Allocator.Error!Finished {
    const args = [_][]const u8{ "-c", script };
    return runWithTimeout(arena, std.testing.io, .{
        .command = "/bin/sh",
        .args = &args,
        .cwd = "/tmp",
        .environment = env,
        .input = input,
        .timeout_seconds = timeout_seconds,
    }, cancel, timeout);
}

fn tempDirPath(arena: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    return arena.dupe(u8, buffer[0..length]);
}

fn writeScript(
    arena: Allocator,
    tmp: *std.testing.TmpDir,
    name: []const u8,
    text: []const u8,
    mode: std.posix.mode_t,
) ![]const u8 {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    try tmp.dir.setFilePermissions(std.testing.io, name, std.Io.File.Permissions.fromMode(mode), .{});
    return std.Io.Dir.path.join(arena, &.{ try tempDirPath(arena, tmp), name });
}

fn readPid(arena: Allocator, tmp: *std.testing.TmpDir, name: []const u8) !std.posix.pid_t {
    const text = try tmp.dir.readFileAlloc(std.testing.io, name, arena, .limited(64));
    return testing_pid.parse(text);
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
}

test "a hook reads its input and both streams come back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "cat; printf err >&2; exit 3", "hello", 5);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 3), result.exit.code);
    try std.testing.expectEqualStrings("hello", result.output.stdout);
    try std.testing.expectEqualStrings("err", result.output.stderr);
    try std.testing.expect(!result.output.stdout_over_limit);
}

test "arguments reach the program exactly, without a shell" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    const args = [_][]const u8{ "-c", "printf '%s|' \"$@\"", "sh", "a b", "\"q\"", "$HOME" };

    const result = try runProcess(arena, std.testing.io, .{
        .command = "/bin/sh",
        .args = &args,
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqualStrings("a b|\"q\"|$HOME|", result.output.stdout);
}

test "a hook starts as the leader of its own process group" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "set -- $(ps -o pgid= -p $$); printf '%s %s' \"$$\" \"$1\"", "", 5);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    var numbers = std.mem.tokenizeScalar(u8, result.output.stdout, ' ');
    const pid = try std.fmt.parseInt(std.posix.pid_t, numbers.next() orelse return error.TestUnexpectedResult, 10);
    const pgid = try std.fmt.parseInt(std.posix.pid_t, numbers.next() orelse return error.TestUnexpectedResult, 10);
    _ = testing_pid.check(pid) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(pid, pgid);
}

test "a hook starts in the folder it is given" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);

    const result = try runProcess(arena, std.testing.io, .{
        .command = "/bin/pwd",
        .cwd = dir,
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    const expected = try std.fmt.allocPrint(arena, "{s}\n", .{dir});
    try std.testing.expectEqualStrings(expected, result.output.stdout);
}

test "a hook gets the environment it is given" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    try env.put("FX_TEST_VALUE", "from-map");

    const result = try runScript(arena, &env, "printf '%s' \"$FX_TEST_VALUE\"", "", 5);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqualStrings("from-map", result.output.stdout);
}

test "a missing program is not started with its path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runProcess(arena, std.testing.io, .{
        .command = "/nonexistent/fx-hook-missing",
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(result.exit == .not_started);
    switch (result.exit.not_started) {
        .missing_program => |path| try std.testing.expectEqualStrings("/nonexistent/fx-hook-missing", path),
        .not_executable => return error.TestUnexpectedResult,
    }
}

test "a file that is not executable is not started with its path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeScript(arena, &tmp, "guard.sh", "#!/bin/sh\nexit 0\n", 0o644);

    const result = try runProcess(arena, std.testing.io, .{
        .command = path,
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(result.exit == .not_started);
    switch (result.exit.not_started) {
        .not_executable => |reported| try std.testing.expectEqualStrings(path, reported),
        .missing_program => return error.TestUnexpectedResult,
    }
}

test "a script with no interpreter line and a folder are not executable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try writeScript(arena, &tmp, "plain.sh", "echo hi\n", 0o755);
    try tmp.dir.createDir(std.testing.io, "folder", .default_dir);
    const folder = try std.Io.Dir.path.join(arena, &.{ try tempDirPath(arena, &tmp), "folder" });

    const no_interpreter = try runProcess(arena, std.testing.io, .{
        .command = script,
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(no_interpreter.exit == .not_started);
    switch (no_interpreter.exit.not_started) {
        .not_executable => |reported| try std.testing.expectEqualStrings(script, reported),
        .missing_program => return error.TestUnexpectedResult,
    }

    const is_folder = try runProcess(arena, std.testing.io, .{
        .command = folder,
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(is_folder.exit == .not_started);
    switch (is_folder.exit.not_started) {
        .not_executable => |reported| try std.testing.expectEqualStrings(folder, reported),
        .missing_program => return error.TestUnexpectedResult,
    }
}

test "a script whose interpreter is missing reports a missing program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try writeScript(arena, &tmp, "guard.sh", "#!/nonexistent/fx-hook-interp\nexit 0\n", 0o755);

    const result = try runProcess(arena, std.testing.io, .{
        .command = script,
        .cwd = "/tmp",
        .environment = &env,
        .timeout_seconds = 5,
    }, null);
    try std.testing.expect(result.exit == .not_started);
    switch (result.exit.not_started) {
        .missing_program => |reported| try std.testing.expectEqualStrings(script, reported),
        .not_executable => return error.TestUnexpectedResult,
    }
}

test "a hook killed by a signal reports that signal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "kill -9 $$", "", 5);
    try std.testing.expect(result.exit == .signal);
    try std.testing.expectEqual(@as(u8, 9), result.exit.signal);
}

test "a zero timeout starts no hook" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    const marker = try std.Io.Dir.path.join(arena, &.{ dir, "ran" });
    const script = try std.fmt.allocPrint(arena, "touch '{s}'", .{marker});

    const result = try runScript(arena, &env, script, "", 0);
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expectEqual(@as(u32, 0), result.exit.timeout);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "ran", .{}));
}

test "200 KB of input reaches a hook that reads it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    const input = try arena.alloc(u8, 200_000);
    for (input, 0..) |*byte, index| byte.* = @intCast('a' + index % 26);

    const result = try runProcess(arena, std.testing.io, .{
        .command = "/bin/cat",
        .cwd = "/tmp",
        .environment = &env,
        .input = input,
        .timeout_seconds = 10,
    }, null);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqualStrings(input, result.output.stdout);
}

test "a hook that ignores 200 KB of input does not hang" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    const input = try arena.alloc(u8, 200_000);
    @memset(input, 'a');

    const started = nowMs();
    const result = try runScript(arena, &env, "exit 0", input, 5);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expect(elapsed < 2000);
}

test "a hook that closes its stdin early does not break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    const input = try arena.alloc(u8, 200_000);
    @memset(input, 'a');

    const result = try runScript(arena, &env, "exec 0<&-; sleep 0.1; exit 0", input, 5);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
}

test "stdout of exactly 1 MiB is not over the limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "head -c 1048576 /dev/zero", "", 10);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqual(limits.max_stdout_bytes, result.output.stdout.len);
    try std.testing.expect(!result.output.stdout_over_limit);
}

test "stdout over 1 MiB is cut, the rest is read, and the hook keeps running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "head -c 2000000 /dev/zero; printf done >&2; exit 3", "", 10);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 3), result.exit.code);
    try std.testing.expectEqual(limits.max_stdout_bytes, result.output.stdout.len);
    try std.testing.expect(result.output.stdout_over_limit);
    try std.testing.expectEqualStrings("done", result.output.stderr);
}

test "stderr over 4 KiB is cut and the hook keeps running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "head -c 10000000 /dev/zero >&2; printf ok", "", 10);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqualStrings("ok", result.output.stdout);
    try std.testing.expectEqual(limits.max_stderr_bytes, result.output.stderr.len);
}

test "stdout and stderr are read together" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const result = try runScript(arena, &env, "head -c 400000 /dev/zero & head -c 400000 /dev/zero >&2 & wait", "", 10);
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqual(@as(usize, 400000), result.output.stdout.len);
    try std.testing.expectEqual(limits.max_stderr_bytes, result.output.stderr.len);
}

const TestFifo = struct {
    path: [:0]u8,
    file: std.Io.File,

    fn create(arena: Allocator, dir: []const u8, name: []const u8) !TestFifo {
        const path = try std.Io.Dir.path.joinZ(arena, &.{ dir, name });
        try testing_fifo.makeFifo(path.ptr);
        const file = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{ .mode = .read_write });
        return .{ .path = path, .file = file };
    }

    fn deinit(self: *TestFifo) void {
        self.file.close(std.testing.io);
    }

    fn waitLine(self: *TestFifo, buffer: []u8, limit_ms: i64) ![]const u8 {
        const io = std.testing.io;
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + limit_ms;
        var filled: usize = 0;
        while (true) {
            if (std.mem.findScalar(u8, buffer[0..filled], '\n')) |end| return buffer[0..end];
            if (filled == buffer.len) return error.LineTooLong;
            const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = self.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            switch (try poll_once.pollOnce(&fds, left)) {
                .interrupted => continue,
                .timed_out => return error.Timeout,
                .ready => {},
            }
            const rc = std.c.read(self.file.handle, buffer[filled..].ptr, buffer.len - filled);
            if (rc == 0) return error.EndOfStream;
            if (rc < 0) {
                switch (std.posix.errno(rc)) {
                    .INTR => continue,
                    .AGAIN => continue,
                    else => return error.ReadFailed,
                }
            }
            filled += @intCast(rc);
        }
    }
};

const CancelWatch = struct {
    flag: *std.atomic.Value(bool),
    fifo: *TestFifo,
    cancel_ms: std.atomic.Value(i64) = .init(0),
    pid: std.atomic.Value(std.posix.pid_t) = .init(0),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn run(self: *CancelWatch) void {
        var buffer: [64]u8 = undefined;
        const line = self.fifo.waitLine(&buffer, 5000) catch {
            self.timed_out.store(true, .seq_cst);
            self.cancel_ms.store(nowMs(), .seq_cst);
            self.flag.store(true, .seq_cst);
            return;
        };
        self.pid.store(testing_pid.parse(line) catch 0, .seq_cst);
        self.cancel_ms.store(nowMs(), .seq_cst);
        self.flag.store(true, .seq_cst);
    }
};

fn processGone(pid: std.posix.pid_t) bool {
    if (pid <= 1) return true;
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| return err == error.ProcessNotFound;
    return false;
}

test "the hook exits and a child holding its output open does not delay the result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    const hook_pid_path = try std.Io.Dir.path.join(arena, &.{ dir, "hook.pid" });
    const child_pid_path = try std.Io.Dir.path.join(arena, &.{ dir, "child.pid" });
    const script = try std.fmt.allocPrint(
        arena,
        "printf '%s' 'deny'; echo $$ > '{s}'; sleep 30 & echo $! > '{s}'; exit 0",
        .{ hook_pid_path, child_pid_path },
    );

    const started = nowMs();
    const result = try runScript(arena, &env, script, "", 10);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 0), result.exit.code);
    try std.testing.expectEqualStrings("deny", result.output.stdout);
    try std.testing.expect(elapsed < 2000);
    const hook_pid = try readPid(arena, &tmp, "hook.pid");
    const child_pid = try readPid(arena, &tmp, "child.pid");
    try std.testing.expect(processGone(child_pid));
    try std.testing.expect(!groupHasMember(hook_pid));
}

test "a hook that ignores SIGTERM is stopped at its timeout with its child" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    const hook_pid_path = try std.Io.Dir.path.join(arena, &.{ dir, "hook.pid" });
    const child_pid_path = try std.Io.Dir.path.join(arena, &.{ dir, "child.pid" });
    const script = try std.fmt.allocPrint(
        arena,
        "trap '' TERM\necho $$ > '{s}'\nsleep 30 &\necho $! > '{s}'\nwait\n",
        .{ hook_pid_path, child_pid_path },
    );

    const started = nowMs();
    const result = try runScript(arena, &env, script, "", 1);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expectEqual(@as(u32, 1), result.exit.timeout);
    try std.testing.expect(elapsed < 3000);
    const hook_pid = try readPid(arena, &tmp, "hook.pid");
    const child_pid = try readPid(arena, &tmp, "child.pid");
    try std.testing.expect(processGone(child_pid));
    try std.testing.expect(!groupHasMember(hook_pid));
}

test "a hook is stopped when cancelled while it runs, well under a second" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    var fifo = try TestFifo.create(arena, dir, "pid.fifo");
    defer fifo.deinit();
    const script = try std.fmt.allocPrint(arena, "echo $$ > '{s}'; trap '' TERM; exec sleep 30", .{fifo.path});
    var flag = std.atomic.Value(bool).init(false);
    var watch: CancelWatch = .{ .flag = &flag, .fifo = &fifo };
    const canceller = try std.Thread.spawn(.{}, CancelWatch.run, .{&watch});

    const result = runScriptCancel(arena, &env, script, "", 5, &flag) catch |err| {
        canceller.join();
        return err;
    };
    const returned_ms = nowMs();
    canceller.join();
    try std.testing.expect(!watch.timed_out.load(.seq_cst));
    const pid = watch.pid.load(.seq_cst);
    try std.testing.expect(pid > 1);
    try std.testing.expect(result.exit == .stopped);
    try std.testing.expect(returned_ms - watch.cancel_ms.load(.seq_cst) < 1000);
    try std.testing.expect(!groupHasMember(pid));
}

test "a cancel before the start spawns nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    const marker = try std.Io.Dir.path.join(arena, &.{ dir, "ran" });
    const script = try std.fmt.allocPrint(arena, "touch '{s}'", .{marker});
    var flag = std.atomic.Value(bool).init(true);

    const result = try runScriptCancel(arena, &env, script, "", 5, &flag);
    try std.testing.expect(result.exit == .stopped);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "ran", .{}));
}

test "a hook that closes its output still ends at its timeout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const started = nowMs();
    const result = try runScriptWithin(arena, &env, "exec >/dev/null 2>&1; exec sleep 30", "", 1, .fromMilliseconds(50), null);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expect(elapsed < 1000);
}

test "a hook that closes its output and exits keeps its code" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const started = nowMs();
    const result = try runScript(arena, &env, "exec >/dev/null 2>&1; exit 4", "", 5);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .code);
    try std.testing.expectEqual(@as(u8, 4), result.exit.code);
    try std.testing.expect(elapsed < 2000);
}

test "a stopped hook runs into its timeout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    const pid_path = try std.Io.Dir.path.join(arena, &.{ dir, "pid" });
    const script = try std.fmt.allocPrint(arena, "echo $$ > '{s}'; kill -STOP $$", .{pid_path});

    const started = nowMs();
    const result = try runScriptWithin(arena, &env, script, "", 1, .fromMilliseconds(50), null);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expect(elapsed < 1000);
    const pid = try readPid(arena, &tmp, "pid");
    try std.testing.expect(!groupHasMember(pid));
}

test "the timeout counts from the start, not again for each read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();

    const started = nowMs();
    const result = try runScriptWithin(arena, &env, "exec yes", "", 1, .fromMilliseconds(100), null);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expect(elapsed < 1000);
}

test "an exit at the same time as the timeout is either result" {
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    for (0..12) |index| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const ms: i64 = 10 + @as(i64, @intCast(index)) * 5;
        const result = try runScriptWithin(arena_state.allocator(), &env, "sleep 0.02; exit 0", "", 1, .fromMilliseconds(ms), null);
        switch (result.exit) {
            .code => |code| try std.testing.expectEqual(@as(u8, 0), code),
            .timeout => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "an exit at the same time as a cancel is either result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tempDirPath(arena, &tmp);
    var fifo = try TestFifo.create(arena, dir, "pid.fifo");
    defer fifo.deinit();
    const script = try std.fmt.allocPrint(arena, "echo $$ > '{s}'; exit 0", .{fifo.path});

    for (0..50) |_| {
        var flag = std.atomic.Value(bool).init(false);
        var watch: CancelWatch = .{ .flag = &flag, .fifo = &fifo };
        const canceller = try std.Thread.spawn(.{}, CancelWatch.run, .{&watch});
        const result = runScriptCancel(arena, &env, script, "", 5, &flag) catch |err| {
            canceller.join();
            return err;
        };
        canceller.join();
        try std.testing.expect(!watch.timed_out.load(.seq_cst));
        const pid = watch.pid.load(.seq_cst);
        if (pid > 1) try std.testing.expect(!groupHasMember(pid));
        switch (result.exit) {
            .stopped => {},
            .code => |code| try std.testing.expectEqual(@as(u8, 0), code),
            else => return error.TestUnexpectedResult,
        }
    }
}

const ConcurrentRun = struct {
    index: usize,
    env: *const std.process.Environ.Map,
    barrier: *std.atomic.Value(usize),
    arena: std.heap.ArenaAllocator = undefined,
    finished: Finished = undefined,
    failed: ?anyerror = null,

    fn run(self: *ConcurrentRun) void {
        _ = self.barrier.fetchAdd(1, .seq_cst);
        while (self.barrier.load(.seq_cst) < 8) std.Thread.yield() catch {};
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        const arena = self.arena.allocator();
        const arg = std.fmt.allocPrint(arena, "out-{d}", .{self.index}) catch |err| {
            self.failed = err;
            return;
        };
        const input = std.fmt.allocPrint(arena, "in-{d}", .{self.index}) catch |err| {
            self.failed = err;
            return;
        };
        const args = [_][]const u8{ "-c", "printf '%s' \"$1\"; cat", "sh", arg };
        self.finished = runProcess(arena, std.testing.io, .{
            .command = "/bin/sh",
            .args = &args,
            .cwd = "/tmp",
            .environment = self.env,
            .input = input,
            .timeout_seconds = 10,
        }, null) catch |err| {
            self.failed = err;
            return;
        };
    }
};

test "eight hooks run at the same time" {
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var barrier: std.atomic.Value(usize) = .init(0);
    var runs: [8]ConcurrentRun = undefined;
    for (&runs, 0..) |*run, index| run.* = .{ .index = index, .env = &env, .barrier = &barrier };
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        barrier.store(8, .seq_cst);
        for (threads[0..spawned]) |thread| thread.join();
    }
    for (&runs, &threads) |*run, *thread| {
        thread.* = try std.Thread.spawn(.{}, ConcurrentRun.run, .{run});
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    for (&runs, 0..) |*run, index| {
        defer run.arena.deinit();
        try std.testing.expect(run.failed == null);
        try std.testing.expect(run.finished.exit == .code);
        try std.testing.expectEqual(@as(u8, 0), run.finished.exit.code);
        const expected = try std.fmt.allocPrint(run.arena.allocator(), "out-{d}in-{d}", .{ index, index });
        try std.testing.expectEqualStrings(expected, run.finished.output.stdout);
    }
}

fn openFdCount() usize {
    var count: usize = 0;
    var fd: c_int = 0;
    while (fd < 1024) : (fd += 1) {
        if (std.c.fcntl(fd, @as(c_int, std.c.F.GETFD)) != -1) count += 1;
    }
    return count;
}

test "one hundred runs in a row leave no file descriptor behind" {
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    {
        var warm_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer warm_state.deinit();
        const warm = try runScript(warm_state.allocator(), &env, "printf ok", "", 5);
        try std.testing.expect(warm.exit == .code);
    }
    const before = openFdCount();
    for (0..100) |index| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        if (index % 2 == 0) {
            const result = try runScript(arena_state.allocator(), &env, "printf ok", "", 5);
            try std.testing.expect(result.exit == .code);
            try std.testing.expectEqual(@as(u8, 0), result.exit.code);
            try std.testing.expectEqualStrings("ok", result.output.stdout);
        } else {
            const result = try runScript(arena_state.allocator(), &env, "printf no; exit 1", "", 5);
            try std.testing.expect(result.exit == .code);
            try std.testing.expectEqual(@as(u8, 1), result.exit.code);
            try std.testing.expectEqualStrings("no", result.output.stdout);
        }
    }
    try std.testing.expectEqual(before, openFdCount());
}

test "a signal storm does not stretch a hook timeout" {
    const testing_signal_storm = @import("../../core/shared/testing_signal_storm.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    var storm: testing_signal_storm.Storm = .{ .interval = 20, .signals = 40 };
    try storm.start();
    defer storm.stop();

    const started = nowMs();
    const result = try runScriptWithin(arena, &env, "exec sleep 30", "", 1, .fromMilliseconds(100), null);
    const elapsed = nowMs() - started;
    try std.testing.expect(result.exit == .timeout);
    try std.testing.expect(elapsed < 1000);
}
