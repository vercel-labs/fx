//! The other fx runs of this profile that live now, read from the OS process table, never from a file. Any process of
//! the person's can rewrite, delete or replace every file under the profile, so markers and the record cannot say
//! that a run lives. No process can change another process's pid, start time, arguments or environment, or hide it
//! from the process table, so a run found here is one (`tests/tla/control_files/AskLiveRun.tla` ask-mutant-peer-by-marker).
//!
//! A process counts as a run of this profile when its name is `fx`, its arguments start a guard as fx's own parser
//! reads them (the caller passes that rule in), and its environment names the same profile: `FX_HOME`, else
//! `$HOME/.fx`, as real paths. A process whose arguments or profile fx cannot read counts as a run of this profile, so
//! a mistake makes fx ask, never accept.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const darwin_pidinfo = @import("../execution/darwin_pidinfo.zig");
const run_id = @import("run_id.zig");

/// The first arguments of fx's commands that never start a guard: they read or change settings and leave, or are fx's
/// own helpers. Any other command line counts as a run, the TUI's, `fx ask`'s and `fx acp`'s too; a command added
/// later and missing here makes a start ask while it runs, never accept.
const no_guard_commands = [_][]const u8{
    "login",    "logout",    "status", "permissions", "mcp",        "hook",    "mod",     "models",
    "provider", "doctor",    "teams",  "session",     "sessions",   "credits", "usage",   "upgrade",
    "replay",   "workspace", "config", "theme",       "completion", "help",    "version", "--help",
    "-h",       "--version", "-v",
};

const internal_helpers = [_][]const u8{ "__fx_foreground_session__", "__fx_runner__" };

/// Whether a command line, the arguments after the program's name, starts a control-file guard. Only the first
/// argument is read: a launch flag before a command makes the line count, which only makes a start ask.
pub fn startsGuard(args: []const []const u8) bool {
    if (args.len == 0) return true;
    const first = args[0];
    // `--fx-internal-mcp-owner`, `--fx-internal-terminal-control`, `--fx-internal-terminal-launcher`.
    if (std.mem.startsWith(u8, first, "--fx-internal-")) return false;
    // The supervisor a shell command runs under (`command_runner.foreground_session_token`), which outlives a killed
    // run while its command does, and the sandbox runner (`runner_main.subcommand`).
    for (internal_helpers) |name| if (std.mem.eql(u8, first, name)) return false;
    for (no_guard_commands) |name| if (std.mem.eql(u8, first, name)) return false;
    return true;
}

/// The most bytes of a process's arguments or environment fx reads. Past it fx cannot tell, and the process counts.
const max_args_bytes: usize = 1024 * 1024;

/// Whether `a` started before `b`: by the OS start time, then by pid, so every run orders the same pair the same way.
pub fn olderThan(a: run_id.RunId, b: run_id.RunId) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.pid < b.pid;
}

/// The live runs of the profile at `profile_root` that started before `self`, oldest first. Memory belongs to `arena`.
pub fn olderRuns(arena: std.mem.Allocator, profile_root: []const u8, self: run_id.RunId) ![]run_id.RunId {
    if (comptime !supported()) return &.{};
    const own_root = io_mod.realpathAlloc(arena, profile_root) catch try arena.dupe(u8, profile_root);
    var found: std.ArrayList(run_id.RunId) = .empty;
    var listed: std.ArrayList(Listed) = .empty;
    try listUserProcesses(arena, &listed);
    for (listed.items) |process| {
        if (process.id.pid == self.pid) continue;
        if (!std.mem.eql(u8, process.name(), "fx")) continue;
        if (!olderThan(process.id, self)) continue;
        if (!try isRunOf(arena, process.id, own_root)) continue;
        try found.append(arena, process.id);
    }
    // The guard imports only shared basics (`scripts/check_boundaries.py` control-files), so it sorts with std.
    std.mem.sort(run_id.RunId, found.items, {}, struct {
        fn less(_: void, a: run_id.RunId, b: run_id.RunId) bool {
            return olderThan(a, b);
        }
    }.less);
    return found.items;
}

fn supported() bool {
    return builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin();
}

/// One process of this user, as the OS lists it.
const Listed = struct {
    id: run_id.RunId,
    name_buffer: [32]u8 = @splat(0),
    name_len: usize = 0,

    fn name(self: *const Listed) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    fn setName(self: *Listed, text: []const u8) void {
        const len = @min(text.len, self.name_buffer.len);
        @memcpy(self.name_buffer[0..len], text[0..len]);
        self.name_len = len;
    }
};

/// Whether the process `id` runs a guard on the profile at `own_root`. A process that ended meanwhile does not.
fn isRunOf(arena: std.mem.Allocator, id: run_id.RunId, own_root: []const u8) !bool {
    // A process that is exiting reads as no arguments and no environment, which would count as a run of every
    // profile; it is no run at all (`run_id.lives`).
    if (!run_id.lives(id)) return false;
    const command = (try readCommand(arena, id.pid)) orelse {
        // Gone, or fx cannot read it: a live one counts, so fx asks.
        return run_id.lives(id);
    };
    if (!startsGuard(if (command.args.len > 0) command.args[1..] else command.args)) return false;
    const root = profileOf(arena, command.env) orelse return true;
    const real = io_mod.realpathAlloc(arena, root) catch return std.mem.eql(u8, std.mem.trimEnd(u8, root, "/"), own_root);
    return std.mem.eql(u8, real, own_root);
}

/// The profile a process's environment names, or null when it names none fx can read: `FX_HOME` when it is an
/// absolute path, else `$HOME/.fx`, as `profile_paths` reads them at fx's start.
pub fn profileOf(arena: std.mem.Allocator, env: []const []const u8) ?[]const u8 {
    var home: ?[]const u8 = null;
    var fx_home: ?[]const u8 = null;
    for (env) |entry| {
        if (std.mem.startsWith(u8, entry, "FX_HOME=")) fx_home = entry["FX_HOME=".len..];
        if (std.mem.startsWith(u8, entry, "HOME=")) home = entry["HOME=".len..];
    }
    if (fx_home) |value| if (value.len > 0) {
        if (!std.Io.Dir.path.isAbsolute(value)) return null;
        return std.mem.trimEnd(u8, value, "/");
    };
    const dir = home orelse return null;
    if (dir.len == 0 or !std.Io.Dir.path.isAbsolute(dir)) return null;
    return std.Io.Dir.path.join(arena, &.{ dir, ".fx" }) catch null;
}

const Command = struct {
    args: []const []const u8,
    env: []const []const u8,
};

fn readCommand(arena: std.mem.Allocator, pid: std.posix.pid_t) !?Command {
    if (comptime builtin.target.os.tag == .linux) return readLinuxCommand(arena, pid);
    if (comptime builtin.target.os.tag.isDarwin()) return readDarwinCommand(arena, pid);
    return null;
}

fn splitNul(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, bytes, 0);
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        try out.append(arena, part);
    }
    return out.items;
}

// Linux: `/proc/<pid>/stat` for the name and start, `/proc/<pid>/status` for the owner, `cmdline` and `environ`.

fn listUserProcesses(arena: std.mem.Allocator, out: *std.ArrayList(Listed)) !void {
    if (comptime builtin.target.os.tag == .linux) return listLinux(arena, out);
    if (comptime builtin.target.os.tag.isDarwin()) return listDarwin(arena, out);
}

fn listLinux(arena: std.mem.Allocator, out: *std.ArrayList(Listed)) !void {
    const io = io_mod.getIo();
    var proc = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return error.ProcessListUnreadable;
    defer proc.close(io);
    const uid = std.c.getuid();
    var entries = proc.iterate();
    while (entries.next(io) catch return error.ProcessListUnreadable) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        if (pid <= 0) continue;
        var stat_buffer: [1024]u8 = undefined;
        const stat_path = try arena.print("/proc/{d}/stat", .{pid});
        const stat = std.Io.Dir.cwd().readFile(io, stat_path, &stat_buffer) catch continue;
        const open = std.mem.findScalar(u8, stat, '(') orelse continue;
        const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        if (close <= open) continue;
        const name = stat[open + 1 .. close];
        // Only fx's own name needs the owner read: the rest are skipped before it.
        if (!std.mem.eql(u8, name, "fx")) continue;
        const start = run_id.parseLinuxStat(stat) orelse continue;
        if (linuxOwner(arena, pid) != uid) continue;
        var listed: Listed = .{ .id = .{ .pid = pid, .start = start } };
        listed.setName(name);
        try out.append(arena, listed);
    }
}

/// The real uid on the `Uid:` line of `/proc/<pid>/status`, or null when fx cannot read it.
fn linuxOwner(arena: std.mem.Allocator, pid: std.posix.pid_t) ?std.c.uid_t {
    var buffer: [4096]u8 = undefined;
    const path = arena.print("/proc/{d}/status", .{pid}) catch return null;
    const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), path, &buffer) catch return null;
    return parseStatusUid(text);
}

fn parseStatusUid(text: []const u8) ?std.c.uid_t {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Uid:")) continue;
        var fields = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
        const real = fields.next() orelse return null;
        return std.fmt.parseInt(std.c.uid_t, real, 10) catch null;
    }
    return null;
}

fn readLinuxCommand(arena: std.mem.Allocator, pid: std.posix.pid_t) !?Command {
    const args = (try readProcFile(arena, pid, "cmdline")) orelse return null;
    const env = (try readProcFile(arena, pid, "environ")) orelse return null;
    return .{ .args = try splitNul(arena, args), .env = try splitNul(arena, env) };
}

fn readProcFile(arena: std.mem.Allocator, pid: std.posix.pid_t, name: []const u8) !?[]const u8 {
    const path = try arena.print("/proc/{d}/{s}", .{ pid, name });
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch return null;
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(arena, &file, max_args_bytes) catch null;
}

// macOS: `proc_listpids` for this user's pids, `proc_pidinfo` for the name and start, `KERN_PROCARGS2` for the rest.

const Darwin = struct {
    const proc_uid_only: u32 = 4;
    const ctl_kern: c_int = 1;
    const kern_procargs2: c_int = 49;
    extern "c" fn proc_listpids(kind: u32, typeinfo: u32, buffer: ?*anyopaque, buffersize: c_int) c_int;
    extern "c" fn sysctl(name: [*]const c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*const anyopaque, newlen: usize) c_int;
};

fn listDarwin(arena: std.mem.Allocator, out: *std.ArrayList(Listed)) !void {
    if (comptime !builtin.target.os.tag.isDarwin()) return;
    const uid: u32 = @intCast(std.c.getuid());
    const reported = Darwin.proc_listpids(Darwin.proc_uid_only, uid, null, 0);
    if (reported <= 0) return error.ProcessListUnreadable;
    // Room for processes that start while the list is read.
    const pids = try arena.alloc(c_int, @as(usize, @intCast(reported)) / @sizeOf(c_int) + 256);
    const filled = Darwin.proc_listpids(Darwin.proc_uid_only, uid, pids.ptr, @intCast(pids.len * @sizeOf(c_int)));
    if (filled <= 0) return error.ProcessListUnreadable;
    const count = @min(@as(usize, @intCast(filled)) / @sizeOf(c_int), pids.len);
    for (pids[0..count]) |pid| {
        if (pid <= 0) continue;
        var info: darwin_pidinfo.BsdInfo = undefined;
        const read = darwin_pidinfo.read(darwin_pidinfo.Libc, pid, darwin_pidinfo.bsd_info_flavor, 0, std.mem.asBytes(&info));
        if (read.len != @sizeOf(darwin_pidinfo.BsdInfo)) continue;
        if (info.pbi_uid != uid) continue;
        const name = std.mem.sliceTo(&info.pbi_comm, 0);
        if (!std.mem.eql(u8, name, "fx")) continue;
        var listed: Listed = .{ .id = .{ .pid = pid, .start = info.pbi_start_tvsec * std.time.us_per_s + info.pbi_start_tvusec } };
        listed.setName(name);
        try out.append(arena, listed);
    }
}

fn readDarwinCommand(arena: std.mem.Allocator, pid: std.posix.pid_t) !?Command {
    if (comptime !builtin.target.os.tag.isDarwin()) return null;
    const mib = [_]c_int{ Darwin.ctl_kern, Darwin.kern_procargs2, pid };
    var size: usize = 0;
    if (Darwin.sysctl(&mib, mib.len, null, &size, null, 0) != 0) return null;
    if (size == 0 or size > max_args_bytes) return null;
    const buffer = try arena.alloc(u8, size);
    if (Darwin.sysctl(&mib, mib.len, buffer.ptr, &size, null, 0) != 0) return null;
    return parseProcArgs(arena, buffer[0..size]);
}

/// `KERN_PROCARGS2`: the argument count, the program's path, padding, the arguments, then the environment.
fn parseProcArgs(arena: std.mem.Allocator, bytes: []const u8) !?Command {
    if (bytes.len < @sizeOf(c_int)) return null;
    const argc: usize = @intCast(@max(0, std.mem.readInt(c_int, bytes[0..@sizeOf(c_int)], builtin.target.cpu.arch.endian())));
    var at: usize = @sizeOf(c_int);
    // The program's path, then NUL bytes up to the first argument.
    while (at < bytes.len and bytes[at] != 0) at += 1;
    while (at < bytes.len and bytes[at] == 0) at += 1;
    var args: std.ArrayList([]const u8) = .empty;
    var env: std.ArrayList([]const u8) = .empty;
    while (at < bytes.len) {
        const end = std.mem.findScalarPos(u8, bytes, at, 0) orelse bytes.len;
        const part = bytes[at..end];
        at = end + 1;
        if (args.items.len < argc) {
            try args.append(arena, part);
            continue;
        }
        if (part.len == 0) break;
        try env.append(arena, part);
    }
    if (args.items.len < argc) return null;
    return .{ .args = args.items, .env = env.items };
}

test "the TUI, fx ask, fx acp and any command fx does not list start a guard; settings commands and helpers do not" {
    try std.testing.expect(startsGuard(&.{}));
    try std.testing.expect(startsGuard(&.{ "ask", "--json", "hi" }));
    try std.testing.expect(startsGuard(&.{"acp"}));
    try std.testing.expect(startsGuard(&.{ "--resume", "abc" }));
    try std.testing.expect(startsGuard(&.{ "--fast", "config", "get" }));
    try std.testing.expect(startsGuard(&.{"a-command-added-later"}));
    try std.testing.expect(!startsGuard(&.{ "config", "set", "theme", "light" }));
    try std.testing.expect(!startsGuard(&.{ "mcp", "call", "x" }));
    try std.testing.expect(!startsGuard(&.{ "--fx-internal-mcp-owner", "/Users/example/.fx" }));
    // A shell command's supervisor lives on after a killed run while its command runs: it is no run to ask.
    try std.testing.expect(!startsGuard(&.{ "__fx_foreground_session__", "control", "/bin/sh", "-c", "sleep 3" }));
    try std.testing.expect(!startsGuard(&.{"__fx_runner__"}));
}

test "older is by start time, then pid" {
    try std.testing.expect(olderThan(.{ .pid = 9, .start = 1 }, .{ .pid = 2, .start = 2 }));
    try std.testing.expect(olderThan(.{ .pid = 2, .start = 5 }, .{ .pid = 9, .start = 5 }));
    try std.testing.expect(!olderThan(.{ .pid = 9, .start = 5 }, .{ .pid = 9, .start = 5 }));
}

test "a process's profile is FX_HOME when it is absolute, else HOME/.fx, else unknown" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/Users/example/.fx", profileOf(arena, &.{ "PATH=/bin", "HOME=/Users/example" }).?);
    try std.testing.expectEqualStrings("/tmp/fx-profile", profileOf(arena, &.{ "HOME=/Users/example", "FX_HOME=/tmp/fx-profile/" }).?);
    try std.testing.expectEqualStrings("/Users/example/.fx", profileOf(arena, &.{ "FX_HOME=", "HOME=/Users/example" }).?);
    try std.testing.expect(profileOf(arena, &.{"FX_HOME=relative"}) == null);
    try std.testing.expect(profileOf(arena, &.{"PATH=/bin"}) == null);
}

test "macOS process arguments read past the program path and its padding, then the environment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    var count: [@sizeOf(c_int)]u8 = undefined;
    std.mem.writeInt(c_int, &count, 2, builtin.target.cpu.arch.endian());
    try bytes.appendSlice(arena, &count);
    try bytes.appendSlice(arena, "/usr/local/bin/fx\x00\x00\x00\x00fx\x00ask\x00HOME=/Users/example\x00FX_SOUND=0\x00\x00\x00");
    const command = (try parseProcArgs(arena, bytes.items)).?;
    try std.testing.expectEqual(@as(usize, 2), command.args.len);
    try std.testing.expectEqualStrings("ask", command.args[1]);
    try std.testing.expectEqual(@as(usize, 2), command.env.len);
    try std.testing.expectEqualStrings("HOME=/Users/example", command.env[0]);
}

test "the owner on a Linux status file is its real uid" {
    try std.testing.expectEqual(@as(?std.c.uid_t, 1001), parseStatusUid("Name:\tfx\nUid:\t1001\t1001\t1001\t1001\nGid:\t5\n"));
    try std.testing.expect(parseStatusUid("Name:\tfx\n") == null);
}

test "this process reads its own command line and environment" {
    if (comptime !supported()) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = (try readCommand(arena, std.c.getpid())).?;
    try std.testing.expect(command.args.len >= 1);
    var listed: std.ArrayList(Listed) = .empty;
    // The test binary is not named fx, so it is not listed; the list itself must read.
    try listUserProcesses(arena, &listed);
    for (listed.items) |process| try std.testing.expectEqualStrings("fx", process.name());
    debug_trace.logf("control_files", "test listed {d} fx processes", .{listed.items.len});
}
