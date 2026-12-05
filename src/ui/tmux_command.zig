//! Every tmux command fx runs, such as the pane checks and the history clear
//! that reset a tmux pane in `shell_runtime.zig`. Outside tests, tmux finds the
//! server that fx runs in from `TMUX`. A test build reaches only a server of
//! the test's own, by a socket in the test's tmp folder (`-S`), and never the
//! default server or the one `TMUX` names, so a test never touches the
//! developer's tmux. `scripts/check-tmux-door-boundary.sh` keeps every other
//! tmux call out of `src/`.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const process_group = @import("../core/shared/process_group.zig");

const Allocator = std.mem.Allocator;

/// Test builds only: the socket of the test's own tmux server, a path in the
/// test's `std.testing.tmpDir`. With none, `run` starts no process.
pub var test_socket: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

/// Test builds only: takes each call in place of tmux. It gets the tmux
/// arguments, as `run` got them, and a call it accepts returns an empty
/// success.
pub const TestRunner = *const fn (Allocator, []const []const u8) anyerror!void;
pub var test_runner: if (builtin.is_test) ?TestRunner else void = if (builtin.is_test) null else {};

const max_argv = 16;
// std.testing.tmpDir makes each test's folder here, under the working folder.
const test_tmp_folder = "/.zig-cache/tmp/";

/// Runs `tmux` with `args` through the process door, which holds it once a
/// close saved. The caller owns the result's stdout and stderr.
pub fn run(alloc: Allocator, args: []const []const u8) !std.process.RunResult {
    if (comptime builtin.is_test) {
        if (test_runner) |runner| {
            try runner(alloc, args);
            return .{ .term = .{ .exited = 0 }, .stdout = try alloc.alloc(u8, 0), .stderr = try alloc.alloc(u8, 0) };
        }
    }
    const socket = try socketFor(builtin.is_test, if (comptime builtin.is_test) test_socket else null);
    var argv_buf: [max_argv][]const u8 = undefined;
    const argv = try argvFor(&argv_buf, socket, args);
    return process_group.runChild(alloc, io_mod.getIo(), .{ .argv = argv });
}

/// The socket a call names: none outside tests, and in a test only a socket
/// in the test's own tmp folder.
fn socketFor(comptime is_test: bool, socket: ?[]const u8) error{TmuxServerNotPrivate}!?[]const u8 {
    if (!is_test) return null;
    const path = socket orelse return error.TmuxServerNotPrivate;
    if (std.mem.find(u8, path, test_tmp_folder) == null) return error.TmuxServerNotPrivate;
    return path;
}

/// `tmux`, then `-S socket` when there is a socket, then `args`, in `buf`.
fn argvFor(buf: *[max_argv][]const u8, socket: ?[]const u8, args: []const []const u8) error{TooManyTmuxArgs}![]const []const u8 {
    var len: usize = 0;
    buf[len] = "tmux";
    len += 1;
    if (socket) |path| {
        buf[len] = "-S";
        buf[len + 1] = path;
        len += 2;
    }
    if (args.len > buf.len - len) return error.TooManyTmuxArgs;
    @memcpy(buf[len..][0..args.len], args);
    return buf[0 .. len + args.len];
}

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "a tmux call names a private socket only in a test build" {
    var buf: [max_argv][]const u8 = undefined;
    const args = [_][]const u8{ "capture-pane", "-p", "-t", "%3" };

    // Outside tests, tmux finds fx's own server from TMUX.
    try expectArgv(
        &.{ "tmux", "capture-pane", "-p", "-t", "%3" },
        try argvFor(&buf, try socketFor(false, "/x/.zig-cache/tmp/a/s"), &args),
    );
    // In a test, only the test's own socket.
    try expectArgv(
        &.{ "tmux", "-S", "/x/.zig-cache/tmp/a/s", "capture-pane", "-p", "-t", "%3" },
        try argvFor(&buf, try socketFor(true, "/x/.zig-cache/tmp/a/s"), &args),
    );
    // No socket, or one outside the test's tmp folder, such as the default
    // server's or the one TMUX names, is refused.
    try std.testing.expectError(error.TmuxServerNotPrivate, socketFor(true, null));
    try std.testing.expectError(error.TmuxServerNotPrivate, socketFor(true, "/tmp/tmux-1000/default"));

    const many: [max_argv][]const u8 = @splat("x");
    try std.testing.expectError(error.TooManyTmuxArgs, argvFor(&buf, null, &many));
}

test "a tmux call in a test with no private server starts nothing" {
    const testing_close_hold = @import("../core/shared/testing_close_hold.zig");
    try std.testing.expectError(error.TmuxServerNotPrivate, run(std.testing.allocator, &.{"list-sessions"}));

    // It never reaches the process door, which holds every start once a close
    // saved, so no child started.
    const List = struct {
        fn start() void {
            const result = run(std.testing.allocator, &.{"list-sessions"}) catch return;
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
        }
    };
    try std.testing.expect(!try testing_close_hold.heldAfterSave(List.start, .{}));
}
