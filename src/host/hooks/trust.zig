//! Per-hook trust for hooks: the `"hooks"` list in `~/.fx/hooks-trust.json`, one hook's
//! state, the person's approve, forget, disable, and enable steps, the approved hooks that
//! disappeared, and the check directly before a hook starts.

const std = @import("std");
const hooks_lib = @import("libfx_hooks");
const folder_trust = @import("../../core/folder_trust/folder_trust.zig");
const io_mod = @import("../../core/shared/io.zig");
const profile_paths = @import("../../core/shared/profile_paths.zig");
const input_loop_guard = @import("../../core/shared/input_loop_guard.zig");
const config_runtime = @import("../../core/config/config_runtime.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const own_file_relative = "hooks.json";
pub const project_file_relative = ".fx/hooks.json";
const max_hook_file_bytes = hooks_lib.limits.max_file_bytes;
const restat_attempts = 3;

/// The state of one hook as the person sees it.
pub const State = enum { trusted, new, changed, disabled };

/// Why the trust file cannot be used. The caller knows its path and gives the words.
pub const Failure = enum { unsafe, not_regular, invalid, unreadable };

/// The trust file's contents, or its typed failure. A missing file is an empty store. The
/// caller frees the store with `deinit`.
pub const Load = union(enum) {
    store: folder_trust.Store,
    failed: Failure,

    pub fn deinit(self: *Load, alloc: Allocator) void {
        switch (self.*) {
            .store => |*store| store.deinit(alloc),
            .failed => {},
        }
        self.* = undefined;
    }
};

/// The person's own hook file: `~/.fx/hooks.json`, or under `$FX_HOME`. The caller owns the
/// result and frees it with `alloc`.
pub fn ownFilePath(alloc: Allocator, home: []const u8) Allocator.Error![]u8 {
    return profile_paths.rootPath(alloc, home, &.{own_file_relative});
}

/// The project hook file: `<workspace_root>/.fx/hooks.json`. The caller owns the result and
/// frees it with `alloc`.
pub fn projectFilePath(alloc: Allocator, workspace_root: []const u8) Allocator.Error![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ workspace_root, project_file_relative });
}

/// Reads the trust file for `home`. Reports the read to `input_loop_guard`. The caller owns
/// the result and frees it with `deinit`.
pub fn load(alloc: Allocator, home: []const u8) Allocator.Error!Load {
    input_loop_guard.noteBlockingWork(.file_read);
    const trust_file = try folder_trust.path(alloc, home);
    defer alloc.free(trust_file);
    return loadFile(alloc, trust_file);
}

fn loadFile(alloc: Allocator, trust_file: []const u8) Allocator.Error!Load {
    const store = folder_trust.load(alloc, trust_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TrustFileUnsafe => return .{ .failed = .unsafe },
        error.TrustFileNotRegular => return .{ .failed = .not_regular },
        error.TrustFileInvalid => return .{ .failed = .invalid },
        error.TrustFileUnreadable => return .{ .failed = .unreadable },
    };
    return .{ .store = store };
}

/// The SHA-256 approval hash of one hook: SHA-256 over the bytes `hooks_lib.hashInput` writes.
pub fn hookHash(hook: hooks_lib.Hook) folder_trust.Hash {
    var buffer: [1024]u8 = undefined;
    var hashing = std.Io.Writer.Hashing(Sha256).init(&buffer);
    hooks_lib.hashInput(hook, &hashing.writer) catch unreachable;
    hashing.writer.flush() catch unreachable;
    return hashing.hasher.finalResult();
}

/// The state of `hook` from `store`: disabled for this folder, new when it has no approval
/// (or is a project hook in an untrusted folder), changed when its hash differs from the
/// approval, and trusted otherwise.
pub fn state(
    store: *const folder_trust.Store,
    workspace_root: []const u8,
    path: []const u8,
    source: hooks_lib.Source,
    hook: hooks_lib.Hook,
) State {
    if (store.isDisabled(workspace_root, hook.id)) return .disabled;
    if (source == .project and !store.isFolderTrusted(workspace_root)) return .new;
    const approved = store.hookApprovalOf(path, hook.id) orelse return .new;
    const now = folder_trust.hex(hookHash(hook));
    return if (std.mem.eql(u8, approved[0..], now[0..])) .trusted else .changed;
}

/// One hook file read by the caller, for the gone-hook check.
pub const File = struct { path: []const u8, hooks: []const hooks_lib.Hook };

/// An approved hook that is no longer in its file. Both slices borrow from the store.
pub const Gone = struct { path: []const u8, id: []const u8 };

/// Approved hooks of the `files` read now whose id is gone from their file. The caller owns
/// the returned slice and frees it with `alloc`; the slices inside borrow from `store`.
pub fn goneHooks(alloc: Allocator, store: *const folder_trust.Store, files: []const File) Allocator.Error![]Gone {
    var list: std.ArrayList(Gone) = .empty;
    errdefer list.deinit(alloc);
    for (store.hooks.items) |approval| {
        for (files) |file| {
            if (!std.mem.eql(u8, file.path, approval.path)) continue;
            for (file.hooks) |hook| {
                if (std.mem.eql(u8, hook.id, approval.id)) break;
            } else {
                try list.append(alloc, .{ .path = approval.path, .id = approval.id });
            }
            break;
        }
    }
    return list.toOwnedSlice(alloc);
}

/// One hook the person saw in a trust step: its hook file, its id, its file's source, and the
/// hash shown.
pub const ReviewedHook = struct {
    path: []const u8,
    id: []const u8,
    source: hooks_lib.Source,
    sha256: folder_trust.Hash,
};

/// What the `.mcp.json` part of the trust step did. A failure owns its cleanup; free it with
/// `deinit`.
pub const McpResult = union(enum) {
    none,
    changed: bool,
    failed: config_runtime.CommitFailure,

    pub fn deinit(self: *McpResult, alloc: Allocator) void {
        switch (self.*) {
            .failed => |*failure| failure.deinit(alloc),
            else => {},
        }
        self.* = undefined;
    }
};

/// What a trust or untrust step changed. The caller frees it with `deinit`.
pub const Change = struct {
    changed: bool,
    mcp: McpResult = .none,

    pub fn deinit(self: *Change, alloc: Allocator) void {
        self.mcp.deinit(alloc);
        self.* = undefined;
    }
};

/// The failures of a trust-file change.
pub const Error = folder_trust.ApplyError || error{ FolderRefused, ProjectHookNeedsFolderTrust, TrustListFull };

/// Whether `approve` leaves the folder and its `.mcp.json` alone, or trusts them because the person
/// reviewed the folder.
pub const FolderTrust = enum { leave, trust };

/// Approves exactly the hooks in `listed` with the hashes the person saw. A listed hook whose
/// file no longer has it with that hash refuses the whole step before any change. With `.trust`,
/// `workspace_root` is trusted and a `.mcp.json` in it is trusted as `/trust` does; with `.leave`,
/// a project hook in `listed` is a caller error and the folder and `.mcp.json` are untouched. A
/// damaged trust file is kept under a sibling name and a new one is written, as `fx hook trust`
/// does. The change is one load and one save under the trust file's lock.
pub fn approve(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
    listed: []const ReviewedHook,
    folder: FolderTrust,
) Error!Change {
    if (folder == .leave) {
        for (listed) |reviewed| {
            if (reviewed.source == .project) return error.ProjectHookNeedsFolderTrust;
        }
    } else if (try folder_trust.resolvedFolderRefusal(alloc, workspace_root) != null) {
        return error.FolderRefused;
    }
    const trust_file = try folder_trust.path(alloc, home);
    defer alloc.free(trust_file);
    const changed = try approveUnderLock(alloc, trust_file, workspace_root, listed, folder);
    var result: Change = .{ .changed = changed };
    if (folder == .trust and projectMcpExists(alloc, workspace_root)) {
        result.mcp = mutateProjectMcp(alloc, workspace_root, .approve_all);
    }
    return result;
}

fn approveUnderLock(
    alloc: Allocator,
    trust_file: []const u8,
    workspace_root: []const u8,
    listed: []const ReviewedHook,
    folder: FolderTrust,
) Error!bool {
    const lock = try lockTrustFile(alloc, trust_file);
    defer lock.release();
    try verifyListedHooks(alloc, listed);

    var recovered = false;
    var store = folder_trust.load(alloc, trust_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            const backup = folder_trust.keepDamaged(alloc, trust_file) catch |keep_err| switch (keep_err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DamagedPathMissing, error.DamagedPathNotKept => return error.TrustFileNotSaved,
            };
            alloc.free(backup);
            recovered = true;
            break :blk folder_trust.Store{};
        },
    };
    defer store.deinit(alloc);

    var changed = recovered;
    if (folder == .trust and try store.trustFolder(alloc, workspace_root)) changed = true;
    for (listed) |reviewed| {
        if (try store.approveHook(alloc, reviewed.path, reviewed.id, reviewed.sha256)) changed = true;
    }
    if (changed) try saveTrust(alloc, trust_file, &store);
    return changed;
}

fn verifyListedHooks(alloc: Allocator, listed: []const ReviewedHook) Error!void {
    if (listed.len == 0) return;
    const Entry = struct { path: []const u8, result: FileResult };
    var files: std.ArrayList(Entry) = .empty;
    defer {
        for (files.items) |entry| freeFileResult(alloc, entry.result);
        files.deinit(alloc);
    }
    for (listed) |reviewed| {
        var index: ?usize = null;
        for (files.items, 0..) |entry, position| {
            if (std.mem.eql(u8, entry.path, reviewed.path)) {
                index = position;
                break;
            }
        }
        if (index == null) {
            const result = try readHookVersions(alloc, reviewed.path);
            files.append(alloc, .{ .path = reviewed.path, .result = result }) catch |err| {
                freeFileResult(alloc, result);
                return err;
            };
            index = files.items.len - 1;
        }
        const found = switch (files.items[index.?].result) {
            .versions => |versions| findVersion(versions, reviewed.id),
            .missing, .unreadable => null,
        } orelse return error.HooksChanged;
        if (!std.mem.eql(u8, &found, &reviewed.sha256)) return error.HooksChanged;
    }
}

/// Forgets the folder `workspace_root` and the approvals of its project hook file. The
/// person's own hooks keep their approvals. A `.mcp.json` in the folder is taken back as
/// `fx hook untrust` does. The change is one load and one save under the trust file's lock.
pub fn forget(alloc: Allocator, home: []const u8, workspace_root: []const u8) Error!Change {
    const changed = folder_trust.untrust(alloc, home, workspace_root, &.{project_file_relative}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TrustRefused => return error.TrustRefused,
        error.TrustFileBusy => return error.TrustFileBusy,
        error.HooksChanged => return error.HooksChanged,
        error.TrustFileNotSaved => return error.TrustFileNotSaved,
    };
    var result: Change = .{ .changed = changed };
    if (projectMcpExists(alloc, workspace_root)) {
        result.mcp = mutateProjectMcp(alloc, workspace_root, .revoke_all);
    }
    return result;
}

/// Forgets only the approval of hook `id` in `path`. It leaves the folder trust, other hooks,
/// and `.mcp.json` alone. Returns whether the trust file changed.
pub fn forgetHook(alloc: Allocator, home: []const u8, path: []const u8, id: []const u8) Error!bool {
    const trust_file = try folder_trust.path(alloc, home);
    defer alloc.free(trust_file);
    const lock = try lockTrustFile(alloc, trust_file);
    defer lock.release();
    var store = try loadForChange(alloc, trust_file);
    defer store.deinit(alloc);
    if (!store.forgetHook(alloc, path, id)) return false;
    try saveTrust(alloc, trust_file, &store);
    return true;
}

/// Disables hook `id` in `workspace_root`. Returns whether the trust file changed.
pub fn disable(alloc: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8) Error!bool {
    return setDisabled(alloc, home, workspace_root, id, true);
}

/// Enables hook `id` in `workspace_root`. Returns whether the trust file changed.
pub fn enable(alloc: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8) Error!bool {
    return setDisabled(alloc, home, workspace_root, id, false);
}

fn setDisabled(alloc: Allocator, home: []const u8, workspace_root: []const u8, id: []const u8, disabled: bool) Error!bool {
    const trust_file = try folder_trust.path(alloc, home);
    defer alloc.free(trust_file);
    const lock = try lockTrustFile(alloc, trust_file);
    defer lock.release();
    var store = try loadForChange(alloc, trust_file);
    defer store.deinit(alloc);
    if (store.isDisabled(workspace_root, id) == disabled) return false;
    try store.setDisabled(alloc, workspace_root, id, disabled);
    try saveTrust(alloc, trust_file, &store);
    return true;
}

fn lockTrustFile(alloc: Allocator, trust_file: []const u8) Error!folder_trust.WriteLock {
    return folder_trust.lockWriters(alloc, trust_file, folder_trust.trust_lock_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustFileBusy => error.TrustFileBusy,
        else => error.TrustFileNotSaved,
    };
}

fn loadForChange(alloc: Allocator, trust_file: []const u8) Error!folder_trust.Store {
    return folder_trust.load(alloc, trust_file) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TrustRefused,
    };
}

fn saveTrust(alloc: Allocator, trust_file: []const u8, store: *const folder_trust.Store) Error!void {
    folder_trust.save(alloc, trust_file, store) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TrustFileNotSaved,
    };
}

fn projectMcpExists(alloc: Allocator, workspace_root: []const u8) bool {
    const file_path = std.Io.Dir.path.join(alloc, &.{ workspace_root, ".mcp.json" }) catch return false;
    defer alloc.free(file_path);
    input_loop_guard.noteBlockingWork(.file_read);
    const stat = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch return false;
    return stat.kind == .file;
}

fn mutateProjectMcp(alloc: Allocator, workspace_root: []const u8, action: anytype) McpResult {
    var attempt = config_runtime.attemptProjectMcpMutation(alloc, workspace_root, action);
    switch (attempt) {
        .outcome => |*outcome| {
            const changed = switch (outcome.*) {
                .unchanged => false,
                .committed => true,
            };
            attempt.deinit(alloc);
            return .{ .changed = changed };
        },
        .failure => |*failure| return .{ .failed = failure.* },
    }
}

const Stamp = union(enum) {
    missing,
    present: struct { size: u64, mtime: i96, ctime: i96, inode: u64 },
    unreadable,
};

fn stampOf(stat: std.Io.File.Stat) Stamp {
    return .{ .present = .{
        .size = stat.size,
        .mtime = stat.mtime.nanoseconds,
        .ctime = stat.ctime.nanoseconds,
        .inode = @intCast(stat.inode),
    } };
}

fn statStamp(path: []const u8) Stamp {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unreadable,
    };
    if (stat.kind != .file) return .unreadable;
    return stampOf(stat);
}

fn stampEqual(left: Stamp, right: Stamp) bool {
    return switch (left) {
        .missing => right == .missing,
        .unreadable => right == .unreadable,
        .present => |a| switch (right) {
            .present => |b| a.size == b.size and a.mtime == b.mtime and a.ctime == b.ctime and a.inode == b.inode,
            else => false,
        },
    };
}

fn Stamped(comptime T: type) type {
    return struct { value: T, stamp: Stamp };
}

fn readStable(
    comptime T: type,
    alloc: Allocator,
    path: []const u8,
    first: Stamp,
    comptime read: fn (Allocator, []const u8) Allocator.Error!T,
    comptime discard: fn (Allocator, T) void,
) Allocator.Error!?Stamped(T) {
    var attempt: usize = 0;
    while (attempt < restat_attempts) : (attempt += 1) {
        const before = if (attempt == 0) first else statStamp(path);
        const value = try read(alloc, path);
        const after = statStamp(path);
        if (stampEqual(before, after)) return .{ .value = value, .stamp = after };
        discard(alloc, value);
    }
    return null;
}

fn discardLoad(alloc: Allocator, value: Load) void {
    var owned = value;
    owned.deinit(alloc);
}

const ReadBytes = union(enum) { bytes: []u8, missing, refused };

fn readHookFile(alloc: Allocator, path: []const u8) Allocator.Error!ReadBytes {
    input_loop_guard.noteBlockingWork(.file_read);
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .refused,
    };
    if (stat.kind != .file or stat.size > @as(u64, max_hook_file_bytes)) return .refused;
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .refused,
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, max_hook_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .refused,
    };
    if (bytes.len > max_hook_file_bytes) {
        alloc.free(bytes);
        return .refused;
    }
    return .{ .bytes = bytes };
}

const HookVersion = struct { id: []u8, hash: folder_trust.Hash };
const FileResult = union(enum) { versions: []HookVersion, missing, unreadable };

fn freeFileResult(alloc: Allocator, result: FileResult) void {
    switch (result) {
        .versions => |versions| {
            for (versions) |version| alloc.free(version.id);
            alloc.free(versions);
        },
        .missing, .unreadable => {},
    }
}

fn readHookVersions(alloc: Allocator, path: []const u8) Allocator.Error!FileResult {
    const read = try readHookFile(alloc, path);
    const bytes = switch (read) {
        .bytes => |value| value,
        .missing => return .missing,
        .refused => return .unreadable,
    };
    defer alloc.free(bytes);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try hooks_lib.parseFile(arena, bytes);
    const loaded = switch (parsed) {
        .hooks => |value| value,
        .old_format, .refused => return .unreadable,
    };
    var versions: std.ArrayList(HookVersion) = .empty;
    errdefer {
        for (versions.items) |version| alloc.free(version.id);
        versions.deinit(alloc);
    }
    for (loaded.hooks) |hook| {
        const id_copy = try alloc.dupe(u8, hook.id);
        errdefer alloc.free(id_copy);
        try versions.append(alloc, .{ .id = id_copy, .hash = hookHash(hook) });
    }
    return .{ .versions = try versions.toOwnedSlice(alloc) };
}

fn findVersion(versions: []const HookVersion, id: []const u8) ?folder_trust.Hash {
    for (versions) |version| {
        if (std.mem.eql(u8, version.id, id)) return version.hash;
    }
    return null;
}

const Lookup = union(enum) { present: folder_trust.Hash, missing, unreadable };

fn lookupVersion(result: FileResult, id: []const u8) Lookup {
    return switch (result) {
        .missing => .missing,
        .unreadable => .unreadable,
        .versions => |versions| if (findVersion(versions, id)) |hash| .{ .present = hash } else .missing,
    };
}

/// The trust store and hook-file reads a gate keeps between checks. `newest` and `stateNow`
/// read a file again only when its identity (inode, size, mtime, ctime) changed; our own
/// atomic saves change the inode. An in-place edit with the same inode, size, and time tick
/// is not seen: `stateNow` then uses the version it already read. A `Gate` is not for use by
/// two threads at once.
pub const View = union(enum) {
    ok: *const folder_trust.Store,
    failed: Failure,
};

pub const Gate = struct {
    alloc: Allocator,
    trust_file: []u8,
    trust_stamp: ?Stamp = null,
    trust_store: ?folder_trust.Store = null,
    trust_failure: ?Failure = null,
    files: std.ArrayList(FileEntry) = .empty,

    pub fn init(alloc: Allocator, home: []const u8) Allocator.Error!Gate {
        return .{ .alloc = alloc, .trust_file = try folder_trust.path(alloc, home) };
    }

    pub fn deinit(self: *Gate) void {
        if (self.trust_store) |*store| store.deinit(self.alloc);
        for (self.files.items) |*entry| entry.deinit(self.alloc);
        self.files.deinit(self.alloc);
        self.alloc.free(self.trust_file);
        self.* = undefined;
    }

    /// The newest trust file. Reloads it only when its identity changed.
    pub fn newest(self: *Gate) Allocator.Error!View {
        try self.refreshTrust();
        if (self.trust_store) |*store| return .{ .ok = store };
        return .{ .failed = self.trust_failure orelse .unreadable };
    }

    /// The state of the exact `hook` the caller will start, directly before its start. It
    /// reads the trust file and the hook file again only when their identity changed. A hook
    /// whose file changed after the caller loaded it is `.changed`; one gone from its file,
    /// in an untrusted folder, or never approved is `.new`; a damaged trust file gives `.new`
    /// so the hook does not run.
    pub fn stateNow(
        self: *Gate,
        workspace_root: []const u8,
        path: []const u8,
        source: hooks_lib.Source,
        hook: hooks_lib.Hook,
    ) Allocator.Error!State {
        input_loop_guard.noteBlockingWork(.file_read);
        const store = switch (try self.newest()) {
            .failed => return .new,
            .ok => |value| value,
        };
        if (store.isDisabled(workspace_root, hook.id)) return .disabled;
        if (source == .project and !store.isFolderTrusted(workspace_root)) return .new;
        const approved = store.hookApprovalOf(path, hook.id) orelse return .new;
        const current = switch (try self.hookVersionNow(path, hook.id)) {
            .present => |hash| hash,
            .missing => return .new,
            .unreadable => return .changed,
        };
        const current_text = folder_trust.hex(current);
        if (!std.mem.eql(u8, approved[0..], current_text[0..])) return .changed;
        const snapshot = hookHash(hook);
        if (!std.mem.eql(u8, &current, &snapshot)) return .changed;
        return .trusted;
    }

    fn refreshTrust(self: *Gate) Allocator.Error!void {
        input_loop_guard.noteBlockingWork(.file_read);
        const first = statStamp(self.trust_file);
        if (self.trust_stamp) |cached| if (stampEqual(cached, first)) return;
        const stable = try readStable(Load, self.alloc, self.trust_file, first, loadFile, discardLoad) orelse {
            if (self.trust_store) |*store| {
                store.deinit(self.alloc);
                self.trust_store = null;
            }
            self.trust_failure = .unreadable;
            self.trust_stamp = statStamp(self.trust_file);
            return;
        };
        if (self.trust_store) |*store| {
            store.deinit(self.alloc);
            self.trust_store = null;
        }
        self.trust_failure = null;
        self.trust_stamp = stable.stamp;
        switch (stable.value) {
            .store => |value| self.trust_store = value,
            .failed => |failure| self.trust_failure = failure,
        }
    }

    fn hookVersionNow(self: *Gate, path: []const u8, id: []const u8) Allocator.Error!Lookup {
        input_loop_guard.noteBlockingWork(.file_read);
        const first = statStamp(path);
        var existing: ?usize = null;
        for (self.files.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.path, path)) {
                existing = index;
                break;
            }
        }
        if (existing) |index| {
            if (stampEqual(self.files.items[index].stamp, first)) return lookupVersion(self.files.items[index].result, id);
        }
        const stable = try readStable(FileResult, self.alloc, path, first, readHookVersions, freeFileResult) orelse return .unreadable;
        const path_copy = self.alloc.dupe(u8, path) catch |err| {
            freeFileResult(self.alloc, stable.value);
            return err;
        };
        if (existing) |index| {
            self.files.items[index].deinit(self.alloc);
            self.files.items[index] = .{ .path = path_copy, .stamp = stable.stamp, .result = stable.value };
        } else {
            self.files.append(self.alloc, .{ .path = path_copy, .stamp = stable.stamp, .result = stable.value }) catch |err| {
                self.alloc.free(path_copy);
                freeFileResult(self.alloc, stable.value);
                return err;
            };
        }
        return lookupVersion(stable.value, id);
    }
};

const FileEntry = struct {
    path: []u8,
    stamp: Stamp,
    result: FileResult,

    fn deinit(self: *FileEntry, alloc: Allocator) void {
        alloc.free(self.path);
        freeFileResult(alloc, self.result);
        self.* = undefined;
    }
};

const shell_tool_names = [_][]const u8{"shell"};

fn testHook(command: []const u8) hooks_lib.Hook {
    return .{ .event = .pre_tool_use, .id = "guard", .tool = &shell_tool_names, .command = command };
}

fn hookWithId(id: []const u8, command: []const u8) hooks_lib.Hook {
    var hook = testHook(command);
    hook.id = id;
    return hook;
}

fn testReview(path: []const u8, source: hooks_lib.Source, hook: hooks_lib.Hook) ReviewedHook {
    return .{ .path = path, .id = hook.id, .source = source, .sha256 = hookHash(hook) };
}

fn writeTestFile(alloc: Allocator, path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn readTestFile(alloc: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, alloc, .limited(1 << 20));
}

fn hookFileText(alloc: Allocator, command: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}",
        .{command},
    );
}

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    workspace: []u8,
    own_file: []u8,
    project_file: []u8,
    trust_file: []u8,

    fn init(alloc: Allocator) !TestFixture {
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
        errdefer alloc.free(workspace);
        const own_file = try ownFilePath(alloc, home);
        errdefer alloc.free(own_file);
        const project_file = try projectFilePath(alloc, workspace);
        errdefer alloc.free(project_file);
        const trust_file = try folder_trust.path(alloc, home);
        errdefer alloc.free(trust_file);
        return .{
            .tmp = tmp,
            .root = root,
            .home = home,
            .workspace = workspace,
            .own_file = own_file,
            .project_file = project_file,
            .trust_file = trust_file,
        };
    }

    fn deinit(self: *TestFixture, alloc: Allocator) void {
        alloc.free(self.trust_file);
        alloc.free(self.project_file);
        alloc.free(self.own_file);
        alloc.free(self.workspace);
        alloc.free(self.home);
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn writeHook(self: *TestFixture, alloc: Allocator, path: []const u8, command: []const u8) !void {
        _ = self;
        const text = try hookFileText(alloc, command);
        defer alloc.free(text);
        try writeTestFile(alloc, path, text);
    }
};

fn testLoad(alloc: Allocator, home: []const u8) !folder_trust.Store {
    var loaded = try load(alloc, home);
    switch (loaded) {
        .store => |store| {
            loaded = .{ .failed = .invalid };
            return store;
        },
        .failed => return error.TestUnexpectedResult,
    }
}

test "L18: two different hooks never have the same real SHA-256 approval hash" {
    const base = testHook("cmd");
    const original = hookHash(base);
    {
        var changed = base;
        changed.event = .stop;
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        var changed = base;
        changed.id = "other";
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        var changed = base;
        changed.tool = null;
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        var changed = base;
        changed.command = "cmd2";
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        const args = [_][]const u8{"x"};
        var changed = base;
        changed.args = &args;
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        var changed = base;
        changed.timeout = 61;
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        var changed = base;
        changed.if_broken = .@"continue";
        try std.testing.expect(!std.mem.eql(u8, &original, &hookHash(changed)));
    }
    {
        const args_command = [_][]const u8{"c"};
        const args_two = [_][]const u8{ "b", "c" };
        const left = hooks_lib.Hook{ .event = .stop, .id = "x", .command = "ab", .args = &args_command };
        const right = hooks_lib.Hook{ .event = .stop, .id = "x", .command = "a", .args = &args_two };
        try std.testing.expect(!std.mem.eql(u8, &hookHash(left), &hookHash(right)));
    }
}

test "L19: the order of the keys and the spaces in a hook file do not change the approval hash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first_text =
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"cmd\",\"args\":[\"a\",\"b\"],\"timeout\":10,\"if_broken\":\"continue\"}]}}";
    const second_text =
        "{ \"hooks\" : { \"PreToolUse\" : [ { \"if_broken\" : \"continue\", \"timeout\" : 10, \"args\" : [ \"a\" , \"b\" ], \"command\" : \"cmd\", \"tool\" : \"shell\", \"id\" : \"guard\" } ] } }";
    const first = switch (try hooks_lib.parseFile(arena, first_text)) {
        .hooks => |loaded| loaded.hooks[0],
        else => return error.TestUnexpectedResult,
    };
    const second = switch (try hooks_lib.parseFile(arena, second_text)) {
        .hooks => |loaded| loaded.hooks[0],
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings(&folder_trust.hex(hookHash(first)), &folder_trust.hex(hookHash(second)));
}

test "D01 and D02: a project hook waits as new until trusted, and runs after approval" {
    const alloc = std.testing.allocator;
    const workspace = "/work/app";
    const path = "/work/app/.fx/hooks.json";
    const hook = testHook("cmd-1");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    try std.testing.expectEqual(State.new, state(&store, workspace, path, .project, hook));
    _ = try store.trustFolder(alloc, workspace);
    try std.testing.expectEqual(State.new, state(&store, workspace, path, .project, hook));
    _ = try store.approveHook(alloc, path, hook.id, hookHash(hook));
    try std.testing.expectEqual(State.trusted, state(&store, workspace, path, .project, hook));

    var approved_store = folder_trust.Store{};
    defer approved_store.deinit(alloc);
    _ = try approved_store.approveHook(alloc, path, hook.id, hookHash(hook));
    try std.testing.expectEqual(State.new, state(&approved_store, workspace, path, .project, hook));
}

test "a project hook with an approval still waits when its folder is not trusted" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    const hook = testHook("cmd-1");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.approveHook(alloc, fixture.project_file, hook.id, hookHash(hook));
    try folder_trust.save(alloc, fixture.trust_file, &store);
    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    try std.testing.expectEqual(State.new, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));
}

test "D03, D04, and D05: a changed hook key is changed, and a NUL move changes the hash" {
    const alloc = std.testing.allocator;
    const workspace = "/work/app";
    const path = "/work/app/.fx/hooks.json";
    const hook = testHook("cmd-1");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, workspace);
    _ = try store.approveHook(alloc, path, hook.id, hookHash(hook));

    var changed = hook;
    changed.command = "cmd-2";
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    changed = hook;
    changed.event = .stop;
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    changed = hook;
    changed.tool = null;
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    const other_args = [_][]const u8{"arg"};
    changed = hook;
    changed.args = &other_args;
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    changed = hook;
    changed.timeout = 10;
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    changed = hook;
    changed.if_broken = .@"continue";
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));

    const left = hooks_lib.Hook{ .event = .pre_tool_use, .id = "guard", .command = "a\x00b" };
    const right = hooks_lib.Hook{ .event = .pre_tool_use, .id = "guard", .command = "a", .args = &.{"b"} };
    try std.testing.expect(!std.mem.eql(u8, &hookHash(left), &hookHash(right)));
    changed = hook;
    changed.command = "cmd-1\x00";
    try std.testing.expectEqual(State.changed, state(&store, workspace, path, .project, changed));
    try std.testing.expectEqual(State.trusted, state(&store, workspace, path, .project, hook));
}

test "D08: a changed script that leaves the hook values alone stays trusted" {
    const alloc = std.testing.allocator;
    const workspace = "/work/app";
    const path = "/work/app/.fx/hooks.json";
    const hook = testHook("./guard.sh");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, workspace);
    _ = try store.approveHook(alloc, path, hook.id, hookHash(hook));
    try std.testing.expectEqual(State.trusted, state(&store, workspace, path, .project, hook));
}

test "D15: a hand-written hook in the person's own file is new until approved, and approval holds in every folder" {
    const alloc = std.testing.allocator;
    const path = "/home/p/.fx/hooks.json";
    const hook = testHook("cmd-1");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    try std.testing.expectEqual(State.new, state(&store, "/work/one", path, .own, hook));
    _ = try store.approveHook(alloc, path, hook.id, hookHash(hook));
    try std.testing.expectEqual(State.trusted, state(&store, "/work/one", path, .own, hook));
    try std.testing.expectEqual(State.trusted, state(&store, "/work/two", path, .own, hook));
}

test "D07: an approved hook gone from its file is listed, and one in another folder is ignored" {
    const alloc = std.testing.allocator;
    const own_path = "/home/p/.fx/hooks.json";
    const other_path = "/work/other/.fx/hooks.json";
    const stay = hookWithId("stay", "cmd");
    const gone = hookWithId("gone", "cmd");
    const other = hookWithId("other", "cmd");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.approveHook(alloc, own_path, stay.id, hookHash(stay));
    _ = try store.approveHook(alloc, own_path, gone.id, hookHash(gone));
    _ = try store.approveHook(alloc, other_path, other.id, hookHash(other));

    const present = [_]hooks_lib.Hook{stay};
    const files = [_]File{.{ .path = own_path, .hooks = &present }};
    const missing = try goneHooks(alloc, &store, &files);
    defer alloc.free(missing);
    try std.testing.expectEqual(@as(usize, 1), missing.len);
    try std.testing.expectEqualStrings(own_path, missing[0].path);
    try std.testing.expectEqualStrings("gone", missing[0].id);

    const both = [_]hooks_lib.Hook{ stay, gone };
    const files_both = [_]File{.{ .path = own_path, .hooks = &both }};
    const none = try goneHooks(alloc, &store, &files_both);
    defer alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "approve trusts a project folder and forget keeps the person's own approval" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.own_file, "cmd-own");
    try fixture.writeHook(alloc, fixture.project_file, "cmd-project");
    const own_hook = testHook("cmd-own");
    const project_hook = testHook("cmd-project");
    const listed = [_]ReviewedHook{
        testReview(fixture.own_file, .own, own_hook),
        testReview(fixture.project_file, .project, project_hook),
    };
    var approved = try approve(alloc, fixture.home, fixture.workspace, &listed, .trust);
    defer approved.deinit(alloc);
    try std.testing.expect(approved.changed);

    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expect(store.isFolderTrusted(fixture.workspace));
    try std.testing.expect(store.hookApprovalOf(fixture.project_file, "guard") != null);
    try std.testing.expect(store.hookApprovalOf(fixture.own_file, "guard") != null);
    try std.testing.expectEqual(State.trusted, state(&store, fixture.workspace, fixture.project_file, .project, project_hook));
    try std.testing.expectEqual(State.trusted, state(&store, fixture.workspace, fixture.own_file, .own, own_hook));

    var forgotten = try forget(alloc, fixture.home, fixture.workspace);
    defer forgotten.deinit(alloc);
    try std.testing.expect(forgotten.changed);
    var after_store = try testLoad(alloc, fixture.home);
    defer after_store.deinit(alloc);
    try std.testing.expect(!after_store.isFolderTrusted(fixture.workspace));
    try std.testing.expect(after_store.hookApprovalOf(fixture.project_file, "guard") == null);
    try std.testing.expect(after_store.hookApprovalOf(fixture.own_file, "guard") != null);
    try std.testing.expectEqual(State.new, state(&after_store, fixture.workspace, fixture.project_file, .project, project_hook));
    try std.testing.expectEqual(State.trusted, state(&after_store, fixture.workspace, fixture.own_file, .own, own_hook));
}

test "approve of only the person's own hook does not trust the folder" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.own_file, "cmd-own");
    const hook = testHook("cmd-own");
    const listed = [_]ReviewedHook{testReview(fixture.own_file, .own, hook)};
    var result = try approve(alloc, fixture.home, fixture.workspace, &listed, .leave);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);
    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expect(!store.isFolderTrusted(fixture.workspace));
    try std.testing.expectEqual(State.trusted, state(&store, fixture.workspace, fixture.own_file, .own, hook));
}

test "approve refuses the whole step when a hook changed since the review" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.approve(alloc, .{ .path = fixture.own_file }, hookHash(testHook("old")));
    try folder_trust.save(alloc, fixture.trust_file, &store);
    const before = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(before);

    const listed = [_]ReviewedHook{testReview(fixture.project_file, .project, testHook("cmd-1"))};
    try fixture.writeHook(alloc, fixture.project_file, "cmd-2");
    try std.testing.expectError(error.HooksChanged, approve(alloc, fixture.home, fixture.workspace, &listed, .trust));
    const after = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

fn existsFile(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

test "approve keeps old trust file fields and keys it does not know" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    const old_text = "{\"version\":1,\"trusted\":[{\"digest\":\"abababababababababababababababababababababababababababababababab\",\"label\":\"old\"}],\"folders\":[\"/old\"],\"approved\":[],\"disabled\":[],\"future\":{\"hooks\":[1,true]}}";
    try writeTestFile(alloc, fixture.trust_file, old_text);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    const hook = testHook("cmd-1");
    const listed = [_]ReviewedHook{testReview(fixture.project_file, .project, hook)};
    var result = try approve(alloc, fixture.home, fixture.workspace, &listed, .trust);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);

    const saved = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "\"label\":\"old\"") != null);
    try std.testing.expect(std.mem.find(u8, saved, "\"/old\"") != null);
    try std.testing.expect(std.mem.find(u8, saved, "\"future\":{\"hooks\":[1,true]}") != null);
    var parsed = try folder_trust.parse(alloc, saved);
    defer parsed.deinit(alloc);
    try std.testing.expect(parsed.isFolderTrusted(fixture.workspace));
    try std.testing.expectEqualStrings(&folder_trust.hex(hookHash(hook)), &parsed.hookApprovalOf(fixture.project_file, "guard").?);
}

test "a trust file from an older fx without the hooks list makes every hook new" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    const folders_text = try std.fmt.allocPrint(alloc, "{{\"version\":1,\"folders\":[\"{s}\"]}}", .{fixture.workspace});
    defer alloc.free(folders_text);
    try writeTestFile(alloc, fixture.trust_file, folders_text);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    const hook = testHook("cmd-1");
    try std.testing.expectEqual(State.new, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));
}

test "D06 and approve-now: stateNow catches an edit after load and the stale snapshot" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    const first_hook = testHook("cmd-1");
    const first_listed = [_]ReviewedHook{testReview(fixture.project_file, .project, first_hook)};
    var first = try approve(alloc, fixture.home, fixture.workspace, &first_listed, .trust);
    defer first.deinit(alloc);
    try std.testing.expect(first.changed);

    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    try std.testing.expectEqual(State.trusted, try gate.stateNow(fixture.workspace, fixture.project_file, .project, first_hook));

    try fixture.writeHook(alloc, fixture.project_file, "cmd-2");
    try std.testing.expectEqual(State.changed, try gate.stateNow(fixture.workspace, fixture.project_file, .project, first_hook));

    const second_hook = testHook("cmd-2");
    const second_listed = [_]ReviewedHook{testReview(fixture.project_file, .project, second_hook)};
    var second = try approve(alloc, fixture.home, fixture.workspace, &second_listed, .trust);
    defer second.deinit(alloc);
    try std.testing.expect(second.changed);
    try std.testing.expectEqual(State.changed, try gate.stateNow(fixture.workspace, fixture.project_file, .project, first_hook));
    try std.testing.expectEqual(State.trusted, try gate.stateNow(fixture.workspace, fixture.project_file, .project, second_hook));
}

test "stateNow reads the newest trust file when disable, enable, or forget changes it" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    const hook = testHook("cmd-1");
    const listed = [_]ReviewedHook{testReview(fixture.project_file, .project, hook)};
    var approved = try approve(alloc, fixture.home, fixture.workspace, &listed, .trust);
    defer approved.deinit(alloc);
    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    try std.testing.expectEqual(State.trusted, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));

    try std.testing.expect(try disable(alloc, fixture.home, fixture.workspace, "guard"));
    try std.testing.expectEqual(State.disabled, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));
    try std.testing.expect(try enable(alloc, fixture.home, fixture.workspace, "guard"));
    try std.testing.expectEqual(State.trusted, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));

    var forgotten = try forget(alloc, fixture.home, fixture.workspace);
    defer forgotten.deinit(alloc);
    try std.testing.expect(forgotten.changed);
    try std.testing.expectEqual(State.new, try gate.stateNow(fixture.workspace, fixture.project_file, .project, hook));
}

const DamageKind = enum { invalid, folder, unsafe };

test "D09: a damaged trust file is a typed failure, and approve keeps it as a copy and trusts the hooks" {
    const alloc = std.testing.allocator;
    try expectRecovered(alloc, .invalid);
    try expectRecovered(alloc, .folder);
    try expectRecovered(alloc, .unsafe);
}

fn expectRecovered(alloc: Allocator, kind: DamageKind) !void {
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.own_file, "cmd-1");
    const damaged = "{not valid json\n";
    const marker_name = "damaged-marker.txt";
    const marker_text = "FOLDER-DAMAGED\n";
    switch (kind) {
        .invalid => try writeTestFile(alloc, fixture.trust_file, damaged),
        .unsafe => {
            try writeTestFile(alloc, fixture.trust_file, "{\"version\":1,\"hooks\":[]}\n");
            try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), fixture.trust_file, std.Io.File.Permissions.fromMode(0o666), .{});
        },
        .folder => {
            try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), fixture.trust_file);
            const marker = try std.Io.Dir.path.join(alloc, &.{ fixture.trust_file, marker_name });
            defer alloc.free(marker);
            try writeTestFile(alloc, marker, marker_text);
        },
    }

    var loaded = try load(alloc, fixture.home);
    defer loaded.deinit(alloc);
    const expected_failure: Failure = switch (kind) {
        .invalid => .invalid,
        .folder => .not_regular,
        .unsafe => .unsafe,
    };
    switch (loaded) {
        .failed => |failure| try std.testing.expectEqual(expected_failure, failure),
        .store => return error.TestUnexpectedResult,
    }
    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    try std.testing.expectEqual(State.new, try gate.stateNow(fixture.workspace, fixture.own_file, .own, testHook("cmd-1")));

    const listed = [_]ReviewedHook{testReview(fixture.own_file, .own, testHook("cmd-1"))};
    var result = try approve(alloc, fixture.home, fixture.workspace, &listed, .leave);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);

    const text = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(text);
    var parsed = try folder_trust.parse(alloc, text);
    defer parsed.deinit(alloc);
    try std.testing.expectEqualStrings(&folder_trust.hex(hookHash(testHook("cmd-1"))), &parsed.hookApprovalOf(fixture.own_file, "guard").?);
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), fixture.trust_file, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    const backup = try std.fmt.allocPrint(alloc, "{s}.damaged", .{fixture.trust_file});
    defer alloc.free(backup);
    switch (kind) {
        .invalid => {
            const kept = try readTestFile(alloc, backup);
            defer alloc.free(kept);
            try std.testing.expectEqualStrings(damaged, kept);
        },
        .unsafe => {
            const kept = try readTestFile(alloc, backup);
            defer alloc.free(kept);
            try std.testing.expectEqualStrings("{\"version\":1,\"hooks\":[]}\n", kept);
        },
        .folder => {
            const marker = try std.Io.Dir.path.join(alloc, &.{ backup, marker_name });
            defer alloc.free(marker);
            const kept = try readTestFile(alloc, marker);
            defer alloc.free(kept);
            try std.testing.expectEqualStrings(marker_text, kept);
        },
    }
}

test "D14: approve trusts a project hook, its folder, and its .mcp.json servers, and forget takes both back" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", fixture.home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer profile_paths.resetFxHomeForTest();

    const mcp_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".mcp.json" });
    defer alloc.free(mcp_file);
    try writeTestFile(alloc, mcp_file, "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}");
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    const hook = testHook("cmd-1");
    const listed = [_]ReviewedHook{testReview(fixture.project_file, .project, hook)};
    var approved = try approve(alloc, fixture.home, fixture.workspace, &listed, .trust);
    defer approved.deinit(alloc);
    try std.testing.expect(approved.changed);
    switch (approved.mcp) {
        .changed => |changed| try std.testing.expect(changed),
        else => return error.TestUnexpectedResult,
    }
    try expectEnableAllMcp(alloc, fixture.home, fixture.workspace, true);

    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expect(store.isFolderTrusted(fixture.workspace));

    var forgotten = try forget(alloc, fixture.home, fixture.workspace);
    defer forgotten.deinit(alloc);
    try std.testing.expect(forgotten.changed);
    switch (forgotten.mcp) {
        .changed => |changed| try std.testing.expect(changed),
        else => return error.TestUnexpectedResult,
    }
    try expectEnableAllMcp(alloc, fixture.home, fixture.workspace, false);
}

fn expectEnableAllMcp(alloc: Allocator, home: []const u8, workspace: []const u8, want: bool) !void {
    const settings_path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(settings_path);
    const text = try readTestFile(alloc, settings_path);
    defer alloc.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const workspaces = root.get("workspaces") orelse {
        try std.testing.expect(!want);
        return;
    };
    const workspace_value = workspaces.object.get(workspace) orelse {
        try std.testing.expect(!want);
        return;
    };
    const flag = workspace_value.object.get("enableAllProjectMcpServers");
    const enabled = if (flag) |value| switch (value) {
        .bool => |inner| inner,
        else => false,
    } else false;
    try std.testing.expectEqual(want, enabled);
}

test "approve refuses a special folder only with .trust, and leaves allow an own hook there" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.own_file, "cmd-1");
    const listed = [_]ReviewedHook{testReview(fixture.own_file, .own, testHook("cmd-1"))};
    try std.testing.expectError(error.FolderRefused, approve(alloc, fixture.home, "/", &.{}, .trust));
    try std.testing.expect(!existsFile(fixture.trust_file));
    var allowed = try approve(alloc, fixture.home, "/", &listed, .leave);
    defer allowed.deinit(alloc);
    try std.testing.expect(allowed.changed);
    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), store.folders.items.len);
    try std.testing.expect(store.hookApprovalOf(fixture.own_file, "guard") != null);
}

test "stateNow reports the trust read to input_loop_guard" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-1");
    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const before = input_loop_guard.reportCountForTest();
    var loaded = try load(alloc, fixture.home);
    loaded.deinit(alloc);
    try std.testing.expect(input_loop_guard.reportCountForTest() > before);
    var gate = try Gate.init(alloc, fixture.home);
    defer gate.deinit();
    const before_gate = input_loop_guard.reportCountForTest();
    _ = try gate.stateNow(fixture.workspace, fixture.project_file, .project, testHook("cmd-1"));
    try std.testing.expect(input_loop_guard.reportCountForTest() > before_gate);
}

test "two writers at once keep both changes for 100 rounds" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var go = std.atomic.Value(bool).init(false);
    var ready = std.atomic.Value(u32).init(0);
    var failed = std.atomic.Value(bool).init(false);
    var first = Writer{ .home = fixture.home, .workspace = fixture.workspace, .prefix = 'a', .go = &go, .ready = &ready, .failed = &failed };
    var second = Writer{ .home = fixture.home, .workspace = fixture.workspace, .prefix = 'b', .go = &go, .ready = &ready, .failed = &failed };
    const one = try std.Thread.spawn(.{}, Writer.run, .{&first});
    const two = try std.Thread.spawn(.{}, Writer.run, .{&second});
    while (ready.load(.acquire) < 2) std.atomic.spinLoopHint();
    go.store(true, .release);
    one.join();
    two.join();
    try std.testing.expect(!failed.load(.acquire));

    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 200), store.disabled.items.len);
    for ([_]u8{ 'a', 'b' }) |prefix| {
        for (0..100) |round| {
            var buffer: [32]u8 = undefined;
            const id = try std.fmt.bufPrint(&buffer, "{c}-{d}", .{ prefix, round });
            try std.testing.expect(store.isDisabled(fixture.workspace, id));
        }
    }
}

const Writer = struct {
    home: []const u8,
    workspace: []const u8,
    prefix: u8,
    go: *std.atomic.Value(bool),
    ready: *std.atomic.Value(u32),
    failed: *std.atomic.Value(bool),

    fn run(self: *Writer) void {
        _ = self.ready.fetchAdd(1, .release);
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        var buffer: [32]u8 = undefined;
        for (0..100) |round| {
            const id = std.fmt.bufPrint(&buffer, "{c}-{d}", .{ self.prefix, round }) catch {
                self.failed.store(true, .release);
                return;
            };
            // The lock is not fair, so on a slow machine one writer can use up its wait. It says so and changes nothing.
            while (true) {
                _ = disable(std.heap.page_allocator, self.home, self.workspace, id) catch |err| {
                    if (err == error.TrustFileBusy) continue;
                    self.failed.store(true, .release);
                    return;
                };
                break;
            }
        }
    }
};

fn folderListText(text: []const u8) []const u8 {
    const key = std.mem.find(u8, text, "\"folders\":") orelse return text;
    const start = key + "\"folders\":".len;
    const end = std.mem.find(u8, text[start..], "]") orelse return text;
    return text[start .. start + end + 1];
}

test "own hook leaves an untrusted .mcp.json and settings alone" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", fixture.home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer profile_paths.resetFxHomeForTest();

    const settings_path = try profile_paths.settingsPath(alloc, fixture.home);
    defer alloc.free(settings_path);
    try writeTestFile(alloc, settings_path, "{\"theme\":\"dark\"}\n");
    const mcp_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".mcp.json" });
    defer alloc.free(mcp_file);
    try writeTestFile(alloc, mcp_file, "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}");
    try fixture.writeHook(alloc, fixture.own_file, "cmd-own");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, "/other");
    try folder_trust.save(alloc, fixture.trust_file, &store);

    const before_settings = try readTestFile(alloc, settings_path);
    defer alloc.free(before_settings);
    const before_trust = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(before_trust);
    const listed = [_]ReviewedHook{testReview(fixture.own_file, .own, testHook("cmd-own"))};
    var result = try approve(alloc, fixture.home, fixture.workspace, &listed, .leave);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);
    switch (result.mcp) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
    const after_settings = try readTestFile(alloc, settings_path);
    defer alloc.free(after_settings);
    const after_trust = try readTestFile(alloc, fixture.trust_file);
    defer alloc.free(after_trust);
    try std.testing.expectEqualStrings(before_settings, after_settings);
    try std.testing.expectEqualStrings(folderListText(before_trust), folderListText(after_trust));
}

test "approve of an own hook in the home folder with .leave succeeds" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", fixture.home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer profile_paths.resetFxHomeForTest();
    try fixture.writeHook(alloc, fixture.own_file, "cmd-own");
    const listed = [_]ReviewedHook{testReview(fixture.own_file, .own, testHook("cmd-own"))};
    var result = try approve(alloc, fixture.home, fixture.home, &listed, .leave);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);
    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), store.folders.items.len);
    try std.testing.expect(store.hookApprovalOf(fixture.own_file, "guard") != null);
}

test "approve with .leave refuses a project hook" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.writeHook(alloc, fixture.project_file, "cmd-project");
    const listed = [_]ReviewedHook{testReview(fixture.project_file, .project, testHook("cmd-project"))};
    try std.testing.expectError(error.ProjectHookNeedsFolderTrust, approve(alloc, fixture.home, fixture.workspace, &listed, .leave));
    try std.testing.expect(!existsFile(fixture.trust_file));
}

test "approve with .trust and an empty list trusts a folder with only .mcp.json" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", fixture.home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer profile_paths.resetFxHomeForTest();
    const mcp_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".mcp.json" });
    defer alloc.free(mcp_file);
    try writeTestFile(alloc, mcp_file, "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}");
    var result = try approve(alloc, fixture.home, fixture.workspace, &.{}, .trust);
    defer result.deinit(alloc);
    try std.testing.expect(result.changed);
    switch (result.mcp) {
        .changed => |changed| try std.testing.expect(changed),
        else => return error.TestUnexpectedResult,
    }
    try expectEnableAllMcp(alloc, fixture.home, fixture.workspace, true);
    var store = try testLoad(alloc, fixture.home);
    defer store.deinit(alloc);
    try std.testing.expect(store.isFolderTrusted(fixture.workspace));
}

test "forgetHook removes one approval and leaves the folder, other hooks, .mcp.json, and settings alone" {
    const alloc = std.testing.allocator;
    var fixture = try TestFixture.init(alloc);
    defer fixture.deinit(alloc);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", fixture.home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer profile_paths.resetFxHomeForTest();
    const settings_path = try profile_paths.settingsPath(alloc, fixture.home);
    defer alloc.free(settings_path);
    try writeTestFile(alloc, settings_path, "{\"theme\":\"dark\"}\n");
    const before_settings = try readTestFile(alloc, settings_path);
    defer alloc.free(before_settings);
    const mcp_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".mcp.json" });
    defer alloc.free(mcp_file);
    try writeTestFile(alloc, mcp_file, "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}");
    const before_mcp = try readTestFile(alloc, mcp_file);
    defer alloc.free(before_mcp);

    const own_hook = testHook("cmd-own");
    const project_hook = testHook("cmd-project");
    var store = folder_trust.Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, fixture.workspace);
    _ = try store.approveHook(alloc, fixture.own_file, own_hook.id, hookHash(own_hook));
    _ = try store.approveHook(alloc, fixture.project_file, project_hook.id, hookHash(project_hook));
    try folder_trust.save(alloc, fixture.trust_file, &store);

    try std.testing.expect(try forgetHook(alloc, fixture.home, fixture.own_file, own_hook.id));
    try std.testing.expect(!try forgetHook(alloc, fixture.home, fixture.own_file, own_hook.id));
    var after = try testLoad(alloc, fixture.home);
    defer after.deinit(alloc);
    try std.testing.expect(after.isFolderTrusted(fixture.workspace));
    try std.testing.expect(after.hookApprovalOf(fixture.own_file, own_hook.id) == null);
    try std.testing.expect(after.hookApprovalOf(fixture.project_file, project_hook.id) != null);
    const after_settings = try readTestFile(alloc, settings_path);
    defer alloc.free(after_settings);
    try std.testing.expectEqualStrings(before_settings, after_settings);
    const after_mcp = try readTestFile(alloc, mcp_file);
    defer alloc.free(after_mcp);
    try std.testing.expectEqualStrings(before_mcp, after_mcp);

    const own_present = [_]hooks_lib.Hook{};
    const files = [_]File{.{ .path = fixture.own_file, .hooks = &own_present }};
    const gone = try goneHooks(alloc, &after, &files);
    defer alloc.free(gone);
    try std.testing.expectEqual(@as(usize, 0), gone.len);
}
