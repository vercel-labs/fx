//! Which fx run a marker or the writer claim names: a pid and the time the system says that process started. A pid
//! alone can come back for another process, so a run lives only while its pid names a process with the same start time
//! (`tests/tla/control_files/RecordWriter.tla` writer-mutant-pid-only).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const darwin_pidinfo = @import("../execution/darwin_pidinfo.zig");

pub const RunId = struct {
    pid: std.posix.pid_t,
    /// The process's start time in the system's own unit: microseconds on macOS, clock ticks since boot on Linux, 0
    /// where fx cannot read it.
    start: u64,

    pub fn eql(self: RunId, other: RunId) bool {
        return self.pid == other.pid and self.start == other.start;
    }

    /// `<pid>-<start>`, the form markers and the claim file use.
    pub fn format(self: RunId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}-{d}", .{ self.pid, self.start });
    }

    pub fn parse(text: []const u8) ?RunId {
        const dash = std.mem.findScalar(u8, text, '-') orelse return null;
        return .{
            .pid = std.fmt.parseInt(std.posix.pid_t, text[0..dash], 10) catch return null,
            .start = std.fmt.parseInt(u64, text[dash + 1 ..], 10) catch return null,
        };
    }
};

/// This process's run.
pub fn current() RunId {
    const pid = std.c.getpid();
    return .{ .pid = pid, .start = startOf(pid) orelse 0 };
}

/// Whether `id` names a live process: its pid exists and started when `id` says. A process fx cannot read, such as
/// another user's that took a freed pid, is not an fx run of this user, so it does not count as alive.
/// A process that is exiting, a zombie too, runs no code of its own: its guard is gone, and it can neither answer nor
/// take a change, so it is a run that ended.
pub fn lives(id: RunId) bool {
    if (id.pid <= 0) return false;
    std.posix.kill(id.pid, @fromBackingInt(@intCast(0))) catch |err| if (err == error.ProcessNotFound) return false;
    if (!readsStart()) return true;
    const found = readProcess(id.pid) orelse return false;
    return !found.exiting and found.start == id.start;
}

const Found = struct {
    start: u64,
    exiting: bool,
};

fn readProcess(pid: std.posix.pid_t) ?Found {
    if (comptime builtin.target.os.tag.isDarwin()) {
        var info: darwin_pidinfo.BsdInfo = undefined;
        const read = darwin_pidinfo.read(darwin_pidinfo.Libc, pid, darwin_pidinfo.bsd_info_flavor, 0, std.mem.asBytes(&info));
        if (read.len != @sizeOf(darwin_pidinfo.BsdInfo)) return null;
        return .{
            .start = info.pbi_start_tvsec * std.time.us_per_s + info.pbi_start_tvusec,
            .exiting = info.pbi_status == darwin_zombie or info.pbi_flags & darwin_in_exit != 0,
        };
    }
    if (comptime builtin.target.os.tag == .linux) {
        var path_buffer: [64]u8 = undefined;
        const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch return null;
        var text_buffer: [4096]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), path, &text_buffer) catch return null;
        return .{ .start = parseLinuxStat(text) orelse return null, .exiting = linuxStateExiting(text) or !linuxHasCommandLine(pid) };
    }
    return null;
}

/// `SZOMB` in `proc_bsdinfo.pbi_status`, and `PROC_FLAG_INEXIT` in its `pbi_flags` (`<sys/proc_info.h>`).
const darwin_zombie: u32 = 5;
const darwin_in_exit: u32 = 4;

/// Whether a `/proc/<pid>/stat` text names a zombie or a dead process: the state field after the command name.
pub fn linuxStateExiting(text: []const u8) bool {
    const close = std.mem.findScalarLast(u8, text, ')') orelse return false;
    if (close + 2 >= text.len) return false;
    return switch (text[close + 2]) {
        'Z', 'X', 'x' => true,
        else => false,
    };
}

/// A live process always has its program's name in `/proc/<pid>/cmdline`; one that is exiting has let its memory go,
/// and the file reads empty.
fn linuxHasCommandLine(pid: std.posix.pid_t) bool {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/proc/{d}/cmdline", .{pid}) catch return true;
    var byte: [1]u8 = undefined;
    const read = std.Io.Dir.cwd().readFile(io_mod.getIo(), path, &byte) catch return true;
    return read.len > 0;
}

fn readsStart() bool {
    return builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin();
}

/// The start time of `pid`, or null when the process is gone or fx cannot read it.
pub fn startOf(pid: std.posix.pid_t) ?u64 {
    if (comptime builtin.target.os.tag.isDarwin()) {
        var info: darwin_pidinfo.BsdInfo = undefined;
        const read = darwin_pidinfo.read(darwin_pidinfo.Libc, pid, darwin_pidinfo.bsd_info_flavor, 0, std.mem.asBytes(&info));
        if (read.len != @sizeOf(darwin_pidinfo.BsdInfo)) return null;
        return info.pbi_start_tvsec * std.time.us_per_s + info.pbi_start_tvusec;
    }
    if (comptime builtin.target.os.tag == .linux) return linuxStart(pid);
    return null;
}

/// Field 22 of `/proc/<pid>/stat`, counted after the command name's closing parenthesis, since the name may hold spaces.
fn linuxStart(pid: std.posix.pid_t) ?u64 {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch return null;
    var text_buffer: [4096]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), path, &text_buffer) catch return null;
    return parseLinuxStat(text);
}

/// The start time in a `/proc/<pid>/stat` text.
pub fn parseLinuxStat(text: []const u8) ?u64 {
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var number: usize = 3;
    while (fields.next()) |field| : (number += 1) {
        if (number == 22) return std.fmt.parseInt(u64, field, 10) catch null;
    }
    return null;
}

test "a zombie or dead process in /proc/<pid>/stat is exiting, also when its name holds a parenthesis" {
    try std.testing.expect(linuxStateExiting("4242 (fx) Z 1 4242 4242 0 -1 4194572"));
    try std.testing.expect(linuxStateExiting("4242 (fx) X 1"));
    try std.testing.expect(linuxStateExiting("4242 (a) b) x 1"));
    try std.testing.expect(!linuxStateExiting("4242 (fx) S 1 4242"));
    try std.testing.expect(!linuxStateExiting("4242 (fx) R 1"));
    try std.testing.expect(!linuxStateExiting("4242 (fx)"));
    try std.testing.expect(!linuxStateExiting("no parenthesis"));
}

test "this process lives, and the same pid with another start time does not" {
    const self = current();
    try std.testing.expect(lives(self));
    if (!readsStart()) return error.SkipZigTest;
    try std.testing.expect(!lives(.{ .pid = self.pid, .start = self.start + 1 }));
    try std.testing.expect(!lives(.{ .pid = 999_999_999, .start = self.start }));
}

test "a run id reads back from its text, and the Linux start field is found past a name with spaces" {
    var buffer: [64]u8 = undefined;
    const id: RunId = .{ .pid = 42, .start = 1234567 };
    const parsed = RunId.parse(try std.mem.print(&buffer, "{f}", .{id})).?;
    try std.testing.expect(parsed.eql(id));
    try std.testing.expect(RunId.parse("x-1") == null);
    try std.testing.expectEqual(@as(?u64, 777), parseLinuxStat("9 (a b) c) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 777 19"));
}
