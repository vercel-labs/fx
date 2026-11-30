//! The session's eviction summary, `gaps.json`. Before the recorder removes evicted segments, it writes this one file
//! with those segments counted in it. Each entry of `instances` is a watermark: every file of that instance at or
//! below it is already counted, so readers skip it, and the next eviction pass removes it. The entry goes once its
//! files are gone, so the map holds only the watermarks of a batch in progress, plus any left by a failed removal.

const std = @import("std");
const testing = std.testing;
const format = @import("format.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");
const test_support = @import("test_support.zig");

pub const file_name = "gaps.json";
const tmp_file_name = "gaps.json.tmp";
pub const version: u16 = 1;
/// The summary must fit beside the current and the next segment inside the 3-segment minimum, so a segment
/// size below this is refused.
pub const reserve_bytes: usize = 4096;
/// One batch of an eviction pass names at most this many instances, and `parse` refuses a summary that names more.
/// Each entry is about 80 bytes of JSON, so the summary of a batch, plus its fixed fields, stays under
/// `reserve_bytes`.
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
    /// and the summary says so instead of claiming zero loss. The counts saturate: a summary loaded from disk may
    /// hold values near the maximum, and a count that wraps would claim less loss than there was.
    pub fn addEvicted(self: *Summary, gpa: std.mem.Allocator, instance: u64, index: u64, counts: ?Counts) !void {
        try self.raiseWatermark(gpa, instance, index);

        self.segments +|= 1;
        if (counts) |c| {
            self.totals.events +|= c.events;
            self.totals.frames +|= c.frames;
            self.totals.dropped +|= c.dropped;
            self.totals.missing +|= c.missing;
            self.totals.torn +|= c.torn;
        } else {
            self.unreadable +|= 1;
        }
    }

    /// Raises the watermark of `instance` to `index`, and adds the instance when it has none. A watermark never
    /// moves down, so two entries for one instance merge into the larger one.
    fn raiseWatermark(self: *Summary, gpa: std.mem.Allocator, instance: u64, index: u64) !void {
        for (self.instances.items) |*entry| {
            if (entry.id != instance) continue;
            entry.evicted_through = @max(entry.evicted_through, index);
            return;
        }
        try self.instances.append(gpa, .{ .id = instance, .evicted_through = index });
    }

    /// Loads the summary, or an empty one when the folder has none. A file that cannot be read or parsed fails
    /// with `error.UnreadableSummary`: its counts are unknown, so they must not be guessed. A file from a newer
    /// format fails with `error.SummaryFormatNewer`, and no caller rewrites it (RULES.md R3.5).
    pub fn load(gpa: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !Summary {
        const bytes = segment.readFileBounded(gpa, dir, io, file_name, max_read_bytes) catch |err| switch (err) {
            error.FileNotFound => return .{},
            error.FileTooLarge, error.UnexpectedEndOfFile, error.NotRegularFile => return error.UnreadableSummary,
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
        const named = probe.version orelse return error.UnreadableSummary;
        if (try isNewer(named)) return error.SummaryFormatNewer;
        const json = std.json.parseFromSliceLeaky(Json, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.UnreadableSummary,
        };
        if (json.version != version) return error.UnreadableSummary;
        // The writer never lists more instances than one batch names, so a longer list is not one it wrote.
        if (json.instances.len > max_instances) return error.UnreadableSummary;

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
            try summary.raiseWatermark(gpa, entry.instance, entry.evicted_through);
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

        // Unlink removes whatever sits at the temporary name, a link or a FIFO included, without following it or waiting
        // for a reader. A directory is refused, so the write fails here and nothing outside the entry is touched.
        dir.deleteFile(io, tmp_file_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        var file = try segment.createNewFile(dir, tmp_file_name, 0o600);
        var renamed = false;
        // A temporary file left behind is never read as the summary, and the next write replaces it, so a failed delete is harmless.
        defer if (!renamed) dir.deleteFile(io, tmp_file_name) catch {};
        defer file.close(io);

        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
        const removed_dir = try removeEmptyDir(dir, io);
        dir.rename(tmp_file_name, dir, file_name, io) catch |err| {
            // The rename failed after an empty directory was removed. Recreating it keeps the unreadable entry, so the next
            // pass still counts it. If this recreate fails too, the entry is gone and the next pass counts none.
            if (removed_dir) dir.createDir(io, file_name, .default_dir) catch {};
            return err;
        };
        renamed = true;
        try segment.syncDir(dir, io);
    }
};

/// A rename cannot replace a directory, so an empty directory named like the summary is removed just before the rename,
/// once the new bytes are synced. rmdir removes only an empty directory: a file, a link, or a FIFO there is refused with
/// NotDir, and the rename replaces it. A directory with entries is refused too, so the write fails and the entries stay.
/// Returns true when a directory was removed.
fn removeEmptyDir(dir: std.Io.Dir, io: std.Io) !bool {
    dir.deleteDir(io, file_name) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    return true;
}

/// A summary without a version has no format to read it by, so a missing version is unreadable. The version is read as
/// a JSON value, so a whole positive number of any width is seen as a number: one above this build's version is newer,
/// however large, and `Summary.load` refuses it without a rewrite (RULES.md R3.5). A negative number, a fraction, or a
/// string is unreadable.
const Probe = struct {
    version: ?std.json.Value = null,
};

/// True when `named` is a whole number above this build's version. A positive integer too wide for i64 is a
/// `number_string` of digits only, and it is above the version too. Anything else that is not a whole positive number
/// is unreadable.
fn isNewer(named: std.json.Value) !bool {
    switch (named) {
        .integer => |n| {
            if (n < 0) return error.UnreadableSummary;
            return n > version;
        },
        .number_string => |digits| {
            if (!isDigits(digits)) return error.UnreadableSummary;
            return true;
        },
        else => return error.UnreadableSummary,
    }
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

const Json = struct {
    version: u16,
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

fn countBytes(gpa: std.mem.Allocator, bytes: []const u8) ?Counts {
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

test "a summary without a version is unreadable, and a newer one is refused" {
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"corrupt\":1,\"schema_version\":2}"));
    try testing.expectError(error.SummaryFormatNewer, Summary.parse(testing.allocator, "{\"version\":2}"));
    try testing.expectError(error.SummaryFormatNewer, Summary.parse(testing.allocator, "{\"version\":70000}"));
}

test "a version above u64 max is newer, and a version that is not a whole positive number is unreadable" {
    try testing.expectError(error.SummaryFormatNewer, Summary.parse(testing.allocator, "{\"version\":18446744073709551616}"));
    try testing.expectError(error.SummaryFormatNewer, Summary.parse(testing.allocator, "{\"version\":99999999999999999999999999}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":-1}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":-18446744073709551616}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":1.5}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":1e400}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":\"2\"}"));
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, "{\"version\":null}"));
}

test "counters loaded at their maximum saturate instead of overflowing" {
    const max = std.math.maxInt(u64);
    var summary = try Summary.parse(testing.allocator, "{\"version\":1,\"segments\":18446744073709551615,\"unreadable\":18446744073709551615}");
    defer summary.deinit(testing.allocator);
    try summary.addEvicted(testing.allocator, 7, 0, .{ .events = max, .frames = max, .dropped = max, .missing = max, .torn = max });
    try summary.addEvicted(testing.allocator, 7, 1, null);
    try testing.expectEqual(max, summary.segments);
    try testing.expectEqual(max, summary.unreadable);
    try testing.expectEqual(max, summary.totals.events);
    try testing.expect(summary.skips(7, 1));
}

test "duplicate instance entries merge to the larger watermark" {
    var summary = try Summary.parse(testing.allocator, "{\"version\":1,\"instances\":[{\"instance\":1,\"evicted_through\":0},{\"instance\":1,\"evicted_through\":5}]}");
    defer summary.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), summary.instances.items.len);
    try testing.expect(summary.skips(1, 3));
    try testing.expect(!summary.skips(1, 6));
}

test "more instances than one batch names is unreadable" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"version\":1,\"instances\":[");
    for (0..max_instances + 1) |i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"instance\":{d},\"evicted_through\":0}}", .{i});
    }
    try out.writer.writeAll("]}");
    try testing.expectError(error.UnreadableSummary, Summary.parse(testing.allocator, out.written()));
}

test "a summary the folder cannot open for a permission reason fails with that error, and the file is kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var written: Summary = .{ .unreadable_summaries = 1 };
    defer written.deinit(testing.allocator);
    try written.write(testing.allocator, tmp.dir, testing.io);
    var file = try tmp.dir.openFile(testing.io, file_name, .{});
    defer file.close(testing.io);
    try file.setPermissions(testing.io, .fromMode(0));
    // Root and CAP_DAC_OVERRIDE ignore mode bits, so the refused case cannot be built there.
    const refused = try test_support.fileModeRefuses(tmp.dir, testing.io, file_name);
    if (!refused) return error.SkipZigTest;
    try testing.expectError(error.AccessDenied, Summary.load(testing.allocator, tmp.dir, testing.io));
}

var fifo_load_outcome: test_support.Outcome(u8) = .{};

fn loadIntoState(dir: std.Io.Dir, io: std.Io) void {
    var summary = Summary.load(testing.allocator, dir, io) catch |err| {
        fifo_load_outcome.finish(io, if (err == error.UnreadableSummary) 1 else 2);
        return;
    };
    summary.deinit(testing.allocator);
    fifo_load_outcome.finish(io, 3);
}

test "a gaps.json that is a FIFO is unreadable, and loading it never waits for a writer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.makeFifo(tmp.dir, file_name);

    const worker = try std.Thread.spawn(.{}, loadIntoState, .{ tmp.dir, testing.io });
    worker.detach();
    try testing.expectEqual(@as(u8, 1), try fifo_load_outcome.wait(testing.io, 5000));
}

test "a gaps.json that links outside the folder is unreadable, and the file it names is never read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.json", "{\"version\":1,\"segments\":9}");
    try folder.symLink(testing.io, "../victim.json", file_name, .{});

    try testing.expectError(error.UnreadableSummary, Summary.load(testing.allocator, folder, testing.io));
}

test "a looping gaps.json is unreadable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try folder.symLink(testing.io, file_name, file_name, .{});

    try testing.expectError(error.UnreadableSummary, Summary.load(testing.allocator, folder, testing.io));
}

test "a dangling gaps.json link is unreadable, not an absent summary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try folder.symLink(testing.io, "../missing.json", file_name, .{});

    try testing.expectError(error.UnreadableSummary, Summary.load(testing.allocator, folder, testing.io));
}

test "a socket named gaps.json is unreadable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.makeSocket(folder, testing.io, file_name);

    try testing.expectError(error.UnreadableSummary, Summary.load(testing.allocator, folder, testing.io));
}

var fifo_write_outcome: test_support.Outcome(u8) = .{};

fn writeEmptyIntoOutcome(folder: std.Io.Dir, io: std.Io) void {
    var summary: Summary = .{};
    defer summary.deinit(testing.allocator);
    summary.write(testing.allocator, folder, io) catch {
        fifo_write_outcome.finish(io, 2);
        return;
    };
    fifo_write_outcome.finish(io, 1);
}

test "a FIFO named gaps.json.tmp is removed, and the summary is written without waiting for a reader" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.makeFifo(tmp.dir, tmp_file_name);

    const worker = try std.Thread.spawn(.{}, writeEmptyIntoOutcome, .{ tmp.dir, testing.io });
    worker.detach();
    try testing.expectEqual(@as(u8, 1), try fifo_write_outcome.wait(testing.io, 5000));

    var summary = try Summary.load(testing.allocator, tmp.dir, testing.io);
    defer summary.deinit(testing.allocator);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, tmp_file_name, .{ .follow_symlinks = false }));
}

test "a symlink named gaps.json.tmp never receives the summary, and the file it names is never changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
    try folder.symLink(testing.io, "../victim.txt", tmp_file_name, .{});

    var summary: Summary = .{};
    defer summary.deinit(testing.allocator);
    try summary.write(testing.allocator, folder, testing.io);

    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
    try testing.expectEqual(std.Io.File.Kind.file, (try folder.statFile(testing.io, file_name, .{ .follow_symlinks = false })).kind);
    try testing.expectError(error.FileNotFound, folder.statFile(testing.io, tmp_file_name, .{ .follow_symlinks = false }));
}

test "a directory named gaps.json.tmp fails the write, and the directory and the file outside stay as they were" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder = try tmp.dir.openDir(testing.io, "folder", .{});
    defer folder.close(testing.io);
    try test_support.writeFile(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
    try folder.createDir(testing.io, tmp_file_name, .default_dir);

    var summary: Summary = .{};
    defer summary.deinit(testing.allocator);
    try testing.expect(std.meta.isError(summary.write(testing.allocator, folder, testing.io)));

    try test_support.expectFileBytes(tmp.dir, testing.io, "victim.txt", "SECRET_VICTIM_DATA");
    try testing.expectEqual(std.Io.File.Kind.directory, (try folder.statFile(testing.io, tmp_file_name, .{ .follow_symlinks = false })).kind);
    try testing.expectError(error.FileNotFound, folder.statFile(testing.io, file_name, .{ .follow_symlinks = false }));
}

test "a write that cannot replace the summary leaves no temporary file behind and reports the error" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A directory with an entry in it where the summary goes: it is not removed, so the write fails after the temporary
    // file is written.
    try tmp.dir.createDir(testing.io, file_name, .default_dir);
    try test_support.writeFile(tmp.dir, testing.io, file_name ++ "/inside.txt", "keep");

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
