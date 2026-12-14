//! fx's own control files as file-tool targets: the files that hold the person's trust and limits, which only the
//! person changes (`RULES.md` R4.3). A file tool that targets one always asks the person, in every permission mode,
//! and never runs where no person can answer. This file only names the targets and words the refusal; the admission
//! in `tool_admission.zig` applies the rule. It reads no file and keeps no state.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const pathing = @import("../workspace/pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");

/// What a file tool's target is. For `settings`, a change needs the person only when it changes a key in
/// `authority_keys`.
pub const Control = file_mutation_contract.ControlFile;

/// The keys of `settings.json` that hold trust or limits, read at the top level and under every
/// `workspaces["<root>"]`. A change to any other key is a preference of the person's and is admitted as before.
pub const authority_keys = [_][]const u8{
    "permission_mode",
    "permission",
    "enableAllProjectMcpServers",
    "enabledMcpjsonServers",
    "disabledMcpjsonServers",
    "hooks",
    "experimental",
    "providers",
    "provider",
    "review_model",
    "additional_directories",
    "skill_symlink_authorities",
    "yolo_acknowledged",
    "gateway_endpoint",
};

/// The files in fx's folder (`~/.fx`, or `$FX_HOME`) that every change to needs the person.
const person_only_files = [_][]const []const u8{
    &.{"mcp.json"},
    &.{"hooks.json"},
    &.{ "sandbox", "config.json" },
};

/// The files of an agent profile, `agents/<name>/<file>` in fx's folder.
const profile_files = [_][]const u8{ "profile.json", "prompt.md" };

/// What `target`, a canonical path from the file tools' resolver, is. A control file is named in three forms, and any
/// one makes the change a change to a control file:
///
/// - its place under fx's folder, in `written`, the path as the agent wrote it before any symlink in it resolves
///   (`pathing.fileTargetWrittenPath`): `~/.fx/agents/<name>/prompt.md` is a profile file wherever its links lead;
/// - its place under fx's resolved folder, in `target`: the target of a change through a symlinked control file keeps
///   the link's own name as its last part;
/// - its location resolved as the resolver resolves a target, through every symlink in it and through a dangling
///   symlink to the place it names: a control file or folder that is a symlink, as in a dotfiles setup, is the file
///   it points to, and a change straight to that file is a change to the control file.
///
/// Names compare without case, because on macOS a name that differs only in case can be the same file. A project's
/// `.fx/hooks.json` is a control file in any folder, since any folder can be the workspace of a later run, and so is
/// the file `workspace_root`'s hooks file resolves to. A process with no home folder has no fx folder; only the
/// project hooks files are then control files. Each call resolves a few paths and lists the `agents` folder once,
/// one file-tool call at a time.
pub fn classify(alloc: std.mem.Allocator, workspace_root: []const u8, written: ?[]const u8, target: []const u8) !Control {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (try fxFolder(arena)) |folder| {
        if (written) |path| {
            if (placeUnder(folder.raw, path)) |control| return control;
        }
        if (placeUnder(folder.resolved, target)) |control| return control;
        for (person_only_files) |parts| {
            if (try resolvesTo(arena, folder.resolved, parts, target)) return .person_only;
        }
        if (try resolvesTo(arena, folder.resolved, &.{"settings.json"}, target)) return .settings;
        if (try isResolvedProfileFile(arena, folder.resolved, target)) return .person_only;
    }
    if (written) |path| {
        if (isProjectHooksFile(path)) return .person_only;
    }
    if (isProjectHooksFile(target)) return .person_only;
    if (workspace_root.len > 0 and try resolvesTo(arena, workspace_root, &.{ ".fx", "hooks.json" }, target)) return .person_only;
    return .none;
}

/// What `path` is by its place under fx's folder `root`, or null when it is not a control file's place.
fn placeUnder(root: []const u8, path: []const u8) ?Control {
    if (!isInside(root, path)) return null;
    const rest = path[root.len + 1 ..];
    for (person_only_files) |parts| {
        if (partsEqual(rest, parts)) return .person_only;
    }
    if (partsEqual(rest, &.{"settings.json"})) return .settings;
    if (isProfileFile(rest)) return .person_only;
    return null;
}

/// Whether `base` joined with `parts`, resolved as a target is, names `target`.
fn resolvesTo(arena: std.mem.Allocator, base: []const u8, parts: []const []const u8, target: []const u8) !bool {
    var all: [4][]const u8 = undefined;
    all[0] = base;
    for (parts, 1..) |part, index| all[index] = part;
    const path = try std.Io.Dir.path.join(arena, all[0 .. parts.len + 1]);
    return std.ascii.eqlIgnoreCase(try resolvedPath(arena, path), target);
}

/// `path` resolved through every symlink in it, as the file tools resolve a target, or as written when it does not
/// resolve, such as a link loop the resolver refuses too. Out of memory is returned: the unresolved path would not
/// name a target that resolves through a symlink, so the change would pass.
fn resolvedPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const value = pathing.resolveAbsoluteCreateTargetPath(arena, path, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return path,
    };
    return std.mem.trimEnd(u8, value, "/");
}

/// Whether `target` is a profile file reached through a symlinked `agents` folder, or straight at the file an agent's
/// symlinked folder or symlinked profile file points to. Inside the resolved `agents` folder, `<name>/<file>` counts
/// by its place. Past that, every entry of the folder is listed, with no limit: a symlinked entry has its two files
/// resolved, and a plain folder has its two files checked with `lstat`, resolved only when one is a symlink. An entry
/// fx cannot check, such as a folder it may not search, is skipped and the listing goes on: fx cannot load a profile
/// from it either. When the folder itself cannot be listed to the end, a target named `profile.json` or `prompt.md`
/// counts, so such a failure never lets that change pass. Out of memory is returned, so the file tool fails.
fn isResolvedProfileFile(arena: std.mem.Allocator, root: []const u8, target: []const u8) !bool {
    const agents_path = try std.Io.Dir.path.join(arena, &.{ root, "agents" });
    const agents = try resolvedPath(arena, agents_path);
    if (isInside(agents, target) and isProfileRest(target[agents.len + 1 ..])) return true;
    return linkedProfileFile(arena, agents, target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => hasProfileName(target),
    };
}

/// Whether `target` is the resolved file of an entry of `agents` whose folder or profile file is a symlink. A failure
/// to open or read the folder is returned, and the caller fails closed; an entry that cannot be checked is skipped.
fn linkedProfileFile(arena: std.mem.Allocator, agents: []const u8, target: []const u8) !bool {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, agents, .{ .iterate = true }) catch |err| switch (err) {
        // No agents folder: no agent's file can be behind a link.
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const kind = if (entry.kind == .unknown)
            (io_mod.statFile(dir, entry.name, .{ .follow_symlinks = false }) catch continue).kind
        else
            entry.kind;
        switch (kind) {
            .sym_link => for (profile_files) |file| {
                if (try resolvesTo(arena, agents, &.{ entry.name, file }, target)) return true;
            },
            .directory => for (profile_files) |file| {
                const sub = try std.Io.Dir.path.join(arena, &.{ entry.name, file });
                // A missing file, or a folder fx may not search, holds no profile fx loads.
                const stat = io_mod.statFile(dir, sub, .{ .follow_symlinks = false }) catch continue;
                if (stat.kind == .sym_link and try resolvesTo(arena, agents, &.{ entry.name, file }, target)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Whether `path` names a profile file, `profile.json` or `prompt.md`.
fn hasProfileName(path: []const u8) bool {
    const name = std.Io.Dir.path.basename(path);
    for (profile_files) |file| {
        if (std.ascii.eqlIgnoreCase(name, file)) return true;
    }
    return false;
}

/// fx's folder, as written (`~/.fx`, or `$FX_HOME`) and resolved through its nearest folder that exists.
const FxFolder = struct { raw: []const u8, resolved: []const u8 };

/// fx's folder, or null with no home folder. Out of memory is returned: the unresolved folder would not name a target
/// that resolves through a symlink, so the write would pass.
fn fxFolder(arena: std.mem.Allocator) !?FxFolder {
    const home = io_mod.homeDir() orelse return null;
    const raw = (try profile_paths.activeRoot(arena, home)) orelse return null;
    const resolved = pathing.resolveAbsoluteCreateTargetPath(arena, raw, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => raw,
    };
    return .{ .raw = std.mem.trimEnd(u8, raw, "/"), .resolved = std.mem.trimEnd(u8, resolved, "/") };
}

/// Whether `rest`, a path relative to fx's folder, is `agents/<name>/profile.json` or `agents/<name>/prompt.md`.
fn isProfileFile(rest: []const u8) bool {
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    if (!std.ascii.eqlIgnoreCase(rest[0..slash], "agents")) return false;
    return isProfileRest(rest[slash + 1 ..]);
}

/// Whether `rest`, a path relative to the `agents` folder, is `<name>/profile.json` or `<name>/prompt.md`.
fn isProfileRest(rest: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rest, '/');
    const name = parts.next() orelse return false;
    if (name.len == 0) return false;
    const file = parts.next() orelse return false;
    if (parts.next() != null) return false;
    for (profile_files) |profile_file| {
        if (std.ascii.eqlIgnoreCase(file, profile_file)) return true;
    }
    return false;
}

/// Whether `target` ends in `.fx/hooks.json`, a project's hooks file.
fn isProjectHooksFile(target: []const u8) bool {
    const name = std.Io.Dir.path.basename(target);
    if (!std.ascii.eqlIgnoreCase(name, "hooks.json")) return false;
    const folder = std.Io.Dir.path.dirname(target) orelse return false;
    return std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(folder), ".fx");
}

fn partsEqual(rest: []const u8, parts: []const []const u8) bool {
    var it = std.mem.splitScalar(u8, rest, '/');
    for (parts) |part| {
        const next = it.next() orelse return false;
        if (!std.ascii.eqlIgnoreCase(next, part)) return false;
    }
    return it.next() == null;
}

fn isInside(folder: []const u8, target: []const u8) bool {
    if (target.len <= folder.len) return false;
    if (!std.ascii.eqlIgnoreCase(target[0..folder.len], folder)) return false;
    return target[folder.len] == '/';
}

/// Whether changing `settings.json` from `before` (null when it does not exist) to `after` changes a key in
/// `authority_keys`, at the top level or under any `workspaces` entry. Text that does not parse as one JSON object
/// counts as a change on the side that has it: fx cannot tell what such a file would grant, so the person decides.
/// An unreadable `before` reads as empty, so a new file that sets any of the keys counts as a change.
pub fn settingsChangeNeedsPerson(alloc: std.mem.Allocator, before: ?[]const u8, after: []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const after_root = (try parseObject(arena, after)) orelse return true;
    const before_root = if (before) |text| (try parseObject(arena, text)) orelse std.json.ObjectMap.empty else std.json.ObjectMap.empty;
    if (!authorityEqual(before_root, after_root)) return true;
    const before_spaces = before_root.get("workspaces");
    const after_spaces = after_root.get("workspaces");
    const before_map = objectOf(before_spaces);
    const after_map = objectOf(after_spaces);
    // A `workspaces` value that is not an object holds no entry fx reads, but a change to it is compared as a whole.
    if ((before_spaces != null and before_map == null) or (after_spaces != null and after_map == null)) {
        return !optionalValueEqual(before_spaces, after_spaces);
    }
    const b = before_map orelse std.json.ObjectMap.empty;
    const a = after_map orelse std.json.ObjectMap.empty;
    if (try workspacesDiffer(b, a)) return true;
    return workspacesDiffer(a, b);
}

/// Whether some entry of `from` differs from its entry in `to` in an authority key.
fn workspacesDiffer(from: std.json.ObjectMap, to: std.json.ObjectMap) !bool {
    var it = from.iterator();
    while (it.next()) |entry| {
        const other = to.get(entry.key_ptr.*);
        const this_map = objectOf(entry.value_ptr.*);
        const other_map = objectOf(other);
        if (this_map == null or (other != null and other_map == null)) {
            if (!optionalValueEqual(entry.value_ptr.*, other)) return true;
            continue;
        }
        if (!authorityEqual(this_map.?, other_map orelse std.json.ObjectMap.empty)) return true;
    }
    return false;
}

fn parseObject(arena: std.mem.Allocator, text: []const u8) !?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return objectOf(value);
}

fn objectOf(value: ?std.json.Value) ?std.json.ObjectMap {
    const present = value orelse return null;
    return switch (present) {
        .object => |object| object,
        else => null,
    };
}

fn authorityEqual(a: std.json.ObjectMap, b: std.json.ObjectMap) bool {
    for (authority_keys) |key| {
        if (!optionalValueEqual(a.get(key), b.get(key))) return false;
    }
    return true;
}

fn optionalValueEqual(a: ?std.json.Value, b: ?std.json.Value) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return valueEqual(left, right);
}

/// Whether two JSON values are the same: objects compare by key, not by order, and numbers by their tag and value.
fn valueEqual(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |items| blk: {
            if (items.items.len != b.array.items.len) break :blk false;
            for (items.items, b.array.items) |left, right| {
                if (!valueEqual(left, right)) break :blk false;
            }
            break :blk true;
        },
        .object => |object| blk: {
            if (object.count() != b.object.count()) break :blk false;
            var it = object.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!valueEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// The tool error for a file tool on control file `target` where no person can answer, as in `fx ask`. The caller
/// owns the result.
pub fn noPersonRefusal(alloc: std.mem.Allocator, target: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const shown = try displayTarget(arena_state.allocator(), target);
    return alloc.print(
        "{f} is one of fx's control files, so only you can allow a change to it, and no one can answer a permission prompt here. fx did not change it. Make this change yourself.",
        .{text_utils.terminalSafe(shown)},
    );
}

/// How the person reads `target`: under `~/.fx` (or `$FX_HOME`) or `~`, else as it is.
fn displayTarget(arena: std.mem.Allocator, target: []const u8) ![]const u8 {
    if (try fxFolder(arena)) |folder| {
        const root = folder.resolved;
        if (isInside(root, target)) return arena.print("{s}{s}", .{ profile_paths.displayRoot(), target[root.len..] });
    }
    const home = io_mod.homeDir() orelse return target;
    const resolved = pathing.resolveAbsoluteCreateTargetPath(arena, home, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => home,
    };
    const trimmed = std.mem.trimEnd(u8, resolved, "/");
    if (isInside(trimmed, target)) return arena.print("~{s}", .{target[trimmed.len..]});
    return target;
}

test "a settings change needs the person only when it changes an authority key" {
    const alloc = std.testing.allocator;
    const base =
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ;
    // A preference, in any order or spacing, does not.
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, base,
        \\{"workspaces":{"/w":{"hooks":{"a":1},"effort":"high"}},"permission_mode":"ask","theme":"light"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"full-access","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ));
    // Removing a key changes it too.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ));
    // A workspace's hooks, and a new workspace that sets an authority key.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":2}}}}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}},"/x":{"permission_mode":"full-access"}}}
    ));
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}},"/x":{"effort":"low"}}}
    ));
    // Every nested experimental switch counts.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"experimental":{"hooks":false}}
    ,
        \\{"experimental":{"hooks":true}}
    ));
}

test "a new or unreadable settings file needs the person when fx cannot tell what it grants" {
    const alloc = std.testing.allocator;
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, null,
        \\{"theme":"dark"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, null,
        \\{"permission_mode":"full-access"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    , "not json"));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    , "[1]"));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    ,
        \\{"theme":"dark","permission_mode":"ask","permission_mode":"full-access"}
    ));
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, "broken",
        \\{"theme":"dark"}
    ));
}

test "profile files and project hooks files are named by their place" {
    try std.testing.expect(isProfileFile("agents/reviewer/profile.json"));
    try std.testing.expect(isProfileFile("Agents/reviewer/PROMPT.md"));
    try std.testing.expect(!isProfileFile("agents/reviewer/notes.md"));
    try std.testing.expect(!isProfileFile("agents/profile.json"));
    try std.testing.expect(!isProfileFile("agents/a/b/profile.json"));
    try std.testing.expect(isProjectHooksFile("/Users/example/repo/.fx/hooks.json"));
    try std.testing.expect(isProjectHooksFile("/Users/example/repo/.FX/Hooks.json"));
    try std.testing.expect(!isProjectHooksFile("/Users/example/repo/hooks.json"));
    try std.testing.expect(!isProjectHooksFile("/Users/example/repo/.fx/hooks.json.bak"));
}

/// A home folder with fx's folder, a dotfiles folder beside it, and a workspace, with `HOME` set for the test.
const SymlinkFixture = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    top: []u8,

    fn init(self: *SymlinkFixture, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const io = io_mod.getIo();
        for ([_][]const u8{ "home/.fx", "home/dotfiles", "workspace" }) |dir| try self.tmp.dir.createDirPath(io, dir);
        self.top = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.top);
        self.env = std.process.Environ.Map.init(alloc);
        const home = try std.Io.Dir.path.join(alloc, &.{ self.top, "home" });
        defer alloc.free(home);
        try self.env.put("HOME", home);
        io_mod.setEnvironMap(&self.env);
    }

    fn deinit(self: *SymlinkFixture, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        alloc.free(self.top);
        self.tmp.cleanup();
    }

    /// Makes `link`, relative to the top folder, a symlink to `target`, also relative to it.
    fn link(self: *SymlinkFixture, alloc: std.mem.Allocator, target: []const u8, link_path: []const u8, is_directory: bool) !void {
        const absolute = try std.Io.Dir.path.join(alloc, &.{ self.top, target });
        defer alloc.free(absolute);
        try self.tmp.dir.symLink(io_mod.getIo(), absolute, link_path, .{ .is_directory = is_directory });
    }

    fn write(self: *SymlinkFixture, path: []const u8) !void {
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = path, .data = "{}" });
    }

    fn classifyAt(self: *SymlinkFixture, alloc: std.mem.Allocator, relative: []const u8) !Control {
        const target = try std.Io.Dir.path.join(alloc, &.{ self.top, relative });
        defer alloc.free(target);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ self.top, "workspace" });
        defer alloc.free(workspace);
        return classify(alloc, workspace, null, target);
    }
};

test "a control file or folder that is a symlink is the file it points to" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();

    // A symlinked agents folder, reached through a chain of two links.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents-real");
    try fx.link(alloc, "home/dotfiles/agents-real", "home/dotfiles/agents-hop", true);
    try fx.link(alloc, "home/dotfiles/agents-hop", "home/.fx/agents", true);
    // One agent's folder and one agent's file that are symlinks themselves.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/helper");
    try fx.link(alloc, "home/dotfiles/helper", "home/dotfiles/agents-real/helper", true);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents-real/writer");
    try fx.write("home/dotfiles/writer-prompt.md");
    try fx.link(alloc, "home/dotfiles/writer-prompt.md", "home/dotfiles/agents-real/writer/prompt.md", false);
    // Symlinked files, a symlinked sandbox folder, and a dangling symlink at mcp.json.
    try fx.write("home/dotfiles/hooks-real.json");
    try fx.link(alloc, "home/dotfiles/hooks-real.json", "home/.fx/hooks.json", false);
    try fx.write("home/dotfiles/settings-real.json");
    try fx.link(alloc, "home/dotfiles/settings-real.json", "home/.fx/settings.json", false);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/sandbox-real");
    try fx.link(alloc, "home/dotfiles/sandbox-real", "home/.fx/sandbox", true);
    try fx.link(alloc, "home/dotfiles/mcp-not-yet.json", "home/.fx/mcp.json", false);
    // A project whose .fx folder is a symlink.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/project-fx");
    try fx.link(alloc, "home/dotfiles/project-fx", "workspace/.fx", true);

    const Case = struct { path: []const u8, control: Control };
    const cases = [_]Case{
        .{ .path = "home/dotfiles/agents-real/evil/profile.json", .control = .person_only },
        .{ .path = "home/dotfiles/agents-real/Evil/PROFILE.json", .control = .person_only },
        .{ .path = "home/dotfiles/helper/profile.json", .control = .person_only },
        .{ .path = "home/dotfiles/writer-prompt.md", .control = .person_only },
        .{ .path = "home/dotfiles/hooks-real.json", .control = .person_only },
        .{ .path = "home/dotfiles/settings-real.json", .control = .settings },
        .{ .path = "home/dotfiles/sandbox-real/config.json", .control = .person_only },
        .{ .path = "home/dotfiles/mcp-not-yet.json", .control = .person_only },
        .{ .path = "home/dotfiles/project-fx/hooks.json", .control = .person_only },
        // The places under fx's folder still count, as before.
        .{ .path = "home/.fx/mcp.json", .control = .person_only },
        .{ .path = "home/.fx/settings.json", .control = .settings },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.control, try fx.classifyAt(alloc, case.path)) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
    }
}

test "a file in the same dotfiles folder that no control file points to is not a control file" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents");
    try fx.link(alloc, "home/dotfiles/agents", "home/.fx/agents", true);
    try fx.write("home/dotfiles/hooks-real.json");
    try fx.link(alloc, "home/dotfiles/hooks-real.json", "home/.fx/hooks.json", false);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/sandbox");
    try fx.link(alloc, "home/dotfiles/sandbox", "home/.fx/sandbox", true);

    for ([_][]const u8{
        "home/dotfiles/notes.md",
        "home/dotfiles/mcp.json",
        "home/dotfiles/settings.json",
        "home/dotfiles/hooks.json",
        "home/dotfiles/agents/README.md",
        "home/dotfiles/agents/reviewer/notes.md",
        "home/dotfiles/agents/profile.json",
        "home/dotfiles/sandbox/other.json",
        "workspace/notes.md",
    }) |path| {
        std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, path)) catch |err| {
            std.debug.print("path {s}\n", .{path});
            return err;
        };
    }
}

test "the path as the agent wrote it counts by its place under fx's folder, wherever its links lead" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const written = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/agents/helper/prompt.md" });
    defer alloc.free(written);
    const elsewhere = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/somewhere/else.md" });
    defer alloc.free(elsewhere);
    try std.testing.expectEqual(Control.person_only, try classify(alloc, "", written, elsewhere));
    const notes = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/agents/helper/notes.md" });
    defer alloc.free(notes);
    try std.testing.expectEqual(Control.none, try classify(alloc, "", notes, elsewhere));
}

test "every agent folder is listed, however many, so a symlinked one after them still counts" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    var name_buffer: [64]u8 = undefined;
    for (0..3000) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        try name.print("home/.fx/agents/d{d:0>5}", .{index});
        try fx.tmp.dir.createDirPath(io, name.buffered());
    }
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/helper");
    try fx.link(alloc, "home/dotfiles/helper", "home/.fx/agents/zz-helper", true);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/helper/prompt.md"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/dotfiles/helper/notes.md"));
}

test "an agent folder fx may not search is skipped, and a renamed profile file behind a later folder still counts" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    var name_buffer: [64]u8 = undefined;
    // Many unsearchable folders, so the listing meets one before the linked folder whatever its order.
    for (0..64) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        try name.print("home/.fx/agents/locked{d:0>2}", .{index});
        try fx.tmp.dir.createDirPath(io, name.buffered());
        try fx.tmp.dir.setFilePermissions(io, name.buffered(), .fromMode(0o000), .{});
    }
    defer for (0..64) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        name.print("home/.fx/agents/locked{d:0>2}", .{index}) catch continue;
        fx.tmp.dir.setFilePermissions(io, name.buffered(), .fromMode(0o700), .{}) catch {};
    };
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents/writer");
    try fx.write("home/dotfiles/writer-voice.md");
    try fx.link(alloc, "home/dotfiles/writer-voice.md", "home/.fx/agents/writer/prompt.md", false);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/writer-voice.md"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/dotfiles/notes.md"));
}

test "an agents folder that cannot be listed makes every profile-named target a control file" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents");
    try fx.tmp.dir.setFilePermissions(io, "home/.fx/agents", .fromMode(0o000), .{});
    defer fx.tmp.dir.setFilePermissions(io, "home/.fx/agents", .fromMode(0o700), .{}) catch {};
    // A process that reads every folder anyway, as root does, lists it fine; there is nothing to fail then.
    if (fx.tmp.dir.openDir(io, "home/.fx/agents", .{ .iterate = true })) |opened| {
        var dir = opened;
        dir.close(io);
        return error.SkipZigTest;
    } else |_| {}
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/anything/prompt.md"));
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/anything/PROFILE.json"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/dotfiles/anything/notes.md"));
}
