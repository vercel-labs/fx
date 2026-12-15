const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig");
const native_secret_store = @import("native_secret_store.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const secret = @import("../auth/secret.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const poll_once = @import("../shared/poll_once.zig");
const signal_storm = @import("../shared/testing_signal_storm.zig");
const testing_pid = @import("../shared/testing_pid.zig");

pub const clipboard = host.Clipboard{
    .copy_fn = copyToClipboard,
    .copy_file_fn = copy_file_to_clipboard,
    .read_text_fn = read_clipboard_text,
    .starts_child = clipboardCommand(builtin.target.os.tag) != null and clipboardReadCommand(builtin.target.os.tag) != null,
};

pub const secret_store = native_secret_store.provider;

fn copyToClipboard(_: ?*anyopaque, text: []const u8) host.ClipboardError!bool {
    const argv = clipboardCommand(builtin.target.os.tag) orelse return false;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromSeconds(clipboard_child_timeout_seconds),
    });
    try runClipboardCopy(argv, deadline, text);
    return true;
}

fn runClipboardCopy(
    argv: []const []const u8,
    deadline: std.Io.Clock.Timestamp,
    text: []const u8,
) host.ClipboardError!void {
    const io = io_mod.getIo();
    const spawned = process_group.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }, .{}) catch |err| {
        debug_trace.logf("host", "clipboard copy spawn failed err={s}", .{@errorName(err)});
        return error.CopyFailed;
    };
    var child = spawned.child;
    defer process_group.killAndReap(&child, spawned.slot, "clipboard copy");

    const stdin = child.stdin orelse {
        debug_trace.logf("host", "clipboard copy failed reason=stdin_unavailable", .{});
        return error.CopyFailed;
    };
    var written_bytes: usize = 0;
    const write_result = writeClipboardText(io, stdin.handle, text, deadline, &written_bytes);
    stdin.close(io);
    child.stdin = null;
    write_result catch |err| {
        debug_trace.logf(
            "host",
            "clipboard copy write failed err={s} written_bytes={d} total_bytes={d}",
            .{ @errorName(err), written_bytes, text.len },
        );
        return error.CopyFailed;
    };

    const term = process_group.waitWithDeadline(&child, spawned.slot, deadline) catch |err| {
        debug_trace.logf("host", "clipboard copy wait failed err={s}", .{@errorName(err)});
        return error.CopyFailed;
    };
    if (!copySucceeded(term)) {
        logUnsuccessfulTerm("copy", term);
        return error.CopyFailed;
    }
}

/// Writes all of `text` to a helper's stdin before `deadline`. The fd is
/// non-blocking, so a write never waits: it takes what fits and returns the
/// count. When the pipe is full, the write waits in poll for room, up to the
/// time left. `written` counts the bytes the helper took, for the caller's trace.
fn writeClipboardText(
    io: std.Io,
    fd: std.posix.fd_t,
    text: []const u8,
    deadline: std.Io.Clock.Timestamp,
    written: *usize,
) !void {
    try setNonBlocking(fd);
    while (written.* < text.len) {
        const remaining_ms = deadline.durationFromNow(io).raw.toMilliseconds();
        if (remaining_ms <= 0) return error.WriteTimeout;
        const rest = text[written.*..];
        const rc = std.c.write(fd, rest.ptr, rest.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => written.* += @intCast(rc),
            .INTR => {},
            .AGAIN => try waitWritable(fd, remaining_ms),
            .PIPE => return error.BrokenPipe,
            else => return error.WriteFailed,
        }
    }
}

/// Waits until `fd` takes more bytes or `remaining_ms` passes. A signal ends
/// the wait early, and the caller works out the time left from the deadline
/// again, so signals cannot stretch the copy past it ("native clipboard copy
/// keeps its deadline while signals interrupt the wait for room").
fn waitWritable(fd: std.posix.fd_t, remaining_ms: i64) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
    switch (poll_once.pollOnce(&fds, remaining_ms) catch return error.WriteFailed) {
        .timed_out => return error.WriteTimeout,
        .ready, .interrupted => {},
    }
}

fn setNonBlocking(fd: std.posix.fd_t) !void {
    const current = while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, current | nonblock))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

const ClipboardProcessResult = struct {
    term: std.process.Child.Term,
    stderr: []u8,
};

fn collect_clipboard_process_output(
    alloc: std.mem.Allocator,
    child: *std.process.Child,
    deadline: std.Io.Clock.Timestamp,
) std.process.RunError![]u8 {
    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io_mod.getIo(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(64, .{ .deadline = deadline })) |_| {
        if (stdout_reader.buffered().len > 1024 or stderr_reader.buffered().len > 4096) {
            return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |fill_err| return fill_err,
    }
    try multi_reader.checkAnyError();

    return multi_reader.toOwnedSlice(1);
}

fn close_clipboard_process_streams(child: *std.process.Child) void {
    const io = io_mod.getIo();
    if (child.stdin) |stdin| stdin.close(io);
    if (child.stdout) |stdout| stdout.close(io);
    if (child.stderr) |stderr| stderr.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
}

fn run_clipboard_process(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    deadline: std.Io.Clock.Timestamp,
) !ClipboardProcessResult {
    const spawned = try process_group.spawn(io_mod.getIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .{});
    var child = spawned.child;
    defer process_group.killAndReap(&child, spawned.slot, "clipboard file copy");
    defer close_clipboard_process_streams(&child);

    const term = try process_group.waitWithDeadline(&child, spawned.slot, deadline);
    const stderr = try collect_clipboard_process_output(alloc, &child, deadline);
    return .{
        .term = term,
        .stderr = stderr,
    };
}

// Publish eager file representations so the pasteboard server owns them after
// this short-lived process exits.
fn copy_file_to_clipboard(_: ?*anyopaque, alloc: std.mem.Allocator, path: []const u8) host.ClipboardError!bool {
    if (comptime builtin.target.os.tag != .macos) return false;

    const script =
        \\function run(argv) {
        \\  ObjC.import("AppKit");
        \\  var url = $.NSURL.fileURLWithPath(argv[0]).standardizedURL;
        \\  var expected = ObjC.unwrap(url.absoluteString);
        \\  var pb = $.NSPasteboard.generalPasteboard;
        \\  pb.clearContents;
        \\  if (!pb.setStringForType(expected, "public.file-url")) {
        \\    throw new Error("public.file-url materialization failed");
        \\  }
        \\  var files = $.NSArray.arrayWithObject(argv[0]);
        \\  if (!pb.setPropertyListForType(files, "NSFilenamesPboardType")) {
        \\    throw new Error("NSFilenamesPboardType materialization failed");
        \\  }
        \\  var copiedValue = pb.stringForType("public.file-url");
        \\  if (!copiedValue) throw new Error("public.file-url readback missing");
        \\  var copied = ObjC.unwrap(copiedValue);
        \\  if (copied !== expected) throw new Error("public.file-url readback mismatch");
        \\  var copiedFiles = ObjC.deepUnwrap(pb.propertyListForType("NSFilenamesPboardType"));
        \\  if (!copiedFiles || copiedFiles.length !== 1 || copiedFiles[0] !== argv[0]) {
        \\    throw new Error("NSFilenamesPboardType readback mismatch");
        \\  }
        \\}
    ;
    const argv: []const []const u8 = &.{ "osascript", "-l", "JavaScript", "-e", script, path };
    const started_ms = io_mod.milliTimestamp();
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    });
    const result = run_clipboard_process(alloc, argv, deadline) catch |err| {
        const finished_ms = io_mod.milliTimestamp();
        const elapsed_ms = if (finished_ms >= started_ms) finished_ms - started_ms else 0;
        debug_trace.logf("host", "clipboard file copy process failed err={s} elapsed_ms={d}", .{ @errorName(err), elapsed_ms });
        return error.CopyFailed;
    };
    defer alloc.free(result.stderr);

    const finished_ms = io_mod.milliTimestamp();
    const elapsed_ms = if (finished_ms >= started_ms) finished_ms - started_ms else 0;
    switch (result.term) {
        .exited => |code| {
            if (code == 0) return true;
            debug_trace.logf("host", "clipboard file copy failed exit_code={d} elapsed_ms={d} stderr={s}", .{ code, elapsed_ms, result.stderr });
        },
        .signal => |signal| debug_trace.logf("host", "clipboard file copy failed term=signal signal={d} elapsed_ms={d} stderr={s}", .{ @backingInt(signal), elapsed_ms, result.stderr }),
        .stopped => |signal| debug_trace.logf("host", "clipboard file copy failed term=stopped signal={d} elapsed_ms={d} stderr={s}", .{ @backingInt(signal), elapsed_ms, result.stderr }),
        .unknown => |status| debug_trace.logf("host", "clipboard file copy failed term=unknown status={d} elapsed_ms={d} stderr={s}", .{ status, elapsed_ms, result.stderr }),
    }
    return error.CopyFailed;
}

const max_clipboard_text_bytes: usize = 16 * 1024 * 1024;
/// stderr is read only to recognize xclip's "no text" message, which is short.
const max_clipboard_read_stderr_bytes: usize = 1024;
const clipboard_child_timeout_seconds = 2;
/// Free buffer bytes the reader keeps for each read, in bytes.
const clipboard_read_spare_capacity_bytes: usize = 64;
/// Exit status xclip uses when the selection has no text target.
const no_text_exit_code: u8 = 1;

const ClipboardReadOutput = struct {
    text: []u8,
    stderr: []u8,
};

const ClipboardReadResult = struct {
    term: std.process.Child.Term,
    text: []u8,
    stderr: []u8,
};

// Both pipes are drained before the child is waited on: a child that fills a
// pipe cannot exit until it is read, so waiting first would time out large text.
// The text may be a key the person copied (`RULES.md` R4.8), so the buffers
// grow through `secret.Wiping`: every block they give back is wiped first. The
// caller frees `text` with `secret.zeroAndFree`.
fn collect_clipboard_read_output(
    alloc: std.mem.Allocator,
    child: *std.process.Child,
    deadline: std.Io.Clock.Timestamp,
    max_stdout_bytes: usize,
) !ClipboardReadOutput {
    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    var wiping: secret.Wiping = .init(alloc);
    multi_reader.init(wiping.allocator(), io_mod.getIo(), multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(clipboard_read_spare_capacity_bytes, .{ .deadline = deadline })) |_| {
        if (stdout_reader.buffered().len > max_stdout_bytes) return error.StreamTooLong;
        if (stderr_reader.buffered().len > max_clipboard_read_stderr_bytes) return error.StderrTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |fill_err| return fill_err,
    }
    try multi_reader.checkAnyError();

    const text = try multi_reader.toOwnedSlice(0);
    errdefer secret.zeroAndFree(alloc, text);
    return .{ .text = text, .stderr = try multi_reader.toOwnedSlice(1) };
}

fn run_clipboard_read(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    deadline: std.Io.Clock.Timestamp,
    max_stdout_bytes: usize,
) !ClipboardReadResult {
    const spawned = try process_group.spawn(io_mod.getIo(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .{});
    var child = spawned.child;
    defer process_group.killAndReap(&child, spawned.slot, "clipboard text read");
    defer close_clipboard_process_streams(&child);

    const output = try collect_clipboard_read_output(alloc, &child, deadline, max_stdout_bytes);
    errdefer {
        secret.zeroAndFree(alloc, output.text);
        alloc.free(output.stderr);
    }
    const term = try process_group.waitWithDeadline(&child, spawned.slot, deadline);
    return .{ .term = term, .text = output.text, .stderr = output.stderr };
}

/// True when the read failed only because the selection has no text target.
/// xclip reports that as `Error: target STRING not available` with exit 1.
fn noTextTarget(term: std.process.Child.Term, stderr: []const u8) bool {
    const code = switch (term) {
        .exited => |exit_code| exit_code,
        else => return false,
    };
    if (code != no_text_exit_code) return false;
    const message = std.mem.trim(u8, stderr, " \r\n\t");
    return std.mem.startsWith(u8, message, "Error: target ") and
        std.mem.endsWith(u8, message, " not available");
}

/// Runs a read command. Returns the stdout bytes, owned by the caller, who
/// frees them with `secret.zeroAndFree`, or null when the read worked but
/// found no text. Every failed read is an error.
fn runClipboardTextRead(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    deadline: std.Io.Clock.Timestamp,
    max_stdout_bytes: usize,
) host.ClipboardError!?[]u8 {
    const result = run_clipboard_read(alloc, argv, deadline, max_stdout_bytes) catch |err| {
        debug_trace.logf("host", "clipboard text read failed err={s}", .{@errorName(err)});
        return switch (err) {
            error.Timeout => error.ReadTimedOut,
            error.StreamTooLong => error.ReadTooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
    };
    defer alloc.free(result.stderr);
    if (noTextTarget(result.term, result.stderr)) {
        secret.zeroAndFree(alloc, result.text);
        return null;
    }
    if (!copySucceeded(result.term)) {
        secret.zeroAndFree(alloc, result.text);
        logUnsuccessfulTerm("text read", result.term);
        return error.ReadFailed;
    }
    if (result.text.len == 0) {
        secret.zeroAndFree(alloc, result.text);
        return null;
    }
    return result.text;
}

fn read_clipboard_text(_: ?*anyopaque, alloc: std.mem.Allocator) host.ClipboardError!?[]u8 {
    const argv = clipboardReadCommand(builtin.target.os.tag) orelse return null;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromSeconds(clipboard_child_timeout_seconds),
    });
    return runClipboardTextRead(alloc, argv, deadline, max_clipboard_text_bytes);
}

fn clipboardCommand(os_tag: std.Target.Os.Tag) ?[]const []const u8 {
    return switch (os_tag) {
        .macos => &.{"pbcopy"},
        .linux => &.{ "xclip", "-selection", "clipboard" },
        else => null,
    };
}

fn clipboardReadCommand(os_tag: std.Target.Os.Tag) ?[]const []const u8 {
    return switch (os_tag) {
        .macos => &.{"pbpaste"},
        .linux => &.{ "xclip", "-selection", "clipboard", "-o" },
        else => null,
    };
}

fn copySucceeded(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        .signal, .stopped, .unknown => false,
    };
}

fn logUnsuccessfulTerm(operation: []const u8, term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| debug_trace.logf("host", "clipboard {s} failed exit_code={d}", .{ operation, code }),
        .signal => |signal| debug_trace.logf("host", "clipboard {s} failed term=signal signal={d}", .{ operation, @backingInt(signal) }),
        .stopped => |signal| debug_trace.logf("host", "clipboard {s} failed term=stopped signal={d}", .{ operation, @backingInt(signal) }),
        .unknown => |status| debug_trace.logf("host", "clipboard {s} failed term=unknown status={d}", .{ operation, status }),
    }
}

test "native clipboard selects the platform read command" {
    try std.testing.expectEqualSlices([]const u8, &.{"pbpaste"}, clipboardReadCommand(.macos).?);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "xclip", "-selection", "clipboard", "-o" },
        clipboardReadCommand(.linux).?,
    );
    try std.testing.expect(clipboardReadCommand(.windows) == null);
    try std.testing.expect(clipboardReadCommand(.wasi) == null);
}

fn testReadDeadline(milliseconds: i64) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(milliseconds),
    });
}

test "native clipboard read reports a command that outlives its deadline" {
    try std.testing.expectError(error.ReadTimedOut, runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "sleep 5" },
        testReadDeadline(100),
        max_clipboard_text_bytes,
    ));
}

test "native clipboard read reports a command that exits non-zero" {
    try std.testing.expectError(error.ReadFailed, runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "exit 3" },
        testReadDeadline(5000),
        max_clipboard_text_bytes,
    ));
}

test "native clipboard read reports output over the byte cap" {
    try std.testing.expectError(error.ReadTooLarge, runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "printf abcdef" },
        testReadDeadline(5000),
        3,
    ));
}

test "native clipboard read returns stdout bytes unchanged" {
    const text = (try runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "printf 'a\\r\\nb'" },
        testReadDeadline(5000),
        max_clipboard_text_bytes,
    )).?;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a\r\nb", text);
}

test "native clipboard read gives back no buffer that held the clipboard text, on success or failure" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    // The text may be a key the person copied (`RULES.md` R4.8). It is long,
    // so the reader's buffer grows while it reads.
    const print_key = "printf 'sk-NATIVE-CLIPBOARD-6089'; head -c 16384 /dev/zero | tr '\\0' x";
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "sk-NATIVE-CLIPBOARD-6089" };
        const text = (try runClipboardTextRead(scan.allocator(), &.{ "sh", "-c", print_key }, testReadDeadline(5000), max_clipboard_text_bytes)).?;
        try std.testing.expect(std.mem.startsWith(u8, text, "sk-NATIVE-CLIPBOARD-6089"));
        secret.zeroAndFree(scan.allocator(), text);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "sk-NATIVE-CLIPBOARD-6089" };
        try std.testing.expectError(error.ReadFailed, runClipboardTextRead(
            scan.allocator(),
            &.{ "sh", "-c", print_key ++ "; exit 3" },
            testReadDeadline(5000),
            max_clipboard_text_bytes,
        ));
        try scan.expectWiped();
    }
}

test "native clipboard read treats xclip's no-text message as an empty clipboard" {
    try std.testing.expect((try runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "echo 'Error: target STRING not available' >&2; exit 1" },
        testReadDeadline(5000),
        max_clipboard_text_bytes,
    )) == null);
}

test "native clipboard read keeps other stderr messages as failures" {
    try std.testing.expectError(error.ReadFailed, runClipboardTextRead(
        std.testing.allocator,
        &.{ "sh", "-c", "echo \"Error: Can't open display: :99\" >&2; exit 1" },
        testReadDeadline(5000),
        max_clipboard_text_bytes,
    ));
}

test "native clipboard read reports a program that cannot start" {
    try std.testing.expectError(error.ReadFailed, runClipboardTextRead(
        std.testing.allocator,
        &.{"fx-no-such-clipboard-tool"},
        testReadDeadline(5000),
        max_clipboard_text_bytes,
    ));
}

test "native clipboard selects the platform command" {
    try std.testing.expectEqualStrings("pbcopy", clipboardCommand(.macos).?[0]);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "xclip", "-selection", "clipboard" },
        clipboardCommand(.linux).?,
    );
    try std.testing.expect(clipboardCommand(.windows) == null);
    try std.testing.expect(clipboardCommand(.wasi) == null);
}

test "native clipboard accepts only a successful exit" {
    try std.testing.expect(copySucceeded(.{ .exited = 0 }));
    try std.testing.expect(!copySucceeded(.{ .exited = 1 }));
    try std.testing.expect(!copySucceeded(.{ .signal = .TERM }));
    try std.testing.expect(!copySucceeded(.{ .stopped = .STOP }));
    try std.testing.expect(!copySucceeded(.{ .unknown = 1 }));
}

test "native clipboard copy kills a command that outlives its deadline" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ root, "child.pid" });
    defer alloc.free(pid_path);
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(error.CopyFailed, runClipboardCopy(
        &.{ "sh", "-c", "trap '' TERM; echo $$ > \"$1\"; exec sleep 5", "sh", pid_path },
        testReadDeadline(1000),
        "text",
    ));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < 5000);

    const pid_text = try tmp.dir.readFileAlloc(io, "child.pid", alloc, .limited(32));
    defer alloc.free(pid_text);
    const pid = try testing_pid.parse(pid_text);
    var status: c_int = undefined;
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.c.W.NOHANG)));
}

const one_mebibyte_bytes: usize = 1024 * 1024;

test "native clipboard copy bounds a write that the helper never reads" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const pid_path = try std.Io.Dir.path.join(alloc, &.{ root, "child.pid" });
    defer alloc.free(pid_path);
    const text = try alloc.alloc(u8, one_mebibyte_bytes);
    defer alloc.free(text);
    @memset(text, 'x');

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(error.CopyFailed, runClipboardCopy(
        &.{ "sh", "-c", "echo $$ > \"$1\"; exec sleep 5", "sh", pid_path },
        testReadDeadline(500),
        text,
    ));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < 2000);

    const pid_text = try tmp.dir.readFileAlloc(io, "child.pid", alloc, .limited(32));
    defer alloc.free(pid_text);
    const pid = try testing_pid.parse(pid_text);
    var status: c_int = undefined;
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.c.W.NOHANG)));
}

test "native clipboard copy keeps its deadline while signals interrupt the wait for room" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, one_mebibyte_bytes);
    defer alloc.free(text);
    @memset(text, 'x');

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(error.CopyFailed, runClipboardCopy(
        &.{ "sh", "-c", "exec sleep 5" },
        testReadDeadline(500),
        text,
    ));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1500) catch |err| {
        std.debug.print("the copy took {d} ms against its 500 ms deadline\n", .{elapsed_ms});
        return err;
    };
}

test "native clipboard copy writes a large text in full to a helper that reads it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const out_path = try std.Io.Dir.path.join(alloc, &.{ root, "copied.bin" });
    defer alloc.free(out_path);
    const text = try alloc.alloc(u8, one_mebibyte_bytes);
    defer alloc.free(text);
    for (text, 0..) |*byte, index| byte.* = @intCast(index % 251);

    try runClipboardCopy(&.{ "sh", "-c", "cat > \"$1\"", "sh", out_path }, testReadDeadline(5000), text);

    const copied = try tmp.dir.readFileAlloc(io, "copied.bin", alloc, .limited(one_mebibyte_bytes + 1));
    defer alloc.free(copied);
    try std.testing.expectEqualSlices(u8, text, copied);
}

test "native clipboard copy fails at once when the helper exits without reading" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, one_mebibyte_bytes);
    defer alloc.free(text);
    @memset(text, 'x');

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.CopyFailed,
        runClipboardCopy(&.{ "sh", "-c", "exit 0" }, testReadDeadline(5000), text),
    );
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 2000) catch |err| {
        std.debug.print("the copy took {d} ms after the helper exited\n", .{elapsed_ms});
        return err;
    };
}

test "native clipboard copy delivers a large text in order to a helper that reads slowly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const out_path = try std.Io.Dir.path.join(alloc, &.{ root, "copied.bin" });
    defer alloc.free(out_path);
    const text = try alloc.alloc(u8, one_mebibyte_bytes);
    defer alloc.free(text);
    for (text, 0..) |*byte, index| byte.* = @intCast(index % 251);

    try runClipboardCopy(
        &.{ "sh", "-c", "sleep 1; cat > \"$1\"", "sh", out_path },
        testReadDeadline(5000),
        text,
    );

    const copied = try tmp.dir.readFileAlloc(io, "copied.bin", alloc, .limited(one_mebibyte_bytes + 1));
    defer alloc.free(copied);
    try std.testing.expectEqualSlices(u8, text, copied);
}

/// What `process_group.test_before_kill` saw: whether it ran, and whether the
/// process door still listed the child it was about to kill.
var kill_seen: std.atomic.Value(bool) = .init(false);
var listed_at_kill: std.atomic.Value(bool) = .init(false);

fn recordListedAtKill(pid: std.posix.pid_t) void {
    listed_at_kill.store(process_group.stopOfListedForTest(pid) != null, .seq_cst);
    kill_seen.store(true, .seq_cst);
}

fn expectListedAtKill() !void {
    try std.testing.expect(kill_seen.load(.seq_cst));
    try std.testing.expect(listed_at_kill.load(.seq_cst));
    kill_seen.store(false, .seq_cst);
    listed_at_kill.store(false, .seq_cst);
}

test "each clipboard helper still lists a child that outlives its deadline when it kills it" {
    const alloc = std.testing.allocator;
    kill_seen.store(false, .seq_cst);
    process_group.test_before_kill = recordListedAtKill;
    defer process_group.test_before_kill = null;
    const sleeper: []const []const u8 = &.{ "/bin/sh", "-c", "exec sleep 30" };

    try std.testing.expectError(error.CopyFailed, runClipboardCopy(sleeper, testReadDeadline(100), "text"));
    try expectListedAtKill();
    try std.testing.expectError(error.Timeout, run_clipboard_process(alloc, sleeper, testReadDeadline(100)));
    try expectListedAtKill();
    try std.testing.expectError(error.Timeout, run_clipboard_read(alloc, sleeper, testReadDeadline(100), 1024));
    try expectListedAtKill();
}

/// What `process_group.test_before_reap` saw: whether it ran, and whether the
/// process door still listed the child it was about to reap.
var reap_seen: std.atomic.Value(bool) = .init(false);
var listed_at_reap: std.atomic.Value(bool) = .init(false);

fn recordListedAtReap(pid: std.posix.pid_t) void {
    listed_at_reap.store(process_group.stopOfListedForTest(pid) != null, .seq_cst);
    reap_seen.store(true, .seq_cst);
}

fn expectUnlistedAtReap() !void {
    try std.testing.expect(reap_seen.load(.seq_cst));
    try std.testing.expect(!listed_at_reap.load(.seq_cst));
    reap_seen.store(false, .seq_cst);
    listed_at_reap.store(true, .seq_cst);
}

test "each clipboard helper ends the listing of a child that exited before it reaps the child" {
    const alloc = std.testing.allocator;
    reap_seen.store(false, .seq_cst);
    listed_at_reap.store(true, .seq_cst);
    process_group.test_before_reap = recordListedAtReap;
    defer process_group.test_before_reap = null;

    try runClipboardCopy(&.{ "/bin/sh", "-c", "cat >/dev/null" }, testReadDeadline(5000), "text");
    try expectUnlistedAtReap();
    const copied = try run_clipboard_process(alloc, &.{ "/bin/sh", "-c", "exit 0" }, testReadDeadline(5000));
    alloc.free(copied.stderr);
    try expectUnlistedAtReap();
    const read = try run_clipboard_read(alloc, &.{ "/bin/sh", "-c", "printf ok" }, testReadDeadline(5000), 1024);
    alloc.free(read.text);
    alloc.free(read.stderr);
    try expectUnlistedAtReap();
}

test "the clipboard helpers hold at the process door once a close saved" {
    const Copy = struct {
        fn run() void {
            // Only whether the start held counts.
            runClipboardCopy(&.{ "/bin/sh", "-c", "exit 0" }, testReadDeadline(5000), "text") catch return;
        }
    };
    const FileCopy = struct {
        fn run() void {
            // Only whether the start held counts.
            const result = run_clipboard_process(std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }, testReadDeadline(5000)) catch return;
            std.testing.allocator.free(result.stderr);
        }
    };
    const Read = struct {
        fn run() void {
            // Only whether the start held counts.
            const result = run_clipboard_read(std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }, testReadDeadline(5000), 1024) catch return;
            std.testing.allocator.free(result.text);
            std.testing.allocator.free(result.stderr);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Copy.run, .{}));
    try std.testing.expect(try testing_close_hold.heldAfterSave(FileCopy.run, .{}));
    try std.testing.expect(try testing_close_hold.heldAfterSave(Read.run, .{}));
}
