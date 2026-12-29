//! Folder trust: the trust file `~/.fx/hooks-trust.json`, its lock, the folders the person trusted, the
//! refusal rule that `/trust` and `.mcp.json` share, and the folder review that `/trust` uses. The old user
//! Hook trust keeps its approval rule on top.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const testing_tmpfs = @import("../shared/testing_tmpfs.zig");
const pathing = @import("../workspace/pathing.zig");
const FileIdentity = @import("../tooling/file_mutation_contract.zig").FileIdentity;

pub const trust_file_name = "hooks-trust.json";
const max_file_bytes = 1024 * 1024;
/// The most entries each list in the trust file may hold.
pub const max_entries = 4096;
/// How many random temp names `save` tries before it gives up.
const temp_attempts = 32;
/// The mode of the trust file, its temp file, its lock file, and the run log: only the owner
/// reads or writes them.
const private_file_mode = 0o600;
/// The mode bits that let the group or others write a file. A trust file that has any of them
/// is refused, because someone else could change what is trusted.
const group_or_other_write = 0o022;

/// How long `/trust` and `fx hook trust` wait for another fx process to release the trust file.
/// Past it, the step says the file is busy and changes nothing.
pub const trust_lock_wait_ms: u32 = 3000;

const Sha256 = std.crypto.hash.sha2.Sha256;
/// The SHA-256 of a hook file's hooks (`hooksSha256`).
pub const Hash = [Sha256.digest_length]u8;
/// A hash as hex text: two characters for each byte.
const hex_length = 2 * Sha256.digest_length;
const HashHex = [hex_length]u8;

/// `~/.fx/hooks-trust.json`, or under `$FX_HOME`. The caller owns the result.
pub fn path(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    return profile_paths.rootPath(alloc, home, &.{trust_file_name});
}

/// What one approval is for: a hook file, and, for the hooks that the profile file keeps for one workspace, that
/// workspace. Both strings are borrowed.
pub const Source = struct { path: []const u8, workspace: ?[]const u8 = null };

/// One approved hook source and the hash of its hooks when the person approved it. Owns its strings.
const Approval = struct { path: []u8, workspace: ?[]u8, hooks_sha256: HashHex };

/// One hook the person disabled for one workspace. Both strings are owned.
const Disabled = struct { workspace: []u8, id: []u8 };

/// One approved hook of the hooks trust list: its hook file, its id, and the SHA-256 of its values. Owns its
/// strings.
const HookApproval = struct { path: []u8, id: []u8, sha256: HashHex };

/// A key in the trust file that this version of fx does not know. Its parsed JSON text is kept so a save writes it
/// back unchanged, for a later version of fx that uses the key. Owns its strings.
pub const UnknownKey = struct { key: []u8, value_json: []u8 };

/// An entry an older fx wrote when it trusted one hook by a digest. fx no longer decides by it, and keeps it on save
/// so that the older fx still finds its own data (RULES H2). Owns its strings.
const LegacyEntry = struct { digest: HashHex, label: []u8, identity: ?[]u8, by_agent: bool };

/// Everything the trust file holds. Owns its memory; free it with deinit.
pub const Store = struct {
    /// Real paths of the folders the person trusted.
    folders: collections.List([]u8) = .empty,
    approved: collections.List(Approval) = .empty,
    /// One entry per workspace and hook id.
    disabled: collections.List(Disabled) = .empty,
    legacy: collections.List(LegacyEntry) = .empty,
    /// One entry per hook file and hook id.
    hooks: collections.List(HookApproval) = .empty,
    /// Top-level keys this version of fx does not know, kept on save.
    unknown_keys: collections.List(UnknownKey) = .empty,

    pub fn deinit(self: *Store, alloc: std.mem.Allocator) void {
        for (self.folders.items) |folder| alloc.free(folder);
        self.folders.deinit(alloc);
        for (self.approved.items) |approval| freeApproval(alloc, approval);
        self.approved.deinit(alloc);
        for (self.disabled.items) |item| {
            alloc.free(item.workspace);
            alloc.free(item.id);
        }
        self.disabled.deinit(alloc);
        for (self.legacy.items) |entry| {
            alloc.free(entry.label);
            if (entry.identity) |text| alloc.free(text);
        }
        self.legacy.deinit(alloc);
        for (self.hooks.items) |approval| freeHookApproval(alloc, approval);
        self.hooks.deinit(alloc);
        for (self.unknown_keys.items) |item| {
            alloc.free(item.key);
            alloc.free(item.value_json);
        }
        self.unknown_keys.deinit(alloc);
        self.* = undefined;
    }

    pub fn isFolderTrusted(self: *const Store, folder: []const u8) bool {
        for (self.folders.items) |item| {
            if (std.mem.eql(u8, item, folder)) return true;
        }
        return false;
    }

    /// Records that the person trusted `folder`. Returns whether the store changed.
    pub fn trustFolder(self: *Store, alloc: std.mem.Allocator, folder: []const u8) std.mem.Allocator.Error!bool {
        if (self.isFolderTrusted(folder)) return false;
        const copy = try alloc.dupe(u8, folder);
        errdefer alloc.free(copy);
        try self.folders.append(alloc, copy);
        return true;
    }

    /// Forgets `folder` and the approvals of `repo_files`, the folder's own hook files. Returns whether the store changed.
    pub fn untrustFolder(self: *Store, alloc: std.mem.Allocator, folder: []const u8, repo_files: []const []const u8) bool {
        var changed = false;
        var index: usize = 0;
        while (index < self.folders.items.len) {
            if (std.mem.eql(u8, self.folders.items[index], folder)) {
                alloc.free(self.folders.orderedRemove(index));
                changed = true;
            } else index += 1;
        }
        for (repo_files) |file_path| {
            if (self.approvalIndex(.{ .path = file_path })) |found| {
                freeApproval(alloc, self.approved.orderedRemove(found));
                changed = true;
            }
        }
        var hook_index: usize = 0;
        while (hook_index < self.hooks.items.len) {
            var from_repo = false;
            for (repo_files) |file_path| {
                if (std.mem.eql(u8, self.hooks.items[hook_index].path, file_path)) {
                    from_repo = true;
                    break;
                }
            }
            if (from_repo) {
                freeHookApproval(alloc, self.hooks.orderedRemove(hook_index));
                changed = true;
            } else hook_index += 1;
        }
        return changed;
    }

    /// The hash the person approved for `source`, or null when they never approved it.
    fn approvalOf(self: *const Store, source: Source) ?HashHex {
        const index = self.approvalIndex(source) orelse return null;
        return self.approved.items[index].hooks_sha256;
    }

    /// Records `hooks_sha256` as the approved hash of `source`, in place of an earlier one. Returns whether the store
    /// changed.
    pub fn approve(self: *Store, alloc: std.mem.Allocator, source: Source, hooks_sha256: Hash) std.mem.Allocator.Error!bool {
        const text = hex(hooks_sha256);
        if (self.approvalIndex(source)) |index| {
            const entry = &self.approved.items[index];
            if (std.mem.eql(u8, &entry.hooks_sha256, &text)) return false;
            entry.hooks_sha256 = text;
            return true;
        }
        const path_copy = try alloc.dupe(u8, source.path);
        errdefer alloc.free(path_copy);
        const workspace_copy = if (source.workspace) |workspace| try alloc.dupe(u8, workspace) else null;
        errdefer if (workspace_copy) |copy| alloc.free(copy);
        try self.approved.append(alloc, .{ .path = path_copy, .workspace = workspace_copy, .hooks_sha256 = text });
        return true;
    }

    fn approvalIndex(self: *const Store, source: Source) ?usize {
        for (self.approved.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.path, source.path)) continue;
            if (!optionalEql(entry.workspace, source.workspace)) continue;
            return index;
        }
        return null;
    }

    /// The hash the person approved for hook `id` in `path`, or null when they never approved it.
    pub fn hookApprovalOf(self: *const Store, file_path: []const u8, id: []const u8) ?HashHex {
        const index = self.hookApprovalIndex(file_path, id) orelse return null;
        return self.hooks.items[index].sha256;
    }

    /// Records `sha256` as the approved hash of hook `id` in `path`, in place of an earlier one. A new hook past
    /// `max_entries` is refused with `TrustListFull`. Returns whether the store changed.
    pub fn approveHook(self: *Store, alloc: std.mem.Allocator, file_path: []const u8, id: []const u8, sha256: Hash) (std.mem.Allocator.Error || error{TrustListFull})!bool {
        const text = hex(sha256);
        if (self.hookApprovalIndex(file_path, id)) |index| {
            const entry = &self.hooks.items[index];
            if (std.mem.eql(u8, &entry.sha256, &text)) return false;
            entry.sha256 = text;
            return true;
        }
        if (self.hooks.items.len >= max_entries) return error.TrustListFull;
        const path_copy = try alloc.dupe(u8, file_path);
        errdefer alloc.free(path_copy);
        const id_copy = try alloc.dupe(u8, id);
        errdefer alloc.free(id_copy);
        try self.hooks.append(alloc, .{ .path = path_copy, .id = id_copy, .sha256 = text });
        return true;
    }

    /// Removes the approval of hook `id` in `file_path`. Returns whether the store changed.
    pub fn forgetHook(self: *Store, alloc: std.mem.Allocator, file_path: []const u8, id: []const u8) bool {
        const index = self.hookApprovalIndex(file_path, id) orelse return false;
        freeHookApproval(alloc, self.hooks.orderedRemove(index));
        return true;
    }

    fn hookApprovalIndex(self: *const Store, file_path: []const u8, id: []const u8) ?usize {
        for (self.hooks.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.path, file_path) and std.mem.eql(u8, entry.id, id)) return index;
        }
        return null;
    }

    /// Whether the person disabled hook `id` for `workspace_root`.
    pub fn isDisabled(self: *const Store, workspace_root: []const u8, id: []const u8) bool {
        return self.disabledIndex(workspace_root, id) != null;
    }

    /// Records or clears that the person disabled hook `id` for `workspace_root`. Recording it again keeps
    /// one entry, and clearing a hook that is not disabled does nothing.
    pub fn setDisabled(self: *Store, alloc: std.mem.Allocator, workspace_root: []const u8, id: []const u8, disabled: bool) std.mem.Allocator.Error!void {
        if (self.disabledIndex(workspace_root, id)) |index| {
            if (disabled) return;
            const removed = self.disabled.orderedRemove(index);
            alloc.free(removed.workspace);
            alloc.free(removed.id);
            return;
        }
        if (!disabled) return;
        const workspace = try alloc.dupe(u8, workspace_root);
        errdefer alloc.free(workspace);
        const hook_id = try alloc.dupe(u8, id);
        errdefer alloc.free(hook_id);
        try self.disabled.append(alloc, .{ .workspace = workspace, .id = hook_id });
    }

    fn disabledIndex(self: *const Store, workspace_root: []const u8, id: []const u8) ?usize {
        for (self.disabled.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.workspace, workspace_root) and std.mem.eql(u8, item.id, id)) return index;
        }
        return null;
    }
};

fn freeApproval(alloc: std.mem.Allocator, approval: Approval) void {
    alloc.free(approval.path);
    if (approval.workspace) |workspace| alloc.free(workspace);
}

fn freeHookApproval(alloc: std.mem.Allocator, approval: HookApproval) void {
    alloc.free(approval.path);
    alloc.free(approval.id);
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

/// Why fx does not trust a folder as a whole: trusting the filesystem root, a parent of the home folder, or a folder
/// inside the profile would trust far more than one project.
const FolderRefusal = enum { filesystem_root, parent_of_home, inside_profile };

/// The refusal for `folder`, or null when the person may trust it. Every path is a real path; a trailing `/` is ignored.
fn folderRefusal(folder: []const u8, home: ?[]const u8, profile_root: ?[]const u8) ?FolderRefusal {
    const workspace = trimTrailingSlashes(folder);
    if (std.mem.eql(u8, workspace, "/")) return .filesystem_root;
    if (home) |home_path| {
        if (isStrictParent(workspace, trimTrailingSlashes(home_path))) return .parent_of_home;
    }
    if (profile_root) |profile| {
        if (isSameOrInside(trimTrailingSlashes(profile), workspace)) return .inside_profile;
    }
    return null;
}

/// `folderRefusal` with the home folder and the profile resolved to real paths, as the workspace root is.
pub fn resolvedFolderRefusal(alloc: std.mem.Allocator, folder: []const u8) std.mem.Allocator.Error!?FolderRefusal {
    const home = if (io_mod.homeDir()) |text| try realpathOrSelf(alloc, text) else null;
    defer if (home) |text| alloc.free(text);
    const raw_profile = (try profile_paths.activeRoot(alloc, home)) orelse return folderRefusal(folder, home, null);
    defer alloc.free(raw_profile);
    const profile = io_mod.realpathAlloc(alloc, raw_profile) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A profile folder that does not exist yet resolves through its parent, so a symlinked home still matches.
        else => blk: {
            const parent = try realpathOrSelf(alloc, profile_paths.rootParent(home orelse ""));
            defer alloc.free(parent);
            break :blk try std.Io.Dir.path.join(alloc, &.{ parent, profile_paths.rootName() });
        },
    };
    defer alloc.free(profile);
    return folderRefusal(folder, home, profile);
}

fn realpathOrSelf(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return io_mod.realpathAlloc(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => alloc.dupe(u8, text),
    };
}

fn trimTrailingSlashes(text: []const u8) []const u8 {
    if (text.len == 0) return "";
    const trimmed = std.mem.trimEnd(u8, text, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn isSameOrInside(root: []const u8, candidate: []const u8) bool {
    if (root.len == 0 or candidate.len == 0) return false;
    if (std.mem.eql(u8, root, "/")) return candidate[0] == '/';
    if (std.mem.eql(u8, root, candidate)) return true;
    return candidate.len > root.len and std.mem.startsWith(u8, candidate, root) and candidate[root.len] == '/';
}

fn isStrictParent(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return false;
    return isSameOrInside(parent, child);
}

pub const LoadError = std.mem.Allocator.Error || error{ TrustFileUnsafe, TrustFileNotRegular, TrustFileInvalid, TrustFileUnreadable };

/// An open regular file, and the stat fx took of it after the open.
const OpenedRegular = struct { file: std.Io.File, stat: std.Io.File.Stat };

/// Why `openRegular` gave no file: the path is missing, is not a regular file, changed between
/// its stat and its open, or could not be read.
const OpenRegularError = error{ FileNotFound, NotRegular, Changed, Unreadable };

/// Opens `file_path` only when it is a regular file, and never waits on a FIFO, device, or
/// socket: a plain open of a FIFO that no writer has opened waits forever (review 6a, 6c).
/// fx stats the path and refuses anything that is not a regular file. The shared open
/// (`io_mod.openExistingReadOnlyRegularFile`) opens with O_NONBLOCK and checks the descriptor's
/// kind, so a path swapped for a FIFO after the stat opens at once. This adds the identity
/// check: a file swapped in between is not read. Another fx that saves replaces the file, so
/// fx starts again with every check, and refuses a path that changes each time. The caller
/// closes the file.
fn openRegular(file_path: []const u8) OpenRegularError!OpenedRegular {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        return openRegularOnce(file_path) catch |err| {
            if (err == error.Changed and attempt < max_open_attempts) continue;
            return err;
        };
    }
}

const max_open_attempts = 8;

/// Test only: runs between the stat and the open of `openRegularOnce`.
var before_open_for_test: if (builtin.is_test) ?*const fn (path: []const u8) void else void = if (builtin.is_test) null else {};

fn openRegularOnce(file_path: []const u8) OpenRegularError!OpenedRegular {
    const io = io_mod.getIo();
    const before = pathing.pathIdentity(file_path) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.Unreadable,
    };
    if (before.kind != .file) return error.NotRegular;
    if (comptime builtin.is_test) if (before_open_for_test) |swap| swap(file_path);

    // A symlink at the path is followed, as this open has always done.
    const file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), file_path, .follow) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.DurablePathUnsafe => return error.NotRegular,
        else => return error.Unreadable,
    };
    errdefer file.close(io);
    const device = pathing.descriptorDevice(file.handle) catch return error.Unreadable;
    const stat = file.stat(io) catch return error.Unreadable;
    if (!sameRegularFile(before, pathing.fileIdentity(device, stat))) return error.Changed;
    return .{ .file = file, .stat = stat };
}

/// Whether the file fx opened is the regular file it checked: the same inode on the same
/// device, since each filesystem numbers its own inodes.
fn sameRegularFile(before: FileIdentity, after: FileIdentity) bool {
    return before.kind == .file and after.kind == .file and
        before.inode == after.inode and before.device == after.device;
}

/// The refusal for a file that `openRegular` did not open, or null for a missing file, which is an
/// empty store. A file that changed while fx opened it is unreadable, not group-writable.
fn openRefusal(file_path: []const u8, err: OpenRegularError) ?LoadError {
    switch (err) {
        error.FileNotFound => return null,
        error.NotRegular => {
            debug_trace.logf("hooks", "refused to read {s}: it is not a regular file", .{file_path});
            return error.TrustFileNotRegular;
        },
        error.Changed => {
            debug_trace.logf("hooks", "refused to read {s}: it changed while fx opened it", .{file_path});
            return error.TrustFileUnreadable;
        },
        error.Unreadable => return error.TrustFileUnreadable,
    }
}

/// Reads the trust file. A missing file is an empty store. A file that group or others can
/// write is refused (TrustFileUnsafe), so another account cannot add trust. A file that
/// changes each time fx opens it, or that cannot be read, is unreadable (TrustFileUnreadable).
/// A path that is not a regular file, such as a FIFO or a folder, is refused
/// (TrustFileNotRegular) without a read, so it never blocks fx.
pub fn load(alloc: std.mem.Allocator, file_path: []const u8) LoadError!Store {
    const opened = openRegular(file_path) catch |err| {
        const refusal = openRefusal(file_path, err) orelse return Store{};
        return refusal;
    };
    const io = io_mod.getIo();
    var file = opened.file;
    defer file.close(io);
    const stat = opened.stat;

    if (stat.permissions.toMode() & group_or_other_write != 0) {
        debug_trace.logf("hooks", "refused to read {s}: group or others can write it", .{file_path});
        return error.TrustFileUnsafe;
    }
    if (stat.size > max_file_bytes) return error.TrustFileInvalid;

    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch return error.TrustFileUnreadable;
    defer alloc.free(bytes);
    return parse(alloc, bytes);
}

/// Reads the bytes of a trust file into a store. Bytes that are not a trust file fx wrote are TrustFileInvalid.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) (std.mem.Allocator.Error || error{TrustFileInvalid})!Store {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TrustFileInvalid,
    };
    defer mem_utils.deinitParsed(parsed);

    if (parsed.value != .object) return error.TrustFileInvalid;
    const root = parsed.value.object;
    const version = root.get("version") orelse return error.TrustFileInvalid;
    if (version != .integer or version.integer != 1) return error.TrustFileInvalid;

    var store = Store{};
    errdefer store.deinit(alloc);
    // Each list is optional: a file from before folder trust has no `folders` or `approved`, and one from before
    // disabled hooks has no `disabled`.
    if (try listOf(root, "trusted")) |items| for (items) |item| try readLegacyEntry(alloc, &store, item);
    if (try listOf(root, "folders")) |items| for (items) |item| {
        if (item != .string or item.string.len == 0) return error.TrustFileInvalid;
        _ = try store.trustFolder(alloc, item.string);
    };
    if (try listOf(root, "approved")) |items| for (items) |item| try readApproval(alloc, &store, item);
    if (try listOf(root, "disabled")) |items| for (items) |item| {
        if (item != .object) return error.TrustFileInvalid;
        const workspace = try stringField(item, "workspace");
        const id = try stringField(item, "id");
        try store.setDisabled(alloc, workspace, id, true);
    };
    if (try listOf(root, "hooks")) |items| for (items) |item| try readHookApproval(alloc, &store, item);
    for (root.keys(), root.values()) |key, value| {
        if (isKnownKey(key)) continue;
        const value_json = try valueText(alloc, value);
        errdefer alloc.free(value_json);
        const key_copy = try alloc.dupe(u8, key);
        errdefer alloc.free(key_copy);
        try store.unknown_keys.append(alloc, .{ .key = key_copy, .value_json = value_json });
    }
    return store;
}

fn isKnownKey(key: []const u8) bool {
    for ([_][]const u8{ "version", "trusted", "folders", "approved", "disabled", "hooks" }) |known| {
        if (std.mem.eql(u8, key, known)) return true;
    }
    return false;
}

fn valueText(alloc: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    json.write(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

/// The items of the list at `key`, or null when the file has none. A list of the wrong shape or past the cap is invalid.
fn listOf(root: std.json.ObjectMap, key: []const u8) error{TrustFileInvalid}!?[]const std.json.Value {
    const value = root.get(key) orelse return null;
    if (value != .array) return error.TrustFileInvalid;
    if (value.array.items.len > max_entries) return error.TrustFileInvalid;
    return value.array.items;
}

fn stringField(item: std.json.Value, key: []const u8) error{TrustFileInvalid}![]const u8 {
    const value = item.object.get(key) orelse return error.TrustFileInvalid;
    if (value != .string) return error.TrustFileInvalid;
    return value.string;
}

fn hashField(item: std.json.Value, key: []const u8) error{TrustFileInvalid}!HashHex {
    const text = try stringField(item, key);
    var bytes: Hash = undefined;
    if (!parseHex(text, &bytes)) return error.TrustFileInvalid;
    return hex(bytes);
}

fn readLegacyEntry(alloc: std.mem.Allocator, store: *Store, item: std.json.Value) (std.mem.Allocator.Error || error{TrustFileInvalid})!void {
    if (item != .object) return error.TrustFileInvalid;
    const digest = try hashField(item, "digest");
    const label = try stringField(item, "label");
    var identity: ?[]const u8 = null;
    if (item.object.get("identity")) |value| {
        if (value != .string) return error.TrustFileInvalid;
        identity = value.string;
    }
    var by_agent = false;
    if (item.object.get("by")) |value| {
        if (value != .string or !std.mem.eql(u8, value.string, "agent")) return error.TrustFileInvalid;
        by_agent = true;
    }
    const label_copy = try alloc.dupe(u8, label);
    errdefer alloc.free(label_copy);
    const identity_copy = if (identity) |text| try alloc.dupe(u8, text) else null;
    errdefer if (identity_copy) |text| alloc.free(text);
    try store.legacy.append(alloc, .{ .digest = digest, .label = label_copy, .identity = identity_copy, .by_agent = by_agent });
}

fn readApproval(alloc: std.mem.Allocator, store: *Store, item: std.json.Value) (std.mem.Allocator.Error || error{TrustFileInvalid})!void {
    if (item != .object) return error.TrustFileInvalid;
    const file_path = try stringField(item, "path");
    if (file_path.len == 0) return error.TrustFileInvalid;
    const text = try hashField(item, "hooks_sha256");
    var workspace: ?[]const u8 = null;
    if (item.object.get("workspace")) |value| {
        if (value != .string) return error.TrustFileInvalid;
        workspace = value.string;
    }
    var bytes: Hash = undefined;
    _ = parseHex(&text, &bytes);
    _ = try store.approve(alloc, .{ .path = file_path, .workspace = workspace }, bytes);
}

fn readHookApproval(alloc: std.mem.Allocator, store: *Store, item: std.json.Value) (std.mem.Allocator.Error || error{TrustFileInvalid})!void {
    if (item != .object) return error.TrustFileInvalid;
    const file_path = try stringField(item, "path");
    const id = try stringField(item, "id");
    if (file_path.len == 0 or id.len == 0) return error.TrustFileInvalid;
    const text = try hashField(item, "sha256");
    var bytes: Hash = undefined;
    _ = parseHex(&text, &bytes);
    _ = store.approveHook(alloc, file_path, id, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TrustListFull => return error.TrustFileInvalid,
    };
}

/// A held write lock on a trust file or a run log, from `lockWriters`. `release` ends it.
pub const WriteLock = struct {
    file: std.Io.File,

    pub fn release(self: WriteLock) void {
        self.file.close(io_mod.getIo());
    }
};

/// How long `lockWriters` waits between two tries for the lock.
const lock_retry_ms = 10;

/// Takes the exclusive lock that every writer of `file_path` holds from its read or
/// check through its rewrite, so two fx processes never lose each other's change or
/// rotate a log at once. The lock is the sibling `<file_path>.lock`, which is never
/// renamed. Readers take no lock, because a rename replaces the whole file.
///
/// It tries without blocking every `lock_retry_ms`, for up to `wait_ms`. When the lock is
/// still held then, it returns `error.TrustFileBusy`, so no caller waits on another
/// process for longer than it chose. A `wait_ms` of 0 makes exactly one try and no sleep:
/// the first failed try is already at the deadline.
///
/// The lock file must be a regular file. A FIFO or another special file fails with
/// `error.DurablePathUnsafe` at once, because the open never waits on it.
pub fn lockWriters(alloc: std.mem.Allocator, file_path: []const u8, wait_ms: u32) !WriteLock {
    const io = io_mod.getIo();
    if (std.Io.Dir.path.dirname(file_path)) |folder| {
        try std.Io.Dir.cwd().createDirPath(io, folder);
    }
    const lock_path = try lockPath(alloc, file_path);
    defer alloc.free(lock_path);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, wait_ms);
    while (true) {
        var file = try io_mod.openRegularFileForAppendAbsolute(lock_path, .follow);
        const locked = file.tryLock(io, .exclusive) catch |err| {
            file.close(io);
            return err;
        };
        if (locked) return .{ .file = file };
        file.close(io);
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TrustFileBusy;
        // Another process holds this lock, so retry until the deadline.
        io_mod.sleep(lock_retry_ms * std.time.ns_per_ms);
    }
}

/// The file whose lock `lockWriters` takes for the trust file at `file_path`: `<file_path>.lock`. Owned by `alloc`.
fn lockPath(alloc: std.mem.Allocator, file_path: []const u8) ![]u8 {
    return fmt_rt.allocPrint(alloc, "{s}.lock", .{file_path});
}

const KeepDamagedError = std.mem.Allocator.Error || error{ DamagedPathMissing, DamagedPathNotKept };

/// Moves a damaged trust file, folder, or other entry at `file_path` to a free sibling name such as
/// `<file_path>.damaged` or `<file_path>.damaged.1`, so the person keeps it, and returns the new path. The caller
/// owns the result and frees it with `alloc`.
pub fn keepDamaged(alloc: std.mem.Allocator, file_path: []const u8) KeepDamagedError![]u8 {
    const io = io_mod.getIo();
    var attempt: usize = 0;
    while (attempt < temp_attempts) : (attempt += 1) {
        const backup = if (attempt == 0)
            try fmt_rt.allocPrint(alloc, "{s}.damaged", .{file_path})
        else
            try fmt_rt.allocPrint(alloc, "{s}.damaged.{d}", .{ file_path, attempt });
        errdefer alloc.free(backup);
        if (std.Io.Dir.cwd().statFile(io, backup, .{ .follow_symlinks = false })) |_| {
            alloc.free(backup);
            continue;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.DamagedPathNotKept,
        }
        std.Io.Dir.renameAbsolute(file_path, backup, io) catch |err| switch (err) {
            error.FileNotFound => return error.DamagedPathMissing,
            else => return error.DamagedPathNotKept,
        };
        return backup;
    }
    return error.DamagedPathNotKept;
}

/// The temp file `save` writes first: a `<file_path>.tmp.<16 hex digits>` with a random name.
/// Each name is created exclusively, so a file or link planted at a name is skipped, never
/// written through. The names are random, so leftovers from interrupted saves never block one.
const Temp = struct { name: []u8, file: std.Io.File };

fn createTemp(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) !Temp {
    var attempt: usize = 0;
    while (attempt < temp_attempts) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const suffix = std.fmt.bytesToHex(random_bytes, .lower);
        const name = try fmt_rt.allocPrint(alloc, "{s}.tmp.{s}", .{ file_path, suffix });
        if (std.Io.Dir.createFileAbsolute(io, name, .{
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(private_file_mode),
        })) |file| {
            return .{ .name = name, .file = file };
        } else |err| {
            alloc.free(name);
            if (err != error.PathAlreadyExists) return err;
        }
    }
    // A Zig error carries no text, so the folder goes to the debug trace; the caller shows the error name.
    const folder = std.Io.Dir.path.dirname(file_path) orelse file_path;
    debug_trace.logf("hooks", "could not save the trust file: no free temp name in {s} after {d} tries", .{ folder, temp_attempts });
    return error.NoFreeTempName;
}

/// Writes the store to a temp file with mode 0600 in the same folder, syncs it,
/// and renames it over `file_path`. The caller holds `lockWriters` for `file_path`.
pub fn save(alloc: std.mem.Allocator, file_path: []const u8, store: *const Store) !void {
    const io = io_mod.getIo();

    if (std.Io.Dir.path.dirname(file_path)) |folder| {
        try std.Io.Dir.cwd().createDirPath(io, folder);
    }

    const text = try render(alloc, store);
    defer alloc.free(text);

    const temp = try createTemp(alloc, io, file_path);
    defer alloc.free(temp.name);

    var cleanup = true;
    // Runs only when the rename did not. A temp file that a failed delete leaves behind is skipped by the next createTemp.
    defer if (cleanup) std.Io.Dir.deleteFileAbsolute(io, temp.name) catch {};

    {
        var file = temp.file;
        defer file.close(io);
        try file.writeStreamingAll(io, text);
        try file.sync(io);
    }

    try std.Io.Dir.renameAbsolute(temp.name, file_path, io);
    cleanup = false;
}

/// The store as the JSON text `save` writes. The caller owns the result.
pub fn render(alloc: std.mem.Allocator, store: *const Store) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    writeStore(&json, store) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeStore(json: *std.json.Stringify, store: *const Store) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("version");
    try json.write(@as(i64, 1));
    // An older fx requires this list, so it is always written, with the entries that fx read.
    try json.objectField("trusted");
    try json.beginArray();
    for (store.legacy.items) |entry| {
        try json.beginObject();
        try json.objectField("digest");
        try json.write(&entry.digest);
        try json.objectField("label");
        try json.write(entry.label);
        if (entry.identity) |identity| {
            try json.objectField("identity");
            try json.write(identity);
        }
        if (entry.by_agent) {
            try json.objectField("by");
            try json.write("agent");
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("folders");
    try json.beginArray();
    for (store.folders.items) |folder| try json.write(folder);
    try json.endArray();
    try json.objectField("approved");
    try json.beginArray();
    for (store.approved.items) |approval| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(approval.path);
        if (approval.workspace) |workspace| {
            try json.objectField("workspace");
            try json.write(workspace);
        }
        try json.objectField("hooks_sha256");
        try json.write(&approval.hooks_sha256);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("disabled");
    try json.beginArray();
    for (store.disabled.items) |item| {
        try json.beginObject();
        try json.objectField("workspace");
        try json.write(item.workspace);
        try json.objectField("id");
        try json.write(item.id);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("hooks");
    try json.beginArray();
    for (store.hooks.items) |approval| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(approval.path);
        try json.objectField("id");
        try json.write(approval.id);
        try json.objectField("sha256");
        try json.write(&approval.sha256);
        try json.endObject();
    }
    try json.endArray();
    for (store.unknown_keys.items) |item| {
        try json.objectField(item.key);
        try json.beginWriteRaw();
        try json.writer.writeAll(item.value_json);
        json.endWriteRaw();
    }
    try json.endObject();
}

fn parseHex(text: []const u8, out: *Hash) bool {
    if (text.len != hex_length) return false;
    var index: usize = 0;
    while (index < Sha256.digest_length) : (index += 1) {
        const high = hexDigit(text[index * 2]) orelse return false;
        const low = hexDigit(text[index * 2 + 1]) orelse return false;
        out[index] = (high << 4) | low;
    }
    return true;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Whether `ai_agent`, the value of the AI_AGENT variable, means the caller is
/// fx's own agent, which may not give or take back trust.
pub fn refusedForAgent(ai_agent: ?[]const u8) bool {
    const value = ai_agent orelse return false;
    return std.mem.eql(u8, value, "fx");
}

/// Lowercase hex of a hash.
pub fn hex(value: Hash) HashHex {
    return std.fmt.bytesToHex(value, .lower);
}

/// One hook as the trust step lists it. Strings are owned by the review's arena.
pub const ListedHook = struct {
    id: []const u8,
    event: []const u8,
    /// Empty when the hook has no matcher.
    matcher: []const u8,
    command: []const u8,
};

/// One hook source the trust step approves, with every hook it holds. Strings are owned by the review's arena.
pub const ListedFile = struct {
    path: []const u8,
    /// The file's name as the person reads it.
    shown: []const u8,
    hooks: []const ListedHook,
    /// Set when the source is the profile file's hooks kept for one workspace.
    workspace: ?[]const u8 = null,
    /// The hash of the file's hooks when the review listed them.
    hooks_sha256: Hash = @splat(0),
};

/// Checks that a listed file still holds what the review listed. It runs under the trust file's lock,
/// right before the step records the approval.
pub const Check = struct {
    context: *const anyopaque,
    same: *const fn (context: *const anyopaque, alloc: std.mem.Allocator, review: *const Review, index: usize) ApplyError!bool,
};

/// What one trust step would turn on in one workspace. Owns its memory; free it with deinit.
pub const Review = struct {
    arena: std.heap.ArenaAllocator,
    workspace_root: []const u8,
    /// Set when the folder itself must be recorded: it has repo hook files and the person has not trusted it.
    trust_folder: bool = false,
    /// The sources whose hooks do not run now, in file order: each must be approved with the hash listed here.
    files: []const ListedFile = &.{},
    /// Set when fx does not trust this folder as a whole. Then the step lists and records nothing.
    refusal: ?FolderRefusal = null,
    /// Set when the trust file was refused. Then the step records nothing until the person fixes it.
    trust_refused: bool = false,
    /// The hook layer's check of each listed file, called by `apply` under the trust file's lock.
    check: ?Check = null,

    pub fn deinit(self: *Review) void {
        mem_utils.deinit_arena_ref(&self.arena);
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Review) bool {
        return !self.trust_folder and self.files.len == 0;
    }
};

/// How the folder and its trust file stand before the hook layer lists its files.
pub const Facts = struct {
    trust_refused: bool = false,
    folder_trusted: bool = false,
    has_repo_file: bool = false,
};

/// Starts a review for `workspace_root`: the folder refusal, whether the trust file was refused, and whether the
/// folder needs trust. The hook layer adds the files that wait for trust and sets `check`.
pub fn review(gpa: std.mem.Allocator, workspace_root: []const u8, facts: Facts) std.mem.Allocator.Error!Review {
    var result: Review = .{ .arena = .init(gpa), .workspace_root = &.{} };
    errdefer mem_utils.deinit_arena_ref(&result.arena);
    const arena = result.arena.allocator();
    result.workspace_root = try arena.dupe(u8, workspace_root);
    result.trust_refused = facts.trust_refused;
    result.refusal = try resolvedFolderRefusal(arena, workspace_root);
    if (result.trust_refused or result.refusal != null) return result;
    result.trust_folder = facts.has_repo_file and !facts.folder_trusted;
    return result;
}

/// Neither step asks who runs it: each caller refuses fx's own agent (`AI_AGENT=fx`, `refusedForAgent`) at its
/// own entry, before it reads a hook file, so each path has one check.
pub const ApplyError = std.mem.Allocator.Error || error{
    /// fx does not trust this folder as a whole, or the trust file was refused.
    TrustRefused,
    /// Another fx process held the trust file past `trust_lock_wait_ms`.
    TrustFileBusy,
    /// A listed file's hooks are not what the review listed any more.
    HooksChanged,
    /// The trust file could not be locked or saved; the trace names why.
    TrustFileNotSaved,
};

/// Records what `listed` lists: the folder, when it must be, and each listed source with the hash it was listed with.
/// Each file is checked again first, under the trust file's lock, and a file that changed since the review refuses
/// the whole step (`tests/tla/hooks/FolderTrust.tla` NoHookFromChangedFile). Returns whether the trust file changed.
pub fn apply(gpa: std.mem.Allocator, home: []const u8, listed: *const Review) ApplyError!bool {
    if (listed.refusal != null or listed.trust_refused) return error.TrustRefused;
    const trust_file = try path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);

    if (listed.check) |check| {
        for (listed.files, 0..) |_, index| {
            if (!try check.same(check.context, gpa, listed, index)) return error.HooksChanged;
        }
    }
    var changed = false;
    if (listed.trust_folder and try store.trustFolder(gpa, listed.workspace_root)) changed = true;
    for (listed.files) |file| {
        if (try store.approve(gpa, .{ .path = file.path, .workspace = file.workspace }, file.hooks_sha256)) changed = true;
    }
    if (changed) try saveStore(gpa, trust_file, &store);
    return changed;
}

/// Takes back the trust of `workspace_root`: forgets the folder and the approvals of `own_files`, paths
/// relative to `workspace_root`. The person's own files keep their approvals. Returns whether the trust file changed.
pub fn untrust(gpa: std.mem.Allocator, home: []const u8, workspace_root: []const u8, own_files: []const []const u8) ApplyError!bool {
    const trust_file = try path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);

    var repo_files: collections.List([]u8) = .empty;
    defer {
        for (repo_files.items) |file_path| gpa.free(file_path);
        repo_files.deinit(gpa);
    }
    for (own_files) |relative| {
        const file_path = try std.Io.Dir.path.join(gpa, &.{ workspace_root, relative });
        errdefer gpa.free(file_path);
        try repo_files.append(gpa, file_path);
    }
    const changed = store.untrustFolder(gpa, workspace_root, repo_files.items);
    if (changed) try saveStore(gpa, trust_file, &store);
    return changed;
}

fn lockTrustFile(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!WriteLock {
    return lockWriters(gpa, trust_file, trust_lock_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustFileBusy => error.TrustFileBusy,
        else => {
            traceNotSaved("lock", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn loadForChange(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!Store {
    return load(gpa, trust_file) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TrustRefused,
    };
}

fn saveStore(gpa: std.mem.Allocator, trust_file: []const u8, store: *const Store) ApplyError!void {
    save(gpa, trust_file, store) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            traceNotSaved("save", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn traceNotSaved(step: []const u8, err: anyerror) void {
    debug_trace.logf("hooks", "the trust step could not {s} the trust file: {t}", .{ step, err });
}

/// Writes each listed source and its hooks, one hook to a line with its id first, as `/trust` and `fx hook trust`
/// print them. The id is what `fx hook disable` names, so a renamed hook shows its new id here:
///
///     .fx/hooks.json
///       guard  PreToolUse shell: ./guard.sh
///
/// Text from the files is made terminal-safe (RULES S8).
pub fn writeListing(writer: *std.Io.Writer, files: []const ListedFile) std.Io.Writer.Error!void {
    for (files) |file| {
        try writer.print("  {f}\n", .{text_utils.terminalSafe(file.shown)});
        for (file.hooks) |hook| {
            try writer.print("    {f}  {s}", .{ text_utils.terminalSafe(hook.id), hook.event });
            if (hook.matcher.len > 0) try writer.print(" {f}", .{text_utils.terminalSafe(hook.matcher)});
            try writer.print(": {f}\n", .{text_utils.terminalSafe(hook.command)});
        }
    }
}

/// The words for a folder fx does not trust as a whole.
pub fn refusalText(refusal: FolderRefusal) []const u8 {
    return switch (refusal) {
        .filesystem_root => "fx doesn't trust the filesystem root as a whole.",
        .parent_of_home => "fx doesn't trust a folder that holds your home folder as a whole.",
        .inside_profile => "fx doesn't trust a folder inside its profile as a whole.",
    };
}

/// Writes a fixture file that load accepts: mode 0600.
fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

/// A temp folder and the trust file path inside it, for one test.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    file_path: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        return .{ .tmp = tmp, .file_path = try std.Io.Dir.path.join(alloc, &.{ root, trust_file_name }) };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.file_path);
        self.tmp.cleanup();
    }
};

fn testHash(byte: u8) Hash {
    return @splat(byte);
}

test "a missing trust file is an empty store" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var store = try load(alloc, fixture.file_path);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), store.folders.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.approved.items.len);
}

test "a saved store loads back with its mode, its folders, its approvals, and its disabled hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var store = Store{};
    defer store.deinit(alloc);
    try std.testing.expect(try store.trustFolder(alloc, "/work/app"));
    try std.testing.expect(!try store.trustFolder(alloc, "/work/app"));
    try std.testing.expect(try store.approve(alloc, .{ .path = "/work/app/.fx/hooks.json" }, testHash(1)));
    try std.testing.expect(try store.approve(alloc, .{ .path = "/home/p/.fx/hooks.json", .workspace = "/work/app" }, testHash(2)));
    try std.testing.expect(!try store.approve(alloc, .{ .path = "/work/app/.fx/hooks.json" }, testHash(1)));
    try store.setDisabled(alloc, "/work/app", "lint", true);
    try save(alloc, fixture.file_path, &store);

    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), fixture.file_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    var loaded = try load(alloc, fixture.file_path);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.isFolderTrusted("/work/app"));
    try std.testing.expect(!loaded.isFolderTrusted("/work"));
    try std.testing.expectEqualStrings(&hex(testHash(1)), &loaded.approvalOf(.{ .path = "/work/app/.fx/hooks.json" }).?);
    try std.testing.expectEqualStrings(&hex(testHash(2)), &loaded.approvalOf(.{ .path = "/home/p/.fx/hooks.json", .workspace = "/work/app" }).?);
    try std.testing.expectEqual(@as(?HashHex, null), loaded.approvalOf(.{ .path = "/home/p/.fx/hooks.json" }));
    try std.testing.expect(loaded.isDisabled("/work/app", "lint"));
}

test "the hooks list saves, loads, replaces an entry, and keeps a duplicate pair as one entry" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var store = Store{};
    defer store.deinit(alloc);
    try std.testing.expect(try store.approveHook(alloc, "/work/app/.fx/hooks.json", "guard", testHash(1)));
    try std.testing.expect(!try store.approveHook(alloc, "/work/app/.fx/hooks.json", "guard", testHash(1)));
    try std.testing.expect(try store.approveHook(alloc, "/work/app/.fx/hooks.json", "lint", testHash(2)));
    try std.testing.expect(try store.approveHook(alloc, "/work/app/.fx/hooks.json", "guard", testHash(3)));
    try save(alloc, fixture.file_path, &store);

    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), fixture.file_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    var loaded = try load(alloc, fixture.file_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.hooks.items.len);
    try std.testing.expectEqualStrings(&hex(testHash(3)), &loaded.hookApprovalOf("/work/app/.fx/hooks.json", "guard").?);
    try std.testing.expectEqualStrings(&hex(testHash(2)), &loaded.hookApprovalOf("/work/app/.fx/hooks.json", "lint").?);
    try std.testing.expectEqual(@as(?HashHex, null), loaded.hookApprovalOf("/work/app/.fx/hooks.json", "missing"));

    const dupes = try alloc.print(
        "{{\"version\":1,\"hooks\":[{{\"path\":\"/a\",\"id\":\"x\",\"sha256\":\"{s}\"}},{{\"path\":\"/a\",\"id\":\"x\",\"sha256\":\"{s}\"}}]}}",
        .{ &hex(testHash(1)), &hex(testHash(2)) },
    );
    defer alloc.free(dupes);
    var deduped = try parse(alloc, dupes);
    defer deduped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), deduped.hooks.items.len);
    try std.testing.expectEqualStrings(&hex(testHash(2)), &deduped.hookApprovalOf("/a", "x").?);
}

test "the hooks list cap refuses one entry too many, and an old file without hooks loads and saves" {
    const alloc = std.testing.allocator;
    var too_many: std.ArrayList(u8) = .empty;
    defer too_many.deinit(alloc);
    try too_many.appendSlice(alloc, "{\"version\":1,\"hooks\":[");
    for (0..max_entries + 1) |index| {
        if (index > 0) try too_many.append(alloc, ',');
        try too_many.print(alloc, "{{\"path\":\"/a/{d}\",\"id\":\"guard\",\"sha256\":\"{s}\"}}", .{ index, &hex(testHash(1)) });
    }
    try too_many.appendSlice(alloc, "]}");
    try std.testing.expectError(error.TrustFileInvalid, parse(alloc, too_many.items));

    var full = Store{};
    defer full.deinit(alloc);
    for (0..max_entries) |index| {
        var buffer: [32]u8 = undefined;
        const file_path = try std.mem.print(&buffer, "/p/{d}", .{index});
        try std.testing.expect(try full.approveHook(alloc, file_path, "guard", testHash(1)));
    }
    try std.testing.expectError(error.TrustListFull, full.approveHook(alloc, "/p/overflow", "guard", testHash(1)));
    try std.testing.expect(try full.approveHook(alloc, "/p/0", "guard", testHash(2)));

    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeFixture(alloc, fixture.file_path, "{\"version\":1,\"approved\":[{\"path\":\"/work/app/.fx/hooks.json\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}]}");
    var old = try load(alloc, fixture.file_path);
    defer old.deinit(alloc);
    try std.testing.expect(old.approvalOf(.{ .path = "/work/app/.fx/hooks.json" }) != null);
    try std.testing.expectEqual(@as(usize, 0), old.hooks.items.len);
    try save(alloc, fixture.file_path, &old);
    var saved = try load(alloc, fixture.file_path);
    defer saved.deinit(alloc);
    try std.testing.expect(saved.approvalOf(.{ .path = "/work/app/.fx/hooks.json" }) != null);
    try std.testing.expectEqual(@as(usize, 0), saved.hooks.items.len);
}

test "unknown top-level keys are kept exactly enough to survive a save" {
    const alloc = std.testing.allocator;
    const text =
        "{\"version\":1,\"future\":{\"hooks\":[1,true,null,\"x\"]},\"empty\":[],\"hooks\":[{\"path\":\"/a\",\"id\":\"guard\",\"sha256\":\"abababababababababababababababababababababababababababababababab\"}]}";
    var first = try parse(alloc, text);
    defer first.deinit(alloc);
    const once = try render(alloc, &first);
    defer alloc.free(once);
    try std.testing.expect(std.mem.find(u8, once, "\"future\":{\"hooks\":[1,true,null,\"x\"]}") != null);
    try std.testing.expect(std.mem.find(u8, once, "\"empty\":[]") != null);
    var second = try parse(alloc, once);
    defer second.deinit(alloc);
    const twice = try render(alloc, &second);
    defer alloc.free(twice);
    try std.testing.expectEqualStrings(once, twice);
}

test "a saved store reads back the same, so a store survives any number of saves" {
    const alloc = std.testing.allocator;
    const digest = hex(testHash(9));
    const text = try alloc.print(
        "{{\"version\":1,\"trusted\":[{{\"digest\":\"{s}\",\"label\":\"x\",\"identity\":\"\"}}],\"folders\":[\"/a\",\"/b\"],\"approved\":[{{\"path\":\"/a/.fx/hooks.json\",\"hooks_sha256\":\"{s}\"}},{{\"path\":\"/p\",\"workspace\":\"/a\",\"hooks_sha256\":\"{s}\"}}],\"disabled\":[{{\"workspace\":\"/a\",\"id\":\"x\"}}],\"hooks\":[]}}",
        .{ digest[0..], digest[0..], digest[0..] },
    );
    defer alloc.free(text);
    var first = try parse(alloc, text);
    defer first.deinit(alloc);
    const once = try render(alloc, &first);
    defer alloc.free(once);
    var second = try parse(alloc, once);
    defer second.deinit(alloc);
    const twice = try render(alloc, &second);
    defer alloc.free(twice);
    try std.testing.expectEqualStrings(once, twice);
}

test "a trust file that is not what fx wrote is refused" {
    const alloc = std.testing.allocator;
    const refused = [_][]const u8{
        "{not json}",
        "[]",
        "{\"trusted\":[]}",
        "{\"version\":2,\"trusted\":[]}",
        "{\"version\":1,\"trusted\":[{\"digest\":\"aaaa\",\"label\":\"x\"}]}",
        "{\"version\":1,\"trusted\":[{\"digest\":\"abababababababababababababababababababababababababababababababab\",\"label\":\"x\",\"by\":\"robot\"}]}",
        "{\"version\":1,\"folders\":\"/a\"}",
        "{\"version\":1,\"folders\":[\"\"]}",
        "{\"version\":1,\"folders\":[1]}",
        "{\"version\":1,\"approved\":[{\"path\":\"/a\"}]}",
        "{\"version\":1,\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"zz\"}]}",
        "{\"version\":1,\"approved\":[{\"path\":\"/a\",\"workspace\":7,\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}]}",
        "{\"version\":1,\"disabled\":\"lint\"}",
        "{\"version\":1,\"disabled\":[{\"workspace\":\"/w\"}]}",
        "{\"version\":1,\"hooks\":\"guard\"}",
        "{\"version\":1,\"hooks\":[{\"path\":\"/a\",\"id\":\"guard\"}]}",
        "{\"version\":1,\"hooks\":[{\"path\":\"/a\",\"id\":\"guard\",\"sha256\":\"zz\"}]}",
        "{\"version\":1,\"hooks\":[{\"path\":\"\",\"id\":\"guard\",\"sha256\":\"abababababababababababababababababababababababababababababababab\"}]}",
    };
    for (refused) |text| {
        try std.testing.expectError(error.TrustFileInvalid, parse(alloc, text));
    }
}

test "a trust file others can write is refused" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    try writeFixture(alloc, fixture.file_path, "{\"version\":1,\"trusted\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), fixture.file_path, std.Io.File.Permissions.fromMode(0o664), .{});
    try std.testing.expectError(error.TrustFileUnsafe, load(alloc, fixture.file_path));
}

test "a trust file that is a FIFO is refused at once, without waiting for a writer" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const file_path_z = try alloc.dupeSentinel(u8, fixture.file_path, 0);
    defer alloc.free(file_path_z);
    // No writer ever opens the FIFO, so a plain open of it would never return.
    try testing_fifo.makeFifo(file_path_z.ptr);

    try std.testing.expectError(error.TrustFileNotRegular, load(alloc, fixture.file_path));
}

/// Replaces the trust file as a save of another fx does, `left` times.
const Swap = struct {
    var left: usize = 0;
    var ran: usize = 0;

    fn run(file_path: []const u8) void {
        if (left == 0) return;
        left -= 1;
        ran += 1;
        io_mod.writeFileAtomic(std.testing.allocator, file_path, "{\"version\":1,\"folders\":[\"/new\"]}") catch unreachable;
        std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{}) catch unreachable;
    }
};

test "a save of another fx while fx opens the trust file gives the new file" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeFixture(alloc, fixture.file_path, "{\"version\":1,\"folders\":[\"/old\"]}");
    Swap.left = 2;
    Swap.ran = 0;
    before_open_for_test = &Swap.run;
    defer before_open_for_test = null;

    var store = try load(alloc, fixture.file_path);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), Swap.ran);
    try std.testing.expect(store.isFolderTrusted("/new"));
    try std.testing.expect(!store.isFolderTrusted("/old"));
}

test "a trust file that changes at every open is refused" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeFixture(alloc, fixture.file_path, "{\"version\":1,\"folders\":[\"/old\"]}");
    Swap.left = std.math.maxInt(usize);
    Swap.ran = 0;
    before_open_for_test = &Swap.run;
    defer before_open_for_test = null;

    try std.testing.expectError(error.TrustFileUnreadable, load(alloc, fixture.file_path));
    try std.testing.expectEqual(@as(usize, max_open_attempts), Swap.ran);
}

test "an open that finds the file changed reads as unreadable, not as group-writable" {
    try std.testing.expectEqual(@as(?LoadError, error.TrustFileUnreadable), openRefusal("/hooks-trust.json", error.Changed));
    try std.testing.expectEqual(@as(?LoadError, error.TrustFileNotRegular), openRefusal("/hooks-trust.json", error.NotRegular));
    try std.testing.expectEqual(@as(?LoadError, null), openRefusal("/hooks-trust.json", error.FileNotFound));
}

test "a file with the same inode on another device is another file" {
    const opened: FileIdentity = .{ .device = 2049, .inode = 42, .kind = .file };
    try std.testing.expect(sameRegularFile(opened, opened));
    try std.testing.expect(!sameRegularFile(opened, .{ .device = 64769, .inode = 42, .kind = .file }));
    try std.testing.expect(!sameRegularFile(opened, .{ .device = 2049, .inode = 43, .kind = .file }));
    try std.testing.expect(!sameRegularFile(opened, .{ .device = 2049, .inode = 42, .kind = .named_pipe }));
}

test "a trust file reached by a symlink to another filesystem loads" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    var shm = try testing_tmpfs.TmpfsDir.make(alloc, io, "fx-trust");
    defer shm.deinit(alloc, io);
    const target = try std.Io.Dir.path.join(alloc, &.{ shm.path, trust_file_name });
    defer alloc.free(target);

    var store = Store{};
    defer store.deinit(alloc);
    try std.testing.expect(try store.trustFolder(alloc, "/work/app"));
    try save(alloc, target, &store);
    try std.Io.Dir.cwd().symLink(io, target, fixture.file_path, .{ .is_directory = false });
    // The link and its file sit on two filesystems, so only a stat that follows the link agrees with the open.
    const link_folder = try pathing.directoryIdentity(fixture.tmp.dir);
    if (link_folder.device == (try pathing.pathIdentity(target)).device) return error.SkipZigTest;

    var loaded = try load(alloc, fixture.file_path);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.isFolderTrusted("/work/app"));
}

test "setDisabled false clears the entry, and recording twice keeps one" {
    const alloc = std.testing.allocator;
    var store = Store{};
    defer store.deinit(alloc);

    try store.setDisabled(alloc, "/work/app", "lint", true);
    try store.setDisabled(alloc, "/work/app", "lint", true);
    try std.testing.expectEqual(@as(usize, 1), store.disabled.items.len);

    try store.setDisabled(alloc, "/work/app", "lint", false);
    try std.testing.expect(!store.isDisabled("/work/app", "lint"));
    try std.testing.expectEqual(@as(usize, 0), store.disabled.items.len);

    // Clearing a hook that is not disabled changes nothing.
    try store.setDisabled(alloc, "/work/app", "lint", false);
    try std.testing.expectEqual(@as(usize, 0), store.disabled.items.len);
}

test "untrusting a folder forgets it and its own files' approvals, and keeps the person's" {
    const alloc = std.testing.allocator;
    var store = Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, "/work/app");
    _ = try store.trustFolder(alloc, "/work/other");
    _ = try store.approve(alloc, .{ .path = "/work/app/.fx/hooks.json" }, testHash(1));
    _ = try store.approve(alloc, .{ .path = "/home/p/.fx/hooks.json" }, testHash(2));

    const repo_files = [_][]const u8{"/work/app/.fx/hooks.json"};
    try std.testing.expect(store.untrustFolder(alloc, "/work/app", &repo_files));
    try std.testing.expect(!store.isFolderTrusted("/work/app"));
    try std.testing.expect(store.isFolderTrusted("/work/other"));
    try std.testing.expectEqual(@as(?HashHex, null), store.approvalOf(.{ .path = "/work/app/.fx/hooks.json" }));
    try std.testing.expect(store.approvalOf(.{ .path = "/home/p/.fx/hooks.json" }) != null);
    try std.testing.expect(!store.untrustFolder(alloc, "/work/app", &repo_files));
}

test "fx refuses to trust the filesystem root, a parent of home, and folders inside the profile" {
    const home = "/Users/example";
    const profile = "/Users/example/.fx";
    try std.testing.expectEqual(FolderRefusal.filesystem_root, folderRefusal("/", home, profile).?);
    try std.testing.expectEqual(FolderRefusal.filesystem_root, folderRefusal("///", home, profile).?);
    try std.testing.expectEqual(FolderRefusal.parent_of_home, folderRefusal("/Users", home, profile).?);
    try std.testing.expectEqual(FolderRefusal.parent_of_home, folderRefusal("/Users/", "/Users/example/", profile).?);
    try std.testing.expectEqual(FolderRefusal.inside_profile, folderRefusal("/Users/example/.fx", home, profile).?);
    try std.testing.expectEqual(FolderRefusal.inside_profile, folderRefusal("/Users/example/.fx/x", home, profile).?);
    try std.testing.expectEqual(@as(?FolderRefusal, null), folderRefusal("/Users/example", home, profile));
    try std.testing.expectEqual(@as(?FolderRefusal, null), folderRefusal("/Users/example/repo", home, profile));
    try std.testing.expectEqual(@as(?FolderRefusal, null), folderRefusal("/Users/example2", home, profile));
}

test "a write lock on a trust file is exclusive until it is released" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const lock_path = try alloc.print("{s}.lock", .{fixture.file_path});
    defer alloc.free(lock_path);

    const first = try lockWriters(alloc, fixture.file_path, 1000);
    try std.testing.expectError(error.WouldBlock, std.Io.Dir.createFileAbsolute(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }));
    first.release();

    const second = try lockWriters(alloc, fixture.file_path, 1000);
    second.release();
}

test "a regular lock file is created, taken, and released for the next writer" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const lock_path = try alloc.print("{s}.lock", .{fixture.file_path});
    defer alloc.free(lock_path);

    const first = try lockWriters(alloc, fixture.file_path, 0);
    try std.testing.expectError(error.TrustFileBusy, lockWriters(alloc, fixture.file_path, 0));
    first.release();

    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, lock_path, .{});
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    const second = try lockWriters(alloc, fixture.file_path, 0);
    second.release();
}

test "a FIFO lock file fails the lock at once, and the lock open never waits for a reader" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const lock_text = try alloc.print("{s}.lock", .{fixture.file_path});
    defer alloc.free(lock_text);
    const lock_path = try alloc.dupeSentinel(u8, lock_text, 0);
    defer alloc.free(lock_path);
    try testing_fifo.makeFifo(lock_path.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(lock_path.ptr);
    defer guard.finish();

    const taken = lockWriters(alloc, fixture.file_path, 0);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    if (taken) |lock| {
        lock.release();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.DurablePathUnsafe, err);
}

test "two locked updates in a row keep both changes" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    {
        const lock = try lockWriters(alloc, fixture.file_path, 1000);
        defer lock.release();
        var store = try load(alloc, fixture.file_path);
        defer store.deinit(alloc);
        _ = try store.trustFolder(alloc, "/workspace");
        try save(alloc, fixture.file_path, &store);
    }
    {
        const lock = try lockWriters(alloc, fixture.file_path, 1000);
        defer lock.release();
        var store = try load(alloc, fixture.file_path);
        defer store.deinit(alloc);
        try store.setDisabled(alloc, "/workspace", "guard", true);
        try save(alloc, fixture.file_path, &store);
    }

    var final = try load(alloc, fixture.file_path);
    defer final.deinit(alloc);
    try std.testing.expect(final.isFolderTrusted("/workspace"));
    try std.testing.expect(final.isDisabled("/workspace", "guard"));
}

test "a temp name that already exists is skipped, never written" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const planted = try alloc.print("{s}.tmp.0", .{fixture.file_path});
    defer alloc.free(planted);
    try writeFixture(alloc, planted, "keep me");

    var temp = try createTemp(alloc, io, fixture.file_path);
    defer alloc.free(temp.name);
    defer temp.file.close(io);
    try std.testing.expect(!std.mem.eql(u8, temp.name, planted));

    var kept = try std.Io.Dir.openFileAbsolute(io, planted, .{});
    defer kept.close(io);
    const text = try io_mod.readFileToEnd(alloc, &kept, 64);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("keep me", text);
}

test "a save passes the temp names that interrupted saves left behind" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var store = Store{};
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, "/work/app");
    // Eight leftovers used to fill every name `save` tried; forty fill any short fixed list.
    for ([_]usize{ 8, 40 }) |leftovers| {
        for (0..leftovers) |index| {
            const leftover = try alloc.print("{s}.tmp.{d}", .{ fixture.file_path, index });
            defer alloc.free(leftover);
            try writeFixture(alloc, leftover, "left over");
        }
        try save(alloc, fixture.file_path, &store);
        var loaded = try load(alloc, fixture.file_path);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded.isFolderTrusted("/work/app"));
    }
}

test "a lock with no wait takes a free lock at once, and a held one times out as busy" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    const lock = try lockWriters(alloc, fixture.file_path, 0);
    try std.testing.expectError(error.TrustFileBusy, lockWriters(alloc, fixture.file_path, 0));
    lock.release();
}

test "fx's own agent may not give trust" {
    try std.testing.expect(refusedForAgent("fx"));
    try std.testing.expect(!refusedForAgent(null));
    try std.testing.expect(!refusedForAgent("codex"));
    try std.testing.expect(!refusedForAgent(""));
}

test "trust load fails closed when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", trust_file_name });
    defer alloc.free(missing_path);
    {
        var store = try load(alloc, missing_path);
        defer store.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), store.folders.items.len);
    }

    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);
    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", trust_file_name });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.TrustFileUnreadable, load(alloc, parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", trust_file_name });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.TrustFileUnreadable, load(alloc, ancestor_blocked));
}
