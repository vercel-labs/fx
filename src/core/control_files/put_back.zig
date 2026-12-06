//! Writes a control file back to the state the person accepted, after keeping a copy of the changed one in
//! `<profile>/control-files/held/` (`RULES.md` R3.4, R3.8). Each write replaces the whole file with a rename, so a
//! crash leaves the old or the new file, never a torn one, and a link put where the file belongs is replaced, never
//! followed.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const items = @import("items.zig");
const keys = @import("keys.zig");
const observe = @import("observe.zig");
const record = @import("record.zig");

const held_name = "held";
/// The most copies the held folder keeps; past it the oldest goes, with a trace line.
pub const max_held_copies: usize = 32;

/// One guarded key to write back: `value` is its accepted JSON, or null to remove it.
pub const KeyValue = struct {
    workspace: ?[]const u8,
    key: []const u8,
    value: ?[]const u8,
    /// For a removal: the accepted file has no `workspaces["<workspace>"]`, so an entry the removal empties goes too.
    drop_empty_workspace: bool = false,
    /// For a removal: the accepted file has no `workspaces`, so the object goes too once the removal empties it.
    drop_empty_workspaces: bool = false,
};

/// The owners' writers, passed in by each surface so this module never imports them (`RULES.md` R1.7, R1.8).
pub const Writers = struct {
    context: ?*anyopaque = null,
    /// Takes the writer lock the owner of `item` holds for every write, or returns null when the item has none.
    lock_fn: ?*const fn (?*anyopaque, std.mem.Allocator, items.Item, []const u8) anyerror!?Lock = null,
    /// Writes `values` into `~/.fx/settings.json` through the settings store, keeping every other key.
    put_back_settings_fn: ?*const fn (?*anyopaque, std.mem.Allocator, []const KeyValue) anyerror!void = null,
};

pub const Lock = struct {
    context: ?*anyopaque,
    release_fn: *const fn (?*anyopaque) void,

    pub fn release(self: Lock) void {
        self.release_fn(self.context);
    }
};

/// `<profile>/control-files/held/<UTC stamp>-<n>-<base>`, with `n` in ten digits, so name order is the order fx kept the
/// copies in, within one second too. The caller owns the result.
pub fn heldPath(alloc: std.mem.Allocator, record_folder: []const u8, sequence: u32, base: []const u8) ![]u8 {
    const seconds: u64 = @intCast(@max(@divFloor(io_mod.milliTimestamp(), 1000), 0));
    const epoch = std.time.epoch.EpochSeconds{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    const name = try alloc.print("{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z-{d:0>10}-{s}", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
        sequence,
        base,
    });
    defer alloc.free(name);
    return std.Io.Dir.path.join(alloc, &.{ record_folder, held_name, name });
}

/// Keeps `bytes` as a held copy at `path`, making room first.
pub fn keepCopy(alloc: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const folder = std.Io.Dir.path.dirname(path).?;
    try record.ensurePrivateDir(folder);
    trimHeld(alloc, folder, max_held_copies - 1);
    try record.writePrivateFile(alloc, path, bytes);
}

/// Moves `from` (a new profile folder or file) to the held copy `path`.
pub fn moveAside(alloc: std.mem.Allocator, from: []const u8, path: []const u8) !void {
    const folder = std.Io.Dir.path.dirname(path).?;
    try record.ensurePrivateDir(folder);
    trimHeld(alloc, folder, max_held_copies - 1);
    try std.Io.Dir.renameAbsolute(from, path, io_mod.getIo());
}

/// Removes the oldest held copies until at most `keep` are left, with a trace line for each. Names start with their UTC
/// stamp and a fixed-width sequence (`heldPath`), so name order is age order.
fn trimHeld(alloc: std.mem.Allocator, folder: []const u8, keep: usize) void {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var iterator = dir.iterate();
    while (iterator.next(io) catch return) |entry| {
        const copy = alloc.dupe(u8, entry.name) catch return;
        names.append(alloc, copy) catch {
            alloc.free(copy);
            return;
        };
    }
    if (names.items.len <= keep) return;
    std.mem.sort([]u8, names.items, {}, lessThan);
    for (names.items[0 .. names.items.len - keep]) |name| {
        dir.deleteTree(io, name) catch |err| {
            debug_trace.logf("control_files", "held copy not removed name={s} err={s}", .{ name, @errorName(err) });
            continue;
        };
        debug_trace.logf("control_files", "removed the oldest held copy name={s}: the held folder keeps {d}", .{ name, max_held_copies });
    }
}

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The bytes a held copy keeps for `now`: a file's bytes, or a line naming a link's target.
pub fn changedBytes(alloc: std.mem.Allocator, now: *const observe.Observation) ![]u8 {
    const entry = now.single() orelse return alloc.dupe(u8, "");
    return switch (entry.kind) {
        .file => alloc.dupe(u8, entry.bytes),
        .link => alloc.print("a link to {s}\n", .{entry.bytes}),
        .other => alloc.dupe(u8, ""),
    };
}

/// Writes `bytes` to `path`, or removes the path when `bytes` is null.
pub fn writeWhole(alloc: std.mem.Allocator, path: []const u8, bytes: ?[]const u8) !void {
    const text = bytes orelse {
        std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    };
    if (std.Io.Dir.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), folder);
    // A link put where the file belongs is removed first, so the write lands at the path and not at the link's target.
    if (observe.lstat(path)) |stat| if (stat.kind == .sym_link) try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path);
    try record.writePrivateFile(alloc, path, text);
}

/// The values that put the guarded keys of `now_bytes` back to the ones in `accepted_bytes`: each guarded key of
/// either file, with its accepted value or none. Memory belongs to `arena`.
pub fn keyValues(arena: std.mem.Allocator, item: items.Item, accepted_bytes: ?[]const u8, now_bytes: ?[]const u8) ![]const KeyValue {
    const accepted = switch (try keys.extract(arena, item, accepted_bytes)) {
        .entries => |entries| entries,
        else => &.{},
    };
    const now = switch (try keys.extract(arena, item, now_bytes)) {
        .entries => |entries| entries,
        else => &.{},
    };
    // Which workspace entries the accepted file has, so a removal leaves its shape as it was.
    const accepted_workspaces: ?std.json.ObjectMap = blk: {
        const text = accepted_bytes orelse break :blk null;
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch break :blk null;
        if (root != .object) break :blk null;
        const workspaces = root.object.get("workspaces") orelse break :blk null;
        break :blk if (workspaces == .object) workspaces.object else .empty;
    };
    var out: std.ArrayList(KeyValue) = .empty;
    for (accepted) |entry| try out.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = entry.value });
    for (now) |entry| {
        if (keys.find(accepted, entry.workspace, entry.key) != null) continue;
        const had_workspace = if (entry.workspace) |workspace|
            if (accepted_workspaces) |map| map.get(workspace) != null else false
        else
            true;
        try out.append(arena, .{
            .workspace = entry.workspace,
            .key = entry.key,
            .value = null,
            .drop_empty_workspace = !had_workspace,
            .drop_empty_workspaces = accepted_workspaces == null,
        });
    }
    return out.items;
}

/// Applies `values` to the JSON object in `bytes` (an empty object when null). Returns the new text, owned by `arena`.
pub fn applyKeyValues(arena: std.mem.Allocator, bytes: ?[]const u8, values: []const KeyValue) ![]const u8 {
    var root: std.json.Value = if (bytes) |text|
        std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.InvalidControlFile
    else
        .{ .object = .empty };
    if (root != .object) return error.InvalidControlFile;
    for (values) |value| {
        if (value.value) |json| {
            const scope = if (value.workspace) |workspace| try workspaceObject(arena, &root.object, workspace) else &root.object;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
            try scope.put(arena, value.key, parsed);
            continue;
        }
        const workspace = value.workspace orelse {
            _ = root.object.orderedRemove(value.key);
            continue;
        };
        // A removal creates nothing, and takes away the entries it empties that the accepted file did not have.
        const workspaces = root.object.getPtr("workspaces") orelse continue;
        if (workspaces.* != .object) continue;
        const scope = workspaces.object.getPtr(workspace) orelse continue;
        if (scope.* != .object) continue;
        if (!scope.object.orderedRemove(value.key)) continue;
        if (scope.object.count() == 0 and value.drop_empty_workspace) _ = workspaces.object.orderedRemove(workspace);
        if (workspaces.object.count() == 0 and value.drop_empty_workspaces) _ = root.object.orderedRemove("workspaces");
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

fn workspaceObject(arena: std.mem.Allocator, root: *std.json.ObjectMap, workspace: []const u8) !*std.json.ObjectMap {
    const workspaces = try root.getOrPut(arena, "workspaces");
    if (!workspaces.found_existing or workspaces.value_ptr.* != .object) workspaces.value_ptr.* = .{ .object = .empty };
    const scope = try workspaces.value_ptr.object.getOrPut(arena, workspace);
    if (!scope.found_existing or scope.value_ptr.* != .object) scope.value_ptr.* = .{ .object = .empty };
    return &scope.value_ptr.object;
}

test "guarded keys go back to their accepted values and the person's other keys stay" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const accepted = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}";
    const now = "{\"theme\":\"light\",\"permission_mode\":\"full-access\",\"experimental\":{\"hooks\":true},\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"x\"],\"max_agent_steps\":4}}}";
    const values = try keyValues(arena, .settings, accepted, now);
    const text = try applyKeyValues(arena, now, values);
    const back = try keys.extract(arena, .settings, text);
    const accepted_entries = (try keys.extract(arena, .settings, accepted)).entries;
    try std.testing.expect(keys.sameEntries(accepted_entries, back.entries));
    try std.testing.expect(std.mem.find(u8, text, "\"light\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "max_agent_steps") != null);
}

test "a put-back leaves the person's file as it was: a workspace entry it emptied goes, one the person had stays" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The agent's `fx mcp approve docs` adds the workspace's first guarded key.
    const approved = "{\"theme\":\"dark\",\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"docs\"]}}}";
    const back = try applyKeyValues(arena, approved, try keyValues(arena, .settings, "{\"theme\":\"dark\"}", approved));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, back, .{});
    try std.testing.expect(parsed.object.get("workspaces") == null);
    try std.testing.expectEqualStrings("dark", parsed.object.get("theme").?.string);

    // The person's file had the workspace entry, empty, and another workspace's key: both stay.
    const accepted = "{\"workspaces\":{\"/w\":{},\"/v\":{\"max_agent_steps\":3}}}";
    const changed = "{\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"docs\"]},\"/v\":{\"max_agent_steps\":3}}}";
    const kept = try applyKeyValues(arena, changed, try keyValues(arena, .settings, accepted, changed));
    const workspaces = (try std.json.parseFromSliceLeaky(std.json.Value, arena, kept, .{})).object.get("workspaces").?.object;
    try std.testing.expectEqual(@as(usize, 0), workspaces.get("/w").?.object.count());
    try std.testing.expect(workspaces.get("/v") != null);
}

test "past the cap the held folder keeps the newest copies, in the order fx made them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // Forty put-backs in one second, as a writer loop makes them: the sequence orders copies of the same stamp.
    for (1..41) |sequence| {
        const path = try heldPath(alloc, root, @intCast(sequence), "settings.json");
        defer alloc.free(path);
        try keepCopy(alloc, path, "x");
    }
    var dir = try tmp.dir.openDir(io_mod.getIo(), held_name, .{ .iterate = true });
    defer dir.close(io_mod.getIo());
    var kept: usize = 0;
    var oldest: u32 = std.math.maxInt(u32);
    var iterator = dir.iterate();
    while (try iterator.next(io_mod.getIo())) |entry| {
        kept += 1;
        var parts = std.mem.splitScalar(u8, entry.name, '-');
        _ = parts.next();
        oldest = @min(oldest, try std.fmt.parseInt(u32, parts.next().?, 10));
    }
    try std.testing.expectEqual(max_held_copies, kept);
    // A copy stamped in a later second sorts after every earlier one, so the oldest kept is 9 or later.
    try std.testing.expect(oldest >= 40 - max_held_copies + 1);
}

test "a held path starts with its UTC stamp and ends with the file's name" {
    const alloc = std.testing.allocator;
    const path = try heldPath(alloc, "/Users/example/.fx/control-files", 3, "hooks-trust.json");
    defer alloc.free(path);
    try std.testing.expect(std.mem.startsWith(u8, path, "/Users/example/.fx/control-files/held/"));
    try std.testing.expect(std.mem.endsWith(u8, path, "Z-0000000003-hooks-trust.json"));
}

test "a write replaces a link put where the file belongs, and never touches the link's target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "target.json", .data = "agent" });
    try tmp.dir.symLink(io_mod.getIo(), "target.json", "trust.json", .{});
    const trust = try std.Io.Dir.path.join(alloc, &.{ root, "trust.json" });
    defer alloc.free(trust);
    try writeWhole(alloc, trust, "accepted");
    try std.testing.expectEqual(std.Io.File.Kind.file, observe.lstat(trust).?.kind);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("agent", try tmp.dir.readFile(io_mod.getIo(), "target.json", &buffer));
}
