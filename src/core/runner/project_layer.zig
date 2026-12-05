//! The project layer of the sandbox config for each workspace root of one
//! process: `.fx/sandbox.json`, read once, at the first placement there, and
//! kept, as the profile config is kept (restart fx after an edit). The file is
//! read only through a real `.fx` folder as a regular file, never through a
//! symlink, and only up to `project.max_bytes`. The note a root's file gives
//! goes out once, on the first run that asks for it.

const std = @import("std");
const config = @import("config.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const project = @import("project.zig");

const Allocator = std.mem.Allocator;

/// The most workspace roots whose project file one process keeps. Past it, a
/// root's file is read for each placement and its note is not given (R3.7).
pub const max_roots: usize = 64;

pub const Layer = struct {
    gpa: Allocator,
    /// Owns every kept root and project.
    arena: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        root: []const u8,
        parsed: project.Parsed,
        note_taken: bool = false,
    };

    /// The caller owns the layer and frees it with `destroy`.
    pub fn create(gpa: Allocator) Allocator.Error!*Layer {
        const self = try gpa.create(Layer);
        self.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        return self;
    }

    pub fn destroy(self: *Layer) void {
        const gpa = self.gpa;
        self.entries.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// The project of `workspace_root`. Its slices live as long as the layer,
    /// or in `arena` when the layer already keeps `max_roots` roots.
    pub fn projectFor(self: *Layer, arena: Allocator, workspace_root: []const u8, profile: *const config.Config) Allocator.Error!project.Project {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.find(workspace_root)) |entry| return entry.parsed.project;
        if (self.entries.items.len >= max_roots) {
            debug_trace.logf("sandbox", "event=project_file_not_kept reason=root_limit limit={d}", .{max_roots});
            return (try readParsed(arena, workspace_root, profile)).project;
        }
        const owned = self.arena.allocator();
        const parsed = try readParsed(owned, workspace_root, profile);
        try self.entries.append(self.gpa, .{ .root = try owned.dupe(u8, workspace_root), .parsed = parsed });
        if (parsed.note) |note| debug_trace.logf("sandbox", "event=project_file_note {s}", .{note});
        return parsed.project;
    }

    /// The note of `workspace_root`'s project file, the first time a run asks
    /// for it after a placement there. The text lives in `arena`.
    pub fn takeNote(self: *Layer, arena: Allocator, workspace_root: []const u8) Allocator.Error!?[]const u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.find(workspace_root) orelse return null;
        if (entry.note_taken) return null;
        const note = entry.parsed.note orelse return null;
        entry.note_taken = true;
        return try arena.dupe(u8, note);
    }

    fn find(self: *Layer, workspace_root: []const u8) ?*Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.root, workspace_root)) return entry;
        }
        return null;
    }
};

/// The parsed project file of `workspace_root`, or an empty project when
/// there is none. A file fx cannot read safely is ignored with a note.
fn readParsed(arena: Allocator, workspace_root: []const u8, profile: *const config.Config) Allocator.Error!project.Parsed {
    const io = io_mod.getIo();
    var root_dir = std.Io.Dir.cwd().openDir(io, workspace_root, .{}) catch |err| {
        debug_trace.logf("sandbox", "event=project_file_skipped reason=root_unopened err={s}", .{@errorName(err)});
        return .{};
    };
    defer root_dir.close(io);
    var root: io_mod.VerifiedDir = .{ .dir = root_dir };
    var folder = (io_mod.openRealDirIfPresent(&root, project.folder_name) catch |err| {
        return project.unreadable(arena, try arena.print("{s} is not a folder fx can read ({s})", .{ project.folder_name, @errorName(err) }));
    }) orelse return .{};
    defer folder.close();
    var file = io_mod.openExistingReadOnlyRegularFile(folder.dir, project.file_name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return project.unreadable(arena, try arena.print("not a regular file fx can read ({s})", .{@errorName(err)})),
    };
    defer file.close(io);
    // The helper refuses a file of the limit it gets, and a file of exactly `max_bytes` is allowed.
    const bytes = io_mod.readFileToEnd(arena, &file, project.max_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return project.unreadable(arena, std.fmt.comptimePrint("larger than {d} KiB", .{project.max_bytes / 1024})),
        else => return project.unreadable(arena, try arena.print("could not be read ({s})", .{@errorName(err)})),
    };
    return project.parse(arena, bytes, profile);
}

const testing = std.testing;

fn writeProjectFile(dir: std.Io.Dir, root: []const u8, body: []const u8) !void {
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ root, ".fx" });
    defer testing.allocator.free(path);
    try dir.createDirPath(testing.io, path);
    const file_path = try std.Io.Dir.path.join(testing.allocator, &.{ path, "sandbox.json" });
    defer testing.allocator.free(file_path);
    try dir.writeFile(testing.io, .{ .sub_path = file_path, .data = body });
}

test "a root's project file is read once and kept, and its note goes out once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProjectFile(tmp.dir, "repo", "{\"rules\":[{\"command\":\"zig *\",\"runner\":\"remote\"}],\"env\":[\"SECRET\"]}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const layer = try Layer.create(testing.allocator);
    defer layer.destroy();
    const profile: config.Config = .{};

    try testing.expect(try layer.takeNote(arena, root) == null);
    try testing.expectEqual(@as(usize, 1), (try layer.projectFor(arena, root, &profile)).rules.len);
    // An edit after the first read takes effect only in a new process.
    try writeProjectFile(tmp.dir, "repo", "{}");
    try testing.expectEqual(@as(usize, 1), (try layer.projectFor(arena, root, &profile)).rules.len);
    try testing.expectEqualStrings("fx: .fx/sandbox.json may set only rules and bring_back; ignored: env", (try layer.takeNote(arena, root)).?);
    try testing.expect(try layer.takeNote(arena, root) == null);
}

test "a project file reached through a symlink, a symlinked .fx folder, or a file over the limit is ignored with a note" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layer = try Layer.create(testing.allocator);
    defer layer.destroy();
    const profile: config.Config = .{};
    const rule_text = "{\"rules\":[{\"command\":\"*\",\"runner\":\"remote\"}]}";

    try writeProjectFile(tmp.dir, "elsewhere", rule_text);
    try tmp.dir.createDirPath(testing.io, "file-link/.fx");
    try tmp.dir.symLink(testing.io, "../../elsewhere/.fx/sandbox.json", "file-link/.fx/sandbox.json", .{});
    try tmp.dir.createDirPath(testing.io, "folder-link");
    try tmp.dir.symLink(testing.io, "../elsewhere/.fx", "folder-link/.fx", .{ .is_directory = true });
    const huge = try arena.alloc(u8, project.max_bytes + 1);
    @memset(huge, ' ');
    try writeProjectFile(tmp.dir, "huge", huge);

    for ([_][]const u8{ "file-link", "folder-link", "huge" }) |name| {
        const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, name);
        try testing.expectEqual(@as(usize, 0), (try layer.projectFor(arena, root, &profile)).rules.len);
        const note = (try layer.takeNote(arena, root)).?;
        try testing.expect(std.mem.startsWith(u8, note, "fx: ignored .fx/sandbox.json: "));
    }
}

test "a project file of exactly the size limit is read, and one byte more is ignored" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layer = try Layer.create(testing.allocator);
    defer layer.destroy();
    const profile: config.Config = .{};
    const rule_text = "{\"rules\":[{\"command\":\"zig *\",\"runner\":\"remote\"}]}";

    for ([_]struct { name: []const u8, size: usize, rules: usize }{
        .{ .name = "at-limit", .size = project.max_bytes, .rules = 1 },
        .{ .name = "over-limit", .size = project.max_bytes + 1, .rules = 0 },
    }) |case| {
        const body = try arena.alloc(u8, case.size);
        @memset(body, ' ');
        @memcpy(body[0..rule_text.len], rule_text);
        try writeProjectFile(tmp.dir, case.name, body);
        const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, case.name);
        try testing.expectEqual(case.rules, (try layer.projectFor(arena, root, &profile)).rules.len);
        const note = try layer.takeNote(arena, root);
        if (case.rules == 1) {
            try testing.expect(note == null);
        } else {
            try testing.expectEqualStrings("fx: ignored .fx/sandbox.json: larger than 64 KiB", note.?);
        }
    }
}

test "a root without a project file has an empty project and no note" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "plain");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layer = try Layer.create(testing.allocator);
    defer layer.destroy();
    const profile: config.Config = .{};
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "plain");
    const found = try layer.projectFor(arena, root, &profile);
    try testing.expectEqual(@as(usize, 0), found.rules.len);
    try testing.expectEqual(@as(usize, 0), found.bring_back.len);
    try testing.expect(try layer.takeNote(arena, root) == null);
}
