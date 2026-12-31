//! Bounded reads of untrusted metadata files. Only existing regular files are
//! read: a final symlink is not followed, FIFOs and devices are refused
//! without blocking, and content larger than the cap is refused rather than
//! truncated, so a caller never acts on a partial file.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

const Outcome = union(enum) {
    /// Content owned by the allocator passed to the read.
    content: []u8,
    missing,
    /// Present but unsafe, unreadable, or over the cap. Static string.
    unavailable: []const u8,
};

/// Reads `sub_path` relative to `dir`, accepting at most `max_bytes`.
pub fn readAt(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    return readWith(alloc, dir, sub_path, max_bytes, .no_follow);
}

/// Reads an absolute `path`.
pub fn readAbsolute(alloc: Allocator, path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    if (!std.Io.Dir.path.isAbsolute(path)) return .{ .unavailable = "relative_path" };
    return readAt(alloc, std.Io.Dir.cwd(), path, max_bytes);
}

/// Reads an absolute `path` that the user's own git config or environment
/// names, following a final symlink as git does, since dotfile managers often
/// link these files. The target must still be a regular file within the cap.
/// Paths a repository names use `readAbsolute`.
pub fn readUserAbsolute(alloc: Allocator, path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    if (!std.Io.Dir.path.isAbsolute(path)) return .{ .unavailable = "relative_path" };
    return readWith(alloc, std.Io.Dir.cwd(), path, max_bytes, .follow);
}

const DirOutcome = union(enum) { same, dir: std.Io.Dir, missing, unavailable: []const u8 };

/// Returns the relative slice of `path` strictly beneath normalized absolute `root_path`,
/// rejecting non-absolute paths, NUL bytes, trailing slashes, empty segments, `..`,
/// boundary mismatches, and `.` final segments.
pub fn containedRelative(root_path: []const u8, path: []const u8) ?[]const u8 {
    if (!std.Io.Dir.path.isAbsolute(root_path) or !std.Io.Dir.path.isAbsolute(path)) return null;
    if (std.mem.findScalar(u8, root_path, 0) != null or std.mem.findScalar(u8, path, 0) != null) return null;
    if ((root_path.len > 1 and root_path[root_path.len - 1] == '/') or path[path.len - 1] == '/') return null;
    if (root_path.len > 1) {
        var rparts = std.mem.splitScalar(u8, root_path[1..], '/');
        while (rparts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return null;
    }
    const rel = if (root_path.len == 1)
        path[1..]
    else if (path.len > root_path.len + 1 and std.mem.startsWith(u8, path, root_path) and path[root_path.len] == '/')
        path[root_path.len + 1 ..]
    else
        return null;
    var last: []const u8 = ".";
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..")) return null;
        last = part;
    }
    return if (!std.mem.eql(u8, last, ".")) rel else null;
}

fn openSubdirNoFollow(base: std.Io.Dir, rel: []const u8) DirOutcome {
    var check = std.mem.splitScalar(u8, rel, '/');
    while (check.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..")) return .{ .unavailable = "invalid_path" };
    }
    const io = io_mod.getIo();
    var cur: ?std.Io.Dir = null;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const next = (cur orelse base).openDir(io, part, .{ .follow_symlinks = false }) catch |err| {
            if (cur) |d| d.close(io);
            return if (err == error.FileNotFound) .missing else .{ .unavailable = @errorName(err) };
        };
        if (cur) |d| d.close(io);
        cur = next;
    }
    return if (cur) |d| .{ .dir = d } else .same;
}

/// Opens directory `path` strictly beneath `root_dir` (`root_path`) without following
/// symlinks. The caller owns and closes `.dir`.
pub fn openContainedDir(root_path: []const u8, root_dir: std.Io.Dir, path: []const u8) DirOutcome {
    const rel = containedRelative(root_path, path) orelse return .{ .unavailable = "outside_root" };
    return openSubdirNoFollow(root_dir, rel);
}

/// Reads a regular file at `rel` beneath `base` without following any parent or final
/// symlink, mapping non-missing parent errors to `.unavailable`.
pub fn readContainedRel(alloc: Allocator, base: std.Io.Dir, rel: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    if (rel.len == 0 or std.mem.findScalar(u8, rel, 0) != null) return .{ .unavailable = "invalid_path" };
    const slash = std.mem.findScalarLast(u8, rel, '/');
    const leaf = if (slash) |i| rel[i + 1 ..] else rel;
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, ".."))
        return .{ .unavailable = "invalid_path" };
    const p: DirOutcome = if (slash) |i| openSubdirNoFollow(base, rel[0..i]) else .same;
    if (p == .missing) return .missing;
    if (p == .unavailable) return .{ .unavailable = p.unavailable };
    defer if (p == .dir) p.dir.close(io_mod.getIo());
    return readAt(alloc, if (p == .dir) p.dir else base, leaf, max_bytes);
}

/// Reads a regular file at absolute `path` strictly beneath `root_dir` (`root_path`).
pub fn readContained(
    alloc: Allocator,
    root_path: []const u8,
    root_dir: std.Io.Dir,
    path: []const u8,
    max_bytes: usize,
) Allocator.Error!Outcome {
    const rel = containedRelative(root_path, path) orelse return .{ .unavailable = "outside_root" };
    return readContainedRel(alloc, root_dir, rel, max_bytes);
}

fn readWith(
    alloc: Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    max_bytes: usize,
    final_symlink: io_mod.FinalSymlinkPolicy,
) Allocator.Error!Outcome {
    const file = io_mod.openExistingReadOnlyRegularFile(dir, sub_path, final_symlink) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .{ .unavailable = @errorName(err) },
    };
    defer file.close(io_mod.getIo());
    if (try readSized(alloc, file, max_bytes)) |outcome| return outcome;
    // The file holds more than its stat said: it grew, or its file system
    // reports no size, as Linux does for /proc. A positional reader would stop
    // at the stat size, so read it as a stream, which never trusts one.
    var read_buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buffer);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    // A stream that fills its limit reads as too long, so allow one extra byte
    // to accept a file of exactly `max_bytes`.
    reader.interface.appendRemaining(alloc, &content, .limited(max_bytes +| 1)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .unavailable = "too_large" },
        error.ReadFailed => .{ .unavailable = if (reader.err) |read_err| @errorName(read_err) else @errorName(err) },
    };
    return .{ .content = try content.toOwnedSlice(alloc) };
}

/// Reads the whole file into a buffer sized from its stat, so a small file
/// does not claim a stream reader's growth buffer. Returns null when the file
/// holds more than its stat said, which the caller reads as a stream.
fn readSized(alloc: Allocator, file: std.Io.File, max_bytes: usize) Allocator.Error!?Outcome {
    const io = io_mod.getIo();
    const stat = file.stat(io) catch |err| return .{ .unavailable = @errorName(err) };
    if (stat.size > max_bytes) return .{ .unavailable = "too_large" };
    // `stat.size <= max_bytes`, so it fits in a usize.
    const size: usize = @intCast(stat.size);
    // One byte past the size shows whether the file grew since the stat.
    const buffer = try alloc.alloc(u8, size + 1);
    const read = file.readPositionalAll(io, buffer, 0) catch |err| {
        alloc.free(buffer);
        return .{ .unavailable = @errorName(err) };
    };
    if (read > size) {
        alloc.free(buffer);
        return null;
    }
    return .{ .content = try alloc.realloc(buffer, read) };
}

test "bounded reads return content, missing, oversize and non-regular outcomes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small", .data = "abc" });
    try tmp.dir.createDirPath(std.testing.io, "dir");

    const small = try readAt(alloc, tmp.dir, "small", 3);
    defer alloc.free(small.content);
    try std.testing.expectEqualStrings("abc", small.content);
    try std.testing.expect(try readAt(alloc, tmp.dir, "absent", 16) == .missing);
    try std.testing.expectEqualStrings("too_large", (try readAt(alloc, tmp.dir, "small", 2)).unavailable);
    try std.testing.expect(try readAt(alloc, tmp.dir, "dir", 16) == .unavailable);

    tmp.dir.symLink(std.testing.io, "small", "link", .{}) catch return error.SkipZigTest;
    try std.testing.expect(try readAt(alloc, tmp.dir, "link", 16) == .unavailable);
    try std.testing.expect(try readAbsolute(alloc, "relative", 16) == .unavailable);
}

test "bounded reads allocate the file's size, not a stream buffer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small", .data = "0123456789" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty", .data = "" });
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = counting.allocator();

    const small = try readAt(alloc, tmp.dir, "small", 1024 * 1024);
    defer alloc.free(small.content);
    try std.testing.expectEqualStrings("0123456789", small.content);
    try std.testing.expect(counting.allocated_bytes <= 64);

    const empty = try readAt(alloc, tmp.dir, "empty", 1024 * 1024);
    defer alloc.free(empty.content);
    try std.testing.expectEqual(@as(usize, 0), empty.content.len);
}

test "bounded reads stream a regular file whose stat reports no size" {
    // Linux reports 0 bytes for the regular files under /proc.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const status = try readUserAbsolute(alloc, "/proc/self/status", 1024 * 1024);
    defer alloc.free(status.content);
    try std.testing.expect(std.mem.startsWith(u8, status.content, "Name:"));
}

test "user reads follow a final symlink to a regular file and still refuse the rest" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gitconfig", .data = "[core]\n" });
    try tmp.dir.createDirPath(std.testing.io, "dir");
    tmp.dir.symLink(std.testing.io, "gitconfig", "linked", .{}) catch return error.SkipZigTest;
    try tmp.dir.symLink(std.testing.io, "dir", "linked-dir", .{});
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const linked = try std.Io.Dir.path.join(alloc, &.{ root, "linked" });
    defer alloc.free(linked);
    const followed = try readUserAbsolute(alloc, linked, 16);
    defer alloc.free(followed.content);
    try std.testing.expectEqualStrings("[core]\n", followed.content);
    // A repository-named path still refuses the same link.
    try std.testing.expect(try readAbsolute(alloc, linked, 16) == .unavailable);

    const linked_dir = try std.Io.Dir.path.join(alloc, &.{ root, "linked-dir" });
    defer alloc.free(linked_dir);
    try std.testing.expect(try readUserAbsolute(alloc, linked_dir, 16) == .unavailable);
    try std.testing.expectEqualStrings("too_large", (try readUserAbsolute(alloc, linked, 2)).unavailable);
    try std.testing.expect(try readUserAbsolute(alloc, "relative", 16) == .unavailable);

    // A link to a FIFO is refused without waiting for a writer.
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "fifo" });
    defer alloc.free(fifo);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try tmp.dir.symLink(std.testing.io, "fifo", "linked-fifo", .{});
    const linked_fifo = try std.Io.Dir.path.join(alloc, &.{ root, "linked-fifo" });
    defer alloc.free(linked_fifo);
    try std.testing.expect(try readUserAbsolute(alloc, linked_fifo, 16) == .unavailable);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "containedRelative and contained readers enforce root boundary" {
    const pjoin = std.Io.Dir.path.join;
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "/repo", "/repo/a/b", "a/b" },   .{ "/repo", "/repo/./a", "./a" },   .{ "/repo", "/repo/a/./b", "a/./b" },
        .{ "/", "/.git", ".git" },          .{ "/", "/", null },                .{ "/", "//a", null },
        .{ "/repo", "/repo2/a", null },     .{ "/repo", "/repo", null },        .{ "/repo", "/repo/a/", null },
        .{ "/repo/", "/repo/a", null },     .{ "//foo", "//foo/a", null },      .{ "/a/.", "/a/./b", null },
        .{ "/a/..", "/a/../b", null },      .{ "repo", "repo/a", null },        .{ "/repo", "/repo/..", null },
        .{ "/repo", "/repo/a/../b", null }, .{ "/repo", "/repo/.", null },      .{ "/repo", "/repo/a/.", null },
        .{ "/repo", "/repo/a//b", null },   .{ "/repo", "/repo/a\x00b", null }, .{ "/re\x00po", "/re\x00po/a", null },
    }) |c| try std.testing.expectEqualDeep(c[2], containedRelative(c[0], c[1]));
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a, const io = .{ st.allocator(), std.testing.io };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "r/sub");
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = "r/sub/f", .data = "abcd" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out/s", .data = "secret" });
    tmp.dir.symLink(io, "../out/s", "r/lf", .{}) catch return error.SkipZigTest;
    try tmp.dir.symLink(io, "../out", "r/ld", .{});
    const base = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    const rp = try pjoin(a, &.{ base, "r" });
    const sf = try pjoin(a, &.{ rp, "sub/f" });
    var rd = try tmp.dir.openDir(io, "r", .{});
    defer rd.close(io);
    const ok_d = openContainedDir(rp, rd, try pjoin(a, &.{ rp, "sub" }));
    try std.testing.expect(ok_d == .dir);
    ok_d.dir.close(io);
    const exEq = std.testing.expectEqual;
    const tag = std.meta.activeTag;
    for ([_]struct { []const u8, []const u8, std.meta.Tag(DirOutcome) }{
        .{ rp, "miss", .missing }, .{ rp, "ld", .unavailable }, .{ base, "out", .unavailable },
    }) |c| try exEq(c[2], tag(openContainedDir(rp, rd, try pjoin(a, &.{ c[0], c[1] }))));
    try std.testing.expectEqualStrings("abcd", (try readContained(a, rp, rd, sf, 4)).content);
    try std.testing.expectEqualStrings("too_large", (try readContained(a, rp, rd, sf, 3)).unavailable);
    for ([_]struct { []const u8, std.meta.Tag(Outcome) }{
        .{ "lf", .unavailable }, .{ "ld/s", .unavailable }, .{ "miss/f", .missing }, .{ "sub/f/x", .unavailable },
    }) |c| try exEq(c[1], tag(try readContained(a, rp, rd, try pjoin(a, &.{ rp, c[0] }), 8)));
    for ([_][]const u8{ "", "/a", "a/", ".", "a/.", "a/../b", "a//b", "a\x00b" }) |bad| {
        try std.testing.expect((try readContainedRel(a, rd, bad, 8)) == .unavailable);
    }
    if (mkfifo(try std.Io.Dir.path.joinZ(a, &.{ rp, "ff" }), 0o600) == 0) {
        try std.testing.expect((try readContainedRel(a, rd, "ff", 8)) == .unavailable);
    }
}

fn validSegs(s: []const u8, allow_dot: bool) bool {
    const eq = std.mem.eql;
    if (s.len == 0 or s[0] == '/' or s[s.len - 1] == '/' or std.mem.findScalar(u8, s, 0) != null) return false;
    var last: []const u8 = ".";
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |p| {
        if (p.len == 0 or eq(u8, p, "..") or (!allow_dot and eq(u8, p, "."))) return false;
        last = p;
    }
    return !eq(u8, last, ".");
}

test "containedRelative fixed-seed property invariants" {
    const toks = [_][]const u8{ "/", "//", "a", "b", "a2", ".", "..", "\x00", "" };
    var prng = std.Random.DefaultPrng.init(0x243f6a8885a308d3);
    const rng = prng.random();
    for (0..2048) |_| {
        var rb: [2][64]u8 = undefined;
        var jb: [128]u8 = undefined;
        var rw, var pw = .{ std.Io.Writer.fixed(&rb[0]), std.Io.Writer.fixed(&rb[1]) };
        for (0..rng.intRangeAtMost(usize, 0, 5)) |_| try rw.writeAll(toks[rng.uintLessThan(usize, toks.len)]);
        for (0..rng.intRangeAtMost(usize, 0, 6)) |_| try pw.writeAll(toks[rng.uintLessThan(usize, toks.len)]);
        const r, const p = .{ rw.buffered(), pw.buffered() };
        const r_ok = r.len > 0 and r[0] == '/' and (r.len == 1 or validSegs(r[1..], false));
        const pfx = r_ok and p.len > r.len and std.mem.startsWith(u8, p, r) and (r.len == 1 or p[r.len] == '/');
        const suf = if (pfx) p[if (r.len == 1) 1 else r.len + 1..] else "";
        const want: ?[]const u8 = if (pfx and validSegs(suf, true)) suf else null;
        try std.testing.expectEqualDeep(want, containedRelative(r, p));
        if (r_ok and validSegs(p, true)) {
            const joined = try std.mem.print(&jb, "{s}{s}{s}", .{ r, if (r.len == 1) "" else "/", p });
            try std.testing.expectEqualStrings(p, containedRelative(r, joined).?);
        }
    }
}
