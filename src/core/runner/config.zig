//! The private sandbox config, `~/.fx/sandbox/config.json`, and the placement
//! it gives a shell command. The caller reads the file and passes its text and
//! the home folder. Parsing and deciding are pure: no I/O and no clock.
const std = @import("std");
const collections = @import("../shared/collections.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const command_environment = @import("../execution/command_environment.zig");
const pathing = @import("../workspace/pathing.zig");
const copy_scope = @import("copy_scope.zig");

/// Where a command runs.
pub const Target = struct {
    placement: command_environment.Placement,
};

/// Set by a failed `parse`. The message names the field that failed, such as
/// `rules[2].runner: unknown runner "sandbox"`. Its text lives in the
/// arena that `parse` was given.
pub const Diagnostic = struct {
    message: []const u8 = "",
};

pub const ParseError = error{ InvalidSandboxConfig, OutOfMemory };

const Rule = struct {
    /// The command pattern with surrounding whitespace removed. `decide.zig`
    /// matches it against the trimmed command.
    pattern: []const u8,
    target: Target,
};

const Workspace = struct {
    /// Absolute and normalized: no trailing slash, no `.` or empty segments.
    folder: []const u8,
    target: Target,
};

const FolderPaths = struct {
    /// Absolute and normalized, like `Workspace.folder`.
    folder: []const u8,
    /// Relative paths inside the folder's workspace root.
    paths: []const []const u8,
};

/// Saved base snapshot recorded in `~/.fx/sandbox/config.json` (profile-only).
/// Keeps ownership metadata in the same atomic JSON object so fx never creates
/// from or removes a snapshot belonging to another host, provider, or project
/// (`tests/tla/sandbox/SandboxBase.tla` NoForeignSnapshotCreate).
pub const BaseSnapshot = struct {
    id: []const u8,
    host_id: []const u8,
    provider: []const u8,
    destination: []const u8 = "",
    org_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    created_ms: ?i64 = null,
    size_bytes: ?u64 = null,
    /// Previous own snapshot IDs whose `snapshot/remove` failed during a replace,
    /// retried on the next `snapshot save` or `snapshot remove`.
    pending_remove: []const []const u8 = &.{},

    pub fn belongsTo(
        self: BaseSnapshot,
        host_id: []const u8,
        provider_name: []const u8,
        destination: ?[]const u8,
        org_id: ?[]const u8,
        project_id: ?[]const u8,
    ) bool {
        if (self.id.len == 0 or self.host_id.len == 0 or self.provider.len == 0) return false;
        if (!std.mem.eql(u8, self.host_id, host_id)) return false;
        if (!std.mem.eql(u8, self.provider, provider_name)) return false;
        const cur_dest = destination orelse "";
        if (!std.mem.eql(u8, self.destination, cur_dest)) return false;
        if (self.org_id) |want_org| {
            const cur_org = org_id orelse return false;
            if (!std.mem.eql(u8, want_org, cur_org)) return false;
        }
        if (self.project_id) |want_proj| {
            const cur_proj = project_id orelse return false;
            if (!std.mem.eql(u8, want_proj, cur_proj)) return false;
        }
        return true;
    }
};

pub const Config = struct {
    /// How long fx waits after SIGTERM before SIGKILL for a run.
    grace_ms: u32 = default_grace_ms,
    /// Checked in order. The first rule that matches wins.
    rules: []const Rule = &.{},
    /// The default target for each folder. The longest folder that contains
    /// the workspace root wins.
    workspaces: []const Workspace = &.{},
    /// Variables passed to remote runs.
    env: []const []const u8 = &.{},
    /// Repo paths sent to remote runs even when git ignores them, by folder.
    include: []const FolderPaths = &.{},
    /// Repo paths brought back even when git ignores them, by folder.
    bring_back: []const FolderPaths = &.{},
    /// Sandbox size for the built-in runner. Null means Vercel's default.
    vcpus: ?u8 = null,
    /// The folders whose worktrees fx may copy with no question, or all of them.
    copy: copy_scope.Copy = .{},
    /// Sandbox provider: `"vercel"` (built-in), a short name (`fx-sandbox-<name>`
    /// on PATH), or an absolute/`~/` path to a provider executable.
    provider: []const u8 = default_provider,
    /// Saved base snapshot for creating new sandboxes (`fx sandbox snapshot save`).
    snapshot: ?BaseSnapshot = null,
};

pub const default_provider = "vercel";
const default_grace_ms: u32 = 5000;
const min_grace_ms: i64 = 1000;
const max_grace_ms: i64 = 60000;
const max_env_name_len = 64;
const max_path_entries = 50;
const max_path_bytes = 1024;
const max_provider_name_len = 63;
const max_snapshot_field_len = 256;
pub const max_snapshot_id_len = 128;
pub const max_pending_remove = 8;
const known_keys = [_][]const u8{ "grace_ms", "rules", "workspaces", "env", "include", "bring_back", "vcpus", "copy", "provider", "snapshot" };
const known_snapshot_keys = [_][]const u8{ "id", "host_id", "provider", "destination", "org_id", "project_id", "created_ms", "size_bytes", "pending_remove" };

/// Pure validator for provider snapshot IDs. Allows safe identifier tokens
/// (`[A-Za-z0-9][A-Za-z0-9._:-]{0,127}` with no `..`) so path-like values
/// such as `../victim` are rejected before reaching any provider RPC.
pub fn isSafeSnapshotId(s: []const u8) bool {
    if (s.len == 0 or s.len > max_snapshot_id_len) return false;
    if (!std.ascii.isAlphanumeric(s[0])) return false;
    if (std.mem.find(u8, s, "..") != null) return false;
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
        if (!ok) return false;
    }
    return true;
}
/// Names that `env` refuses, so a config never passes a Vercel token to a run.
const vercel_token_names = [_][]const u8{ "VERCEL_TOKEN", "VERCEL_AUTH_TOKEN", "VERCEL_OIDC_TOKEN" };

test "copy lists folders, expanding ~/, or says all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    const all = try parse(arena_state.allocator(), "{\"copy\":\"all\"}", "/Users/example", &diagnostic);
    try std.testing.expect(all.copy.all);
    const listed = try parse(arena_state.allocator(), "{\"copy\":[\"/Users/example/code\",\"~/work\"]}", "/Users/example", &diagnostic);
    try std.testing.expect(!listed.copy.all);
    try std.testing.expectEqual(@as(usize, 2), listed.copy.folders.len);
    try std.testing.expectEqualStrings("/Users/example/code", listed.copy.folders[0]);
    try std.testing.expectEqualStrings("/Users/example/work", listed.copy.folders[1]);
    const none = try parse(arena_state.allocator(), "{\"copy\":[]}", "/Users/example", &diagnostic);
    try std.testing.expect(!none.copy.all);
    try std.testing.expectEqual(@as(usize, 0), none.copy.folders.len);
    const absent = try parse(arena_state.allocator(), "{}", "/Users/example", &diagnostic);
    try std.testing.expect(!absent.copy.all);
    try std.testing.expectEqual(@as(usize, 0), absent.copy.folders.len);
}

test "copy refuses any other shape, and names the field" {
    const cases = [_]struct { text: []const u8, message: []const u8 }{
        .{ .text = "{\"copy\":\"some\"}", .message = "copy: must be \"all\" or a list of folders" },
        .{ .text = "{\"copy\":{}}", .message = "copy: must be \"all\" or a list of folders" },
        .{ .text = "{\"copy\":[1]}", .message = "copy[0]: must be a folder string" },
        .{ .text = "{\"copy\":[\"code\"]}", .message = "copy[0]: folder must be absolute or start with ~/" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(error.InvalidSandboxConfig, parse(arena_state.allocator(), case.text, "/Users/example", &diagnostic));
        try std.testing.expectEqualStrings(case.message, diagnostic.message);
    }
}

/// Parses the config text. On failure, `diagnostic` names the field that is
/// wrong and the error is `InvalidSandboxConfig`. `home` expands `~/`. The
/// strings in the result live in `arena`.
pub fn parse(
    arena: std.mem.Allocator,
    text: []const u8,
    home: []const u8,
    diagnostic: *Diagnostic,
) ParseError!Config {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diagnostic, "config: not valid JSON"),
    };
    const object = switch (root) {
        .object => |fields| fields,
        else => return fail(diagnostic, "config: must be a JSON object"),
    };
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!contains(&known_keys, key)) return failLabel(arena, diagnostic, key, ": unknown key");
    }

    const grace_ms: u32 = if (object.get("grace_ms")) |value|
        try parseGraceMs(diagnostic, value)
    else
        default_grace_ms;
    const rules: []const Rule = if (object.get("rules")) |value|
        try parseRules(arena, diagnostic, value)
    else
        &.{};
    const workspaces: []const Workspace = if (object.get("workspaces")) |value|
        try parseWorkspaces(arena, diagnostic, home, value)
    else
        &.{};
    const env: []const []const u8 = if (object.get("env")) |value|
        try parseEnv(arena, diagnostic, value)
    else
        &.{};
    const include: []const FolderPaths = if (object.get("include")) |value|
        try parseFolderPaths(arena, diagnostic, home, "include", value)
    else
        &.{};
    const bring_back: []const FolderPaths = if (object.get("bring_back")) |value|
        try parseFolderPaths(arena, diagnostic, home, "bring_back", value)
    else
        &.{};
    const vcpus: ?u8 = if (object.get("vcpus")) |value|
        try parseVcpus(diagnostic, value)
    else
        null;
    const copy: copy_scope.Copy = if (object.get("copy")) |value|
        try parseCopy(arena, diagnostic, home, value)
    else
        .{};
    const provider: []const u8 = if (object.get("provider")) |value|
        try parseProvider(arena, diagnostic, home, value)
    else
        default_provider;
    const snapshot: ?BaseSnapshot = if (object.get("snapshot")) |value|
        try parseSnapshot(arena, diagnostic, value)
    else
        null;

    return .{
        .grace_ms = grace_ms,
        .rules = rules,
        .workspaces = workspaces,
        .env = env,
        .include = include,
        .bring_back = bring_back,
        .vcpus = vcpus,
        .copy = copy,
        .provider = provider,
        .snapshot = snapshot,
    };
}

/// The largest config file fx reads, and the largest it writes: a file of
/// exactly this size is read. `readFileToEnd` refuses a file of its limit or
/// more, so readers pass `max_bytes + 1`.
pub const max_bytes: usize = 256 * 1024;

/// write compares with what this process loaded (spec U9). The object is written
/// in canonical form (keys sorted at every level, no whitespace) and hashed with
/// SHA-256, so the file's formatting and key order do not change it. `null` is a
/// missing file.
/// The `include` paths for a workspace root: those of the longest folder that
/// contains the root, or none.
pub fn includeFor(cfg: *const Config, workspace_root: []const u8) []const []const u8 {
    return pathsCovering(cfg.include, workspace_root);
}

/// The `bring_back` paths for a workspace root, chosen as `includeFor` chooses.
pub fn bringBackFor(cfg: *const Config, workspace_root: []const u8) []const []const u8 {
    return pathsCovering(cfg.bring_back, workspace_root);
}

fn pathsCovering(lists: []const FolderPaths, workspace_root: []const u8) []const []const u8 {
    const none: []const []const u8 = &.{};
    const index = longestCovering(lists, workspace_root) orelse return none;
    return lists[index].paths;
}

/// The index of the longest entry in `folders` whose `folder` contains
/// `workspace_root`, or null. `workspaces` and the path lists both use it, and
/// `decide.zig` uses it for the folder default.
pub fn longestCovering(folders: anytype, workspace_root: []const u8) ?usize {
    var best: ?usize = null;
    for (folders, 0..) |entry, index| {
        if (!pathing.pathInside(entry.folder, workspace_root)) continue;
        if (best) |current| {
            if (folders[current].folder.len >= entry.folder.len) continue;
        }
        best = index;
    }
    return best;
}

/// path that `home` expands. A name that contains `/` must be absolute.
fn parseProvider(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    value: std.json.Value,
) ParseError![]const u8 {
    const raw = switch (value) {
        .string => |s| s,
        else => return fail(diagnostic, "provider: must be a string"),
    };
    if (raw.len == 0) return fail(diagnostic, "provider: must not be empty");
    if (raw.len > max_path_bytes) return fail(diagnostic, "provider: longer than 1024 bytes");
    if (std.mem.findScalar(u8, raw, 0) != null) return fail(diagnostic, "provider: contains NUL byte");

    if (std.mem.startsWith(u8, raw, "~/")) {
        if (home.len == 0 or home[0] != '/') return fail(diagnostic, "provider: ~/ requires an absolute home directory");
        const suffix = raw[2..];
        if (suffix.len == 0) return fail(diagnostic, "provider: path must name an executable");
        return try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), suffix });
    }
    if (std.mem.findScalar(u8, raw, '/') != null) {
        if (raw[0] != '/') return fail(diagnostic, "provider: path must be absolute or start with ~/");
        return try arena.dupe(u8, raw);
    }
    if (raw.len > max_provider_name_len) return fail(diagnostic, "provider: name longer than 63 characters");
    for (raw, 0..) |c, i| {
        const ok = if (i == 0)
            ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))
        else
            ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-');
        if (!ok) return fail(diagnostic, "provider: name must match [a-z0-9][a-z0-9-]* or be an absolute path");
    }
    return try arena.dupe(u8, raw);
}

fn hasControlBytes(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn parseSnapshotString(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    fields: std.json.ObjectMap,
    key: []const u8,
    max_len: usize,
    required: bool,
    reject_whitespace: bool,
) ParseError!?[]const u8 {
    const val = fields.get(key) orelse {
        if (required) return failDotKey(arena, diagnostic, "snapshot", key, ": required");
        return null;
    };
    const raw = switch (val) {
        .null => {
            if (required) return failDotKey(arena, diagnostic, "snapshot", key, ": must be a string");
            return null;
        },
        .string => |s| s,
        else => return failDotKey(arena, diagnostic, "snapshot", key, ": must be a string"),
    };
    if (required and raw.len == 0) return failDotKey(arena, diagnostic, "snapshot", key, ": must not be empty");
    if (raw.len > max_len) return failDotKey(arena, diagnostic, "snapshot", key, ": too long");
    if (hasControlBytes(raw)) return failDotKey(arena, diagnostic, "snapshot", key, ": contains control character");
    if (reject_whitespace) {
        for (raw) |c| {
            if (std.ascii.isWhitespace(c)) return failDotKey(arena, diagnostic, "snapshot", key, ": must not contain whitespace");
        }
    }
    if (!required and raw.len == 0) return null;
    return try arena.dupe(u8, raw);
}

fn parseSnapshot(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
) ParseError!BaseSnapshot {
    const fields = switch (value) {
        .object => |m| m,
        else => return fail(diagnostic, "snapshot: must be an object"),
    };
    var keys = fields.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!contains(&known_snapshot_keys, key)) {
            return failDotKey(arena, diagnostic, "snapshot", key, ": unknown key");
        }
    }
    const id = (try parseSnapshotString(arena, diagnostic, fields, "id", max_snapshot_id_len, true, true)).?;
    if (!isSafeSnapshotId(id)) {
        return fail(diagnostic, "snapshot.id: must be a safe identifier without path separators or ..");
    }
    const host_id = (try parseSnapshotString(arena, diagnostic, fields, "host_id", 64, true, true)).?;
    const provider_name = (try parseSnapshotString(arena, diagnostic, fields, "provider", max_path_bytes, true, false)).?;
    const destination = (try parseSnapshotString(arena, diagnostic, fields, "destination", max_snapshot_field_len, false, false)) orelse "";
    const org_id = try parseSnapshotString(arena, diagnostic, fields, "org_id", max_snapshot_field_len, false, false);
    const project_id = try parseSnapshotString(arena, diagnostic, fields, "project_id", max_snapshot_field_len, false, false);

    const created_ms: ?i64 = if (fields.get("created_ms")) |v| switch (v) {
        .null => null,
        .integer => |n| n,
        else => return fail(diagnostic, "snapshot.created_ms: must be an integer"),
    } else null;

    const size_bytes: ?u64 = if (fields.get("size_bytes")) |v| switch (v) {
        .null => null,
        .integer => |n| if (n >= 0) @intCast(n) else return fail(diagnostic, "snapshot.size_bytes: must be non-negative"),
        else => return fail(diagnostic, "snapshot.size_bytes: must be an integer"),
    } else null;

    var pending_remove: []const []const u8 = &.{};
    if (fields.get("pending_remove")) |pv| switch (pv) {
        .null => {},
        .array => |arr| {
            if (arr.items.len > max_pending_remove) {
                return fail(diagnostic, "snapshot.pending_remove: too many entries");
            }
            const out = try arena.alloc([]const u8, arr.items.len);
            for (arr.items, 0..) |item, idx| {
                const raw = switch (item) {
                    .string => |s| s,
                    else => return fail(diagnostic, "snapshot.pending_remove: entries must be strings"),
                };
                if (!isSafeSnapshotId(raw)) {
                    return fail(diagnostic, "snapshot.pending_remove: entry must be a safe snapshot identifier");
                }
                out[idx] = try arena.dupe(u8, raw);
            }
            pending_remove = out;
        },
        else => return fail(diagnostic, "snapshot.pending_remove: must be an array of snapshot IDs"),
    };

    return .{
        .id = id,
        .host_id = host_id,
        .provider = provider_name,
        .destination = destination,
        .org_id = org_id,
        .project_id = project_id,
        .created_ms = created_ms,
        .size_bytes = size_bytes,
        .pending_remove = pending_remove,
    };
}

fn parseGraceMs(diagnostic: *Diagnostic, value: std.json.Value) ParseError!u32 {
    const number: i64 = switch (value) {
        .integer => |int| int,
        else => return fail(diagnostic, "grace_ms: must be an integer"),
    };
    if (number < min_grace_ms or number > max_grace_ms) {
        return fail(diagnostic, "grace_ms: must be from 1000 to 60000");
    }
    return @intCast(number);
}

fn parseRules(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
) ParseError![]const Rule {
    const items = switch (value) {
        .array => |array| array.items,
        else => return fail(diagnostic, "rules: must be an array"),
    };
    const rules = try arena.alloc(Rule, items.len);
    for (items, 0..) |item, index| {
        const label = try indexLabel(arena, "rules", index);
        rules[index] = try parseRule(arena, diagnostic, item, label);
    }
    return rules;
}

fn parseRule(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
    label: []const u8,
) ParseError!Rule {
    const fields = switch (value) {
        .object => |map| map,
        else => return failLabel(arena, diagnostic, label, ": must be an object"),
    };
    var keys = fields.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "command") and !std.mem.eql(u8, key, "runner")) {
            return failDotKey(arena, diagnostic, label, key, ": unknown key");
        }
    }
    const command = try requiredString(arena, diagnostic, fields, label, "command");
    const pattern = std.mem.trim(u8, command, &std.ascii.whitespace);
    if (pattern.len == 0) return failLabel(arena, diagnostic, label, ".command: must not be empty");
    const runner_text = try requiredString(arena, diagnostic, fields, label, "runner");
    const runner_label = try concat3(arena, label, ".runner", "");
    return .{
        .pattern = pattern,
        .target = try parseTarget(arena, diagnostic, runner_text, runner_label),
    };
}

fn parseWorkspaces(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    value: std.json.Value,
) ParseError![]const Workspace {
    const fields = switch (value) {
        .object => |map| map,
        else => return fail(diagnostic, "workspaces: must be an object"),
    };
    const workspaces = try arena.alloc(Workspace, fields.count());
    var folders: collections.StringArrayMap(void) = .empty;
    var keys = fields.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        const raw = entry.key_ptr.*;
        const label = try concat3(arena, "workspaces[\"", raw, "\"]");
        const folder = try normalizeFolder(arena, diagnostic, home, raw, label);
        const slot = try folders.getOrPut(arena, folder);
        if (slot.found_existing) return failLabel(arena, diagnostic, label, ": duplicate folder");
        const text = switch (entry.value_ptr.*) {
            .string => |string| string,
            else => return failLabel(arena, diagnostic, label, ": must be a runner string"),
        };
        workspaces[index] = .{
            .folder = folder,
            .target = try parseTarget(arena, diagnostic, text, label),
        };
    }
    return workspaces;
}

/// `copy` is "all" or a list of folders. Each folder is normalized like the
/// other folder keys, so `~/` expands with `home`.
fn parseCopy(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    value: std.json.Value,
) ParseError!copy_scope.Copy {
    switch (value) {
        .string => |text| {
            if (std.mem.eql(u8, text, "all")) return .{ .all = true };
            return fail(diagnostic, "copy: must be \"all\" or a list of folders");
        },
        .array => |items| {
            const folders = try arena.alloc([]const u8, items.items.len);
            for (items.items, 0..) |item, index| {
                const label = try fmt_rt.allocPrint(arena, "copy[{d}]", .{index});
                const raw = switch (item) {
                    .string => |text| text,
                    else => return failLabel(arena, diagnostic, label, ": must be a folder string"),
                };
                folders[index] = try normalizeFolder(arena, diagnostic, home, raw, label);
            }
            return .{ .folders = folders };
        },
        else => return fail(diagnostic, "copy: must be \"all\" or a list of folders"),
    }
}

/// An absolute, normalized folder. `~/` expands with `home`. Empty and `.`
/// segments are dropped, and a `..` segment is an error.
fn normalizeFolder(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    raw: []const u8,
    label: []const u8,
) ParseError![]const u8 {
    const expanded = try expandHome(arena, diagnostic, home, raw, label);
    if (!std.mem.startsWith(u8, expanded, "/")) {
        return failLabel(arena, diagnostic, label, ": folder must be absolute or start with ~/");
    }
    var folder: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, expanded, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            return failLabel(arena, diagnostic, label, ": folder must not contain .. segments");
        }
        try folder.append(arena, '/');
        try folder.appendSlice(arena, part);
    }
    if (folder.items.len == 0) return "/";
    return folder.items;
}

/// A runner string: `local` or `remote`. This build has no other runner.
fn parseTarget(arena: std.mem.Allocator, diagnostic: *Diagnostic, text: []const u8, label: []const u8) ParseError!Target {
    if (std.mem.eql(u8, text, "local")) return .{ .placement = .local };
    if (std.mem.eql(u8, text, "remote")) return .{ .placement = .remote };
    return failParts(arena, diagnostic, &.{ label, ": unknown runner \"", text, "\"" });
}

fn parseEnv(arena: std.mem.Allocator, diagnostic: *Diagnostic, value: std.json.Value) ParseError![]const []const u8 {
    const names = try stringArray(arena, diagnostic, value, "env");
    var seen: collections.StringArrayMap(void) = .empty;
    for (names, 0..) |name, index| {
        if (name.len > max_env_name_len) {
            return failIndex(arena, diagnostic, "env", index, ": longer than 64 characters");
        }
        if (!isEnvName(name)) {
            return failIndexQuoted(arena, diagnostic, "env", index, ": \"", name, "\" is not an environment variable name");
        }
        if (contains(&vercel_token_names, name)) {
            return failIndexQuoted(arena, diagnostic, "env", index, ": \"", name, "\" is a Vercel token name, and env refuses it");
        }
        const slot = try seen.getOrPut(arena, name);
        if (slot.found_existing) return failIndexQuoted(arena, diagnostic, "env", index, ": duplicate \"", name, "\"");
    }
    return names;
}

/// The Vercel destination: six strings and the backend name.
/// `include` or `bring_back`: an object whose keys are folders, as in
/// `workspaces`, and whose values are lists of repo paths.
fn parseFolderPaths(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    field: []const u8,
    value: std.json.Value,
) ParseError![]const FolderPaths {
    const fields = switch (value) {
        .object => |map| map,
        else => return failLabel(arena, diagnostic, field, ": must be an object"),
    };
    const lists = try arena.alloc(FolderPaths, fields.count());
    var folders: collections.StringArrayMap(void) = .empty;
    var keys = fields.iterator();
    var index: usize = 0;
    while (keys.next()) |entry| : (index += 1) {
        const raw = entry.key_ptr.*;
        const label = try concatParts(arena, &.{ field, "[\"", raw, "\"]" });
        const folder = try normalizeFolder(arena, diagnostic, home, raw, label);
        const slot = try folders.getOrPut(arena, folder);
        if (slot.found_existing) return failLabel(arena, diagnostic, label, ": duplicate folder");
        const paths = try parsePaths(arena, diagnostic, entry.value_ptr.*, label);
        lists[index] = .{ .folder = folder, .paths = paths };
    }
    return lists;
}

/// The repo paths of one folder. `label` names the folder key in messages.
fn parsePaths(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
    label: []const u8,
) ParseError![]const []const u8 {
    const paths = try stringArray(arena, diagnostic, value, label);
    if (paths.len > max_path_entries) {
        return failLabel(arena, diagnostic, label, comptime std.fmt.comptimePrint(": must have at most {d} entries", .{max_path_entries}));
    }
    for (paths, 0..) |path, index| {
        const item_label = try indexLabel(arena, label, index);
        try validatePath(arena, diagnostic, path, item_label);
    }
    return paths;
}

/// A repo path that a remote run may send or bring back: not empty, at most
/// 1,024 bytes, relative, and made of plain names. It has no `.` or `..`
/// segment, no empty segment, no trailing `/`, and no `.git` component in any case.
pub fn validatePath(arena: std.mem.Allocator, diagnostic: *Diagnostic, text: []const u8, label: []const u8) ParseError!void {
    if (text.len == 0) return failLabel(arena, diagnostic, label, ": must not be empty");
    if (text.len > max_path_bytes) {
        return failLabel(arena, diagnostic, label, comptime std.fmt.comptimePrint(": longer than {d} bytes", .{max_path_bytes}));
    }
    if (std.mem.startsWith(u8, text, "/")) return failLabel(arena, diagnostic, label, ": must be a relative path");
    if (std.mem.endsWith(u8, text, "/")) return failLabel(arena, diagnostic, label, ": must not end with /");
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return failLabel(arena, diagnostic, label, ": must not contain empty segments");
        if (std.mem.eql(u8, part, ".")) return failLabel(arena, diagnostic, label, ": must not contain . segments");
        if (std.mem.eql(u8, part, "..")) return failLabel(arena, diagnostic, label, ": must not contain .. segments");
        if (std.ascii.eqlIgnoreCase(part, ".git")) {
            return failLabel(arena, diagnostic, label, ": must not contain a .git component");
        }
    }
}

/// The sandbox size. Vercel offers these sizes; anything else is an error.
fn parseVcpus(diagnostic: *Diagnostic, value: std.json.Value) ParseError!u8 {
    const number: i64 = switch (value) {
        .integer => |int| int,
        else => return fail(diagnostic, "vcpus: must be 1, 2, 4, 6, or 8"),
    };
    switch (number) {
        1, 2, 4, 6, 8 => return @intCast(number),
        else => return fail(diagnostic, "vcpus: must be 1, 2, 4, 6, or 8"),
    }
}

/// A JSON array whose items are all strings. `label` names the array in messages.
fn stringArray(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    value: std.json.Value,
    label: []const u8,
) ParseError![][]const u8 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return failLabel(arena, diagnostic, label, ": must be an array of strings"),
    };
    const out = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| {
        out[index] = switch (item) {
            .string => |text| text,
            else => return failIndex(arena, diagnostic, label, index, ": must be a string"),
        };
    }
    return out;
}

/// The string at `label.key`. A missing key or a non-string value is an error.
fn requiredString(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    fields: std.json.ObjectMap,
    label: []const u8,
    key: []const u8,
) ParseError![]const u8 {
    const value = fields.get(key) orelse return failDotKey(arena, diagnostic, label, key, ": required");
    return switch (value) {
        .string => |text| text,
        else => return failDotKey(arena, diagnostic, label, key, ": must be a string"),
    };
}

/// Expands a leading `~/` with `home`. Other text is returned unchanged.
fn expandHome(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    home: []const u8,
    text: []const u8,
    label: []const u8,
) ParseError![]const u8 {
    if (!std.mem.startsWith(u8, text, "~/")) return text;
    if (home.len == 0) return failLabel(arena, diagnostic, label, ": ~/ needs a home folder");
    return concat3(arena, std.mem.trimEnd(u8, home, "/"), "/", text[2..]);
}

fn isEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |byte, index| {
        const valid = switch (byte) {
            'A'...'Z', 'a'...'z', '_' => true,
            '0'...'9' => index > 0,
            else => false,
        };
        if (!valid) return false;
    }
    return true;
}

fn contains(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

fn fail(diagnostic: *Diagnostic, message: []const u8) ParseError {
    diagnostic.message = message;
    return error.InvalidSandboxConfig;
}

noinline fn concatParts(arena: std.mem.Allocator, parts: []const []const u8) std.mem.Allocator.Error![]u8 {
    return std.mem.concat(arena, u8, parts);
}

noinline fn concat3(arena: std.mem.Allocator, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error![]u8 {
    return concatParts(arena, &.{ a, b, c });
}

noinline fn indexLabel(arena: std.mem.Allocator, prefix: []const u8, index: usize) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(arena, "{s}[{d}]", .{ prefix, index });
}

noinline fn failParts(arena: std.mem.Allocator, diagnostic: *Diagnostic, parts: []const []const u8) ParseError {
    diagnostic.message = concatParts(arena, parts) catch return error.OutOfMemory;
    return error.InvalidSandboxConfig;
}

noinline fn failLabel(arena: std.mem.Allocator, diagnostic: *Diagnostic, label: []const u8, suffix: []const u8) ParseError {
    return failParts(arena, diagnostic, &.{ label, suffix });
}

noinline fn failDotKey(arena: std.mem.Allocator, diagnostic: *Diagnostic, label: []const u8, key: []const u8, suffix: []const u8) ParseError {
    return failParts(arena, diagnostic, &.{ label, ".", key, suffix });
}

noinline fn failIndex(arena: std.mem.Allocator, diagnostic: *Diagnostic, prefix: []const u8, index: usize, suffix: []const u8) ParseError {
    const label = indexLabel(arena, prefix, index) catch return error.OutOfMemory;
    return failLabel(arena, diagnostic, label, suffix);
}

noinline fn failIndexQuoted(
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    prefix: []const u8,
    index: usize,
    mid: []const u8,
    word: []const u8,
    suffix: []const u8,
) ParseError {
    const label = indexLabel(arena, prefix, index) catch return error.OutOfMemory;
    return failParts(arena, diagnostic, &.{ label, mid, word, suffix });
}

const home_folder = "/Users/example";

fn expectRejected(text: []const u8, home: []const u8, message: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.InvalidSandboxConfig, parse(arena_state.allocator(), text, home, &diagnostic));
    try std.testing.expectEqualStrings(message, diagnostic.message);
}

fn repeated(arena: std.mem.Allocator, byte: u8, count: usize) ![]u8 {
    const out = try arena.alloc(u8, count);
    @memset(out, byte);
    return out;
}

test "every schema error names the field it failed on" {
    const Case = struct {
        text: []const u8,
        home: []const u8 = home_folder,
        message: []const u8,
    };
    const cases = [_]Case{
        .{ .text = "not json", .message = "config: not valid JSON" },
        .{ .text = "[]", .message = "config: must be a JSON object" },
        .{ .text = "{\"grace\":1000}", .message = "grace: unknown key" },
        .{ .text = "{\"rules\":{}}", .message = "rules: must be an array" },
        .{ .text = "{\"rules\":[\"ls\"]}", .message = "rules[0]: must be an object" },
        .{ .text = "{\"rules\":[{\"command\":\"ls\",\"runner\":\"local\",\"shell\":\"x\"}]}", .message = "rules[0].shell: unknown key" },
        .{ .text = "{\"rules\":[{\"command\":\"ls\",\"placement\":\"local\"}]}", .message = "rules[0].placement: unknown key" },
        .{ .text = "{\"rules\":[{\"command\":\"ls\"}]}", .message = "rules[0].runner: required" },
        .{ .text = "{\"rules\":[{\"runner\":\"local\"}]}", .message = "rules[0].command: required" },
        .{ .text = "{\"rules\":[{\"command\":1,\"runner\":\"local\"}]}", .message = "rules[0].command: must be a string" },
        .{ .text = "{\"rules\":[{\"command\":\"  \",\"runner\":\"local\"}]}", .message = "rules[0].command: must not be empty" },
        .{ .text = "{\"rules\":[{\"command\":\"ls\",\"runner\":\"local\"},{\"command\":\"ls\",\"runner\":\"local\"},{\"command\":\"ls\",\"runner\":\"sandbox\"}]}", .message = "rules[2].runner: unknown runner \"sandbox\"" },
        .{ .text = "{\"grace_ms\":999}", .message = "grace_ms: must be from 1000 to 60000" },
        .{ .text = "{\"grace_ms\":60001}", .message = "grace_ms: must be from 1000 to 60000" },
        .{ .text = "{\"grace_ms\":1.5}", .message = "grace_ms: must be an integer" },
        .{ .text = "{\"grace_ms\":\"5000\"}", .message = "grace_ms: must be an integer" },
        .{ .text = "{\"env\":\"PATH\"}", .message = "env: must be an array of strings" },
        .{ .text = "{\"env\":[\"1X\"]}", .message = "env[0]: \"1X\" is not an environment variable name" },
        .{ .text = "{\"env\":[\"A-B\"]}", .message = "env[0]: \"A-B\" is not an environment variable name" },
        .{ .text = "{\"env\":[\"\"]}", .message = "env[0]: \"\" is not an environment variable name" },
        .{ .text = "{\"env\":[\"PATH\",\"PATH\"]}", .message = "env[1]: duplicate \"PATH\"" },
        .{ .text = "{\"env\":[\"VERCEL_TOKEN\"]}", .message = "env[0]: \"VERCEL_TOKEN\" is a Vercel token name, and env refuses it" },
        .{ .text = "{\"env\":[\"PATH\",\"VERCEL_AUTH_TOKEN\"]}", .message = "env[1]: \"VERCEL_AUTH_TOKEN\" is a Vercel token name, and env refuses it" },
        .{ .text = "{\"env\":[\"VERCEL_OIDC_TOKEN\"]}", .message = "env[0]: \"VERCEL_OIDC_TOKEN\" is a Vercel token name, and env refuses it" },
        .{ .text = "{\"workspaces\":[]}", .message = "workspaces: must be an object" },
        .{ .text = "{\"workspaces\":{\"repo\":\"remote\"}}", .message = "workspaces[\"repo\"]: folder must be absolute or start with ~/" },
        .{ .text = "{\"workspaces\":{\"~/repo\":\"remote\"}}", .home = "", .message = "workspaces[\"~/repo\"]: ~/ needs a home folder" },
        .{ .text = "{\"workspaces\":{\"/a/../b\":\"remote\"}}", .message = "workspaces[\"/a/../b\"]: folder must not contain .. segments" },
        .{ .text = "{\"workspaces\":{\"/a\":\"remote\",\"/a/\":\"local\"}}", .message = "workspaces[\"/a/\"]: duplicate folder" },
        .{ .text = "{\"workspaces\":{\"/a\":\"sandbox\"}}", .message = "workspaces[\"/a\"]: unknown runner \"sandbox\"" },
        .{ .text = "{\"workspaces\":{\"/a\":1}}", .message = "workspaces[\"/a\"]: must be a runner string" },
        .{ .text = "{\"provider\":[\"~/bin/x\"]}", .message = "provider: must be a string" },
        .{ .text = "{\"provider\":\"\"}", .message = "provider: must not be empty" },
        .{ .text = "{\"provider\":\"rel/bin\"}", .message = "provider: path must be absolute or start with ~/" },
        .{ .text = "{\"provider\":\"BadName\"}", .message = "provider: name must match [a-z0-9][a-z0-9-]* or be an absolute path" },
        .{ .text = "{\"provider_args\":[\"--json\"]}", .message = "provider_args: unknown key" },
        .{ .text = "{\"profiles\":{\"media\":[\"--gpu\"]}}", .message = "profiles: unknown key" },
        .{ .text = "{\"remote\":{\"backend\":\"vercel\",\"team_id\":\"t\"}}", .message = "remote: unknown key" },
        .{ .text = "{\"rules\":[{\"command\":\"ls\",\"runner\":\"isolated\"}]}", .message = "rules[0].runner: unknown runner \"isolated\"" },
        .{ .text = "{\"workspaces\":{\"/a\":\"isolated\"}}", .message = "workspaces[\"/a\"]: unknown runner \"isolated\"" },
        .{ .text = "{\"workspaces\":{\"/a\":\"isolated:media\"}}", .message = "workspaces[\"/a\"]: unknown runner \"isolated:media\"" },
        .{ .text = "{\"include\":[]}", .message = "include: must be an object" },
        .{ .text = "{\"include\":{\"repo\":[]}}", .message = "include[\"repo\"]: folder must be absolute or start with ~/" },
        .{ .text = "{\"include\":{\"/a/../b\":[]}}", .message = "include[\"/a/../b\"]: folder must not contain .. segments" },
        .{ .text = "{\"include\":{\"/a\":[],\"/a/\":[]}}", .message = "include[\"/a/\"]: duplicate folder" },
        .{ .text = "{\"include\":{\"/a\":\"x\"}}", .message = "include[\"/a\"]: must be an array of strings" },
        .{ .text = "{\"include\":{\"/a\":[1]}}", .message = "include[\"/a\"][0]: must be a string" },
        .{ .text = "{\"include\":{\"/a\":[\"\"]}}", .message = "include[\"/a\"][0]: must not be empty" },
        .{ .text = "{\"include\":{\"/a\":[\"/etc/hosts\"]}}", .message = "include[\"/a\"][0]: must be a relative path" },
        .{ .text = "{\"include\":{\"/a\":[\"b/../c\"]}}", .message = "include[\"/a\"][0]: must not contain .. segments" },
        .{ .text = "{\"include\":{\"/a\":[\".git/config\"]}}", .message = "include[\"/a\"][0]: must not contain a .git component" },
        .{ .text = "{\"include\":{\"/a\":[\"x/.GIT/y\"]}}", .message = "include[\"/a\"][0]: must not contain a .git component" },
        .{ .text = "{\"bring_back\":{\"/a\":[\"/x\"]}}", .message = "bring_back[\"/a\"][0]: must be a relative path" },
        .{ .text = "{\"include\":{\"/a\":[\".\"]}}", .message = "include[\"/a\"][0]: must not contain . segments" },
        .{ .text = "{\"include\":{\"/a\":[\"./a\"]}}", .message = "include[\"/a\"][0]: must not contain . segments" },
        .{ .text = "{\"include\":{\"/a\":[\"a/./b\"]}}", .message = "include[\"/a\"][0]: must not contain . segments" },
        .{ .text = "{\"include\":{\"/a\":[\"a//b\"]}}", .message = "include[\"/a\"][0]: must not contain empty segments" },
        .{ .text = "{\"include\":{\"/a\":[\"zig-out/bin/\"]}}", .message = "include[\"/a\"][0]: must not end with /" },
        .{ .text = "{\"bring_back\":{\"/a\":[\"out/\"]}}", .message = "bring_back[\"/a\"][0]: must not end with /" },
        .{ .text = "{\"bring_back\":{\"/a\":[\"./x\"]}}", .message = "bring_back[\"/a\"][0]: must not contain . segments" },
        .{ .text = "{\"vcpus\":3}", .message = "vcpus: must be 1, 2, 4, 6, or 8" },
        .{ .text = "{\"vcpus\":\"4\"}", .message = "vcpus: must be 1, 2, 4, 6, or 8" },
        .{ .text = "{\"vcpus\":10}", .message = "vcpus: must be 1, 2, 4, 6, or 8" },
    };
    for (cases) |case| try expectRejected(case.text, case.home, case.message);
}

test "env refuses each Vercel token name and keeps other Vercel names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};

    const cfg = try parse(arena, "{\"env\":[\"VERCEL_TOKEN_X\",\"VERCEL_PROJECT_ID\"]}", home_folder, &diagnostic);
    try std.testing.expectEqual(@as(usize, 2), cfg.env.len);
    try std.testing.expectEqualStrings("VERCEL_PROJECT_ID", cfg.env[1]);

    for (vercel_token_names) |name| {
        const text = try arena.print("{{\"env\":[\"{s}\"]}}", .{name});
        const message = try arena.print("env[0]: \"{s}\" is a Vercel token name, and env refuses it", .{name});
        try expectRejected(text, home_folder, message);
    }
}

test "include and bring_back normalize folder keys and keep their paths in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const cfg = try parse(
        arena,
        "{\"include\":{\"~/repo/\":[\".env.local\",\"config/local.json\"]},\"bring_back\":{\"/w/repo\":[\"out/result.json\"]}}",
        home_folder,
        &diagnostic,
    );
    try std.testing.expectEqual(@as(usize, 1), cfg.include.len);
    try std.testing.expectEqualStrings("/Users/example/repo", cfg.include[0].folder);
    try std.testing.expectEqual(@as(usize, 2), cfg.include[0].paths.len);
    try std.testing.expectEqualStrings(".env.local", cfg.include[0].paths[0]);
    try std.testing.expectEqualStrings("config/local.json", cfg.include[0].paths[1]);
    try std.testing.expectEqualStrings("/w/repo", cfg.bring_back[0].folder);
    try std.testing.expectEqualStrings("out/result.json", cfg.bring_back[0].paths[0]);

    const empty = try parse(arena, "{\"include\":{\"/a\":[]}}", home_folder, &diagnostic);
    try std.testing.expectEqual(@as(usize, 0), empty.include[0].paths.len);
}

test "vcpus takes 1, 2, 4, 6, or 8, and is null when absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    for ([_]u8{ 1, 2, 4, 6, 8 }) |want| {
        const text = try arena.print("{{\"vcpus\":{d}}}", .{want});
        const cfg = try parse(arena, text, home_folder, &diagnostic);
        try std.testing.expectEqual(@as(?u8, want), cfg.vcpus);
    }
    const none = try parse(arena, "{}", home_folder, &diagnostic);
    try std.testing.expectEqual(@as(?u8, null), none.vcpus);
}

test "the new keys are absent by default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    const cfg = try parse(arena_state.allocator(), "{}", home_folder, &diagnostic);
    try std.testing.expectEqual(@as(usize, 0), cfg.include.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.bring_back.len);
    try std.testing.expectEqual(@as(?u8, null), cfg.vcpus);
}

fn pathListText(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{\"include\":{\"/a\":[");
    for (0..count) |index| {
        if (index > 0) try text.append(arena, ',');
        try text.appendSlice(arena, "\"x\"");
    }
    try text.appendSlice(arena, "]}}");
    return text.items;
}

test "include paths keep their 1,024 byte and 50 entry limits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};

    const max_path = try repeated(arena, 'a', 1024);
    const max_text = try arena.print("{{\"include\":{{\"/a\":[\"{s}\"]}}}}", .{max_path});
    const cfg = try parse(arena, max_text, home_folder, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1024), cfg.include[0].paths[0].len);

    const too_long = try repeated(arena, 'a', 1025);
    const long_text = try arena.print("{{\"include\":{{\"/a\":[\"{s}\"]}}}}", .{too_long});
    try expectRejected(long_text, home_folder, "include[\"/a\"][0]: longer than 1024 bytes");

    const fifty = try parse(arena, try pathListText(arena, 50), home_folder, &diagnostic);
    try std.testing.expectEqual(@as(usize, 50), fifty.include[0].paths.len);
    try expectRejected(try pathListText(arena, 51), home_folder, "include[\"/a\"]: must have at most 50 entries");
}

test "includeFor and bringBackFor give the longest folder that covers the root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    const cfg = try parse(
        arena_state.allocator(),
        "{\"include\":{\"/Users/example/repo\":[\"a\"],\"/Users/example/repo/app\":[\"b\"]},\"bring_back\":{\"~/repo/\":[\"x\"]}}",
        home_folder,
        &diagnostic,
    );
    try std.testing.expectEqualStrings("b", includeFor(&cfg, "/Users/example/repo/app/src")[0]);
    try std.testing.expectEqualStrings("a", includeFor(&cfg, "/Users/example/repo/lib")[0]);
    try std.testing.expectEqual(@as(usize, 0), includeFor(&cfg, "/Users/example/repository").len);
    try std.testing.expectEqual(@as(usize, 0), includeFor(&cfg, "/elsewhere").len);
    try std.testing.expectEqualStrings("x", bringBackFor(&cfg, "/Users/example/repo/app")[0]);
    try std.testing.expectEqual(@as(usize, 0), bringBackFor(&cfg, "/Users/example/other").len);
}

fn fuzzSandboxConfig(_: void, smith: *std.testing.Smith) !void {
    var input: [4096]u8 = undefined;
    const input_len = smith.slice(&input);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    _ = parse(arena_state.allocator(), input[0..input_len], home_folder, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
}

test "a sandbox config parses or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxConfig, .{ .corpus = &@import("fuzz_corpus").sandbox_config.* });
}

test "dot-prefixed names and plain nested paths stay valid" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: Diagnostic = .{};
    const cfg = try parse(
        arena_state.allocator(),
        "{\"include\":{\"/a\":[\"zig-out/bin\",\".env\",\"a/b.c\",\".github/workflows\"]}}",
        home_folder,
        &diagnostic,
    );
    const paths = cfg.include[0].paths;
    try std.testing.expectEqual(@as(usize, 4), paths.len);
    try std.testing.expectEqualStrings("zig-out/bin", paths[0]);
    try std.testing.expectEqualStrings(".env", paths[1]);
    try std.testing.expectEqualStrings("a/b.c", paths[2]);
    try std.testing.expectEqualStrings(".github/workflows", paths[3]);
}

test "snapshot object parses and belongsTo checks host_id, provider, destination, org_id, project_id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};

    const raw =
        \\{
        \\  "provider": "vercel",
        \\  "snapshot": {
        \\    "id": "snap_abc123",
        \\    "host_id": "0123456789abcdef",
        \\    "provider": "vercel",
        \\    "destination": "team_1/prj_1",
        \\    "org_id": "team_1",
        \\    "project_id": "prj_1",
        \\    "created_ms": 1797200000000,
        \\    "size_bytes": 1610612736
        \\  }
        \\}
    ;
    const cfg = try parse(arena, raw, home_folder, &diagnostic);
    const snap = cfg.snapshot orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("snap_abc123", snap.id);
    try std.testing.expectEqualStrings("0123456789abcdef", snap.host_id);
    try std.testing.expectEqualStrings("vercel", snap.provider);
    try std.testing.expectEqualStrings("team_1/prj_1", snap.destination);
    try std.testing.expectEqualStrings("team_1", snap.org_id.?);
    try std.testing.expectEqualStrings("prj_1", snap.project_id.?);
    try std.testing.expectEqual(@as(?i64, 1797200000000), snap.created_ms);
    try std.testing.expectEqual(@as(?u64, 1610612736), snap.size_bytes);

    try std.testing.expect(snap.belongsTo("0123456789abcdef", "vercel", "team_1/prj_1", "team_1", "prj_1"));
    try std.testing.expect(!snap.belongsTo("ffffffffffffffff", "vercel", "team_1/prj_1", "team_1", "prj_1"));
    try std.testing.expect(!snap.belongsTo("0123456789abcdef", "e2b", "team_1/prj_1", "team_1", "prj_1"));
    try std.testing.expect(!snap.belongsTo("0123456789abcdef", "vercel", "team_2/prj_1", "team_1", "prj_1"));
    try std.testing.expect(!snap.belongsTo("0123456789abcdef", "vercel", "team_1/prj_1", "team_2", "prj_1"));
    try std.testing.expect(!snap.belongsTo("0123456789abcdef", "vercel", "team_1/prj_1", "team_1", "prj_2"));
    try std.testing.expect(!snap.belongsTo("0123456789abcdef", "vercel", "team_1/prj_1", null, "prj_1"));

    try expectRejected("{\"snapshot\":\"snap_123\"}", home_folder, "snapshot: must be an object");
    try expectRejected("{\"snapshot\":{\"id\":\"snap_1\"}}", home_folder, "snapshot.host_id: required");
    try expectRejected("{\"snapshot\":{\"id\":\"snap 1\",\"host_id\":\"h1\",\"provider\":\"vercel\"}}", home_folder, "snapshot.id: must not contain whitespace");
    try expectRejected("{\"snapshot\":{\"id\":\"snap_1\",\"host_id\":\"h1\",\"provider\":\"vercel\",\"size_bytes\":-1}}", home_folder, "snapshot.size_bytes: must be non-negative");
    try expectRejected("{\"snapshot\":{\"id\":\"snap_1\",\"host_id\":\"h1\",\"provider\":\"vercel\",\"extra\":1}}", home_folder, "snapshot.extra: unknown key");
    try expectRejected("{\"snapshot\":{\"id\":\"../victim\",\"host_id\":\"h1\",\"provider\":\"vercel\"}}", home_folder, "snapshot.id: must be a safe identifier without path separators or ..");
    try expectRejected("{\"snapshot\":{\"id\":\"snap/sub\",\"host_id\":\"h1\",\"provider\":\"vercel\"}}", home_folder, "snapshot.id: must be a safe identifier without path separators or ..");
    try expectRejected("{\"snapshot\":{\"id\":\"snap_1\",\"host_id\":\"h1\",\"provider\":\"vercel\",\"pending_remove\":[\"../victim\"]}}", home_folder, "snapshot.pending_remove: entry must be a safe snapshot identifier");
}
