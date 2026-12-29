//! The `fx hook` commands' host side: reads and writes the hook files and the
//! trust file, runs one hook for `fx hook test`, and reads the run log.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const hooks_lib = @import("libfx_hooks");
const runner = @import("runner.zig");
const loader = @import("loader.zig");
const trust = @import("trust.zig");
const log_mod = @import("log.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const config_runtime = @import("../config/config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const json_depth = @import("../shared/json_depth.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const project_display = ".fx/hooks.json";
const project_mcp_file = ".mcp.json";
const max_log_bytes: usize = 16 * 1024 * 1024;

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
};

pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, failed: Failure };
}

fn fail(arena: Allocator, code: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!Failure {
    return .{ .code = code, .message = try arena.print(fmt, args) };
}

pub const State = trust.State;
pub const TrustError = trust.Error;

pub const Row = struct {
    hook: hooks_lib.Hook,
    file_path: []const u8,
    file: []const u8,
    source: hooks_lib.Source,
    state: trust.State,
};

pub const Problem = struct {
    file: []const u8,
    message: []const u8,
    /// For a file in the old format, the same hooks as a new file. It holds each command as written, so show it
    /// only where the person asks for the hooks.
    new_text: ?[]const u8 = null,
};

pub const List = struct {
    rows: []const Row,
    problems: []const Problem,
    trust_failed: ?trust.Failure,
};

fn loadSnapshot(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!*loader.Snapshot {
    const loaded = try trust.load(arena, home);
    const view: trust.View = switch (loaded) {
        .store => |*store| .{ .ok = store },
        .failed => |failure| .{ .failed = failure },
    };
    return loader.load(arena, null, home, workspace_root, view, "fx-hook", .none) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => unreachable,
    };
}

fn appendFileProblems(arena: Allocator, problems: *std.ArrayList(Problem), file: loader.File, file_display: []const u8) Allocator.Error!void {
    if (file.state == .invalid or file.state == .untrusted) {
        if (file.old_format) |old| {
            try problems.append(arena, .{ .file = file_display, .message = try loader.oldFormatText(arena, file_display, old), .new_text = old.new_text });
        } else if (file.refusal) |refusal| {
            try problems.append(arena, .{ .file = file_display, .message = try loader.refusalText(arena, file_display, refusal) });
        }
    }
    if (file.state == .ok) {
        for (file.problems) |problem| {
            try problems.append(arena, .{ .file = file_display, .message = try loader.problemText(arena, file_display, problem) });
        }
    }
}

fn realWorkspace(arena: Allocator, workspace_root: []const u8) Allocator.Error![]const u8 {
    return io_mod.realpathAlloc(arena, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return workspace_root,
    };
}

pub fn list(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!List {
    const ws = try realWorkspace(arena, workspace_root);
    return listResolved(arena, home, ws);
}

fn listResolved(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!List {
    const snapshot = try loadSnapshot(arena, home, workspace_root);
    const rows = try arena.alloc(Row, snapshot.entries.len);
    for (rows, snapshot.entries) |*row, entry| {
        row.* = .{
            .hook = entry.hook,
            .file_path = entry.file_path,
            .file = entry.file_display,
            .source = entry.source,
            .state = entry.trust_state,
        };
    }
    var problems: std.ArrayList(Problem) = .empty;
    try appendFileProblems(arena, &problems, snapshot.own, loader.ownDisplay());
    try appendFileProblems(arena, &problems, snapshot.project, project_display);
    for (snapshot.duplicates) |duplicate| {
        try problems.append(arena, .{ .file = duplicate.file_display, .message = try loader.duplicateText(arena, duplicate) });
    }
    if (snapshot.trust_failed) |failure| {
        const text = try loader.written(arena, hooks_lib.messages.writeTrustRefused, .{ loader.trustDisplay(), loader.trustFailureReason(failure) });
        try problems.append(arena, .{ .file = loader.trustDisplay(), .message = text });
    }
    return .{
        .rows = rows,
        .problems = try problems.toOwnedSlice(arena),
        .trust_failed = snapshot.trust_failed,
    };
}

/// What `/trust` lists: the hooks that wait for trust, with the exact hashes
/// that `/trust yes` approves. The arena owns all slices; free it with `deinit`.
pub const TrustReview = struct {
    arena: std.heap.ArenaAllocator,
    workspace: []const u8 = "",
    rows: []const Row = &.{},
    reviewed: []const trust.ReviewedHook = &.{},
    problems: []const Problem = &.{},
    fatal: ?Failure = null,
    folder_refused: bool = false,
    trust_failed: ?trust.Failure = null,
    trust_folder: bool = false,
    has_project_file: bool = false,

    pub fn isEmpty(self: *const TrustReview) bool {
        return self.rows.len == 0 and !self.trust_folder;
    }

    pub fn deinit(self: *TrustReview) void {
        mem_utils.deinit_arena_ref(&self.arena);
        self.* = undefined;
    }
};

pub fn reviewTrust(alloc: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!TrustReview {
    var result: TrustReview = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer mem_utils.deinit_arena_ref(&result.arena);
    const arena = result.arena.allocator();
    const ws = try realWorkspace(arena, workspace_root);
    result.workspace = ws;
    if (try folder_trust.resolvedFolderRefusal(arena, ws) != null) {
        result.folder_refused = true;
        return result;
    }
    const loaded = try trust.load(arena, home);
    const view: trust.View = switch (loaded) {
        .store => |*store| .{ .ok = store },
        .failed => |failure| .{ .failed = failure },
    };
    const folder_trusted = switch (view) {
        .ok => |store| store.isFolderTrusted(ws),
        .failed => false,
    };
    const snapshot = loader.load(arena, null, home, ws, view, "fx-hook", .none) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => unreachable,
    };
    if (snapshot.trust_failed) |failure| result.trust_failed = failure;
    const own_bad = snapshot.own.state == .invalid or snapshot.own.state == .untrusted;
    const project_bad = snapshot.project.state == .invalid or snapshot.project.state == .untrusted;
    if (own_bad or project_bad) {
        const file = if (own_bad) snapshot.own else snapshot.project;
        const display = if (own_bad) loader.ownDisplay() else project_display;
        if (file.old_format) |old| {
            const first = try loader.oldFormatText(arena, display, old);
            result.fatal = try fail(arena, "OldHookFormat", "{s}", .{first});
            return result;
        }
        if (file.refusal) |refusal| {
            const first = try loader.refusalText(arena, display, refusal);
            result.fatal = try fail(arena, "HookFileInvalid", "{s}", .{first});
            return result;
        }
        result.fatal = try fail(arena, "HookFileInvalid", "fx cannot read the hook file for this workspace.", .{});
        return result;
    }
    var problems: std.ArrayList(Problem) = .empty;
    try appendFileProblems(arena, &problems, snapshot.own, loader.ownDisplay());
    try appendFileProblems(arena, &problems, snapshot.project, project_display);
    for (snapshot.duplicates) |duplicate| {
        try problems.append(arena, .{ .file = duplicate.file_display, .message = try loader.duplicateText(arena, duplicate) });
    }
    if (snapshot.trust_failed) |failure| {
        const text = try loader.written(arena, hooks_lib.messages.writeTrustRefused, .{ loader.trustDisplay(), loader.trustFailureReason(failure) });
        try problems.append(arena, .{ .file = loader.trustDisplay(), .message = text });
    }
    result.problems = try problems.toOwnedSlice(arena);
    result.has_project_file = snapshot.project.exists;
    result.trust_folder = snapshot.project.exists and !folder_trusted;
    var rows: std.ArrayList(Row) = .empty;
    var reviewed: std.ArrayList(trust.ReviewedHook) = .empty;
    for (snapshot.entries) |entry| {
        if (entry.trust_state == .trusted or entry.trust_state == .disabled) continue;
        try rows.append(arena, .{
            .hook = entry.hook,
            .file_path = entry.file_path,
            .file = entry.file_display,
            .source = entry.source,
            .state = entry.trust_state,
        });
        try reviewed.append(arena, .{
            .path = entry.file_path,
            .id = entry.hook.id,
            .source = entry.source,
            .sha256 = trust.hookHash(entry.hook),
        });
    }
    result.rows = try rows.toOwnedSlice(arena);
    result.reviewed = try reviewed.toOwnedSlice(arena);
    return result;
}

/// Records exactly the hooks that `/trust` listed. A file that changed since
/// the listing refuses the whole step with `error.HooksChanged`. `.mcp.json`
/// settings are left to the app runtime, which reloads the MCP host.
pub fn approveListed(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
    listed: []const trust.ReviewedHook,
) trust.Error!bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    const ws = try realWorkspace(arena, workspace_root);
    const change = try trust.approve(arena, home, ws, listed, .trust);
    return change.changed;
}

fn findRow(rows: []const Row, id: []const u8) ?Row {
    for (rows) |row| {
        if (std.mem.eql(u8, row.hook.id, id)) return row;
    }
    return null;
}

pub fn show(arena: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8) Allocator.Error!Outcome(Row) {
    const all = try list(arena, home, workspace_root);
    const row = findRow(all.rows, id) orelse return .{ .failed = try fail(arena, "UnknownHook", "No hook with id \"{s}\" for this workspace.", .{id}) };
    return .{ .ok = row };
}

const AddRequest = struct {
    id: []const u8,
    event_word: []const u8,
    tool: ?[]const u8 = null,
    project: bool = false,
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
};

pub const Added = struct {
    id: []const u8,
    file: []const u8,
    trusted: bool,
};

const HookFile = struct {
    hooks: []const hooks_lib.Hook,
    schema: ?Value,
};

const ReadFile = union(enum) { missing, bytes: []u8, failed: Failure };

fn readHookFile(arena: Allocator, path: []const u8, display: []const u8) Allocator.Error!ReadFile {
    const io = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.IsDir => return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: it is a folder.", .{display}) },
        error.AccessDenied, error.PermissionDenied => return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: fx has no permission to read it.", .{display}) },
        else => return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: {f}", .{ display, error_words.of(err) }) },
    };
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(arena, &file, hooks_lib.limits.max_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: it is larger than 1 MiB.", .{display}) },
        else => return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: {f}", .{ display, error_words.of(err) }) },
    };
    if (bytes.len > hooks_lib.limits.max_file_bytes) return .{ .failed = try fail(arena, "HookFileRead", "fx cannot read {s}: it is larger than 1 MiB.", .{display}) };
    return .{ .bytes = bytes };
}

fn parseHookFile(arena: Allocator, bytes: []const u8, display: []const u8) Allocator.Error!union(enum) { file: HookFile, failed: Failure } {
    const parsed = try hooks_lib.parseFile(arena, bytes);
    switch (parsed) {
        .hooks => |loaded| {
            if (loaded.problems.len > 0) {
                const first = try loader.problemText(arena, display, loaded.problems[0]);
                return .{ .failed = try fail(arena, "HookFileInvalid", "{s}", .{first}) };
            }
            var schema: ?Value = null;
            const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false }) catch null;
            if (root) |value| {
                if (value == .object) schema = value.object.get("$schema");
            }
            return .{ .file = .{ .hooks = loaded.hooks, .schema = schema } };
        },
        .old_format => |old| {
            const text = try loader.oldFormatText(arena, display, old);
            return .{ .failed = try fail(arena, "OldHookFormat", "{s}", .{text}) };
        },
        .refused => |refusal| {
            const text = try loader.refusalText(arena, display, refusal);
            return .{ .failed = try fail(arena, "HookFileInvalid", "{s}", .{text}) };
        },
    }
}

const DepthItem = struct { value: Value, depth: usize };

fn jsonValueTooDeep(arena: Allocator, root: Value) Allocator.Error!bool {
    var stack: std.ArrayList(DepthItem) = .empty;
    try stack.append(arena, .{ .value = root, .depth = 0 });
    while (stack.pop()) |item| {
        const next_depth = item.depth + 1;
        switch (item.value) {
            .array => |items| {
                if (items.items.len == 0) continue;
                if (next_depth > json_depth.stringify_max_depth) return true;
                for (items.items) |child| try stack.append(arena, .{ .value = child, .depth = next_depth });
            },
            .object => |map| {
                if (map.count() == 0) continue;
                if (next_depth > json_depth.stringify_max_depth) return true;
                var iterator = map.iterator();
                while (iterator.next()) |entry| try stack.append(arena, .{ .value = entry.value_ptr.*, .depth = next_depth });
            },
            else => {},
        }
    }
    return false;
}

fn renderHookFile(arena: Allocator, hooks: []const hooks_lib.Hook, schema: ?Value) (Allocator.Error || error{HookFileTooDeep})![]u8 {
    const body = try hooks_lib.file.writeNewFile(arena, hooks);
    const schema_value = schema orelse return body;
    if (try jsonValueTooDeep(arena, schema_value)) return error.HookFileTooDeep;
    const raw = std.json.Stringify.valueAlloc(arena, schema_value, .{}) catch return error.OutOfMemory;
    if (!std.mem.startsWith(u8, body, "{\n")) return body;
    return std.mem.concat(arena, u8, &.{ "{\n  \"$schema\": ", raw, ",\n", body[2..] });
}

const LockedFile = union(enum) {
    held: folder_trust.WriteLock,
    failed: Failure,
};

fn lockHookFile(arena: Allocator, path: []const u8, display: []const u8) Allocator.Error!LockedFile {
    if (std.Io.Dir.path.dirname(path)) |folder| {
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), folder, .{}) catch null;
        if (stat) |folder_stat| {
            if (folder_stat.permissions.toMode() & 0o222 == 0) {
                return .{ .failed = try fail(arena, "HookFileWrite", "could not write {s}: permission denied", .{display}) };
            }
        }
    }
    const lock = folder_trust.lockWriters(arena, path, folder_trust.trust_lock_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TrustFileBusy => return .{ .failed = try fail(arena, "HookFileBusy", "the hook file is busy; try again", .{}) },
        else => return .{ .failed = try fail(arena, "HookFileLock", "could not lock {s}: {f}", .{ display, error_words.of(err) }) },
    };
    return .{ .held = lock };
}

fn readCurrentBytes(arena: Allocator, path: []const u8) error{ OutOfMemory, HookFileChanged }!?[]u8 {
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.HookFileChanged,
    };
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(arena, &file, hooks_lib.limits.max_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HookFileChanged,
    };
    if (bytes.len > hooks_lib.limits.max_file_bytes) return error.HookFileChanged;
    return bytes;
}

fn writeTempAndVerify(arena: Allocator, path: []const u8, display: []const u8, expected: ?[]const u8, text: []const u8) Allocator.Error!?Failure {
    const io = io_mod.getIo();
    var existing_permissions: ?std.Io.File.Permissions = null;
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
        if (stat.permissions.toMode() & 0o222 == 0) return try fail(arena, "HookFileWrite", "could not write {s}: permission denied", .{display});
        existing_permissions = stat.permissions;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) }),
    }
    const permissions = existing_permissions orelse std.Io.File.Permissions.fromMode(0o600);
    const temp_path = try fmt_rt.allocPrint(arena, "{s}.tmp", .{path});
    std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};
    var cleanup = true;
    defer if (cleanup) std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};
    {
        var file = std.Io.Dir.createFileAbsolute(io, temp_path, .{ .truncate = false, .exclusive = true, .permissions = permissions }) catch |err| {
            return try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) });
        };
        defer file.close(io);
        file.writeStreamingAll(io, text) catch |err| {
            return try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) });
        };
        file.sync(io) catch |err| {
            return try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) });
        };
    }
    const now = readCurrentBytes(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try fail(arena, "HookFileChanged", "the hook file changed while fx prepared the change; run the command again", .{}),
    };
    const same = if (expected) |before| (now != null and std.mem.eql(u8, before, now.?)) else now == null;
    if (!same) return try fail(arena, "HookFileChanged", "the hook file changed while fx prepared the change; run the command again", .{});
    std.Io.Dir.renameAbsolute(temp_path, path, io) catch |err| {
        return try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) });
    };
    cleanup = false;
    if (std.Io.Dir.path.dirname(path)) |folder| {
        if (std.Io.Dir.openDirAbsolute(io, folder, .{})) |dir| {
            var opened = dir;
            defer opened.close(io);
            io_mod.syncVerifiedDir(opened) catch {};
        } else |_| {}
    }
    return null;
}

fn restoreHookFile(arena: Allocator, path: []const u8, expected_text: []const u8, original: ?[]const u8) void {
    const current = readCurrentBytes(arena, path) catch null;
    if (current == null or !std.mem.eql(u8, current.?, expected_text)) {
        debug_trace.logf("hooks", "did not restore hook file: it changed after fx wrote it", .{});
        return;
    }
    if (original) |bytes| {
        if (writeTempAndVerify(arena, path, path, current, bytes) catch null) |failure| {
            debug_trace.logf("hooks", "could not restore hook file: {s}", .{failure.message});
        }
    } else {
        std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};
    }
}

fn commandForSave(arena: Allocator, command: []const u8, workspace_root: []const u8, project: bool) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, command, '/') == null) return command;
    const absolute = if (std.Io.Dir.path.isAbsolute(command))
        try std.Io.Dir.path.resolve(arena, &.{command})
    else
        try std.Io.Dir.path.resolve(arena, &.{ workspace_root, command });
    if (!project) return absolute;
    const project_file = try trust.projectFilePath(arena, workspace_root);
    const fx_folder = std.Io.Dir.path.dirname(project_file) orelse workspace_root;
    const rel_project = try std.Io.Dir.path.relative(arena, workspace_root, null, workspace_root, absolute);
    if (std.mem.eql(u8, rel_project, "..") or std.mem.startsWith(u8, rel_project, "../")) return absolute;
    const rel_fx = try std.Io.Dir.path.relative(arena, fx_folder, null, fx_folder, absolute);
    return std.mem.concat(arena, u8, &.{ "./", rel_fx });
}

const Writable = union(enum) { path: []const u8, failed: Failure };

fn writablePath(arena: Allocator, path: []const u8, display: []const u8) Allocator.Error!Writable {
    const io = io_mod.getIo();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .path = path },
        else => return .{ .failed = try fail(arena, "HookFileWrite", "could not write {s}: {f}", .{ display, error_words.of(err) }) },
    };
    if (stat.kind != .sym_link) return .{ .path = path };
    const target = io_mod.realpathAlloc(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .failed = try fail(arena, "HookFileLink", "fx cannot write {s}: it is a link that points to nothing.", .{display}) },
        else => return .{ .failed = try fail(arena, "HookFileLink", "fx cannot write {s}: it is a link that cannot be followed: {f}", .{ display, error_words.of(err) }) },
    };
    return .{ .path = target };
}

fn canonicalWritePath(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    if (io_mod.realpathAlloc(arena, path)) |resolved| return resolved else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var suffix: std.ArrayList([]const u8) = .empty;
    var current = path;
    while (true) {
        const parent = std.Io.Dir.path.dirname(current) orelse return null;
        try suffix.append(arena, std.Io.Dir.path.basename(current));
        if (io_mod.realpathAlloc(arena, parent)) |resolved_parent| {
            var out = resolved_parent;
            var index = suffix.items.len;
            while (index > 0) {
                index -= 1;
                out = try std.Io.Dir.path.join(arena, &.{ out, suffix.items[index] });
            }
            return out;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => current = parent,
        }
    }
}

fn projectTargetOutside(arena: Allocator, path: []const u8, workspace_root: []const u8) Allocator.Error!bool {
    const target = (try canonicalWritePath(arena, path)) orelse return false;
    const relative = try std.Io.Dir.path.relative(arena, workspace_root, null, workspace_root, target);
    return std.mem.eql(u8, relative, "..") or std.mem.startsWith(u8, relative, "../");
}

pub fn add(arena: Allocator, home: []const u8, workspace_root: []const u8, req: AddRequest) Allocator.Error!Outcome(Added) {
    const ws = try realWorkspace(arena, workspace_root);
    if (!hooks_lib.file.validId(req.id)) return .{ .failed = try fail(arena, "InvalidHookId", "fx hook add: the id \"{s}\" has only letters, digits, \".\", \"_\", and \"-\".", .{req.id}) };
    const tag = hooks_lib.Tag.fromFileName(req.event_word) orelse {
        return .{ .failed = try fail(arena, "UnknownHookEvent", "fx hook add: fx has no event \"{s}\". The events are: PreToolUse, PostToolUse, UserPromptSubmit, Stop, SessionStart, Notification.", .{req.event_word}) };
    };
    const tool_ok = tag == .pre_tool_use or tag == .post_tool_use;
    if (req.tool != null and !tool_ok) {
        return .{ .failed = try fail(arena, "ToolNotForEvent", "fx hook add: --tool works only on PreToolUse and PostToolUse, not on {s}.", .{tag.fileName()}) };
    }
    if (req.tool) |tool| {
        if (tool.len == 0) return .{ .failed = try fail(arena, "InvalidTool", "fx hook add: --tool needs a tool name.", .{}) };
    }
    const raw_command = req.command orelse return .{ .failed = try fail(arena, "MissingCommand", "fx hook add: a command is required after --.", .{}) };
    if (raw_command.len == 0) return .{ .failed = try fail(arena, "MissingCommand", "fx hook add: a command is required after --.", .{}) };
    const command = try commandForSave(arena, raw_command, ws, req.project);
    const existing_all = try listResolved(arena, home, ws);
    if (findRow(existing_all.rows, req.id)) |row| {
        return .{ .failed = try fail(arena, "DuplicateHookId", "fx hook add: the id \"{s}\" is already in {s}.", .{ req.id, row.file }) };
    }
    const path = if (req.project) try trust.projectFilePath(arena, ws) else try trust.ownFilePath(arena, home);
    const display = if (req.project) project_display else loader.ownDisplay();
    if (req.project and try projectTargetOutside(arena, path, ws)) {
        return .{ .failed = try fail(arena, "HookFileOutsideProject", "fx cannot write {s}: its real path is outside this project.", .{display}) };
    }
    const write_path = switch (try writablePath(arena, path, display)) {
        .path => |resolved| resolved,
        .failed => |failure| return .{ .failed = failure },
    };
    const locked = try lockHookFile(arena, write_path, display);
    const lock = switch (locked) {
        .held => |held| held,
        .failed => |failure| return .{ .failed = failure },
    };
    defer lock.release();
    const read = try readHookFile(arena, path, display);
    const original: ?[]const u8 = switch (read) {
        .missing => null,
        .bytes => |bytes| bytes,
        .failed => |failure| return .{ .failed = failure },
    };
    var existing: HookFile = .{ .hooks = &.{}, .schema = null };
    if (original) |bytes| {
        switch (try parseHookFile(arena, bytes, display)) {
            .file => |file| existing = file,
            .failed => |failure| return .{ .failed = failure },
        }
    }
    var tool_list: ?[]const []const u8 = null;
    if (req.tool) |tool| {
        const names = try arena.alloc([]const u8, 1);
        names[0] = tool;
        tool_list = names;
    }
    const hook: hooks_lib.Hook = .{
        .event = tag,
        .id = req.id,
        .tool = tool_list,
        .command = command,
        .args = req.args,
    };
    const hooks = try arena.alloc(hooks_lib.Hook, existing.hooks.len + 1);
    @memcpy(hooks[0..existing.hooks.len], existing.hooks);
    hooks[existing.hooks.len] = hook;
    const text = renderHookFile(arena, hooks, existing.schema) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HookFileTooDeep => return .{ .failed = try fail(arena, "HookFileInvalid", "fx cannot read {s}: its \"$schema\" nests too deeply.", .{display}) },
    };
    if (try writeTempAndVerify(arena, write_path, display, original, text)) |failure| return .{ .failed = failure };
    if (!req.project) {
        const reviewed = [_]trust.ReviewedHook{.{
            .path = path,
            .id = hook.id,
            .source = .own,
            .sha256 = trust.hookHash(hook),
        }};
        var change = trust.approve(arena, home, ws, &reviewed, .leave) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustListFull => {
                restoreHookFile(arena, write_path, text, original);
                return .{ .failed = try fail(arena, "TrustListFull", "fx hook add: the hook trust list is full, so the hook was not added.", .{}) };
            },
            error.HooksChanged => {
                restoreHookFile(arena, write_path, text, original);
                return .{ .failed = try fail(arena, "HooksChanged", "the hook file changed while fx added the hook; run the command again", .{}) };
            },
            error.TrustFileBusy => {
                restoreHookFile(arena, write_path, text, original);
                return .{ .failed = try fail(arena, "TrustFileBusy", "the trust file is busy; try again", .{}) };
            },
            error.TrustRefused, error.TrustFileNotSaved => {
                restoreHookFile(arena, write_path, text, original);
                return .{ .failed = try fail(arena, "TrustFileRefused", "the trust file was refused, so the hook was not added", .{}) };
            },
            else => {
                restoreHookFile(arena, write_path, text, original);
                return .{ .failed = try fail(arena, "TrustFileRefused", "the trust file could not be changed, so the hook was not added", .{}) };
            },
        };
        change.deinit(arena);
    }
    return .{ .ok = .{ .id = hook.id, .file = display, .trusted = !req.project } };
}

pub const Removed = struct { id: []const u8, file: []const u8 };

fn oldFormatFailure(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!?Failure {
    const snapshot = try loadSnapshot(arena, home, workspace_root);
    if (snapshot.own.old_format) |old| {
        return try fail(arena, "OldHookFormat", "{s}", .{try loader.oldFormatText(arena, loader.ownDisplay(), old)});
    }
    if (snapshot.project.old_format) |old| {
        return try fail(arena, "OldHookFormat", "{s}", .{try loader.oldFormatText(arena, project_display, old)});
    }
    return null;
}

pub fn remove(arena: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8) Allocator.Error!Outcome(Removed) {
    const ws = try realWorkspace(arena, workspace_root);
    const all = try listResolved(arena, home, ws);
    const row = findRow(all.rows, id) orelse {
        if (try oldFormatFailure(arena, home, ws)) |failure| return .{ .failed = failure };
        return .{ .failed = try fail(arena, "UnknownHook", "No hook with id \"{s}\" for this workspace.", .{id}) };
    };
    const path = row.file_path;
    const display = row.file;
    if (row.source == .project and try projectTargetOutside(arena, path, ws)) {
        return .{ .failed = try fail(arena, "HookFileOutsideProject", "fx cannot write {s}: its real path is outside this project.", .{display}) };
    }
    const write_path = switch (try writablePath(arena, path, display)) {
        .path => |resolved| resolved,
        .failed => |failure| return .{ .failed = failure },
    };
    const locked = try lockHookFile(arena, write_path, display);
    const lock = switch (locked) {
        .held => |held| held,
        .failed => |failure| return .{ .failed = failure },
    };
    defer lock.release();
    const read = try readHookFile(arena, path, display);
    const original: ?[]const u8 = switch (read) {
        .missing => return .{ .failed = try fail(arena, "HooksChanged", "the hook file changed while fx removed the hook; run the command again", .{}) },
        .bytes => |bytes| bytes,
        .failed => |failure| return .{ .failed = failure },
    };
    const parsed = switch (try parseHookFile(arena, original.?, display)) {
        .file => |file| file,
        .failed => |failure| return .{ .failed = failure },
    };
    var kept: std.ArrayList(hooks_lib.Hook) = .empty;
    var found = false;
    for (parsed.hooks) |hook| {
        if (std.mem.eql(u8, hook.id, id)) {
            found = true;
            continue;
        }
        try kept.append(arena, hook);
    }
    if (!found) return .{ .failed = try fail(arena, "HooksChanged", "the hook file changed while fx removed the hook; run the command again", .{}) };
    const text = renderHookFile(arena, kept.items, parsed.schema) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HookFileTooDeep => return .{ .failed = try fail(arena, "HookFileInvalid", "fx cannot read {s}: its \"$schema\" nests too deeply.", .{display}) },
    };
    if (try writeTempAndVerify(arena, write_path, display, original, text)) |failure| return .{ .failed = failure };
    _ = trust.forgetHook(arena, home, path, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            restoreHookFile(arena, write_path, text, original);
            return .{ .failed = errorFailure(arena, err) catch return error.OutOfMemory };
        },
    };
    return .{ .ok = .{ .id = id, .file = display } };
}

fn errorFailure(arena: Allocator, err: anyerror) Allocator.Error!Failure {
    return switch (err) {
        error.TrustFileBusy => fail(arena, "TrustFileBusy", "the trust file is busy; try again", .{}),
        error.HooksChanged => fail(arena, "HooksChanged", "a hook file changed while fx read it; run the command again", .{}),
        error.TrustFileNotSaved => fail(arena, "TrustFileNotSaved", "could not save the trust file", .{}),
        error.TrustListFull => fail(arena, "TrustListFull", "the hook trust list is full", .{}),
        error.FolderRefused => fail(arena, "FolderRefused", "fx does not trust this folder as a whole.", .{}),
        error.ProjectHookNeedsFolderTrust => fail(arena, "ProjectHookNeedsFolderTrust", "a project hook needs the folder trusted first; run fx hook trust.", .{}),
        error.TrustRefused => fail(arena, "TrustFileRefused", "The trust file was refused: fx could not read it", .{}),
        else => fail(arena, @errorName(err), "fx hook: {f}", .{error_words.of(err)}),
    };
}

pub const Trusted = struct {
    rows: []const Row,
    mcp: bool,
    folder: []const u8,
    file: []const u8,
};

fn mcpFailureMessage(arena: Allocator, home: []const u8, failure: config_runtime.CommitFailure, taking: []const u8) Allocator.Error![]const u8 {
    const settings = switch (failure.path orelse .folder) {
        .folder => try profile_paths.rootDir(arena, home),
        .lock => profile_paths.settingsLockPath(arena, home) catch return error.OutOfMemory,
        .file => profile_paths.settingsPath(arena, home) catch return error.OutOfMemory,
    };
    return arena.print("{s} the servers in {s}: could not save the settings at {s}: {f}", .{ taking, project_mcp_file, settings, error_words.of(failure.err) });
}

pub fn trustAll(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!Outcome(Trusted) {
    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        // The arena owns the review too: the result borrows its rows.
        const review = try reviewTrust(arena, home, workspace_root);
        if (review.folder_refused) {
            const refusal = (try folder_trust.resolvedFolderRefusal(arena, review.workspace)) orelse .filesystem_root;
            return .{ .failed = try fail(arena, "FolderRefused", "{s}", .{folder_trust.refusalText(refusal)}) };
        }
        if (review.fatal) |failure| return .{ .failed = failure };
        var mcp = false;
        // A trusted folder goes through again, because its MCP servers may still wait: an earlier save of them can have failed.
        if (review.reviewed.len > 0 or review.has_project_file or review.trust_failed != null) {
            var change = trust.approve(arena, home, review.workspace, review.reviewed, .trust) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.HooksChanged => continue,
                error.FolderRefused => return .{ .failed = try fail(arena, "FolderRefused", "fx does not trust this folder as a whole.", .{}) },
                else => return .{ .failed = try errorFailure(arena, err) },
            };
            defer change.deinit(arena);
            switch (change.mcp) {
                .none => {},
                .changed => |value| mcp = value,
                .failed => |failure| {
                    const message = try mcpFailureMessage(arena, home, failure, "trusted the hooks, but could not trust");
                    return .{ .failed = try fail(arena, "McpTrustNotSaved", "{s}", .{message}) };
                },
            }
        }
        return .{ .ok = .{
            .rows = review.rows,
            .mcp = mcp,
            .folder = review.workspace,
            .file = try folder_trust.path(arena, home),
        } };
    }
    return .{ .failed = try fail(arena, "HooksChanged", "a hook file changed while fx read it; run the command again", .{}) };
}

pub const Untrusted = struct {
    removed: bool,
    mcp: bool,
    folder: []const u8,
    file: []const u8,
};

pub fn untrust(arena: Allocator, home: []const u8, workspace_root: []const u8) Allocator.Error!Outcome(Untrusted) {
    const ws = try realWorkspace(arena, workspace_root);
    var change = trust.forget(arena, home, ws) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try errorFailure(arena, err) },
    };
    const mcp = switch (change.mcp) {
        .failed => |failure| {
            const message = try mcpFailureMessage(arena, home, failure, "took back the hooks' trust, but could not take back");
            change.deinit(arena);
            return .{ .failed = try fail(arena, "McpUntrustNotSaved", "{s}", .{message}) };
        },
        .changed => |value| value,
        .none => false,
    };
    const removed = change.changed or mcp;
    change.deinit(arena);
    return .{ .ok = .{
        .removed = removed,
        .mcp = mcp,
        .folder = ws,
        .file = try folder_trust.path(arena, home),
    } };
}

pub const Disabled = struct {
    id: []const u8,
    disabled: bool,
    file: []const u8,
};

pub fn setDisabled(arena: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8, disabled: bool) Allocator.Error!Outcome(Disabled) {
    const ws = try realWorkspace(arena, workspace_root);
    const all = try listResolved(arena, home, ws);
    if (all.trust_failed != null) {
        const text = try loader.written(arena, hooks_lib.messages.writeTrustRefused, .{ loader.trustDisplay(), loader.trustFailureReason(all.trust_failed.?) });
        return .{ .failed = try fail(arena, "TrustFileRefused", "{s}", .{text}) };
    }
    var found = findRow(all.rows, id) != null;
    if (!found and !disabled) {
        var loaded = try trust.load(arena, home);
        switch (loaded) {
            .store => |*store| found = store.isDisabled(ws, id),
            .failed => {},
        }
    }
    if (!found) return .{ .failed = try fail(arena, "UnknownHook", "No hook with id \"{s}\" for this workspace.", .{id}) };
    const changed = if (disabled)
        trust.disable(arena, home, ws, id)
    else
        trust.enable(arena, home, ws, id);
    _ = changed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try errorFailure(arena, err) },
    };
    return .{ .ok = .{
        .id = id,
        .disabled = disabled,
        .file = try folder_trust.path(arena, home),
    } };
}

pub const Verdict = enum { none, allow, deny, context, continue_reply, broken };

const TestResult = struct {
    id: []const u8,
    verdict: Verdict,
    text: ?[]const u8,
    duration_ms: i64,
};

fn firstToolName(hook: hooks_lib.Hook) []const u8 {
    const names = hook.tool orelse return "shell";
    if (names.len == 0) return "shell";
    const name = names[0];
    if (name.len > 0 and name[name.len - 1] == '*') {
        const prefix = name[0 .. name.len - 1];
        return if (prefix.len == 0) "tool" else prefix;
    }
    return name;
}

pub fn testHook(
    arena: Allocator,
    home: []const u8,
    workspace_root: []const u8,
    id: []const u8,
    input_text: ?[]const u8,
    cancel: runner.Cancel,
    agent_is_fx: bool,
) Allocator.Error!Outcome(TestResult) {
    const ws = try realWorkspace(arena, workspace_root);
    const all = try listResolved(arena, home, ws);
    if (all.trust_failed) |failure| {
        const text = try loader.written(arena, hooks_lib.messages.writeTrustRefused, .{ loader.trustDisplay(), loader.trustFailureReason(failure) });
        return .{ .failed = try fail(arena, "TrustFileRefused", "{s}", .{text}) };
    }
    const row = findRow(all.rows, id) orelse return .{ .failed = try fail(arena, "UnknownHook", "No hook with id \"{s}\" for this workspace.", .{id}) };
    if (row.state == .disabled) return .{ .failed = try fail(arena, "HookDisabled", "Hook \"{s}\" is disabled for this workspace.", .{id}) };
    if (agent_is_fx and row.state != .trusted) {
        return .{ .failed = try fail(arena, "HookWaitsForTrust", "Hook \"{s}\" waits for trust; fx's own agent runs only trusted hooks.", .{id}) };
    }
    const raw_input = input_text orelse "{}";
    const trimmed = std.mem.trim(u8, raw_input, " \t\r\n");
    if (json_depth.exceedsDepth(trimmed, json_depth.stringify_max_depth)) {
        return .{ .failed = try fail(arena, "HookInputTooDeep", "fx hook test: --input nests too deeply", .{}) };
    }
    const input_value = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{ .parse_numbers = false }) catch {
        return .{ .failed = try fail(arena, "InvalidHookInput", "fx hook test: --input must be a JSON object", .{}) };
    };
    if (input_value != .object) return .{ .failed = try fail(arena, "InvalidHookInput", "fx hook test: --input must be a JSON object", .{}) };
    const compact_input = std.json.Stringify.valueAlloc(arena, input_value, .{}) catch return error.OutOfMemory;
    const scope: runner.Scope = .{ .session_id = "hook-test", .cwd = ws };
    const result = switch (row.hook.event) {
        .pre_tool_use => runner.runSingle(arena, home, row.file_path, row.hook, .pre_tool_use, .{
            .tool_use_id = "call_test",
            .tool_name = firstToolName(row.hook),
            .tool_input = compact_input,
        }, scope, cancel),
        .post_tool_use => runner.runSingle(arena, home, row.file_path, row.hook, .post_tool_use, .{
            .tool_use_id = "call_test",
            .tool_name = firstToolName(row.hook),
            .tool_input = compact_input,
            .tool_result = "",
        }, scope, cancel),
        .user_prompt_submit => runner.runSingle(arena, home, row.file_path, row.hook, .user_prompt_submit, .{
            .prompt = promptFromInput(input_value, compact_input),
        }, scope, cancel),
        .stop => runner.runSingle(arena, home, row.file_path, row.hook, .stop, .{
            .continuation_active = false,
        }, scope, cancel),
        .session_start => runner.runSingle(arena, home, row.file_path, row.hook, .session_start, {}, scope, cancel),
        .notification => runner.runSingle(arena, home, row.file_path, row.hook, .notification, .{
            .kind = .permission_prompt,
            .message = messageFromInput(input_value, compact_input),
        }, scope, cancel),
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .{ .failed = try fail(arena, "Cancelled", "the hook test was cancelled", .{}) },
    };
    var verdict: Verdict = .none;
    var text: ?[]const u8 = null;
    switch (result.answer) {
        .none => {},
        .allow => verdict = .allow,
        .deny => |reason| {
            verdict = .deny;
            text = reason;
        },
        .context => |context| {
            verdict = .context;
            text = context;
        },
        .@"continue" => |reason| {
            verdict = .continue_reply;
            text = reason;
        },
        .broken => |cause| {
            verdict = .broken;
            text = try loader.written(arena, hooks_lib.messages.writeCause, .{cause});
        },
    }
    return .{ .ok = .{ .id = id, .verdict = verdict, .text = text, .duration_ms = result.duration_ms } };
}

fn promptFromInput(value: Value, raw: []const u8) []const u8 {
    if (value == .object) {
        if (value.object.get("prompt")) |prompt| if (prompt == .string) return prompt.string;
    }
    return raw;
}

fn messageFromInput(value: Value, raw: []const u8) []const u8 {
    if (value == .object) {
        if (value.object.get("message")) |message| if (message == .string) return message.string;
    }
    return raw;
}

const LogEntry = struct {
    time_ms: i64,
    event: []const u8,
    hook: []const u8,
    decision: []const u8,
    duration_ms: i64,
};

pub const Log = struct {
    file: []const u8,
    entries: []const LogEntry,
    skipped: usize,
};

fn readLogLines(arena: Allocator, path: []const u8, lines: *std.ArrayList([]const u8)) Allocator.Error!?Failure {
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return try fail(arena, "LogReadFailed", "could not read the hook log at {s}: {f}", .{ path, error_words.of(err) }),
    };
    defer file.close(io);
    const text = io_mod.readFileToEnd(arena, &file, max_log_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try fail(arena, "LogReadFailed", "could not read the hook log at {s}: {f}", .{ path, error_words.of(err) }),
    };
    if (text.len > max_log_bytes) return try fail(arena, "LogReadFailed", "the hook log at {s} is too large", .{path});
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |line| {
        if (line.len > 0) try lines.append(arena, line);
    }
    return null;
}

fn parseLogLine(arena: Allocator, line: []const u8) Allocator.Error!?LogEntry {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, line, .{ .parse_numbers = false }) catch return null;
    if (parsed != .object) return null;
    const object = parsed.object;
    const time_ms = numberInt(object.get("time_ms") orelse return null) orelse return null;
    const duration_ms = numberInt(object.get("duration_ms") orelse return null) orelse return null;
    const event = stringField(object, "event") orelse return null;
    const hook = stringField(object, "hook") orelse return null;
    const decision = stringField(object, "decision") orelse return null;
    return .{ .time_ms = time_ms, .event = event, .hook = hook, .decision = decision, .duration_ms = duration_ms };
}

fn numberInt(value: Value) ?i64 {
    return switch (value) {
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        .integer => |number| number,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

pub fn log(arena: Allocator, home: []const u8, limit: usize) Allocator.Error!Outcome(Log) {
    const current_path = try log_mod.path(arena, home);
    const older_path = try log_mod.oldPath(arena, home);
    var lines: std.ArrayList([]const u8) = .empty;
    if (try readLogLines(arena, older_path, &lines)) |failure| return .{ .failed = failure };
    if (try readLogLines(arena, current_path, &lines)) |failure| return .{ .failed = failure };
    const start = if (lines.items.len > limit) lines.items.len - limit else 0;
    var entries: std.ArrayList(LogEntry) = .empty;
    var skipped: usize = 0;
    for (lines.items[start..]) |line| {
        if (try parseLogLine(arena, line)) |entry| {
            try entries.append(arena, entry);
        } else {
            skipped += 1;
        }
    }
    return .{ .ok = .{
        .file = current_path,
        .entries = try entries.toOwnedSlice(arena),
        .skipped = skipped,
    } };
}

const CommandFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    workspace: []u8,

    fn init(alloc: Allocator) !CommandFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        profile_paths.resetFxHomeForTest();
        const io = io_mod.getIo();
        try tmp.dir.createDirPath(io, "home/.fx");
        try tmp.dir.createDirPath(io, "workspace/.fx");
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
        return .{ .tmp = tmp, .root = root, .home = home, .workspace = workspace };
    }

    fn deinit(self: *CommandFixture, alloc: Allocator) void {
        alloc.free(self.workspace);
        alloc.free(self.home);
        alloc.free(self.root);
        self.tmp.cleanup();
    }
};

fn writeFixtureFile(alloc: Allocator, path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn readFixtureFile(alloc: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, alloc, .limited(1 << 20));
}

test "commandForSave resolves typed paths and saves them by the file rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { command: []const u8, project: bool, expected: []const u8 }{
        .{ .command = "true", .project = false, .expected = "true" },
        .{ .command = "./guard.sh", .project = false, .expected = "/ws/guard.sh" },
        .{ .command = "scripts/a.sh", .project = false, .expected = "/ws/scripts/a.sh" },
        .{ .command = "/opt/guard.sh", .project = false, .expected = "/opt/guard.sh" },
        .{ .command = "./.fx/guard.sh", .project = true, .expected = "./guard.sh" },
        .{ .command = "scripts/a.sh", .project = true, .expected = "./../scripts/a.sh" },
        .{ .command = "/ws/.fx/hooks/a.sh", .project = true, .expected = "./hooks/a.sh" },
        .{ .command = "/ws/.fxguard.sh", .project = true, .expected = "./../.fxguard.sh" },
        .{ .command = "/ws/scripts/../scripts/a.sh", .project = true, .expected = "./../scripts/a.sh" },
        .{ .command = "/tmp/other.sh", .project = true, .expected = "/tmp/other.sh" },
        .{ .command = "../outside.sh", .project = true, .expected = "/outside.sh" },
        .{ .command = "sh", .project = true, .expected = "sh" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, try commandForSave(arena, case.command, "/ws", case.project));
    }
}

test "realWorkspace resolves a folder path to its real path" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const odd = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "..", "workspace", "." });
    defer alloc.free(odd);
    const resolved = try realWorkspace(arena_state.allocator(), odd);
    try std.testing.expectEqualStrings(fixture.workspace, resolved);
}

fn nestedJsonValue(allocator: Allocator, depth: usize) Allocator.Error![]u8 {
    const bytes = try allocator.alloc(u8, depth * 2);
    @memset(bytes[0..depth], '[');
    @memset(bytes[depth..], ']');
    return bytes;
}

test "mcpFailureMessage names the settings file, its lock, or the fx folder" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    profile_paths.resetFxHomeForTest();
    const home = "/home/visitor";
    const cases = [_]struct { failure: config_runtime.CommitFailure, expected: []const u8 }{
        .{ .failure = .{ .err = error.DurablePathUnsafe, .path = .file }, .expected = try profile_paths.settingsPath(arena, home) },
        .{ .failure = .{ .err = error.DurablePathUnsafe, .path = .lock }, .expected = try profile_paths.settingsLockPath(arena, home) },
        .{ .failure = .{ .err = error.DurablePathUnsafe, .path = .folder }, .expected = try profile_paths.rootDir(arena, home) },
        .{ .failure = .{ .err = error.DurablePathUnsafe }, .expected = try profile_paths.rootDir(arena, home) },
    };
    for (cases) |case| {
        const message = try mcpFailureMessage(arena, home, case.failure, "trusted the hooks, but could not trust");
        try std.testing.expect(std.mem.find(u8, message, case.expected) != null);
        try std.testing.expect(std.mem.find(u8, message, "the servers in .mcp.json") != null);
    }
}

test "testHook refuses --input nested past the stringify limit" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    const own_path = try trust.ownFilePath(alloc, fixture.home);
    defer alloc.free(own_path);
    try writeFixtureFile(alloc, own_path, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try std.mem.concat(arena, u8, &.{ "{\"a\":", try nestedJsonValue(arena, 300), "}" });
    const refused = try testHook(arena, fixture.home, fixture.workspace, "guard", deep, .{}, false);
    const failure = switch (refused) {
        .failed => |value| value,
        .ok => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("HookInputTooDeep", failure.code);
    try std.testing.expectEqualStrings("fx hook test: --input nests too deeply", failure.message);
    const limit = try std.mem.concat(arena, u8, &.{ "{\"a\":", try nestedJsonValue(arena, 255), "}" });
    const accepted = try testHook(arena, fixture.home, fixture.workspace, "guard", limit, .{}, false);
    try std.testing.expect(accepted == .ok);
}

test "renderHookFile refuses a schema nested past the stringify limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try std.json.parseFromSliceLeaky(Value, arena, try nestedJsonValue(arena, 300), .{ .parse_numbers = false });
    try std.testing.expectError(error.HookFileTooDeep, renderHookFile(arena, &.{}, deep));
    const limit = try std.json.parseFromSliceLeaky(Value, arena, try nestedJsonValue(arena, 255), .{ .parse_numbers = false });
    const text = try renderHookFile(arena, &.{}, limit);
    try std.testing.expect(std.mem.find(u8, text, "\"$schema\"") != null);
}

test "commands.add keeps the schema and trusts an own hook, and remove forgets it" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    const own_path = try trust.ownFilePath(alloc, fixture.home);
    defer alloc.free(own_path);
    try writeFixtureFile(alloc, own_path, "{\"$schema\":\"s\",\"hooks\":{\"PreToolUse\":[{\"id\":\"old\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const added = try add(arena, fixture.home, fixture.workspace, .{
        .id = "new",
        .event_word = "PreToolUse",
        .tool = "shell",
        .command = "/usr/bin/true",
    });
    switch (added) {
        .ok => |value| try std.testing.expect(value.trusted),
        .failed => return error.TestUnexpectedResult,
    }
    const after = try readFixtureFile(alloc, own_path);
    defer alloc.free(after);
    try std.testing.expect(std.mem.find(u8, after, "\"$schema\"") != null);
    try std.testing.expect(std.mem.find(u8, after, "\"new\"") != null);
    const listed = try list(arena, fixture.home, fixture.workspace);
    var found = false;
    for (listed.rows) |row| {
        if (std.mem.eql(u8, row.hook.id, "new")) {
            found = true;
            try std.testing.expectEqual(trust.State.trusted, row.state);
        }
    }
    try std.testing.expect(found);

    const removed = try remove(arena, fixture.home, fixture.workspace, "new");
    try std.testing.expect(removed == .ok);
    const after_remove = try readFixtureFile(alloc, own_path);
    defer alloc.free(after_remove);
    try std.testing.expect(std.mem.find(u8, after_remove, "\"new\"") == null);
    try std.testing.expect(std.mem.find(u8, after_remove, "\"old\"") != null);
    const trust_path = try folder_trust.path(alloc, fixture.home);
    defer alloc.free(trust_path);
    const trust_text = readFixtureFile(alloc, trust_path) catch "";
    defer alloc.free(trust_text);
    try std.testing.expect(std.mem.find(u8, trust_text, "\"new\"") == null);
}

test "commands.add refuses a duplicate id and keeps the file bytes" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    const own_path = try trust.ownFilePath(alloc, fixture.home);
    defer alloc.free(own_path);
    const original = "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}";
    try writeFixtureFile(alloc, own_path, original);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const outcome = try add(arena_state.allocator(), fixture.home, fixture.workspace, .{
        .id = "guard",
        .event_word = "PreToolUse",
        .tool = "shell",
        .command = "/usr/bin/true",
    });
    const failure = switch (outcome) {
        .failed => |value| value,
        .ok => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("DuplicateHookId", failure.code);
    const after = try readFixtureFile(alloc, own_path);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(original, after);
}

test "commands.testHook refuses an untrusted hook inside fx's own agent and runs it as a person" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    const own_path = try trust.ownFilePath(alloc, fixture.home);
    defer alloc.free(own_path);
    try writeFixtureFile(alloc, own_path, "{\"hooks\":{\"Stop\":[{\"id\":\"guard\",\"command\":\"/usr/bin/true\"}]}}");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = try testHook(arena, fixture.home, fixture.workspace, "guard", "{}", .{}, true);
    const failure = switch (refused) {
        .failed => |value| value,
        .ok => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("HookWaitsForTrust", failure.code);
    const ran = try testHook(arena, fixture.home, fixture.workspace, "guard", "{}", .{}, false);
    switch (ran) {
        .ok => |value| try std.testing.expectEqual(Verdict.none, value.verdict),
        .failed => return error.TestUnexpectedResult,
    }
}

test "writeTempAndVerify refuses a file that changed before the rename" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "hooks.json" });
    defer alloc.free(path);
    try writeFixtureFile(alloc, path, "one");
    try writeFixtureFile(alloc, path, "three");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const failure = (try writeTempAndVerify(arena_state.allocator(), path, "hooks.json", "one", "two")) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("HookFileChanged", failure.code);
    const kept = try readFixtureFile(alloc, path);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("three", kept);
}

test "restoreHookFile keeps a file that changed after fx wrote it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "hooks.json" });
    defer alloc.free(path);
    try writeFixtureFile(alloc, path, "external edit");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    restoreHookFile(arena_state.allocator(), path, "fx text", null);
    const kept = try readFixtureFile(alloc, path);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("external edit", kept);
}

test "commands.log reads both files newest last and skips a broken line" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/logs");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const current_path = try log_mod.path(arena, fixture.home);
    const older_path = try log_mod.oldPath(arena, fixture.home);
    try writeFixtureFile(alloc, older_path, "{\"time_ms\":1,\"event\":\"Stop\",\"hook\":\"a\",\"decision\":\"allow\",\"duration_ms\":2}\n");
    try writeFixtureFile(alloc, current_path, "not json\n{\"time_ms\":3,\"event\":\"PreToolUse\",\"hook\":\"b\",\"decision\":\"deny\",\"duration_ms\":4}\n");
    const outcome = try log(arena, fixture.home, 20);
    const result = switch (outcome) {
        .ok => |value| value,
        .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), result.entries.len);
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    try std.testing.expectEqualStrings("Stop", result.entries[0].event);
    try std.testing.expectEqualStrings("PreToolUse", result.entries[1].event);
}

test "commands.trustAll keeps a damaged trust file as a copy and trusts the listed hook" {
    const alloc = std.testing.allocator;
    var fixture = try CommandFixture.init(alloc);
    defer fixture.deinit(alloc);
    const own_path = try trust.ownFilePath(alloc, fixture.home);
    defer alloc.free(own_path);
    try writeFixtureFile(alloc, own_path, "{\"hooks\":{\"Stop\":[{\"id\":\"guard\",\"command\":\"/usr/bin/true\"}]}}");
    const trust_file = try folder_trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try writeFixtureFile(alloc, trust_file, "{broken");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outcome = try trustAll(arena, fixture.home, fixture.workspace);
    try std.testing.expect(outcome == .ok);
    const backup = try alloc.print("{s}.damaged", .{trust_file});
    defer alloc.free(backup);
    try std.Io.Dir.cwd().access(io_mod.getIo(), backup, .{});
    const listed = try list(arena, fixture.home, fixture.workspace);
    try std.testing.expectEqual(@as(usize, 1), listed.rows.len);
    try std.testing.expectEqual(trust.State.trusted, listed.rows[0].state);
}
