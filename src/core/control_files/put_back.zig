//! Writes a control file back to the state the person accepted, after keeping a copy of the changed one in
//! `<profile>/control-files/held/` (`RULES.md` R3.4, R3.8). Each write replaces the whole file with a rename, so a
//! crash leaves the old or the new file, never a torn one, and a link put where the file belongs is replaced, never
//! followed.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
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
    /// Takes the writer lock the owner of `item` holds for every write, or returns null when the item has none or, for
    /// settings.json, when its lock file is not there yet: a put-back never makes an owner's file.
    lock_fn: ?*const fn (?*anyopaque, std.mem.Allocator, items.Item, []const u8) anyerror!?Lock = null,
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

/// Moves what is at `path` to the held copy `held` when it is neither a file nor a link, such as a directory the agent
/// put where a control file belongs: no file can be renamed over it, and the held folder keeps it whole. Returns
/// whether it moved anything.
pub fn moveAsideIfNotFile(alloc: std.mem.Allocator, path: []const u8, held: []const u8) !bool {
    const stat = observe.lstat(path) orelse return false;
    if (stat.kind == .file or stat.kind == .sym_link) return false;
    try moveAside(alloc, path, held);
    return true;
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

/// Writes `bytes` to the single control file at `path` with `mode`, the accepted one, or removes the path when `bytes`
/// is null. The new file is a temporary one, private from its first byte, given `mode`, then renamed over the path: a
/// crash leaves the old file or the new one, a mode the agent set on the old file (000 leaves no write bit) never stops
/// the write, and a link put where the file belongs is replaced, never followed. A null `mode`, one fx never knew,
/// writes the file private.
pub fn writeFileAs(alloc: std.mem.Allocator, path: []const u8, bytes: ?[]const u8, mode: ?u32) !void {
    const text = bytes orelse return writeWhole(alloc, path, null);
    io_mod.e2eFailIfDurableMutationAttempted();
    const io = io_mod.getIo();
    if (std.Io.Dir.path.dirname(path)) |folder| try std.Io.Dir.cwd().createDirPath(io, folder);
    const temp_path = try alloc.print("{s}.tmp.{d}", .{ path, io_mod.nanoTimestamp() });
    defer alloc.free(temp_path);
    var file = try std.Io.Dir.createFileAbsolute(io, temp_path, .{ .exclusive = true, .permissions = .fromMode(record.private_file_mode) });
    var placed = false;
    // A temporary file this call made and could not rename is removed; when the removal fails, the next put-back of
    // the same path makes a new name, so nothing reads the old one.
    defer if (!placed) std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, text);
        try file.setPermissions(io, .fromMode(@intCast(mode orelse record.private_file_mode)));
        try file.sync(io);
    }
    try std.Io.Dir.renameAbsolute(temp_path, path, io);
    placed = true;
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

/// The text that puts the guarded keys of `now_bytes`, the file on disk, back to their values in `accepted_bytes`. When
/// nothing else in the file changed since the accepted version (the two compared as JSON values, the guarded keys put
/// back), it is `accepted_bytes` itself, so the person's file comes back byte for byte. Otherwise it is `now_bytes` with
/// only the guarded keys patched (`patchKeyValues`), so a change to any other key stays as it was written. An accepted
/// file that is not a JSON object comes back whole. error.InvalidControlFile when `now_bytes` is not a JSON object.
/// Memory belongs to `arena`.
pub fn restoredText(arena: std.mem.Allocator, item: items.Item, accepted_bytes: []const u8, now_bytes: []const u8) ![]const u8 {
    const accepted = parseObject(arena, accepted_bytes) catch |err| switch (err) {
        error.InvalidControlFile => return accepted_bytes,
        else => return err,
    };
    const values = try keyValues(arena, item, accepted_bytes, now_bytes);
    var restored = try parseObject(arena, now_bytes);
    try applyToValue(arena, &restored, values);
    if (try sameValue(arena, restored, accepted)) return accepted_bytes;
    return patchKeyValues(arena, now_bytes, accepted_bytes, values);
}

/// `text`, a JSON object, with `values` written into it in place: a value's text span replaced, a member removed with
/// its comma, or a member added after the last one in the object's own spacing. Every other byte stays: key order,
/// spacing, and the other values. A value set takes its text from `accepted_text` when that file has the key, else its
/// canonical form. A removal creates nothing, and drops the workspace entry or the `workspaces` object it empties when
/// its `drop_empty_*` says so. error.InvalidControlFile when `text` is not a JSON object, or when it cannot be patched
/// to exactly what the values say, as with a key written twice; the caller then writes the accepted file whole.
/// Memory belongs to `arena`.
pub fn patchKeyValues(arena: std.mem.Allocator, text: []const u8, accepted_text: ?[]const u8, values: []const KeyValue) ![]const u8 {
    var expected = try parseObject(arena, text);
    try applyToValue(arena, &expected, values);
    var out = text;
    for (values) |value| out = try patchOne(arena, out, accepted_text, value);
    const patched = try parseObject(arena, out);
    if (!try sameValue(arena, patched, expected)) return error.InvalidControlFile;
    return out;
}

/// Applies `values` to the JSON object in `bytes` (an empty object when null), for what loaders read; it is never
/// written to disk, where `restoredText` keeps the person's text. Returns the new text, owned by `arena`.
pub fn applyKeyValues(arena: std.mem.Allocator, bytes: ?[]const u8, values: []const KeyValue) ![]const u8 {
    var root: std.json.Value = if (bytes) |text| try parseObject(arena, text) else .{ .object = .empty };
    try applyToValue(arena, &root, values);
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

fn parseObject(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidControlFile,
    };
    if (root != .object) return error.InvalidControlFile;
    return root;
}

fn sameValue(arena: std.mem.Allocator, a: std.json.Value, b: std.json.Value) !bool {
    return std.mem.eql(u8, try keys.canonical(arena, a), try keys.canonical(arena, b));
}

/// Applies `values` to the JSON object `root`, as `patchKeyValues` does to its text.
fn applyToValue(arena: std.mem.Allocator, root: *std.json.Value, values: []const KeyValue) !void {
    for (values) |value| {
        if (value.value) |json| {
            const scope = if (value.workspace) |workspace| try workspaceObject(arena, &root.object, workspace) else &root.object;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidControlFile,
            };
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
}

fn workspaceObject(arena: std.mem.Allocator, root: *std.json.ObjectMap, workspace: []const u8) !*std.json.ObjectMap {
    const workspaces = try root.getOrPut(arena, "workspaces");
    if (!workspaces.found_existing or workspaces.value_ptr.* != .object) workspaces.value_ptr.* = .{ .object = .empty };
    const scope = try workspaces.value_ptr.object.getOrPut(arena, workspace);
    if (!scope.found_existing or scope.value_ptr.* != .object) scope.value_ptr.* = .{ .object = .empty };
    return &scope.value_ptr.object;
}

/// Writes one value into `text`. Each step scans the text again, so every offset it uses is the current text's.
fn patchOne(arena: std.mem.Allocator, text: []const u8, accepted_text: ?[]const u8, value: KeyValue) ![]const u8 {
    const root = try scanRoot(arena, text);
    if (value.value) |canonical_json| {
        const json = acceptedSpan(arena, accepted_text, value.workspace, value.key) orelse canonical_json;
        const workspace = value.workspace orelse return setMember(arena, text, root, value.key, json);
        const entry_json = try objectText(arena, value.key, json);
        const workspaces_at = try findMember(root, "workspaces") orelse
            return insertMember(arena, text, root, "workspaces", try objectText(arena, workspace, entry_json));
        const workspaces = try objectAt(arena, text, root.members[workspaces_at]) orelse
            return setMember(arena, text, root, "workspaces", try objectText(arena, workspace, entry_json));
        const entry_at = try findMember(workspaces, workspace) orelse return insertMember(arena, text, workspaces, workspace, entry_json);
        const entry = try objectAt(arena, text, workspaces.members[entry_at]) orelse return setMember(arena, text, workspaces, workspace, entry_json);
        return setMember(arena, text, entry, value.key, json);
    }
    const workspace = value.workspace orelse {
        const at = try findMember(root, value.key) orelse return text;
        return removeMember(arena, text, root, at);
    };
    const workspaces_at = try findMember(root, "workspaces") orelse return text;
    const workspaces = try objectAt(arena, text, root.members[workspaces_at]) orelse return text;
    const entry_at = try findMember(workspaces, workspace) orelse return text;
    const entry = try objectAt(arena, text, workspaces.members[entry_at]) orelse return text;
    const key_at = try findMember(entry, value.key) orelse return text;
    var out = try removeMember(arena, text, entry, key_at);
    if (entry.members.len > 1 or !value.drop_empty_workspace) return out;
    // Removing members keeps the order of the others, so the indexes found above still name them.
    const root_after = try scanRoot(arena, out);
    const workspaces_after = try objectAt(arena, out, root_after.members[workspaces_at]) orelse return error.InvalidControlFile;
    out = try removeMember(arena, out, workspaces_after, entry_at);
    if (workspaces_after.members.len > 1 or !value.drop_empty_workspaces) return out;
    return removeMember(arena, out, try scanRoot(arena, out), workspaces_at);
}

/// The text of `key`'s value in `accepted_text`, at the top level or in `workspaces[workspace]`, or null.
fn acceptedSpan(arena: std.mem.Allocator, accepted_text: ?[]const u8, workspace: ?[]const u8, key: []const u8) ?[]const u8 {
    const text = accepted_text orelse return null;
    var scope = scanRoot(arena, text) catch return null;
    if (workspace) |name| {
        const workspaces_at = (findMember(scope, "workspaces") catch return null) orelse return null;
        const workspaces = (objectAt(arena, text, scope.members[workspaces_at]) catch return null) orelse return null;
        const entry_at = (findMember(workspaces, name) catch return null) orelse return null;
        scope = (objectAt(arena, text, workspaces.members[entry_at]) catch return null) orelse return null;
    }
    const at = (findMember(scope, key) catch return null) orelse return null;
    return text[scope.members[at].value_start..scope.members[at].value_end];
}

/// One member of a JSON object in a text: offsets into that text.
const Member = struct {
    /// The key, decoded.
    name: []const u8,
    /// The key's opening quote.
    key_start: usize,
    /// One past the key's closing quote.
    key_end: usize,
    value_start: usize,
    value_end: usize,
};

const Object = struct {
    /// The `{`.
    open: usize,
    /// The `}`.
    close: usize,
    members: []const Member,
};

fn scanRoot(arena: std.mem.Allocator, text: []const u8) !Object {
    return scanObject(arena, text, skipSpace(text, 0));
}

/// The object that `member`'s value is, or null when the value is not an object.
fn objectAt(arena: std.mem.Allocator, text: []const u8, member: Member) !?Object {
    if (text[member.value_start] != '{') return null;
    return try scanObject(arena, text, member.value_start);
}

/// The members of the object whose `{` is at `open`. Nested values are skipped, not read.
fn scanObject(arena: std.mem.Allocator, text: []const u8, open: usize) !Object {
    if (open >= text.len or text[open] != '{') return error.InvalidControlFile;
    var members: std.ArrayList(Member) = .empty;
    var at = skipSpace(text, open + 1);
    if (at < text.len and text[at] == '}') return .{ .open = open, .close = at, .members = &.{} };
    while (true) {
        if (at >= text.len or text[at] != '"') return error.InvalidControlFile;
        const key_end = try skipString(text, at);
        const name = switch (std.json.parseFromSliceLeaky(std.json.Value, arena, text[at..key_end], .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidControlFile,
        }) {
            .string => |decoded| decoded,
            else => return error.InvalidControlFile,
        };
        var value_start = skipSpace(text, key_end);
        if (value_start >= text.len or text[value_start] != ':') return error.InvalidControlFile;
        value_start = skipSpace(text, value_start + 1);
        const value_end = try skipValue(text, value_start);
        try members.append(arena, .{ .name = name, .key_start = at, .key_end = key_end, .value_start = value_start, .value_end = value_end });
        at = skipSpace(text, value_end);
        if (at >= text.len) return error.InvalidControlFile;
        switch (text[at]) {
            ',' => at = skipSpace(text, at + 1),
            '}' => return .{ .open = open, .close = at, .members = members.items },
            else => return error.InvalidControlFile,
        }
    }
}

/// The index of the member named `name`. A key written twice cannot be patched to one meaning.
fn findMember(object: Object, name: []const u8) !?usize {
    var found: ?usize = null;
    for (object.members, 0..) |member, index| {
        if (!std.mem.eql(u8, member.name, name)) continue;
        if (found != null) return error.InvalidControlFile;
        found = index;
    }
    return found;
}

fn skipSpace(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len and std.mem.findScalar(u8, " \t\r\n", text[at]) != null) at += 1;
    return at;
}

/// One past the closing quote of the string that starts at `start`.
fn skipString(text: []const u8, start: usize) !usize {
    var at = start + 1;
    while (at < text.len) : (at += 1) {
        switch (text[at]) {
            '\\' => at += 1,
            '"' => return at + 1,
            else => {},
        }
    }
    return error.InvalidControlFile;
}

/// One past the value that starts at `start`. Objects and arrays are walked with a depth count, not recursion, so a
/// deeply nested value cannot run out of stack.
fn skipValue(text: []const u8, start: usize) !usize {
    if (start >= text.len) return error.InvalidControlFile;
    switch (text[start]) {
        '"' => return skipString(text, start),
        '{', '[' => {
            var depth: usize = 0;
            var at = start;
            while (at < text.len) {
                switch (text[at]) {
                    '"' => {
                        at = try skipString(text, at);
                        continue;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return at + 1;
                    },
                    else => {},
                }
                at += 1;
            }
            return error.InvalidControlFile;
        },
        else => {
            var at = start;
            while (at < text.len and std.mem.findScalar(u8, ",}] \t\r\n", text[at]) == null) at += 1;
            if (at == start) return error.InvalidControlFile;
            return at;
        },
    }
}

fn setMember(arena: std.mem.Allocator, text: []const u8, object: Object, key: []const u8, json: []const u8) ![]const u8 {
    const at = try findMember(object, key) orelse return insertMember(arena, text, object, key, json);
    const member = object.members[at];
    return splice(arena, text, member.value_start, member.value_end, &.{json});
}

/// Adds `"key": json` after the object's last member, with the spacing before its first key and after that key's
/// name; in an empty object, on its own line when the file has lines.
fn insertMember(arena: std.mem.Allocator, text: []const u8, object: Object, key: []const u8, json: []const u8) ![]const u8 {
    const name = try jsonString(arena, key);
    if (object.members.len > 0) {
        const first = object.members[0];
        const last = object.members[object.members.len - 1];
        const lead = text[object.open + 1 .. first.key_start];
        const colon = text[first.key_end..first.value_start];
        return splice(arena, text, last.value_end, last.value_end, &.{ ",", lead, name, colon, json });
    }
    if (std.mem.findScalar(u8, text, '\n') == null) return splice(arena, text, object.open + 1, object.close, &.{ name, ":", json });
    const line_start = if (std.mem.findScalarLast(u8, text[0..object.open], '\n')) |newline| newline + 1 else 0;
    const indent = text[line_start .. line_start + (skipSpace(text[0..object.open], line_start) - line_start)];
    return splice(arena, text, object.open + 1, object.close, &.{ "\n", indent, "  ", name, ": ", json, "\n", indent });
}

/// Removes member `at` with its comma, and the spacing that came before the next member; the last member of an
/// object takes the whole inside with it.
fn removeMember(arena: std.mem.Allocator, text: []const u8, object: Object, at: usize) ![]const u8 {
    const members = object.members;
    if (members.len == 1) return splice(arena, text, object.open + 1, object.close, &.{});
    if (at + 1 < members.len) return splice(arena, text, members[at].key_start, members[at + 1].key_start, &.{});
    return splice(arena, text, members[at - 1].value_end, members[at].value_end, &.{});
}

fn splice(arena: std.mem.Allocator, text: []const u8, start: usize, end: usize, parts: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, text[0..start]);
    for (parts) |part| try out.appendSlice(arena, part);
    try out.appendSlice(arena, text[end..]);
    return out.items;
}

fn objectText(arena: std.mem.Allocator, key: []const u8, json: []const u8) ![]const u8 {
    return arena.print("{{{s}:{s}}}", .{ try jsonString(arena, key), json });
}

fn jsonString(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

test "guarded keys go back to their accepted values and the person's other keys stay" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const accepted = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}";
    const now = "{\"theme\":\"light\",\"permission_mode\":\"full-access\",\"experimental\":{\"hooks\":true},\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"x\"],\"max_agent_steps\":4}}}";
    const text = try restoredText(arena, .settings, accepted, now);
    try std.testing.expectEqualStrings("{\"theme\":\"light\",\"permission_mode\":\"auto\",\"workspaces\":{\"/w\":{\"max_agent_steps\":4}}}", text);
    // Only guarded keys changed: the accepted bytes come back as they were.
    try std.testing.expectEqualStrings(accepted, try restoredText(arena, .settings, accepted, "{\n  \"permission_mode\": \"full-access\",\n  \"theme\": \"dark\"\n}\n"));
}

test "a put-back leaves the person's file as it was: a workspace entry it emptied goes, one the person had stays" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The agent's `fx mcp approve docs` adds the workspace's first guarded key, and it changed the theme too.
    const approved = "{\"theme\":\"light\",\n \"workspaces\": {\"/w\": {\"enabledMcpjsonServers\": [\"docs\"]}}}";
    const values = try keyValues(arena, .settings, "{\"theme\":\"dark\"}", approved);
    try std.testing.expect(values[0].drop_empty_workspace and values[0].drop_empty_workspaces);
    try std.testing.expectEqualStrings("{\"theme\":\"light\"}", try patchKeyValues(arena, approved, null, values));

    // The person's file had the workspace entry, empty, and another workspace's key: both stay.
    const accepted = "{\"workspaces\":{\"/w\":{},\"/v\":{\"max_agent_steps\":3}},\"theme\":\"dark\"}";
    const changed = "{\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"docs\"]},\"/v\":{\"max_agent_steps\":3}},\"theme\":\"light\"}";
    try std.testing.expectEqualStrings(
        "{\"workspaces\":{\"/w\":{},\"/v\":{\"max_agent_steps\":3}},\"theme\":\"light\"}",
        try patchKeyValues(arena, changed, accepted, try keyValues(arena, .settings, accepted, changed)),
    );

    // The entry goes, but `workspaces` stays: the accepted file had it, with another entry.
    const two = "{\"workspaces\":{\"/v\":{\"max_agent_steps\":3},\"/w\":{\"permission_mode\":\"full-access\"}},\"theme\":\"light\"}";
    try std.testing.expectEqualStrings(
        "{\"workspaces\":{\"/v\":{\"max_agent_steps\":3}},\"theme\":\"light\"}",
        try patchKeyValues(arena, two, null, try keyValues(arena, .settings, "{\"workspaces\":{\"/v\":{\"max_agent_steps\":3}}}", two)),
    );
}

test "the patcher writes nested workspace keys in place, keeps the file's spacing, and reads escaped strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = "/Users/example/a \"q\" \\ b";
    const now =
        \\{
        \\  "theme": "it said \"dark\" \\ \u0021",
        \\  "workspaces": {
        \\    "/Users/example/a \"q\" \\ b": {
        \\      "permission_mode": "full-access",
        \\      "note": "} , {"
        \\    }
        \\  }
        \\}
        \\
    ;
    const values = [_]KeyValue{
        .{ .workspace = workspace, .key = "permission_mode", .value = "\"auto\"" },
        .{ .workspace = workspace, .key = "max_agent_steps", .value = "3" },
        .{ .workspace = "/new", .key = "experimental", .value = "{\"hooks\":false}" },
        .{ .workspace = null, .key = "provider", .value = "\"gateway\"" },
    };
    try std.testing.expectEqualStrings(
        \\{
        \\  "theme": "it said \"dark\" \\ \u0021",
        \\  "workspaces": {
        \\    "/Users/example/a \"q\" \\ b": {
        \\      "permission_mode": "auto",
        \\      "note": "} , {",
        \\      "max_agent_steps": 3
        \\    },
        \\    "/new": {"experimental":{"hooks":false}}
        \\  },
        \\  "provider": "gateway"
        \\}
        \\
    , try patchKeyValues(arena, now, null, &values));

    // A key added to an empty object gets its own line in a file with lines, at the object's indent.
    try std.testing.expectEqualStrings(
        "{\n  \"workspaces\": {\n    \"/w\": {\n      \"permission_mode\": \"auto\"\n    }\n  }\n}",
        try patchKeyValues(arena, "{\n  \"workspaces\": {\n    \"/w\": {}\n  }\n}", null, &.{.{ .workspace = "/w", .key = "permission_mode", .value = "\"auto\"" }}),
    );
    // A value set takes the accepted file's own text for it.
    try std.testing.expectEqualStrings(
        "{\"experimental\": { \"hooks\" : false },\"theme\":\"light\"}",
        try patchKeyValues(arena, "{\"experimental\": {\"hooks\":true},\"theme\":\"light\"}", "{\"experimental\": { \"hooks\" : false }}", &.{.{ .workspace = null, .key = "experimental", .value = "{\"hooks\":false}" }}),
    );
    // Removing the first, a middle, and the last member keeps the commas right.
    try std.testing.expectEqualStrings(
        "{ \"b\": 2 }",
        try patchKeyValues(arena, "{ \"permission_mode\": \"yolo\", \"b\": 2, \"provider\": \"x\" }", null, &.{
            .{ .workspace = null, .key = "permission_mode", .value = null },
            .{ .workspace = null, .key = "provider", .value = null },
        }),
    );
}

test "a file the patcher cannot read or give one meaning is refused, so the caller writes the accepted file whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_]KeyValue{.{ .workspace = null, .key = "permission_mode", .value = "\"auto\"" }};
    for ([_][]const u8{ "{\"permission_mode\":\"full-acc", "not json", "[1,2]", "", "{\"permission_mode\":\"yolo\",\"permission_mode\":\"ask\"}" }) |text| {
        try std.testing.expectError(error.InvalidControlFile, patchKeyValues(arena, text, null, &values));
    }
    try std.testing.expectError(error.InvalidControlFile, restoredText(arena, .settings, "{}", "{\"permission_mode\":"));
    // An accepted file that is not JSON comes back whole.
    try std.testing.expectEqualStrings("not json", try restoredText(arena, .settings, "not json", "{\"permission_mode\":\"yolo\"}"));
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

test "a put-back writes the accepted bytes and mode over a file the agent left with no read or write bit, or a link" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const settings = try std.Io.Dir.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(settings);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "agent" });
    try tmp.dir.setFilePermissions(io, "settings.json", .fromMode(0o000), .{});
    try writeFileAs(alloc, settings, "{}", 0o640);
    try std.testing.expectEqual(@as(u32, 0o640), observe.modeOf((try tmp.dir.statFile(io, "settings.json", .{})).permissions));
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("{}", try tmp.dir.readFile(io, "settings.json", &buffer));

    // A link where the file belongs is replaced, and its target keeps its bytes.
    try tmp.dir.writeFile(io, .{ .sub_path = "target.json", .data = "elsewhere" });
    try tmp.dir.deleteFile(io, "settings.json");
    try tmp.dir.symLink(io, "target.json", "settings.json", .{});
    try writeFileAs(alloc, settings, "{}", null);
    try std.testing.expectEqual(std.Io.File.Kind.file, observe.lstat(settings).?.kind);
    try std.testing.expectEqual(@as(u32, record.private_file_mode), observe.modeOf((try tmp.dir.statFile(io, "settings.json", .{})).permissions));
    try std.testing.expectEqualStrings("elsewhere", try tmp.dir.readFile(io, "target.json", &buffer));
}

test "a directory where a control file belongs is moved aside whole, and a file or a link stays for the write" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const settings = try std.Io.Dir.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(settings);
    const held = try heldPath(alloc, root, 1, "settings.json");
    defer alloc.free(held);
    try tmp.dir.createDirPath(io, "settings.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json/inside", .data = "agent" });
    try std.testing.expect(try moveAsideIfNotFile(alloc, settings, held));
    try std.testing.expect(observe.lstat(settings) == null);
    var buffer: [16]u8 = undefined;
    var moved = try std.Io.Dir.cwd().openDir(io, held, .{});
    defer moved.close(io);
    try std.testing.expectEqualStrings("agent", try moved.readFile(io, "inside", &buffer));
    try writeFileAs(alloc, settings, "{}", 0o640);
    try std.testing.expect(!try moveAsideIfNotFile(alloc, settings, held));
}
