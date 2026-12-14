const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const builtin = @import("builtin");
const host = @import("../../core/hosts/host.zig");
const io_mod = @import("../../core/shared/io.zig");
const darwin_pidinfo = @import("../../core/execution/darwin_pidinfo.zig");
const process_identity = @import("../../core/execution/process_identity.zig");
const process_provider = @import("../../core/execution/process_provider.zig");
const process_tree = @import("../../core/execution/process_tree.zig");

const Allocator = std.mem.Allocator;

pub const provider = process_provider.Provider{
    .capture_token_fn = captureToken,
    .match_token_fn = matchToken,
    .signal_process_fn = signalProcess,
};

fn captureToken(
    _: ?*anyopaque,
    alloc: Allocator,
    pid_text: []const u8,
) process_provider.ProviderError!process_identity.ProcessInstanceToken {
    const pid = std.fmt.parseInt(std.posix.pid_t, pid_text, 10) catch
        return error.InvalidPid;
    return switch (builtin.target.os.tag) {
        .linux => captureLinuxToken(alloc, pid) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ProcessNotFound => error.ProcessNotFound,
            else => error.ProcessIdentityUnavailable,
        },
        .macos => macOSProviderToken(SystemMacOS, pid),
        else => error.ProcessIdentityUnsupported,
    };
}

fn matchToken(
    context: ?*anyopaque,
    alloc: Allocator,
    pid: []const u8,
    expected: process_identity.ProcessInstanceToken,
) process_identity.TokenMatch {
    return tokenMatch(captureToken(context, alloc, pid), expected);
}

/// Only a process that is gone is `.missing`. One that exists but cannot be
/// read is `.unavailable`: the terminal store takes over a record whose owner
/// is `.missing`, and leaves one whose owner is `.unavailable` alone.
fn tokenMatch(
    captured: process_provider.ProviderError!process_identity.ProcessInstanceToken,
    expected: process_identity.ProcessInstanceToken,
) process_identity.TokenMatch {
    const actual = captured catch |err| {
        return if (err == error.ProcessNotFound) .missing else .unavailable;
    };
    return if (actual.eql(expected)) .matched else .mismatched;
}

fn readLinuxProcStat(file: std.Io.File, buffer: []u8) !usize {
    if (builtin.target.os.tag != .linux) return error.ProcessIdentityUnsupported;
    while (true) {
        const rc = std.posix.system.read(file.handle, buffer.ptr, buffer.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const read_len: usize = @intCast(rc);
                if (read_len == 0) return error.ProcessNotFound;
                return read_len;
            },
            .INTR => continue,
            .SRCH => return error.ProcessNotFound,
            else => return error.ProcessIdentityUnavailable,
        }
    }
}

fn captureLinuxToken(
    alloc: Allocator,
    pid: std.posix.pid_t,
) !process_identity.ProcessInstanceToken {
    const zio = io_mod.getIo();
    var boot_id_file = std.Io.Dir.openFileAbsolute(
        zio,
        "/proc/sys/kernel/random/boot_id",
        .{},
    ) catch |err| switch (err) {
        error.FileNotFound => return error.ProcessIdentityUnavailable,
        else => return err,
    };
    defer boot_id_file.close(zio);
    var boot_id_text: [128]u8 = undefined;
    var boot_id_reader = boot_id_file.readerStreaming(zio, &.{});
    const boot_id_text_len = boot_id_reader.interface.readSliceShort(
        &boot_id_text,
    ) catch return boot_id_reader.err.?;

    var boot_id: [32]u8 = undefined;
    var boot_len: usize = 0;
    for (std.mem.trim(u8, boot_id_text[0..boot_id_text_len], " \r\n\t")) |byte| {
        if (byte == '-') continue;
        if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte) or
            boot_len == boot_id.len)
        {
            return error.ProcessIdentityUnavailable;
        }
        boot_id[boot_len] = byte;
        boot_len += 1;
    }
    if (boot_len != boot_id.len) return error.ProcessIdentityUnavailable;

    const stat_path = try fmt_rt.allocPrint(alloc, "/proc/{d}/stat", .{pid});
    defer alloc.free(stat_path);
    var stat_file = std.Io.Dir.openFileAbsolute(
        zio,
        stat_path,
        .{},
    ) catch |err| switch (err) {
        error.FileNotFound => return error.ProcessNotFound,
        else => return err,
    };
    defer stat_file.close(zio);
    var stat_text: [4096]u8 = undefined;
    const stat_text_len = try readLinuxProcStat(stat_file, &stat_text);
    const stat = stat_text[0..stat_text_len];
    const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse
        return error.ProcessIdentityUnavailable;
    var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
    var field_number: usize = 3;
    var start_ticks: ?[]const u8 = null;
    while (fields.next()) |field| : (field_number += 1) {
        if (field_number == 22) {
            start_ticks = field;
            break;
        }
    }
    const ticks = start_ticks orelse return error.ProcessIdentityUnavailable;
    _ = std.fmt.parseUnsigned(u64, ticks, 10) catch
        return error.ProcessIdentityUnavailable;
    var token_buf: [128]u8 = undefined;
    const text = try fmt_rt.bufPrint(
        &token_buf,
        "linux:{s}:{s}",
        .{ boot_id[0..], ticks },
    );
    return process_identity.ProcessInstanceToken.parse(text);
}

const SystemMacOS = struct {
    extern "c" fn sysctlbyname(
        name: [*:0]const u8,
        oldp: ?*anyopaque,
        oldlenp: *usize,
        newp: ?*const anyopaque,
        newlen: usize,
    ) c_int;

    fn bsdInfo(pid: std.posix.pid_t, info: *darwin_pidinfo.BsdInfo) darwin_pidinfo.Read {
        return darwin_pidinfo.read(
            darwin_pidinfo.Libc,
            pid,
            darwin_pidinfo.bsd_info_flavor,
            0,
            std.mem.asBytes(info),
        );
    }

    /// The text of `kern.bootsessionuuid` in `buffer`, or null when the read fails.
    fn bootSessionUuid(buffer: *[64]u8) ?[]const u8 {
        var len: usize = buffer.len;
        if (sysctlbyname("kern.bootsessionuuid", buffer, &len, null, 0) != 0) return null;
        return buffer[0..len];
    }
};

/// The provider's error for one macOS capture. Only a process that is gone is
/// `ProcessNotFound`.
fn macOSProviderToken(
    comptime Macos: type,
    pid: std.posix.pid_t,
) process_provider.ProviderError!process_identity.ProcessInstanceToken {
    return captureMacOSTokenWith(Macos, pid) catch |err| switch (err) {
        error.ProcessNotFound => error.ProcessNotFound,
        else => error.ProcessIdentityUnavailable,
    };
}

fn captureMacOSTokenWith(
    comptime Macos: type,
    pid: std.posix.pid_t,
) !process_identity.ProcessInstanceToken {
    var info: darwin_pidinfo.BsdInfo = undefined;
    const read = Macos.bsdInfo(pid, &info);
    // A zero or negative return says why in errno: ESRCH means the process is
    // gone. Anything else, such as EPERM for a process that a setuid program
    // such as `sudo` owns, means it exists and this user cannot read it. It
    // must not count as gone, because the terminal store ends a record whose
    // owner is.
    if (read.len <= 0) return switch (read.errno) {
        .SRCH => error.ProcessNotFound,
        else => error.ProcessIdentityUnavailable,
    };
    if (read.len != @sizeOf(darwin_pidinfo.BsdInfo)) return error.ProcessIdentityUnavailable;

    var uuid_buf: [64]u8 = undefined;
    const uuid_text = Macos.bootSessionUuid(&uuid_buf) orelse
        return error.ProcessIdentityUnavailable;
    var uuid: [32]u8 = undefined;
    var normalized_len: usize = 0;
    for (uuid_text) |byte| {
        if (byte == 0) break;
        if (byte == '-') continue;
        const lower = std.ascii.toLower(byte);
        if (!std.ascii.isHex(lower) or normalized_len == uuid.len) {
            return error.ProcessIdentityUnavailable;
        }
        uuid[normalized_len] = lower;
        normalized_len += 1;
    }
    if (normalized_len != uuid.len) return error.ProcessIdentityUnavailable;
    var token_buf: [128]u8 = undefined;
    const text = try fmt_rt.bufPrint(
        &token_buf,
        "macos:{s}:{d}:{d}",
        .{ uuid[0..], info.pbi_start_tvsec, info.pbi_start_tvusec },
    );
    return process_identity.ProcessInstanceToken.parse(text);
}

fn signalProcess(
    context: ?*anyopaque,
    alloc: Allocator,
    pid_text: []const u8,
    expected: process_identity.ProcessInstanceToken,
) process_provider.ProviderError!void {
    switch (matchToken(context, alloc, pid_text, expected)) {
        .matched => {},
        .missing, .mismatched => return error.ProcessIdentityMismatch,
        .unavailable => return error.ProcessIdentityIndeterminate,
    }
    if (!host.current().process_control) return error.Unsupported;
    const pid = std.fmt.parseInt(std.posix.pid_t, pid_text, 10) catch
        return error.InvalidPid;
    var tracker = try process_tree.Tracker.init(alloc);
    defer tracker.deinit();
    return terminateTracked(&tracker, pid);
}

/// Ends the tree under `pid`: SIGTERM, then SIGKILL for what outlives a short
/// wait. A tree that no signal reached is gone only when the scan and the
/// delivery were complete. A process that cannot be read, or whose signal is
/// refused, as a root-owned one is for a user without the capability, still
/// lives: the caller must not finish a close because of it. The tracker never
/// tracks a process the scan could not read, so the SIGKILL never reaches one.
/// `tracker` is a `process_tree.Tracker`, or a scripted one in tests.
fn terminateTracked(
    tracker: anytype,
    pid: std.posix.pid_t,
) process_provider.ProviderError!void {
    tracker.refresh(pid) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ProcessNotFound => return error.ProcessNotFound,
        else => return error.ProcessIdentityUnavailable,
    };
    const delivery = tracker.signalAllChecked(std.posix.SIG.TERM);
    if (delivery.delivered == 0) {
        return if (tracker.scan_incomplete or delivery.incomplete)
            error.ProcessIdentityIndeterminate
        else
            error.ProcessNotFound;
    }
    const started_ms = io_mod.milliTimestamp();
    while (tracker.anyAlive() and io_mod.milliTimestamp() - started_ms < 250) {
        io_mod.sleep(25 * std.time.ns_per_ms);
    }
    if (tracker.anyAlive()) _ = tracker.signalAll(std.posix.SIG.KILL);
}

test "native process provider delegates tree signaling to the neutral tracker" {
    try std.testing.expect(provider.context == null);
    try std.testing.expect(provider.capture_token_fn == captureToken);
    try std.testing.expect(provider.match_token_fn == matchToken);
    try std.testing.expect(provider.signal_process_fn == signalProcess);
}

const ScriptedRead = union(enum) {
    filled,
    short,
    failed: std.c.E,
    negative: std.c.E,
};

/// A `proc_pidinfo` and a boot session read that answer as the test scripted
/// them, so the zero-return cases run on every platform.
const ScriptedMacOS = struct {
    var bsd: ScriptedRead = .filled;
    var boot_session: ?[]const u8 = "00112233-4455-6677-8899-AABBCCDDEEFF";

    fn reset() void {
        bsd = .filled;
        boot_session = "00112233-4455-6677-8899-AABBCCDDEEFF";
    }

    fn bsdInfo(_: std.posix.pid_t, info: *darwin_pidinfo.BsdInfo) darwin_pidinfo.Read {
        info.* = std.mem.zeroes(darwin_pidinfo.BsdInfo);
        info.pbi_start_tvsec = 100;
        info.pbi_start_tvusec = 7;
        return switch (bsd) {
            .filled => .{ .len = @sizeOf(darwin_pidinfo.BsdInfo), .errno = .SUCCESS },
            .short => .{ .len = @sizeOf(darwin_pidinfo.BsdInfo) - 1, .errno = .SUCCESS },
            .failed => |errno| .{ .len = 0, .errno = errno },
            .negative => |errno| .{ .len = -1, .errno = errno },
        };
    }

    fn bootSessionUuid(buffer: *[64]u8) ?[]const u8 {
        const text = boot_session orelse return null;
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }
};

const scripted_token = "macos:00112233445566778899aabbccddeeff:100:7";

test "a macOS capture of a process that cannot be read says so, not that it is gone" {
    ScriptedMacOS.reset();
    ScriptedMacOS.bsd = .{ .failed = .PERM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSTokenWith(ScriptedMacOS, 7),
    );
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(ScriptedMacOS, 7),
    );

    ScriptedMacOS.bsd = .{ .failed = .NOMEM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(ScriptedMacOS, 7),
    );

    ScriptedMacOS.bsd = .short;
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(ScriptedMacOS, 7),
    );
}

test "FXC-2431: a macOS capture with a negative read length reads its errno" {
    ScriptedMacOS.reset();
    ScriptedMacOS.bsd = .{ .negative = .SRCH };
    try std.testing.expectError(
        error.ProcessNotFound,
        captureMacOSTokenWith(ScriptedMacOS, 7),
    );

    ScriptedMacOS.bsd = .{ .negative = .PERM };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSTokenWith(ScriptedMacOS, 7),
    );

    ScriptedMacOS.bsd = .{ .negative = .SUCCESS };
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSTokenWith(ScriptedMacOS, 7),
    );
}

test "a macOS capture of a process that is gone says so" {
    ScriptedMacOS.reset();
    ScriptedMacOS.bsd = .{ .failed = .SRCH };
    try std.testing.expectError(
        error.ProcessNotFound,
        captureMacOSTokenWith(ScriptedMacOS, 7),
    );
    try std.testing.expectError(
        error.ProcessNotFound,
        macOSProviderToken(ScriptedMacOS, 7),
    );
}

test "a macOS capture that reads the process gives its token, and fails when the boot session cannot be read" {
    ScriptedMacOS.reset();
    const token = try macOSProviderToken(ScriptedMacOS, 7);
    try std.testing.expectEqualStrings(scripted_token, token.view());

    ScriptedMacOS.boot_session = null;
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(ScriptedMacOS, 7),
    );
    ScriptedMacOS.boot_session = "not-a-boot-session";
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(ScriptedMacOS, 7),
    );
}

test "a macOS process that cannot be read matches as unavailable, and one that is gone as missing" {
    const expected = try process_identity.ProcessInstanceToken.parse(scripted_token);

    ScriptedMacOS.reset();
    ScriptedMacOS.bsd = .{ .failed = .PERM };
    try std.testing.expectEqual(
        process_identity.TokenMatch.unavailable,
        tokenMatch(macOSProviderToken(ScriptedMacOS, 7), expected),
    );

    ScriptedMacOS.bsd = .{ .failed = .SRCH };
    try std.testing.expectEqual(
        process_identity.TokenMatch.missing,
        tokenMatch(macOSProviderToken(ScriptedMacOS, 7), expected),
    );

    ScriptedMacOS.reset();
    try std.testing.expectEqual(
        process_identity.TokenMatch.matched,
        tokenMatch(macOSProviderToken(ScriptedMacOS, 7), expected),
    );

    const other = try process_identity.ProcessInstanceToken.parse(
        "macos:00112233445566778899aabbccddeeff:100:8",
    );
    try std.testing.expectEqual(
        process_identity.TokenMatch.mismatched,
        tokenMatch(macOSProviderToken(ScriptedMacOS, 7), other),
    );
}

test "macOS reports pid 1 as unreadable to a normal user, never as gone" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    // pid 1 always exists. A macOS that lets this user read it has no denial
    // to show.
    _ = captureToken(null, std.testing.allocator, "1") catch |err| {
        try std.testing.expect(err == error.ProcessIdentityUnavailable);
        const expected = try process_identity.ProcessInstanceToken.parse(scripted_token);
        try std.testing.expectEqual(
            process_identity.TokenMatch.unavailable,
            matchToken(null, std.testing.allocator, "1", expected),
        );
        return;
    };
    return error.SkipZigTest;
}

/// A tracker that answers as the test scripted it, so `terminateTracked` runs
/// without a process that fx may not read or signal.
const ScriptedTracker = struct {
    scan_incomplete: bool = false,
    refresh_error: ?anyerror = null,
    delivered: usize = 0,
    delivery_incomplete: bool = false,
    alive: bool = false,
    term_signals: usize = 0,
    kill_signals: usize = 0,

    fn refresh(self: *ScriptedTracker, _: std.posix.pid_t) !void {
        if (self.refresh_error) |err| return err;
    }

    fn signalAllChecked(
        self: *ScriptedTracker,
        signal: std.posix.SIG,
    ) process_tree.DeliverySummary {
        if (signal == std.posix.SIG.KILL) {
            self.kill_signals += 1;
        } else {
            self.term_signals += 1;
        }
        return .{ .delivered = self.delivered, .incomplete = self.delivery_incomplete };
    }

    fn signalAll(self: *ScriptedTracker, signal: std.posix.SIG) usize {
        return self.signalAllChecked(signal).delivered;
    }

    fn anyAlive(self: *ScriptedTracker) bool {
        return self.alive;
    }
};

test "a signal that reaches no process and met a scan that skipped one is indeterminate, not gone" {
    var tracker: ScriptedTracker = .{ .scan_incomplete = true };
    try std.testing.expectError(
        error.ProcessIdentityIndeterminate,
        terminateTracked(&tracker, 7),
    );
    try std.testing.expectEqual(@as(usize, 1), tracker.term_signals);
    try std.testing.expectEqual(@as(usize, 0), tracker.kill_signals);
}

test "a signal that reaches no process because the delivery was refused is indeterminate, not gone" {
    // EPERM on the capture or on the kill, as for a root-owned process.
    var tracker: ScriptedTracker = .{ .delivery_incomplete = true };
    try std.testing.expectError(
        error.ProcessIdentityIndeterminate,
        terminateTracked(&tracker, 7),
    );
    try std.testing.expectEqual(@as(usize, 1), tracker.term_signals);
    try std.testing.expectEqual(@as(usize, 0), tracker.kill_signals);

    var both: ScriptedTracker = .{ .scan_incomplete = true, .delivery_incomplete = true };
    try std.testing.expectError(
        error.ProcessIdentityIndeterminate,
        terminateTracked(&both, 7),
    );
    try std.testing.expectEqual(@as(usize, 0), both.kill_signals);
}

test "a signal that reaches no process, with nothing unreadable or refused, says it is gone" {
    var tracker: ScriptedTracker = .{};
    try std.testing.expectError(
        error.ProcessNotFound,
        terminateTracked(&tracker, 7),
    );
    try std.testing.expectEqual(@as(usize, 1), tracker.term_signals);
    try std.testing.expectEqual(@as(usize, 0), tracker.kill_signals);
}

test "a signal that reaches the process returns, and sends no kill once it has ended" {
    var tracker: ScriptedTracker = .{ .delivered = 1 };
    try terminateTracked(&tracker, 7);
    try std.testing.expectEqual(@as(usize, 1), tracker.term_signals);
    try std.testing.expectEqual(@as(usize, 0), tracker.kill_signals);
}

test "a tracker that cannot refresh says gone for a missing process and unavailable for the rest" {
    const cases = [_]struct {
        refresh_error: anyerror,
        expected: process_provider.ProviderError,
    }{
        .{ .refresh_error = error.ProcessNotFound, .expected = error.ProcessNotFound },
        .{ .refresh_error = error.OutOfMemory, .expected = error.OutOfMemory },
        .{ .refresh_error = error.PermissionDenied, .expected = error.ProcessIdentityUnavailable },
        .{ .refresh_error = error.ProcessIdentityUnavailable, .expected = error.ProcessIdentityUnavailable },
    };
    for (cases) |case| {
        var tracker: ScriptedTracker = .{ .refresh_error = case.refresh_error };
        try std.testing.expectError(case.expected, terminateTracked(&tracker, 7));
        try std.testing.expectEqual(@as(usize, 0), tracker.term_signals);
        try std.testing.expectEqual(@as(usize, 0), tracker.kill_signals);
    }
}

test "signalling a process this user owns ends it" {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    var pid_buffer: [24]u8 = undefined;
    const pid_text = try std.mem.print(&pid_buffer, "{d}", .{child.id.?});
    const token = try captureToken(null, alloc, pid_text);
    try signalProcess(null, alloc, pid_text, token);
    const term = try child.wait(io);
    try std.testing.expect(term == .signal);
}

/// A libc read that fails with no errno of its own, so the errno it reports is
/// whatever an earlier call left behind, unless the shared reader clears it.
const StaleErrnoRaw = struct {
    var errno: c_int = 0;

    pub fn call(_: std.posix.pid_t, _: c_int, _: u64, _: []u8) c_int {
        return 0;
    }

    pub fn clearErrno() void {
        errno = 0;
    }

    pub fn readErrno() c_int {
        return errno;
    }
};

const StaleErrnoMacOS = struct {
    fn bsdInfo(pid: std.posix.pid_t, info: *darwin_pidinfo.BsdInfo) darwin_pidinfo.Read {
        return darwin_pidinfo.read(
            StaleErrnoRaw,
            pid,
            darwin_pidinfo.bsd_info_flavor,
            0,
            std.mem.asBytes(info),
        );
    }

    fn bootSessionUuid(_: *[64]u8) ?[]const u8 {
        return null;
    }
};

test "a macOS capture whose read fails with an errno left by an earlier call says unavailable, not gone" {
    StaleErrnoRaw.errno = @backingInt(std.c.E.SRCH);
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        captureMacOSTokenWith(StaleErrnoMacOS, 7),
    );
    try std.testing.expectError(
        error.ProcessIdentityUnavailable,
        macOSProviderToken(StaleErrnoMacOS, 7),
    );
}
