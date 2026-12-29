//! Reads the two hook files for one working folder into an immutable snapshot,
//! keeps it while their identity does not change, and turns refusals and
//! per-hook problems into the messages and stop text of behaviors.md.

const std = @import("std");
const hooks_lib = @import("libfx_hooks");
const trust = @import("trust.zig");
const steps = @import("steps.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const pathing = @import("../workspace/pathing.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A caller's cancel request. `.none` means the caller has no cancel flag.
pub const Cancel = struct {
    flag: ?*const std.atomic.Value(bool) = null,

    pub const none: Cancel = .{};

    pub fn requested(self: Cancel) bool {
        const flag = self.flag orelse return false;
        return flag.load(.seq_cst);
    }
};
const max_file_bytes = hooks_lib.limits.max_file_bytes;

pub const project_display = ".fx/hooks.json";
pub fn ownDisplay() []const u8 {
    return profile_paths.displayText("~/.fx/hooks.json");
}
pub fn trustDisplay() []const u8 {
    return profile_paths.displayText("~/.fx/hooks-trust.json");
}

pub const Stamp = union(enum) {
    missing,
    present: struct { size: u64, mtime: i96, ctime: i96, inode: u64, kind: std.Io.File.Kind },
    unreadable,
};

fn stampOf(stat: std.Io.File.Stat) Stamp {
    return .{ .present = .{
        .size = stat.size,
        .mtime = stat.mtime.nanoseconds,
        .ctime = stat.ctime.nanoseconds,
        .inode = @intCast(stat.inode),
        .kind = stat.kind,
    } };
}

fn stampEqual(a: Stamp, b: Stamp) bool {
    return switch (a) {
        .missing => b == .missing,
        .unreadable => b == .unreadable,
        .present => |left| switch (b) {
            .present => |right| left.size == right.size and left.mtime == right.mtime and
                left.ctime == right.ctime and left.inode == right.inode and left.kind == right.kind,
            else => false,
        },
    };
}

fn statStamp(path: []const u8) Stamp {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unreadable,
    };
    return stampOf(stat);
}

/// One hook file as read for a snapshot. Its slices point into the snapshot
/// arena or an older snapshot that the caller keeps until the end of the process.
pub const File = struct {
    path: []const u8 = "",
    display: []const u8 = "",
    source: hooks_lib.Source,
    stamp: Stamp = .missing,
    state: steps.LoadState = .missing,
    exists: bool = false,
    read: bool = true,
    hooks: []const hooks_lib.Hook = &.{},
    problems: []const hooks_lib.Problem = &.{},
    old_format: ?hooks_lib.OldFormat = null,
    refusal: ?hooks_lib.Refusal = null,
    identity: ?Identity = null,
};

const Identity = struct { device: u64, inode: u64 };

fn identityOf(file: std.Io.File, stat: std.Io.File.Stat) ?Identity {
    const device = pathing.descriptorDevice(file.handle) catch return null;
    const identity = pathing.fileIdentity(device, stat);
    return .{ .device = identity.device, .inode = identity.inode };
}

fn sameIdentity(left: ?Identity, right: ?Identity) bool {
    const a = left orelse return false;
    const b = right orelse return false;
    return a.device == b.device and a.inode == b.inode;
}

/// One active hook of the snapshot in file order.
pub const Entry = struct {
    hook: hooks_lib.Hook,
    file_path: []const u8,
    file_display: []const u8,
    source: hooks_lib.Source,
    trust_state: trust.State,
};

/// A hook that does not run because the file `other_display` has its id.
pub const Duplicate = struct { id: []const u8, file_display: []const u8, other_display: []const u8 };
pub const Gone = struct { id: []const u8, file_display: []const u8 };

pub const Snapshot = struct {
    alloc: Allocator,
    arena: std.heap.ArenaAllocator,
    lookup_key: []const u8,
    workspace_root: []const u8,
    home: ?[]const u8,
    own: File,
    project: File,
    trust_stamp: Stamp,
    trust_failed: ?trust.Failure,
    store_ok: bool,
    entries: []const Entry,
    duplicates: []const Duplicate,
    gone: []const Gone,

    pub fn deinit(self: *Snapshot) void {
        const alloc = self.alloc;
        self.arena.deinit();
        alloc.destroy(self);
    }
};

pub const Report = struct {
    stop: ?[]const u8 = null,
    messages: []const []const u8 = &.{},
};

/// Loads a snapshot for `lookup_key`, the folder path the caller gave. When
/// the files resolve to the same folder and keep the same identities, it
/// returns `old` without reading or tracing anything. Otherwise it reads only
/// the files whose identity changed, emits one load line for each of them, and
/// returns a new snapshot.
pub fn load(
    alloc: Allocator,
    old: ?*Snapshot,
    home: ?[]const u8,
    lookup_key: []const u8,
    view: trust.View,
    agent: []const u8,
    cancel: Cancel,
) (Allocator.Error || error{Cancelled})!*Snapshot {
    if (cancel.requested()) return error.Cancelled;
    var temp_state = std.heap.ArenaAllocator.init(alloc);
    defer temp_state.deinit();
    const temp = temp_state.allocator();

    input_loop_guard.noteBlockingWork(.file_read);
    const workspace_root: []const u8 = io_mod.realpathAlloc(temp, lookup_key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => lookup_key,
    };
    const own_path: []const u8 = if (home) |path| try trust.ownFilePath(temp, path) else "";
    const project_path = try trust.projectFilePath(temp, workspace_root);
    const trust_path: []const u8 = if (home) |path| try folder_trust.path(temp, path) else "";
    const own_stamp: Stamp = if (home != null) statStamp(own_path) else .missing;
    const project_stamp = statStamp(project_path);
    const trust_stamp: Stamp = if (home != null) statStamp(trust_path) else .missing;
    const trust_failed: ?trust.Failure = switch (view) {
        .ok => null,
        .failed => |failure| failure,
    };

    const same_workspace = if (old) |previous|
        std.mem.eql(u8, previous.lookup_key, lookup_key) and std.mem.eql(u8, previous.workspace_root, workspace_root)
    else
        false;
    if (old) |previous| {
        if (same_workspace and
            stampEqual(previous.own.stamp, own_stamp) and
            stampEqual(previous.project.stamp, project_stamp) and
            stampEqual(previous.trust_stamp, trust_stamp) and
            std.meta.eql(previous.trust_failed, trust_failed))
        {
            return previous;
        }
    }

    const snapshot = try alloc.create(Snapshot);
    snapshot.* = .{
        .alloc = alloc,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .lookup_key = "",
        .workspace_root = "",
        .home = null,
        .own = .{ .source = .own },
        .project = .{ .source = .project },
        .trust_stamp = trust_stamp,
        .trust_failed = trust_failed,
        .store_ok = switch (view) {
            .ok => true,
            .failed => false,
        },
        .entries = &.{},
        .duplicates = &.{},
        .gone = &.{},
    };
    errdefer snapshot.deinit();
    const arena = snapshot.arena.allocator();
    snapshot.lookup_key = try arena.dupe(u8, lookup_key);
    snapshot.workspace_root = try arena.dupe(u8, workspace_root);
    snapshot.home = if (home) |path| try arena.dupe(u8, path) else null;

    const folder_trusted = switch (view) {
        .ok => |store| store.isFolderTrusted(workspace_root),
        .failed => false,
    };

    var old_own: ?File = null;
    var old_project: ?File = null;
    if (same_workspace) {
        old_own = old.?.own;
        old_project = old.?.project;
    }
    snapshot.own = try loadFile(arena, old_own, own_path, .own, own_stamp, folder_trusted, agent, cancel, null);
    if (cancel.requested()) return error.Cancelled;
    snapshot.own.path = try arena.dupe(u8, own_path);
    snapshot.own.display = ownDisplay();
    if (snapshot.own.state == .invalid) {
        snapshot.project = .{
            .source = .project,
            .stamp = .missing,
            .state = .missing,
            .exists = project_stamp != .missing,
            .read = false,
        };
    } else {
        snapshot.project = try loadFile(arena, old_project, project_path, .project, project_stamp, folder_trusted, agent, cancel, snapshot.own.identity);
        if (cancel.requested()) return error.Cancelled;
    }
    snapshot.project.path = try arena.dupe(u8, project_path);
    snapshot.project.display = project_display;

    var entries: std.ArrayList(Entry) = .empty;
    var duplicates: std.ArrayList(Duplicate) = .empty;
    var seen = std.StringHashMap(void).init(arena);
    if (snapshot.own.state == .ok) {
        for (snapshot.own.hooks) |hook| {
            const own_state = stateOf(view, workspace_root, snapshot.own.path, .own, hook);
            if (own_state == .new and approvedInProject(view, workspace_root, &snapshot.project, hook.id)) {
                try duplicates.append(arena, .{ .id = hook.id, .file_display = ownDisplay(), .other_display = project_display });
                continue;
            }
            try seen.put(hook.id, {});
            try entries.append(arena, .{
                .hook = hook,
                .file_path = snapshot.own.path,
                .file_display = ownDisplay(),
                .source = .own,
                .trust_state = own_state,
            });
        }
    }
    if (snapshot.project.state == .ok) {
        for (snapshot.project.hooks) |hook| {
            if (seen.contains(hook.id)) {
                try duplicates.append(arena, .{ .id = hook.id, .file_display = project_display, .other_display = ownDisplay() });
                continue;
            }
            try seen.put(hook.id, {});
            try entries.append(arena, .{
                .hook = hook,
                .file_path = snapshot.project.path,
                .file_display = project_display,
                .source = .project,
                .trust_state = stateOf(view, workspace_root, snapshot.project.path, .project, hook),
            });
        }
    }
    snapshot.entries = try entries.toOwnedSlice(arena);
    snapshot.duplicates = try duplicates.toOwnedSlice(arena);

    var gone: std.ArrayList(Gone) = .empty;
    if (switch (view) {
        .ok => true,
        .failed => false,
    }) {
        const store = view.ok;
        var files: [2]trust.File = undefined;
        var count: usize = 0;
        if (home != null) {
            files[count] = .{ .path = snapshot.own.path, .hooks = if (snapshot.own.state == .ok) snapshot.own.hooks else &.{} };
            count += 1;
        }
        files[count] = .{ .path = snapshot.project.path, .hooks = if (snapshot.project.state == .ok) snapshot.project.hooks else &.{} };
        count += 1;
        const missing = try trust.goneHooks(arena, store, files[0..count]);
        for (missing) |item| {
            const display = if (std.mem.eql(u8, item.path, snapshot.own.path)) ownDisplay() else project_display;
            try gone.append(arena, .{
                .id = try arena.dupe(u8, item.id),
                .file_display = display,
            });
        }
    }
    snapshot.gone = try gone.toOwnedSlice(arena);
    return snapshot;
}

/// Whether the person approved a hook of the project file with this id. A new hook in the own file never takes
/// its place: a new hook does not run, so nothing would guard the action.
fn approvedInProject(view: trust.View, workspace_root: []const u8, project: *const File, id: []const u8) bool {
    if (project.state != .ok) return false;
    for (project.hooks) |hook| {
        if (!std.mem.eql(u8, hook.id, id)) continue;
        return switch (stateOf(view, workspace_root, project.path, .project, hook)) {
            .trusted, .changed => true,
            .new, .disabled => false,
        };
    }
    return false;
}

fn stateOf(
    view: trust.View,
    workspace_root: []const u8,
    file_path: []const u8,
    source: hooks_lib.Source,
    hook: hooks_lib.Hook,
) trust.State {
    return switch (view) {
        .failed => .new,
        .ok => |store| trust.state(store, workspace_root, file_path, source, hook),
    };
}

fn badState(source: hooks_lib.Source, project_trusted: bool) steps.LoadState {
    return if (source == .project and !project_trusted) .untrusted else .invalid;
}

fn loadFile(
    arena: Allocator,
    old_file: ?File,
    file_path: []const u8,
    source: hooks_lib.Source,
    stamp: Stamp,
    project_trusted: bool,
    agent: []const u8,
    cancel: Cancel,
    same_as: ?Identity,
) (Allocator.Error || error{Cancelled})!File {
    if (cancel.requested()) return error.Cancelled;
    if (old_file) |previous| {
        if (previous.read and stampEqual(previous.stamp, stamp)) {
            var reused = previous;
            if (previous.state == .untrusted or previous.state == .invalid) {
                const state = badState(source, project_trusted);
                if (state != previous.state) {
                    steps.load(agent, source, state);
                    reused.state = state;
                }
            }
            return reused;
        }
    }
    if (stamp == .missing) {
        steps.load(agent, source, .missing);
        return .{ .source = source, .stamp = stamp, .state = .missing, .exists = false };
    }
    if (stamp == .unreadable) {
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .no_permission };
    }
    const present = stamp.present;
    if (present.kind == .directory) {
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .is_folder };
    }
    if (present.size > max_file_bytes) {
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .too_large };
    }
    if (present.kind != .file) {
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .no_permission };
    }

    input_loop_guard.noteBlockingWork(.file_read);
    const opened = io_mod.openExistingReadOnlyRegularFileWithStat(std.Io.Dir.cwd(), file_path, .follow) catch |err| switch (err) {
        error.FileNotFound => {
            steps.load(agent, source, .missing);
            return .{ .source = source, .stamp = .missing, .state = .missing, .exists = false };
        },
        else => {
            const state = badState(source, project_trusted);
            steps.load(agent, source, state);
            return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .no_permission };
        },
    };
    var file = opened.file;
    defer file.close(io_mod.getIo());
    const identity = identityOf(file, opened.stat);
    if (sameIdentity(same_as, identity)) {
        return .{ .source = source, .stamp = stamp, .state = .missing, .exists = false, .read = false, .identity = identity };
    }
    const read_result = if (cancel.flag != null)
        io_mod.readFileToEndPassingCancel(arena, &file, max_file_bytes + 1)
    else
        io_mod.readFileToEnd(arena, &file, max_file_bytes + 1);
    const bytes = read_result catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) return error.Cancelled;
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .no_permission };
    };
    if (cancel.requested()) return error.Cancelled;
    if (bytes.len > max_file_bytes) {
        const state = badState(source, project_trusted);
        steps.load(agent, source, state);
        return .{ .source = source, .stamp = stamp, .state = state, .exists = true, .refusal = .too_large };
    }
    switch (try hooks_lib.parseFile(arena, bytes)) {
        .hooks => |loaded| {
            steps.load(agent, source, .ok);
            return .{
                .source = source,
                .stamp = stamp,
                .state = .ok,
                .exists = true,
                .hooks = loaded.hooks,
                .problems = loaded.problems,
                .identity = identity,
            };
        },
        .old_format => |old_format| {
            const state = badState(source, project_trusted);
            steps.load(agent, source, state);
            return .{
                .source = source,
                .stamp = stamp,
                .state = state,
                .exists = true,
                .old_format = old_format,
            };
        },
        .refused => |refused| {
            const state = badState(source, project_trusted);
            steps.load(agent, source, state);
            return .{
                .source = source,
                .stamp = stamp,
                .state = state,
                .exists = true,
                .refusal = refused,
            };
        },
    }
}

pub fn written(arena: Allocator, comptime func: anytype, args: anytype) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    @call(.auto, func, .{&out.writer} ++ args) catch return error.OutOfMemory;
    return arena.dupe(u8, out.written());
}

fn writtenSafe(arena: Allocator, comptime func: anytype, args: anytype) Allocator.Error![]const u8 {
    const raw = try written(arena, func, args);
    return text_utils.dupeTerminalSafeText(arena, raw);
}

pub fn refusalText(arena: Allocator, file_name: []const u8, refused: hooks_lib.Refusal) Allocator.Error![]const u8 {
    return writtenSafe(arena, hooks_lib.messages.writeRefusal, .{ file_name, refused });
}

pub fn problemText(arena: Allocator, file_name: []const u8, problem: hooks_lib.Problem) Allocator.Error![]const u8 {
    return writtenSafe(arena, hooks_lib.messages.writeProblem, .{ file_name, problem });
}

pub fn duplicateText(arena: Allocator, duplicate: Duplicate) Allocator.Error![]const u8 {
    return writtenSafe(arena, hooks_lib.messages.writeDuplicateAcross, .{ duplicate.file_display, duplicate.id, duplicate.other_display });
}

pub fn oldFormatText(arena: Allocator, file_name: []const u8, old: hooks_lib.OldFormat) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    hooks_lib.messages.writeOldFormat(&out.writer, file_name, old.new_text, old.removed_events) catch return error.OutOfMemory;
    for (old.skipped) |problem| {
        out.writer.writeAll("\n") catch return error.OutOfMemory;
        hooks_lib.messages.writeProblem(&out.writer, file_name, problem) catch return error.OutOfMemory;
    }
    return text_utils.dupeTerminalSafeText(arena, out.written());
}

fn stopWithHint(arena: Allocator, first: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ first, "\n", hooks_lib.messages.fix_hint });
}

pub fn trustFailureReason(failure: trust.Failure) []const u8 {
    return switch (failure) {
        .unsafe => "other users can write it.",
        .not_regular => "it is not a regular file.",
        .invalid => "it is not valid JSON.",
        .unreadable => "fx has no permission to read it.",
    };
}

/// Builds the stop text and the once-per-session messages of one snapshot.
/// Every string is allocated in `arena`; the caller frees them with `arena`.
pub fn report(arena: Allocator, snapshot: *const Snapshot, place: hooks_lib.Place) Allocator.Error!Report {
    var stop: ?[]const u8 = null;
    var messages: std.ArrayList([]const u8) = .empty;

    const own_bad = snapshot.own.state == .invalid;
    const project_bad = snapshot.project.state == .invalid;
    if (own_bad) {
        const first = if (snapshot.own.old_format) |old|
            try oldFormatText(arena, ownDisplay(), old)
        else
            try refusalText(arena, ownDisplay(), snapshot.own.refusal.?);
        stop = try stopWithHint(arena, first);
    } else if (project_bad) {
        const first = if (snapshot.project.old_format) |old|
            try oldFormatText(arena, project_display, old)
        else
            try refusalText(arena, project_display, snapshot.project.refusal.?);
        stop = try stopWithHint(arena, first);
    } else if (snapshot.trust_failed != null and (snapshot.own.exists or snapshot.project.exists)) {
        var raw: Writer.Allocating = .init(arena);
        defer raw.deinit();
        hooks_lib.messages.writeTrustRefused(&raw.writer, trustDisplay(), trustFailureReason(snapshot.trust_failed.?)) catch return error.OutOfMemory;
        stop = try stopWithHint(arena, try text_utils.dupeTerminalSafeText(arena, raw.written()));
    }

    if (stop != null) return .{ .stop = stop, .messages = &.{} };

    if (snapshot.own.state == .untrusted) {
        const text = if (snapshot.own.old_format) |old|
            try oldFormatText(arena, ownDisplay(), old)
        else
            try refusalText(arena, ownDisplay(), snapshot.own.refusal.?);
        try messages.append(arena, text);
    }
    if (snapshot.project.state == .untrusted) {
        const text = if (snapshot.project.old_format) |old|
            try oldFormatText(arena, project_display, old)
        else
            try refusalText(arena, project_display, snapshot.project.refusal.?);
        try messages.append(arena, text);
    }

    if (snapshot.own.state == .ok) {
        for (snapshot.own.problems) |problem| {
            try messages.append(arena, try problemText(arena, ownDisplay(), problem));
        }
    }
    if (snapshot.project.state == .ok) {
        for (snapshot.project.problems) |problem| {
            try messages.append(arena, try problemText(arena, project_display, problem));
        }
    }
    for (snapshot.duplicates) |duplicate| {
        try messages.append(arena, try duplicateText(arena, duplicate));
    }

    var own_new: std.ArrayList([]const u8) = .empty;
    var project_new: usize = 0;
    for (snapshot.entries) |entry| {
        if (entry.trust_state != .new) continue;
        if (entry.source == .own) {
            try own_new.append(arena, entry.hook.id);
        } else {
            project_new += 1;
        }
    }
    const hint: []const u8 = if (place == .terminal) "Run /trust." else "Run fx hook trust.";
    if (own_new.items.len > 0) {
        var raw: Writer.Allocating = .init(arena);
        defer raw.deinit();
        hooks_lib.messages.writeNewOwnHooks(&raw.writer, ownDisplay(), own_new.items, hint) catch return error.OutOfMemory;
        try messages.append(arena, try text_utils.dupeTerminalSafeText(arena, raw.written()));
    }
    if (project_new > 0) {
        const suffix = if (place == .terminal)
            ". Run /trust."
        else
            try arena.print(": run fx hook trust in {s}.", .{snapshot.workspace_root});
        var raw: Writer.Allocating = .init(arena);
        defer raw.deinit();
        hooks_lib.messages.writeNewProjectHooks(&raw.writer, project_new, project_display, suffix) catch return error.OutOfMemory;
        try messages.append(arena, try text_utils.dupeTerminalSafeText(arena, raw.written()));
    }
    for (snapshot.gone) |gone| {
        var raw: Writer.Allocating = .init(arena);
        defer raw.deinit();
        hooks_lib.messages.writeGoneHook(&raw.writer, gone.id, gone.file_display) catch return error.OutOfMemory;
        try messages.append(arena, try text_utils.dupeTerminalSafeText(arena, raw.written()));
    }

    return .{ .stop = null, .messages = try messages.toOwnedSlice(arena) };
}

test "a missing own and project file load as missing and a later load reuses the snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace");

    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    const view: trust.View = .{ .ok = &store };
    var snapshot = try load(alloc, null, home, workspace, view, "session-1", .none);
    defer snapshot.deinit();
    try std.testing.expectEqual(steps.LoadState.missing, snapshot.own.state);
    try std.testing.expectEqual(steps.LoadState.missing, snapshot.project.state);
    const again = try load(alloc, snapshot, home, workspace, view, "session-1", .none);
    try std.testing.expect(again == snapshot);
}

test "an untrusted bad project file is a message, while a trusted bad own file stops" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace/.fx");
    const project_file = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project_file);
    try io_mod.writeFileAtomic(alloc, project_file, "{not json");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), project_file, std.Io.File.Permissions.fromMode(0o600), .{});

    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    var snapshot = try load(alloc, null, home, workspace, .{ .ok = &store }, "session-1", .none);
    defer snapshot.deinit();
    try std.testing.expectEqual(steps.LoadState.untrusted, snapshot.project.state);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try report(arena_state.allocator(), snapshot, .elsewhere);
    try std.testing.expect(result.stop == null);
    try std.testing.expectEqual(@as(usize, 1), result.messages.len);
    try std.testing.expect(std.mem.startsWith(u8, result.messages[0], "fx cannot read .fx/hooks.json: line 1 is not valid JSON."));

    const own_file = try trust.ownFilePath(alloc, home);
    defer alloc.free(own_file);
    try io_mod.writeFileAtomic(alloc, own_file, "{not json");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), own_file, std.Io.File.Permissions.fromMode(0o600), .{});
    var snapshot2 = try load(alloc, snapshot, home, workspace, .{ .ok = &store }, "session-1", .none);
    defer if (snapshot2 != snapshot) snapshot2.deinit();
    var arena2 = std.heap.ArenaAllocator.init(alloc);
    defer arena2.deinit();
    const result2 = try report(arena2.allocator(), snapshot2, .elsewhere);
    try std.testing.expect(result2.stop != null);
    try std.testing.expect(std.mem.endsWith(u8, result2.stop.?, hooks_lib.messages.fix_hint));
}

test "a FIFO own hook file is refused without waiting for a writer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const own_file = try trust.ownFilePath(alloc, home);
    defer alloc.free(own_file);
    const fifo = try alloc.allocSentinel(u8, own_file.len, 0);
    defer alloc.free(fifo);
    @memcpy(fifo, own_file);
    try testing_fifo.makeFifo(fifo.ptr);

    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    var snapshot = try load(alloc, null, home, workspace, .{ .ok = &store }, "session-1", .none);
    defer snapshot.deinit();
    try std.testing.expectEqual(steps.LoadState.invalid, snapshot.own.state);
    try std.testing.expect(snapshot.own.refusal != null);
}

test "a project link to the own hook file loads it once as the own file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try alloc.dupe(u8, buf[0..try tmp.dir.realPath(std.testing.io, &buf)]);
    defer alloc.free(root);
    const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace/.fx");
    const own_file = try std.Io.Dir.path.join(alloc, &.{ home, ".fx/hooks.json" });
    defer alloc.free(own_file);
    const project_file = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project_file);
    try io_mod.writeFileAtomic(alloc, own_file, "{\"hooks\":{\"Stop\":[{\"id\":\"home-stop\",\"command\":\"/usr/bin/true\"}]}}");
    try tmp.dir.symLink(std.testing.io, own_file, project_file, .{});

    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    var snapshot = try load(alloc, null, home, workspace, .{ .ok = &store }, "session-1", .none);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot.entries.len);
    try std.testing.expectEqual(hooks_lib.Source.own, snapshot.entries[0].source);
    try std.testing.expectEqual(steps.LoadState.missing, snapshot.project.state);
    try std.testing.expect(!snapshot.project.exists);
    try std.testing.expectEqual(@as(usize, 0), snapshot.duplicates.len);
}
