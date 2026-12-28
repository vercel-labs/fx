const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const contracts = @import("contracts.zig");
const terminal_engine = @import("engine.zig");
const shell_resolver = @import("shell_resolver.zig");
const terminal_store = @import("store.zig");
const host_capabilities = @import("../hosts/host.zig");
const session_layout = @import("../session/session_layout.zig");
const process_identity = @import("../execution/process_identity.zig");
const managed_execution_contract = @import("../execution/managed_execution_contract.zig");
const json_decode = @import("../shared/json_decode.zig");
const process_provider_mod = @import(
    "../execution/process_provider.zig",
);
const process_tree = @import("../execution/process_tree.zig");
const io_mod = @import("../shared/io.zig");
const child_env = @import("../child_env/child_env.zig");
const experiments = @import("../config/experiments.zig");
const env_secrets = @import("../config/env_secrets.zig");
const env_settings = @import("../config/env_settings.zig");
const self_exe = @import("../shared/self_exe.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");

const Allocator = std.mem.Allocator;

const launcher_mode = "--fx-internal-terminal-launcher";
const control_mode = "--fx-internal-terminal-control";

const max_sessions = managed_execution_contract.max_live_entries;

const max_read_bytes: usize = 64 * 1024;
const launcher_config_bytes: usize = contracts.max_command_bytes * 6 +
    contracts.max_authority_text_bytes * 2 +
    contracts.max_shell_path_bytes * 2 +
    4096;
const wait_poll_ns: u64 = 5 * std.time.ns_per_ms;
const graceful_close_ms: i64 = 800;
/// Total time terminals get to leave after a hangup when fx exits.
const exit_grace_ms: i64 = 500;
/// Bound on joining terminal backend threads when fx exits.
const exit_join_ms: i64 = 500;
const control_poll_ms: i32 = 50;
const marker_frame_timeout_ms: i64 = 5_000;
const marker_ack_timeout_ms: i64 = 15_000;
const command_release_byte: u8 = 2;
const control_nonce_len: usize = 32;
const marker_frame_len: usize = control_nonce_len + 1;
const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);
const default_dimensions: contracts.Dimensions = .{
    .rows = 24,
    .columns = 80,
};
const ioctl_set_controlling_terminal: c_int = switch (builtin.target.os.tag) {
    .macos => 0x20007461,
    .linux => @intCast(std.os.linux.T.IOCSCTTY),
    else => 0,
};
const ioctl_set_window_size: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};
const ioctl_get_pty_number: c_int = if (builtin.target.os.tag == .linux)
    @bitCast(@as(u32, std.os.linux.T.IOCGPTN))
else
    0;
const ioctl_set_pty_lock: c_int = if (builtin.target.os.tag == .linux)
    @bitCast(@as(u32, std.os.linux.T.IOCSPTLCK))
else
    0;

const control_frame_len: usize = 5;
const ControlKind = enum(u8) {
    prepared = 1,
    shell_ready = 2,
    command_started = 3,
    command_exited = 4,
    command_signal = 5,
    startup_failed = 6,
    invalid_term = 7,
};

const StartupFailure = enum(u32) {
    shell_unavailable = 1,
    profile_failed = 2,
    control_failed = 3,
};

const MarkerKind = enum(u8) {
    shell_ready = 1,
    command_started = 2,
};

const LauncherConfig = struct {
    argv: []const []const u8,
    cwd: []const u8,
    dimensions: contracts.Dimensions,
    control_path: []const u8,
    control_nonce: []const u8,
    bootstrap_path: []const u8,
    bootstrap: []const u8,
    command_path: ?[]const u8,
    command: ?[]const u8,
};

const LauncherWatchdog = struct {
    child_pid: std.posix.pid_t,
    done: std.atomic.Value(bool) = .init(false),
    command_released: std.atomic.Value(bool) = .init(false),
    host_closed: std.atomic.Value(bool) = .init(false),

    fn run(self: *LauncherWatchdog) void {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        while (!self.done.load(.acquire)) {
            poll_fds[0].revents = 0;
            _ = std.posix.poll(&poll_fds, control_poll_ms) catch {
                self.host_closed.store(true, .release);
                _ = std.c.kill(-self.child_pid, std.c.SIG.KILL);
                return;
            };
            if (poll_fds[0].revents == 0) continue;
            var byte: [1]u8 = undefined;
            const count = std.posix.read(std.posix.STDIN_FILENO, &byte) catch 0;
            if (count != 0) {
                if (byte[0] == command_release_byte) {
                    self.command_released.store(true, .release);
                }
                continue;
            }
            self.host_closed.store(true, .release);
            if (!self.done.load(.acquire)) {
                _ = std.c.kill(-self.child_pid, std.c.SIG.KILL);
            }
            return;
        }
    }
};

const ControlPhase = enum {
    awaiting_shell,
    shell_ready,
    command_started,
};

const LauncherControl = struct {
    server: *std.Io.net.Server,
    control_path: []const u8,
    bootstrap_path: []const u8,
    nonce: []const u8,
    command_path: ?[]const u8,
    child_pid: std.posix.pid_t,
    watchdog: *LauncherWatchdog,
    /// Where the launcher reports to the host. Null means its standard error,
    /// which `acceptMarker` names; a test sets a pipe to read the reports.
    report_fd: ?std.posix.fd_t = null,
    done: std.atomic.Value(bool) = .init(false),
    phase: ControlPhase = .awaiting_shell,
    failed: bool = false,

    fn run(self: *LauncherControl) void {
        self.runInner() catch {
            self.failed = true;
        };
    }

    fn runInner(self: *LauncherControl) !void {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = self.server.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        while (!self.done.load(.acquire)) {
            poll_fds[0].revents = 0;
            _ = try std.posix.poll(&poll_fds, control_poll_ms);
            if (poll_fds[0].revents == 0) continue;

            var stream = self.server.accept(io_mod.getIo()) catch |err| switch (err) {
                error.ConnectionAborted, error.WouldBlock => continue,
                else => return err,
            };
            defer stream.close(io_mod.getIo());
            var bytes: [marker_frame_len]u8 = undefined;
            receiveSocketExact(
                stream.socket,
                &bytes,
                marker_frame_timeout_ms,
            ) catch continue;
            if (!std.mem.eql(
                u8,
                self.nonce,
                bytes[0..control_nonce_len],
            )) continue;
            const kind: MarkerKind = switch (bytes[control_nonce_len]) {
                1 => .shell_ready,
                2 => .command_started,
                else => continue,
            };
            if (!try self.acceptMarker(kind)) continue;
            const finished = self.phase == .command_started or
                (self.phase == .shell_ready and self.command_path == null);
            if (finished) {
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.control_path,
                ) catch {};
            }
            writeAllFd(stream.socket.handle, &.{1}, false) catch |err| {
                // The marker helper waits only `marker_ack_timeout_ms` for
                // this answer. When the host holds the release longer, the
                // helper gives up and its socket closes, the shell ends, and
                // the release wait above returns because `done` is set.
                // Failing here would report the shell's real end as a failed
                // start (`failed`, which `LauncherControl.run` records).
                if (self.done.load(.acquire)) return;
                return err;
            };
            if (finished) {
                return;
            }
        }
    }

    fn acceptMarker(
        self: *LauncherControl,
        kind: MarkerKind,
    ) !bool {
        const report_fd = self.report_fd orelse std.posix.STDERR_FILENO;
        switch (kind) {
            .shell_ready => {
                if (self.phase != .awaiting_shell) return false;
                setEcho(std.posix.STDOUT_FILENO, true) catch {};
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.bootstrap_path,
                ) catch {};
                try writeControlFd(
                    report_fd,
                    .shell_ready,
                    @intCast(self.child_pid),
                );
                self.phase = .shell_ready;
            },
            .command_started => {
                if (self.phase != .shell_ready or
                    self.command_path == null) return false;
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.command_path.?,
                ) catch {};
                try writeControlFd(
                    report_fd,
                    .command_started,
                    @intCast(self.child_pid),
                );
                while (!self.watchdog.command_released.load(.acquire)) {
                    if (self.watchdog.host_closed.load(.acquire)) {
                        return error.LauncherHostClosed;
                    }
                    // `done` is set when the shell has ended: no release is
                    // coming, and the launcher joins this thread before it
                    // closes the PTY slave (`tests/tla/terminal/TerminalLifecycle.tla`
                    // NoHolderAfterCleanExit). The command did start, so the
                    // launcher goes on to report how the shell ended.
                    if (self.done.load(.acquire)) break;
                    io_mod.sleep(wait_poll_ns);
                }
                self.phase = .command_started;
            },
        }
        return true;
    }
};

const WorkTracker = struct {
    context: ?*anyopaque,
    update_fn: *const fn (?*anyopaque, bool) void,

    fn update(self: WorkTracker, live: bool) void {
        self.update_fn(self.context, live);
    }
};

pub const PartialWrite = if (isSupported() and !@import("build_options").libfx_kernel) struct { written: u32 = 0, total: u32 = 0 } else struct {};

pub fn isSupported() bool {
    return isSupportedForOs(builtin.target.os.tag);
}

fn isSupportedForOs(os_tag: std.Target.Os.Tag) bool {
    return host_capabilities.terminalSupportForOs(os_tag).isSupported();
}

test "native terminal backend selection follows canonical platform support" {
    const os_tags = [_]std.Target.Os.Tag{
        .macos,
        .linux,
        .windows,
        .wasi,
        .freebsd,
        .emscripten,
    };
    for (os_tags) |os_tag| {
        try std.testing.expectEqual(
            host_capabilities.terminalSupportForOs(os_tag).isSupported(),
            isSupportedForOs(os_tag),
        );
    }
    try std.testing.expectEqual(isSupportedForOs(builtin.target.os.tag), isSupported());
    const ExpectedRegistry = if (comptime host_capabilities
        .terminalSupportForOs(builtin.target.os.tag)
        .isSupported())
        SupportedRegistry
    else
        UnsupportedRegistry;
    try std.testing.expectEqualStrings(
        @typeName(ExpectedRegistry),
        @typeName(Registry),
    );
}

pub fn isLauncherModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 2 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), launcher_mode);
}

pub fn isControlModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 5 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), control_mode);
}

pub fn runControlMarker(raw_args: []const [*:0]const u8) !void {
    if (comptime !isSupported()) return error.TerminalHostUnsupported;
    if (!isControlModeRaw(raw_args)) return error.InvalidControlMarker;
    const control_path = std.mem.sliceTo(raw_args[2], 0);
    const nonce = std.mem.sliceTo(raw_args[3], 0);
    const event = std.mem.sliceTo(raw_args[4], 0);
    if (nonce.len != control_nonce_len) return error.InvalidControlMarker;
    const kind: MarkerKind =
        if (std.mem.eql(u8, event, "shell-ready"))
            .shell_ready
        else if (std.mem.eql(u8, event, "command-started"))
            .command_started
        else
            return error.InvalidControlMarker;

    var bytes: [marker_frame_len]u8 = @splat(0);
    @memcpy(bytes[0..control_nonce_len], nonce);
    bytes[control_nonce_len] = @backingInt(kind);
    const address = try std.Io.net.UnixAddress.init(control_path);
    var stream = try address.connect(io_mod.getIo());
    defer stream.close(io_mod.getIo());
    try writeAllFd(stream.socket.handle, &bytes, false);
    var ack: [1]u8 = undefined;
    try receiveSocketExact(stream.socket, &ack, marker_ack_timeout_ms);
    if (ack[0] != 1) return error.ControlMarkerRejected;
}

fn writePrivateLauncherFile(path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        path,
        .{
            .exclusive = true,
            .permissions = private_file_permissions,
        },
    );
    errdefer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

pub fn runLauncher(alloc: Allocator) !void {
    if (comptime !isSupported()) return error.TerminalHostUnsupported;

    var length_bytes: [4]u8 = undefined;
    try readExactFd(std.posix.STDIN_FILENO, &length_bytes);
    const config_len = std.mem.readInt(u32, &length_bytes, .little);
    if (config_len == 0 or config_len > launcher_config_bytes) {
        return error.InvalidLauncherConfig;
    }
    const config_bytes = try alloc.alloc(u8, config_len);
    defer alloc.free(config_bytes);
    try readExactFd(std.posix.STDIN_FILENO, config_bytes);
    var parsed = try json_decode.parseFromSlice(
        LauncherConfig,
        alloc,
        config_bytes,
        .{ .allocate = .alloc_always },
    );
    defer parsed.deinit();
    if (parsed.value.argv.len == 0) return error.InvalidLauncherConfig;
    if (!std.Io.Dir.path.isAbsolute(parsed.value.cwd) or
        !std.Io.Dir.path.isAbsolute(parsed.value.control_path) or
        !std.Io.Dir.path.isAbsolute(parsed.value.bootstrap_path) or
        parsed.value.control_nonce.len != control_nonce_len or
        (parsed.value.command == null) != (parsed.value.command_path == null))
    {
        return error.InvalidLauncherConfig;
    }
    if (parsed.value.command_path) |path| {
        if (!std.Io.Dir.path.isAbsolute(path)) return error.InvalidLauncherConfig;
    }
    try parsed.value.dimensions.validate();

    var bootstrap_created = false;
    defer if (bootstrap_created) {
        std.Io.Dir.deleteFileAbsolute(
            io_mod.getIo(),
            parsed.value.bootstrap_path,
        ) catch {};
    };
    try writePrivateLauncherFile(
        parsed.value.bootstrap_path,
        parsed.value.bootstrap,
    );
    bootstrap_created = true;
    var command_created = false;
    defer if (command_created) {
        std.Io.Dir.deleteFileAbsolute(
            io_mod.getIo(),
            parsed.value.command_path.?,
        ) catch {};
    };
    if (parsed.value.command) |command| {
        try writePrivateLauncherFile(parsed.value.command_path.?, command);
        command_created = true;
    }
    std.Io.Dir.deleteFileAbsolute(
        io_mod.getIo(),
        parsed.value.control_path,
    ) catch {};
    const address = try std.Io.net.UnixAddress.init(parsed.value.control_path);
    var server = try address.listen(io_mod.getIo(), .{});
    defer server.deinit(io_mod.getIo());
    defer std.Io.Dir.deleteFileAbsolute(
        io_mod.getIo(),
        parsed.value.control_path,
    ) catch {};
    try std.Io.Dir.cwd().setFilePermissions(
        io_mod.getIo(),
        parsed.value.control_path,
        private_file_permissions,
        .{ .follow_symlinks = false },
    );

    if (std.c.setsid() < 0) return error.SessionCreationFailed;
    if (std.c.ioctl(
        std.posix.STDOUT_FILENO,
        ioctl_set_controlling_terminal,
        @as(c_int, 0),
    ) < 0) return error.ControllingTerminalFailed;
    try resizeFd(std.posix.STDOUT_FILENO, parsed.value.dimensions);
    try writeControlFd(std.posix.STDERR_FILENO, .prepared, 0);

    var release: [1]u8 = undefined;
    try readExactFd(std.posix.STDIN_FILENO, &release);
    if (release[0] != 1) return error.InvalidLauncherRelease;

    const terminal_file = std.Io.File{
        .handle = std.posix.STDOUT_FILENO,
        .flags = .{ .nonblocking = false },
    };
    var child = std.process.spawn(io_mod.getIo(), .{
        .argv = parsed.value.argv,
        .stdin = .{ .file = terminal_file },
        .stdout = .{ .file = terminal_file },
        .stderr = .{ .file = terminal_file },
        .cwd = .{ .path = parsed.value.cwd },
        .pgid = 0,
    }) catch {
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @backingInt(StartupFailure.shell_unavailable),
        );
        return;
    };
    var child_running = true;
    errdefer if (child_running) child.kill(io_mod.getIo());
    const child_pid = child.id orelse return error.ChildIdentityMissing;
    if (tcsetpgrp(std.posix.STDOUT_FILENO, child_pid) != 0) {
        return error.ForegroundProcessGroupFailed;
    }
    var watchdog = LauncherWatchdog{ .child_pid = child_pid };
    var control = LauncherControl{
        .server = &server,
        .control_path = parsed.value.control_path,
        .bootstrap_path = parsed.value.bootstrap_path,
        .nonce = parsed.value.control_nonce,
        .command_path = parsed.value.command_path,
        .child_pid = child_pid,
        .watchdog = &watchdog,
    };
    var control_thread = try std.Thread.spawn(
        .{},
        LauncherControl.run,
        .{&control},
    );
    var watchdog_thread = std.Thread.spawn(
        .{},
        LauncherWatchdog.run,
        .{&watchdog},
    ) catch |err| {
        control.done.store(true, .release);
        child.kill(io_mod.getIo());
        child_running = false;
        control_thread.join();
        return err;
    };
    const term = waitLauncherChild(&child) catch |err| {
        watchdog.done.store(true, .release);
        control.done.store(true, .release);
        child.kill(io_mod.getIo());
        child_running = false;
        watchdog_thread.join();
        control_thread.join();
        return err;
    };
    child_running = false;
    watchdog.done.store(true, .release);
    control.done.store(true, .release);
    watchdog_thread.join();
    control_thread.join();
    closeFd(std.posix.STDOUT_FILENO);
    if (control.failed) {
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @backingInt(StartupFailure.control_failed),
        );
        return;
    }
    const trusted_term = control.phase == .command_started or
        (control.phase == .shell_ready and parsed.value.command == null);
    if (!trusted_term) {
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @backingInt(StartupFailure.profile_failed),
        );
        return;
    }
    switch (term) {
        .exited => |code| try writeControlFd(
            std.posix.STDERR_FILENO,
            .command_exited,
            code,
        ),
        .signal => |signal| try writeControlFd(
            std.posix.STDERR_FILENO,
            .command_signal,
            @backingInt(signal),
        ),
        .stopped, .unknown => try writeControlFd(
            std.posix.STDERR_FILENO,
            .invalid_term,
            0,
        ),
    }
}

fn signalLauncherProcessGroup(pid: std.c.pid_t, signal: std.c.SIG) !void {
    while (true) switch (std.c.errno(std.c.kill(-pid, signal))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.ChildSignalFailed,
    };
}

fn isLauncherContinuedStatus(raw_status: u32) bool {
    return switch (builtin.target.os.tag) {
        .macos => (raw_status & 0o177) == 0o177 and (raw_status >> 8) == @as(u32, @backingInt(std.c.SIG.CONT)),
        .linux => raw_status == 0xffff,
        else => false,
    };
}

fn launcherStatusToTerm(raw_status: u32) std.process.Child.Term {
    return if (std.c.W.IFEXITED(raw_status))
        .{ .exited = std.c.W.EXITSTATUS(raw_status) }
    else if (std.c.W.IFSIGNALED(raw_status))
        .{ .signal = std.c.W.TERMSIG(raw_status) }
    else if (std.c.W.IFSTOPPED(raw_status))
        .{ .stopped = std.c.W.STOPSIG(raw_status) }
    else
        .{ .unknown = raw_status };
}

test "launcher wait status classifies terminal results before stops" {
    try std.testing.expectEqual(
        std.process.Child.Term{ .exited = 23 },
        launcherStatusToTerm(23 << 8),
    );
    try std.testing.expectEqual(
        std.process.Child.Term{ .signal = .TERM },
        launcherStatusToTerm(@backingInt(std.c.SIG.TERM)),
    );
    try std.testing.expectEqual(
        std.process.Child.Term{ .signal = .SEGV },
        launcherStatusToTerm(@backingInt(std.c.SIG.SEGV) | 0x80),
    );
    try std.testing.expectEqual(
        std.process.Child.Term{ .stopped = .TTIN },
        launcherStatusToTerm((@as(u32, @backingInt(std.c.SIG.TTIN)) << 8) | 0x7f),
    );
}

test "launcher wait status recognizes continued child notifications" {
    const continued: u32 = switch (builtin.target.os.tag) {
        .macos => (@as(u32, @backingInt(std.c.SIG.CONT)) << 8) | 0o177,
        .linux => 0xffff,
        else => return error.SkipZigTest,
    };
    try std.testing.expect(isLauncherContinuedStatus(continued));
    try std.testing.expect(!isLauncherContinuedStatus((@as(u32, @backingInt(std.c.SIG.STOP)) << 8) | 0x7f));
    try std.testing.expect(!isLauncherContinuedStatus(@backingInt(std.c.SIG.KILL)));
    try std.testing.expect(!isLauncherContinuedStatus(0));
}

const SystemLauncherWaiter = struct {
    fn waitpid(pid: std.c.pid_t, status: *c_int, flags: c_int) std.c.pid_t {
        return std.c.waitpid(pid, status, flags);
    }

    fn resumeForeground(pid: std.c.pid_t) !void {
        try signalLauncherProcessGroup(pid, std.c.SIG.CONT);
        debug_trace.logf(
            "terminal_host",
            "resumed terminal child after foreground race pid={d}",
            .{pid},
        );
    }
};

fn waitLauncherChildWith(pid: std.c.pid_t, waiter: anytype) !std.process.Child.Term {
    var observe_stops = true;
    while (true) {
        var status: c_int = undefined;
        const flags: c_int = if (observe_stops) std.c.W.UNTRACED else 0;
        const waited = waiter.waitpid(pid, &status, flags);
        switch (std.c.errno(waited)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ChildWaitFailed,
        }
        if (waited != pid) return error.ChildWaitFailed;

        const raw_status: u32 = @bitCast(status);
        // On macOS, a SIGCONT that races a SIGSTOP while waitpid(WUNTRACED) is
        // collecting the stop status can deliver WIFCONTINUED (`0x137f`), which
        // `std.c.W.IFSTOPPED` excludes (`STOPSIG != 0x13`). The child is still
        // running, so stop observing stops and keep waiting for its real exit.
        if (isLauncherContinuedStatus(raw_status)) {
            observe_stops = false;
            continue;
        }
        const term = launcherStatusToTerm(raw_status);
        switch (term) {
            .stopped => |signal| {
                if (signal == std.c.SIG.TTIN or signal == std.c.SIG.TTOU) {
                    try waiter.resumeForeground(pid);
                } else {
                    observe_stops = false;
                }
                continue;
            },
            .exited, .signal, .unknown => return term,
        }
    }
}

test "waitLauncherChild keeps waiting after a continued notification and drops WUNTRACED" {
    const continued: u32 = switch (builtin.target.os.tag) {
        .macos => (@as(u32, @backingInt(std.c.SIG.CONT)) << 8) | 0o177,
        .linux => 0xffff,
        else => return error.SkipZigTest,
    };
    const FakeWaiter = struct {
        statuses: [2]u32,
        flags_seen: [2]c_int = .{ -1, -1 },
        calls: usize = 0,
        resumed: usize = 0,

        fn waitpid(self: *@This(), pid: std.c.pid_t, status: *c_int, flags: c_int) std.c.pid_t {
            const idx = self.calls;
            self.calls += 1;
            self.flags_seen[idx] = flags;
            status.* = @bitCast(self.statuses[idx]);
            return pid;
        }

        fn resumeForeground(self: *@This(), _: std.c.pid_t) !void {
            self.resumed += 1;
        }
    };

    var waiter: FakeWaiter = .{ .statuses = .{ continued, @backingInt(std.c.SIG.KILL) } };
    const term = try waitLauncherChildWith(4242, &waiter);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, term);
    try std.testing.expectEqual(@as(usize, 2), waiter.calls);
    try std.testing.expectEqual(std.c.W.UNTRACED, waiter.flags_seen[0]);
    try std.testing.expectEqual(@as(c_int, 0), waiter.flags_seen[1]);
    try std.testing.expectEqual(@as(usize, 0), waiter.resumed);
}

fn waitLauncherChild(child: *std.process.Child) !std.process.Child.Term {
    const pid = child.id orelse return error.ChildIdentityMissing;
    const term = try waitLauncherChildWith(pid, SystemLauncherWaiter);
    std.debug.assert(child.stdin == null);
    std.debug.assert(child.stdout == null);
    std.debug.assert(child.stderr == null);
    child.id = null;
    return term;
}

pub const Registry = if (isSupported()) SupportedRegistry else UnsupportedRegistry;

const UnsupportedRegistry = struct {
    alloc: Allocator,

    pub fn init(
        alloc: Allocator,
        _: WorkTracker,
        _: *terminal_store.ProfileStore,
        _: []const u8,
    ) UnsupportedRegistry {
        return .{ .alloc = alloc };
    }

    pub fn closeAllForExit(_: *UnsupportedRegistry) bool {
        return true;
    }

    pub fn joinDrainingBackendsBefore(_: *UnsupportedRegistry, _: i64) bool {
        return true;
    }

    pub fn hasLiveSession(_: *UnsupportedRegistry) bool {
        return false;
    }

    pub fn attachEndNotice(_: *UnsupportedRegistry, _: []const u8, _: contracts.EndNotice) bool {
        return false;
    }

    pub fn endNoticeId(_: *UnsupportedRegistry, _: []const u8) ?u64 {
        return null;
    }

    pub fn sendEndNoticeNow(_: *UnsupportedRegistry, _: []const u8) void {}

    pub fn deinit(self: *UnsupportedRegistry) void {
        self.* = undefined;
    }

    pub fn executeAuthorized(
        self: *UnsupportedRegistry,
        request: contracts.ActionRequest,
        _: *const std.atomic.Value(bool),
        _: *PartialWrite,
    ) Allocator.Error!contracts.OwnedResult {
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .failure = .{
                .action = request.action(),
                .code = .unsupported_host,
            } },
        ) catch return error.OutOfMemory;
    }

    pub fn cancelAuthorized(
        _: *UnsupportedRegistry,
        _: []const u8,
        _: contracts.AuthorityClaim,
    ) !void {}
};

const SupportedRegistry = struct {
    alloc: Allocator,
    tracker: WorkTracker,
    profile: *terminal_store.ProfileStore,
    /// Durable owner identity of this fx process instance, borrowed for the
    /// registry's lifetime. See `terminal_store.formatOwnerIdentity`.
    host_identity: []const u8,
    mutex: std.Io.Mutex = .init,
    sessions: [max_sessions]?*Session = @splat(null),
    references: [max_sessions]usize = @splat(0),
    recycle_cursor: usize = 0,
    /// Set once by `closeAllForExit`, under `mutex`. Later starts are refused
    /// so no terminal can outlive a clean exit of its owning process.
    exiting: bool = false,

    /// Performs no I/O. Records left by earlier processes are reconciled only
    /// when their owner session lists its terminals, never at startup.
    pub fn init(
        alloc: Allocator,
        tracker: WorkTracker,
        profile: *terminal_store.ProfileStore,
        host_identity: []const u8,
    ) SupportedRegistry {
        return .{
            .alloc = alloc,
            .tracker = tracker,
            .profile = profile,
            .host_identity = host_identity,
        };
    }

    /// Ends every terminal this process owns, without a prompt. Each live
    /// process group is hung up and given at most `exit_grace_ms` in total,
    /// then killed along with what is left in the terminal's session, and its
    /// record is marked lost so a resumed session shows it as ended. What a
    /// terminal that already ended left in its session is killed too. Backend
    /// threads are joined within `exit_join_ms`.
    ///
    /// Returns whether every backend finished, which `deinit` requires.
    /// Otherwise the registry must stay allocated until process exit.
    pub fn closeAllForExit(self: *SupportedRegistry) bool {
        const zio = io_mod.getIo();
        var pinned: [max_sessions]?*Session = @splat(null);
        self.mutex.lockUncancelable(zio);
        self.exiting = true;
        for (&self.sessions, 0..) |*entry, index| {
            const session = entry.* orelse continue;
            self.references[index] += 1;
            pinned[index] = session;
        }
        self.mutex.unlock(zio);
        defer for (pinned, 0..) |maybe_session, index| {
            const session = maybe_session orelse continue;
            self.releaseReference(index, session);
        };

        var hung_up: usize = 0;
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            if (session.hangUpForExit()) hung_up += 1;
        }
        if (hung_up != 0) {
            const grace_deadline = io_mod.milliTimestamp() + exit_grace_ms;
            while ((anyLive(&pinned) or anyExitTreeAlive(&pinned)) and
                io_mod.milliTimestamp() < grace_deadline)
            {
                io_mod.sleep(wait_poll_ns);
            }
            debug_trace.logf(
                "terminal",
                "ended {d} terminal(s) for process exit",
                .{hung_up},
            );
        }
        // A terminal that ended before the close can still have left a
        // process in its session, which its kept launcher names, so every
        // terminal gets the last step, hung up or not
        // (`tests/tla/terminal/TerminalLifecycle.tla` ExitKill).
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            session.killForExit();
        }
        const join_deadline = io_mod.milliTimestamp() + exit_join_ms;
        var finished = true;
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            if (!session.finalizeBackendBefore(join_deadline)) finished = false;
        }
        return finished;
    }

    /// Joins the backend threads that `closeAllForExit` left draining,
    /// waiting until `deadline_ms`. Returns whether every backend finished.
    /// Only tests call it: their process outlives the exit close, so they
    /// can wait for a drain that missed `exit_join_ms` and then free the
    /// registry.
    pub fn joinDrainingBackendsBefore(self: *SupportedRegistry, deadline_ms: i64) bool {
        const zio = io_mod.getIo();
        var pinned: [max_sessions]?*Session = @splat(null);
        self.mutex.lockUncancelable(zio);
        for (&self.sessions, 0..) |*entry, index| {
            const session = entry.* orelse continue;
            self.references[index] += 1;
            pinned[index] = session;
        }
        self.mutex.unlock(zio);
        defer for (pinned, 0..) |maybe_session, index| {
            const session = maybe_session orelse continue;
            self.releaseReference(index, session);
        };
        var finished = true;
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            if (!session.finalizeBackendBefore(deadline_ms)) finished = false;
        }
        return finished;
    }

    fn anyLive(pinned: *const [max_sessions]?*Session) bool {
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            if (session.isLive()) return true;
        }
        return false;
    }

    fn anyExitTreeAlive(pinned: *const [max_sessions]?*Session) bool {
        for (pinned) |maybe_session| {
            const session = maybe_session orelse continue;
            if (session.exitTreeAlive()) return true;
        }
        return false;
    }

    fn isExiting(self: *SupportedRegistry) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.exiting;
    }

    pub fn hasLiveSession(self: *SupportedRegistry) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.sessions) |maybe_session| {
            const session = maybe_session orelse continue;
            if (session.isLive()) return true;
        }
        return false;
    }

    /// Gives terminal `session_id` the notice to send once when it ends, at
    /// once when it has ended. False when no such terminal is here, so the
    /// caller ends what it holds itself.
    pub fn attachEndNotice(self: *SupportedRegistry, session_id: []const u8, notice: contracts.EndNotice) bool {
        const reference = self.find(session_id) orelse return false;
        defer self.releaseReference(reference.index, reference.session);
        reference.session.attachEndNotice(notice);
        return true;
    }

    /// The id of the notice attached to terminal `session_id` while its
    /// command runs.
    pub fn endNoticeId(self: *SupportedRegistry, session_id: []const u8) ?u64 {
        const reference = self.find(session_id) orelse return null;
        defer self.releaseReference(reference.index, reference.session);
        return reference.session.endNoticeId();
    }

    /// Sends the notice attached to terminal `session_id` now, whatever its
    /// state, as a stop asks.
    pub fn sendEndNoticeNow(self: *SupportedRegistry, session_id: []const u8) void {
        const reference = self.find(session_id) orelse return;
        defer self.releaseReference(reference.index, reference.session);
        reference.session.sendEndNoticeNow();
    }

    pub fn deinit(self: *SupportedRegistry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        var sessions = self.sessions;
        self.sessions = @splat(null);
        self.mutex.unlock(zio);

        for (&sessions) |*entry| {
            const session = entry.* orelse continue;
            session.shutdown();
        }
        for (&sessions) |*entry| {
            const session = entry.* orelse continue;
            session.deinit();
            self.alloc.destroy(session);
        }
        self.* = undefined;
    }

    pub fn executeAuthorized(
        self: *SupportedRegistry,
        request: contracts.ActionRequest,
        cancelled: *const std.atomic.Value(bool),
        partial_write: *PartialWrite,
    ) Allocator.Error!contracts.OwnedResult {
        return switch (request) {
            .start => |value| self.start(value, cancelled),
            .read => |value| self.read(value),
            .screen => |value| self.screen(value),
            .write => |value| self.write(value, cancelled, partial_write),
            .wait => |value| self.wait(value, cancelled),
            .inspect => |value| self.inspect(value),
            .list => |value| self.list(value),
            .resize => |value| self.withSession(
                .resize,
                value.session_id,
                resizeAction,
                .{value},
            ),
            .signal => |value| self.withSession(
                .signal,
                value.session_id,
                signalAction,
                .{value},
            ),
            .close => |value| self.close(value),
        };
    }

    pub fn cancelAuthorized(
        self: *SupportedRegistry,
        session_id: []const u8,
        claim: contracts.AuthorityClaim,
    ) !void {
        if (self.find(session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            try reference.session.durable.cancel_claim(
                claim,
                io_mod.milliTimestamp(),
            );
            return;
        }

        if (cancellationOpenFails(io_mod.getenv("FX_TEST_TERMINAL_FAIL_CANCELLATION_OPEN"))) {
            return error.InjectedCancellationOpenFailure;
        }
        const durable = try self.profile.open_terminal(session_id);
        defer self.profile.release_terminal(durable);
        try durable.cancel_claim(claim, io_mod.milliTimestamp());
    }

    fn read(
        self: *SupportedRegistry,
        request: contracts.ReadRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return readAction(reference.session, request) catch |err|
                self.actionError(.read, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.read, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.authorize(
            request.authority.?,
            .read,
        ) catch |err| return self.actionError(.read, request.session_id, err);
        var page = durable.read(self.alloc, request.cursor, max_read_bytes) catch |err| {
            return self.actionError(.read, request.session_id, err);
        };
        defer page.deinit(self.alloc);
        const facts = projectedFacts(durable.facts(), authorization);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .read = .{
                .session = facts,
                .output = page.output,
                .raw_range = page.range,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn inspect(
        self: *SupportedRegistry,
        request: contracts.SessionRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return inspectAction(reference.session, request) catch |err|
                self.actionError(.inspect, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.inspect, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        reachedGap(.copy_held, request.session_id);
        const authorization = durable.authorize(
            request.authority.?,
            .inspect,
        ) catch |err| return self.actionError(.inspect, request.session_id, err);
        const facts = projectedFacts(durable.facts(), authorization);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .inspect = .{
                .session = facts,
                .shell = durable.record.shell,
                .cwd = durable.record.cwd,
                .command = durable.record.command,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn screen(
        self: *SupportedRegistry,
        request: contracts.SessionRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return screenAction(reference.session, request) catch |err|
                self.actionError(.screen, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.screen, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.authorize(
            request.authority.?,
            .screen,
        ) catch |err| return self.actionError(.screen, request.session_id, err);
        return screenDurable(self.alloc, durable, authorization) catch |err|
            self.actionError(.screen, request.session_id, err);
    }

    fn close(
        self: *SupportedRegistry,
        request: contracts.CloseRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return closeAction(reference.session, request) catch |err|
                self.actionError(.close, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.close, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const now_ms = io_mod.milliTimestamp();
        requireCloseCandidate(
            request.session_id,
            durable.begin_close(request.authority.?, now_ms),
        ) catch |err| return self.actionError(.close, request.session_id, err);
        durable.finish_close(now_ms) catch |err| {
            return self.actionError(.close, request.session_id, err);
        };
        var facts = durable.facts();
        facts.next_actions = .{};
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .close = .{
                .session = facts,
                .policy = request.policy,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn start(
        self: *SupportedRegistry,
        request: contracts.StartRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        if (!isSupported()) {
            return self.failure(.start, .unsupported_host, null);
        }
        const persistence = request.persistence orelse
            return self.failure(.start, .authority_denied, null);

        const session_id = try session_layout.generateTerminalSessionId(self.alloc);
        var session_id_owned = true;
        defer if (session_id_owned) self.alloc.free(session_id);
        // The record is on disk before the registry can find the session, so
        // no other call of this process may see the id until this call returns.
        const in_flight = try self.profile.begin_start(session_id);
        var mark_handed_over = false;
        defer if (!mark_handed_over) self.profile.end_start(in_flight);
        const session = try self.alloc.create(Session);
        var session_owned = true;
        defer if (session_owned) self.alloc.destroy(session);
        session.* = Session.init(
            self.alloc,
            self.tracker,
            self.profile,
            self.host_identity,
            session_id,
            request,
            persistence,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf(
                "terminal_host",
                "durable session start rejected err={s}",
                .{@errorName(err)},
            );
            return self.failure(
                .start,
                switch (err) {
                    error.CapacityExceeded => .capacity_exceeded,
                    error.MissingLoginShell => .shell_unavailable,
                    error.RelativeShellPath,
                    error.UnsupportedShell,
                    => .invalid_request,
                    else => .authority_denied,
                },
                null,
            );
        };
        session_id_owned = false;
        reachedGap(.record_saved, session.id);
        self.profile.register_resident(&session.durable) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "resident registration failed id={s} err={s}",
                .{ session.id, @errorName(err) },
            );
            session.deinitUnlaunched();
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.start, .startup_failed, null);
        };
        reachedGap(.resident_registered, session.id);

        const slot = self.reserve(session) orelse {
            session.deinitUnlaunched();
            return self.failure(
                .start,
                if (self.isExiting()) .cancelled else .capacity_exceeded,
                null,
            );
        };
        defer self.releaseReference(slot.index, session);
        if (slot.evicted) |evicted| {
            evicted.deinit();
            self.alloc.destroy(evicted);
        }
        session_owned = false;

        session.markLive();
        session.launch(request) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "session launch failed id={s} err={s}",
                .{ session.id, @errorName(err) },
            );
            self.removeOwned(slot.index, session);
            if (!session.child_released) {
                session.durable.rollback_unreleased_start() catch |rollback_err| {
                    debug_trace.logf(
                        "terminal_host",
                        "unreleased start rollback failed id={s} err={s}",
                        .{ session.id, @errorName(rollback_err) },
                    );
                };
            }
            session.deinit();
            self.alloc.destroy(session);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.start, launchFailureCode(err), null);
        };
        // A start that raced `closeAllForExit` must not outlive it.
        if (self.isExiting()) {
            _ = session.hangUpForExit();
            session.killForExit();
        }
        reachedGap(.launched, session.id);

        const condition = request.return_when orelse .started;
        const ceiling = request.wait_ceiling_ms orelse 5_000;
        const outcome = session.waitFor(condition, ceiling, cancelled) catch {
            const code = session.startFailureCode();
            session.finalizeBackend();
            return self.failure(.start, code, session.id);
        };
        if (returnOutcomeIsTerminal(outcome)) session.finalizeBackend();
        const result = try session.startResult(outcome, .{
            .actor = persistence.grant.actor,
            .controls = persistence.grant.controls,
        });
        mark_handed_over = request.retain_in_flight;
        return result;
    }

    fn write(
        self: *SupportedRegistry,
        request: contracts.WriteRequest,
        cancelled: *const std.atomic.Value(bool),
        partial_write: *PartialWrite,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return writeAction(reference.session, request, cancelled, partial_write) catch |err| {
                return self.actionError(.write, request.session_id, err);
            };
        }
        if (request.lease != .release) {
            return self.failure(.write, .session_not_found, request.session_id);
        }
        if (cancelled.load(.acquire)) {
            return self.failure(.write, .cancelled, request.session_id);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.write, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.release_write_lease(
            request.authority.?,
            io_mod.milliTimestamp(),
        ) catch |err| return self.actionError(.write, request.session_id, err);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .write = .{
                .session = projectedFacts(durable.facts(), authorization),
                .accepted_bytes = 0,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn wait(
        self: *SupportedRegistry,
        request: contracts.WaitRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        const reference = self.find(request.session_id) orelse {
            if (request.return_when != .exit) {
                return self.failure(.wait, .session_not_found, request.session_id);
            }
            const durable = self.profile.open_terminal(request.session_id) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.failure(.wait, .session_not_found, request.session_id);
            };
            defer self.profile.release_terminal(durable);
            const authorization = durable.authorize(
                request.authority.?,
                .wait,
            ) catch |err| return self.actionError(.wait, request.session_id, err);
            const outcome = durable.termination_outcome() orelse
                return self.failure(.wait, .session_not_found, request.session_id);
            return contracts.OwnedResult.init(
                self.alloc,
                .{ .success = .{ .wait = .{
                    .session = projectedFacts(durable.facts(), authorization),
                    .outcome = outcome,
                } } },
            ) catch return error.OutOfMemory;
        };
        defer self.releaseReference(reference.index, reference.session);
        const authorization = reference.session.durable.begin_wait(
            request.authority.?,
            io_mod.milliTimestamp(),
        ) catch |err| return self.actionError(.wait, request.session_id, err);
        const outcome = reference.session.waitFor(
            request.return_when,
            request.safety_ceiling_ms,
            cancelled,
        ) catch {
            reference.session.durable.finish_wait(
                authorization.actor,
                false,
                io_mod.milliTimestamp(),
            ) catch {};
            reference.session.finalizeBackend();
            return self.failure(
                .wait,
                .session_lost,
                request.session_id,
            );
        };
        if (returnOutcomeIsTerminal(outcome)) {
            reference.session.finalizeBackend();
        }
        reference.session.durable.finish_wait(
            authorization.actor,
            outcome == .cancelled,
            io_mod.milliTimestamp(),
        ) catch |err| return self.actionError(.wait, request.session_id, err);
        return reference.session.waitResult(outcome, authorization);
    }

    fn withSession(
        self: *SupportedRegistry,
        comptime action: contracts.Action,
        session_id: []const u8,
        comptime operation: anytype,
        args: anytype,
    ) Allocator.Error!contracts.OwnedResult {
        const reference = self.find(session_id) orelse
            return self.failure(action, .session_not_found, session_id);
        defer self.releaseReference(reference.index, reference.session);
        return @call(.auto, operation, .{reference.session} ++ args) catch |err| {
            return self.actionError(action, session_id, err);
        };
    }

    fn actionError(
        self: *SupportedRegistry,
        action: contracts.Action,
        session_id: []const u8,
        err: anyerror,
    ) Allocator.Error!contracts.OwnedResult {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf(
            "terminal_host",
            "session action failed action={s} id={s} err={s}",
            .{ @tagName(action), session_id, @errorName(err) },
        );
        return self.failure(
            action,
            switch (err) {
                error.InvalidCursor,
                error.MissingJournalSegment,
                error.CorruptJournalSegment,
                => .cursor_gap,
                error.CapacityExceeded, error.MonitorStateTooLarge => .capacity_exceeded,
                error.ScreenMissing,
                error.ScreenCorrupt,
                error.ScreenUnsupported,
                error.ScreenRetentionEvicted,
                error.ScreenRawGap,
                error.ScreenResizeUncheckpointed,
                => .screen_unavailable,
                error.InvalidLifecycle, error.ProcessIdentityUnavailable => .invalid_lifecycle,
                error.AuthorityRevoked,
                error.ControlDenied,
                error.ActorRoleMismatch,
                error.PrincipalMismatch,
                error.StaleAuthorityGeneration,
                error.InvalidHolderProof,
                error.InvalidAuthorityClaim,
                error.OwnerCatalogAuthorityNotFound,
                error.OwnerCatalogProofNotFound,
                error.InvalidAuthorityRecord,
                error.ProbeAuthorityDenied,
                error.ProbeCwdChanged,
                => .authority_denied,
                error.TerminalAuthorityRetired => .authority_retired,
                error.LeaseConflict => .lease_conflict,
                error.Cancelled => .cancelled,
                else => .invalid_request,
            },
            session_id,
        );
    }

    fn list(
        self: *SupportedRegistry,
        filters: contracts.ListFilters,
    ) Allocator.Error!contracts.OwnedResult {
        const owner_authority = filters.owner_authority.?;
        self.reconcileOwner(owner_authority) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.actionError(
                .list,
                owner_authority.principal.durable_session_id,
                err,
            );
        };
        var catalog = self.profile.ownerCatalog(owner_authority) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.actionError(
                .list,
                owner_authority.principal.durable_session_id,
                err,
            );
        };
        defer catalog.deinit();
        var facts: std.ArrayList(contracts.SessionFacts) = .empty;
        defer facts.deinit(self.alloc);
        for (catalog.entries.items) |entry| {
            if (filters.task_id) |task_id| {
                if (!std.mem.eql(
                    u8,
                    task_id,
                    owner_authority.principal.durable_session_id,
                )) continue;
            }
            if (filters.workspace_root) |root| {
                if (!std.mem.eql(u8, root, entry.workspace_root)) continue;
            }
            if (filters.lifecycle) |lifecycle| {
                if (lifecycle != entry.facts.lifecycle) continue;
            }
            if (filters.backend) |backend| {
                if (backend != entry.facts.backend) continue;
            }
            facts.append(
                self.alloc,
                projectedFacts(entry.facts, entry.authorization),
            ) catch return error.OutOfMemory;
        }
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .list = .{ .sessions = facts.items } } },
        ) catch return error.OutOfMemory;
    }

    /// Records the terminals of this owner's earlier, now gone, fx process
    /// instances as lost and finishes their interrupted closes. Terminals of a
    /// running instance, including this one, are left untouched.
    fn reconcileOwner(
        self: *SupportedRegistry,
        claim: contracts.OwnerCatalogAuthorityClaim,
    ) !void {
        var recovered = try self.profile.reconcileOwner(
            claim,
            io_mod.milliTimestamp(),
        );
        defer recovered.deinit();
        for (recovered.sessions.items) |*durable| {
            if (!(try durable.close_cleanup_pending())) continue;
            switch (try finalizeRecoveredClose(
                self.alloc,
                self.profile.process_provider,
                durable.record,
            )) {
                .finished => try durable.finish_close(io_mod.milliTimestamp()),
                .pending => {},
            }
        }
    }

    const Reservation = struct {
        index: usize,
        evicted: ?*Session,
    };

    const SessionReference = struct {
        index: usize,
        session: *Session,
    };

    /// Gives `session` a free slot, or else the slot of a terminal that has
    /// gone. A gone terminal that keeps its launcher holds its slot until the
    /// launcher is collected, so when no slot is left, the kept launchers are
    /// settled once and the slots looked at again.
    fn reserve(
        self: *SupportedRegistry,
        session: *Session,
    ) ?Reservation {
        if (self.reserveListed(session)) |reservation| return reservation;
        self.settleKeptLaunchers();
        return self.reserveListed(session);
    }

    /// Collects each kept launcher of an unused terminal whose session has
    /// emptied since. Listing a session's processes is slow, so it runs
    /// outside `mutex`, with each such terminal pinned.
    fn settleKeptLaunchers(self: *SupportedRegistry) void {
        const zio = io_mod.getIo();
        var pinned: [max_sessions]?*Session = @splat(null);
        self.mutex.lockUncancelable(zio);
        if (!self.exiting) {
            for (&self.sessions, 0..) |*entry, index| {
                const session = entry.* orelse continue;
                if (self.references[index] != 0 or !session.keepsEndedLauncher()) continue;
                self.references[index] += 1;
                pinned[index] = session;
            }
        }
        self.mutex.unlock(zio);
        for (pinned, 0..) |maybe_session, index| {
            const session = maybe_session orelse continue;
            session.settleKeptLauncher();
            self.releaseReference(index, session);
        }
    }

    fn reserveListed(
        self: *SupportedRegistry,
        session: *Session,
    ) ?Reservation {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.exiting) return null;
        for (&self.sessions, 0..) |*entry, index| {
            if (entry.* != null) continue;
            entry.* = session;
            self.references[index] = 1;
            return .{ .index = index, .evicted = null };
        }
        for (0..max_sessions) |offset| {
            const index = (self.recycle_cursor + offset) % max_sessions;
            if (self.references[index] != 0) continue;
            const candidate = self.sessions[index].?;
            if (!candidate.isRecyclable()) continue;
            self.sessions[index] = session;
            self.references[index] = 1;
            self.recycle_cursor = (index + 1) % max_sessions;
            return .{ .index = index, .evicted = candidate };
        }
        return null;
    }

    fn removeOwned(
        self: *SupportedRegistry,
        index: usize,
        session: *Session,
    ) void {
        const zio = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(zio);
            if (self.sessions[index] == session and
                self.references[index] == 1)
            {
                self.sessions[index] = null;
                self.references[index] = 0;
                self.mutex.unlock(zio);
                return;
            }
            self.mutex.unlock(zio);
            io_mod.sleep(wait_poll_ns);
        }
    }

    fn find(
        self: *SupportedRegistry,
        session_id: []const u8,
    ) ?SessionReference {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.sessions, 0..) |entry, index| {
            const session = entry orelse continue;
            if (std.mem.eql(u8, session.id, session_id)) {
                self.references[index] += 1;
                return .{ .index = index, .session = session };
            }
        }
        return null;
    }

    fn releaseReference(
        self: *SupportedRegistry,
        index: usize,
        session: *Session,
    ) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.sessions[index] != session) return;
        std.debug.assert(self.references[index] > 0);
        self.references[index] -= 1;
    }

    fn failure(
        self: *SupportedRegistry,
        action: contracts.Action,
        code: contracts.StructuredErrorCode,
        session_id: ?[]const u8,
    ) Allocator.Error!contracts.OwnedResult {
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .failure = .{
                .action = action,
                .code = code,
                .session_id = session_id,
            } },
        ) catch return error.OutOfMemory;
    }
};

const RecoveredClose = enum { finished, pending };

/// Ends what a recovered terminal left running, and says whether its close can
/// finish. A process that cannot be read, such as a root-owned one on macOS,
/// is never signalled and never taken for gone, so the close stays pending and
/// the next `list` tries again. The same holds when the signal finds the process
/// unreadable, or reaches none of it. It is no error: `list` goes on working.
fn finalizeRecoveredClose(
    alloc: Allocator,
    process_provider: process_provider_mod.Provider,
    record: terminal_store.Record,
) !RecoveredClose {
    const pid = record.pid orelse return .finished;
    const token_text = record.process_token orelse return .finished;
    const token = process_identity.ProcessInstanceToken.parse(token_text) catch
        return error.ProcessIdentityUnavailable;
    switch (process_provider.matchToken(alloc, pid, token)) {
        .missing, .mismatched => return .finished,
        .unavailable => return keepRecoveredClosePending(record.session_id, "process_identity_unavailable"),
        .matched => {},
    }
    process_provider.signalProcess(alloc, pid, token) catch |err| switch (err) {
        error.ProcessIdentityMismatch, error.ProcessNotFound => return .finished,
        error.ProcessIdentityUnavailable => return keepRecoveredClosePending(record.session_id, "process_identity_unavailable"),
        error.ProcessIdentityIndeterminate => return keepRecoveredClosePending(record.session_id, "process_identity_indeterminate"),
        else => return err,
    };
    return .finished;
}

fn keepRecoveredClosePending(session_id: []const u8, reason: []const u8) RecoveredClose {
    debug_trace.logf(
        "terminal_store",
        "recovered close kept pending id={s} reason={s}",
        .{ session_id, reason },
    );
    return .pending;
}

fn requireCloseCandidate(
    session_id: []const u8,
    outcome: terminal_store.CloseCommitOutcome,
) !void {
    switch (outcome) {
        .previous => |err| return err,
        .candidate => |deferred| if (deferred) |err| {
            debug_trace.logf(
                "terminal_store",
                "committed close reconciliation deferred id={s} err={s}",
                .{ session_id, @errorName(err) },
            );
        },
        .indeterminate => |err| {
            debug_trace.logf(
                "terminal_store",
                "close intent indeterminate id={s} err={s}",
                .{ session_id, @errorName(err) },
            );
            return err;
        },
    }
}

const SignalTarget = struct {
    pid: std.posix.pid_t,
    token: process_identity.ProcessInstanceToken,
};

const ProcessGroupDelivery = enum {
    delivered,
    missing,
    failed,
};

const Session = struct {
    alloc: Allocator,
    tracker: WorkTracker,
    id: []u8,
    shell: []u8,
    cwd: []u8,
    command: ?[]u8,
    startup_match: ?[]u8,
    startup_match_seen: bool = false,
    dimensions: contracts.Dimensions,
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    lifecycle: contracts.Lifecycle = .starting,
    last_output_ms: i64,
    child_pid: ?std.posix.pid_t = null,
    child_token: ?process_identity.ProcessInstanceToken = null,
    term: ?std.process.Child.Term = null,
    shell_ready_seen: bool = false,
    start_failure: ?contracts.StructuredErrorCode = null,
    master_fd: ?std.posix.fd_t = null,
    /// The host's handle on the launcher, until `reapLauncher` collects it. An
    /// ended launcher is kept uncollected on purpose, see `awaitLauncherEnd`.
    launcher: ?std.process.Child = null,
    /// The launcher's entry in the process door's list, until it is collected.
    launcher_slot: ?process_group.Slot = null,
    /// Set under `mutex` once the control thread has seen the launcher end.
    /// Only then may `reapLauncher` collect it.
    launcher_ended: bool = false,
    /// Set under `mutex` once the exit close has ended what was left in the
    /// terminal's session. Only the exit close sets it.
    exit_swept: bool = false,
    control_file: ?std.Io.File = null,
    liveness_file: ?std.Io.File = null,
    output_thread: ?std.Thread = null,
    control_thread: ?std.Thread = null,
    timeout_thread: ?std.Thread = null,
    timeout_done: std.Io.Event = .unset,
    timeout_at_ms: ?i64 = null,
    output_done: std.Io.Event = .unset,
    output_active: std.atomic.Value(bool) = .init(false),
    /// Set by a start whose control thread did not start, to end the output
    /// thread before it closes the terminal.
    output_stop: std.atomic.Value(bool) = .init(false),
    command_boundary_requested: std.atomic.Value(bool) = .init(false),
    command_boundary_done: std.Io.Event = .unset,
    command_start_cursor: ?contracts.RawCursor = null,
    backend_done: std.Io.Event = .unset,
    backend_join_mutex: std.Io.Mutex = .init,
    backend_started: bool = false,
    live_counted: bool = false,
    input_quiesced: bool = false,
    /// What the shell tool attached after the start (`attachEndNotice`),
    /// sent once when this terminal ends or goes. Guarded by `mutex`.
    end_notice: ?contracts.EndNotice = null,
    /// The launcher reported that the command ended, though its output may
    /// still drain: a child that holds the terminal can keep it open long
    /// after. The end notice goes then. Guarded by `mutex`.
    command_ended: bool = false,
    close_committed: bool = false,
    /// Set when the owning fx process ends this terminal on exit. Its record
    /// is then marked lost instead of exited, which a resume reports as
    /// ended when fx exited.
    ending_with_owner: bool = false,
    /// The process tree recorded when the owner's exit hangs this terminal
    /// up, so processes outside the shell's process group can be killed
    /// after the shell itself exits. Used only by the exit path, under
    /// `exit_mutex`.
    exit_tree: ?process_tree.Tracker = null,
    /// Held by each step of ending this terminal with its owner
    /// (`hangUpForExit`, `exitTreeAlive`, `killForExit`) for the whole step,
    /// and by `reapLauncher` while it collects the launcher.
    /// Two closers can end one terminal at once: a start that raced
    /// `closeAllForExit`, and two exit closes, such as `closeEveryTerminal`
    /// while `closeOwnedTerminals` runs. So one closer at a time uses
    /// `exit_tree` and sweeps the launcher's session, no collect frees the
    /// launcher's pid while a sweep relies on it, and each step is one step,
    /// as `tests/tla/terminal/TerminalLifecycle.tla` ExitHangup, ExitKill and
    /// ExitSweep take it. No step waits for the control thread, which takes it
    /// to collect. Taken before `mutex`, never while `mutex` is held.
    exit_mutex: std.Io.Mutex = .init,
    /// The launcher, as it was when it started. It leads the terminal's
    /// session, and the exit path ends what is left in that session only
    /// while this identity still matches the process at its pid. The host
    /// keeps an ended launcher uncollected until its session is empty, so the
    /// pid stays the launcher's (`awaitLauncherEnd`).
    launcher_target: ?SignalTarget = null,
    engine: terminal_engine.Grid,
    screen_available: bool = true,
    durable: terminal_store.DurableSession,
    workspace_root: []u8,
    child_released: bool = false,

    fn init(
        alloc: Allocator,
        tracker: WorkTracker,
        profile: *terminal_store.ProfileStore,
        host_identity: []const u8,
        id: []u8,
        request: contracts.StartRequest,
        persistence: contracts.StartPersistence,
    ) !Session {
        var login_shell_buffer: [4096]u8 = undefined;
        const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
        const invocation = try shell_resolver.resolve(configured, request.shell);
        const shell = try alloc.dupe(u8, invocation.path);
        errdefer alloc.free(shell);
        const cwd = try alloc.dupe(u8, request.cwd);
        errdefer alloc.free(cwd);
        const workspace_root = try alloc.dupe(
            u8,
            persistence.grant.principal.workspace_root,
        );
        errdefer alloc.free(workspace_root);
        const command = if (request.command) |value|
            try alloc.dupe(u8, value)
        else
            null;
        errdefer if (command) |value| alloc.free(value);
        const startup_match = if (request.return_when) |condition|
            switch (condition) {
                .match => |pattern| try alloc.dupe(u8, pattern),
                .started, .exit, .quiet => null,
            }
        else
            null;
        errdefer if (startup_match) |value| alloc.free(value);
        const dimensions = request.dimensions orelse default_dimensions;
        var engine = try terminal_engine.Grid.init(
            alloc,
            dimensions.columns,
            dimensions.rows,
        );
        errdefer engine.deinit();
        const now_ms = io_mod.milliTimestamp();
        const durable = try terminal_store.DurableSession.create(profile, .{
            .session_id = id,
            .host_identity = host_identity,
            .shell = shell,
            .cwd = cwd,
            .command = command,
            .timeout_ms = request.timeout_ms,
            .backend = request.backend,
            .dimensions = dimensions,
            .persistence = persistence,
            .now_ms = now_ms,
        });
        return .{
            .alloc = alloc,
            .tracker = tracker,
            .id = id,
            .shell = shell,
            .cwd = cwd,
            .command = command,
            .startup_match = startup_match,
            .dimensions = dimensions,
            .last_output_ms = now_ms,
            .engine = engine,
            .durable = durable,
            .workspace_root = workspace_root,
        };
    }

    fn deinitUnlaunched(self: *Session) void {
        self.engine.deinit();
        self.durable.deinit();
        if (self.startup_match) |pattern| self.alloc.free(pattern);
        if (self.command) |command| self.alloc.free(command);
        self.alloc.free(self.cwd);
        self.alloc.free(self.workspace_root);
        self.alloc.free(self.shell);
        self.alloc.free(self.id);
        self.* = undefined;
    }

    fn launch(self: *Session, request: contracts.StartRequest) !void {
        switch (request.backend) {
            .native => try self.launchNative(request),
            // Only records written by earlier fx versions name tmux.
            .tmux => return error.UnsupportedBackend,
        }
    }

    fn startTimeoutWatcher(self: *Session) !void {
        if (self.timeout_thread != null or self.timeout_at_ms == null or
            self.timeout_done.isSet()) return;
        self.timeout_thread = try std.Thread.spawn(.{}, timeoutMain, .{self});
    }

    fn stopTimeoutWatcher(self: *Session) void {
        self.timeout_done.set(io_mod.getIo());
        if (self.timeout_thread) |thread| {
            thread.join();
            self.timeout_thread = null;
        }
    }

    fn timeoutMain(self: *Session) void {
        const deadline_ms = self.timeout_at_ms orelse return;
        while (!self.timeout_done.isSet()) {
            const now_ms = io_mod.milliTimestamp();
            if (now_ms >= deadline_ms) break;
            const remaining_ms = deadline_ms - now_ms;
            self.timeout_done.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(remaining_ms),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
        }
        if (self.timeout_done.isSet()) return;

        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle != .starting and self.lifecycle != .running) {
            self.mutex.unlock(zio);
            return;
        }
        self.mutex.unlock(zio);
        self.durable.mark_timed_out(io_mod.milliTimestamp()) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "terminal timeout persistence failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
        };
        if (!self.killTerminal()) self.markLost();
    }

    fn launchNative(self: *Session, request: contracts.StartRequest) !void {
        const pinned = pinnedShell(request.shell, self.shell);
        var invocation = try shell_resolver.resolve(null, pinned);

        var nonce_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&nonce_bytes);
        const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
        var path_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&path_bytes);
        const path_suffix = std.fmt.bytesToHex(path_bytes, .lower);
        const control_path = try self.alloc.print(
            "/tmp/fx-terminal-{s}.sock",
            .{path_suffix},
        );
        defer self.alloc.free(control_path);
        const bootstrap_path = try self.alloc.print(
            "/tmp/fx-terminal-{s}.bootstrap",
            .{path_suffix},
        );
        defer self.alloc.free(bootstrap_path);
        const command_path = if (request.command != null)
            try self.alloc.print(
                "/tmp/fx-terminal-{s}.command",
                .{path_suffix},
            )
        else
            null;
        defer if (command_path) |path| self.alloc.free(path);

        const executable = try self_exe.pathForPeerReexec(self.alloc);
        defer self.alloc.free(executable);
        const path_restore = if (!pinned.executable.clean_start)
            if (io_mod.getenv("PATH")) |inherited|
                try shell_resolver.formatPathResetRestore(self.alloc, inherited)
            else
                null
        else
            null;
        defer if (path_restore) |snippet| self.alloc.free(snippet);
        const shell_kind = shell_resolver.shellKind(invocation.path) orelse return error.UnsupportedShell;
        var bootstrap = try shell_resolver.buildBootstrapWithPathRestore(
            self.alloc,
            shell_kind,
            executable,
            control_path,
            &nonce,
            command_path,
            request.identity,
            request.environment,
            path_restore,
        );
        defer self.alloc.free(bootstrap);
        const source_command = try shell_resolver.buildSourceCommand(
            self.alloc,
            bootstrap_path,
        );
        defer self.alloc.free(source_command);
        if (request.command != null) invocation.setCommand(source_command);

        const pty = try openPty();
        var master_open = true;
        errdefer if (master_open) closeFd(pty.master);
        var slave_open = true;
        defer if (slave_open) closeFd(pty.slave);
        try resizeFd(pty.slave, self.dimensions);
        if (request.command == null) try setEcho(pty.slave, false);

        const helper_argv = [_][]const u8{ executable, launcher_mode };
        const slave_file = std.Io.File{
            .handle = pty.slave,
            .flags = .{ .nonblocking = false },
        };
        // The launcher and the shell it starts take this environment. The
        // user's startup files run in that shell before the bootstrap, so it
        // never gets the `fx mcp call` access an outer fx's command gave this
        // fx (`child_env.removeBridgeNames`), nor fx's secrets under the
        // agent's rule; a startup file can still set one again.
        var environment = try io_mod.cloneEnvironMap(self.alloc);
        defer environment.deinit();
        child_env.removeBridgeNames(&environment, .{ .identity = experiments.on(.child_cooperation) });
        _ = env_secrets.removeFrom(&environment);
        // The launcher makes its own session; the door lists it as a
        // terminal's launcher until `reapLauncher` or `deinit` collects it.
        // No signal from fx reaches it: a close ends the terminal by its own
        // stop (`client.closeEveryTerminal`), which then collects it
        // (`tests/tla/recovery/HeadlessClose.tla` StopsByKind).
        const spawned = try process_group.spawn(io_mod.getIo(), .{
            .argv = &helper_argv,
            .environ_map = &environment,
            .stdin = .pipe,
            .stdout = .{ .file = slave_file },
            .stderr = .pipe,
        }, .{ .terminal = true });
        var child = spawned.child;
        var child_owned = true;
        errdefer if (child_owned) {
            child.kill(io_mod.getIo());
            process_group.release(spawned.slot);
        };
        self.recordLauncher(child.id);
        closeFd(pty.slave);
        slave_open = false;

        var config_output: std.Io.Writer.Allocating = .init(self.alloc);
        defer config_output.deinit();
        var config = LauncherConfig{
            .argv = invocation.argv(),
            .cwd = request.cwd,
            .dimensions = self.dimensions,
            .control_path = control_path,
            .control_nonce = &nonce,
            .bootstrap_path = bootstrap_path,
            .bootstrap = bootstrap,
            .command_path = command_path,
            .command = request.command,
        };
        try std.json.Stringify.value(config, .{}, &config_output.writer);
        if (config_output.written().len > launcher_config_bytes) {
            if (path_restore) |snippet| {
                debug_trace.logf(
                    "terminal_host",
                    "native session dropped path restore bytes={d} config_bytes={d}",
                    .{ snippet.len, config_output.written().len },
                );
                // Allocate before freeing `bootstrap` so OOM never double-frees in `defer`.
                const plain = try shell_resolver.buildBootstrapWithPathRestore(
                    self.alloc,
                    shell_kind,
                    executable,
                    control_path,
                    &nonce,
                    command_path,
                    request.identity,
                    request.environment,
                    null,
                );
                self.alloc.free(bootstrap);
                bootstrap = plain;
                config.bootstrap = bootstrap;
                config_output.clearRetainingCapacity();
                try std.json.Stringify.value(config, .{}, &config_output.writer);
            }
        }
        if (config_output.written().len > launcher_config_bytes) {
            return error.LauncherConfigTooLarge;
        }
        var length_bytes: [4]u8 = undefined;
        std.mem.writeInt(
            u32,
            &length_bytes,
            @intCast(config_output.written().len),
            .little,
        );

        var input = child.stdin orelse return error.LauncherInputMissing;
        child.stdin = null;
        var input_open = true;
        errdefer if (input_open) input.close(io_mod.getIo());
        try input.writeStreamingAll(io_mod.getIo(), &length_bytes);
        try input.writeStreamingAll(io_mod.getIo(), config_output.written());

        var control = child.stderr orelse return error.LauncherControlMissing;
        child.stderr = null;
        var control_open = true;
        errdefer if (control_open) control.close(io_mod.getIo());
        const prepared = readControlFile(control) catch
            return error.LauncherNotPrepared;
        if (prepared.kind != .prepared) return error.LauncherNotPrepared;
        // The launcher starts the shell only once it is released, so the
        // setup waits in the terminal's input. Only this start holds the
        // terminal now: once the backend runs, it can close it at any time.
        if (request.command == null) try writeAllFd(pty.master, source_command, true);

        self.publishLaunched(.{
            .master_fd = pty.master,
            .launcher = child,
            .launcher_slot = spawned.slot,
            .control_file = control,
        });
        master_open = false;
        child_owned = false;
        control_open = false;
        try self.startBackend();
        if (builtin.is_test) if (test_after_backend_start) |hook| hook(child.id.?, &self.backend_done);
        input_open = false;
        try self.releaseLauncher(input);
        self.child_released = true;
    }

    /// What a start hands to the session once its launcher is prepared.
    const Launched = struct {
        master_fd: std.posix.fd_t,
        launcher: std.process.Child,
        launcher_slot: ?process_group.Slot,
        control_file: std.Io.File,
    };

    /// Stores what the start hands over, under the locks the backend clears
    /// the terminal's files by. The session is listed before it launches, so
    /// an exit close that raced the start can read the entry already
    /// (`holdsUncollectedLauncher`), which it does under `mutex`.
    fn publishLaunched(self: *Session, launched: Launched) void {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.master_fd = launched.master_fd;
        self.control_file = launched.control_file;
        self.launcher = launched.launcher;
        self.launcher_slot = launched.launcher_slot;
    }

    /// Starts the terminal's backend threads: the output thread, and the
    /// control thread under `backend_join_mutex`, so an exit close that joins
    /// the backend (`finalizeBackend`) finds it started only with the thread
    /// it must join.
    fn startBackend(self: *Session) !void {
        const zio = io_mod.getIo();
        self.output_active.store(true, .release);
        self.output_thread = std.Thread.spawn(.{}, outputMain, .{self}) catch |err| {
            self.output_active.store(false, .release);
            return err;
        };
        errdefer {
            // The output thread reads the terminal until it stops, and a
            // closed fd's number can name another file at once.
            self.output_stop.store(true, .release);
            self.output_thread.?.join();
            self.output_thread = null;
            self.write_mutex.lockUncancelable(zio);
            self.mutex.lockUncancelable(zio);
            const master_fd = self.master_fd;
            self.master_fd = null;
            self.mutex.unlock(zio);
            self.write_mutex.unlock(zio);
            if (builtin.is_test) if (test_before_failed_start_closes_terminal) |hook| hook(self);
            if (master_fd) |fd| closeFd(fd);
        }
        self.backend_join_mutex.lockUncancelable(zio);
        defer self.backend_join_mutex.unlock(zio);
        if (builtin.is_test and test_fail_control_thread_start) return error.ThreadQuotaExceeded;
        self.control_thread = try std.Thread.spawn(.{}, controlMain, .{self});
        self.backend_started = true;
    }

    fn masterFd(self: *Session) ?std.posix.fd_t {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.master_fd;
    }

    fn controlFile(self: *Session) ?std.Io.File {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.control_file;
    }

    /// Hands the launcher's input to the session as its liveness pipe and
    /// releases the launcher through it. Both happen under `write_mutex`, so
    /// no close of the pipe (`closeLiveness`) comes between them. When the
    /// write fails, the session still holds the pipe and closes it.
    fn releaseLauncher(self: *Session, input: std.Io.File) !void {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        self.liveness_file = input;
        self.mutex.unlock(zio);
        try input.writeStreamingAll(zio, &.{1});
    }

    /// Keeps the launcher's identity while it still waits for its
    /// configuration. Without it, the exit path ends nothing in its session.
    fn recordLauncher(self: *Session, launcher_pid: ?std.posix.pid_t) void {
        const pid = launcher_pid orelse return;
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.mem.print(&pid_buffer, "{d}", .{pid}) catch return;
        const token = self.durable.profile.process_provider.captureToken(
            self.alloc,
            pid_text,
        ) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "terminal launcher identity unavailable id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            return;
        };
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.launcher_target = .{ .pid = pid, .token = token };
        self.mutex.unlock(zio);
        self.launcherEvent(.started, pid);
    }

    fn deinit(self: *Session) void {
        self.shutdown();
        if (self.exit_tree) |*tree| {
            tree.deinit();
            self.exit_tree = null;
        }
        self.stopTimeoutWatcher();
        if (self.backend_started) {
            self.finalizeBackend();
        } else {
            if (self.output_thread) |thread| thread.join();
            if (self.master_fd) |fd| closeFd(fd);
            if (self.control_file) |file| file.close(io_mod.getIo());
            if (self.liveness_file) |file| file.close(io_mod.getIo());
        }
        self.reapLauncher();
        // A launcher that is still here was not seen to end, so end it.
        if (self.launcher) |*child| {
            if (child.id != null) child.kill(io_mod.getIo());
        }
        self.sendEndNoticeNow();
        self.releaseLauncherSlot();
        self.markNotLive();
        self.deinitUnlaunched();
    }

    fn shutdown(self: *Session) void {
        self.timeout_done.set(io_mod.getIo());
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const running = self.lifecycle == .starting or self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (running) _ = self.killTerminal();
        self.closeLiveness();
    }

    fn finalizeBackend(self: *Session) void {
        const zio = io_mod.getIo();
        self.backend_join_mutex.lockUncancelable(zio);
        defer self.backend_join_mutex.unlock(zio);
        if (!self.backend_started) return;
        self.backend_done.waitUncancelable(zio);
        self.stopTimeoutWatcher();
        if (self.control_thread) |thread| {
            thread.join();
            self.control_thread = null;
        }
        self.backend_started = false;
        self.durable.release_completed_handles();
    }

    /// `finalizeBackend` bounded by `deadline_ms`. Returns false, leaving the
    /// backend threads running, when output has not ended by then, for
    /// example because a process that left the terminal still holds its PTY.
    fn finalizeBackendBefore(self: *Session, deadline_ms: i64) bool {
        const zio = io_mod.getIo();
        self.backend_join_mutex.lockUncancelable(zio);
        const started = self.backend_started;
        self.backend_join_mutex.unlock(zio);
        if (!started) return true;
        const remaining_ms = deadline_ms - io_mod.milliTimestamp();
        if (remaining_ms > 0) {
            self.backend_done.waitTimeout(zio, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(remaining_ms),
            } }) catch {};
        }
        if (!self.backend_done.isSet()) {
            debug_trace.logf(
                "terminal",
                "terminal backend still draining at exit id={s}",
                .{self.id},
            );
            return false;
        }
        self.finalizeBackend();
        return true;
    }

    fn isLive(self: *Session) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.lifecycle == .starting or self.lifecycle == .running;
    }

    /// Keeps `notice` until this terminal ends, or sends it at once when it
    /// has ended already. The shell tool attaches one per start, after the
    /// start returns.
    fn attachEndNotice(self: *Session, notice: contracts.EndNotice) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        std.debug.assert(self.end_notice == null);
        self.end_notice = notice;
        self.mutex.unlock(zio);
        self.sendEndNoticeIfEnded();
    }

    /// The id of the notice attached to this terminal while its command runs.
    fn endNoticeId(self: *Session) ?u64 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.commandEndedLocked()) return null;
        const notice = self.end_notice orelse return null;
        return notice.id;
    }

    fn commandEndedLocked(self: *const Session) bool {
        return self.command_ended or (self.lifecycle != .starting and self.lifecycle != .running);
    }

    /// Records the launcher's report that the command ended and sends the
    /// end notice, before the terminal's output has drained.
    fn markCommandEnded(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.command_ended = true;
        self.mutex.unlock(zio);
        self.sendEndNoticeIfEnded();
    }

    /// Sends the attached notice, once, when the command no longer runs.
    /// Each path that ends a terminal calls it after it lets go of the
    /// terminal's locks.
    fn sendEndNoticeIfEnded(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const ended = self.commandEndedLocked();
        const notice = if (ended) self.end_notice else null;
        if (ended) self.end_notice = null;
        self.mutex.unlock(zio);
        if (notice) |value| value.notify(value.id);
    }

    /// Sends the attached notice, once, whatever the terminal's state: as the
    /// terminal goes, when nothing can end it later, and when a stop is asked
    /// for, which may not end it.
    fn sendEndNoticeNow(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const notice = self.end_notice;
        self.end_notice = null;
        self.mutex.unlock(zio);
        if (notice) |value| value.notify(value.id);
    }

    /// First step of ending a terminal with its owner: marks it and hangs up
    /// its process group. Job control can run the shell's commands in their
    /// own process groups, so the process tree is recorded first and those
    /// processes are hung up too. Returns whether it was live. A second
    /// closer finds the tree that the first recorded and hung up, and keeps
    /// it.
    fn hangUpForExit(self: *Session) bool {
        const zio = io_mod.getIo();
        self.timeout_done.set(zio);
        self.exit_mutex.lockUncancelable(zio);
        defer self.exit_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        const live = self.lifecycle == .starting or self.lifecycle == .running;
        if (live) self.ending_with_owner = true;
        self.mutex.unlock(zio);
        if (!live) return false;
        if (self.exit_tree != null) return true;
        self.exit_tree = self.recordProcessTreeForExit();
        if (builtin.is_test) if (test_after_exit_record) |hook| {
            hook(self.id, if (self.launcherTarget()) |launcher| launcher.pid else null);
        };
        _ = self.signalProcess(.hangup);
        if (self.exit_tree) |*tree| {
            if (tree.root) |root| {
                _ = tree.signalOutsideProcessGroupChecked(signalValue(.hangup), root.pid);
            }
        }
        return true;
    }

    fn recordProcessTreeForExit(self: *Session) ?process_tree.Tracker {
        const target = self.signalTarget() orelse return null;
        if (!self.matchesSignalTarget(target, "exit_tree")) return null;
        var tree = process_tree.Tracker.init(self.alloc) catch |err| {
            debug_trace.logf("terminal", "exit process tree unavailable id={s} err={s}", .{ self.id, @errorName(err) });
            return null;
        };
        tree.refresh(target.pid) catch |err| {
            debug_trace.logf("terminal", "exit process tree unavailable id={s} err={s}", .{ self.id, @errorName(err) });
            tree.deinit();
            return null;
        };
        return tree;
    }

    fn exitTreeAlive(self: *Session) bool {
        const zio = io_mod.getIo();
        self.exit_mutex.lockUncancelable(zio);
        defer self.exit_mutex.unlock(zio);
        if (self.exit_tree) |*tree| return tree.anyAlive();
        return false;
    }

    /// Last step of ending a terminal with its owner: kills what the hangup
    /// left, including processes outside the shell's process group after the
    /// shell exited, and records a terminal still running as lost. Closing
    /// the liveness pipe also makes the launcher kill the process group if
    /// the signal missed it. A second closer waits for the first and then
    /// finds no tree left to kill.
    fn killForExit(self: *Session) void {
        const zio = io_mod.getIo();
        self.exit_mutex.lockUncancelable(zio);
        defer self.exit_mutex.unlock(zio);
        if (self.isLive()) {
            _ = self.killTerminal();
            self.markLost();
        }
        if (self.exit_tree) |*tree| {
            // A recorded process in a session of its own ignored the hangup
            // and can have started another since the record, which neither
            // the record nor the session's sweep has. Stopped, and listed
            // again until nothing is new, the kill finds it, as the terminal
            // kill does (`tests/tla/terminal/TerminalLifecycle.tla`
            // NoHolderAfterCleanExit).
            if (tree.root) |root| {
                var subject_buf: [96]u8 = undefined;
                _ = tree.stopUntilNoneNew(root.pid, .{
                    .trace_scope = "terminal_host",
                    .subject = std.mem.print(&subject_buf, "terminal {s} at exit", .{self.id}) catch "terminal at exit",
                    .after_stop = if (builtin.is_test) test_after_stop else null,
                });
            }
            _ = tree.signalAll(signalValue(.kill));
            tree.deinit();
            self.exit_tree = null;
        }
        if (builtin.is_test) if (test_before_session_end) |hook| hook(self.id);
        self.endLauncherSession();
        self.mutex.lockUncancelable(zio);
        self.exit_swept = true;
        self.mutex.unlock(zio);
        self.reapLauncherLocked();
    }

    fn launcherTarget(self: *Session) ?SignalTarget {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.launcher_target;
    }

    /// Whether `pid` still names the launcher this host started: the host
    /// keeps its entry, and the kernel keeps the child for the host, so the
    /// pid can name no other process until the host collects it. The entry
    /// alone does not say so, since the kernel collects an exited child itself
    /// while SIGCHLD is ignored and leaves the entry holding a freed pid.
    fn holdsUncollectedLauncher(self: *Session, pid: std.posix.pid_t) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const launcher = self.launcher orelse return false;
        const held = launcher.id orelse return false;
        return held == pid and process_tree.childHeldUntilCollected(pid);
    }

    /// Kills what is left in the launcher's session: a process the shell
    /// started after `recordProcessTreeForExit` read the tree, or one that
    /// outlived the shell, which holds the PTY open and keeps the backend from
    /// draining. A program that moved to its own session with `setsid` is not
    /// in it. The launcher must still be the process it was: its pid names a
    /// session only while the launcher exists, and a launcher that is gone
    /// leaves nothing to check it by, so nothing is signalled then
    /// (`tests/tla/terminal/TerminalLifecycle.tla` NoHolderAfterCleanExit; the
    /// test `closing owned terminals for exit ends a child the shell started
    /// after the process tree was recorded` in `src/core/terminal/client.zig`).
    /// A launcher that has exited but is not collected yet still counts, and
    /// the host keeps it that way while its session has a process, so this
    /// finds it however early the PTY's output ended (`awaitLauncherEnd`).
    /// A launcher that the identity lookup no longer finds still counts while
    /// the kernel keeps it for this host, since its pid is reserved for it
    /// until the host collects it (`holdsUncollectedLauncher`;
    /// `tests/tla/terminal/TerminalLifecycle.tla` `ExitKill`,
    /// NoHolderAfterCleanExit). macOS hides a session leader from the identity
    /// lookup as soon as it begins to exit, but shows it as exited only at the
    /// end of its exit, which first waits for the terminal's output to drain
    /// and then ends the PTY's output, so the close can get here in between
    /// (the test `closing owned terminals for exit ends an orphaned late child
    /// while macOS holds its launcher in its exit` in
    /// `src/core/terminal/client.zig`).
    /// A launcher whose identity cannot be read, or names another process,
    /// leaves the session alone, and the trace says why. A launcher that is
    /// gone and collected left nothing to end, so it says nothing.
    /// The caller holds `exit_mutex`, which `reapLauncher` also takes, so the
    /// launcher is not collected between the check and the end of its session
    /// (`tests/tla/terminal/TerminalLifecycle.tla` ExitKill, ExitSweep,
    /// NoStrangerSwept).
    fn endLauncherSession(self: *Session) void {
        const target = self.launcherTarget() orelse return;
        const launcher_is_ours = switch (self.signalTargetMatch(target)) {
            .matched => true,
            .missing => self.holdsUncollectedLauncher(target.pid) or
                process_tree.exitedUncollectedSince(target.pid, target.token),
            .mismatched => return self.traceExitSweepSkipped("launcher_identity_mismatched"),
            .unavailable => return self.traceExitSweepSkipped("launcher_identity_unavailable"),
        };
        if (!launcher_is_ours) return;
        if (builtin.is_test) if (test_after_launcher_decision) |hook| hook(self, target.pid);
        const summary = process_tree.endSession(self.alloc, target.pid) catch |err| {
            debug_trace.logf(
                "terminal",
                "terminal session not ended at exit id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            return;
        };
        if (summary.delivered != 0 or summary.incomplete) {
            debug_trace.logf(
                "terminal",
                "ended {d} process(es) left in the terminal session id={s} incomplete={any}",
                .{ summary.delivered, self.id, summary.incomplete },
            );
        }
    }

    /// Nothing is signalled when the sweep is skipped, so the trace is the
    /// only record that it did not run.
    fn traceExitSweepSkipped(self: *const Session, reason: []const u8) void {
        debug_trace.logf(
            "terminal",
            "terminal session not ended at exit id={s} reason={s}",
            .{ self.id, reason },
        );
    }

    /// Waits for the launcher to end and records how it ended, but leaves it
    /// uncollected. The launcher leads the terminal's session, and collecting
    /// it frees its pid, which then names no session: the exit path could not
    /// tell any more which processes left in that session are the terminal's.
    /// macOS makes that the usual case, because it ends the PTY's output as
    /// soon as the session leader exits, even while a late child holds the
    /// PTY, so nothing keeps the host from collecting the launcher at once.
    /// The entry is collected by `reapLauncher`, when `settleEndedLauncher`
    /// finds the session empty, here, when the terminal is closed, or when a
    /// start needs its slot, or once the exit path has ended what is left in it
    /// (`tests/tla/terminal/TerminalLifecycle.tla`
    /// `LauncherHeldWhileSessionHasMembers`).
    fn awaitLauncherEnd(self: *Session) void {
        const pid = (self.launcher orelse return).id orelse return;
        self.launcherEvent(.exiting, pid);
        const end = process_tree.waitUntilExitedUncollected(pid) catch |err| {
            // Not known to have ended, so nothing may collect it: `deinit` ends it.
            debug_trace.logf(
                "terminal",
                "terminal launcher end not read id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.markLost();
            return;
        };
        self.recordLauncherEnd(switch (end) {
            .exited => |code| code == 0,
            .signaled => false,
        });
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.launcher_ended = true;
        self.mutex.unlock(zio);
        self.settleEndedLauncher();
    }

    /// A launcher that ended badly, with nothing reported yet, loses the terminal.
    fn recordLauncherEnd(self: *Session, clean: bool) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const reported = self.term != null or self.lifecycle == .lost;
        self.mutex.unlock(zio);
        if (!reported and !clean) self.markLost();
    }

    /// Decides what happens to a launcher that has just ended. Once the exit
    /// close has ended the terminal's session, the launcher is collected with
    /// no process list, whether or not the close hung the terminal up: a late
    /// child that is still dying after the close killed it would show up in
    /// one as a member. While the close runs on a terminal it hung up, this
    /// leaves the launcher to it, which keeps a process list off the exit's
    /// time budget. Otherwise the launcher is collected as soon as its session
    /// holds no live process: nothing can join an empty session, so nothing is
    /// left for the entry to prove.
    fn settleEndedLauncher(self: *Session) void {
        const target = self.launcherTarget() orelse {
            // Without its identity the exit path ends nothing in the session.
            self.reapLauncher();
            return;
        };
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const exiting = self.ending_with_owner;
        const swept = self.exit_swept;
        self.mutex.unlock(zio);
        if (swept) {
            self.reapLauncher();
            return;
        }
        if (exiting) {
            self.launcherEvent(.kept, target.pid);
            return;
        }
        const empty = process_tree.sessionIsEmpty(self.alloc, target.pid) catch |err| {
            debug_trace.logf(
                "terminal",
                "terminal launcher kept, its session was not read id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.launcherEvent(.kept, target.pid);
            return;
        };
        if (!empty) {
            debug_trace.logf(
                "terminal",
                "terminal launcher kept until its session ends id={s}",
                .{self.id},
            );
            self.launcherEvent(.kept, target.pid);
            return;
        }
        self.reapLauncher();
    }

    /// A close, and a start that needs the terminal's slot, collect an ended
    /// launcher only as `settleEndedLauncher` decides: one kept for what is
    /// left in its session stays until the exit close ends that
    /// (`tests/tla/terminal/TerminalLifecycle.tla` ReapLauncher,
    /// LauncherHeldWhileSessionHasMembers).
    fn settleKeptLauncher(self: *Session) void {
        if (self.keepsEndedLauncher()) self.settleEndedLauncher();
    }

    fn keepsEndedLauncher(self: *Session) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.launcher_ended and self.launcher != null;
    }

    /// The only place that collects an ended launcher: it does nothing before
    /// the launcher has ended, and it collects at most once. It waits for an
    /// exit step that holds `exit_mutex`, because `endLauncherSession` decides
    /// that the launcher's pid still names its session and then ends that
    /// session: a collect in between frees the pid. The wait is short, since
    /// no step that holds `exit_mutex` waits for the control thread, and the
    /// collect never blocks: the launcher has ended (`launcher_ended`).
    fn reapLauncher(self: *Session) void {
        const zio = io_mod.getIo();
        self.exit_mutex.lockUncancelable(zio);
        defer self.exit_mutex.unlock(zio);
        self.reapLauncherLocked();
    }

    /// `reapLauncher` for an exit step, which holds `exit_mutex` already.
    fn reapLauncherLocked(self: *Session) void {
        var child = self.takeEndedLauncher() orelse return;
        const pid = child.id orelse return;
        _ = child.wait(io_mod.getIo()) catch |err| {
            debug_trace.logf(
                "terminal",
                "terminal launcher not collected id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
        };
        self.releaseLauncherSlot();
        self.launcherEvent(.collected, pid);
    }

    /// Ends the launcher's listing in the process door once it is collected.
    /// A second call does nothing.
    fn releaseLauncherSlot(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const slot = self.launcher_slot;
        self.launcher_slot = null;
        self.mutex.unlock(zio);
        if (slot) |taken| process_group.release(taken);
    }

    fn launcherEvent(self: *Session, event: LauncherEvent, pid: std.posix.pid_t) void {
        if (builtin.is_test) if (test_launcher_event) |hook| hook(event, self.id, pid);
    }

    fn takeEndedLauncher(self: *Session) ?std.process.Child {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (!self.launcher_ended) return null;
        const child = self.launcher orelse return null;
        self.launcher = null;
        return child;
    }

    fn markLive(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (!self.live_counted) {
            self.live_counted = true;
            self.tracker.update(true);
        }
        self.mutex.unlock(zio);
    }

    fn markNotLive(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.live_counted) {
            self.live_counted = false;
            self.tracker.update(false);
        }
        self.mutex.unlock(zio);
    }

    fn waitFor(
        self: *Session,
        condition: contracts.ReturnCondition,
        ceiling_ms: u64,
        cancelled: *const std.atomic.Value(bool),
    ) !contracts.ReturnOutcome {
        const start_ms = io_mod.milliTimestamp();
        const ceiling_i64: i64 = @intCast(@min(
            ceiling_ms,
            @as(u64, @intCast(std.math.maxInt(i64))),
        ));
        while (true) {
            if (cancelled.load(.acquire)) return .cancelled;
            const now = io_mod.milliTimestamp();
            const zio = io_mod.getIo();
            self.mutex.lockUncancelable(zio);
            const outcome = self.matchConditionLocked(condition, now);
            const lost = self.lifecycle == .lost;
            self.mutex.unlock(zio);
            if (outcome) |value| return value;
            if (lost) return error.SessionLost;
            if (now - start_ms >= ceiling_i64) return .safety_ceiling;
            io_mod.sleep(wait_poll_ns);
        }
    }

    fn startFailureCode(self: *Session) contracts.StructuredErrorCode {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.start_failure orelse .session_lost;
    }

    /// Freeing a terminal collects its launcher (`deinit`), so a terminal that
    /// still holds one keeps its slot (`tests/tla/terminal/TerminalLifecycle.tla`
    /// ReapLauncher, NoHolderAfterCleanExit).
    fn isRecyclable(self: *Session) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return (self.lifecycle == .exited or
            self.lifecycle == .lost or
            self.lifecycle == .closed) and !self.live_counted and
            self.launcher == null;
    }

    fn matchConditionLocked(
        self: *Session,
        condition: contracts.ReturnCondition,
        now_ms: i64,
    ) ?contracts.ReturnOutcome {
        if (self.term) |term| return outcomeFromTerm(term);
        return switch (condition) {
            .started => if (self.lifecycle == .running) .started else null,
            .exit => null,
            .quiet => |quiet_ms| blk: {
                if (self.lifecycle != .running) break :blk null;
                const quiet_i64: i64 = @intCast(@min(
                    quiet_ms,
                    @as(u64, @intCast(std.math.maxInt(i64))),
                ));
                break :blk if (now_ms - self.last_output_ms >= quiet_i64)
                    .condition_met
                else
                    null;
            },
            .match => |pattern| blk: {
                if (self.lifecycle != .running) break :blk null;
                if (self.command != null and self.startup_match != null and
                    std.mem.eql(u8, self.startup_match.?, pattern))
                {
                    break :blk if (self.startup_match_seen)
                        .condition_met
                    else
                        null;
                }
                break :blk if (self.durable.contains(
                    pattern,
                    self.durable.available_cursor(),
                ) catch false)
                    .condition_met
                else
                    null;
            },
        };
    }

    fn startResult(
        self: *Session,
        outcome: contracts.ReturnOutcome,
        authorization: terminal_store.Authorization,
    ) Allocator.Error!contracts.OwnedResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .start = .{
                .session = self.factsLocked(authorization),
                .outcome = outcome,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn waitResult(
        self: *Session,
        outcome: contracts.ReturnOutcome,
        authorization: terminal_store.Authorization,
    ) Allocator.Error!contracts.OwnedResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .wait = .{
                .session = self.factsLocked(authorization),
                .outcome = outcome,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn factsLocked(
        self: *const Session,
        authorization: terminal_store.Authorization,
    ) contracts.SessionFacts {
        return projectedFacts(self.durable.facts(), authorization);
    }

    fn signalProcess(self: *Session, signal: contracts.Signal) bool {
        return self.signalNative(signalValue(signal));
    }

    /// Kills everything the terminal runs, including processes that job
    /// control or a nested shell moved out of its process group. Falls back
    /// to the process group when the process tree cannot be read. Returns
    /// whether the kill reached the terminal.
    fn killTerminal(self: *Session) bool {
        const complete = self.signalTerminalProcesses(.kill) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "terminal tree kill failed id={s} err={s}; falling back to shell group",
                .{ self.id, @errorName(err) },
            );
            return self.signalProcess(.kill);
        };
        return complete orelse false;
    }

    fn signalTarget(self: *Session) ?SignalTarget {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (!contracts.lifecycle_controls(self.lifecycle).signal) return null;
        return .{
            .pid = self.child_pid orelse return null,
            .token = self.child_token orelse return null,
        };
    }

    /// Whether `target` is still the process it was. When that is false or
    /// unknown, the step goes without signalling, and the trace names `step`.
    fn matchesSignalTarget(self: *Session, target: SignalTarget, step: []const u8) bool {
        const match = self.signalTargetMatch(target);
        self.traceSignalSkipped(step, match);
        return match == .matched;
    }

    /// Nothing is signalled when the child's identity is unavailable or names
    /// another process, so the trace is the only record of the skipped step. A
    /// child that is gone has nothing left to signal, and says nothing.
    fn traceSignalSkipped(
        self: *const Session,
        step: []const u8,
        match: process_identity.TokenMatch,
    ) void {
        const reason = switch (match) {
            .mismatched => "child_identity_mismatched",
            .unavailable => "child_identity_unavailable",
            .matched, .missing => return,
        };
        debug_trace.logf(
            "terminal",
            "terminal child not signalled id={s} step={s} reason={s}",
            .{ self.id, step, reason },
        );
    }

    fn signalTargetMatch(self: *Session, target: SignalTarget) process_identity.TokenMatch {
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.mem.print(
            &pid_buffer,
            "{d}",
            .{target.pid},
        ) catch return .unavailable;
        return self.durable.profile.process_provider.matchToken(
            self.alloc,
            pid_text,
            target.token,
        );
    }

    fn signalTerminalProcesses(
        self: *Session,
        signal: contracts.Signal,
    ) !?bool {
        const target = self.signalTarget() orelse return null;
        if (!self.matchesSignalTarget(target, "tree")) return false;
        if (failSignalStageForTest("refresh")) {
            return error.ProcessIdentityUnavailable;
        }

        var descendants = try process_tree.Tracker.init(self.alloc);
        defer descendants.deinit();
        descendants.refresh(target.pid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProcessIdentityUnavailable,
        };
        if (!self.matchesSignalTarget(target, "tree_recheck")) return false;
        // Killing the process group ends the launcher, which hangs up the
        // terminal's foreground job, and a shell outside the group that sees
        // its job end runs its next command. Stopped first, nothing can. A
        // process outside the group that started another before its stop
        // landed is found by listing again once every stop has landed.
        if (signal == .kill) {
            var subject_buf: [96]u8 = undefined;
            _ = descendants.stopUntilNoneNew(target.pid, .{
                .trace_scope = "terminal_host",
                .subject = std.mem.print(&subject_buf, "terminal {s}", .{self.id}) catch "terminal",
                .after_stop = if (builtin.is_test) test_after_stop else null,
            });
        }

        const shell_group_delivery = if (failSignalStageForTest("shell_group"))
            ProcessGroupDelivery.failed
        else
            self.signalVerifiedProcessGroup(target, signal);
        var descendants_delivery = descendants.signalOutsideProcessGroupChecked(
            signalValue(signal),
            target.pid,
        );
        if (failSignalStageForTest("outside_group")) {
            descendants_delivery.incomplete = true;
        }
        // A process the scan could not read is never signalled. Only the trace
        // says so: it does not change the result of the signal.
        debug_trace.logf(
            "terminal_host",
            "session signal reached outside-group descendants id={s} count={d} incomplete={any}",
            .{
                self.id,
                descendants_delivery.delivered,
                descendants_delivery.incomplete or descendants.scan_incomplete,
            },
        );
        return terminalSignalCompleted(
            descendants_delivery,
            shell_group_delivery,
        );
    }

    fn signalVerifiedProcessGroup(
        self: *Session,
        target: SignalTarget,
        signal: contracts.Signal,
    ) ProcessGroupDelivery {
        if (!self.matchesSignalTarget(target, "group")) {
            return if (processGroupMissing(target.pid)) .missing else .failed;
        }
        while (true) switch (std.c.errno(std.c.kill(
            -target.pid,
            signalValue(signal),
        ))) {
            .SUCCESS => return .delivered,
            .INTR => continue,
            .SRCH => return .missing,
            else => return .failed,
        };
    }

    fn signalNative(self: *Session, signal: std.c.SIG) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const pid = self.child_pid;
        const token = self.child_token;
        const running = self.lifecycle == .starting or self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (!running or pid == null or token == null) return false;
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.mem.print(&pid_buffer, "{d}", .{pid.?}) catch
            return false;
        const match = self.durable.profile.process_provider.matchToken(
            self.alloc,
            pid_text,
            token.?,
        );
        if (match != .matched) {
            self.traceSignalSkipped("process", match);
            return false;
        }
        return std.c.kill(-pid.?, signal) == 0;
    }

    fn appendOutput(self: *Session, bytes: []const u8) void {
        var lost = false;
        defer if (lost) self.sendEndNoticeIfEnded();
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        var feed_result: ?terminal_engine.FeedResult = null;
        var checkpoint_cursor: ?contracts.RawCursor = null;
        self.mutex.lockUncancelable(zio);
        const now_ms = io_mod.milliTimestamp();
        self.durable.append(bytes, now_ms) catch |err| {
            const cursor = self.durable.record.output_cursor;
            debug_trace.logf(
                "terminal_host",
                "journal append failed id={s} cursor={d}:{d} raw_gap={any} err={s}",
                .{
                    self.id,
                    cursor.segment,
                    cursor.offset,
                    self.durable.record.raw_gap != null,
                    @errorName(err),
                },
            );
            self.persistLostLocked(now_ms);
            lost = true;
            self.mutex.unlock(zio);
            return;
        };
        if (self.screen_available) {
            feed_result = self.engine.feedMode(bytes, .native_live) catch |err| blk: {
                self.screen_available = false;
                debug_trace.logf(
                    "terminal_host",
                    "screen feed unavailable id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
                break :blk null;
            };
            if (feed_result != null) {
                checkpoint_cursor = self.durable.checkpoint_due_cursor();
            }
        }
        self.last_output_ms = now_ms;
        if (!self.startup_match_seen and self.startup_match != null) {
            const eligible = self.command == null or
                self.command_start_cursor != null;
            if (eligible) {
                const anchor = self.command_start_cursor orelse
                    self.durable.available_cursor();
                self.startup_match_seen = self.durable.contains(
                    self.startup_match.?,
                    anchor,
                ) catch false;
            }
        }
        const master_fd = if (self.input_quiesced) null else self.master_fd;
        self.mutex.unlock(zio);

        if (feed_result) |*result| {
            defer result.deinit(self.alloc);
            const fd = master_fd orelse return;
            for (result.replies.items) |reply| {
                writeAllFd(fd, reply.bytes, true) catch |err| {
                    debug_trace.logf(
                        "terminal_host",
                        "terminal protocol reply failed id={s} err={s}",
                        .{ self.id, @errorName(err) },
                    );
                    return;
                };
            }
        }

        if (checkpoint_cursor) |cursor| {
            self.mutex.lockUncancelable(zio);
            defer self.mutex.unlock(zio);
            if (!self.screen_available) return;
            self.checkpointLocked(cursor, now_ms) catch |err| {
                debug_trace.logf(
                    "terminal_host",
                    "screen checkpoint failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
            };
        }
    }

    fn checkpointLocked(
        self: *Session,
        applied_cursor: contracts.RawCursor,
        now_ms: i64,
    ) !void {
        if (contracts.compare_raw_cursors(
            applied_cursor,
            self.durable.output_cursor(),
        ) != .eq) return error.InvalidCheckpoint;
        const payload = try self.engine.checkpointPayload(self.alloc);
        defer self.alloc.free(payload);
        const payload_len = std.math.cast(u32, payload.len) orelse
            return error.CheckpointTooLarge;
        const envelope = contracts.CheckpointEnvelope{
            .engine_schema_revision = self.engine.checkpointRevision(),
            .applied_cursor = applied_cursor,
            .payload_len = payload_len,
            .checksum = contracts.checkpoint_checksum(payload),
        };
        try self.durable.store_checkpoint(envelope, payload, now_ms);
    }

    fn handleControl(self: *Session, frame: ControlFrame) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const closing = self.close_committed;
        self.mutex.unlock(zio);
        if (closing and frame.kind != .command_exited and
            frame.kind != .command_signal)
        {
            return;
        }
        switch (frame.kind) {
            .prepared => {},
            .shell_ready => {
                if (self.command == null) {
                    if (!self.establishStartupBoundary()) {
                        debug_trace.logf(
                            "terminal_host",
                            "terminal shell boundary unavailable id={s}",
                            .{self.id},
                        );
                        self.failClosed(.session_lost);
                        return;
                    }
                    self.publishStarted(frame.value);
                } else {
                    self.mutex.lockUncancelable(zio);
                    if (self.lifecycle != .starting or self.shell_ready_seen) {
                        debug_trace.logf(
                            "terminal_host",
                            "terminal shell-ready rejected id={s} lifecycle={s} seen={any}",
                            .{ self.id, @tagName(self.lifecycle), self.shell_ready_seen },
                        );
                        self.lifecycle = .lost;
                        self.start_failure = .session_lost;
                    } else {
                        self.shell_ready_seen = true;
                    }
                    self.mutex.unlock(zio);
                    self.sendEndNoticeIfEnded();
                }
            },
            .command_started => {
                self.mutex.lockUncancelable(zio);
                const valid = self.command != null and
                    self.lifecycle == .starting and
                    self.shell_ready_seen;
                self.mutex.unlock(zio);
                if (!valid) {
                    debug_trace.logf(
                        "terminal_host",
                        "terminal command boundary invalid id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                    return;
                }
                if (!self.establishStartupBoundary()) {
                    debug_trace.logf(
                        "terminal_host",
                        "terminal command boundary unavailable id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                    return;
                }
                self.publishStarted(frame.value);
                if (!self.releaseCommandEvaluation()) {
                    debug_trace.logf(
                        "terminal_host",
                        "terminal command release unavailable id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                }
            },
            .command_exited => self.setTerm(.{ .exited = @intCast(frame.value) }),
            .command_signal => {
                const signal = signalFromInt(frame.value) orelse {
                    self.markLost();
                    return;
                };
                self.setTerm(.{ .signal = signal });
            },
            .startup_failed => {
                debug_trace.logf(
                    "terminal_host",
                    "terminal startup failed id={s} code={d}",
                    .{ self.id, frame.value },
                );
                const failure: StartupFailure = switch (frame.value) {
                    1 => .shell_unavailable,
                    2 => .profile_failed,
                    3 => .control_failed,
                    else => {
                        self.markLost();
                        return;
                    },
                };
                self.failClosed(switch (failure) {
                    .shell_unavailable => .shell_unavailable,
                    .profile_failed, .control_failed => .startup_failed,
                });
            },
            .invalid_term => {
                debug_trace.logf(
                    "terminal_host",
                    "terminal launcher reported invalid term id={s}",
                    .{self.id},
                );
                self.markLost();
            },
        }
    }

    fn publishStarted(self: *Session, raw_pid: u32) void {
        defer self.sendEndNoticeIfEnded();
        const pid = std.math.cast(std.posix.pid_t, raw_pid) orelse {
            self.failClosed(.session_lost);
            return;
        };
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.mem.print(&pid_buffer, "{d}", .{pid}) catch {
            self.failClosed(.session_lost);
            return;
        };
        const token: ?process_identity.ProcessInstanceToken =
            self.durable.profile.process_provider.captureToken(
                self.alloc,
                pid_text,
            ) catch null;
        if (token == null) {
            debug_trace.logf(
                "terminal_host",
                "terminal child identity unavailable id={s} pid={d}",
                .{ self.id, pid },
            );
            self.failClosed(.process_identity_unavailable);
            return;
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle != .starting or self.child_pid != null) {
            debug_trace.logf(
                "terminal_host",
                "terminal child start rejected id={s} lifecycle={s}",
                .{ self.id, @tagName(self.lifecycle) },
            );
            self.persistLostLocked(io_mod.milliTimestamp());
        } else {
            self.durable.mark_started(
                pid_text,
                token.?,
                io_mod.milliTimestamp(),
            ) catch |err| {
                debug_trace.logf(
                    "terminal_host",
                    "starting record update failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
                self.persistLostLocked(io_mod.milliTimestamp());
                self.mutex.unlock(zio);
                self.closeLiveness();
                return;
            };
            self.child_pid = pid;
            self.child_token = token;
            self.timeout_at_ms = self.durable.record.timeout_at_ms;
            self.lifecycle = contracts.transition_lifecycle(
                self.lifecycle,
                .child_started,
            ) catch .lost;
        }
        const failed = self.lifecycle == .lost;
        self.mutex.unlock(zio);
        if (failed) {
            self.closeLiveness();
            return;
        }
        self.startTimeoutWatcher() catch |err| {
            debug_trace.logf(
                "terminal_host",
                "terminal timeout watcher failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.markLost();
        };
    }

    fn setTerm(self: *Session, term: std.process.Child.Term) void {
        defer self.sendEndNoticeIfEnded();
        const zio = io_mod.getIo();
        self.timeout_done.set(zio);
        self.write_mutex.lockUncancelable(zio);
        self.mutex.lockUncancelable(zio);
        const final_checkpoint = self.lifecycle == .running and self.screen_available;
        if (final_checkpoint) {
            self.checkpointLocked(
                self.durable.output_cursor(),
                io_mod.milliTimestamp(),
            ) catch |err| {
                debug_trace.logf(
                    "terminal_host",
                    "final screen checkpoint failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
            };
        }
        self.mutex.unlock(zio);
        self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        if (self.close_committed) {
            self.term = term;
            self.lifecycle = .closed;
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        }
        if (self.ending_with_owner and self.lifecycle == .running) {
            self.term = term;
            self.persistLostLocked(io_mod.milliTimestamp());
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        }
        if (self.lifecycle != .running) {
            if (self.lifecycle == .starting) {
                debug_trace.logf(
                    "terminal_host",
                    "terminal exited before start publication id={s}",
                    .{self.id},
                );
                self.persistLostLocked(io_mod.milliTimestamp());
                self.start_failure = .startup_failed;
            }
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        }
        const persisted: terminal_store.PersistedTermination = switch (term) {
            .exited => |code| .{ .exited = code },
            .signal => |signal| .{ .signal = @backingInt(signal) },
            .stopped, .unknown => {
                self.persistLostLocked(io_mod.milliTimestamp());
                self.mutex.unlock(zio);
                self.closeLiveness();
                return;
            },
        };
        const now_ms = io_mod.milliTimestamp();
        self.durable.persist_termination(
            persisted,
            now_ms,
        ) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "termination persistence failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.persistLostLocked(io_mod.milliTimestamp());
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        };
        self.term = term;
        if (self.lifecycle != .closed) {
            self.lifecycle = contracts.transition_lifecycle(
                self.lifecycle,
                .child_exited,
            ) catch .lost;
        }
        self.mutex.unlock(zio);
    }

    fn failClosed(
        self: *Session,
        code: contracts.StructuredErrorCode,
    ) void {
        defer self.sendEndNoticeIfEnded();
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle == .starting or self.lifecycle == .running) {
            self.persistLostLocked(io_mod.milliTimestamp());
            self.start_failure = code;
        }
        self.mutex.unlock(zio);
        self.closeLiveness();
    }

    fn closeLiveness(self: *Session) void {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        const file = self.liveness_file;
        self.liveness_file = null;
        self.mutex.unlock(zio);
        if (file) |value| value.close(zio);
    }

    fn markLost(self: *Session) void {
        defer self.sendEndNoticeIfEnded();
        debug_trace.logf(
            "terminal_host",
            "terminal marked lost id={s}",
            .{self.id},
        );
        const zio = io_mod.getIo();
        self.timeout_done.set(zio);
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle == .starting or self.lifecycle == .running) {
            self.persistLostLocked(io_mod.milliTimestamp());
            if (self.start_failure == null) self.start_failure = .session_lost;
        }
        self.mutex.unlock(zio);
        self.closeLiveness();
    }

    fn persistLostLocked(self: *Session, now_ms: i64) void {
        if (self.close_committed) {
            self.lifecycle = .lost;
            if (self.start_failure == null) self.start_failure = .session_lost;
            return;
        }
        self.durable.persist_lost(now_ms) catch |err| {
            debug_trace.logf(
                "terminal_host",
                "lost record update failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
        };
        self.lifecycle = .lost;
        if (self.start_failure == null) self.start_failure = .session_lost;
    }

    fn establishStartupBoundary(self: *Session) bool {
        self.command_boundary_done.reset();
        self.command_boundary_requested.store(true, .release);
        if (!self.output_active.load(.acquire)) {
            self.command_boundary_requested.store(false, .release);
            return false;
        }
        self.command_boundary_done.waitUncancelable(io_mod.getIo());
        return self.output_active.load(.acquire);
    }

    fn commitStartupBoundary(self: *Session) void {
        if (self.command != null) {
            maybeDelayForTest("FX_TEST_TERMINAL_COMMAND_BOUNDARY_DELAY_MS");
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.command != null) {
            self.command_start_cursor = self.durable.output_cursor();
            self.startup_match_seen = false;
        }
        self.last_output_ms = io_mod.milliTimestamp();
        self.mutex.unlock(zio);
    }

    fn releaseCommandEvaluation(self: *Session) bool {
        if (builtin.is_test and test_hold_release) return true;
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        const file = self.liveness_file;
        const running = self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (!running) return false;
        if (file == null) return false;
        file.?.writeStreamingAll(
            zio,
            &.{command_release_byte},
        ) catch return false;
        return true;
    }
};

fn pinnedShell(
    requested: contracts.ShellSpec,
    resolved_path: []const u8,
) contracts.ShellSpec {
    return .{ .executable = .{
        .path = resolved_path,
        .clean_start = switch (requested) {
            .user_login => false,
            .executable => |value| value.clean_start,
        },
    } };
}

fn screenAction(
    session: *Session,
    request: contracts.SessionRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .screen,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    var recovered: ?terminal_engine.Grid = null;
    defer if (recovered) |*grid| grid.deinit();
    const grid = if (session.screen_available)
        &session.engine
    else blk: {
        recovered = try reconstructEngine(session.alloc, &session.durable);
        break :blk &recovered.?;
    };
    var snapshot = try grid.renderSnapshot(session.alloc);
    defer snapshot.deinit(session.alloc);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .screen = .{
            .session = session.factsLocked(authorization),
            .snapshot = snapshot.view(),
        } } },
    ) catch return error.OutOfMemory;
}

fn screenDurable(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    authorization: terminal_store.Authorization,
) !contracts.OwnedResult {
    var grid = try reconstructEngine(alloc, durable);
    defer grid.deinit();
    var snapshot = try grid.renderSnapshot(alloc);
    defer snapshot.deinit(alloc);
    const facts = projectedFacts(durable.facts(), authorization);
    return contracts.OwnedResult.init(
        alloc,
        .{ .success = .{ .screen = .{
            .session = facts,
            .snapshot = snapshot.view(),
        } } },
    ) catch return error.OutOfMemory;
}

inline fn failReconstructedGrid(err: anytype) @TypeOf(err)!terminal_engine.Grid {
    return @errorCast(failReconstructedGridDynamic(err));
}

noinline fn failReconstructedGridDynamic(err: anyerror) anyerror!terminal_engine.Grid {
    return err;
}

test "reconstructed grid failures preserve exact error types and identities" {
    const corrupt = failReconstructedGrid(error.ScreenCorrupt);
    try std.testing.expect(
        @TypeOf(corrupt) == error{ScreenCorrupt}!terminal_engine.Grid,
    );
    try std.testing.expectError(error.ScreenCorrupt, corrupt);
    try std.testing.expectError(error.OutOfMemory, failReconstructedGrid(error.OutOfMemory));
}

fn reconstructEngine(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
) !terminal_engine.Grid {
    const initial = contracts.RawCursor{ .segment = 1, .offset = 0 };
    const available = durable.available_cursor();
    const output = durable.output_cursor();
    const checkpoint_reason: contracts.ScreenUnavailableReason = switch (durable.record.screen_recovery) {
        .available => .corrupt,
        .unavailable => |reason| reason,
    };

    var checkpoint = durable.load_checkpoint(alloc) catch |err| {
        const reason = terminal_store.checkpoint_load_unavailable_reason(err) orelse
            return err;
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            reason,
        );
    } orelse return replayFromStart(
        alloc,
        durable,
        initial,
        available,
        output,
        checkpoint_reason,
    );
    defer checkpoint.deinit(alloc);
    if (!terminal_engine.supportsCheckpointRevision(
        checkpoint.envelope.engine_schema_revision,
    )) {
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            .unsupported_schema,
        );
    }
    if (!terminal_store.contiguous_after_checkpoint(
        checkpoint.envelope,
        available,
        output,
    )) {
        try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
        return failReconstructedGrid(error.ScreenRawGap);
    }

    var grid = terminal_engine.Grid.restoreCheckpoint(
        alloc,
        checkpoint.payload,
    ) catch |err| {
        const reason = engine_checkpoint_unavailable_reason(err) orelse
            return err;
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            reason,
        );
    };
    errdefer grid.deinit();
    if (grid.rows != durable.record.dimensions.rows or
        grid.cols != durable.record.dimensions.columns)
    {
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            .corrupt,
        );
    }
    replayEngine(
        alloc,
        durable,
        &grid,
        checkpoint.envelope.applied_cursor,
        output,
    ) catch |err| switch (err) {
        error.OutOfMemory => return failReconstructedGrid(error.OutOfMemory),
        error.ScreenRawGap, error.MissingJournalSegment => {
            try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenRawGap);
        },
        error.ScreenCorrupt, error.CorruptJournalSegment => {
            try durable.mark_screen_unavailable(.corrupt, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenCorrupt);
        },
        else => return err,
    };
    return grid;
}

fn engine_checkpoint_unavailable_reason(
    err: anyerror,
) ?contracts.ScreenUnavailableReason {
    return switch (err) {
        error.UnsupportedEngineRevision => .unsupported_schema,
        error.CheckpointTooLarge,
        error.InvalidEngineCheckpoint,
        error.InvalidGridSize,
        => .corrupt,
        else => null,
    };
}

fn replayFromStart(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    initial: contracts.RawCursor,
    available: contracts.RawCursor,
    output: contracts.RawCursor,
    reason: contracts.ScreenUnavailableReason,
) !terminal_engine.Grid {
    const unavailable_reason: contracts.ScreenUnavailableReason = if (!durable.record.raw_replay_exact and
        reason == .missing)
        .resize_uncheckpointed
    else
        reason;
    if (!durable.record.raw_replay_exact) {
        try durable.mark_screen_unavailable(
            unavailable_reason,
            io_mod.milliTimestamp(),
        );
        return screenUnavailable(unavailable_reason);
    }
    if (contracts.compare_raw_cursors(available, initial) != .eq) {
        const gap_reason: contracts.ScreenUnavailableReason = if (reason == .retention_evicted)
            .retention_evicted
        else
            .raw_gap;
        try durable.mark_screen_unavailable(gap_reason, io_mod.milliTimestamp());
        return screenUnavailable(gap_reason);
    }
    var grid = try terminal_engine.Grid.init(
        alloc,
        durable.record.dimensions.columns,
        durable.record.dimensions.rows,
    );
    errdefer grid.deinit();
    replayEngine(alloc, durable, &grid, initial, output) catch |err| switch (err) {
        error.ScreenRawGap, error.MissingJournalSegment => {
            try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenRawGap);
        },
        error.ScreenCorrupt, error.CorruptJournalSegment => {
            try durable.mark_screen_unavailable(.corrupt, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenCorrupt);
        },
        else => return err,
    };
    try durable.mark_screen_unavailable(
        unavailable_reason,
        io_mod.milliTimestamp(),
    );
    return grid;
}

fn replayEngine(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    grid: *terminal_engine.Grid,
    start: contracts.RawCursor,
    output: contracts.RawCursor,
) !void {
    var cursor = start;
    while (contracts.compare_raw_cursors(cursor, output) == .lt) {
        var page = try durable.read(alloc, cursor, max_read_bytes);
        defer page.deinit(alloc);
        if (page.gap != null) return error.ScreenRawGap;
        const range = page.range orelse return error.ScreenCorrupt;
        if (contracts.compare_raw_cursors(range.start, cursor) != .eq or
            contracts.compare_raw_cursors(range.end, cursor) != .gt or
            contracts.compare_raw_cursors(range.end, output) == .gt)
        {
            return error.ScreenCorrupt;
        }
        var result = grid.feedMode(page.output, .journal_replay) catch |err| {
            if (replay_feed_error_is_corrupt(err)) return error.ScreenCorrupt;
            return err;
        };
        defer result.deinit(alloc);
        if (result.replies.items.len != 0) return error.ScreenCorrupt;
        cursor = range.end;
    }
    if (contracts.compare_raw_cursors(cursor, output) != .eq) {
        return error.ScreenRawGap;
    }
}

fn replay_feed_error_is_corrupt(err: anyerror) bool {
    return switch (err) {
        error.CombiningPoolCapacityExceeded,
        error.ControlStringTooLarge,
        error.HyperlinkPoolCapacityExceeded,
        error.InvalidFeedMode,
        error.InvalidParserState,
        error.ReplyEffectCapacityExceeded,
        error.SynchronizedUpdateTooLarge,
        error.TooManyCsiIntermediates,
        error.TooManyCsiParameters,
        => true,
        else => false,
    };
}

fn screenUnavailable(reason: contracts.ScreenUnavailableReason) anyerror {
    return switch (reason) {
        .missing => error.ScreenMissing,
        .corrupt => error.ScreenCorrupt,
        .unsupported_schema => error.ScreenUnsupported,
        .retention_evicted => error.ScreenRetentionEvicted,
        .raw_gap => error.ScreenRawGap,
        .resize_uncheckpointed => error.ScreenResizeUncheckpointed,
    };
}

fn readAction(
    session: *Session,
    request: contracts.ReadRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .read,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    defer session.durable.release_completed_handles();
    var page = try session.durable.read(
        session.alloc,
        request.cursor,
        max_read_bytes,
    );
    defer page.deinit(session.alloc);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .read = .{
            .session = session.factsLocked(authorization),
            .output = page.output,
            .raw_range = page.range,
        } } },
    ) catch return error.OutOfMemory;
}

fn writeAction(
    session: *Session,
    request: contracts.WriteRequest,
    cancelled: *const std.atomic.Value(bool),
    partial_write: *PartialWrite,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (request.lease == .use) {
        signalTestBarrier("FX_TEST_TERMINAL_WRITE_BARRIER_PATH");
        maybeDelayForTest("FX_TEST_TERMINAL_WRITE_DELAY_MS");
    }

    const authorization = switch (request.lease) {
        .acquire => try session.durable.acquire_write_lease(
            request.authority.?,
            io_mod.milliTimestamp(),
        ),
        .release => try session.durable.release_write_lease(
            request.authority.?,
            io_mod.milliTimestamp(),
        ),
        .use => try session.durable.authorize_write(request.authority.?),
        .revoke => blk: {
            const claim = request.authority.?;
            const auth = try session.durable.authorize(claim, .close);
            try session.durable.revoke_claim(
                claim,
                io_mod.milliTimestamp(),
            );
            session.mutex.lockUncancelable(zio);
            session.input_quiesced = true;
            session.mutex.unlock(zio);
            break :blk auth;
        },
    };

    if (request.lease == .acquire or
        request.lease == .release or
        request.lease == .revoke)
    {
        session.mutex.lockUncancelable(zio);
        defer session.mutex.unlock(zio);
        var facts = session.durable.facts();
        facts.next_actions = if (request.lease == .revoke)
            .{}
        else
            contracts.project_next_actions(
                session.lifecycle,
                authorization.controls,
                authorization.actor,
                facts.attention,
            );
        return contracts.OwnedResult.init(
            session.alloc,
            .{ .success = .{ .write = .{
                .session = facts,
                .accepted_bytes = 0,
            } } },
        ) catch return error.OutOfMemory;
    }

    var encoded = try encodeWritePayload(session.alloc, request.payload.?);
    defer encoded.deinit(session.alloc);
    session.mutex.lockUncancelable(zio);
    const running = session.lifecycle == .running;
    const master_fd = if (session.input_quiesced) null else session.master_fd;
    session.mutex.unlock(zio);
    if (!running or master_fd == null) return error.InvalidLifecycle;

    if (comptime @hasField(PartialWrite, "total")) {
        if (try writeNonblocking(zio, std.Io.File{ .handle = master_fd.?, .flags = .{ .nonblocking = true } }, encoded.items)) |partial| {
            partial_write.* = partial;
            return contracts.OwnedResult.init(session.alloc, .{ .failure = .{ .action = .write, .code = .cancelled, .session_id = request.session_id, .retryable = true } }) catch return error.OutOfMemory;
        }
    } else try writeAllFd(master_fd.?, encoded.items, true);

    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .write = .{
            .session = session.factsLocked(authorization),
            .accepted_bytes = @intCast(encoded.items.len),
        } } },
    ) catch return error.OutOfMemory;
}

fn inspectAction(
    session: *Session,
    request: contracts.SessionRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .inspect,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .inspect = .{
            .session = session.factsLocked(authorization),
            .shell = session.shell,
            .cwd = session.cwd,
            .command = session.command,
        } } },
    ) catch return error.OutOfMemory;
}

fn resizeAction(
    session: *Session,
    request: contracts.ResizeRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    const authorization = try session.durable.authorize(
        request.authority.?,
        .resize,
    );
    session.mutex.lockUncancelable(zio);
    const fd = session.master_fd;
    const valid = session.lifecycle == .starting or session.lifecycle == .running;
    if (!valid or fd == null) {
        session.mutex.unlock(zio);
        return error.InvalidLifecycle;
    }
    if (!session.screen_available) {
        session.mutex.unlock(zio);
        return error.ScreenCorrupt;
    }
    const previous_dimensions = session.dimensions;
    const now_ms = io_mod.milliTimestamp();
    session.durable.check_resize_capacity(request.dimensions) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    const previous_payload = session.engine.checkpointPayload(session.alloc) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    defer session.alloc.free(previous_payload);
    var resized_engine = terminal_engine.Grid.restoreCheckpoint(
        session.alloc,
        previous_payload,
    ) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    var resized_engine_owned = true;
    defer if (resized_engine_owned) resized_engine.deinit();
    resized_engine.resize(
        request.dimensions.columns,
        request.dimensions.rows,
    ) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    session.durable.resize(request.dimensions, now_ms) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    session.engine.deinit();
    session.engine = resized_engine;
    resized_engine_owned = false;
    session.dimensions = request.dimensions;
    session.mutex.unlock(zio);
    resizeFd(fd.?, request.dimensions) catch |err| {
        rollbackDurableResize(
            session,
            fd.?,
            previous_dimensions,
            previous_payload,
        );
        return err;
    };
    if (!session.signalNative(std.c.SIG.WINCH)) {
        rollbackDurableResize(
            session,
            fd.?,
            previous_dimensions,
            previous_payload,
        );
        return error.ProcessIdentityUnavailable;
    }
    session.mutex.lockUncancelable(zio);
    session.checkpointLocked(session.durable.output_cursor(), now_ms) catch |err| {
        session.mutex.unlock(zio);
        rollbackDurableResize(
            session,
            fd.?,
            previous_dimensions,
            previous_payload,
        );
        return err;
    };
    session.mutex.unlock(zio);
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .resize = .{
            .session = session.factsLocked(authorization),
            .dimensions = request.dimensions,
        } } },
    ) catch return error.OutOfMemory;
}

fn rollbackDurableResize(
    session: *Session,
    fd: std.posix.fd_t,
    dimensions: contracts.Dimensions,
    checkpoint_payload: []const u8,
) void {
    resizeFd(fd, dimensions) catch |err| {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        debug_trace.logf(
            "terminal_host",
            "terminal resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    if (!session.signalNative(std.c.SIG.WINCH)) {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        debug_trace.logf(
            "terminal_host",
            "terminal resize rollback signal failed id={s}",
            .{session.id},
        );
        return;
    }
    restoreDurableResize(session, dimensions, checkpoint_payload);
}

fn restoreDurableResize(
    session: *Session,
    dimensions: contracts.Dimensions,
    checkpoint_payload: []const u8,
) void {
    var restored = terminal_engine.Grid.restoreCheckpoint(
        session.alloc,
        checkpoint_payload,
    ) catch |err| {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        debug_trace.logf(
            "terminal_host",
            "screen resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    var restored_owned = true;
    defer if (restored_owned) restored.deinit();
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    session.durable.resize(dimensions, io_mod.milliTimestamp()) catch |err| {
        session.screen_available = false;
        debug_trace.logf(
            "terminal_host",
            "durable resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    session.engine.deinit();
    session.engine = restored;
    restored_owned = false;
    session.dimensions = dimensions;
    session.screen_available = true;
    session.checkpointLocked(
        session.durable.output_cursor(),
        io_mod.milliTimestamp(),
    ) catch |err| debug_trace.logf(
        "terminal_host",
        "screen resize rollback checkpoint failed id={s} err={s}",
        .{ session.id, @errorName(err) },
    );
}

fn signalAction(
    session: *Session,
    request: contracts.SignalRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    const authorization = try session.durable.authorize(
        request.authority.?,
        .signal,
    );
    if (!(try session.signalTerminalProcesses(request.signal) orelse false)) {
        return error.ProcessIdentityUnavailable;
    }
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .signal = .{
            .session = session.factsLocked(authorization),
            .signal = request.signal,
        } } },
    ) catch return error.OutOfMemory;
}

fn terminalSignalCompleted(
    descendants: process_tree.DeliverySummary,
    shell_group: ProcessGroupDelivery,
) bool {
    return !descendants.incomplete and shell_group != .failed;
}

fn processGroupMissing(pid: std.posix.pid_t) bool {
    while (true) switch (std.c.errno(std.c.kill(
        -pid,
        @fromBackingInt(@intCast(0)),
    ))) {
        .SUCCESS, .PERM => return false,
        .INTR => continue,
        .SRCH => return true,
        else => return false,
    };
}

test "terminal signaling accepts a process group that exited during descendant delivery" {
    try std.testing.expect(terminalSignalCompleted(
        .{ .delivered = 1 },
        .missing,
    ));
    try std.testing.expect(!terminalSignalCompleted(
        .{ .delivered = 1, .incomplete = true },
        .missing,
    ));
}

test "a terminal signal whose scan skipped an unreadable process still completes" {
    var tracker = try process_tree.Tracker.init(std.testing.allocator);
    defer tracker.deinit();
    tracker.scan_incomplete = true;

    const delivery = tracker.signalOutsideProcessGroupChecked(std.posix.SIG.TERM, 1);

    try std.testing.expect(terminalSignalCompleted(delivery, .delivered));
}

/// Whether `raw`, the value of `FX_TEST_TERMINAL_FAIL_CANCELLATION_OPEN`,
/// makes the next cancellation fail to open its session. Only an on value such
/// as `1` turns it on.
fn cancellationOpenFails(raw: ?[]const u8) bool {
    return env_settings.testSwitchOn(raw);
}

fn failSignalStageForTest(stage: []const u8) bool {
    const requested = io_mod.getenv("FX_TEST_TERMINAL_FAIL_SIGNAL_STAGE") orelse
        return false;
    return std.mem.eql(u8, requested, stage);
}

fn forceCloseSignalIncomplete(tree_complete: ?bool) bool {
    return tree_complete == null or !tree_complete.?;
}

fn closeAction(
    session: *Session,
    request: contracts.CloseRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    const close_started_at = io_mod.milliTimestamp();
    requireCloseCandidate(
        session.id,
        session.durable.begin_close(request.authority.?, close_started_at),
    ) catch |err| {
        session.write_mutex.unlock(zio);
        return err;
    };
    session.mutex.lockUncancelable(zio);
    session.input_quiesced = true;
    session.close_committed = true;
    session.mutex.unlock(zio);
    session.write_mutex.unlock(zio);

    session.mutex.lockUncancelable(zio);
    var still_live = session.lifecycle == .starting or
        session.lifecycle == .running;
    session.mutex.unlock(zio);
    var force_signal_attempted = false;
    var force_tree_complete: ?bool = null;
    if (still_live) {
        const delivered = if (request.policy == .force) blk: {
            const tree_complete = session.signalTerminalProcesses(.kill) catch |err| {
                force_signal_attempted = true;
                debug_trace.logf(
                    "terminal_host",
                    "force close tree signal failed id={s} err={s}; falling back to shell group",
                    .{ session.id, @errorName(err) },
                );
                break :blk session.signalProcess(.kill);
            };
            if (tree_complete) |complete| {
                force_signal_attempted = true;
                force_tree_complete = complete;
                break :blk complete;
            }
            break :blk false;
        } else session.signalProcess(.terminate);
        if (!delivered) session.markLost();
    }
    if (request.policy == .graceful and still_live) {
        const started = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - started < graceful_close_ms) {
            session.mutex.lockUncancelable(zio);
            const done = session.lifecycle != .starting and
                session.lifecycle != .running;
            session.mutex.unlock(zio);
            if (done) break;
            io_mod.sleep(wait_poll_ns);
        }
        session.mutex.lockUncancelable(zio);
        still_live = session.lifecycle == .starting or
            session.lifecycle == .running;
        session.mutex.unlock(zio);
        if (still_live and !session.killTerminal()) session.markLost();
    }

    if (still_live) {
        const started = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - started < graceful_close_ms) {
            session.mutex.lockUncancelable(zio);
            still_live = session.lifecycle == .starting or
                session.lifecycle == .running;
            session.mutex.unlock(zio);
            if (!still_live) break;
            io_mod.sleep(wait_poll_ns);
        }
        if (still_live) session.markLost();
    }

    session.mutex.lockUncancelable(zio);
    session.lifecycle = .closed;
    session.mutex.unlock(zio);
    session.sendEndNoticeIfEnded();
    session.finalizeBackend();
    session.settleKeptLauncher();
    try session.durable.finish_close(io_mod.milliTimestamp());
    if (force_signal_attempted and forceCloseSignalIncomplete(force_tree_complete)) {
        return contracts.OwnedResult.init(
            session.alloc,
            .{ .failure = .{
                .action = .close,
                .code = .session_lost,
                .session_id = session.id,
            } },
        ) catch return error.OutOfMemory;
    }
    var facts = session.durable.facts();
    facts.next_actions = .{};
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .close = .{
            .session = facts,
            .policy = request.policy,
        } } },
    ) catch return error.OutOfMemory;
}

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
extern "c" fn tcsetpgrp(fd: c_int, pgrp: std.c.pid_t) c_int;

fn formatLinuxPtsPath(buf: *[32]u8, pty_number: c_uint) [*:0]const u8 {
    const prefix = "/dev/pts/";
    @memcpy(buf[0..prefix.len], prefix);
    var digits: [16]u8 = undefined;
    var value: u32 = pty_number;
    var digit_count: usize = 0;
    while (true) {
        digits[digit_count] = @intCast('0' + (value % 10));
        digit_count += 1;
        value /= 10;
        if (value == 0) break;
    }
    for (0..digit_count) |index| {
        buf[prefix.len + index] = digits[digit_count - 1 - index];
    }
    buf[prefix.len + digit_count] = 0;
    return @ptrCast(buf);
}

fn unlockAndResolveLinuxPts(master: std.posix.fd_t, path_buf: *[32]u8) ![:0]const u8 {
    var unlock: c_int = 0;
    if (std.c.ioctl(master, ioctl_set_pty_lock, &unlock) != 0) {
        return error.PtyUnavailable;
    }
    var pty_number: c_uint = 0;
    if (std.c.ioctl(master, ioctl_get_pty_number, &pty_number) != 0) {
        return error.PtyUnavailable;
    }
    return std.mem.span(formatLinuxPtsPath(path_buf, pty_number));
}

fn openPty() !Pty {
    if (!isSupported()) return error.TerminalHostUnsupported;
    const master_flags = std.posix.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    };
    if (comptime builtin.target.os.tag == .linux) {
        // Use Linux's devpts ioctls directly so static musl builds avoid
        // musl's pty.c -> snprintf -> vfprintf + soft-float f128 pull-in.
        const master = std.posix.openatZ(
            std.posix.AT.FDCWD,
            "/dev/ptmx",
            master_flags,
            0,
        ) catch return error.PtyUnavailable;
        errdefer closeFd(master);
        var path_buf: [32]u8 = undefined;
        const slave_name = try unlockAndResolveLinuxPts(master, &path_buf);
        const slave = try std.posix.openatZ(
            std.posix.AT.FDCWD,
            slave_name.ptr,
            .{
                .ACCMODE = .RDWR,
                .NOCTTY = true,
                .CLOEXEC = true,
            },
            0,
        );
        return .{ .master = master, .slave = slave };
    }
    const master = posix_openpt(@bitCast(master_flags));
    if (master < 0) return error.PtyUnavailable;
    errdefer closeFd(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) {
        return error.PtyUnavailable;
    }
    const slave_name = ptsname(master) orelse return error.PtyUnavailable;
    const slave = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        slave_name,
        .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        },
        0,
    );
    return .{ .master = master, .slave = slave };
}

test "formatLinuxPtsPath formats unsigned PTY numbers as /dev/pts/N" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("/dev/pts/0", std.mem.span(formatLinuxPtsPath(&buf, 0)));
    try std.testing.expectEqualStrings("/dev/pts/1", std.mem.span(formatLinuxPtsPath(&buf, 1)));
    try std.testing.expectEqualStrings("/dev/pts/42", std.mem.span(formatLinuxPtsPath(&buf, 42)));
    try std.testing.expectEqualStrings("/dev/pts/1048575", std.mem.span(formatLinuxPtsPath(&buf, 1048575)));
    try std.testing.expectEqualStrings("/dev/pts/4294967295", std.mem.span(formatLinuxPtsPath(&buf, std.math.maxInt(u32))));
}

test "openPty unlocks a working PTY with CLOEXEC and matches Linux TIOCGPTN" {
    if (comptime !isSupported()) return;
    const pty = try openPty();
    defer closeFd(pty.master);
    defer closeFd(pty.slave);

    const master_fd_flags = std.posix.system.fcntl(pty.master, std.posix.F.GETFD, @as(usize, 0));
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(master_fd_flags));
    try std.testing.expect((@as(usize, @intCast(master_fd_flags)) & std.posix.FD_CLOEXEC) != 0);

    const slave_fd_flags = std.posix.system.fcntl(pty.slave, std.posix.F.GETFD, @as(usize, 0));
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(slave_fd_flags));
    try std.testing.expect((@as(usize, @intCast(slave_fd_flags)) & std.posix.FD_CLOEXEC) != 0);

    if (comptime builtin.target.os.tag == .linux) {
        var path_buf: [32]u8 = undefined;
        const resolved = try unlockAndResolveLinuxPts(pty.master, &path_buf);
        const libc_name = ptsname(pty.master) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(std.mem.span(libc_name), resolved);
        try std.testing.expectError(error.PtyUnavailable, unlockAndResolveLinuxPts(-1, &path_buf));
    }

    const payload = "pty-ping\n";
    const expected = "pty-ping\r\n";
    const slave_file: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    try slave_file.writeStreamingAll(std.testing.io, payload);
    var read_buf: [32]u8 = undefined;
    var received: usize = 0;
    while (received < expected.len) {
        const n = std.posix.read(pty.master, read_buf[received..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) break;
        received += n;
    }
    try std.testing.expectEqualStrings(expected, read_buf[0..received]);
}

test "PTY output drains use a nonblocking master" {
    if (comptime !isSupported()) return;
    const pty = try openPty();
    defer closeFd(pty.master);
    defer closeFd(pty.slave);

    const result = std.posix.system.fcntl(
        pty.master,
        std.posix.F.GETFL,
        @as(usize, 0),
    );
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(result));
    const flags: usize = @intCast(result);
    const nonblocking = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expect(flags & nonblocking != 0);
}

/// Sets the window size of the terminal `fd`; its kernel signals the
/// terminal's foreground process group.
pub fn resizeFd(fd: std.posix.fd_t, dimensions: contracts.Dimensions) !void {
    var size = std.posix.winsize{
        .row = dimensions.rows,
        .col = dimensions.columns,
        .xpixel = 0,
        .ypixel = 0,
    };
    if (std.c.ioctl(
        fd,
        ioctl_set_window_size,
        &size,
    ) < 0) return error.ResizeFailed;
}

fn setEcho(fd: std.posix.fd_t, enabled: bool) !void {
    var termios = try io_mod.tcgetattr(fd);
    termios.lflag.ECHO = enabled;
    try io_mod.tcsetattr(fd, .NOW, termios);
}

fn closeFd(fd: std.posix.fd_t) void {
    (std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    }).close(io_mod.getIo());
}

fn readExactFd(fd: std.posix.fd_t, destination: []u8) !void {
    var offset: usize = 0;
    while (offset < destination.len) {
        const count = try std.posix.read(fd, destination[offset..]);
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

fn receiveSocketExact(
    socket: std.Io.net.Socket,
    destination: []u8,
    timeout_ms: i64,
) !void {
    var offset: usize = 0;
    while (offset < destination.len) {
        const incoming = try socket.receiveTimeout(
            io_mod.getIo(),
            destination[offset..],
            .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(timeout_ms),
            } },
        );
        if (incoming.data.len == 0) return error.EndOfStream;
        offset += incoming.data.len;
    }
}

fn writeNonblocking(io: std.Io, file: anytype, bytes: []const u8) !?PartialWrite {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = file.writeStreaming(io, &.{}, &.{bytes[written..]}, 1) catch |err| if (err == error.WouldBlock) break else return err;
        if (n == 0) break;
        written += n;
    } else return null;
    return .{ .written = @intCast(written), .total = @intCast(bytes.len) };
}

fn writeAllFd(
    fd: std.posix.fd_t,
    bytes: []const u8,
    nonblocking: bool,
) !void {
    const file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = nonblocking },
    };
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

const ControlFrame = struct {
    kind: ControlKind,
    value: u32,
};

fn writeControlFd(fd: std.posix.fd_t, kind: ControlKind, value: u32) !void {
    var bytes: [control_frame_len]u8 = undefined;
    bytes[0] = @backingInt(kind);
    std.mem.writeInt(u32, bytes[1..5], value, .little);
    try writeAllFd(fd, &bytes, false);
}

fn readControlFile(file: std.Io.File) !ControlFrame {
    var bytes: [control_frame_len]u8 = undefined;
    try readExactFd(file.handle, &bytes);
    return .{
        .kind = switch (bytes[0]) {
            1 => .prepared,
            2 => .shell_ready,
            3 => .command_started,
            4 => .command_exited,
            5 => .command_signal,
            6 => .startup_failed,
            7 => .invalid_term,
            else => return error.InvalidControlFrame,
        },
        .value = std.mem.readInt(u32, bytes[1..5], .little),
    };
}

fn outputMain(session: *Session) void {
    defer {
        session.output_active.store(false, .release);
        if (session.command_boundary_requested.swap(false, .acq_rel)) {
            session.command_boundary_done.set(io_mod.getIo());
        }
        session.output_done.set(io_mod.getIo());
    }
    var buffer: [256 * 1024]u8 = undefined;
    const fd = session.masterFd() orelse return;
    while (!session.output_stop.load(.acquire)) {
        if (session.command_boundary_requested.load(.acquire)) {
            while (readOutputChunk(session, fd, &buffer, 0) catch return) {}
            session.commitStartupBoundary();
            session.command_boundary_requested.store(false, .release);
            session.command_boundary_done.set(io_mod.getIo());
            continue;
        }
        _ = readOutputChunk(
            session,
            fd,
            &buffer,
            control_poll_ms,
        ) catch break;
    }
}

fn controlMain(session: *Session) void {
    defer {
        session.backend_done.set(io_mod.getIo());
        session.markNotLive();
    }
    const control = session.controlFile() orelse return;
    while (true) {
        const frame = readControlFile(control) catch {
            const zio = io_mod.getIo();
            session.mutex.lockUncancelable(zio);
            const reported = session.term != null or
                session.start_failure != null;
            session.mutex.unlock(zio);
            if (!reported) session.markLost();
            break;
        };
        switch (frame.kind) {
            .command_exited,
            .command_signal,
            .startup_failed,
            .invalid_term,
            => {
                // A child that holds the terminal can keep its output from
                // draining long after the command ended.
                session.markCommandEnded();
                if (!(builtin.is_test and test_end_before_drain)) {
                    session.output_done.waitUncancelable(io_mod.getIo());
                }
            },
            .prepared, .shell_ready, .command_started => {},
        }
        session.handleControl(frame);
    }
    session.awaitLauncherEnd();

    session.output_done.waitUncancelable(io_mod.getIo());
    if (session.output_thread) |thread| {
        thread.join();
        session.output_thread = null;
    }

    maybeDelayForTest("FX_TEST_TERMINAL_BACKEND_CLEANUP_DELAY_MS");

    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    session.mutex.lockUncancelable(zio);
    const master_fd = session.master_fd;
    const control_file = session.control_file;
    const liveness_file = session.liveness_file;
    session.master_fd = null;
    session.control_file = null;
    session.liveness_file = null;
    session.mutex.unlock(zio);
    if (master_fd) |fd| closeFd(fd);
    if (control_file) |file| file.close(zio);
    if (liveness_file) |file| file.close(zio);
    session.write_mutex.unlock(zio);
}

fn readOutputChunk(
    session: *Session,
    fd: std.posix.fd_t,
    buffer: []u8,
    timeout_ms: i32,
) !bool {
    const total = try readAvailableFd(fd, buffer, timeout_ms);
    if (total == 0) return false;
    session.appendOutput(buffer[0..total]);
    return true;
}

fn readAvailableFd(
    fd: std.posix.fd_t,
    buffer: []u8,
    timeout_ms: i32,
) !usize {
    var total: usize = 0;
    var poll_timeout = timeout_ms;
    while (total < buffer.len) {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        _ = try std.posix.poll(&poll_fds, poll_timeout);
        const revents = poll_fds[0].revents;
        if (revents == 0) break;
        if (revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) {
            if (total == 0) return error.EndOfStream;
            break;
        }
        const count = std.posix.read(fd, buffer[total..]) catch |err| {
            if (err == error.WouldBlock) {
                if (total == 0 and
                    revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0)
                {
                    return error.EndOfStream;
                }
                break;
            }
            if (total != 0) break;
            return err;
        };
        if (count == 0) {
            if (total == 0) return error.EndOfStream;
            break;
        }
        total += count;
        poll_timeout = 1;
    }
    return total;
}

test "terminal output drain reads final bytes after peer close" {
    if (comptime !isSupported()) return;
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(
        std.c.AF.UNIX,
        std.c.SOCK.STREAM,
        0,
        &handles,
    ) != 0) return error.SocketPairFailed;
    defer closeFd(handles[0]);
    const sentinel = "FINAL_OUTPUT_SENTINEL";
    try (std.Io.File{
        .handle = handles[1],
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), sentinel);
    closeFd(handles[1]);

    var buffer: [128]u8 = undefined;
    const count = try readAvailableFd(handles[0], &buffer, 1000);
    try std.testing.expectEqualStrings(sentinel, buffer[0..count]);
    try std.testing.expectError(
        error.EndOfStream,
        readAvailableFd(handles[0], &buffer, 0),
    );
}

/// The places where a test holds a call to run another while a start has not returned: the record is saved, the resident is registered, the command runs and the start waits for it, and an `inspect` holds the copy that `open_terminal` made.
pub const GapPoint = enum { record_saved, resident_registered, launched, copy_held };

/// Test builds only, as `test_after_listing` in `doctor_probes.zig`: a test sets it to hold a call at a `GapPoint`.
pub var test_gap: if (builtin.is_test) ?*const fn (point: GapPoint, session_id: []const u8) void else void = if (builtin.is_test) null else {};

fn reachedGap(point: GapPoint, session_id: []const u8) void {
    if (builtin.is_test) if (test_gap) |hook| hook(point, session_id);
}

/// Test builds only: a test sets it to run code once a start has started the
/// terminal's backend threads and before it releases the launcher, such as to
/// end the launcher and wait for `backend_done`, so that the backend has
/// closed the terminal's files by the time the start goes on.
pub var test_after_backend_start: if (builtin.is_test) ?*const fn (
    launcher_pid: std.posix.pid_t,
    backend_done: *std.Io.Event,
) void else void = if (builtin.is_test) null else {};

/// Test builds only: a test sets it to run code once the exit close has
/// recorded a terminal's process tree and before it hangs the terminal up, so
/// a process can start in that gap. It gets the terminal's id and its
/// launcher's pid.
pub var test_after_exit_record: if (builtin.is_test) ?*const fn (
    session_id: []const u8,
    launcher_pid: ?std.posix.pid_t,
) void else void = if (builtin.is_test) null else {};

/// Test builds only: a test sets it to run code once the exit close has killed
/// a terminal's recorded processes and before it ends what is left in the
/// terminal's session. It gets the terminal's id.
pub var test_before_session_end: if (builtin.is_test) ?*const fn (session_id: []const u8) void else void =
    if (builtin.is_test) null else {};

/// Test builds only: a test sets it to run code once the exit close has
/// decided to end the launcher's session and before it does. It gets the
/// session and the launcher's pid.
var test_after_launcher_decision: if (builtin.is_test) ?*const fn (session: *Session, pid: std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};

/// What happens to a terminal's launcher on the host's side.
pub const LauncherEvent = enum {
    /// It started and its identity is recorded.
    started,
    /// Its control channel ended, so it is exiting. It may not be an exited
    /// process yet: macOS shows a session leader as exited only at the end of
    /// its exit.
    exiting,
    /// It ended, and the host keeps it uncollected because its session may
    /// still hold a process.
    kept,
    /// The host collected it.
    collected,
};

/// Test builds only: a test sets it to see each `LauncherEvent`, with the
/// terminal's id and the launcher's pid.
pub var test_launcher_event: if (builtin.is_test) ?*const fn (
    event: LauncherEvent,
    session_id: []const u8,
    launcher_pid: std.posix.pid_t,
) void else void = if (builtin.is_test) null else {};

/// Test builds only. The test "killing a terminal ends what a process outside
/// its group started before its stop landed" (`client.zig`) sets it to run,
/// with the pid of the terminal's shell, right after a kill has sent a stop to
/// each process it found: the moment a stop that has not landed yet lets a
/// process start more.
pub var test_after_stop: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only: when set, the control thread handles a terminal's end
/// without waiting for its PTY to drain. macOS ends a PTY's output once the
/// session leader exits, even while a late child still holds the PTY, and
/// Linux does not, so a test sets this to get the macOS order on either OS.
pub var test_end_before_drain: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// Test builds only: when set, a start fails to start the terminal's control
/// thread, after it started the output thread.
var test_fail_control_thread_start: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// Test builds only: a test sets it to run code right before a start whose
/// control thread did not start closes the terminal. It gets the session.
var test_before_failed_start_closes_terminal: if (builtin.is_test) ?*const fn (session: *Session) void else void =
    if (builtin.is_test) null else {};

/// Test builds only: when set, the host never writes the release byte that
/// lets the launcher run the terminal's command, so the launcher keeps waiting
/// for it.
pub var test_hold_release: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

fn maybeDelayForTest(name: []const u8) void {
    const value = io_mod.getenv(name) orelse return;
    const delay_ms = std.fmt.parseInt(u64, value, 10) catch return;
    const bounded_ms = @min(delay_ms, 5_000);
    const delay_ns = std.math.mul(
        u64,
        bounded_ms,
        std.time.ns_per_ms,
    ) catch return;
    io_mod.sleep(delay_ns);
}

fn signalTestBarrier(name: []const u8) void {
    const path = io_mod.getenvAbsolutePath(name) orelse return;
    var file = std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        path,
        .{ .truncate = true },
    ) catch return;
    file.close(io_mod.getIo());
}

fn outcomeFromTerm(term: std.process.Child.Term) ?contracts.ReturnOutcome {
    return switch (term) {
        .exited => |code| .{ .exited = code },
        .signal => |signal| .{ .signal = @backingInt(signal) },
        .stopped, .unknown => null,
    };
}

fn returnOutcomeIsTerminal(outcome: contracts.ReturnOutcome) bool {
    return switch (outcome) {
        .exited, .signal => true,
        .started,
        .condition_met,
        .safety_ceiling,
        .cancelled,
        => false,
    };
}

fn launchFailureCode(err: anyerror) contracts.StructuredErrorCode {
    return switch (err) {
        error.MissingLoginShell => .shell_unavailable,
        error.PtyUnavailable,
        error.ResizeFailed,
        error.TerminalHostUnsupported,
        error.LauncherNotPrepared,
        => .pty_unavailable,
        error.UnsupportedBackend => .unsupported_host,
        error.RelativeShellPath,
        error.UnsupportedShell,
        error.LauncherConfigTooLarge,
        => .invalid_request,
        else => .startup_failed,
    };
}

fn signalValue(signal: contracts.Signal) std.c.SIG {
    return switch (signal) {
        .hangup => std.c.SIG.HUP,
        .interrupt => std.c.SIG.INT,
        .quit => std.c.SIG.QUIT,
        .terminate => std.c.SIG.TERM,
        .kill => std.c.SIG.KILL,
    };
}

fn signalFromInt(value: u32) ?std.posix.SIG {
    if (value == 0 or value > 255) return null;
    return @fromBackingInt(@intCast(value));
}

fn projectedFacts(
    facts: contracts.SessionFacts,
    authorization: terminal_store.Authorization,
) contracts.SessionFacts {
    var projected = facts;
    projected.next_actions = contracts.project_next_actions(
        facts.lifecycle,
        authorization.controls,
        authorization.actor,
        facts.attention,
    );
    return projected;
}

fn encodeWritePayload(
    alloc: Allocator,
    payload: contracts.WritePayload,
) Allocator.Error!std.ArrayList(u8) {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);
    switch (payload) {
        .text, .paste => |bytes| try result.appendSlice(alloc, bytes),
        .keys => |keys| for (keys) |key| {
            try result.appendSlice(alloc, keySequence(key));
        },
        .controls => |controls| for (controls) |control| {
            const byte = if (control.character == '?')
                @as(u8, 0x7f)
            else
                std.ascii.toUpper(control.character) & 0x1f;
            try result.append(alloc, byte);
        },
    }
    return result;
}

fn keySequence(key: contracts.NamedKey) []const u8 {
    return switch (key) {
        .enter => "\r",
        .tab => "\t",
        .escape => "\x1b",
        .backspace => "\x7f",
        .delete => "\x1b[3~",
        .insert => "\x1b[2~",
        .arrow_up => "\x1b[A",
        .arrow_down => "\x1b[B",
        .arrow_left => "\x1b[D",
        .arrow_right => "\x1b[C",
        .home => "\x1b[H",
        .end => "\x1b[F",
        .page_up => "\x1b[5~",
        .page_down => "\x1b[6~",
    };
}

test "write payload encoding preserves text paste keys and controls" {
    const alloc = std.testing.allocator;
    var text = try encodeWritePayload(alloc, .{ .text = "a\x00b" });
    defer text.deinit(alloc);
    try std.testing.expectEqualSlices(u8, "a\x00b", text.items);

    var paste = try encodeWritePayload(alloc, .{ .paste = "\xff\n" });
    defer paste.deinit(alloc);
    try std.testing.expectEqualSlices(u8, "\xff\n", paste.items);

    var keys = try encodeWritePayload(
        alloc,
        .{ .keys = &.{
            .enter,
            .tab,
            .escape,
            .backspace,
            .delete,
            .insert,
            .arrow_up,
            .arrow_down,
            .arrow_left,
            .arrow_right,
            .home,
            .end,
            .page_up,
            .page_down,
        } },
    );
    defer keys.deinit(alloc);
    try std.testing.expectEqualSlices(
        u8,
        "\r\t\x1b\x7f\x1b[3~\x1b[2~\x1b[A\x1b[B\x1b[D\x1b[C\x1b[H\x1b[F\x1b[5~\x1b[6~",
        keys.items,
    );

    var controls = try encodeWritePayload(
        alloc,
        .{ .controls = &.{
            .{ .character = 'c' },
            .{ .character = '?' },
        } },
    );
    defer controls.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &.{ 3, 0x7f }, controls.items);
}

test "terminal outcomes preserve exact exit and signal status" {
    try std.testing.expectEqual(
        contracts.ReturnOutcome{ .exited = 23 },
        outcomeFromTerm(.{ .exited = 23 }).?,
    );
    try std.testing.expectEqual(
        contracts.ReturnOutcome{ .signal = @backingInt(std.posix.SIG.TERM) },
        outcomeFromTerm(.{ .signal = .TERM }).?,
    );
    try std.testing.expect(outcomeFromTerm(.{ .unknown = 1 }) == null);
    try std.testing.expect(outcomeFromTerm(.{ .stopped = .STOP }) == null);
    try std.testing.expectEqual(
        std.posix.SIG.SEGV,
        signalFromInt(@backingInt(std.posix.SIG.SEGV)).?,
    );
    try std.testing.expect(signalFromInt(0) == null);
    try std.testing.expect(signalFromInt(256) == null);
}

test "terminal signal completion requires checked descendants and shell group" {
    try std.testing.expect(terminalSignalCompleted(.{}, .delivered));
    try std.testing.expect(!terminalSignalCompleted(.{
        .delivered = 1,
        .incomplete = true,
    }, .delivered));
    try std.testing.expect(!terminalSignalCompleted(.{}, .failed));
}

test "force close fallback does not erase an incomplete tree operation" {
    try std.testing.expect(!forceCloseSignalIncomplete(true));
    try std.testing.expect(forceCloseSignalIncomplete(false));
    try std.testing.expect(forceCloseSignalIncomplete(null));
}

fn ignoreWorkUpdate(_: ?*anyopaque, _: bool) void {}

const WorkProbe = struct {
    live: isize = 0,
    updates: usize = 0,

    fn update(raw: ?*anyopaque, added: bool) void {
        const self: *WorkProbe = @ptrCast(@alignCast(raw.?));
        self.live += if (added) 1 else -1;
        self.updates += 1;
    }
};

const TestDurableFixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    profile: terminal_store.ProfileStore,

    fn init(alloc: Allocator) !TestDurableFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        var root = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(
            std.testing.io,
            ".",
            .{ .iterate = true, .follow_symlinks = false },
        ) };
        defer root.close();
        var fx = try io_mod.openOrCreateVerifiedPrivateDir(&root, ".fx");
        defer fx.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx, "sessions");
        defer sessions.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(
            &sessions,
            "terminal-test-owner",
        );
        owner.close();
        return .{
            .alloc = alloc,
            .tmp = tmp,
            .home = home,
            .profile = try terminal_store.ProfileStore.init(
                alloc,
                home,
                process_provider_mod.process_identity_test_provider,
            ),
        };
    }

    fn deinit(self: *TestDurableFixture) void {
        self.profile.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn testPersistence(cwd: []const u8) contracts.StartPersistence {
    return .{
        .grant = .{
            .principal = .{
                .profile_user = "terminal-test",
                .durable_session_id = "terminal-test-owner",
                .workspace_root = cwd,
                .cwd = cwd,
                .transport_role = .interactive,
                .backend = .native,
            },
            .actor = .agent,
            .controls = .full(),
            .generation = .{ .value = 1 },
        },
        .proof = .{ .bytes = @splat(7) },
    };
}

fn checkSessionInitAllocationFailures(alloc: Allocator) !void {
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-allocation");
    var id_owned = true;
    errdefer if (id_owned) alloc.free(id);
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf ready",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "ready" },
        },
        testPersistence("/workspace"),
    );
    id_owned = false;
    defer session.deinitUnlaunched();
}

test "session initialization owns durable resources" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSessionInitAllocationFailures,
        .{},
    );
}

test "terminal state does not release live work before backend cleanup" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-live-cleanup");
    var probe: WorkProbe = .{};
    var session = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.markLive();
    session.lifecycle = .running;
    session.setTerm(.{ .exited = 0 });
    try std.testing.expectEqual(@as(isize, 1), probe.live);
    try std.testing.expect(!session.isRecyclable());

    session.markNotLive();
    try std.testing.expectEqual(@as(isize, 0), probe.live);
    try std.testing.expect(session.isRecyclable());
    session.markNotLive();
    try std.testing.expectEqual(@as(usize, 2), probe.updates);
}

/// Records the end notices a session test's terminal sends.
const SessionEndNotices = struct {
    var count: u32 = 0;
    var last_id: u64 = 0;

    fn notify(id: u64) void {
        count += 1;
        last_id = id;
    }
};

test "a terminal whose output the journal refuses is lost and sends its end notice once" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-journal-loss");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf ready",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    session.lifecycle = .running;
    SessionEndNotices.count = 0;
    session.attachEndNotice(.{ .id = 21, .notify = SessionEndNotices.notify });
    try std.testing.expectEqual(@as(u32, 0), SessionEndNotices.count);
    try std.testing.expectEqual(@as(?u64, 21), session.endNoticeId());

    fixture.profile.options.fail_at = .append;
    session.appendOutput("refused");
    try std.testing.expectEqual(contracts.Lifecycle.lost, session.lifecycle);
    try std.testing.expectEqual(@as(u32, 1), SessionEndNotices.count);
    try std.testing.expectEqual(@as(u64, 21), SessionEndNotices.last_id);
    session.appendOutput("refused again");
    try std.testing.expectEqual(@as(u32, 1), SessionEndNotices.count);
}

test "durable journal preserves startup matches" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-retention");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf ready",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "ready" },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.command_start_cursor = .{ .segment = 1, .offset = 0 };
    session.lifecycle = .running;
    session.appendOutput("ready");
    const noise: [64]u8 = @splat('x');
    session.appendOutput(&noise);
    try std.testing.expectEqual(@as(u64, 1), session.durable.record.output_cursor.segment);
    try std.testing.expect(session.startup_match_seen);
    try std.testing.expectEqual(
        contracts.ReturnOutcome.condition_met,
        session.matchConditionLocked(.{ .match = "ready" }, io_mod.milliTimestamp()).?,
    );
}

test "command start match ignores profile output before its cursor" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-command-boundary");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf boundary-match",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "boundary-match" },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.appendOutput("profile boundary-match\n");
    try std.testing.expect(!session.startup_match_seen);
    try std.testing.expect(session.matchConditionLocked(
        .{ .match = "boundary-match" },
        io_mod.milliTimestamp(),
    ) == null);

    session.command_start_cursor = session.durable.record.output_cursor;
    session.last_output_ms = io_mod.milliTimestamp();
    session.lifecycle = .running;
    session.appendOutput("target boundary-match\n");
    try std.testing.expect(session.startup_match_seen);
    try std.testing.expectEqual(
        contracts.ReturnOutcome.condition_met,
        session.matchConditionLocked(
            .{ .match = "boundary-match" },
            io_mod.milliTimestamp(),
        ).?,
    );
}

test "split partial bytes remain opaque and ordered" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-partial-bytes");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.appendOutput(&.{ 0xf0, 0x9f });
    session.appendOutput(&.{0x92});
    session.appendOutput(&.{ 0xa9, 0x00, 0xff });
    var page = try session.durable.read(
        alloc,
        .{ .segment = 1, .offset = 0 },
        16,
    );
    defer page.deinit(alloc);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0xf0, 0x9f, 0x92, 0xa9, 0x00, 0xff },
        page.output,
    );
    try std.testing.expectEqual(
        contracts.RawCursor{ .segment = 1, .offset = 6 },
        session.durable.record.output_cursor,
    );
}

test "checkpoint plus contiguous observational replay equals live screen" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-screen-replay");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 4, .columns = 12 },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.appendOutput("hello\x1b[2;");
    const checkpoint_cursor = session.durable.record.output_cursor;
    try session.checkpointLocked(checkpoint_cursor, io_mod.milliTimestamp());
    try session.durable.append("3H\xe7\x95\x8c\x1b[6n", io_mod.milliTimestamp());
    var live_result = try session.engine.feedMode(
        "3H\xe7\x95\x8c\x1b[6n",
        .native_live,
    );
    defer live_result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), live_result.replies.items.len);
    try std.testing.expectEqual(
        checkpoint_cursor,
        switch (session.durable.record.screen_recovery) {
            .available => |envelope| envelope.applied_cursor,
            .unavailable => return error.TestUnexpectedResult,
        },
    );

    var recovered = try reconstructEngine(alloc, &session.durable);
    defer recovered.deinit();
    const live_payload = try session.engine.checkpointPayload(alloc);
    defer alloc.free(live_payload);
    const recovered_payload = try recovered.checkpointPayload(alloc);
    defer alloc.free(recovered_payload);
    try std.testing.expectEqualSlices(u8, live_payload, recovered_payload);

    const unavailable_from = contracts.RawCursor{
        .segment = checkpoint_cursor.segment,
        .offset = checkpoint_cursor.offset + 1,
    };
    session.durable.record.available_from = unavailable_from;
    session.durable.record.raw_gap = .{
        .missing_from = checkpoint_cursor,
        .available_from = unavailable_from,
    };
    session.durable.record.journal_files[0].range.start = unavailable_from;
    session.durable.record.journal_files[0].payload_bytes =
        session.durable.record.output_cursor.offset - unavailable_from.offset;
    session.durable.record.journal_payload_bytes =
        session.durable.record.journal_files[0].payload_bytes;
    try std.testing.expectError(
        error.ScreenRawGap,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .raw_gap },
        session.durable.facts().screen_recovery,
    );
}

test "many small output chunks checkpoint only at store boundaries" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-checkpoint-boundary");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    var sink = try std.Io.Dir.openFileAbsolute(
        std.testing.io,
        "/dev/null",
        .{ .mode = .write_only },
    );
    defer sink.close(std.testing.io);
    session.master_fd = sink.handle;

    for (0..64) |_| session.appendOutput("x");
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_generation,
    );

    const block: [256 * 1024]u8 = @splat('y');
    for (0..4) |_| session.appendOutput(&block);
    try std.testing.expectEqual(
        @as(u64, 1),
        session.durable.record.checkpoint_generation,
    );
    try std.testing.expectEqual(
        session.durable.record.output_cursor,
        switch (session.durable.record.screen_recovery) {
            .available => |checkpoint| checkpoint.applied_cursor,
            .unavailable => return error.TestUnexpectedResult,
        },
    );

    for (0..64) |_| session.appendOutput("z");
    try std.testing.expectEqual(
        @as(u64, 1),
        session.durable.record.checkpoint_generation,
    );
}

test "resize recovery never reflows raw output at final dimensions" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-resize-recovery");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 4 },
        },
        testPersistence("/workspace"),
    );
    var session_owned = true;
    defer if (session_owned) session.deinitUnlaunched();

    try session.durable.append("abcdef", 2);
    var feed = try session.engine.feedMode("abcdef", .native_live);
    feed.deinit(alloc);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try session.engine.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcd", row.items);
    row.clearRetainingCapacity();
    try session.engine.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("ef", row.items);

    const resized = contracts.Dimensions{ .rows = 2, .columns = 6 };
    try session.engine.resize(resized.columns, resized.rows);
    try session.durable.resize(resized, 3);
    session.dimensions = resized;
    try session.checkpointLocked(session.durable.output_cursor(), 4);

    var recovered = try reconstructEngine(alloc, &session.durable);
    defer recovered.deinit();
    const live_payload = try session.engine.checkpointPayload(alloc);
    defer alloc.free(live_payload);
    const recovered_payload = try recovered.checkpointPayload(alloc);
    defer alloc.free(recovered_payload);
    try std.testing.expectEqualSlices(u8, live_payload, recovered_payload);

    var raw_at_final_size = try terminal_engine.Grid.init(
        alloc,
        resized.columns,
        resized.rows,
    );
    defer raw_at_final_size.deinit();
    var raw_feed = try raw_at_final_size.feedMode("abcdef", .journal_replay);
    raw_feed.deinit(alloc);
    row.clearRetainingCapacity();
    try raw_at_final_size.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcdef", row.items);
    row.clearRetainingCapacity();
    try session.engine.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcd", row.items);

    // Outside an escape, the checkpoint names revision three in its envelope
    // and its payload, which fx before revision four restores too.
    const revision_three: u16 = 3;
    {
        var written = (try session.durable.load_checkpoint(alloc)).?;
        defer written.deinit(alloc);
        try std.testing.expectEqual(revision_three, written.envelope.engine_schema_revision);
        try std.testing.expectEqual(revision_three, std.mem.readInt(u16, written.payload[4..6], .little));
    }
    try session.durable.store_checkpoint(.{
        .engine_schema_revision = revision_three,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = @intCast(live_payload.len),
        .checksum = contracts.checkpoint_checksum(live_payload),
    }, live_payload, 5);
    try std.testing.expect(!session.durable.record.raw_replay_exact);
    var revision_three_recovered = try reconstructEngine(alloc, &session.durable);
    defer revision_three_recovered.deinit();
    const revision_three_payload = try revision_three_recovered.checkpointPayload(alloc);
    defer alloc.free(revision_three_payload);
    try std.testing.expectEqualSlices(u8, live_payload, revision_three_payload);

    // Revision two ends before the flag for saved last-column cells, which
    // this session does not have.
    const revision_two: u16 = 2;
    try std.testing.expectEqual(@as(u8, 0), live_payload[live_payload.len - 1]);
    const legacy_payload = try alloc.dupe(u8, live_payload[0 .. live_payload.len - 1]);
    defer alloc.free(legacy_payload);
    std.mem.writeInt(u16, legacy_payload[4..6], revision_two, .little);
    try session.durable.store_checkpoint(.{
        .engine_schema_revision = revision_two,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = @intCast(legacy_payload.len),
        .checksum = contracts.checkpoint_checksum(legacy_payload),
    }, legacy_payload, 5);
    try std.testing.expect(!session.durable.record.raw_replay_exact);
    var legacy_recovered = try reconstructEngine(alloc, &session.durable);
    defer legacy_recovered.deinit();
    const legacy_recovered_payload = try legacy_recovered.checkpointPayload(alloc);
    defer alloc.free(legacy_recovered_payload);
    try std.testing.expectEqualSlices(u8, live_payload, legacy_recovered_payload);

    try session.durable.store_checkpoint(.{
        .engine_schema_revision = terminal_engine.checkpoint_schema_revision + 1,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = @intCast(live_payload.len),
        .checksum = contracts.checkpoint_checksum(live_payload),
    }, live_payload, 5);
    try std.testing.expect(!session.durable.record.raw_replay_exact);
    try std.testing.expectError(
        error.ScreenUnsupported,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .unsupported_schema },
        session.durable.facts().screen_recovery,
    );

    session.deinitUnlaunched();
    session_owned = false;
    const reopened = try fixture.profile.open_terminal(
        "terminal-resize-recovery",
    );
    defer fixture.profile.release_terminal(reopened);
    try std.testing.expectEqual(resized, reopened.record.dimensions);
    try std.testing.expect(!reopened.record.raw_replay_exact);
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .unsupported_schema },
        reopened.facts().screen_recovery,
    );
}

test "a checkpoint inside ESC ( names revision four and restores the escape" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-charset-checkpoint");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 1, .columns = 8 },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    try session.durable.append("A\x1b(", 2);
    var feed = try session.engine.feedMode("A\x1b(", .native_live);
    feed.deinit(alloc);
    try session.checkpointLocked(session.durable.output_cursor(), 3);
    {
        var written = (try session.durable.load_checkpoint(alloc)).?;
        defer written.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 4), written.envelope.engine_schema_revision);
        try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, written.payload[4..6], .little));
    }

    var recovered = try reconstructEngine(alloc, &session.durable);
    defer recovered.deinit();
    var recovered_feed = try recovered.feedMode("BC", .journal_replay);
    recovered_feed.deinit(alloc);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try recovered.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("AC", row.items);
}

test "native protocol replies are independent of either durable write lease" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-reply-leases");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    for ([_]contracts.AttentionState{
        .{ .attention = .agent_wait, .write_lease = .agent },
        .{ .attention = .user_takeover, .write_lease = .human },
    }) |attention| {
        session.durable.record.attention = attention;
        var result = try session.engine.feedMode("\x1b[5n", .native_live);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), result.replies.items.len);
        try std.testing.expectEqualStrings("\x1b[0n", result.replies.items[0].bytes);
    }
}

test "missing corrupt and unsupported checkpoints fall back only with full raw continuity" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-screen-fallback");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 3, .columns = 10 },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    session.appendOutput("fallback");

    const original_recovery = session.durable.record.screen_recovery;
    inline for (.{
        contracts.ScreenUnavailableReason.missing,
        .corrupt,
        .unsupported_schema,
    }) |reason| {
        session.durable.record.screen_recovery = .{ .unavailable = reason };
        var recovered = try reconstructEngine(alloc, &session.durable);
        defer recovered.deinit();
        try std.testing.expectEqual(@as(u21, 'f'), recovered.cellAt(1, 1).?.codepoint);
        try std.testing.expectEqual(
            contracts.ScreenRecovery{ .unavailable = reason },
            session.durable.facts().screen_recovery,
        );
    }

    session.durable.record.screen_recovery = .{ .unavailable = .corrupt };
    session.durable.record.available_from.offset = 1;
    session.durable.record.raw_gap = .{
        .missing_from = .{ .segment = 1, .offset = 0 },
        .available_from = .{ .segment = 1, .offset = 1 },
    };
    session.durable.record.journal_files[0].range.start.offset = 1;
    session.durable.record.journal_files[0].payload_bytes -= 1;
    session.durable.record.journal_payload_bytes -= 1;
    try std.testing.expectError(
        error.ScreenRawGap,
        reconstructEngine(alloc, &session.durable),
    );
    session.durable.record.available_from.offset = 0;
    session.durable.record.raw_gap = null;
    session.durable.record.journal_files[0].range.start.offset = 0;
    session.durable.record.journal_files[0].payload_bytes += 1;
    session.durable.record.journal_payload_bytes += 1;
    session.durable.record.screen_recovery = original_recovery;
}

test "recovery classifiers preserve allocation and transient failures" {
    try std.testing.expectEqual(
        contracts.ScreenUnavailableReason.unsupported_schema,
        engine_checkpoint_unavailable_reason(error.UnsupportedEngineRevision).?,
    );
    try std.testing.expectEqual(
        contracts.ScreenUnavailableReason.corrupt,
        engine_checkpoint_unavailable_reason(error.InvalidEngineCheckpoint).?,
    );
    try std.testing.expect(
        engine_checkpoint_unavailable_reason(error.OutOfMemory) == null,
    );
    try std.testing.expect(replay_feed_error_is_corrupt(
        error.TooManyCsiParameters,
    ));
    try std.testing.expect(!replay_feed_error_is_corrupt(error.OutOfMemory));
}

test "checkpoint load allocation failure preserves durable recovery facts" {
    const alloc = testing_allocator.no_resize;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-checkpoint-load-oom");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.appendOutput("checkpoint");
    try session.checkpointLocked(
        session.durable.output_cursor(),
        io_mod.milliTimestamp(),
    );
    const recovery = session.durable.record.screen_recovery;
    const generation = session.durable.record.checkpoint_generation;
    const checkpoint_bytes = session.durable.record.checkpoint_payload_bytes;
    const cleanup_generation = session.durable.record.checkpoint_cleanup_generation;

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        reconstructEngine(failing.allocator(), &session.durable),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(recovery, session.durable.record.screen_recovery);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
    try std.testing.expectEqual(
        checkpoint_bytes,
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expectEqual(
        cleanup_generation,
        session.durable.record.checkpoint_cleanup_generation,
    );

    var retained = (try session.durable.load_checkpoint(alloc)).?;
    defer retained.deinit(alloc);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
}

test "journal engine feed allocation failure preserves durable recovery facts" {
    const alloc = testing_allocator.no_resize;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-replay-feed-oom");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    session.appendOutput("base");
    try session.checkpointLocked(
        session.durable.output_cursor(),
        io_mod.milliTimestamp(),
    );
    try session.durable.append(
        "\x1b]8;;https://example.com\x1b\\X\x1b]8;;\x1b\\",
        io_mod.milliTimestamp(),
    );
    const recovery = session.durable.record.screen_recovery;
    const generation = session.durable.record.checkpoint_generation;
    const checkpoint_bytes = session.durable.record.checkpoint_payload_bytes;
    const cleanup_generation = session.durable.record.checkpoint_cleanup_generation;

    var probe = std.testing.FailingAllocator.init(alloc, .{});
    var recovered = try reconstructEngine(probe.allocator(), &session.durable);
    recovered.deinit();
    try std.testing.expect(probe.alloc_index > 0);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = probe.alloc_index - 1 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        reconstructEngine(failing.allocator(), &session.durable),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(recovery, session.durable.record.screen_recovery);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
    try std.testing.expectEqual(
        checkpoint_bytes,
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expectEqual(
        cleanup_generation,
        session.durable.record.checkpoint_cleanup_generation,
    );
}

test "malformed raw fallback durably replaces an invalid checkpoint with corrupt" {
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-malformed-raw-recovery");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    var session_owned = true;
    defer if (session_owned) session.deinitUnlaunched();

    const malformed = "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1H";
    try session.durable.append(malformed, io_mod.milliTimestamp());
    const invalid_payload = "invalid-engine-checkpoint";
    try session.durable.store_checkpoint(.{
        .engine_schema_revision = terminal_engine.checkpoint_schema_revision,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = invalid_payload.len,
        .checksum = contracts.checkpoint_checksum(invalid_payload),
    }, invalid_payload, io_mod.milliTimestamp());

    try std.testing.expectError(
        error.ScreenCorrupt,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .corrupt },
        session.durable.facts().screen_recovery,
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_generation,
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expect(
        session.durable.record.checkpoint_cleanup_generation == null,
    );

    session.deinitUnlaunched();
    session_owned = false;
    const reopened = try fixture.profile.open_terminal(
        "terminal-malformed-raw-recovery",
    );
    defer fixture.profile.release_terminal(reopened);
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .corrupt },
        reopened.facts().screen_recovery,
    );
}

test "exit close ends live sessions within the grace bound and refuses new starts" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-exit-close");
    var probe: WorkProbe = .{};
    var session = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // A live session whose process ignores the hangup: no published child, so
    // neither signal can reach it and only the final kill step can end it.
    session.markLive();
    session.lifecycle = .running;
    session.liveness_file = try std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        "/dev/null",
        .{ .truncate = false },
    );

    var registry = SupportedRegistry.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
    );
    registry.sessions[0] = &session;

    const started = io_mod.milliTimestamp();
    try std.testing.expect(registry.closeAllForExit());
    const elapsed = io_mod.milliTimestamp() - started;
    try std.testing.expect(elapsed >= exit_grace_ms);
    try std.testing.expect(elapsed < exit_grace_ms + exit_join_ms);

    // Every pin is released, the liveness pipe is closed so the launcher kills
    // the process group, and the durable record says the terminal ended.
    try std.testing.expectEqual(@as(usize, 0), registry.references[0]);
    try std.testing.expect(session.liveness_file == null);
    try std.testing.expect(session.ending_with_owner);
    try std.testing.expectEqual(contracts.Lifecycle.lost, session.lifecycle);
    try std.testing.expectEqual(contracts.Lifecycle.lost, session.durable.record.lifecycle);

    // A start that arrives after exit began cannot reserve a slot.
    const late_id = try alloc.dupe(u8, "terminal-exit-late");
    var late = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        late_id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer late.deinitUnlaunched();
    try std.testing.expect(registry.reserve(&late) == null);
    try std.testing.expect(registry.isExiting());
    registry.sessions[0] = null;
}

test "exit close skips sessions that already ended" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-exit-finished");
    var probe: WorkProbe = .{};
    var session = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    session.lifecycle = .exited;

    var registry = SupportedRegistry.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
    );
    registry.sessions[0] = &session;
    const started = io_mod.milliTimestamp();
    try std.testing.expect(registry.closeAllForExit());
    // Nothing was live, so exit does not wait out the grace period.
    try std.testing.expect(io_mod.milliTimestamp() - started < exit_grace_ms);
    try std.testing.expect(!session.ending_with_owner);
    try std.testing.expectEqual(contracts.Lifecycle.exited, session.lifecycle);
    registry.sessions[0] = null;
}

/// Starts `sleep 30` and records it as the root of `session`'s exit process
/// tree, as the exit close's record would. The caller kills and collects it.
fn recordSleepAsExitTreeForTest(session: *Session, io: std.Io) !std.process.Child {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);
    var tree = try process_tree.Tracker.init(session.alloc);
    errdefer tree.deinit();
    try tree.refresh(child.id.?);
    try std.testing.expect(tree.root != null);
    session.exit_tree = tree;
    return child;
}

test "a second hang-up for exit keeps the process tree the first one recorded" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-exit-second-hangup");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    defer if (session.exit_tree) |*tree| tree.deinit();
    session.markLive();
    session.lifecycle = .running;
    session.liveness_file = try std.Io.Dir.createFileAbsolute(io, "/dev/null", .{ .truncate = false });

    // A closer before this one recorded the tree. The session has no child
    // left to record, so a second record would find nothing and drop it.
    var child = try recordSleepAsExitTreeForTest(&session, io);
    defer child.kill(io);
    const recorded = session.exit_tree.?.root.?.pid;

    try std.testing.expect(session.hangUpForExit());
    try std.testing.expect(session.exit_tree != null);
    try std.testing.expectEqual(recorded, session.exit_tree.?.root.?.pid);

    // The kill uses that tree and frees it.
    session.killForExit();
    try std.testing.expect(session.exit_tree == null);
}

/// The second closer of the two-closer test. The first closer's
/// `test_after_stop` hook starts it while the first is in the exit tree's
/// stop rounds, and returns once it waits on the exit lock.
const SecondCloser = struct {
    const Step = enum { hang_up, alive, kill };
    var session: ?*Session = null;
    var step: Step = .kill;
    var thread: ?std.Thread = null;
    var started: std.atomic.Value(bool) = .init(false);
    var waited = false;

    fn run(target: *Session) void {
        switch (step) {
            .hang_up => _ = target.hangUpForExit(),
            .alive => _ = target.exitTreeAlive(),
            .kill => target.killForExit(),
        }
    }

    fn afterStop(root: std.posix.pid_t) void {
        _ = root;
        if (started.swap(true, .acq_rel)) return;
        const target = session orelse return;
        thread = std.Thread.spawn(.{}, run, .{target}) catch return;
        // The lock reads as contended once a second caller waits on it. Only
        // a closer that does not wait leaves the limit to run out.
        const deadline = io_mod.milliTimestamp() + 5_000;
        while (io_mod.milliTimestamp() < deadline) {
            if (target.exit_mutex.state.load(.acquire) == .contended) {
                waited = true;
                return;
            }
            std.Thread.yield() catch {};
        }
    }
};

test "a second closer waits for the first before it uses the exit process tree" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    for ([_]SecondCloser.Step{ .hang_up, .alive, .kill }) |second| {
        var fixture = try TestDurableFixture.init(alloc);
        defer fixture.deinit();
        const id = try alloc.dupe(u8, "terminal-exit-two-closers");
        var session = try Session.init(
            alloc,
            .{ .context = null, .update_fn = ignoreWorkUpdate },
            &fixture.profile,
            "test-host",
            id,
            .{
                .cwd = "/workspace",
                .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            },
            testPersistence("/workspace"),
        );
        defer session.deinitUnlaunched();
        defer if (session.exit_tree) |*tree| tree.deinit();
        var child = try recordSleepAsExitTreeForTest(&session, io);
        defer child.kill(io);

        SecondCloser.session = &session;
        SecondCloser.step = second;
        SecondCloser.thread = null;
        SecondCloser.started.store(false, .release);
        SecondCloser.waited = false;
        test_after_stop = &SecondCloser.afterStop;
        defer test_after_stop = null;

        // A start that raced the exit close, or a second exit close, ends
        // the same terminal while this kill is in the tree's stop rounds.
        session.killForExit();
        if (SecondCloser.thread) |thread| thread.join();
        std.testing.expect(SecondCloser.started.load(.acquire) and SecondCloser.waited) catch |err| {
            std.debug.print("second closer {s}: started={any} waited={any}\n", .{ @tagName(second), SecondCloser.started.load(.acquire), SecondCloser.waited });
            return err;
        };
        try std.testing.expect(session.exit_tree == null);
    }
}

/// A process provider for the recovered-close tests. The owner's process is
/// gone, the terminal's process answers as the test says, and every signal is
/// counted.
const RecoveredCloseProvider = struct {
    const owner_pid = "4243";
    var terminal_answer: process_identity.TokenMatch = .missing;
    var signal_error: ?process_provider_mod.ProviderError = null;
    var signals: usize = 0;

    fn capture(
        _: ?*anyopaque,
        _: Allocator,
        _: []const u8,
    ) process_provider_mod.ProviderError!process_identity.ProcessInstanceToken {
        return error.Unsupported;
    }

    fn match(
        _: ?*anyopaque,
        _: Allocator,
        pid: []const u8,
        _: process_identity.ProcessInstanceToken,
    ) process_identity.TokenMatch {
        return if (std.mem.eql(u8, pid, owner_pid)) .missing else terminal_answer;
    }

    fn signal(
        _: ?*anyopaque,
        _: Allocator,
        _: []const u8,
        _: process_identity.ProcessInstanceToken,
    ) process_provider_mod.ProviderError!void {
        signals += 1;
        if (signal_error) |err| return err;
    }

    const provider: process_provider_mod.Provider = .{
        .capture_token_fn = capture,
        .match_token_fn = match,
        .signal_process_fn = signal,
    };
};

const recovered_close_id = "terminal-recovered-close";

/// What one `list` did to the recovered terminal.
const RecoveredCloseList = struct {
    /// The close the dead owner began is still unfinished.
    pending: bool = false,
    /// Signals the provider was asked to send during this `list`.
    signals: usize = 0,
    /// The `terminal_store` lines of this `list`, one trace file for each.
    trace: []u8 = &.{},
    /// Why this `list` failed, or null when it succeeded.
    failure: ?contracts.StructuredErrorCode = null,
};

/// A `list` that fails is no list that keeps working.
fn expectListed(list: RecoveredCloseList) !void {
    try std.testing.expectEqual(@as(?contracts.StructuredErrorCode, null), list.failure);
}

/// Starts a terminal for an owner whose process is gone, begins its close and
/// leaves it unfinished, as an fx that was killed during the close would. Then
/// lists the owner's terminals once for each of `answers`, with `answers[i]` as
/// what the identity check says about the terminal's own process during the
/// i-th `list`. The caller frees each `trace`.
fn listRecoveredClose(
    alloc: Allocator,
    answers: []const process_identity.TokenMatch,
    signal_error: ?process_provider_mod.ProviderError,
    lists: []RecoveredCloseList,
) !void {
    const session_child_store = @import("../session/session_child_store.zig");
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    fixture.profile.process_provider = RecoveredCloseProvider.provider;
    RecoveredCloseProvider.signal_error = signal_error;
    defer RecoveredCloseProvider.signal_error = null;

    const persistence = testPersistence("/workspace");
    const authority = contracts.AuthorityClaim{
        .principal = persistence.grant.principal,
        .actor = persistence.grant.actor,
        .generation = persistence.grant.generation,
        .proof = persistence.proof,
    };
    const token = try process_identity.ProcessInstanceToken.parse(
        "macos:00000000000000000000000000000000:1:2",
    );
    var owner_buffer: [256]u8 = undefined;
    const owner_identity = try terminal_store.formatOwnerIdentity(
        &owner_buffer,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        4243,
        token,
    );
    {
        var durable = try terminal_store.DurableSession.create(&fixture.profile, .{
            .session_id = recovered_close_id,
            .host_identity = owner_identity,
            .shell = "/bin/zsh",
            .cwd = "/workspace",
            .command = "sleep 30",
            .backend = .native,
            .dimensions = .{ .rows = 24, .columns = 80 },
            .persistence = persistence,
            .now_ms = 1,
        });
        defer durable.deinit();
        try durable.mark_started("424242", token, 2);
        try requireCloseCandidate(recovered_close_id, durable.begin_close(authority, 3));
    }

    const io = io_mod.getIo();
    var owner_dir = try fixture.profile.sessions_dir.dir.openDir(
        io,
        "terminal-test-owner",
        .{ .iterate = true, .follow_symlinks = false },
    );
    defer owner_dir.close(io);
    const display_path = try session_layout.sessionDirPath(
        alloc,
        fixture.profile.display_sessions_path,
        "terminal-test-owner",
    );
    defer alloc.free(display_path);
    var owner = try session_child_store.SessionChildCapability.init(
        alloc,
        owner_dir,
        display_path,
        .writable,
    );
    defer owner.deinit();
    var claim = try terminal_store.loadOrCreateOwnerCatalogClaim(alloc, &owner, .{
        .profile_user = "terminal-test",
        .durable_session_id = "terminal-test-owner",
        .workspace_root = "/workspace",
        .transport_role = .interactive,
        .actor = .agent,
    });
    defer claim.deinit();
    var probe: WorkProbe = .{};
    var registry = SupportedRegistry.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
    );

    for (answers, lists, 0..) |answer, *list, run| {
        RecoveredCloseProvider.terminal_answer = answer;
        RecoveredCloseProvider.signals = 0;
        var name_buffer: [32]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "trace-{d}.log", .{run});
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ fixture.home, name });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal_store");
        var result = try registry.list(.{ .owner_authority = claim.view() });
        defer result.deinit(alloc);
        debug_trace.shutdown();
        switch (result.view()) {
            .success => |success| switch (success) {
                .list => |listed| try std.testing.expectEqual(@as(usize, 1), listed.sessions.len),
                else => return error.TestUnexpectedResult,
            },
            .failure => |failure| list.failure = failure.code,
        }

        var trace_file = try std.Io.Dir.openFileAbsolute(io, trace_path, .{});
        defer trace_file.close(io);
        list.trace = try io_mod.readFileToEnd(alloc, &trace_file, 1 << 20);
        list.signals = RecoveredCloseProvider.signals;
        const durable = try fixture.profile.open_terminal(recovered_close_id);
        defer fixture.profile.release_terminal(durable);
        list.pending = try durable.close_cleanup_pending();
    }
}

const kept_pending_unavailable =
    " [terminal_store] recovered close kept pending id=terminal-recovered-close reason=process_identity_unavailable\n";
const kept_pending_indeterminate =
    " [terminal_store] recovered close kept pending id=terminal-recovered-close reason=process_identity_indeterminate\n";

test "a recovered close whose process cannot be read stays pending, and list keeps working" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [2]RecoveredCloseList = .{ .{}, .{} };
    defer for (lists) |list| alloc.free(list.trace);
    try listRecoveredClose(alloc, &.{ .unavailable, .missing }, null, &lists);
    for (lists) |list| try expectListed(list);

    // The process cannot be read: nothing is signalled, the close is not
    // finished, and the trace says why, once.
    try std.testing.expect(lists[0].pending);
    try std.testing.expectEqual(@as(usize, 0), lists[0].signals);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, kept_pending_unavailable));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, "recovered close kept pending"));

    // Once the process is gone, the next list finishes the close, and says nothing.
    try std.testing.expect(!lists[1].pending);
    try std.testing.expectEqual(@as(usize, 0), lists[1].signals);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, lists[1].trace, "recovered close kept pending"));
}

test "a recovered close whose process is gone or is another one finishes without a signal" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [1]RecoveredCloseList = .{.{}};
    defer for (lists) |list| alloc.free(list.trace);
    for ([_]process_identity.TokenMatch{ .missing, .mismatched }) |answer| {
        alloc.free(lists[0].trace);
        lists[0] = .{};
        try listRecoveredClose(alloc, &.{answer}, null, &lists);
        try expectListed(lists[0]);
        try std.testing.expect(!lists[0].pending);
        try std.testing.expectEqual(@as(usize, 0), lists[0].signals);
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, lists[0].trace, "recovered close kept pending"));
    }
}

test "a recovered close signals the process it still matches, and finishes" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [1]RecoveredCloseList = .{.{}};
    defer for (lists) |list| alloc.free(list.trace);
    try listRecoveredClose(alloc, &.{.matched}, null, &lists);
    try expectListed(lists[0]);
    try std.testing.expect(!lists[0].pending);
    try std.testing.expectEqual(@as(usize, 1), lists[0].signals);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, lists[0].trace, "recovered close kept pending"));
}

test "a recovered close whose signal cannot confirm the process stays pending" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [1]RecoveredCloseList = .{.{}};
    defer for (lists) |list| alloc.free(list.trace);
    try listRecoveredClose(alloc, &.{.matched}, error.ProcessIdentityIndeterminate, &lists);
    try expectListed(lists[0]);
    try std.testing.expect(lists[0].pending);
    try std.testing.expectEqual(@as(usize, 1), lists[0].signals);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, kept_pending_indeterminate));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, "recovered close kept pending"));
}

test "a recovered close whose signal cannot read the process stays pending, and list keeps working" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [2]RecoveredCloseList = .{ .{}, .{} };
    defer for (lists) |list| alloc.free(list.trace);
    try listRecoveredClose(alloc, &.{ .matched, .missing }, error.ProcessIdentityUnavailable, &lists);
    for (lists) |list| try expectListed(list);

    try std.testing.expect(lists[0].pending);
    try std.testing.expectEqual(@as(usize, 1), lists[0].signals);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, kept_pending_unavailable));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lists[0].trace, "recovered close kept pending"));

    // Once the process is gone, the next list finishes the close, and says nothing.
    try std.testing.expect(!lists[1].pending);
    try std.testing.expectEqual(@as(usize, 0), lists[1].signals);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, lists[1].trace, "recovered close kept pending"));
}

test "a recovered close whose signal finds the process gone or another one finishes" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lists: [1]RecoveredCloseList = .{.{}};
    defer for (lists) |list| alloc.free(list.trace);
    for ([_]process_provider_mod.ProviderError{
        error.ProcessNotFound,
        error.ProcessIdentityMismatch,
    }) |signal_error| {
        alloc.free(lists[0].trace);
        lists[0] = .{};
        try listRecoveredClose(alloc, &.{.matched}, signal_error, &lists);
        try expectListed(lists[0]);
        try std.testing.expect(!lists[0].pending);
        try std.testing.expectEqual(@as(usize, 1), lists[0].signals);
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, lists[0].trace, "recovered close kept pending"));
    }
}

test "durable release and exit wait survive resident session removal" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const persistence = testPersistence("/workspace");
    const authority = contracts.AuthorityClaim{
        .principal = persistence.grant.principal,
        .actor = persistence.grant.actor,
        .generation = persistence.grant.generation,
        .proof = persistence.proof,
    };
    var durable = try terminal_store.DurableSession.create(&fixture.profile, .{
        .session_id = "terminal-durable-fallback",
        .host_identity = "test-host",
        .shell = "/bin/zsh",
        .cwd = "/workspace",
        .command = null,
        .backend = .native,
        .dimensions = .{ .rows = 24, .columns = 80 },
        .persistence = persistence,
        .now_ms = 1,
    });
    var durable_owned = true;
    defer if (durable_owned) durable.deinit();
    try durable.persist_termination(.{ .exited = 17 }, 2);
    _ = try durable.acquire_write_lease(authority, 3);
    durable.deinit();
    durable_owned = false;

    var probe: WorkProbe = .{};
    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
    };
    var cancelled = std.atomic.Value(bool).init(false);
    var partial: PartialWrite = .{};
    var released = try registry.write(.{
        .session_id = "terminal-durable-fallback",
        .lease = .release,
        .authority = authority,
    }, &cancelled, &partial);
    defer released.deinit(alloc);
    switch (released.view()) {
        .success => |success| switch (success) {
            .write => |write| {
                try std.testing.expectEqual(@as(u32, 0), write.accepted_bytes);
                try std.testing.expectEqual(
                    contracts.WriteLease.none,
                    write.session.attention.write_lease,
                );
                try std.testing.expectEqual(
                    contracts.Lifecycle.exited,
                    write.session.lifecycle,
                );
            },
            else => return error.TestUnexpectedResult,
        },
        .failure => return error.TestUnexpectedResult,
    }

    var waited = try registry.wait(.{
        .session_id = "terminal-durable-fallback",
        .return_when = .exit,
        .safety_ceiling_ms = 1_000,
        .authority = authority,
    }, &cancelled);
    defer waited.deinit(alloc);
    switch (waited.view()) {
        .success => |success| switch (success) {
            .wait => |wait| try std.testing.expectEqual(
                contracts.ReturnOutcome{ .exited = 17 },
                wait.outcome,
            ),
            else => return error.TestUnexpectedResult,
        },
        .failure => return error.TestUnexpectedResult,
    }
}

test "a referenced slot is never recycled out from under its holder" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-recycle-guard");
    var probe: WorkProbe = .{};
    var resident = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer resident.deinitUnlaunched();
    resident.lifecycle = .exited;
    try std.testing.expect(resident.isRecyclable());

    const incoming_id = try alloc.dupe(u8, "terminal-recycle-incoming");
    var incoming = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        incoming_id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer incoming.deinitUnlaunched();

    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .sessions = @splat(&resident),
        .references = @splat(1),
    };

    // Every slot holds a recyclable session, so only the reference keeps them.
    // This is what makes it safe to signal a session after releasing the lock.
    try std.testing.expect(registry.reserve(&incoming) == null);

    // Drop the references and the same slots become recyclable again, so the
    // check above is about the reference and not about some other refusal.
    registry.references = @splat(0);
    const reservation = registry.reserve(&incoming) orelse
        return error.TestExpectedRecycle;
    try std.testing.expectEqual(@as(?*Session, &resident), reservation.evicted);
}

/// An ended launcher that the host has not collected, as a terminal keeps it
/// after its command ended. With `keep_member`, it led a session of its own
/// and left a process in it, which lives until `deinit`.
const EndedLauncher = struct {
    child: std.process.Child,
    member: ?std.posix.pid_t,

    const leader_with_member_script =
        \\import os, signal, sys
        \\os.setsid()
        \\member = os.fork()
        \\if member == 0:
        \\    signal.alarm(30)
        \\    signal.pause()
        \\    os._exit(0)
        \\sys.stdout.write("%d\n" % member); sys.stdout.flush()
        \\os._exit(0)
    ;

    fn startForTest(io: std.Io, keep_member: bool) !EndedLauncher {
        const argv: []const []const u8 = if (keep_member)
            &.{ "python3", "-c", leader_with_member_script }
        else
            &.{"true"};
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = if (keep_member) .pipe else .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(io);
        var member: ?std.posix.pid_t = null;
        if (child.stdout) |reports| {
            child.stdout = null;
            defer reports.close(io);
            var line: [32]u8 = undefined;
            const line_len = try std.posix.read(reports.handle, &line);
            member = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, line[0..line_len], "\n"), 10);
        }
        _ = try process_tree.waitUntilExitedUncollected(child.id.?);
        return .{ .child = child, .member = member };
    }

    /// Hands the launcher to `session` as its kept, ended launcher.
    fn keepIn(self: *EndedLauncher, session: *Session) !void {
        session.launcher = self.child;
        session.launcher_ended = true;
        session.launcher_target = .{
            .pid = self.child.id.?,
            .token = try process_identity.ProcessInstanceToken.parse(
                "linux:00112233445566778899aabbccddeeff:1",
            ),
        };
    }

    /// Ends the member and collects the launcher if `session` still holds it.
    fn deinit(self: *EndedLauncher, io: std.Io, session: *Session) void {
        // The member may be gone already; its own alarm ends it anyway.
        if (self.member) |pid| std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        if (session.launcher) |*held| held.kill(io);
        session.launcher = null;
    }
};

test "a slot whose terminal keeps its launcher for a process left in its session is never recycled" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var probe: WorkProbe = .{};
    const id = try alloc.dupe(u8, "terminal-recycle-kept-launcher");
    var resident = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer resident.deinitUnlaunched();
    var launcher = try EndedLauncher.startForTest(io, true);
    defer launcher.deinit(io, &resident);
    try launcher.keepIn(&resident);
    resident.lifecycle = .closed;

    const incoming_id = try alloc.dupe(u8, "terminal-recycle-kept-incoming");
    var incoming = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        incoming_id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer incoming.deinitUnlaunched();
    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .sessions = @splat(&resident),
        .references = @splat(0),
    };

    // Freeing the slot would collect the launcher while its session still
    // holds a process, which the exit close then could not end
    // (`tests/tla/terminal/TerminalLifecycle.tla` ReapLauncher,
    // NoHolderAfterCleanExit).
    if (registry.reserve(&incoming)) |_| {
        std.debug.print("a start recycled the slot of a terminal that keeps its launcher\n", .{});
        return error.TestKeptLauncherEvicted;
    }
    try std.testing.expect(resident.launcher != null);
}

test "a start that finds no free slot collects a kept launcher whose session emptied and takes its slot" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var probe: WorkProbe = .{};
    const id = try alloc.dupe(u8, "terminal-recycle-emptied-launcher");
    var resident = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer resident.deinitUnlaunched();
    var launcher = try EndedLauncher.startForTest(io, false);
    defer launcher.deinit(io, &resident);
    try launcher.keepIn(&resident);
    resident.lifecycle = .closed;

    const incoming_id = try alloc.dupe(u8, "terminal-recycle-emptied-incoming");
    var incoming = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        incoming_id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer incoming.deinitUnlaunched();
    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .sessions = @splat(&resident),
        .references = @splat(0),
    };

    const reservation = registry.reserve(&incoming) orelse
        return error.TestExpectedRecycle;
    try std.testing.expectEqual(@as(?*Session, &resident), reservation.evicted);
    if (resident.launcher != null) {
        std.debug.print("a start recycled a slot before it collected the terminal's launcher\n", .{});
        return error.TestLauncherNotCollected;
    }
}

test "a launcher that ends after the exit close ended its session is collected even when the terminal ended first" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-swept-before-launcher-end");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    // The member stands for a late child that the exit close killed and that
    // is still dying, so the session does not read as empty yet.
    var launcher = try EndedLauncher.startForTest(io, true);
    defer launcher.deinit(io, &session);
    try launcher.keepIn(&session);
    // The terminal ended before the exit close, so the close did not hang it
    // up and it is not ending with its owner, but the close's last step
    // ended its session.
    session.lifecycle = .exited;
    session.exit_swept = true;

    session.settleEndedLauncher();
    // (`tests/tla/terminal/TerminalLifecycle.tla` ReapLauncher, LauncherCollected)
    if (session.launcher != null) {
        std.debug.print("the launcher of a terminal whose session the exit close ended was left uncollected\n", .{});
        return error.TestLauncherNotCollected;
    }
}

/// Records whether the output thread had ended when a start whose control
/// thread did not start closed the terminal.
const FailedStartClose = struct {
    var seen = false;
    var output_ended = false;

    fn record(session: *Session) void {
        seen = true;
        output_ended = session.output_done.isSet();
    }
};

test "a start whose control thread does not start stops its output thread before it closes the terminal" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-control-start-failure");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // The output thread waits on the read end for output that does not come,
    // as it does on a terminal whose launcher is not released yet.
    const ends = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(ends[1]);
    session.master_fd = ends[0];

    FailedStartClose.seen = false;
    FailedStartClose.output_ended = false;
    test_before_failed_start_closes_terminal = &FailedStartClose.record;
    defer test_before_failed_start_closes_terminal = null;
    test_fail_control_thread_start = true;
    defer test_fail_control_thread_start = false;

    try std.testing.expectError(error.ThreadQuotaExceeded, session.startBackend());
    try std.testing.expect(FailedStartClose.seen);
    if (!FailedStartClose.output_ended) {
        std.debug.print("a failed start closed the terminal while its output thread could still read it\n", .{});
        return error.TestTerminalClosedUnderReader;
    }
    try std.testing.expect(session.master_fd == null);
    try std.testing.expect(session.output_thread == null);
    try std.testing.expect(!session.backend_started);
}

/// Reads whether a start's id is in flight at each point of `start`.
const InFlightProbe = struct {
    var profile: ?*terminal_store.ProfileStore = null;
    var id_buf: [128]u8 = undefined;
    var id_len: usize = 0;
    var saved_in_flight = false;
    var registered_in_flight = false;

    fn arm(armed: *terminal_store.ProfileStore) void {
        profile = armed;
        id_len = 0;
        saved_in_flight = false;
        registered_in_flight = false;
        test_gap = &hook;
    }

    fn disarm() void {
        test_gap = null;
        profile = null;
    }

    fn id() []const u8 {
        return id_buf[0..id_len];
    }

    fn hook(point: GapPoint, session_id: []const u8) void {
        const armed = profile orelse return;
        switch (point) {
            .record_saved => {
                id_len = @min(session_id.len, id_buf.len);
                @memcpy(id_buf[0..id_len], session_id[0..id_len]);
                saved_in_flight = armed.is_starting(session_id);
            },
            .resident_registered => registered_in_flight = armed.is_starting(session_id),
            .launched, .copy_held => {},
        }
    }
};

test "start in flight: a start that cannot reserve a slot leaves nothing in flight" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var probe: WorkProbe = .{};
    var registry = SupportedRegistry.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
    );
    // A registry that is exiting refuses the slot after the record is saved
    // and the resident is registered.
    registry.exiting = true;
    InFlightProbe.arm(&fixture.profile);
    defer InFlightProbe.disarm();

    const cancelled: std.atomic.Value(bool) = .init(false);
    var result = try registry.start(.{
        .cwd = "/workspace",
        .command = "true",
        .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        .return_when = .started,
        .persistence = testPersistence("/workspace"),
    }, &cancelled);
    defer result.deinit(alloc);

    try std.testing.expect(result.view() == .failure);
    try std.testing.expect(InFlightProbe.id_len != 0);
    try std.testing.expect(InFlightProbe.saved_in_flight);
    try std.testing.expect(InFlightProbe.registered_in_flight);
    try std.testing.expect(!fixture.profile.is_starting(InFlightProbe.id()));
}

/// What the identity check of the launcher answers in a test.
const LauncherIdentity = struct {
    var answer: process_identity.TokenMatch = .mismatched;

    fn match(_: []const u8, _: process_identity.ProcessInstanceToken) process_identity.TokenMatch {
        return answer;
    }
};

test "a release wait that ends with the shell is not a failed start when the marker helper already gave up" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var path_buffer: [96]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "/tmp/fx-launcher-ack-{d}.sock", .{std.c.getpid()});
    var command_buffer: [96]u8 = undefined;
    const command_path = try std.mem.print(&command_buffer, "/tmp/fx-launcher-ack-{d}.command", .{std.c.getpid()});
    // Clears a socket that an earlier crashed run left behind. It is absent
    // in a normal run, and then there is nothing to clear.
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const address = try std.Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    // The launcher removes the socket's path once the start has finished, so
    // it may be gone already.
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    var report: [2]c_int = undefined;
    if (std.c.pipe(&report) != 0) return error.PipeFailed;
    defer closeFd(report[0]);
    defer closeFd(report[1]);

    // The launcher waits for the shell's `command_started` marker, answered by
    // the host's release, which never comes in this test.
    var watchdog = LauncherWatchdog{ .child_pid = 1 };
    const nonce = "0123456789abcdef0123456789abcdef";
    var control = LauncherControl{
        .server = &server,
        .control_path = path,
        .bootstrap_path = command_path,
        .nonce = nonce,
        .command_path = command_path,
        .child_pid = 1,
        .watchdog = &watchdog,
        .report_fd = report[1],
        .phase = .shell_ready,
    };
    const thread = try std.Thread.spawn(.{}, LauncherControl.run, .{&control});
    var joined = false;
    defer if (!joined) {
        control.done.store(true, .release);
        thread.join();
    };

    var helper = try address.connect(io);
    var helper_open = true;
    defer if (helper_open) helper.close(io);
    var marker: [marker_frame_len]u8 = undefined;
    @memcpy(marker[0..control_nonce_len], nonce);
    marker[control_nonce_len] = @backingInt(MarkerKind.command_started);
    try writeAllFd(helper.socket.handle, &marker, false);
    var reported: [control_frame_len]u8 = undefined;
    var fds = [_]std.posix.pollfd{.{ .fd = report[0], .events = std.posix.POLL.IN, .revents = 0 }};
    if ((try std.posix.poll(&fds, 5_000)) == 0) return error.TestLauncherNeverReported;
    try readExactFd(report[0], &reported);
    try std.testing.expectEqual(@as(u8, @backingInt(ControlKind.command_started)), reported[0]);

    // The helper gives up on its answer, and its socket closes. Then the
    // shell ends.
    helper.close(io);
    helper_open = false;
    control.done.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expect(!control.failed);
    try std.testing.expectEqual(ControlPhase.command_started, control.phase);
}

test "the exit close ends a launcher's session only while the launcher is the process it was" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-identity");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // A session leader with one member. The member is the last holder of the
    // pipe that the test reads, so the pipe's end says when it is gone. It
    // leaves by itself once the leader is gone, which closes the only write
    // end of its life pipe, so the test leaves nothing.
    const script =
        \\import os, signal, sys
        \\os.setsid()
        \\life_r, life_w = os.pipe()
        \\member = os.fork()
        \\if member == 0:
        \\    os.close(life_w)
        \\    signal.alarm(30)
        \\    os.read(life_r, 1)
        \\    os._exit(0)
        \\sys.stdout.write("%d\n" % member); sys.stdout.flush()
        \\os.close(1)
        \\signal.alarm(30); signal.pause()
    ;
    var leader = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer leader.kill(io);
    const reports = leader.stdout.?.handle;
    var fds = [_]std.posix.pollfd{.{ .fd = reports, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    var line: [32]u8 = undefined;
    _ = try std.posix.read(reports, &line);

    session.launcher_target = .{
        .pid = leader.id.?,
        .token = try process_identity.ProcessInstanceToken.parse(
            "linux:00112233445566778899aabbccddeeff:1",
        ),
    };
    process_identity.process_token_match_for_test = &LauncherIdentity.match;
    defer process_identity.process_token_match_for_test = null;

    // The launcher's pid may name another process by now: nothing is signalled.
    for ([_]process_identity.TokenMatch{ .missing, .mismatched, .unavailable }) |answer| {
        LauncherIdentity.answer = answer;
        session.endLauncherSession();
        fds[0].revents = 0;
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 200));
    }

    LauncherIdentity.answer = .matched;
    session.endLauncherSession();
    fds[0].revents = 0;
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(reports, &line));
}

test "the exit close ends the session of a launcher it has not collected while the identity lookup misses it" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-held");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // As in the test above: a session leader with one member, which is the
    // last holder of the pipe the test reads and leaves once the leader is gone.
    const script =
        \\import os, signal, sys
        \\os.setsid()
        \\life_r, life_w = os.pipe()
        \\member = os.fork()
        \\if member == 0:
        \\    os.close(life_w)
        \\    signal.alarm(30)
        \\    os.read(life_r, 1)
        \\    os._exit(0)
        \\sys.stdout.write("%d\n" % member); sys.stdout.flush()
        \\os.close(1)
        \\signal.alarm(30); signal.pause()
    ;
    var leader = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer leader.kill(io);
    const reports = leader.stdout.?.handle;
    var fds = [_]std.posix.pollfd{.{ .fd = reports, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    var line: [32]u8 = undefined;
    _ = try std.posix.read(reports, &line);

    // The host started this launcher and has not collected it, but the lookup
    // no longer finds it and it is not an exited process yet: what macOS shows
    // while a session leader exits.
    session.launcher = leader;
    defer session.launcher = null;
    session.launcher_target = .{
        .pid = leader.id.?,
        .token = try process_identity.ProcessInstanceToken.parse(
            "linux:00112233445566778899aabbccddeeff:1",
        ),
    };
    process_identity.process_token_match_for_test = &LauncherIdentity.match;
    defer process_identity.process_token_match_for_test = null;
    LauncherIdentity.answer = .missing;

    session.endLauncherSession();
    fds[0].revents = 0;
    if (try std.posix.poll(&fds, 15_000) == 0) {
        std.debug.print("the exit close left the held launcher's session member running\n", .{});
        return error.TestSessionNotEnded;
    }
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(reports, &line));
}

test "the exit close leaves another program's session alone when the launcher's pid is no longer the host's child" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-freed");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // What the launcher's pid can name after the kernel collected the
    // launcher itself, as it does while SIGCHLD is ignored: a session leader
    // of another program, with one member. Its starter exits at once, so it
    // is no child of this process. As in the tests above, the member is the
    // last holder of the pipe the test reads and leaves once the leader is
    // gone.
    const script =
        \\import os, signal, sys
        \\if os.fork() == 0:
        \\    os.setsid()
        \\    life_r, life_w = os.pipe()
        \\    member = os.fork()
        \\    if member == 0:
        \\        os.close(life_w)
        \\        signal.alarm(30)
        \\        os.read(life_r, 1)
        \\        os._exit(0)
        \\    sys.stdout.write("%d\n" % os.getpid()); sys.stdout.flush()
        \\    os.close(1)
        \\    signal.alarm(30); signal.pause()
        \\    os._exit(0)
        \\os._exit(0)
    ;
    var starter = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer starter.kill(io);
    const reports = starter.stdout.?.handle;
    var fds = [_]std.posix.pollfd{.{ .fd = reports, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    var line: [32]u8 = undefined;
    const line_len = try std.posix.read(reports, &line);
    const leader = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, line[0..line_len], "\n"), 10);
    // Cleanup: the leader may have ended already; its own alarm ends it anyway.
    defer std.posix.kill(leader, std.posix.SIG.KILL) catch {};

    // The host's entry still holds the pid it started its launcher at.
    var stale = starter;
    stale.id = leader;
    session.launcher = stale;
    defer session.launcher = null;
    session.launcher_target = .{
        .pid = leader,
        .token = try process_identity.ProcessInstanceToken.parse(
            "linux:00112233445566778899aabbccddeeff:1",
        ),
    };
    process_identity.process_token_match_for_test = &LauncherIdentity.match;
    defer process_identity.process_token_match_for_test = null;

    // The lookup misses the launcher, or it already finds the other program.
    for ([_]process_identity.TokenMatch{ .missing, .mismatched }) |answer| {
        LauncherIdentity.answer = answer;
        session.endLauncherSession();
        fds[0].revents = 0;
        if (try std.posix.poll(&fds, 200) != 0) {
            std.debug.print("the exit close ended a member of another program's session when the lookup said {s}\n", .{@tagName(answer)});
            return error.TestWrongSessionEnded;
        }
    }
}

/// Reads the launcher's entry on a thread of its own, as an exit close that
/// raced a start does, until told to stop. Its counter is relaxed, so a wait
/// on it orders nothing: under ThreadSanitizer only the entry's own lock can
/// order the reads with the start's store.
const LauncherEntryReader = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var reads: std.atomic.Value(usize) = .init(0);

    fn run(session: *Session, pid: std.posix.pid_t) void {
        const zio = io_mod.getIo();
        while (!stop.load(.monotonic)) {
            _ = session.holdsUncollectedLauncher(pid);
            // As the output thread and a resize read the terminal's files.
            session.mutex.lockUncancelable(zio);
            std.mem.doNotOptimizeAway(session.master_fd);
            std.mem.doNotOptimizeAway(session.control_file);
            session.mutex.unlock(zio);
            _ = reads.fetchAdd(1, .monotonic);
        }
    }

    fn waitForReads(count: usize) void {
        while (reads.load(.monotonic) < count) {
            // A yield that fails only makes the next look come sooner.
            std.Thread.yield() catch {};
        }
    }
};

test "a start stores the launcher's entry and the terminal's files under the lock their readers take" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-store");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    // `cat` ends when its input does.
    var child = try std.process.spawn(io, .{
        .argv = &.{"cat"},
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var entry = child;
    entry.stdin = null;
    defer session.launcher = null;
    const master = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
    defer master.close(io);
    const control = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
    defer control.close(io);
    defer {
        session.master_fd = null;
        session.control_file = null;
    }

    LauncherEntryReader.stop.store(false, .monotonic);
    LauncherEntryReader.reads.store(0, .monotonic);
    const reader = try std.Thread.spawn(.{}, LauncherEntryReader.run, .{ &session, child.id.? });
    LauncherEntryReader.waitForReads(1);
    session.publishLaunched(.{
        .master_fd = master.handle,
        .launcher = entry,
        .launcher_slot = null,
        .control_file = control,
    });
    LauncherEntryReader.waitForReads(LauncherEntryReader.reads.load(.monotonic) + 100);
    LauncherEntryReader.stop.store(true, .monotonic);
    reader.join();
    try std.testing.expect(session.holdsUncollectedLauncher(child.id.?));
}

/// An exit close that joins the terminal's backend over and over, as
/// `closeAllForExit` does with `finalizeBackendBefore`, until the test stops it.
const BackendJoiner = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var joins: std.atomic.Value(usize) = .init(0);

    fn run(session: *Session) void {
        while (!stop.load(.monotonic)) {
            _ = session.finalizeBackendBefore(io_mod.milliTimestamp() + 1_000);
            _ = joins.fetchAdd(1, .monotonic);
        }
    }

    fn waitForJoins(count: usize) void {
        while (joins.load(.monotonic) < count) {
            // A yield that fails only makes the next look come sooner.
            std.Thread.yield() catch {};
        }
    }
};

test "a start starts its backend under the lock an exit close joins it by" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-backend-start");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    BackendJoiner.stop.store(false, .monotonic);
    BackendJoiner.joins.store(0, .monotonic);
    const joiner = try std.Thread.spawn(.{}, BackendJoiner.run, .{&session});
    errdefer {
        BackendJoiner.stop.store(true, .monotonic);
        joiner.join();
    }
    BackendJoiner.waitForJoins(1);
    // With no terminal and no control file, both backend threads end at once.
    try session.startBackend();
    session.backend_done.waitUncancelable(io_mod.getIo());
    BackendJoiner.waitForJoins(BackendJoiner.joins.load(.monotonic) + 100);
    BackendJoiner.stop.store(true, .monotonic);
    joiner.join();
    // The control thread was joined, by the exit close or here, and only once.
    session.finalizeBackend();
    try std.testing.expect(session.control_thread == null);
    try std.testing.expect(!session.backend_started);
    // The control thread joins the output thread only after it read the
    // control file, which this session does not have.
    session.output_thread.?.join();
    session.output_thread = null;
}

/// An exit close that closes the liveness pipe over and over, as
/// `killForExit` does through `markLost`, until the test stops it.
const LivenessCloser = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var closes: std.atomic.Value(usize) = .init(0);

    fn run(session: *Session) void {
        while (!stop.load(.monotonic)) {
            session.closeLiveness();
            _ = closes.fetchAdd(1, .monotonic);
        }
    }

    fn waitForCloses(count: usize) void {
        while (closes.load(.monotonic) < count) {
            // A yield that fails only makes the next look come sooner.
            std.Thread.yield() catch {};
        }
    }
};

test "a start releases its launcher before an exit close can close the liveness pipe" {
    if (!isSupported()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-liveness-release");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();

    const ends = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const launcher_input: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    defer launcher_input.close(io_mod.getIo());
    const input: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };

    LivenessCloser.stop.store(false, .monotonic);
    LivenessCloser.closes.store(0, .monotonic);
    const closer = try std.Thread.spawn(.{}, LivenessCloser.run, .{&session});
    errdefer {
        LivenessCloser.stop.store(true, .monotonic);
        closer.join();
    }
    LivenessCloser.waitForCloses(1);
    try session.releaseLauncher(input);
    LivenessCloser.waitForCloses(LivenessCloser.closes.load(.monotonic) + 100);
    LivenessCloser.stop.store(true, .monotonic);
    closer.join();
    try std.testing.expect(session.liveness_file == null);

    // The launcher got its release byte, and then the end of its input.
    var received: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(ends[0], &received));
    try std.testing.expectEqual(@as(u8, 1), received[0]);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(ends[0], &received));
}

/// The control thread's collect of the launcher, which the exit close's hook
/// lets go between the close's decision and its sweep. It records whether the
/// collect waited for the close, or freed the pid while the close relied on it.
const SweepCollect = struct {
    var go: std.Io.Event = .unset;
    var waited = false;
    var collected_in_window = false;

    fn collect(session: *Session) void {
        go.waitUncancelable(io_mod.getIo());
        session.reapLauncher();
    }

    fn afterDecision(session: *Session, pid: std.posix.pid_t) void {
        go.set(io_mod.getIo());
        // A collect that waits leaves the lock contended. One that does not
        // collects the child, which the kernel then no longer keeps.
        const deadline = io_mod.milliTimestamp() + 5_000;
        while (io_mod.milliTimestamp() < deadline) {
            if (session.exit_mutex.state.load(.acquire) == .contended) {
                waited = true;
                break;
            }
            if (!process_tree.childHeldUntilCollected(pid)) break;
            // A yield that fails only makes the next look come sooner.
            std.Thread.yield() catch {};
        }
        collected_in_window = !process_tree.childHeldUntilCollected(pid);
    }
};

test "the exit close's sweep of a launcher's session and the launcher's collect never interleave" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-sweep-collect");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    session.markLive();
    session.lifecycle = .running;
    session.liveness_file = try std.Io.Dir.createFileAbsolute(io, "/dev/null", .{ .truncate = false });

    // A launcher that leads a session with one member and ends at once, as a
    // terminal's launcher ends while a late child stays. The member holds the
    // pipe the test reads and reads the test's input, so it outlives the
    // launcher until the sweep, or the test, ends it.
    const script =
        \\import os, sys
        \\os.setsid()
        \\member = os.fork()
        \\if member == 0:
        \\    sys.stdin.buffer.read()
        \\    os._exit(0)
        \\sys.stdout.write("%d\n" % member); sys.stdout.flush()
        \\os._exit(0)
    ;
    const launcher = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const pid = launcher.id.?;
    const feed = launcher.stdin.?;
    defer feed.close(io);
    const reports = launcher.stdout.?;
    defer reports.close(io);
    var entry = launcher;
    entry.stdin = null;
    entry.stdout = null;
    // If the session never collected it, the test does.
    defer if (session.launcher) |*held| held.kill(io);
    var fds = [_]std.posix.pollfd{.{ .fd = reports.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    var line: [32]u8 = undefined;
    _ = try std.posix.read(reports.handle, &line);
    _ = try process_tree.waitUntilExitedUncollected(pid);

    // The control thread saw the launcher end. The identity lookup misses it,
    // as macOS's does while a launcher exits, so the close relies on the
    // kernel keeping it.
    session.launcher = entry;
    session.launcher_ended = true;
    session.launcher_target = .{
        .pid = pid,
        .token = try process_identity.ProcessInstanceToken.parse(
            "linux:00112233445566778899aabbccddeeff:1",
        ),
    };
    process_identity.process_token_match_for_test = &LauncherIdentity.match;
    defer process_identity.process_token_match_for_test = null;
    LauncherIdentity.answer = .missing;
    SweepCollect.go = .unset;
    SweepCollect.waited = false;
    SweepCollect.collected_in_window = false;
    test_after_launcher_decision = &SweepCollect.afterDecision;
    defer test_after_launcher_decision = null;
    const collector = try std.Thread.spawn(.{}, SweepCollect.collect, .{&session});

    session.killForExit();
    // The collector goes on even if the close never reached its decision.
    SweepCollect.go.set(io);
    collector.join();
    if (SweepCollect.collected_in_window or !SweepCollect.waited) {
        std.debug.print("the launcher was collected between the exit close's decision and its sweep (waited={any})\n", .{SweepCollect.waited});
        return error.TestCollectedDuringSweep;
    }
    // The sweep ended the member, and the launcher was collected once.
    fds[0].revents = 0;
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(reports.handle, &line));
    try std.testing.expect(session.launcher == null);
    try std.testing.expect(!process_tree.childHeldUntilCollected(pid));
}

test "the exit close traces why it did not end a launcher's session" {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-launcher-skip");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    defer session.deinitUnlaunched();
    // No process has this pid, so no answer below can signal anything.
    session.launcher_target = .{
        .pid = std.math.maxInt(std.posix.pid_t),
        .token = try process_identity.ProcessInstanceToken.parse(
            "linux:00112233445566778899aabbccddeeff:1",
        ),
    };
    process_identity.process_token_match_for_test = &LauncherIdentity.match;
    defer process_identity.process_token_match_for_test = null;

    // Each answer that leaves the session alone for want of an identity says
    // so, in a line of its own that names the terminal and that answer's reason.
    const skipped = "terminal session not ended at exit id=terminal-launcher-skip reason=";
    const answers = [_]struct { answer: process_identity.TokenMatch, line: []const u8 }{
        .{ .answer = .unavailable, .line = skipped ++ "launcher_identity_unavailable\n" },
        .{ .answer = .mismatched, .line = skipped ++ "launcher_identity_mismatched\n" },
    };
    for (answers) |expected| {
        const trace = try traceOfExitClose(alloc, &session, fixture.home, expected.answer);
        defer alloc.free(trace);
        try expectOneTraceLine(trace, expected.line);
    }

    // A launcher that is gone and collected has left nothing to end, so the
    // trace stays empty.
    const missing = try traceOfExitClose(alloc, &session, fixture.home, .missing);
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("", missing);

    // A launcher that is still the process it was goes on to end its session,
    // which is not a skip.
    const matched = try traceOfExitClose(alloc, &session, fixture.home, .matched);
    defer alloc.free(matched);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, matched, "terminal session not ended"));
}

/// Runs the exit close once, with `answer` as the result of the launcher's
/// identity check, and returns what that run traced. Every run traces to a
/// file of its own, so no line of an earlier run is in the result.
fn traceOfExitClose(
    alloc: Allocator,
    session: *Session,
    dir: []const u8,
    answer: process_identity.TokenMatch,
) ![]u8 {
    LauncherIdentity.answer = answer;
    return traceOfAction(alloc, session, dir, @tagName(answer), &Session.endLauncherSession);
}

/// Runs `action` on the session once and returns what that run traced. The
/// trace goes to a file named for `name`, so no line of another run is in the
/// result.
fn traceOfAction(
    alloc: Allocator,
    session: *Session,
    dir: []const u8,
    name: []const u8,
    action: *const fn (*Session) void,
) ![]u8 {
    var name_buffer: [96]u8 = undefined;
    const file_name = try std.mem.print(&name_buffer, "trace-{s}.log", .{name});
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, file_name });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");
    action(session);
    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, 1 << 20);
}

/// Checks that `trace` is exactly one terminal line, a time stamp and then
/// `message`, which ends in a newline.
fn expectOneTraceLine(trace: []const u8, message: []const u8) !void {
    const scope = " [terminal] ";
    const at = std.mem.find(u8, trace, scope) orelse return error.TestUnexpectedResult;
    try std.testing.expect(at > 0);
    for (trace[0..at]) |digit| try std.testing.expect(std.ascii.isDigit(digit));
    try std.testing.expectEqualStrings(message, trace[at + scope.len ..]);
}

/// What the identity check answers in a test, one answer for each call and the
/// last answer for every call after them.
const AnswersInOrder = struct {
    var answers: []const process_identity.TokenMatch = &.{};
    var calls: usize = 0;

    fn match(_: []const u8, _: process_identity.ProcessInstanceToken) process_identity.TokenMatch {
        const at = @min(calls, answers.len - 1);
        calls += 1;
        return answers[at];
    }
};

/// A step of the terminal's signal family that checks the terminal child's
/// identity before it signals, and the call that reaches it.
const SkipStep = struct {
    /// The `step=` that the trace names for this step.
    step: []const u8,
    /// The answers of the checks that come before this one in the same call.
    /// They all match, so the call gets as far as this step.
    earlier: []const process_identity.TokenMatch = &.{},
    run: *const fn (*Session) void,
};

fn recordExitTreeForSkipTest(session: *Session) void {
    var tree = session.recordProcessTreeForExit() orelse return;
    tree.deinit();
}

fn signalTreeForSkipTest(session: *Session) void {
    // Only the trace matters. The step under test ends in a result or in an
    // error that the trace of another test covers.
    _ = session.signalTerminalProcesses(.kill) catch null;
}

fn signalGroupForSkipTest(session: *Session) void {
    const target = session.signalTarget() orelse return;
    _ = session.signalVerifiedProcessGroup(target, .kill);
}

fn signalProcessForSkipTest(session: *Session) void {
    _ = session.signalNative(std.c.SIG.KILL);
}

/// A session whose terminal child has a valid identity token. Each test sets
/// the pid.
fn initSkipSession(alloc: Allocator, fixture: *TestDurableFixture) !Session {
    const id = try alloc.dupe(u8, "terminal-signal-skip");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
    );
    session.child_token = try process_identity.ProcessInstanceToken.parse(
        "linux:00112233445566778899aabbccddeeff:1",
    );
    return session;
}

/// Makes the identity check answer `skip`'s earlier checks with a match and
/// the check that it names with `answer`. `buffer` holds the answers, so it
/// must outlive the run.
fn answerSkipStep(
    comptime skip: SkipStep,
    buffer: *[skip.earlier.len + 1]process_identity.TokenMatch,
    answer: process_identity.TokenMatch,
) void {
    @memcpy(buffer[0..skip.earlier.len], skip.earlier);
    buffer[skip.earlier.len] = answer;
    AnswersInOrder.answers = buffer;
    AnswersInOrder.calls = 0;
}

/// Runs `skip` once with `answer` as the result of the check that it names,
/// and returns what that run traced.
fn traceOfSkipStep(
    alloc: Allocator,
    session: *Session,
    dir: []const u8,
    comptime skip: SkipStep,
    answer: process_identity.TokenMatch,
) ![]u8 {
    var answers: [skip.earlier.len + 1]process_identity.TokenMatch = undefined;
    answerSkipStep(skip, &answers, answer);
    defer AnswersInOrder.answers = &.{};
    var name_buffer: [64]u8 = undefined;
    const name = try std.mem.print(&name_buffer, "{s}-{s}", .{ skip.step, @tagName(answer) });
    return traceOfAction(alloc, session, dir, name, skip.run);
}

/// Checks the trace of `skip` for each answer of the identity check. A child
/// whose identity is unavailable or names another process is not signalled, and
/// the trace says which step was skipped and why, in one line. A child that is
/// gone has nothing to signal and says nothing. A child that matches goes on to
/// signal, which is not a skip. No process has the child's pid, so no answer
/// can signal anything.
fn expectSkipTraces(comptime skip: SkipStep) !void {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var session = try initSkipSession(alloc, &fixture);
    defer session.deinitUnlaunched();
    session.child_pid = std.math.maxInt(std.posix.pid_t);
    process_identity.process_token_match_for_test = &AnswersInOrder.match;
    defer process_identity.process_token_match_for_test = null;

    const skipped = "terminal child not signalled id=terminal-signal-skip step=" ++ skip.step ++ " reason=";
    const answers = [_]struct { answer: process_identity.TokenMatch, line: []const u8 }{
        .{ .answer = .unavailable, .line = skipped ++ "child_identity_unavailable\n" },
        .{ .answer = .mismatched, .line = skipped ++ "child_identity_mismatched\n" },
    };
    for (answers) |expected| {
        const trace = try traceOfSkipStep(alloc, &session, fixture.home, skip, expected.answer);
        defer alloc.free(trace);
        try expectOneTraceLine(trace, expected.line);
    }

    const missing = try traceOfSkipStep(alloc, &session, fixture.home, skip, .missing);
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("", missing);

    const matched = try traceOfSkipStep(alloc, &session, fixture.home, skip, .matched);
    defer alloc.free(matched);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, matched, "terminal child not signalled"));
}

/// Checks that `skip` signals the terminal child's group only when its identity
/// check matches. The child here is a real process that leads a group of its
/// own and ends on a kill, so a signal sent after a skipped check shows as its
/// end.
fn expectSkipSendsNothing(comptime skip: SkipStep) !void {
    if (!isSupported()) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var session = try initSkipSession(alloc, &fixture);
    defer session.deinitUnlaunched();

    // The leader reports once it leads its own session, then waits for a
    // signal. Its output pipe closes when it ends, so the pipe says when it is
    // gone.
    const script =
        \\import os, signal, sys
        \\os.setsid()
        \\sys.stdout.write("1\n"); sys.stdout.flush()
        \\signal.alarm(30); signal.pause()
    ;
    var leader = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer leader.kill(io);
    const reports = leader.stdout.?.handle;
    var fds = [_]std.posix.pollfd{.{ .fd = reports, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    var line: [8]u8 = undefined;
    _ = try std.posix.read(reports, &line);
    session.child_pid = leader.id.?;
    process_identity.process_token_match_for_test = &AnswersInOrder.match;
    defer process_identity.process_token_match_for_test = null;
    var answers: [skip.earlier.len + 1]process_identity.TokenMatch = undefined;
    defer AnswersInOrder.answers = &.{};

    for ([_]process_identity.TokenMatch{ .unavailable, .mismatched, .missing }) |answer| {
        answerSkipStep(skip, &answers, answer);
        skip.run(&session);
        fds[0].revents = 0;
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 200));
    }

    answerSkipStep(skip, &answers, .matched);
    skip.run(&session);
    fds[0].revents = 0;
    try std.testing.expect(try std.posix.poll(&fds, 15_000) != 0);
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(reports, &line));
}

const exit_tree_step: SkipStep = .{ .step = "exit_tree", .run = &recordExitTreeForSkipTest };
const tree_step: SkipStep = .{ .step = "tree", .run = &signalTreeForSkipTest };
const tree_recheck_step: SkipStep = .{
    .step = "tree_recheck",
    .earlier = &.{.matched},
    .run = &signalTreeForSkipTest,
};
const group_step: SkipStep = .{ .step = "group", .run = &signalGroupForSkipTest };
const process_step: SkipStep = .{ .step = "process", .run = &signalProcessForSkipTest };

test "the exit close traces why it did not record the terminal's process tree" {
    try expectSkipTraces(exit_tree_step);
}

test "a tree signal traces why it did not read the terminal's process tree" {
    try expectSkipTraces(tree_step);
}

test "a tree signal traces why it stopped after it read the terminal's process tree" {
    try expectSkipTraces(tree_recheck_step);
}

test "a process group signal traces why it did not signal the terminal's group" {
    try expectSkipTraces(group_step);
}

test "a process signal traces why it did not signal the terminal's child" {
    try expectSkipTraces(process_step);
}

test "a tree signal reaches the terminal's child only when its identity matches" {
    try expectSkipSendsNothing(tree_step);
}

test "a tree signal that stops after it read the tree sends nothing" {
    try expectSkipSendsNothing(tree_recheck_step);
}

test "a process group signal reaches the terminal's group only when its identity matches" {
    try expectSkipSendsNothing(group_step);
}

test "a process signal reaches the terminal's child only when its identity matches" {
    try expectSkipSendsNothing(process_step);
}

test "only an on value fails the next terminal cancellation open" {
    try std.testing.expect(!cancellationOpenFails(null));
    try std.testing.expect(!cancellationOpenFails("0"));
    try std.testing.expect(!cancellationOpenFails(""));
    try std.testing.expect(!cancellationOpenFails("false"));
    try std.testing.expect(cancellationOpenFails("1"));
}

const pty_partial_write_outcome_buffer_bytes: usize = 512;

fn checkPtyPartialWriteScript(bytes: []const u8) !void {
    if (comptime !@hasField(PartialWrite, "total")) return;
    if (bytes.len == 0) return;
    const payload_len: usize = @min(@as(usize, bytes[0]), 256);
    const steps = bytes[1..];
    var payload: [256]u8 = undefined;
    for (0..payload_len) |i| payload[i] = @intCast((i * 37 + 13) & 0xff);
    var sink: [256]u8 = undefined;
    const Scripted = struct {
        steps: []const u8,
        sink: []u8,
        pos: usize = 0,
        written: usize = 0,
        calls: usize = 0,
        pub fn writeStreaming(self: *@This(), _: std.Io, header: []const u8, data: []const []const u8, splat: usize) !usize {
            try std.testing.expectEqual(@as(usize, 0), header.len);
            try std.testing.expectEqual(@as(usize, 1), data.len);
            try std.testing.expectEqual(@as(usize, 1), splat);
            const chunk = data[0];
            self.calls += 1;
            const step = if (self.pos < self.steps.len) blk: {
                const v = self.steps[self.pos];
                self.pos += 1;
                break :blk v;
            } else 0xfc;
            switch (step & 0b11) {
                0, 1 => {
                    const n = @min(chunk.len, @as(usize, (step >> 2) + 1));
                    @memcpy(self.sink[self.written .. self.written + n], chunk[0..n]);
                    self.written += n;
                    return n;
                },
                2 => return error.WouldBlock,
                3 => return if ((step & 0x80) != 0) 0 else error.BrokenPipe,
                else => unreachable,
            }
        }
    };
    var writer: Scripted = .{ .steps = steps, .sink = sink[0..payload_len] };
    const outcome = writeNonblocking(std.testing.io, &writer, payload[0..payload_len]) catch |err| {
        try std.testing.expectEqual(error.BrokenPipe, err);
        try std.testing.expect(writer.written < payload_len);
        try std.testing.expectEqualSlices(u8, payload[0..writer.written], sink[0..writer.written]);
        try std.testing.expect(writer.calls <= payload_len + 1);
        return;
    };
    try std.testing.expect(writer.calls <= payload_len + 1);
    if (outcome) |partial| {
        try std.testing.expectEqual(@as(u32, @intCast(payload_len)), partial.total);
        try std.testing.expectEqual(@as(u32, @intCast(writer.written)), partial.written);
        try std.testing.expect(partial.written < partial.total);
        try std.testing.expectEqualSlices(u8, payload[0..writer.written], sink[0..writer.written]);
    } else {
        try std.testing.expectEqual(payload_len, writer.written);
        try std.testing.expectEqualSlices(u8, payload[0..payload_len], sink[0..payload_len]);
    }
}

test "writeNonblocking reports exact partial writes without waiting and avoids busy refusal" {
    if (comptime !@hasField(PartialWrite, "total")) return;
    try std.testing.expect(!(contracts.StructuredError{ .action = .write, .code = .cancelled, .retryable = true }).isBusyRefusal());
    // Empty write, immediate WouldBlock, mid-stream WouldBlock, zero-byte stop, multi-chunk complete, and error.
    try checkPtyPartialWriteScript(&.{0});
    try checkPtyPartialWriteScript(&.{ 32, 0x02 });
    try checkPtyPartialWriteScript(&.{ 32, (9 << 2) | 0, 0x02 });
    try checkPtyPartialWriteScript(&.{ 32, (4 << 2) | 1, 0x83 });
    try checkPtyPartialWriteScript(&.{ 10, (2 << 2) | 0, (2 << 2) | 1, (9 << 2) | 0 });
    try checkPtyPartialWriteScript(&.{ 16, (3 << 2) | 0, 0x03 });
}

test "writeNonblocking fixed-seed deterministic fuzz preserves exact prefix and bounds calls" {
    if (comptime !@hasField(PartialWrite, "total")) return;
    var prng = std.Random.DefaultPrng.init(0x5eedb721);
    const rand = prng.random();
    var buf: [pty_partial_write_outcome_buffer_bytes]u8 = undefined;
    for (0..2000) |_| {
        const len = rand.intRangeAtMost(usize, 1, buf.len);
        rand.bytes(buf[0..len]);
        try checkPtyPartialWriteScript(buf[0..len]);
    }
}

test "writeNonblocking on a full raw PTY reports exact bytes drained and completes on retry" {
    if (comptime !isSupported() or !@hasField(PartialWrite, "total")) return;
    const pty = try openPty();
    defer closeFd(pty.master);
    defer closeFd(pty.slave);
    var termios = try io_mod.tcgetattr(pty.slave);
    termios.lflag.ICANON = false;
    termios.lflag.ECHO = false;
    termios.lflag.ISIG = false;
    try io_mod.tcsetattr(pty.slave, .NOW, termios);
    const flags_rc = std.posix.system.fcntl(pty.slave, std.posix.F.GETFL, @as(usize, 0));
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(flags_rc));
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    _ = std.posix.system.fcntl(pty.slave, std.posix.F.SETFL, @as(usize, @intCast(flags_rc)) | nonblock);

    const payload_len: usize = if (builtin.target.os.tag == .macos) 4096 else 96 * 1024;
    const payload = try std.testing.allocator.alloc(u8, payload_len);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    const received = try std.testing.allocator.alloc(u8, payload_len);
    defer std.testing.allocator.free(received);

    const master_file: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = true } };
    var sent: usize = 0;
    var drained: usize = 0;
    var saw_partial = false;
    var attempts: usize = 0;
    while (sent < payload_len and attempts < 512) : (attempts += 1) {
        if (try writeNonblocking(std.testing.io, master_file, payload[sent..])) |partial| {
            try std.testing.expectEqual(@as(u32, @intCast(payload_len - sent)), partial.total);
            try std.testing.expect(partial.written < partial.total);
            sent += partial.written;
            saw_partial = true;
            while (drained < sent) {
                const n = try readAvailableFd(pty.slave, received[drained..sent], 100);
                if (n == 0) break;
                drained += n;
            }
            try std.testing.expectEqual(sent, drained);
        } else {
            sent = payload_len;
        }
    }
    while (drained < payload_len) {
        const n = try readAvailableFd(pty.slave, received[drained..], 100);
        if (n == 0) break;
        drained += n;
    }
    try std.testing.expect(saw_partial);
    try std.testing.expectEqual(payload_len, sent);
    try std.testing.expectEqual(payload_len, drained);
    try std.testing.expectEqualSlices(u8, payload, received);
}

test "pty_partial_write_outcome: writeNonblocking stops on WouldBlock with exact prefix and bounds calls on fuzzed input" {
    try std.testing.fuzz({}, fuzzPtyPartialWriteOutcome, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00",
            "\x20\x02",
            "\x20\x24\x02",
            "\x20\x11\x83",
        }) ++ @import("fuzz_corpus").pty_partial_write_outcome.*),
    });
}

test "every saved input of the pty_partial_write_outcome fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").pty_partial_write_outcome,
        pty_partial_write_outcome_buffer_bytes,
    );
}

fn fuzzPtyPartialWriteOutcome(_: void, smith: *std.testing.Smith) !void {
    var buf: [pty_partial_write_outcome_buffer_bytes]u8 = undefined;
    try checkPtyPartialWriteScript(buf[0..smith.slice(&buf)]);
}
