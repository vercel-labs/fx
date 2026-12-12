//! FX_RECORD tape writer and replay reader.

const std = @import("std");
const builtin = @import("builtin");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const magic = "FXTP\x01";

pub const Kind = enum(u8) {
    stdout = 1,
    stdin = 2,
    resize = 3,
    sigint = 4,
    marker = 5,
    _,
};

const State = struct {
    enabled: bool = false,
    failed: bool = false,
    record_stdin: bool = false,
    show_inline_notice: bool = false,
    file: ?std.Io.File = null,
    path: ?[]u8 = null,
    path_alloc: ?Allocator = null,
    last_ms: i64 = 0,
};

var state_mutex: std.Io.Mutex = .init;
var state: State = .{};

const StartupDestination = union(enum) {
    inactive,
    automatic,
    explicit: []const u8,
};

const StartupPolicyInput = struct {
    debug_record: ?[]const u8 = null,
    configured_path: ?[]const u8 = null,
    record_input: ?[]const u8 = null,
    silent_banner: ?[]const u8 = null,
};

const StartupPolicy = struct {
    destination: StartupDestination,
    record_stdin: bool,
    strict_start: bool,
    show_inline_notice: bool,
};

fn debug_env_truthy(raw: ?[]const u8) bool {
    const value = raw orelse return false;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn record_input_enabled(raw: ?[]const u8) bool {
    const value = raw orelse return false;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn resolve_startup_policy(input: StartupPolicyInput) StartupPolicy {
    const configured_path = if (input.configured_path) |path|
        std.mem.trim(u8, path, " \t\r\n")
    else
        "";
    const debug_record = debug_env_truthy(input.debug_record);
    const destination: StartupDestination = if (configured_path.len > 0)
        .{ .explicit = configured_path }
    else if (debug_record)
        .automatic
    else
        .inactive;
    const active = switch (destination) {
        .inactive => false,
        .automatic, .explicit => true,
    };
    return .{
        .destination = destination,
        .record_stdin = active and record_input_enabled(input.record_input),
        .strict_start = debug_record,
        .show_inline_notice = active and !debug_env_truthy(input.silent_banner),
    };
}

fn nowMs() i64 {
    if (comptime builtin.is_test) {
        if (test_clock_ms) |clock| {
            clock.* += test_clock_step_ms;
            return clock.*;
        }
    }
    return io_mod.milliTimestamp();
}

/// A clock for tests that moves `test_clock_step_ms` on every read, so a
/// test sees which reads a tape's times come from.
var test_clock_ms: if (builtin.is_test) ?*i64 else void = if (builtin.is_test) null else {};
const test_clock_step_ms = 10;

pub const CaptureStatus = union(enum) {
    inactive,
    active: struct {
        path: []u8,
        show_inline_notice: bool,
    },
    failed,

    pub fn deinit(self: *CaptureStatus, alloc: Allocator) void {
        switch (self.*) {
            .active => |active| alloc.free(active.path),
            .inactive, .failed => {},
        }
        self.* = undefined;
    }
};

/// How a recording that could not start is reported. A storage fault the
/// person can act on keeps its own name, so the startup message can say why;
/// any other failure is `RecordingStartFailed`. `app_entry_runtime.zig` words
/// each one.
pub const StartFailure = error{
    RecordingStartFailed,
    RecordingDiskFull,
    RecordingFileTooBig,
    RecordingAccessDenied,
    RecordingReadOnly,
    RecordingPathUnsafe,
};

pub fn startFailure(err: anyerror) StartFailure {
    return switch (err) {
        error.NoSpaceLeft => error.RecordingDiskFull,
        error.FileTooBig => error.RecordingFileTooBig,
        // EACCES, and EPERM: an immutable file, or a folder macOS keeps from
        // the terminal's privacy settings.
        error.AccessDenied, error.PermissionDenied => error.RecordingAccessDenied,
        error.ReadOnlyFileSystem => error.RecordingReadOnly,
        // The path is a FIFO, a device, a folder, or a link that is not a regular file.
        error.DurablePathUnsafe => error.RecordingPathUnsafe,
        else => error.RecordingStartFailed,
    };
}

pub fn configureFromEnv(
    alloc: Allocator,
    initial_cols: u16,
    initial_rows: u16,
    fx_version: []const u8,
) !void {
    const policy = resolve_startup_policy(.{
        .debug_record = io_mod.getenv("FX_DEBUG_RECORD"),
        .configured_path = io_mod.getenv("FX_RECORD"),
        .record_input = io_mod.getenv("FX_RECORD_INPUT"),
        .silent_banner = io_mod.getenv("FX_DEBUG_RECORD_SILENT_BANNER"),
    });
    switch (policy.destination) {
        .inactive => return,
        .automatic => try configureAutomatic(
            alloc,
            initial_cols,
            initial_rows,
            fx_version,
            policy.show_inline_notice,
        ),
        .explicit => |path| configureWithOptions(
            alloc,
            path,
            initial_cols,
            initial_rows,
            fx_version,
            false,
            false,
            policy.show_inline_notice,
        ) catch |err| {
            if (policy.strict_start) return err;
            return;
        },
    }

    if (policy.record_stdin) {
        const zio = io_mod.getIo();
        state_mutex.lockUncancelable(zio);
        defer state_mutex.unlock(zio);
        state.record_stdin = true;
    }
}

pub fn configure(
    alloc: Allocator,
    path: []const u8,
    initial_cols: u16,
    initial_rows: u16,
    fx_version: []const u8,
) !void {
    try configureWithOptions(alloc, path, initial_cols, initial_rows, fx_version, false, false, true);
}

fn configureAutomatic(
    alloc: Allocator,
    initial_cols: u16,
    initial_rows: u16,
    fx_version: []const u8,
    show_inline_notice: bool,
) !void {
    const home = if (io_mod.homeDir()) |value| blk: {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    const root = if (home) |value|
        try profile_paths.recordingsDir(alloc, value)
    else
        try std.Io.Dir.path.join(alloc, &.{ io_mod.getenv("TMPDIR") orelse "/tmp", "fx-recordings" });
    defer alloc.free(root);
    try io_mod.makeDirRecursive(root);

    var attempts: u8 = 0;
    while (attempts < 8) : (attempts += 1) {
        var random_bytes: [6]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const path = try fmt_rt.allocPrint(alloc, "{s}/fx-record-{d}-{s}.fxtape", .{ root, nowMs(), random_hex });
        defer alloc.free(path);

        configureWithOptions(alloc, path, initial_cols, initial_rows, fx_version, true, true, show_inline_notice) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return;
    }
    return error.PathAlreadyExists;
}

fn configureWithOptions(
    alloc: Allocator,
    path: []const u8,
    initial_cols: u16,
    initial_rows: u16,
    fx_version: []const u8,
    exclusive: bool,
    private: bool,
    show_inline_notice: bool,
) !void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.enabled) return;

    try ensureParentDir(path);

    const file = try openTape(path, exclusive, private);
    errdefer file.close(zio);

    const owned_path = try alloc.dupe(u8, path);
    errdefer alloc.free(owned_path);

    // The header's start time is the time every frame's delta counts from,
    // so a reader that adds the deltas to it gets each frame's real time.
    const now = nowMs();
    const header = buildHeader(initial_cols, initial_rows, fx_version, now);
    try file.writeStreamingAll(zio, &header.fixed);
    if (header.version_tail.len > 0) {
        try file.writeStreamingAll(zio, header.version_tail);
    }

    state = .{
        .enabled = true,
        .show_inline_notice = show_inline_notice,
        .file = file,
        .path = owned_path,
        .path_alloc = alloc,
        .last_ms = now,
    };
}

fn openTape(path: []const u8, exclusive: bool, private: bool) !std.Io.File {
    const zio = io_mod.getIo();
    if (!exclusive) {
        // The append open never waits on a FIFO and refuses anything that is not a
        // regular file. The tape then starts empty, as a truncating create would.
        var file = try io_mod.openRegularFileForAppendAbsolute(path, .follow);
        errdefer file.close(zio);
        try file.setLength(zio, 0);
        return file;
    }
    // Exclusive: O_CREAT|O_EXCL refuses an existing path, a FIFO included, without opening it.
    if (std.Io.Dir.path.isAbsolute(path)) {
        if (private) {
            return std.Io.Dir.createFileAbsolute(zio, path, .{
                .truncate = !exclusive,
                .exclusive = exclusive,
                .permissions = .fromMode(0o600),
            });
        }
        return std.Io.Dir.createFileAbsolute(zio, path, .{ .truncate = !exclusive, .exclusive = exclusive });
    }
    if (private) {
        return std.Io.Dir.cwd().createFile(zio, path, .{
            .truncate = !exclusive,
            .exclusive = exclusive,
            .permissions = .fromMode(0o600),
        });
    }
    return std.Io.Dir.cwd().createFile(zio, path, .{ .truncate = !exclusive, .exclusive = exclusive });
}

const Header = struct {
    fixed: [header_len]u8,
    version_tail: []const u8,
};

fn buildHeader(initial_cols: u16, initial_rows: u16, fx_version: []const u8, start_ms: i64) Header {
    var header: Header = .{
        .fixed = undefined,
        .version_tail = fx_version,
    };
    @memcpy(header.fixed[0..magic.len], magic);
    var idx: usize = magic.len;
    std.mem.writeInt(u16, header.fixed[idx..][0..2], initial_cols, .little);
    idx += 2;
    std.mem.writeInt(u16, header.fixed[idx..][0..2], initial_rows, .little);
    idx += 2;
    std.mem.writeInt(i64, header.fixed[idx..][0..8], start_ms, .little);
    idx += 8;
    header.fixed[idx] = @intCast(@min(fx_version.len, @as(usize, 255)));
    return header;
}

fn writeFrame(kind: Kind, payload: []const u8) void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    writeFrameLocked(zio, kind, payload);
}

fn writeFrameLocked(zio: std.Io, kind: Kind, payload: []const u8) void {
    if (!state.enabled) return;
    const file = state.file orelse {
        stopCaptureLocked(zio, true);
        return;
    };

    const now = nowMs();
    const delta: i32 = @intCast(std.math.clamp(now - state.last_ms, 0, std.math.maxInt(i32)));
    state.last_ms = now;

    var header: [9]u8 = undefined;
    std.mem.writeInt(i32, header[0..4], delta, .little);
    header[4] = @backingInt(kind);
    const len: u32 = @intCast(@min(payload.len, std.math.maxInt(u32)));
    std.mem.writeInt(u32, header[5..9], len, .little);

    file.writeStreamingAll(zio, &header) catch {
        stopCaptureLocked(zio, true);
        return;
    };
    if (len > 0) {
        file.writeStreamingAll(zio, payload[0..len]) catch {
            stopCaptureLocked(zio, true);
            return;
        };
    }
}

pub fn recordStdout(bytes: []const u8) void {
    if (bytes.len == 0) return;
    writeFrame(.stdout, bytes);
}

pub fn recordStdin(bytes: []const u8) void {
    if (bytes.len == 0) return;

    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (!state.record_stdin) return;
    writeFrameLocked(zio, .stdin, bytes);
}

pub fn recordResize(cols: u16, rows: u16) void {
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], cols, .little);
    std.mem.writeInt(u16, payload[2..4], rows, .little);
    writeFrame(.resize, &payload);
}

pub fn recordSigint() void {
    writeFrame(.sigint, "");
}

pub fn recordMarker(label: []const u8) void {
    writeFrame(.marker, label);
}

pub fn shutdown() void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    stopCaptureLocked(zio, false);
}

pub fn captureStatus(alloc: Allocator) !CaptureStatus {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.enabled and state.path != null) {
        return .{ .active = .{
            .path = try alloc.dupe(u8, state.path.?),
            .show_inline_notice = state.show_inline_notice,
        } };
    }
    return if (state.failed) .failed else .inactive;
}

fn stopCaptureLocked(zio: std.Io, failed: bool) void {
    if (failed) debug_trace.logf("record", "capture stopped after a frame write failure", .{});
    if (state.file) |*file| file.close(zio);
    if (state.path) |path| state.path_alloc.?.free(path);
    state = .{ .failed = failed };
}

fn ensureParentDir(path: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path) orelse return;
    if (parent.len == 0) return;
    try io_mod.makeDirRecursive(parent);
}

pub const ReplayHeader = struct {
    cols: u16,
    rows: u16,
    epoch_ms: i64,
    version: []const u8,
};

pub const ReplayFrame = struct {
    delta_ms: i32,
    kind: Kind,
    payload: []const u8,
};

pub const Parser = struct {
    bytes: []const u8,
    pos: usize = 0,
    header: ReplayHeader,

    pub fn init(bytes: []const u8) !Parser {
        if (bytes.len < header_len) return error.TapeTooShort;
        if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.BadTapeMagic;

        var idx: usize = magic.len;
        const cols = std.mem.readInt(u16, bytes[idx..][0..2], .little);
        idx += 2;
        const rows = std.mem.readInt(u16, bytes[idx..][0..2], .little);
        idx += 2;
        const epoch_ms = std.mem.readInt(i64, bytes[idx..][0..8], .little);
        idx += 8;
        const version_len = bytes[idx];
        idx += 1;
        if (idx + version_len > bytes.len) return error.TruncatedVersion;
        const version = bytes[idx .. idx + version_len];
        idx += version_len;

        return .{
            .bytes = bytes,
            .pos = idx,
            .header = .{
                .cols = cols,
                .rows = rows,
                .epoch_ms = epoch_ms,
                .version = version,
            },
        };
    }

    pub fn next(self: *Parser) !?ReplayFrame {
        if (self.pos >= self.bytes.len) return null;
        if (self.pos + 9 > self.bytes.len) return error.TruncatedFrameHeader;

        const delta_ms = std.mem.readInt(i32, self.bytes[self.pos..][0..4], .little);
        const kind_raw = self.bytes[self.pos + 4];
        const payload_len = std.mem.readInt(u32, self.bytes[self.pos + 5 ..][0..4], .little);
        const start = self.pos + 9;
        // On a 32-bit target, a length near 4 GiB passes the end of `usize`.
        const end = std.math.add(usize, start, payload_len) catch return error.TruncatedFramePayload;
        if (end > self.bytes.len) return error.TruncatedFramePayload;

        self.pos = end;
        return .{
            .delta_ms = delta_ms,
            .kind = @fromBackingInt(@intCast(kind_raw)),
            .payload = self.bytes[start..end],
        };
    }
};

const header_len = magic.len + 2 + 2 + 8 + 1;

fn tapePath(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, dir, ".");
    defer alloc.free(root);
    return std.Io.Dir.path.join(alloc, &.{ root, name });
}

fn readFile(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

fn appendHeader(out: *std.ArrayList(u8), alloc: Allocator, cols: u16, rows: u16, epoch_ms: i64, version: []const u8) !void {
    try out.appendSlice(alloc, magic);
    var fixed: [2 + 2 + 8 + 1]u8 = undefined;
    std.mem.writeInt(u16, fixed[0..2], cols, .little);
    std.mem.writeInt(u16, fixed[2..4], rows, .little);
    std.mem.writeInt(i64, fixed[4..12], epoch_ms, .little);
    fixed[12] = @intCast(@min(version.len, @as(usize, 255)));
    try out.appendSlice(alloc, &fixed);
    try out.appendSlice(alloc, version);
}

fn appendFrame(out: *std.ArrayList(u8), alloc: Allocator, delta_ms: i32, kind: u8, payload: []const u8) !void {
    var fixed: [9]u8 = undefined;
    std.mem.writeInt(i32, fixed[0..4], delta_ms, .little);
    fixed[4] = kind;
    std.mem.writeInt(u32, fixed[5..9], @intCast(payload.len), .little);
    try out.appendSlice(alloc, &fixed);
    try out.appendSlice(alloc, payload);
}

fn expectNoFrame(bytes: []const u8) !void {
    var parser = try Parser.init(bytes);
    try testing.expect((try parser.next()) == null);
}

test "header construction round-trips" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tapePath(alloc, tmp.dir, "header.fxtape");
    defer alloc.free(path);

    shutdown();
    defer shutdown();
    try configure(alloc, path, 120, 40, "1.2.3");
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);

    var parser = try Parser.init(bytes);
    try testing.expectEqual(@as(u16, 120), parser.header.cols);
    try testing.expectEqual(@as(u16, 40), parser.header.rows);
    try testing.expect(parser.header.epoch_ms > 0);
    try testing.expectEqualStrings("1.2.3", parser.header.version);
    try testing.expect((try parser.next()) == null);
}

test "a frame's time is the header's start time plus the deltas before it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tapePath(alloc, tmp.dir, "times.fxtape");
    defer alloc.free(path);

    var clock: i64 = 1_000;
    test_clock_ms = &clock;
    defer test_clock_ms = null;
    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, "v");
    recordStdout("first");
    const first_at = clock;
    recordStdout("second");
    const second_at = clock;
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);
    var parser = try Parser.init(bytes);
    var at = parser.header.epoch_ms;
    at += (try parser.next()).?.delta_ms;
    try testing.expectEqual(first_at, at);
    at += (try parser.next()).?.delta_ms;
    try testing.expectEqual(second_at, at);
}

test "writer helper frames parse back through Parser" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tapePath(alloc, tmp.dir, "frames.fxtape");
    defer alloc.free(path);

    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, "vtest");
    recordStdout("hello\n");
    recordResize(60, 20);
    recordSigint();
    recordMarker("");
    recordMarker("after-resize");
    recordStdout("world");
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);

    var parser = try Parser.init(bytes);

    const f1 = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, f1.kind);
    try testing.expectEqualStrings("hello\n", f1.payload);

    const f2 = (try parser.next()).?;
    try testing.expectEqual(Kind.resize, f2.kind);
    try testing.expectEqual(@as(usize, 4), f2.payload.len);
    try testing.expectEqual(@as(u16, 60), std.mem.readInt(u16, f2.payload[0..2], .little));
    try testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, f2.payload[2..4], .little));

    const f3 = (try parser.next()).?;
    try testing.expectEqual(Kind.sigint, f3.kind);
    try testing.expectEqual(@as(usize, 0), f3.payload.len);

    const f4 = (try parser.next()).?;
    try testing.expectEqual(Kind.marker, f4.kind);
    try testing.expectEqual(@as(usize, 0), f4.payload.len);

    const f5 = (try parser.next()).?;
    try testing.expectEqual(Kind.marker, f5.kind);
    try testing.expectEqualStrings("after-resize", f5.payload);

    const f6 = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, f6.kind);
    try testing.expectEqualStrings("world", f6.payload);

    try testing.expect((try parser.next()) == null);
}

test "parser rejects bad magic" {
    const garbage = "NOTA\x01" ++ @as([32]u8, @splat(0));
    try testing.expectError(error.BadTapeMagic, Parser.init(garbage));
}

test "disabled recorder calls do not crash" {
    shutdown();
    defer shutdown();

    recordStdout("ignored");
    recordStdin("ignored");
    recordResize(10, 10);
    recordSigint();
    recordMarker("ignored");
}

test "missing writer disables capture" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tapePath(alloc, tmp.dir, "write-failure.fxtape");
    defer alloc.free(path);

    shutdown();
    defer {
        if (state.enabled) {
            state = .{};
        } else {
            shutdown();
        }
    }
    try configure(alloc, path, 80, 24, "vtest");

    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    const file = state.file.?;
    state.file = null;
    state_mutex.unlock(zio);
    file.close(zio);

    recordStdout("after-close");
    try testing.expect(!state.enabled);
    try testing.expect(state.file == null);
    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    try testing.expect(status == .failed);
}

test "Parser.init returns TapeTooShort for too-short input" {
    try testing.expectError(error.TapeTooShort, Parser.init(magic[0 .. magic.len - 1]));
}

test "Parser.init returns TruncatedVersion when declared version exceeds remaining bytes" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "ab");
    bytes.items[header_len - 1] = 3;

    try testing.expectError(error.TruncatedVersion, Parser.init(bytes.items));
}

test "Parser.next returns TruncatedFrameHeader for short leftover bytes" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    try bytes.appendSlice(testing.allocator, &.{ 1, 2, 3 });

    var parser = try Parser.init(bytes.items);
    try testing.expectError(error.TruncatedFrameHeader, parser.next());
}

test "Parser.next returns TruncatedFramePayload for non-overflowing truncated payload" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    var frame_header: [9]u8 = undefined;
    std.mem.writeInt(i32, frame_header[0..4], 0, .little);
    frame_header[4] = @backingInt(Kind.stdout);
    std.mem.writeInt(u32, frame_header[5..9], 5, .little);
    try bytes.appendSlice(testing.allocator, &frame_header);
    try bytes.appendSlice(testing.allocator, "ab");

    var parser = try Parser.init(bytes.items);
    try testing.expectError(error.TruncatedFramePayload, parser.next());
}

test "Parser.next returns TruncatedFramePayload for a payload length past the end of the address space" {
    // From #5509's review (FXC-3983): on a 32-bit target, the frame's start
    // plus a payload length near 4 GiB wrapped past the end of `usize`.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    var frame_header: [9]u8 = undefined;
    std.mem.writeInt(i32, frame_header[0..4], 0, .little);
    frame_header[4] = @backingInt(Kind.stdout);
    std.mem.writeInt(u32, frame_header[5..9], std.math.maxInt(u32), .little);
    try bytes.appendSlice(testing.allocator, &frame_header);
    try bytes.appendSlice(testing.allocator, "ab");

    var parser = try Parser.init(bytes.items);
    try testing.expectError(error.TruncatedFramePayload, parser.next());
}

test "Parser.next accepts unknown kind bytes" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    try appendFrame(&bytes, testing.allocator, 7, 200, "x");

    var parser = try Parser.init(bytes.items);
    const frame = (try parser.next()).?;
    try testing.expectEqual(@as(u8, 200), @backingInt(frame.kind));
    try testing.expectEqual(@as(i32, 7), frame.delta_ms);
    try testing.expectEqualStrings("x", frame.payload);
}

test "Parser.next accepts malformed kind-specific payload lengths" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    try appendFrame(&bytes, testing.allocator, 0, @backingInt(Kind.resize), "x");

    var parser = try Parser.init(bytes.items);
    const frame = (try parser.next()).?;
    try testing.expectEqual(Kind.resize, frame.kind);
    try testing.expectEqualStrings("x", frame.payload);
}

test "recordStdin suppresses input by default" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tapePath(alloc, tmp.dir, "stdin-default.fxtape");
    defer alloc.free(path);

    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, "v");
    recordStdin("typed");
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);
    try expectNoFrame(bytes);
}

test "debug recording request creates a private tape under home" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DEBUG_RECORD", "1");

    shutdown();
    defer shutdown();
    io_mod.setEnvironMap(&env);
    try configureFromEnv(alloc, 80, 24, "vtest");

    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    switch (status) {
        .active => |active| {
            const expected_dir = try profile_paths.recordingsDir(alloc, home);
            defer alloc.free(expected_dir);
            try testing.expect(std.mem.startsWith(u8, active.path, expected_dir));
            const file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), active.path, .{});
            defer file.close(io_mod.getIo());
            if (@import("builtin").target.os.tag != .windows) {
                const stat = try file.stat(io_mod.getIo());
                try testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
            }
        },
        else => return error.TestExpectedActiveRecording,
    }
}

test "startup policy resolves recording environment without effects" {
    const ExpectedDestination = enum { inactive, automatic, explicit };
    const cases = [_]struct {
        input: StartupPolicyInput,
        destination: ExpectedDestination,
        explicit_path: ?[]const u8 = null,
        record_stdin: bool = false,
        strict_start: bool = false,
        show_inline_notice: bool = false,
    }{
        .{
            .input = .{},
            .destination = .inactive,
        },
        .{
            .input = .{ .debug_record = "1" },
            .destination = .automatic,
            .strict_start = true,
            .show_inline_notice = true,
        },
        .{
            .input = .{ .debug_record = "0", .record_input = "1" },
            .destination = .inactive,
        },
        .{
            .input = .{
                .configured_path = " /tmp/recording.fxtape ",
                .record_input = "true",
                .silent_banner = "yes",
            },
            .destination = .explicit,
            .explicit_path = "/tmp/recording.fxtape",
            .record_stdin = true,
        },
        .{
            .input = .{
                .debug_record = "ON",
                .configured_path = "/tmp/explicit.fxtape",
                .silent_banner = "false",
            },
            .destination = .explicit,
            .explicit_path = "/tmp/explicit.fxtape",
            .strict_start = true,
            .show_inline_notice = true,
        },
        .{
            .input = .{
                .configured_path = "/tmp/input-yes.fxtape",
                .record_input = "yes",
            },
            .destination = .explicit,
            .explicit_path = "/tmp/input-yes.fxtape",
            .show_inline_notice = true,
        },
    };

    for (cases) |case| {
        const policy = resolve_startup_policy(case.input);
        try testing.expectEqual(case.record_stdin, policy.record_stdin);
        try testing.expectEqual(case.strict_start, policy.strict_start);
        try testing.expectEqual(case.show_inline_notice, policy.show_inline_notice);
        switch (policy.destination) {
            .inactive => try testing.expectEqual(ExpectedDestination.inactive, case.destination),
            .automatic => try testing.expectEqual(ExpectedDestination.automatic, case.destination),
            .explicit => |path| {
                try testing.expectEqual(ExpectedDestination.explicit, case.destination);
                try testing.expectEqualStrings(case.explicit_path.?, path);
            },
        }
    }
}

test "debug recording request uses the temporary fallback when HOME is empty" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", "");
    try env.put("FX_DEBUG_RECORD", "1");

    shutdown();
    defer shutdown();
    io_mod.setEnvironMap(&env);
    try configureFromEnv(alloc, 80, 24, "vtest");

    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    switch (status) {
        .active => |active| {
            try testing.expect(std.mem.startsWith(u8, active.path, "/tmp/fx-recordings/"));
            shutdown();
            if (std.Io.Dir.path.isAbsolute(active.path)) {
                std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), active.path) catch {};
            } else {
                std.Io.Dir.cwd().deleteFile(io_mod.getIo(), active.path) catch {};
            }
        },
        else => return error.TestExpectedActiveRecording,
    }
}

test "configureFromEnv enables stdin for the accepted truthy values only" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const truthy_values = [_][]const u8{ "1", "TrUe", " ON " };
    for (truthy_values, 0..) |value, idx| {
        const name = try alloc.print("stdin-{d}.fxtape", .{idx});
        defer alloc.free(name);
        const path = try tapePath(alloc, tmp.dir, name);
        defer alloc.free(path);

        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("FX_RECORD", path);
        try env.put("FX_RECORD_INPUT", value);

        shutdown();
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();
        try configureFromEnv(alloc, 80, 24, "v");
        recordStdin("typed");
        shutdown();

        const bytes = try readFile(alloc, path);
        defer alloc.free(bytes);
        var parser = try Parser.init(bytes);
        const frame = (try parser.next()).?;
        try testing.expectEqual(Kind.stdin, frame.kind);
        try testing.expectEqualStrings("typed", frame.payload);
        try testing.expect((try parser.next()) == null);

        io_mod.resetEnvironForTest();
    }

    const path = try tapePath(alloc, tmp.dir, "stdin-yes.fxtape");
    defer alloc.free(path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_RECORD", path);
    try env.put("FX_RECORD_INPUT", "yes");

    shutdown();
    io_mod.setEnvironMap(&env);
    try configureFromEnv(alloc, 80, 24, "v");
    recordStdin("typed");
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);
    try expectNoFrame(bytes);
}

test "configure is idempotent while enabled and shutdown is idempotent" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const first = try tapePath(alloc, tmp.dir, "first.fxtape");
    defer alloc.free(first);
    const second = try tapePath(alloc, tmp.dir, "second.fxtape");
    defer alloc.free(second);

    shutdown();
    try configure(alloc, first, 80, 24, "v");
    try configure(alloc, second, 10, 5, "ignored");
    recordStdout("only-first");
    shutdown();
    shutdown();

    const first_bytes = try readFile(alloc, first);
    defer alloc.free(first_bytes);
    var parser = try Parser.init(first_bytes);
    const frame = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, frame.kind);
    try testing.expectEqualStrings("only-first", frame.payload);

    try testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io_mod.getIo(), second, .{}));
}

test "long versions keep the full written tail while declaring length 255" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tapePath(alloc, tmp.dir, "long-version.fxtape");
    defer alloc.free(path);

    var version: [300]u8 = undefined;
    @memset(&version, 'v');

    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, &version);
    shutdown();

    const bytes = try readFile(alloc, path);
    defer alloc.free(bytes);

    try testing.expectEqual(@as(u8, 255), bytes[header_len - 1]);
    try testing.expectEqual(@as(usize, header_len + version.len), bytes.len);
    try testing.expectEqualSlices(u8, &version, bytes[header_len..][0..version.len]);

    const parser = try Parser.init(bytes);
    try testing.expectEqual(@as(usize, 255), parser.header.version.len);
}

test "a recording that cannot start keeps the storage fault behind it, and any other failure stays generic" {
    try testing.expect(startFailure(error.NoSpaceLeft) == error.RecordingDiskFull);
    try testing.expect(startFailure(error.FileTooBig) == error.RecordingFileTooBig);
    try testing.expect(startFailure(error.AccessDenied) == error.RecordingAccessDenied);
    // EPERM, which an immutable file or a folder without privacy access gives,
    // is a separate error from EACCES.
    try testing.expect(startFailure(error.PermissionDenied) == error.RecordingAccessDenied);
    try testing.expect(startFailure(error.ReadOnlyFileSystem) == error.RecordingReadOnly);
    try testing.expect(startFailure(error.PathAlreadyExists) == error.RecordingStartFailed);
    try testing.expect(startFailure(error.FileNotFound) == error.RecordingStartFailed);
}

test "an unusable recording path stops a debug recording, and a plain one runs on without it" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A file where the tape's folder belongs.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "blocker", .data = "x" });
    const blocker = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "blocker");
    defer alloc.free(blocker);
    const path = try std.Io.Dir.path.join(alloc, &.{ blocker, "tape.fxtape" });
    defer alloc.free(path);

    var plain = std.process.Environ.Map.init(alloc);
    defer plain.deinit();
    try plain.put("FX_RECORD", path);
    var debug = std.process.Environ.Map.init(alloc);
    defer debug.deinit();
    try debug.put("FX_RECORD", path);
    try debug.put("FX_DEBUG_RECORD", "1");

    shutdown();
    defer shutdown();
    io_mod.setEnvironMap(&plain);
    try configureFromEnv(alloc, 80, 24, "vtest");
    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    switch (status) {
        .inactive => {},
        else => return error.TestExpectedNoRecording,
    }

    io_mod.setEnvironMap(&debug);
    try testing.expect(std.meta.isError(configureFromEnv(alloc, 80, 24, "vtest")));
}

test "explicit recording refuses a FIFO with no reader instead of blocking" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "tape.fxtape" });
    defer alloc.free(path);
    const path_z = try alloc.allocSentinel(u8, path.len, 0);
    defer alloc.free(path_z);
    @memcpy(path_z, path);
    try testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(path_z, 0o600));

    shutdown();
    defer shutdown();
    // The explicit FX_RECORD path is non-exclusive and not private. Opening a
    // FIFO with no reader used to block here forever; it must be refused at once.
    try testing.expectError(error.DurablePathUnsafe, configure(alloc, path, 80, 24, "vtest"));
    try testing.expect(!state.enabled);
}

test "a FIFO named by FX_RECORD fails a strict start as RecordingPathUnsafe" {
    const alloc = testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "strict.fxtape" });
    defer alloc.free(path);
    const path_z = try alloc.allocSentinel(u8, path.len, 0);
    defer alloc.free(path_z);
    @memcpy(path_z, path);
    try testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(path_z, 0o600));

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_RECORD", path);
    try env.put("FX_DEBUG_RECORD", "1");
    io_mod.setEnvironMap(&env);

    shutdown();
    defer shutdown();
    // FX_DEBUG_RECORD makes the start strict, so the refusal reaches the caller.
    // startFailure is what app_lifecycle maps it through for the startup message.
    try testing.expectError(error.DurablePathUnsafe, configureFromEnv(alloc, 80, 24, "vtest"));
    try testing.expect(startFailure(error.DurablePathUnsafe) == error.RecordingPathUnsafe);
}
