//! `~/.fx/mcp.json` and `.fx/mcp.json` edited in place. `add` and
//! `remove` change one entry of the file's JSON tree, so keys fx doesn't
//! know, the other top-level keys, the order, the spelling, and the text of
//! numbers all stay as written. `update` writes only what fx's own reader
//! then loads, and never a profile whose servers key looks misspelled
//! (`tests/tla/mcp_host/ConfigEdit.tla` `AddedIsLoaded`, `NoRewriteOfMisspelled`).

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const project_config = @import("../mcp/project_config.zig");
const workspace_config = @import("../mcp/workspace_config.zig");
const json_depth = @import("../shared/json_depth.zig");

const Allocator = std.mem.Allocator;
const json = std.json;

/// Which file is edited: the profile reads `mcp` or `mcpServers`, a
/// project's `.fx/mcp.json` only `mcpServers`.
pub const File = enum { profile, project };

pub const Pair = struct { key: []const u8, value: []const u8 };

pub const Entry = union(enum) {
    stdio: struct { command: []const u8, args: []const []const u8 = &.{}, env: []const Pair = &.{} },
    http: struct { url: []const u8, headers: []const Pair = &.{} },
};

pub const Error = Allocator.Error || error{
    /// The file isn't JSON, or repeats a key.
    Unreadable,
    /// The file's top level, or its server list, isn't an object.
    NotAnObject,
    /// A profile with both `mcp` and `mcpServers`.
    BothKeys,
    /// `add`: the name is already in the file.
    Exists,
    /// The file nests objects and arrays deeper than `json_depth.max_depth`.
    TooDeep,
};

/// An edit writes the whole file back with `std.json.Stringify`, which aborts from 257 levels in a
/// safe build (a `{}` or `[]` is one level, as in `json_depth`), so a file past the shared limit is refused before it is parsed
/// (`tests/tla/mcp_host/ConfigEdit.tla` `NoWriteOfDeep`). Reading such a file is not limited.
fn requireShallow(text: []const u8) error{TooDeep}!void {
    if (json_depth.exceeds(text)) return error.TooDeep;
}

/// The file with `name` added. `text` is null when the file doesn't exist yet.
pub fn add(alloc: Allocator, file: File, text: ?[]const u8, name: []const u8, entry: Entry) Error![]u8 {
    if (text) |t| try requireShallow(t);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try parse(a, text);
    const servers = (try serversOf(a, file, &root, true)).?;
    if (servers.contains(name)) return error.Exists;
    try servers.put(a, name, try entryValue(a, entry));
    return render(alloc, root);
}

pub const Removed = struct {
    text: []u8,
    /// The entry's `url`, which keys an HTTP server's token.
    url: ?[]u8,

    pub fn deinit(r: *Removed, alloc: Allocator) void {
        alloc.free(r.text);
        if (r.url) |url| alloc.free(url);
        r.* = undefined;
    }
};

/// The file without `name`, or null when `name` isn't in it.
pub fn remove(alloc: Allocator, file: File, text: []const u8, name: []const u8) Error!?Removed {
    try requireShallow(text);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try parse(a, text);
    const servers = (try serversOf(a, file, &root, false)) orelse return null;
    const old = servers.get(name) orelse return null;
    const url: ?[]u8 = if (old == .object) if (old.object.get("url")) |u| switch (u) {
        .string => |s| try alloc.dupe(u8, s),
        else => null,
    } else null else null;
    errdefer if (url) |u| alloc.free(u);
    _ = servers.orderedRemove(name);
    return .{ .text = try render(alloc, root), .url = url };
}

/// Whether the file defines `name`; false for a file that can't be read.
pub fn has(alloc: Allocator, file: File, text: []const u8, name: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var root = parse(arena.allocator(), text) catch return false;
    const servers = (serversOf(arena.allocator(), file, &root, false) catch return false) orelse return false;
    return servers.contains(name);
}

pub const Change = union(enum) {
    add: struct { name: []const u8, entry: Entry },
    remove: []const u8,
};

pub const Updated = union(enum) {
    added,
    /// The removed entry's `url`, owned by the caller's allocator.
    removed: ?[]u8,
    missing,
    /// Nothing was written.
    refused: Refusal,
};

/// Why an edit isn't made. None carries an entry's URL or headers: each holds
/// bounded text, or nothing.
pub const Refusal = union(enum) {
    /// The reader would skip the new entry.
    entry: project_config.EntryProblem,
    /// The profile has a key that looks like a misspelling of its servers key.
    misspelled: project_config.MisspelledKey,
    /// The file, written back, would be larger than `max_read_bytes`, so fx
    /// could no longer read it. An edit writes the whole file indented, so
    /// even a remove can make a compact file larger.
    too_large,
};

/// Whether adding `name` to `file`, which held `before` and would hold `after`,
/// is refused: the profile's servers key looks misspelled, the reader would
/// skip the new entry, or `after` is larger than `read` takes. Null for a file
/// the reader loads the entry from. It runs the reader on the text as it will
/// be written, so the rules stay the reader's.
fn refusalOf(alloc: Allocator, file: File, before: ?[]const u8, after: []const u8, name: []const u8) Allocator.Error!?Refusal {
    if (file == .profile) {
        if (try misspelledIn(alloc, file, before)) |key| return .{ .misspelled = key };
    }
    if (try project_config.entryProblemIn(alloc, file == .profile, after, name)) |problem| return .{ .entry = problem };
    if (after.len > max_read_bytes) return .too_large;
    return null;
}

/// The profile's misspelled servers key, found by reading every key; null for
/// `.fx/mcp.json`, whose keys fx doesn't check, and for a file that isn't there.
fn misspelledIn(alloc: Allocator, file: File, text: ?[]const u8) Allocator.Error!?project_config.MisspelledKey {
    if (file != .profile) return null;
    return project_config.misspelledKey(alloc, text orelse return null);
}

/// Applies `change` to the file at `path`. Every MCP config write holds the
/// profile's lock, next to `profile_path`, so two fx processes can't lose
/// each other's change. The reader's check reads the file under that lock, as
/// it is then, so a key that appears between two commands is found by the
/// next one. A refused change writes nothing.
pub fn update(alloc: Allocator, profile_path: []const u8, file: File, path: []const u8, change: Change) !Updated {
    var lock = try lockProfile(profile_path);
    defer lock.release();
    var target = try Target.open(file, path);
    defer target.close();
    const text = try target.text(alloc);
    defer if (text) |t| alloc.free(t);
    switch (change) {
        .add => |a| {
            const next = try add(alloc, file, text, a.name, a.entry);
            defer alloc.free(next);
            if (try refusalOf(alloc, file, text, next, a.name)) |refusal| return .{ .refused = refusal };
            try target.replace(alloc, next);
            return .added;
        },
        .remove => |name| {
            const removed = (try remove(alloc, file, text orelse return .missing, name)) orelse return .missing;
            defer alloc.free(removed.text);
            errdefer if (removed.url) |u| alloc.free(u);
            if (try misspelledIn(alloc, file, text)) |key| {
                if (removed.url) |u| alloc.free(u);
                return .{ .refused = .{ .misspelled = key } };
            }
            if (removed.text.len > max_read_bytes) {
                if (removed.url) |u| alloc.free(u);
                return .{ .refused = .too_large };
            }
            try target.replace(alloc, removed.text);
            return .{ .removed = removed.url };
        },
    }
}

/// The most of an MCP config file `read` takes, and the most an edit writes:
/// a file of exactly this size is read, and a larger one fails with
/// StreamTooLong. It is the `.fx/mcp.json` reader's own limit.
pub const max_read_bytes: usize = workspace_config.max_config_bytes;

/// The file's text, or null when it doesn't exist; owned by `alloc`. A path
/// that isn't a regular file, such as a fifo, fails with DurablePathUnsafe
/// instead of waiting for a writer.
pub fn read(alloc: Allocator, path: []const u8) !?[]u8 {
    return readIn(alloc, std.Io.Dir.cwd(), path);
}

/// `read` of `sub_path` in `dir`.
fn readIn(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8) !?[]u8 {
    var f = io_mod.openExistingReadOnlyRegularFile(dir, sub_path, .follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer f.close(io_mod.getIo());
    // readFileToEndPassingCancel refuses a file of its limit or more.
    return try io_mod.readFileToEndPassingCancel(alloc, &f, max_read_bytes + 1);
}

const profile_lock_deadline_ms: u64 = 2_000;

/// The lock every MCP config write holds, in the profile directory.
pub fn lockProfile(profile_path: []const u8) !io_mod.TimedAdvisoryLock {
    var dir = try profileDir(profile_path);
    defer dir.close();
    return io_mod.acquireTimedAdvisoryLock(&dir, "mcp.lock", profile_lock_deadline_ms);
}

/// Replaces the profile file durably, readable only by its owner.
pub fn replaceProfile(alloc: Allocator, profile_path: []const u8, text: []const u8) !void {
    var dir = try profileDir(profile_path);
    defer dir.close();
    try io_mod.durableReplaceVerified(alloc, &dir, std.Io.Dir.path.basename(profile_path), text);
}

fn profileDir(profile_path: []const u8) !io_mod.VerifiedDir {
    const parent = std.Io.Dir.path.dirname(profile_path) orelse return error.McpConfigPathInvalid;
    const grandparent = std.Io.Dir.path.dirname(parent) orelse return error.McpConfigPathInvalid;
    var enclosing = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), grandparent, .{ .iterate = true }),
    };
    defer enclosing.close();
    return io_mod.openOrCreateVerifiedPrivateDir(&enclosing, std.Io.Dir.path.basename(parent));
}

fn write(alloc: Allocator, file: File, path: []const u8, text: []const u8) !void {
    var target = try Target.open(file, path);
    defer target.close();
    try target.replace(alloc, text);
}

/// Where one edit reads and writes, open for the whole edit. The profile file
/// is named by its path, since its own replace checks its folder. A project's
/// `mcp.json` is named in its `.fx` folder, which stays open from the read to
/// the write, so a person who swaps the folder for a link meanwhile can move
/// neither the read nor the write outside the project.
const Target = struct {
    file: File,
    path: []const u8,
    /// The project's `.fx` folder, or null while it doesn't exist.
    folder: ?std.Io.Dir = null,

    fn open(file: File, path: []const u8) !Target {
        return .{ .file = file, .path = path, .folder = if (file == .project) try openProjectFolder(path, .existing) else null };
    }

    fn close(self: *Target) void {
        if (self.folder) |*folder| folder.close(io_mod.getIo());
        self.folder = null;
    }

    fn text(self: *const Target, alloc: Allocator) !?[]u8 {
        return switch (self.file) {
            .profile => read(alloc, self.path),
            .project => readIn(alloc, self.folder orelse return null, std.Io.Dir.path.basename(self.path)),
        };
    }

    fn replace(self: *Target, alloc: Allocator, bytes: []const u8) !void {
        switch (self.file) {
            .profile => try replaceProfile(alloc, self.path, bytes),
            .project => {
                if (self.folder == null) self.folder = try openProjectFolder(self.path, .create);
                try replaceProjectFile(self.folder.?, std.Io.Dir.path.basename(self.path), bytes);
            },
        }
    }
};

/// Opens the `.fx` folder of the project file at `path` without following a
/// link: a linked `.fx` is refused, as the reader refuses it, since following
/// it could reach outside the project. With `.create`, a missing folder is made
/// first; with `.existing`, a missing folder gives null.
fn openProjectFolder(path: []const u8, mode: enum { existing, create }) !?std.Io.Dir {
    const io = io_mod.getIo();
    const folder_path = std.Io.Dir.path.dirname(path) orelse return error.McpConfigPathInvalid;
    const root_path = std.Io.Dir.path.dirname(folder_path) orelse return error.McpConfigPathInvalid;
    const name = std.Io.Dir.path.basename(folder_path);
    var root = try std.Io.Dir.openDirAbsolute(io, root_path, .{});
    defer root.close(io);
    if (mode == .create) root.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return root.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (mode == .existing) null else err,
        error.SymLinkLoop, error.NotDir => {
            const stat = try io_mod.statFile(root, name, .{ .follow_symlinks = false });
            return if (stat.kind == .sym_link) error.Linked else error.NotDir;
        },
        else => err,
    };
}

/// Replaces the file `name` in the project's open `.fx` folder. The file is
/// shared, so it keeps its mode, and every step names it in that folder.
fn replaceProjectFile(folder: std.Io.Dir, name: []const u8, text: []const u8) !void {
    io_mod.e2eFailIfDurableMutationAttempted();
    const io = io_mod.getIo();
    var permissions: std.Io.File.Permissions = .default_file;
    // A link isn't replaced, which forks the file it points to, nor
    // followed, which could write outside the project.
    // The profile's own replace refuses one too.
    if (io_mod.statFile(folder, name, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .sym_link or stat.nlink > 1) return error.Linked;
        if (stat.kind == .file) {
            if (stat.permissions.toMode() & 0o222 == 0) return error.AccessDenied;
            permissions = stat.permissions;
        }
    } else |err| if (err != error.FileNotFound) return err;
    var atomic = try folder.createFileAtomic(io, name, .{ .permissions = permissions, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn parse(a: Allocator, text: ?[]const u8) Error!json.Value {
    const t = text orelse return .{ .object = .empty };
    if (std.mem.trim(u8, t, " \t\r\n").len == 0) return .{ .object = .empty };
    return json.parseFromSliceLeaky(json.Value, a, t, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

fn serversOf(a: Allocator, file: File, root: *json.Value, create: bool) Error!?*json.ObjectMap {
    if (root.* != .object) return error.NotAnObject;
    const top = &root.object;
    const current = top.getPtr("mcpServers");
    const old = if (file == .profile) top.getPtr("mcp") else null;
    if (current != null and old != null) return error.BothKeys;
    const value = current orelse old orelse {
        if (!create) return null;
        try top.put(a, "mcpServers", .{ .object = .empty });
        return &top.getPtr("mcpServers").?.object;
    };
    if (value.* != .object) return error.NotAnObject;
    return &value.object;
}

fn entryValue(a: Allocator, entry: Entry) Allocator.Error!json.Value {
    var object: json.ObjectMap = .empty;
    switch (entry) {
        .stdio => |s| {
            try object.put(a, "command", .{ .string = s.command });
            if (s.args.len > 0) {
                var args: json.Array = .init(a);
                for (s.args) |arg| try args.append(.{ .string = arg });
                try object.put(a, "args", .{ .array = args });
            }
            if (s.env.len > 0) try object.put(a, "env", try pairs(a, s.env));
        },
        .http => |h| {
            try object.put(a, "type", .{ .string = "http" });
            try object.put(a, "url", .{ .string = h.url });
            if (h.headers.len > 0) try object.put(a, "headers", try pairs(a, h.headers));
        },
    }
    return .{ .object = object };
}

fn pairs(a: Allocator, list: []const Pair) Allocator.Error!json.Value {
    var object: json.ObjectMap = .empty;
    for (list) |p| try object.put(a, p.key, .{ .string = p.value });
    return .{ .object = object };
}

fn render(alloc: Allocator, root: json.Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const testing = std.testing;

test "add keeps every key it doesn't know, in order, with numbers as written" {
    const before =
        \\{"theme":"dark","mcpServers":{"a":{"command":"x","environment":{"K":"v"},"startup_timeout_ms":1.50,"extra":[1,2]}},"zz":true}
    ;
    const after = try add(testing.allocator, .profile, before, "web", .{ .http = .{ .url = "https://mcp.example/mcp", .headers = &.{.{ .key = "X-Key", .value = "${KEY}" }} } });
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(
        \\{
        \\  "theme": "dark",
        \\  "mcpServers": {
        \\    "a": {
        \\      "command": "x",
        \\      "environment": {
        \\        "K": "v"
        \\      },
        \\      "startup_timeout_ms": 1.50,
        \\      "extra": [
        \\        1,
        \\        2
        \\      ]
        \\    },
        \\    "web": {
        \\      "type": "http",
        \\      "url": "https://mcp.example/mcp",
        \\      "headers": {
        \\        "X-Key": "${KEY}"
        \\      }
        \\    }
        \\  },
        \\  "zz": true
        \\}
        \\
    , after);
}

test "add writes a stdio server, into a new file under mcpServers" {
    const after = try add(testing.allocator, .project, null, "local", .{ .stdio = .{ .command = "node", .args = &.{ "server.js", "--x" }, .env = &.{.{ .key = "A", .value = "1" }} } });
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(
        \\{
        \\  "mcpServers": {
        \\    "local": {
        \\      "command": "node",
        \\      "args": [
        \\        "server.js",
        \\        "--x"
        \\      ],
        \\      "env": {
        \\        "A": "1"
        \\      }
        \\    }
        \\  }
        \\}
        \\
    , after);
}

test "an older profile keeps its mcp key; a project file never uses it" {
    const old_profile = "{\"mcp\":{\"a\":{\"command\":\"x\"}}}";
    const profile = try add(testing.allocator, .profile, old_profile, "b", .{ .stdio = .{ .command = "y" } });
    defer testing.allocator.free(profile);
    try testing.expect(std.mem.find(u8, profile, "\"mcpServers\"") == null);
    try testing.expect(has(testing.allocator, .profile, profile, "b"));

    const project = try add(testing.allocator, .project, old_profile, "b", .{ .stdio = .{ .command = "y" } });
    defer testing.allocator.free(project);
    try testing.expect(has(testing.allocator, .project, project, "b"));
    try testing.expect(!has(testing.allocator, .project, project, "a"));
    try testing.expect(std.mem.find(u8, project, "\"mcp\": {") != null);
}

test "add refuses what it can't edit safely" {
    const a = testing.allocator;
    const entry: Entry = .{ .stdio = .{ .command = "y" } };
    try testing.expectError(error.Exists, add(a, .profile, "{\"mcpServers\":{\"b\":{}}}", "b", entry));
    try testing.expectError(error.BothKeys, add(a, .profile, "{\"mcp\":{},\"mcpServers\":{}}", "b", entry));
    try testing.expectError(error.Unreadable, add(a, .profile, "{\"mcpServers\":{},\"mcpServers\":{}}", "b", entry));
    try testing.expectError(error.Unreadable, add(a, .profile, "{nope", "b", entry));
    try testing.expectError(error.NotAnObject, add(a, .profile, "[]", "b", entry));
    try testing.expectError(error.NotAnObject, add(a, .profile, "{\"mcpServers\":[]}", "b", entry));
    const blank = try add(a, .profile, " \n", "b", entry);
    defer a.free(blank);
    try testing.expect(has(a, .profile, blank, "b"));
}

/// A config file with the server `a` and an unrelated key that nests `levels` arrays,
/// so the file is `levels + 1` deep.
fn nestedFile(a: Allocator, levels: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"notes\":");
    try out.appendNTimes(a, '[', levels);
    try out.appendNTimes(a, ']', levels);
    try out.append(a, '}');
    return out.toOwnedSlice(a);
}

test "add and remove edit a file at the nesting limit and refuse one past it, whatever its size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry: Entry = .{ .stdio = .{ .command = "y" } };
    const at_limit = try nestedFile(a, json_depth.max_depth - 1);
    // `std.json.Stringify` aborts from 257 levels; 100,000 is far past anything it could hold.
    const past_limit = [_]usize{ json_depth.max_depth, 256, 300, 100_000 };
    for ([_]File{ .profile, .project }) |file| {
        const added = try add(a, file, at_limit, "web", entry);
        try testing.expect(has(a, file, added, "web"));
        const removed = (try remove(a, file, at_limit, "a")).?;
        try testing.expect(!has(a, file, removed.text, "a"));
        for (past_limit) |levels| {
            const deep = try nestedFile(a, levels);
            try testing.expectError(error.TooDeep, add(a, file, deep, "web", entry));
            try testing.expectError(error.TooDeep, remove(a, file, deep, "a"));
            // A read still finds the server, so a remove of it says why it won't edit the file.
            try testing.expect(has(a, file, deep, "a"));
        }
    }
}

test "update leaves a file nested past the limit as it was" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(profile);
    const project = try std.Io.Dir.path.join(alloc, &.{ home, "workspace", project_config.project_file });
    defer alloc.free(project);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const deep = try nestedFile(alloc, 300);
    defer alloc.free(deep);

    for ([_]File{ .profile, .project }) |file| {
        const path = if (file == .profile) profile else project;
        try write(alloc, file, path, deep);
        try testing.expectError(error.TooDeep, update(alloc, profile, file, path, .{ .add = .{ .name = "web", .entry = good_entry } }));
        try testing.expectError(error.TooDeep, update(alloc, profile, file, path, .{ .remove = "a" }));
        const same = (try read(alloc, path)).?;
        defer alloc.free(same);
        try testing.expectEqualStrings(deep, same);
    }
}

test "remove drops one entry, keeps the rest in order, and returns its url" {
    const a = testing.allocator;
    const before = "{\"x\":1,\"mcpServers\":{\"a\":{\"command\":\"x\"},\"web\":{\"type\":\"http\",\"url\":\"https://w/mcp\"},\"c\":{\"command\":\"z\"}}}";
    var removed = (try remove(a, .profile, before, "web")).?;
    defer removed.deinit(a);
    try testing.expectEqualStrings("https://w/mcp", removed.url.?);
    try testing.expect(!has(a, .profile, removed.text, "web"));
    const order_a = std.mem.find(u8, removed.text, "\"a\"").?;
    const order_c = std.mem.find(u8, removed.text, "\"c\"").?;
    try testing.expect(order_a < order_c);
    try testing.expect(std.mem.find(u8, removed.text, "\"x\": 1") != null);

    var stdio = (try remove(a, .profile, before, "a")).?;
    defer stdio.deinit(a);
    try testing.expect(stdio.url == null);
    try testing.expect(try remove(a, .profile, before, "missing") == null);
    try testing.expect(try remove(a, .project, "{\"mcp\":{\"a\":{}}}", "a") == null);
}

test "a linked config file is never edited, whether a symlink or a hard link" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shared.json", .data = "{}" });
    try tmp.dir.symLink(io, "shared.json", "soft.json", .{});
    try tmp.dir.hardLink("shared.json", tmp.dir, "hard.json", io, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.json", .data = "{}" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const Case = struct { name: []const u8, want: enum { linked, written, no_dir } };
    for ([_]Case{
        .{ .name = "soft.json", .want = .linked },
        .{ .name = "hard.json", .want = .linked },
        .{ .name = "plain.json", .want = .written },
        .{ .name = "missing.json", .want = .written },
        .{ .name = "no-dir/.fx/mcp.json", .want = .no_dir },
    }) |case| {
        const path = try std.Io.Dir.path.join(alloc, &.{ root, case.name });
        defer alloc.free(path);
        const text = "{\"mcpServers\":{}}";
        switch (case.want) {
            .linked => try testing.expectError(error.Linked, write(alloc, .project, path, text)),
            .written => {
                try write(alloc, .project, path, text);
                const got = try tmp.dir.readFileAlloc(io, case.name, alloc, .limited(64));
                defer alloc.free(got);
                try testing.expectEqualStrings(text, got);
            },
            .no_dir => try testing.expectError(error.FileNotFound, write(alloc, .project, path, text)),
        }
    }
    // The file the links point to is as it was.
    const shared = try tmp.dir.readFileAlloc(io, "shared.json", alloc, .limited(64));
    defer alloc.free(shared);
    try testing.expectEqualStrings("{}", shared);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "read returns a file's text, follows a symlink, and refuses a fifo without blocking" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.json", .data = "{\"mcp\":{}}" });
    try tmp.dir.symLink(io, "plain.json", "soft.json", .{});
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    for ([_][]const u8{ "plain.json", "soft.json" }) |name| {
        const path = try std.Io.Dir.path.join(alloc, &.{ root, name });
        defer alloc.free(path);
        const text = (try read(alloc, path)).?;
        defer alloc.free(text);
        try testing.expectEqualStrings("{\"mcp\":{}}", text);
    }

    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing.json" });
    defer alloc.free(missing);
    try testing.expect(try read(alloc, missing) == null);

    // Opening a fifo for reading waits for a writer that never comes.
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fifo = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ root, "fifo.json" }, 0);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try testing.expectError(error.DurablePathUnsafe, read(alloc, fifo));
}

test "read takes a file of exactly max_read_bytes and refuses one byte more" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const data = try alloc.alloc(u8, max_read_bytes + 1);
    defer alloc.free(data);
    @memset(data, ' ');

    try tmp.dir.writeFile(io, .{ .sub_path = "limit.json", .data = data[0..max_read_bytes] });
    const at_limit = try std.Io.Dir.path.join(alloc, &.{ root, "limit.json" });
    defer alloc.free(at_limit);
    const text = (try read(alloc, at_limit)).?;
    defer alloc.free(text);
    try testing.expectEqual(max_read_bytes, text.len);

    try tmp.dir.writeFile(io, .{ .sub_path = "over.json", .data = data });
    const over = try std.Io.Dir.path.join(alloc, &.{ root, "over.json" });
    defer alloc.free(over);
    try testing.expectError(error.StreamTooLong, read(alloc, over));
}

test "the profile is replaced durably: a held descriptor keeps the old file, the new one is private, and nothing else is left" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const original = "{\"mcp\":{\"stale\":{\"command\":\"echo\"}}}";
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = original });
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mcp.json");
    defer alloc.free(path);

    var fx_dir = try tmp.dir.openDir(io, "home/.fx", .{ .iterate = true });
    defer fx_dir.close(io);

    // Seed a group-readable mode so the 0600 assertion below cannot pass just
    // because the developer's umask already produced it.
    {
        var seed = try fx_dir.openFile(io, "mcp.json", .{ .mode = .read_write });
        defer seed.close(io);
        try seed.setPermissions(io, std.Io.File.Permissions.fromMode(0o644));
    }

    // Hold the pre-save file open. A rename-over leaves this descriptor on the
    // old, unlinked inode; an in-place truncate would empty it instead, which
    // is the failure this save must not have.
    var held = try fx_dir.openFile(io, "mcp.json", .{});
    defer held.close(io);

    const text = "{\"mcpServers\":{}}";
    try write(alloc, .profile, path, text);

    const held_stat = try held.stat(io);
    try testing.expectEqual(@as(u64, 0), held_stat.nlink);
    const held_bytes = try io_mod.readFileToEnd(alloc, &held, 4096);
    defer alloc.free(held_bytes);
    try testing.expectEqualStrings(original, held_bytes);

    const written = try tmp.dir.readFileAlloc(io, "home/.fx/mcp.json", alloc, .limited(256));
    defer alloc.free(written);
    try testing.expectEqualStrings(text, written);

    const stat = try fx_dir.statFile(io, "mcp.json", .{ .follow_symlinks = false });
    try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);

    var it = fx_dir.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |entry| {
        entries += 1;
        try testing.expectEqualStrings("mcp.json", entry.name);
    }
    try testing.expectEqual(@as(usize, 1), entries);
}

test "a symlinked profile is refused, and the file it points to is left as it was" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const external = "{\"mcp\":{\"fs\":{\"command\":\"node\"}}}";
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/external.json", .data = external });
    const external_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/external.json");
    defer alloc.free(external_path);
    try tmp.dir.symLink(io, external_path, "home/.fx/mcp.json", .{ .is_directory = false });

    const path = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(external_path).?, ".fx", "mcp.json" });
    defer alloc.free(path);

    // The durable helper refuses a target that is not a plain private file, so
    // a symlinked config fails the save rather than writing through the link.
    try testing.expectError(error.DurablePathUnsafe, write(alloc, .profile, path, "{\"mcpServers\":{}}"));

    const untouched = try tmp.dir.readFileAlloc(io, "home/external.json", alloc, .limited(256));
    defer alloc.free(untouched);
    try testing.expectEqualStrings(external, untouched);
}

test "the profile's first write creates ~/.fx readable only by its owner" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(path);
    try write(alloc, .profile, path, "{\"mcpServers\":{}}");
    const dir = try tmp.dir.statFile(io, ".fx", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir.permissions.toMode() & 0o777);
    const file = try tmp.dir.statFile(io, ".fx/mcp.json", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), file.permissions.toMode() & 0o777);
}

const bad_entry: Entry = .{ .http = .{ .url = "http://example.com/mcp" } };
const good_entry: Entry = .{ .http = .{ .url = "https://mcp.example/mcp" } };
const authorized: Entry = .{ .http = .{ .url = "https://mcp.example/mcp", .headers = &.{.{ .key = "authorization", .value = "Bearer x" }} } };

/// The entry problem an `update` refused with, or a failed test: an edit that wasn't refused,
/// or was refused for a key, reads as a failure the test names, not a crash.
fn refusedEntry(updated: Updated) !project_config.EntryProblem {
    switch (updated) {
        .refused => |refusal| switch (refusal) {
            .entry => |problem| return problem,
            .misspelled, .too_large => {},
        },
        else => {},
    }
    return error.TestUnexpectedResult;
}

/// The misspelled key an `update` refused with, or a failed test.
fn refusedKey(updated: Updated) !project_config.MisspelledKey {
    switch (updated) {
        .refused => |refusal| switch (refusal) {
            .misspelled => |key| return key,
            .entry, .too_large => {},
        },
        else => {},
    }
    return error.TestUnexpectedResult;
}

test "update writes what the reader loads, and a refused change writes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(profile);
    const project = try std.Io.Dir.path.join(alloc, &.{ home, "workspace", project_config.project_file });
    defer alloc.free(project);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    // A missing profile stays missing when the first add is refused.
    const refused = try update(alloc, profile, .profile, profile, .{ .add = .{ .name = "web", .entry = bad_entry } });
    try testing.expectEqual(project_config.EntryProblem.url_insecure, try refusedEntry(refused));
    try testing.expect(try read(alloc, profile) == null);

    const added = try update(alloc, profile, .profile, profile, .{ .add = .{ .name = "web", .entry = good_entry } });
    try testing.expect(added == .added);
    const before = (try read(alloc, profile)).?;
    defer alloc.free(before);

    // An Authorization header is the profile's to refuse and .fx/mcp.json's to take.
    const auth = try update(alloc, profile, .profile, profile, .{ .add = .{ .name = "authd", .entry = authorized } });
    try testing.expectEqual(project_config.EntryProblem.authorization, try refusedEntry(auth));
    try testing.expect(try update(alloc, profile, .project, project, .{ .add = .{ .name = "authd", .entry = authorized } }) == .added);
    const after = (try read(alloc, profile)).?;
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
}

test "update edits a file of exactly max_read_bytes, and refuses an edit that would make it larger" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(profile);
    const project = try std.Io.Dir.path.join(alloc, &.{ home, "workspace", project_config.project_file });
    defer alloc.free(project);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const head = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"pad\":\"";
    const full = try alloc.alloc(u8, max_read_bytes);
    defer alloc.free(full);
    @memcpy(full[0..head.len], head);
    @memset(full[head.len .. full.len - 2], 'x');
    @memcpy(full[full.len - 2 ..], "\"}");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.fx/mcp.json", .data = full });

    const grown = try update(alloc, profile, .project, project, .{ .add = .{ .name = "web", .entry = good_entry } });
    try testing.expect(grown == .refused and grown.refused == .too_large);
    const same = (try read(alloc, project)).?;
    defer alloc.free(same);
    try testing.expectEqualStrings(full, same);

    switch (try update(alloc, profile, .project, project, .{ .remove = "a" })) {
        .removed => |url| try testing.expect(url == null),
        else => return error.TestUnexpectedResult,
    }
    const smaller = (try read(alloc, project)).?;
    defer alloc.free(smaller);
    try testing.expect(smaller.len < max_read_bytes);

    // Written back indented, a compact file under the limit grows past it, so
    // even a remove is refused and writes nothing. The entry has a URL, so the
    // refusal frees the URL the remove took out.
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(alloc);
    try compact.appendSlice(alloc, "{\"mcpServers\":{\"a\":{\"type\":\"http\",\"url\":\"https://a.example/mcp\"},\"b\":{\"command\":\"x\"}},\"pad\":[0");
    while (compact.items.len < max_read_bytes / 2) try compact.appendSlice(alloc, ",0");
    try compact.appendSlice(alloc, "]}");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.fx/mcp.json", .data = compact.items });
    const kept = try update(alloc, profile, .project, project, .{ .remove = "a" });
    try testing.expect(kept == .refused and kept.refused == .too_large);
    const unchanged = (try read(alloc, project)).?;
    defer alloc.free(unchanged);
    try testing.expectEqualStrings(compact.items, unchanged);
}

test "update writes an add whose result is exactly max_read_bytes, and refuses one a byte larger" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(profile);
    const project = try std.Io.Dir.path.join(alloc, &.{ home, "workspace", project_config.project_file });
    defer alloc.free(project);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    // The written file grows byte for byte with the pad, so one dry render
    // finds the pad whose add lands exactly on the limit.
    const head = "{\"mcpServers\":{},\"pad\":\"";
    const probe = try add(alloc, .project, head ++ "\"}", "web", good_entry);
    defer alloc.free(probe);
    const pad = max_read_bytes - probe.len;
    for ([_]usize{ pad, pad + 1 }) |size| {
        const text = try alloc.alloc(u8, head.len + size + 2);
        defer alloc.free(text);
        @memcpy(text[0..head.len], head);
        @memset(text[head.len .. text.len - 2], 'x');
        @memcpy(text[text.len - 2 ..], "\"}");
        try tmp.dir.createDirPath(io, "workspace/.fx");
        try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.fx/mcp.json", .data = text });
        const updated = try update(alloc, profile, .project, project, .{ .add = .{ .name = "web", .entry = good_entry } });
        const after = (try read(alloc, project)).?;
        defer alloc.free(after);
        if (size == pad) {
            try testing.expect(updated == .added);
            try testing.expectEqual(max_read_bytes, after.len);
        } else {
            try testing.expect(updated == .refused and updated.refused == .too_large);
            try testing.expectEqualStrings(text, after);
        }
    }
}

test "update never rewrites a profile whose servers key looks misspelled, and reads every key to find it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const profile = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "mcp.json" });
    defer alloc.free(profile);

    // 70 other keys first, and the misspelled one last: the scan fx runs at load gives up on this file.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.append(alloc, '{');
    for (0..70) |i| try text.print(alloc, "\"note{d}\":{d},", .{ i, i });
    try text.appendSlice(alloc, "\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"mcp_servers\":{\"b\":{\"command\":\"y\"}}}");
    try write(alloc, .profile, profile, text.items);

    const add_refused = try update(alloc, profile, .profile, profile, .{ .add = .{ .name = "web", .entry = good_entry } });
    try testing.expectEqualStrings("mcp_servers", (try refusedKey(add_refused)).key());
    try testing.expectEqualStrings("mcpServers", (try refusedKey(add_refused)).real());
    const remove_refused = try update(alloc, profile, .profile, profile, .{ .remove = "a" });
    try testing.expectEqualStrings("mcp_servers", (try refusedKey(remove_refused)).key());
    const same = (try read(alloc, profile)).?;
    defer alloc.free(same);
    try testing.expectEqualStrings(text.items, same);

    // A name that is not under the real key is not found, so there is nothing to refuse.
    try testing.expect(try update(alloc, profile, .profile, profile, .{ .remove = "b" }) == .missing);

    // The key the file already uses is the one the fix names.
    const old = "{\"mcp\":{\"a\":{\"command\":\"x\"}},\"MCP-Servers\":{\"b\":{\"command\":\"y\"}}}";
    try write(alloc, .profile, profile, old);
    const named = try update(alloc, profile, .profile, profile, .{ .add = .{ .name = "web", .entry = good_entry } });
    try testing.expectEqualStrings("MCP-Servers", (try refusedKey(named)).key());
    try testing.expectEqualStrings("mcp", (try refusedKey(named)).real());

    // .fx/mcp.json has no such check.
    const project = try std.Io.Dir.path.join(alloc, &.{ home, "workspace", project_config.project_file });
    defer alloc.free(project);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try write(alloc, .project, project, "{\"servers\":{\"b\":{\"command\":\"y\"}}}");
    try testing.expect(try update(alloc, profile, .project, project, .{ .add = .{ .name = "web", .entry = good_entry } }) == .added);
}

// The entries and files a fuzzed add draws from: addresses that load, that the
// reader skips for each reason it has, and headers and variables of every class.
const fuzz_schemes = [_][]const u8{ "https", "https", "http", "HTTP", "ftp", "" };
const fuzz_hosts = [_][]const u8{ "x.example", "localhost", "localhost.", "127.0.0.1", "127.0.0.2", "[::1]", "", "x y", "u:p@x.example", "u@localhost" };
const fuzz_ports = [_][]const u8{ "", "", ":80", ":8080", ":0", ":99999", ":" };
const fuzz_tails = [_][]const u8{ "/mcp", "/mcp", "", "/mcp#part", "?a=1" };
const fuzz_header_names = [_][]const u8{ "X-A", "x-a", "Authorization", "authorization", "Host", "Mcp-Param-X", "Bad Header", "" };
const fuzz_values = [_][]const u8{ "1", "", "${X}", "${", "${1X}", "${X:-d}", "a\x01b" };
const fuzz_commands = [_][]const u8{ "node", "", "x y", "${C}", "${" };
const fuzz_env_names = [_][]const u8{ "K", "1X", "BAD NAME", "" };
const fuzz_names = [_][]const u8{ "a", "web", "x-1", "s_2" };
const fuzz_typo_keys = [_][]const u8{ "servers", "mcp_servers", "MCP-Servers", "mcpserver", "ModelContextProtocol", "notes", "mcp" };

/// A profile or `.fx/mcp.json` text: some unrelated top-level keys, the real
/// servers key (or none), and a key that may or may not be a misspelling.
fn fuzzBefore(a: Allocator, smith: *std.testing.Smith) Allocator.Error!?[]const u8 {
    if (smith.valueRangeAtMost(u8, 0, 5) == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    var first = true;
    const fillers = smith.valueRangeAtMost(u8, 0, 80);
    for (0..fillers) |i| {
        if (!first) try out.append(a, ',');
        first = false;
        try out.print(a, "\"note{d}\":{d}", .{ i, i });
    }
    const real = smith.valueRangeAtMost(u8, 0, 3);
    if (real != 0) {
        if (!first) try out.append(a, ',');
        first = false;
        const key: []const u8 = if (real == 3) "mcp" else "mcpServers";
        try out.print(a, "\"{s}\":{{\"old\":{{\"command\":\"x\"}}}}", .{key});
    }
    if (smith.value(bool)) {
        if (!first) try out.append(a, ',');
        const key = fuzz_typo_keys[smith.index(fuzz_typo_keys.len)];
        // Servers, or entries that aren't servers first: the load scan gives up on a wide one.
        const junk = smith.valueRangeAtMost(u8, 0, 70);
        try out.print(a, "\"{s}\":{{", .{key});
        for (0..junk) |i| try out.print(a, "\"n{d}\":{d},", .{ i, i });
        try out.appendSlice(a, "\"real\":{\"command\":\"y\"}}");
    }
    try out.append(a, '}');
    return out.items;
}

fn fuzzEntry(a: Allocator, smith: *std.testing.Smith) Allocator.Error!Entry {
    if (smith.value(bool)) {
        const url = try a.print("{s}://{s}{s}{s}", .{
            fuzz_schemes[smith.index(fuzz_schemes.len)],
            fuzz_hosts[smith.index(fuzz_hosts.len)],
            fuzz_ports[smith.index(fuzz_ports.len)],
            fuzz_tails[smith.index(fuzz_tails.len)],
        });
        const count = smith.valueRangeAtMost(u8, 0, 3);
        const headers = try a.alloc(Pair, count);
        for (headers) |*h| h.* = .{
            .key = fuzz_header_names[smith.index(fuzz_header_names.len)],
            .value = fuzz_values[smith.index(fuzz_values.len)],
        };
        return .{ .http = .{ .url = url, .headers = headers } };
    }
    const args = try a.alloc([]const u8, smith.valueRangeAtMost(u8, 0, 2));
    for (args) |*arg| arg.* = fuzz_values[smith.index(fuzz_values.len)];
    const env = try a.alloc(Pair, smith.valueRangeAtMost(u8, 0, 2));
    for (env) |*pair| pair.* = .{
        .key = fuzz_env_names[smith.index(fuzz_env_names.len)],
        .value = fuzz_values[smith.index(fuzz_values.len)],
    };
    return .{ .stdio = .{ .command = fuzz_commands[smith.index(fuzz_commands.len)], .args = args, .env = env } };
}

/// Writes `text` into `tmp` at `sub_path`, with the folders above it. A test's own
/// write: no sync, so a fuzzed run stays quick.
fn writeTempFile(tmp: *testing.TmpDir, sub_path: []const u8, text: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
    var f = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer f.close(io_mod.getIo());
    try f.writeStreamingAll(io_mod.getIo(), text);
}

/// Whether fx's own loaders load `name` from `text`, written where they read it: the
/// profile through `loadNativeConfigs`, which fx runs at start (with a folder of its
/// own as HOME), and a project's `.fx/mcp.json` through `workspace_config.load`, with
/// the server approved. A server held back only for a variable that isn't set counts
/// as loaded: the loader says why in a note, and `add` saves such a server.
fn runtimeLoads(a: Allocator, file: File, text: []const u8, name: []const u8) !bool {
    const builtin_mcp = @import("../../builtins/mcp.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    switch (file) {
        .profile => {
            try writeTempFile(&tmp, ".fx/mcp.json", text);
            try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
            const workspace = try std.Io.Dir.path.join(a, &.{ root, "workspace" });
            var environment = std.process.Environ.Map.init(a);
            try environment.put("HOME", root);
            io_mod.setEnvironMap(&environment);
            defer io_mod.resetEnvironForTest();
            var loaded = builtin_mcp.loadNativeConfigs(a, workspace) catch return false;
            defer loaded.deinit(a);
            // `loadHost` expands the variables of what was loaded, as it starts the host, and drops an entry whose variable isn't valid.
            var inherited = try io_mod.cloneEnvironMap(a);
            defer inherited.deinit();
            try project_config.expandProfileConfigs(a, &loaded.configs, &loaded.diagnostics, &inherited);
            return loadedOrHeld(loaded.configs.items, loaded.diagnostics.items, name);
        },
        .project => {
            try writeTempFile(&tmp, ".fx/mcp.json", text);
            var approved = [_][]u8{@constCast(name)};
            var result = workspace_config.load(a, root, .workspace, .{ .approved = &approved }) catch return false;
            defer result.deinit(a);
            return loadedOrHeld(result.configs.items, result.diagnostics.items, name);
        },
    }
}

/// `configs` are the loader's servers and `diagnostics` its notes.
fn loadedOrHeld(configs: anytype, diagnostics: []const project_config.WorkspaceDiagnostic, name: []const u8) bool {
    for (configs) |c| if (std.mem.eql(u8, c.name, name)) return true;
    for (diagnostics) |d| {
        const named = if (d.server_name) |n| std.mem.eql(u8, n, name) else false;
        if (named and d.cause == .missing_environment_variable) return true;
    }
    return false;
}

/// How deep a fuzzed file nests its unrelated key: around the shared limit, and around the 256
/// levels `std.json.Stringify` holds, which is where an edit used to abort.
const fuzz_nesting = [_]usize{ 0, 1, 62, 63, 64, 65, 128, 255, 256, 257, 300, 1000 };

/// An add or a remove of a file nested `fuzz_nesting` deep is refused as `TooDeep` exactly when the
/// file is past the shared limit, and never aborts. Another refusal, such as a name that is there, is not.
fn fuzzNested(a: Allocator, smith: *std.testing.Smith, file: File, name: []const u8, entry: Entry) !void {
    const text = try nestedFile(a, fuzz_nesting[smith.index(fuzz_nesting.len)]);
    const too_deep = json_depth.exceeds(text);
    if (add(a, file, text, name, entry)) |_| try testing.expect(!too_deep) else |err| try testing.expectEqual(too_deep, err == error.TooDeep);
    if (remove(a, file, text, "a")) |_| try testing.expect(!too_deep) else |err| try testing.expectEqual(too_deep, err == error.TooDeep);
}

fn fuzzAddReaderAgree(_: void, smith: *std.testing.Smith) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file: File = if (smith.value(bool)) .profile else .project;
    const name = fuzz_names[smith.index(fuzz_names.len)];
    const before = try fuzzBefore(a, smith);
    const entry = try fuzzEntry(a, smith);
    try fuzzNested(a, smith, file, name, entry);
    // A file add refuses on its own (not JSON, both keys, a name that is there) has nothing to check.
    const after = add(a, file, before, name, entry) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    // Whatever add writes is JSON, and it keeps what was there.
    const written = try std.json.parseFromSliceLeaky(std.json.Value, a, after, .{});
    try testing.expect(written == .object);
    if (before) |text| {
        const old = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        var keys = old.object.iterator();
        while (keys.next()) |key| try testing.expect(written.object.contains(key.key_ptr.*));
    }

    // The reader's check against fx's own loaders: it refuses an entry exactly when they
    // would skip it (a refusal for a misspelled key says nothing of the entry).
    const refusal = try refusalOf(a, file, before, after, name);
    const loads = try runtimeLoads(a, file, after, name);
    const refused_entry = if (refusal) |why| why == .entry else false;
    if ((refused_entry and loads) or (refusal == null and !loads)) {
        std.debug.print("{s}: add {s} {s}, and fx's loader {s} it\nbefore: {?s}\nafter: {s}\n", .{
            @tagName(file),
            name,
            if (refusal) |why| (if (why == .entry) @tagName(why.entry) else "was refused for a misspelled key") else "was accepted",
            if (loads) "loads" else "skips",
            before,
            after,
        });
        return error.TestUnexpectedResult;
    }
    // No misspelled key is left for the next edit to find.
    if (refusal == null and file == .profile) try testing.expect(try project_config.misspelledKey(a, after) == null);
    // The load path's bounded scan never finds a misspelling the edit's complete scan misses.
    if (before) |text| {
        var bounded = project_config.parseProfileDocument(a, text, null) catch return;
        defer bounded.deinit(a);
        if (bounded.diagnostic) |d| {
            if (d.cause == .suspicious_server_key) try testing.expect(try project_config.misspelledKey(a, text) != null);
        }
    }
}

test "an add the reader's check accepts is loaded by the reader's own entry points, for fuzzed entries and files" {
    const fuzz_seed = @import("fuzz_seed");
    const yes = comptime fuzz_seed.value(bool, true);
    const no = comptime fuzz_seed.value(bool, false);
    // Each input is the file, the name's index, the file before (`fuzzBefore`), the entry (`fuzzEntry`),
    // and the index of how deep the nested file is.
    const seeds = [_][]const u8{
        "",
        // A profile with servers and a misspelled key beside them, and an address with an
        // Authorization header from a variable.
        fuzz_seed.encode(&.{ yes, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 0 }, .{ .int = 1 }, yes, .{ .int = 1 }, .{ .int = 0 }, yes, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 2 }, .{ .int = 2 }, .{ .int = 0 } }),
        // No .fx/mcp.json yet, and a command with arguments and a variable that are not all valid,
        // beside a file nested 256 deep.
        fuzz_seed.encode(&.{ no, .{ .int = 0 }, .{ .int = 0 }, no, .{ .int = 2 }, .{ .int = 3 }, .{ .int = 6 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 5 }, .{ .int = 0 }, .{ .int = 8 } }),
        // A profile of 80 other keys, servers under "mcp", and a wide misspelled key, and an address
        // the reader skips, beside a file nested 1000 deep.
        fuzz_seed.encode(&.{ yes, .{ .int = 2 }, .{ .int = 1 }, .{ .int = 80 }, .{ .int = 3 }, yes, .{ .int = 4 }, .{ .int = 70 }, yes, .{ .int = 3 }, .{ .int = 2 }, .{ .int = 5 }, .{ .int = 4 }, .{ .int = 0 }, .{ .int = 11 } }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzAddReaderAgree, &seeds);
    try std.testing.fuzz({}, fuzzAddReaderAgree, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_add_reader_agree.*) });
}

test "a project write makes the .fx folder, and refuses a linked one without writing through it" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fresh");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.createDirPath(io, "linked");
    try tmp.dir.symLink(io, "../elsewhere", "linked/.fx", .{ .is_directory = true });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const fresh = try std.Io.Dir.path.join(alloc, &.{ root, "fresh", project_config.project_file });
    defer alloc.free(fresh);
    try write(alloc, .project, fresh, "{}");
    const written = (try read(alloc, fresh)).?;
    defer alloc.free(written);
    try std.testing.expectEqualStrings("{}", written);

    const linked = try std.Io.Dir.path.join(alloc, &.{ root, "linked", project_config.project_file });
    defer alloc.free(linked);
    try std.testing.expectError(error.Linked, write(alloc, .project, linked, "{}"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "elsewhere/mcp.json", .{}));
}

/// Test only: swaps a project's `.fx` folder for a link to another folder at fx's second look at `mcp.json`, as a
/// person sharing the checkout could between the write's check and the write. An edit looks twice: the read's open
/// checks the file, then the write checks it again.
const swap_after_check = struct {
    var root: []const u8 = "";
    var swapped = false;
    var looks: u32 = 0;
    const swap_at_look = 2;
    var vtable: std.Io.VTable = undefined;
    const base = std.testing.io;

    fn io(project_root: []const u8) std.Io {
        root = project_root;
        swapped = false;
        looks = 0;
        vtable = base.vtable.*;
        vtable.dirStatFile = dirStatFile;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn swap(path: []const u8) void {
        if (swapped or !std.mem.eql(u8, std.Io.Dir.path.basename(path), project_config.project_file_name)) return;
        looks += 1;
        if (looks < swap_at_look) return;
        swapped = true;
        var dir = std.Io.Dir.openDirAbsolute(base, root, .{}) catch return;
        defer dir.close(base);
        dir.rename(project_config.project_folder, dir, "moved", base) catch return;
        dir.symLink(base, "../elsewhere", project_config.project_folder, .{ .is_directory = true }) catch return;
    }

    fn dirStatFile(u: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        defer swap(sub_path);
        return base.vtable.dirStatFile(u, dir, sub_path, options);
    }

    /// Where a stat skips the Io's own `dirStatFile`, as on macOS, the swap comes just before it.
    fn statCheck(path: []const u8) std.Io.Dir.StatFileError!void {
        swap(path);
    }
};

test "a project edit stays in the .fx folder it checked, even when the folder is swapped for a link before the write" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.createDirPath(io, "project/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.fx/mcp.json", .data = "{\"mcpServers\":{}}" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const profile = try std.Io.Dir.path.join(alloc, &.{ root, "home", ".fx", "mcp.json" });
    defer alloc.free(profile);
    const project_root = try std.Io.Dir.path.join(alloc, &.{ root, "project" });
    defer alloc.free(project_root);
    const project = try std.Io.Dir.path.join(alloc, &.{ project_root, project_config.project_file });
    defer alloc.free(project);

    {
        const previous = io_mod.replaceIoForTest(swap_after_check.io(project_root));
        defer io_mod.restoreIoForTest(previous);
        io_mod.stat_check_for_test = &swap_after_check.statCheck;
        defer io_mod.stat_check_for_test = null;
        _ = try update(alloc, profile, .project, project, .{ .add = .{ .name = "web", .entry = good_entry } });
    }
    try testing.expect(swap_after_check.swapped);
    // Nothing reached the folder the link points to; the edit landed in the folder fx checked.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "elsewhere/mcp.json", .{}));
    const kept = try tmp.dir.readFileAlloc(io, "project/moved/mcp.json", alloc, .limited(4096));
    defer alloc.free(kept);
    try testing.expect(std.mem.find(u8, kept, "\"web\"") != null);
}

test "project config write and read return NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", ".fx/mcp.json" });
    defer alloc.free(missing_path);
    try std.testing.expectEqual(@as(?[]u8, null), try read(alloc, missing_path));

    const project_path = try std.Io.Dir.path.join(alloc, &.{ root, "project", ".fx/mcp.json" });
    defer alloc.free(project_path);
    try write(alloc, .project, project_path, "{\"mcpServers\":{}}");
    const loaded = (try read(alloc, project_path)).?;
    defer alloc.free(loaded);
    try std.testing.expectEqualStrings("{\"mcpServers\":{}}", loaded);

    // Use failing_allocator so write() must reject at statFile rather than falling through to writeFileAtomic.
    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", ".fx/mcp.json" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, write(std.testing.failing_allocator, .project, parent_blocked, "{}"));
    try std.testing.expectError(error.NotDir, read(alloc, parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", ".fx/mcp.json" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, write(std.testing.failing_allocator, .project, ancestor_blocked, "{}"));
    try std.testing.expectError(error.NotDir, read(alloc, ancestor_blocked));
}
