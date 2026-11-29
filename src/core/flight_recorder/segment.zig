//! OS-backed segment file: O_EXCL creation with mode 0600, real block
//! preallocation before mapping, MAP_SHARED mmap, msync + fsync, seal
//! (.open -> .seg rename + unmap), and unlink.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const format = @import("format.zig");
const test_support = @import("test_support.zig");

comptime {
    std.debug.assert(builtin.target.cpu.arch.endian() == .little);
}

pub const name_buf_bytes: usize = 64;

/// Racing producers can each add one reservation past the last one that fit, so the count keeps this headroom.
const max_racing_reservations: u32 = 1 << 16;
/// The largest segment file a writer creates. A frame takes at least `frameBytes(0)` bytes, so the reservations of
/// a full segment, plus the racing ones, stay below the 24-bit count. The offset stays far below its 40 bits too.
pub const max_file_bytes: usize = @as(usize, format.max_cursor_count - max_racing_reservations) * format.frameBytes(0);

// macOS <sys/fcntl.h>: F_PREALLOCATE = 42 (`std.c.F.PREALLOCATE`),
// F_ALLOCATEALL = 4, F_PEOFPOSMODE = 3, struct fstore.
const f_allocateall: u32 = 4;
const f_peofposmode: c_int = 3;
const fstore_t = extern struct {
    fst_flags: u32,
    fst_posmode: c_int,
    fst_offset: std.c.off_t,
    fst_length: std.c.off_t,
    fst_bytesalloc: std.c.off_t,
};

pub const ParsedName = struct {
    instance: u64,
    index: u64,
};

pub fn openFileName(buf: *[name_buf_bytes]u8, instance: u64, index: u64) []const u8 {
    return std.mem.print(buf, "{x:0>16}-{d:0>8}.open", .{ instance, index }) catch unreachable;
}

pub fn sealedFileName(buf: *[name_buf_bytes]u8, instance: u64, index: u64) []const u8 {
    return std.mem.print(buf, "{x:0>16}-{d:0>8}.seg", .{ instance, index }) catch unreachable;
}

pub const SegmentName = struct {
    instance: u64,
    index: u64,
    sealed: bool,
};

/// Parses `<instance hex>-<index dec>.open` and `.seg`. Any other name is null.
pub fn parseSegmentName(name: []const u8) ?SegmentName {
    const sealed = std.mem.endsWith(u8, name, ".seg");
    if (!sealed and !std.mem.endsWith(u8, name, ".open")) return null;
    const suffix_len: usize = if (sealed) ".seg".len else ".open".len;
    const stem = name[0 .. name.len - suffix_len];
    const dash = std.mem.findScalar(u8, stem, '-') orelse return null;
    if (dash != 16) return null;
    const instance = std.fmt.parseInt(u64, stem[0..dash], 16) catch return null;
    const index_str = stem[dash + 1 ..];
    if (index_str.len == 0) return null;
    const index = std.fmt.parseInt(u64, index_str, 10) catch return null;
    return .{ .instance = instance, .index = index, .sealed = sealed };
}

pub fn parseSealedName(name: []const u8) ?ParsedName {
    const parsed = parseSegmentName(name) orelse return null;
    if (!parsed.sealed) return null;
    return .{ .instance = parsed.instance, .index = parsed.index };
}

/// A directory entry can be a regular file even when the filesystem does not report its kind (`.unknown`).
fn mayBeRegularFile(kind: std.Io.File.Kind) bool {
    return kind == .file or kind == .unknown;
}

/// The stat of `name` when it is a regular file, and null otherwise. A link is not followed, so a symlink named like
/// a segment is never counted, read, or removed. Callers pass the kind the directory entry reports.
pub fn regularFileStat(dir: std.Io.Dir, io: std.Io, name: []const u8, kind: std.Io.File.Kind) ?std.Io.File.Stat {
    if (!mayBeRegularFile(kind)) return null;
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file) return null;
    return stat;
}

const Opened = struct {
    file: std.Io.File,
    size: u64,
};

/// Opens `name` in `dir` with `flags`, and never follows a link. A link, a socket, or a device is not a regular
/// file, so its open fails with `error.NotRegularFile`: ELOOP for a link, and ENXIO or ENODEV on Linux or EOPNOTSUPP
/// on macOS for a socket or a device. std.posix reports the macOS error as `error.Unexpected`, so that case is mapped
/// here by its errno. std.Io has no open that refuses a link, so this uses posix.
fn openNoFollow(dir: std.Io.Dir, name: []const u8, flags: std.posix.O, mode: std.posix.mode_t) !std.Io.File {
    var no_follow = flags;
    no_follow.NOFOLLOW = true;
    const path = try std.posix.toPosixPath(name);
    const fd = if (builtin.target.os.tag == .macos)
        try openDarwin(dir.handle, &path, no_follow, mode)
    else
        std.posix.openatZ(dir.handle, &path, no_follow, mode) catch |err| switch (err) {
            error.SymLinkLoop, error.NoDevice => return error.NotRegularFile,
            else => |e| return e,
        };
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn openDarwin(dirfd: std.posix.fd_t, path: [*:0]const u8, flags: std.posix.O, mode: std.posix.mode_t) !std.posix.fd_t {
    const rc = std.c.openat(dirfd, path, flags, @as(c_uint, mode));
    if (rc != -1) return rc;
    const err = std.c.errno(rc);
    // macOS reports a socket as EOPNOTSUPP, errno 102. Zig's enum names 45 as OPNOTSUPP, which is ENOTSUP, and does not
    // name 102, so the number is compared here.
    if (@backingInt(err) == 102) return error.NotRegularFile;
    return switch (err) {
        .LOOP, .NXIO, .NODEV => error.NotRegularFile,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Opens `name` for reading and refuses anything that is not a regular file, without waiting for a writer. O_NONBLOCK
/// makes the open of a FIFO return at once, and a regular file ignores that flag, so the reads that follow are
/// ordinary ones. The kind is checked on the open file, so what is read is what was opened.
fn openRegular(dir: std.Io.Dir, io: std.Io, name: []const u8) !Opened {
    var file = try openNoFollow(dir, name, .{ .NONBLOCK = true, .CLOEXEC = true }, 0);
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    return .{ .file = file, .size = stat.size };
}

/// Creates the regular file `name` in `dir`, which must not exist yet. O_EXCL refuses any entry already there, a link
/// included, and O_NOFOLLOW never follows one, so the file written is always the new one.
pub fn createNewFile(dir: std.Io.Dir, name: []const u8, mode: std.posix.mode_t) !std.Io.File {
    return openNoFollow(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, mode);
}

/// Reads a whole regular file. The size is checked before any allocation, so a file over `max_bytes` is refused.
pub fn readFileBounded(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io, name: []const u8, max_bytes: usize) ![]u8 {
    const opened = try openRegular(dir, io, name);
    var file = opened.file;
    defer file.close(io);
    const size = std.math.cast(usize, opened.size) orelse return error.FileTooLarge;
    if (size > max_bytes) return error.FileTooLarge;
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = try file.readPositionalAll(io, buf[total..], total);
        if (n == 0) return error.UnexpectedEndOfFile;
        total += n;
    }
    return buf;
}

pub const CreateError = std.Io.File.OpenError || std.Io.File.SetLengthError || std.posix.MMapError || std.mem.Allocator.Error || error{
    CapacityTooSmall,
    NoSpaceLeft,
    OperationUnsupported,
    PreallocateFailed,
    FileTooBig,
};

pub const SyncError = std.posix.MSyncError || std.Io.File.SyncError;
pub const SealError = SyncError || std.Io.Dir.RenameError;

pub const Segment = struct {
    dir: std.Io.Dir,
    io: std.Io,
    file: std.Io.File,
    memory: []align(std.heap.page_size_min) u8,
    instance: u64,
    index: u64,
    capacity: usize,
    in_flight: std.atomic.Value(u32),

    /// Creates, preallocates, maps, and writes the 64-byte header of a new
    /// `.open` segment file. On any error, no mapping and no file remain.
    pub fn create(
        gpa: std.mem.Allocator,
        dir: std.Io.Dir,
        io: std.Io,
        instance: u64,
        index: u64,
        capacity: usize,
        wall_ms: u64,
        fail_prealloc_for_test: bool,
    ) CreateError!*Segment {
        if (capacity < format.segment_header_bytes) return error.CapacityTooSmall;

        var name_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&name_buf, instance, index);

        var file = try dir.createFile(io, open_name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        // A leftover .open file is harmless: readers treat it as unfinished, and no instance reuses its name.
        errdefer dir.deleteFile(io, open_name) catch {};
        errdefer file.close(io);

        try preallocate(file, io, capacity, fail_prealloc_for_test);

        const memory = try std.posix.mmap(
            null,
            capacity,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            file.handle,
            0,
        );
        errdefer std.posix.munmap(memory);

        memory[0..format.segment_header_bytes].* = format.encodeSegmentHeader(.{
            .format_version = format.format_version,
            .header_bytes = format.segment_header_bytes,
            .instance = instance,
            .index = index,
            .created_wall_ms = wall_ms,
            .capacity = capacity,
            .cursor = .{ .offset = format.segment_header_bytes, .count = 0 },
            .overflowed = 0,
            .dropped = 0,
        });

        const seg = try gpa.create(Segment);
        seg.* = .{
            .dir = dir,
            .io = io,
            .file = file,
            .memory = memory,
            .instance = instance,
            .index = index,
            .capacity = capacity,
            .in_flight = .init(0),
        };
        return seg;
    }

    pub fn cursorPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_cursor_at));
    }

    pub fn overflowedPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_overflowed_at));
    }

    pub fn droppedPtr(self: *Segment) *std.atomic.Value(u64) {
        return @ptrCast(@alignCast(self.memory.ptr + format.segment_dropped_at));
    }

    pub fn canSeal(self: *const Segment) bool {
        return self.in_flight.load(.acquire) == 0;
    }

    pub fn sync(self: *Segment, written_bytes: usize) SyncError!void {
        const len = @min(written_bytes, self.capacity);
        if (len > 0) {
            try std.posix.msync(self.memory[0..len], std.posix.MSF.SYNC);
        }
        try self.file.sync(self.io);
    }

    /// Syncs the mapped file, renames `.open` to `.seg`, unmaps, closes, and frees `self`.
    pub fn seal(self: *Segment, gpa: std.mem.Allocator) SealError!void {
        const cursor = format.unpackCursor(self.cursorPtr().load(.acquire));
        const written = @min(cursor.offset, self.capacity);
        try self.sync(written);

        var open_buf: [name_buf_bytes]u8 = undefined;
        var sealed_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&open_buf, self.instance, self.index);
        const sealed_name = sealedFileName(&sealed_buf, self.instance, self.index);
        try self.dir.rename(open_name, self.dir, sealed_name, self.io);

        self.closeAndUnmap(gpa);
    }

    /// Unmaps, closes, removes the `.open` file, and frees `self`.
    pub fn discardUnsealed(self: *Segment, gpa: std.mem.Allocator) void {
        var open_buf: [name_buf_bytes]u8 = undefined;
        const open_name = openFileName(&open_buf, self.instance, self.index);
        const dir = self.dir;
        const io = self.io;
        self.closeAndUnmap(gpa);
        // A leftover .open file is harmless: readers treat it as unfinished, and no instance reuses its name.
        dir.deleteFile(io, open_name) catch {};
    }

    pub fn closeAndUnmap(self: *Segment, gpa: std.mem.Allocator) void {
        std.posix.munmap(self.memory);
        self.file.close(self.io);
        gpa.destroy(self);
    }
};

pub fn unlink(dir: std.Io.Dir, io: std.Io, name: []const u8) std.Io.Dir.DeleteFileError!void {
    try dir.deleteFile(io, name);
}

fn preallocate(file: std.Io.File, io: std.Io, capacity: usize, fail_for_test: bool) CreateError!void {
    if (fail_for_test) return error.NoSpaceLeft;
    switch (builtin.target.os.tag) {
        .linux => {
            const len = std.math.cast(std.os.linux.off_t, capacity) orelse return error.FileTooBig;
            while (true) {
                const rc = std.os.linux.fallocate(file.handle, 0, 0, len);
                switch (std.os.linux.errno(rc)) {
                    .SUCCESS => break,
                    .INTR => continue,
                    .NOSPC => return error.NoSpaceLeft,
                    .OPNOTSUPP => return error.OperationUnsupported,
                    else => return error.PreallocateFailed,
                }
            }
        },
        .macos => {
            const len = std.math.cast(std.c.off_t, capacity) orelse return error.FileTooBig;
            var fstore: fstore_t = .{
                .fst_flags = f_allocateall,
                .fst_posmode = f_peofposmode,
                .fst_offset = 0,
                .fst_length = len,
                .fst_bytesalloc = 0,
            };
            while (true) {
                const rc = std.c.fcntl(file.handle, std.c.F.PREALLOCATE, &fstore);
                if (rc != -1) break;
                switch (std.c.errno(rc)) {
                    .INTR => continue,
                    .NOSPC => return error.NoSpaceLeft,
                    .OPNOTSUPP, .NOTTY => return error.OperationUnsupported,
                    else => return error.PreallocateFailed,
                }
            }
            try file.setLength(io, capacity);
        },
        else => {
            try file.setLength(io, capacity);
        },
    }
}

test "create preallocates, maps, seals, and unlinks a segment file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const seg = try Segment.create(testing.allocator, tmp.dir, testing.io, 0xABCD, 3, 4096, 12345, false);
    const stat = try tmp.dir.statFile(testing.io, "000000000000abcd-00000003.open", .{});
    try testing.expectEqual(@as(u64, 4096), stat.size);
    try testing.expectEqual(@as(u64, 0o600), stat.permissions.toMode() & 0o777);

    const header = try format.decodeSegmentHeader(seg.memory);
    try testing.expectEqual(@as(u64, 0xABCD), header.instance);
    try testing.expectEqual(@as(u64, 3), header.index);
    try testing.expectEqual(@as(u64, 64), header.cursor.offset);

    try seg.seal(testing.allocator);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "000000000000abcd-00000003.open", .{}));
    const sealed_stat = try tmp.dir.statFile(testing.io, "000000000000abcd-00000003.seg", .{});
    try testing.expectEqual(@as(u64, 4096), sealed_stat.size);

    try unlink(tmp.dir, testing.io, "000000000000abcd-00000003.seg");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "000000000000abcd-00000003.seg", .{}));
}

test "segment names parse for open and sealed files, and nothing else" {
    const open = parseSegmentName("000000000000002a-00000003.open").?;
    try testing.expectEqual(@as(u64, 0x2a), open.instance);
    try testing.expectEqual(@as(u64, 3), open.index);
    try testing.expect(!open.sealed);

    const sealed = parseSegmentName("000000000000002a-00000004.seg").?;
    try testing.expectEqual(@as(u64, 0x2a), sealed.instance);
    try testing.expectEqual(@as(u64, 4), sealed.index);
    try testing.expect(sealed.sealed);

    try testing.expect(parseSegmentName("gap-000000000000002a-00000000.json") == null);
    try testing.expect(parseSegmentName("gaps.json") == null);
}

test "an entry whose kind the directory does not report is still a candidate" {
    try testing.expect(mayBeRegularFile(.file));
    try testing.expect(mayBeRegularFile(.unknown));
    try testing.expect(!mayBeRegularFile(.directory));
}

test "a name is a regular file only when stat says so, whatever kind the entry reports" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "dir", .default_dir);
    try tmp.dir.symLink(testing.io, "file", "link", .{});
    try test_support.makeFifo(tmp.dir, "fifo");
    var file = try tmp.dir.createFile(testing.io, "file", .{
        .read = true,
        .truncate = true,
        .exclusive = false,
        .permissions = .fromMode(0o600),
    });
    try file.writeStreamingAll(testing.io, "abc");
    file.close(testing.io);

    try testing.expect(regularFileStat(tmp.dir, testing.io, "dir", .unknown) == null);
    try testing.expect(regularFileStat(tmp.dir, testing.io, "link", .unknown) == null);
    try testing.expect(regularFileStat(tmp.dir, testing.io, "fifo", .unknown) == null);
    try testing.expect(regularFileStat(tmp.dir, testing.io, "file", .directory) == null);
    const stat = regularFileStat(tmp.dir, testing.io, "file", .unknown) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 3), stat.size);
}

test "a file over the size bound is refused before it is read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(testing.io, "big.seg", .{
        .read = true,
        .truncate = true,
        .exclusive = false,
        .permissions = .fromMode(0o600),
    });
    try file.setLength(testing.io, 8192);
    file.close(testing.io);

    try testing.expectError(
        error.FileTooLarge,
        readFileBounded(testing.allocator, tmp.dir, testing.io, "big.seg", 4096),
    );
}

test "reading a directory is refused as not a regular file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "dir.seg", .default_dir);

    try testing.expectError(
        error.NotRegularFile,
        readFileBounded(testing.allocator, tmp.dir, testing.io, "dir.seg", 4096),
    );
}

test "a link to a file outside the folder is refused as not a regular file, and that file is never read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
    try folder.symLink(testing.io, "../victim.txt", "link", .{});

    try testing.expectError(error.NotRegularFile, readFileBounded(testing.allocator, folder, testing.io, "link", 4096));
}

test "a link that loops is refused as not a regular file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try folder.symLink(testing.io, "loop", "loop", .{});

    try testing.expectError(error.NotRegularFile, readFileBounded(testing.allocator, folder, testing.io, "loop", 4096));
}

test "a dangling link is refused as not a regular file, and is not taken for a missing file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try folder.symLink(testing.io, "../missing.txt", "dangling", .{});

    try testing.expectError(error.NotRegularFile, readFileBounded(testing.allocator, folder, testing.io, "dangling", 4096));
}

test "a socket is refused as not a regular file, without an open that waits or fails for another reason" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.makeSocket(folder, testing.io, "sock");

    try testing.expectError(error.NotRegularFile, readFileBounded(testing.allocator, folder, testing.io, "sock", 4096));
}

var fifo_seg_read_outcome: test_support.Outcome = .{};
var fifo_open_read_outcome: test_support.Outcome = .{};

fn readFifoIntoState(dir: std.Io.Dir, io: std.Io, name: []const u8, outcome: *test_support.Outcome) void {
    const bytes = readFileBounded(testing.allocator, dir, io, name, 4096) catch |err| {
        outcome.finish(io, if (err == error.NotRegularFile) 1 else 2);
        return;
    };
    testing.allocator.free(bytes);
    outcome.finish(io, 3);
}

test "a FIFO named like a sealed or an open segment is refused without waiting for a writer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.makeFifo(tmp.dir, "0000000000000008-00000000.seg");
    try test_support.makeFifo(tmp.dir, "0000000000000008-00000001.open");

    const sealed_worker = try std.Thread.spawn(.{}, readFifoIntoState, .{ tmp.dir, testing.io, "0000000000000008-00000000.seg", &fifo_seg_read_outcome });
    sealed_worker.detach();
    const open_worker = try std.Thread.spawn(.{}, readFifoIntoState, .{ tmp.dir, testing.io, "0000000000000008-00000001.open", &fifo_open_read_outcome });
    open_worker.detach();
    try testing.expectEqual(@as(u8, 1), try fifo_seg_read_outcome.wait(testing.io, 5000));
    try testing.expectEqual(@as(u8, 1), try fifo_open_read_outcome.wait(testing.io, 5000));
}

test "the largest segment fits the cursor's count and offset fields, with the racing headroom" {
    const largest_frames = (max_file_bytes - format.segment_header_bytes) / format.frameBytes(0);
    try testing.expect(largest_frames + max_racing_reservations <= format.max_cursor_count);
    const largest_offset = @as(u64, max_file_bytes) + @as(u64, max_racing_reservations) * format.frameBytes(format.max_payload_bytes);
    try testing.expect(largest_offset <= format.cursor_offset_mask);
}

test "preallocation failure returns an error and leaves no file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try testing.expectError(
        error.NoSpaceLeft,
        Segment.create(testing.allocator, tmp.dir, testing.io, 0x1, 0, 4096, 0, true),
    );
    var it = tmp.dir.iterate();
    try testing.expect((try it.next(testing.io)) == null);
}
