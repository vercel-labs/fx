//! The session's eviction summary, `gaps.json`. Before the recorder removes evicted segments, it writes this one file
//! with those segments counted in it. Each entry of `instances` is a watermark: every file of that instance at or
//! below it is already counted, so readers skip it, and the next eviction pass removes it. The entry goes once its
//! files are gone, so the map holds only the watermarks of a batch in progress, plus any left by a failed removal.

const std = @import("std");
const testing = std.testing;
const format = @import("format.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");

pub const file_name = "gaps.json";
const tmp_file_name = "gaps.json.tmp";
pub const version: u16 = 1;
/// The summary must fit beside the current and the next segment inside the 3-segment minimum, so a segment
/// size below this is refused.
pub const reserve_bytes: usize = 4096;
/// One batch of an eviction pass names at most this many instances. Each entry is about 80 bytes of JSON, so the
/// summary of a batch, plus its fixed fields, stays under `reserve_bytes`.
pub const max_instances: usize = 32;
const max_read_bytes: usize = 64 * 1024;

pub const Counts = struct {
    events: u64 = 0,
    frames: u64 = 0,
    dropped: u64 = 0,
    missing: u64 = 0,
    torn: u64 = 0,
};

const InstanceEntry = struct {
    id: u64,
    evicted_through: u64,
};

pub const Summary = struct {
    segments: u64 = 0,
    /// Evicted segments whose counts could not be read, so they add nothing to `totals`.
    unreadable: u64 = 0,
    /// Summary files that could not be read and were replaced. Their counts are lost, so this only says that some were.
    unreadable_summaries: u64 = 0,
    totals: Counts = .{},
    instances: std.ArrayList(InstanceEntry) = .empty,

    pub fn deinit(self: *Summary, gpa: std.mem.Allocator) void {
        self.instances.deinit(gpa);
    }

    /// True when a file of this instance at or below `index` is already counted, so a reader must not count it.
    pub fn skips(self: *const Summary, instance: u64, index: u64) bool {
        for (self.instances.items) |entry| {
            if (entry.id == instance) return index <= entry.evicted_through;
        }
        return false;
    }

    pub fn hasInstance(self: *const Summary, instance: u64) bool {
        for (self.instances.items) |entry| {
            if (entry.id == instance) return true;
        }
        return false;
    }

    /// Counts one evicted segment. `counts` is null when the segment cannot be read: its counts are then unknown,
    /// and the summary says so instead of claiming zero loss.
    pub fn addEvicted(self: *Summary, gpa: std.mem.Allocator, instance: u64, index: u64, counts: ?Counts) !void {
        var found = false;
        for (self.instances.items) |*entry| {
            if (entry.id != instance) continue;
            entry.evicted_through = @max(entry.evicted_through, index);
            found = true;
            break;
        }
        if (!found) try self.instances.append(gpa, .{ .id = instance, .evicted_through = index });

        self.segments += 1;
        if (counts) |c| {
            self.totals.events += c.events;
            self.totals.frames += c.frames;
            self.totals.dropped += c.dropped;
            self.totals.missing += c.missing;
            self.totals.torn += c.torn;
        } else {
            self.unreadable += 1;
        }
    }

    /// Loads the summary, or an empty one when the folder has none. A file that cannot be read or parsed fails
    /// with `error.UnreadableSummary`: its counts are unknown, so they must not be guessed. A file from a newer
    /// format fails with `error.SummaryFormatNewer`, and no caller rewrites it (RULES.md R3.5).
    pub fn load(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Summary {
        const bytes = segment.readFileBounded(gpa, dir, io, file_name, max_read_bytes) catch |err| switch (err) {
            error.FileNotFound => return .{},
            error.FileTooLarge, error.UnexpectedEndOfFile => return error.UnreadableSummary,
            else => return err,
        };
        defer gpa.free(bytes);
        return parse(gpa, bytes);
    }

    /// Parses the bytes of a summary file. It refuses them as `load` does, and never reads past them.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) !Summary {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // The version is read first, so a newer layout is refused even when its other fields do not parse as ours.
        const probe = std.json.parseFromSliceLeaky(Probe, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.UnreadableSummary,
        };
        if (probe.version > version) return error.SummaryFormatNewer;
        const json = std.json.parseFromSliceLeaky(Json, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.UnreadableSummary,
        };
        if (json.version != version) return error.UnreadableSummary;

        var summary: Summary = .{
            .segments = json.segments,
            .unreadable = json.unreadable,
            .unreadable_summaries = json.unreadable_summaries,
            .totals = .{
                .events = json.events,
                .frames = json.frames,
                .dropped = json.dropped,
                .missing = json.missing,
                .torn = json.torn,
            },
        };
        errdefer summary.deinit(gpa);
        for (json.instances) |entry| {
            try summary.instances.append(gpa, .{ .id = entry.instance, .evicted_through = entry.evicted_through });
        }
        return summary;
    }

    /// For readers: an unreadable summary counts as one unreadable summary and claims nothing else.
    pub fn loadOrFresh(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Summary {
        return load(gpa, dir, io) catch |err| switch (err) {
            error.UnreadableSummary => Summary{ .unreadable_summaries = 1 },
            else => |e| return e,
        };
    }

    /// The JSON bytes of the summary. The caller frees them.
    pub fn render(self: *const Summary, gpa: std.mem.Allocator) ![]u8 {
        const instances = try gpa.alloc(InstanceJson, self.instances.items.len);
        defer gpa.free(instances);
        for (self.instances.items, instances) |entry, *out| {
            out.* = .{ .instance = entry.id, .evicted_through = entry.evicted_through };
        }

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try std.json.Stringify.value(Json{
            .version = version,
            .segments = self.segments,
            .unreadable = self.unreadable,
            .unreadable_summaries = self.unreadable_summaries,
            .events = self.totals.events,
            .frames = self.totals.frames,
            .dropped = self.totals.dropped,
            .missing = self.totals.missing,
            .torn = self.totals.torn,
            .instances = instances,
        }, .{}, &out.writer);
        return gpa.dupe(u8, out.written());
    }

    /// Replaces the summary file atomically: the new bytes go to a temporary file, which is synced and renamed over
    /// the old file, then the folder is synced. A failure leaves the old summary in place and no temporary file.
    pub fn write(self: *const Summary, gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !void {
        const bytes = try self.render(gpa);
        defer gpa.free(bytes);
        if (bytes.len > reserve_bytes) return error.SummaryTooLarge;

        var file = try dir.createFile(io, tmp_file_name, .{
            .read = false,
            .truncate = true,
            .exclusive = false,
            .permissions = .fromMode(0o600),
        });
        var renamed = false;
        // A temporary file left behind is never read as the summary, and the next write replaces it, so a failed delete is harmless.
        defer if (!renamed) dir.deleteFile(io, tmp_file_name) catch {};
        defer file.close(io);

        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        try dir.rename(tmp_file_name, dir, file_name, io);
        renamed = true;
        try syncDir(dir, io);
    }
};

const Probe = struct {
    version: u16 = 0,
};

const Json = struct {
    version: u16 = version,
    segments: u64 = 0,
    unreadable: u64 = 0,
    unreadable_summaries: u64 = 0,
    events: u64 = 0,
    frames: u64 = 0,
    dropped: u64 = 0,
    missing: u64 = 0,
    torn: u64 = 0,
    instances: []const InstanceJson = &.{},
};

const InstanceJson = struct {
    instance: u64,
    evicted_through: u64,
};

fn syncDir(dir: std.Io.Dir, io: std.Io) !void {
    var handle = try dir.openFile(io, ".", .{});
    defer handle.close(io);
    try handle.sync(io);
}

/// Counts a segment file the way a reader would. Null means the counts are unknown. An `.open` file whose header
/// was never written holds no events, so it counts as zero rather than unknown.
pub fn countSegment(
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    max_bytes: usize,
    is_open: bool,
) ?Counts {
    const bytes = segment.readFileBounded(gpa, dir, io, name, max_bytes) catch return null;
    defer gpa.free(bytes);
    if (is_open) {
        _ = format.decodeSegmentHeader(bytes) catch return .{};
    }
    return countBytes(gpa, bytes);
}

pub fn countBytes(gpa: std.mem.Allocator, bytes: []const u8) ?Counts {
    var res = reader.read(gpa, bytes) catch return null;
    defer res.deinit(gpa);
    if (res.version_status == .newer) return null;
    var events: u64 = 0;
    for (res.frames.items) |frame| {
        if ((frame.flags & format.flag_continues) == 0) events += 1;
    }
    return .{
        .events = events,
        .frames = res.frames.items.len,
        .dropped = res.dropped,
        .missing = res.missing,
        .torn = res.torn.items.len,
    };
}

test "an absent summary loads empty and a written one reads back with its instances" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var empty = try Summary.load(testing.allocator, tmp.dir, testing.io);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), empty.segments);

    var written: Summary = .{ .unreadable_summaries = 1 };
    defer written.deinit(testing.allocator);
    try written.addEvicted(testing.allocator, 0xA, 3, .{ .events = 5, .frames = 5, .dropped = 2, .missing = 1, .torn = 1 });
    try written.addEvicted(testing.allocator, 0xA, 4, null);
    try written.addEvicted(testing.allocator, 0xB, 0, .{ .events = 1, .frames = 1 });
    try written.write(testing.allocator, tmp.dir, testing.io);

    var loaded = try Summary.load(testing.allocator, tmp.dir, testing.io);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3), loaded.segments);
    try testing.expectEqual(@as(u64, 1), loaded.unreadable);
    try testing.expectEqual(@as(u64, 1), loaded.unreadable_summaries);
    try testing.expectEqual(@as(u64, 6), loaded.totals.events);
    try testing.expectEqual(@as(u64, 2), loaded.totals.dropped);
    try testing.expectEqual(@as(u64, 1), loaded.totals.torn);
    try testing.expect(loaded.skips(0xA, 4));
    try testing.expect(!loaded.skips(0xA, 5));
    try testing.expect(loaded.skips(0xB, 0));
    try testing.expect(!loaded.skips(0xC, 0));
}

test "an unreadable summary is reported as one unreadable summary for readers" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(testing.io, file_name, .{ .truncate = true, .exclusive = false, .permissions = .fromMode(0o600) });
    try file.writeStreamingAll(testing.io, "{\"version\":1,\"segments\":");
    file.close(testing.io);

    try testing.expectError(error.UnreadableSummary, Summary.load(testing.allocator, tmp.dir, testing.io));
    var reader_view = try Summary.loadOrFresh(testing.allocator, tmp.dir, testing.io);
    defer reader_view.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), reader_view.unreadable_summaries);
    try testing.expectEqual(@as(u64, 0), reader_view.segments);
}

test "a newer summary is never read as zero counts, and a reader gets the error" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(testing.io, file_name, .{ .truncate = true, .exclusive = false, .permissions = .fromMode(0o600) });
    try file.writeStreamingAll(testing.io, "{\"version\":2,\"segments\":7}");
    file.close(testing.io);

    try testing.expectError(error.SummaryFormatNewer, Summary.loadOrFresh(testing.allocator, tmp.dir, testing.io));
}

test "a failed rename leaves no temporary file behind and reports the error" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A directory where the summary goes makes the rename fail after the temporary file is written.
    try tmp.dir.createDir(testing.io, file_name, .default_dir);

    var summary: Summary = .{};
    defer summary.deinit(testing.allocator);
    try testing.expect(std.meta.isError(summary.write(testing.allocator, tmp.dir, testing.io)));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, tmp_file_name, .{}));
}

test "a torn frame is counted as torn, not as a missing reservation" {
    const payload = "abcd";
    var bytes: [format.segment_header_bytes + format.frameBytes(payload.len)]u8 = @splat(0);
    const header = format.encodeSegmentHeader(.{
        .format_version = format.format_version,
        .header_bytes = format.segment_header_bytes,
        .instance = 1,
        .index = 0,
        .created_wall_ms = 0,
        .capacity = bytes.len,
        .cursor = .{ .offset = bytes.len, .count = 1 },
        .overflowed = 0,
        .dropped = 0,
    });
    @memcpy(bytes[0..format.segment_header_bytes], &header);
    _ = try format.encodeFrame(bytes[format.segment_header_bytes..], .{
        .payload_len = payload.len,
        .kind = 1,
        .flags = 0,
        .thread = 1,
        .reservation_index = 0,
        .seq = 1,
        .mono_ns = 0,
        .wall_ms = 0,
    }, payload);
    // Break the commit trailer, which sits after the padded payload.
    bytes[bytes.len - 1] ^= 0xFF;

    const counts = countBytes(testing.allocator, &bytes) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1), counts.torn);
    try testing.expectEqual(@as(u64, 0), counts.frames);
}
