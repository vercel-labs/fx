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

/// What `target`, a canonical path from the file tools' resolver, is. fx's folder resolves the way a new file's target
/// does, so a symlinked parent cannot hide a control file, and names compare without case, because on macOS a name
/// that differs only in case can be the same file. A project's `.fx/hooks.json` is a control file in any folder,
/// since any folder can be the workspace of a later run. A process with no home folder has no fx folder; only the
/// project hooks file is then a control file.
pub fn classify(alloc: std.mem.Allocator, target: []const u8) !Control {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (try fxFolder(arena)) |root| {
        if (isInside(root, target)) {
            const rest = target[root.len + 1 ..];
            for (person_only_files) |parts| {
                if (partsEqual(rest, parts)) return .person_only;
            }
            if (partsEqual(rest, &.{"settings.json"})) return .settings;
            if (isProfileFile(rest)) return .person_only;
        }
    }
    if (isProjectHooksFile(target)) return .person_only;
    return .none;
}

/// fx's folder, resolved through its nearest folder that exists, or null with no home folder. Out of memory is
/// returned: the unresolved folder would not name a target that resolves through a symlink, so the write would pass.
fn fxFolder(arena: std.mem.Allocator) !?[]const u8 {
    const home = io_mod.homeDir() orelse return null;
    const raw = (try profile_paths.activeRoot(arena, home)) orelse return null;
    const resolved = pathing.resolveAbsoluteCreateTargetPath(arena, raw, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => raw,
    };
    return std.mem.trimEnd(u8, resolved, "/");
}

/// Whether `rest`, a path relative to fx's folder, is `agents/<name>/profile.json` or `agents/<name>/prompt.md`.
fn isProfileFile(rest: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rest, '/');
    const first = parts.next() orelse return false;
    if (!std.ascii.eqlIgnoreCase(first, "agents")) return false;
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
    if (try fxFolder(arena)) |root| {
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
