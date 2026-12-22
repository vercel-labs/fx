//! The trust file, `~/.fx/hooks-trust.json`: the folders the person trusted, the hook files they approved with a
//! hash of each file's hooks, and the hooks they disabled for a workspace. `decide` is the one rule that says whether
//! the hooks of one hook file run (`tests/tla/hooks/FolderTrust.tla` NoRepoHookInUntrustedFolder and
//! NoHookFromChangedFile).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

pub const trust_file_name = "hooks-trust.json";
/// Current schema version written to `hooks-trust.json`.
pub const current_version: i64 = 2;
const max_file_bytes = 1024 * 1024;
const trace_mask_bytes: usize = 256;
/// The most entries each list in the trust file may hold.
pub const max_entries = 4096;

/// Outcome of `save`.
pub const SaveResult = struct { backed_up_v1: bool = false };
/// The mode bits that let the group or others write a file. A trust file that has any of them
/// is refused, and a profile hook file that has any of them is ignored, because someone else
/// could change what runs or what is trusted.
pub const group_or_other_write = 0o022;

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

/// Who owns a hook file, which decides whether its hooks also need the folder's trust. A file in the workspace is
/// repo content: anyone who can commit to the repo writes it. The person's own files live in their profile and home.
pub const Owner = enum { person, repo };

pub fn ownerOf(layer: hooks.config.Layer) Owner {
    return switch (layer) {
        .project => .repo,
        .profile, .workspace => .person,
    };
}

/// Whether the hooks of one hook file run now: approved and unchanged, never approved (or in a folder the person did
/// not trust), or changed since the person approved them.
pub const FileState = enum { runs, waits_for_trust, changed };

/// What one approval is for: a hook file, and, for the hooks that the profile file keeps for one workspace, that
/// workspace. Both strings are borrowed.
pub const Source = struct { path: []const u8, workspace: ?[]const u8 = null };

/// One approved hook source and the hash of its hooks when the person approved it. Owns its strings.
pub const Approval = struct { path: []u8, workspace: ?[]u8, hooks_sha256: HashHex };

/// One hook the person disabled for one workspace. Both strings are owned.
pub const Disabled = struct { workspace: []u8, id: []u8 };

/// Everything the trust file holds. Owns its memory; free it with deinit.
pub const Store = struct {
    /// Schema version of the loaded store (`current_version` for new stores).
    version: i64 = current_version,
    /// Real paths of the folders the person trusted.
    folders: collections.List([]u8) = .empty,
    approved: collections.List(Approval) = .empty,
    /// One entry per workspace and hook id.
    disabled: collections.List(Disabled) = .empty,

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
        return changed;
    }

    /// The hash the person approved for `source`, or null when they never approved it.
    pub fn approvalOf(self: *const Store, source: Source) ?HashHex {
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

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

/// Whether the hooks of one hook source run. A repo file's hooks need the folder's trust, and every file's hooks run
/// only while the hash the person approved is the hash of its hooks now. It reads nothing but its arguments, so every
/// check (at load, at each turn's refresh, and right before each hook starts) gives the same answer for the same facts.
pub fn decide(store: *const Store, owner: Owner, folder_trusted: bool, source: Source, hooks_sha256: Hash) FileState {
    if (store.version != current_version) return .waits_for_trust;
    if (owner == .repo and !folder_trusted) return .waits_for_trust;
    const approved = store.approvalOf(source) orelse return .waits_for_trust;
    const now = hex(hooks_sha256);
    return if (std.mem.eql(u8, &approved, &now)) .runs else .changed;
}

/// The hash of a hook file's hooks of `layer`: the id and the `hook.hash` of each, in file order. `hook.hash` leaves
/// the id out, since a hook with no id takes its id from it, so the id goes in here: `fx hook disable` names a hook by
/// its id, and a renamed hook must not slip past that. Each id is written after its length, so two hooks' ids cannot
/// run together. An edit elsewhere in the file, such as a key fx does not know, leaves the hash as it was, and any added, removed, renamed, or edited hook changes it.
pub fn hooksSha256(file_hooks: []const hooks.config.Hook, layer: hooks.config.Layer) Hash {
    var hasher = Sha256.init(.{});
    for (file_hooks) |*hook| {
        if (hook.layer != layer) continue;
        var id_len: [8]u8 = undefined;
        std.mem.writeInt(u64, &id_len, hook.id.len, .little);
        hasher.update(&id_len);
        hasher.update(hook.id);
        hasher.update(&hook.hash);
    }
    var out: Hash = undefined;
    hasher.final(&out);
    return out;
}

/// Why fx does not trust a folder as a whole: trusting the filesystem root, a parent of the home folder, or a folder
/// inside the profile would trust far more than one project.
pub const FolderRefusal = enum { filesystem_root, parent_of_home, inside_profile };

/// The refusal for `folder`, or null when the person may trust it. Every path is a real path; a trailing `/` is ignored.
pub fn folderRefusal(folder: []const u8, home: ?[]const u8, profile_root: ?[]const u8) ?FolderRefusal {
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

/// `folderRefusal` with the explicit home folder and active profile resolved to real paths, without reading the
/// process environment (safe on worker threads).
pub fn resolvedFolderRefusalInHome(alloc: std.mem.Allocator, home: ?[]const u8, folder: []const u8) std.mem.Allocator.Error!?FolderRefusal {
    const resolved_home = if (home) |text| try realpathOrSelf(alloc, text) else null;
    defer if (resolved_home) |text| alloc.free(text);
    const raw_profile = (try profile_paths.activeRoot(alloc, resolved_home)) orelse return folderRefusal(folder, resolved_home, null);
    defer alloc.free(raw_profile);
    const profile = io_mod.realpathAlloc(alloc, raw_profile) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A profile folder that does not exist yet resolves through its parent, so a symlinked home still matches.
        else => blk: {
            const parent = try realpathOrSelf(alloc, profile_paths.rootParent(resolved_home orelse ""));
            defer alloc.free(parent);
            break :blk try std.Io.Dir.path.join(alloc, &.{ parent, profile_paths.rootName() });
        },
    };
    defer alloc.free(profile);
    return folderRefusal(folder, resolved_home, profile);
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

fn openGrandparentDir(grandparent: []const u8, create: bool) !?io_mod.VerifiedDir {
    const io = io_mod.getIo();
    if (!std.Io.Dir.path.isAbsolute(grandparent)) return error.DurablePathUnsafe;
    const raw = std.Io.Dir.openDirAbsolute(io, grandparent, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return null;
            try std.Io.Dir.cwd().createDirPath(io, grandparent);
            break :blk try std.Io.Dir.openDirAbsolute(io, grandparent, .{ .iterate = true });
        },
        else => return err,
    };
    return .{ .dir = raw };
}

/// Opens the parent of `file_path`'s directory following symlinks (so a symlinked `$HOME` works), then opens the
/// leaf directory without following symlinks. On read (`create == false`), returns null if missing, preserves the
/// existing directory mode (allowing `0o755`), and rejects group/world-writable directories with `TrustFileUnsafe`
/// (matching `settings_store.zig`). On write (`create == true`), creates the directory if missing and enforces `0o700`.
fn openProfileDir(file_path: []const u8, create: bool) !?io_mod.VerifiedDir {
    if (!std.Io.Dir.path.isAbsolute(file_path) or std.mem.endsWith(u8, file_path, "/")) {
        return error.DurablePathUnsafe;
    }
    const profile_dir = std.Io.Dir.path.dirname(file_path) orelse return error.DurablePathUnsafe;
    const grandparent = std.Io.Dir.path.dirname(profile_dir) orelse return error.DurablePathUnsafe;
    const profile_name = std.Io.Dir.path.basename(profile_dir);
    if (profile_name.len == 0) return error.DurablePathUnsafe;

    var parent = (try openGrandparentDir(grandparent, create)) orelse return null;
    defer parent.close();

    if (create) {
        return try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent.dir, profile_name);
    }

    var dir = (try io_mod.openRealDirIfPresent(&parent, profile_name)) orelse return null;
    errdefer dir.close();
    const stat = try dir.dir.stat(io_mod.getIo());
    if (io_mod.othersCanWrite(stat.permissions)) return error.TrustFileUnsafe;
    return dir;
}

/// Opens (creating if needed) `<profile>/logs` as a verified `0o700` directory.
pub fn openLogsDir(home: []const u8) !io_mod.VerifiedDir {
    const grandparent = profile_paths.rootParent(home);
    var parent = (try openGrandparentDir(grandparent, true)) orelse return error.DurablePathUnsafe;
    defer parent.close();
    var profile = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent.dir, profile_paths.rootName());
    defer profile.close();
    return io_mod.openOrCreateVerifiedPrivateDir(&profile, "logs");
}

fn traceRefused(file_path: []const u8, comptime reason: []const u8) void {
    if (!debug_trace.isScopeEnabled("hooks")) return;
    var path_buf: [trace_mask_bytes]u8 = undefined;
    debug_trace.logf("hooks", "refused to read {s}: " ++ reason, .{
        text_utils.maskSecretsCutShortInto(trace_mask_bytes, &path_buf, file_path),
    });
}

/// Reads the trust file without taking a write lock (concurrent atomic renames yield either the old or new snapshot).
/// A missing file or missing parent folder is an empty version 2 store. A direct symlink, FIFO, or directory is
/// refused (`TrustFileNotRegular`). A group- or world-writable profile folder or trust file is refused
/// (`TrustFileUnsafe`) without mutating its mode.
pub fn load(alloc: std.mem.Allocator, file_path: []const u8) LoadError!Store {
    const io = io_mod.getIo();
    const started_ms = io_mod.awakeMilliTimestamp();
    var dir = (openProfileDir(file_path, false) catch |err| switch (err) {
        error.TrustFileUnsafe => {
            traceRefused(file_path, "group or others can write its folder");
            return error.TrustFileUnsafe;
        },
        error.DurablePathUnsafe => {
            traceRefused(file_path, "its folder is not a real directory");
            return error.TrustFileNotRegular;
        },
        else => return error.TrustFileUnreadable,
    }) orelse return Store{};
    defer dir.close();

    const leaf = std.Io.Dir.path.basename(file_path);
    if (leaf.len == 0) return error.TrustFileNotRegular;
    var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, leaf, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return Store{},
        error.DurablePathUnsafe => {
            traceRefused(file_path, "it is not a regular file");
            return error.TrustFileNotRegular;
        },
        else => return error.TrustFileUnreadable,
    };
    defer file.close(io);
    const stat = file.stat(io) catch return error.TrustFileUnreadable;

    if (io_mod.othersCanWrite(stat.permissions)) {
        traceRefused(file_path, "group or others can write it");
        return error.TrustFileUnsafe;
    }
    if (stat.size > max_file_bytes) return error.TrustFileInvalid;

    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TrustFileInvalid,
        else => return error.TrustFileUnreadable,
    };
    defer alloc.free(bytes);
    const store = try parse(alloc, bytes);
    if (debug_trace.isScopeEnabled("hooks")) {
        var path_buf: [trace_mask_bytes]u8 = undefined;
        const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
        debug_trace.logf("hooks", "loaded trust file {s} version={d} folders={d} approved={d} disabled={d} ms={d}", .{
            text_utils.maskSecretsCutShortInto(trace_mask_bytes, &path_buf, file_path),
            store.version,
            store.folders.items.len,
            store.approved.items.len,
            store.disabled.items.len,
            elapsed_ms,
        });
    }
    return store;
}

/// Reads the bytes of a trust file into a store. Bytes that are not a trust file fx wrote are `TrustFileInvalid`.
/// Version 1 returns an empty `Store{ .version = 1 }` so old bare-NUL approvals and unnamed-hook disabled ids await
/// re-trust and are dropped on the first upgrade write. Versions above `current_version` return an empty
/// `Store{ .version = version }` without parsing unknown body fields.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) (std.mem.Allocator.Error || error{TrustFileInvalid})!Store {
    if (json_depth.exceeds(bytes)) return error.TrustFileInvalid;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TrustFileInvalid,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.TrustFileInvalid;
    const root = parsed.value.object;
    const version = root.get("version") orelse return error.TrustFileInvalid;
    if (version != .integer or version.integer < 1) return error.TrustFileInvalid;
    if (version.integer != current_version) return Store{ .version = version.integer };

    var store = Store{};
    errdefer store.deinit(alloc);
    if (try listOf(root, "folders")) |items| {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(alloc);
        for (items) |item| {
            if (item != .string or item.string.len == 0) return error.TrustFileInvalid;
            const entry = try seen.getOrPut(alloc, item.string);
            if (entry.found_existing) continue;
            const copy = try alloc.dupe(u8, item.string);
            errdefer alloc.free(copy);
            try store.folders.append(alloc, copy);
        }
    }
    if (try listOf(root, "approved")) |items| {
        var seen: std.HashMapUnmanaged(Source, usize, SourceHashContext, std.hash_map.default_max_load_percentage) = .empty;
        defer seen.deinit(alloc);
        for (items) |item| {
            const parsed_approval = try parseApprovalItem(item);
            const entry = try seen.getOrPut(alloc, parsed_approval.source);
            if (entry.found_existing) {
                store.approved.items[entry.value_ptr.*].hooks_sha256 = parsed_approval.hooks_sha256;
                continue;
            }
            const index = store.approved.items.len;
            const path_copy = try alloc.dupe(u8, parsed_approval.source.path);
            errdefer alloc.free(path_copy);
            const workspace_copy = if (parsed_approval.source.workspace) |workspace| try alloc.dupe(u8, workspace) else null;
            errdefer if (workspace_copy) |copy| alloc.free(copy);
            try store.approved.append(alloc, .{
                .path = path_copy,
                .workspace = workspace_copy,
                .hooks_sha256 = parsed_approval.hooks_sha256,
            });
            entry.value_ptr.* = index;
        }
    }
    if (try listOf(root, "disabled")) |items| {
        var seen: std.HashMapUnmanaged(DisabledKey, void, DisabledHashContext, std.hash_map.default_max_load_percentage) = .empty;
        defer seen.deinit(alloc);
        for (items) |item| {
            if (item != .object) return error.TrustFileInvalid;
            const workspace = try stringField(item, "workspace");
            const id = try stringField(item, "id");
            const entry = try seen.getOrPut(alloc, .{ .workspace = workspace, .id = id });
            if (entry.found_existing) continue;
            const workspace_copy = try alloc.dupe(u8, workspace);
            errdefer alloc.free(workspace_copy);
            const id_copy = try alloc.dupe(u8, id);
            errdefer alloc.free(id_copy);
            try store.disabled.append(alloc, .{ .workspace = workspace_copy, .id = id_copy });
        }
    }
    return store;
}

fn updateLenPrefixed(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, bytes.len, .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

const SourceHashContext = struct {
    pub fn hash(_: SourceHashContext, key: Source) u64 {
        var hasher = std.hash.Wyhash.init(0);
        updateLenPrefixed(&hasher, key.path);
        if (key.workspace) |workspace| {
            hasher.update(&.{1});
            updateLenPrefixed(&hasher, workspace);
        } else {
            hasher.update(&.{0});
        }
        return hasher.final();
    }

    pub fn eql(_: SourceHashContext, a: Source, b: Source) bool {
        return std.mem.eql(u8, a.path, b.path) and optionalEql(a.workspace, b.workspace);
    }
};

const DisabledKey = struct { workspace: []const u8, id: []const u8 };

const DisabledHashContext = struct {
    pub fn hash(_: DisabledHashContext, key: DisabledKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        updateLenPrefixed(&hasher, key.workspace);
        updateLenPrefixed(&hasher, key.id);
        return hasher.final();
    }

    pub fn eql(_: DisabledHashContext, a: DisabledKey, b: DisabledKey) bool {
        return std.mem.eql(u8, a.workspace, b.workspace) and std.mem.eql(u8, a.id, b.id);
    }
};

const ParsedApproval = struct { source: Source, hooks_sha256: HashHex };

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

fn hashField(item: std.json.Value, key: []const u8) error{TrustFileInvalid}!Hash {
    const text = try stringField(item, key);
    if (text.len != hex_length) return error.TrustFileInvalid;
    var bytes: Hash = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return error.TrustFileInvalid;
    return bytes;
}

fn parseApprovalItem(item: std.json.Value) error{TrustFileInvalid}!ParsedApproval {
    if (item != .object) return error.TrustFileInvalid;
    const file_path = try stringField(item, "path");
    if (file_path.len == 0) return error.TrustFileInvalid;
    const bytes = try hashField(item, "hooks_sha256");
    var workspace: ?[]const u8 = null;
    if (item.object.get("workspace")) |value| {
        if (value != .string) return error.TrustFileInvalid;
        workspace = value.string;
    }
    return .{ .source = .{ .path = file_path, .workspace = workspace }, .hooks_sha256 = hex(bytes) };
}

/// A held write lock on a trust file or a run log, from `lockWriters`. `release` ends it.
pub const WriteLock = struct {
    inner: io_mod.TimedAdvisoryLock,

    pub fn release(self: WriteLock) void {
        var lock = self.inner;
        lock.release();
    }
};

fn awakeLockNow(_: ?*anyopaque) i64 {
    return io_mod.awakeMilliTimestamp();
}

/// Takes the exclusive lock that every writer of `file_path` holds from its read or check through its rewrite, using
/// the sibling `<file_path>.lock` (never renamed, never following symlinks, refusing FIFOs and hardlinks).
pub fn lockWriters(alloc: std.mem.Allocator, file_path: []const u8, wait_ms: u32) !WriteLock {
    return lockWritersCancellable(alloc, file_path, wait_ms, null);
}

/// Cancellable variant of `lockWriters` backed by `io.acquireTimedAdvisoryLock*WithOps` on the awake clock.
/// Maps `error.LockBusy` to `error.TrustFileBusy` and returns `error.Cancelled` when `cancel` fires.
fn lockWritersCancellable(
    alloc: std.mem.Allocator,
    file_path: []const u8,
    wait_ms: u64,
    cancel: ?*const std.atomic.Value(bool),
) !WriteLock {
    const leaf = std.Io.Dir.path.basename(file_path);
    if (leaf.len == 0) return error.DurablePathUnsafe;
    const lock_name = try fmt_rt.allocPrint(alloc, "{s}.lock", .{leaf});
    defer alloc.free(lock_name);

    var dir = (try openProfileDir(file_path, true)) orelse return error.DurablePathUnsafe;
    defer dir.close();

    const clamped_wait_ms: u64 = @min(wait_ms, std.math.maxInt(u32));
    const ops: io_mod.LockOps = .{ .now_ms = awakeLockNow };
    const inner = (if (cancel) |flag|
        io_mod.acquireTimedAdvisoryLockCancellableWithOps(&dir, lock_name, clamped_wait_ms, flag, ops)
    else
        io_mod.acquireTimedAdvisoryLockWithOps(&dir, lock_name, clamped_wait_ms, ops)) catch |err| switch (err) {
        error.LockBusy => return error.TrustFileBusy,
        else => return err,
    };
    return .{ .inner = inner };
}

/// The file whose lock `lockWriters` takes for the trust file at `file_path`: `<file_path>.lock`. Owned by `alloc`.
pub fn lockPath(alloc: std.mem.Allocator, file_path: []const u8) ![]u8 {
    return fmt_rt.allocPrint(alloc, "{s}.lock", .{file_path});
}

fn backupV1(alloc: std.mem.Allocator, dir: *io_mod.VerifiedDir, leaf: []const u8) !bool {
    const io = io_mod.getIo();
    const backup_name = try fmt_rt.allocPrint(alloc, "{s}.v1.bak", .{leaf});
    defer alloc.free(backup_name);

    const existing_backup: ?std.Io.File.Stat = io_mod.statFile(dir.dir, backup_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    if (existing_backup) |stat| {
        if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
        // Preserve an existing regular single-link backup so repeated saves never clobber the original v1 file.
        return false;
    }

    var src = io_mod.openExistingReadOnlyRegularFile(dir.dir, leaf, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer src.close(io);
    const src_stat = try src.stat(io);
    if (src_stat.kind != .file or src_stat.nlink != 1) return error.DurablePathUnsafe;
    if (src_stat.permissions.toMode() & 0o222 == 0) return error.AccessDenied;
    if (src_stat.size > max_file_bytes) return error.TrustFileTooLarge;

    const raw = io_mod.readFileToEnd(alloc, &src, max_file_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return error.TrustFileTooLarge,
        else => return err,
    };
    defer alloc.free(raw);
    try io_mod.durableReplaceVerified(alloc, dir, backup_name, raw);
    return true;
}

/// Validates version and size limits, backs up an on-disk version 1 file to `<file_path>.v1.bak` when upgrading,
/// and durably replaces `file_path` with version 2 JSON (mode `0o600`, rejecting symlinks and hardlinks).
/// The caller holds `lockWriters` for `file_path`.
pub fn save(alloc: std.mem.Allocator, file_path: []const u8, store: *const Store) !SaveResult {
    if (store.version > current_version) return error.TrustFileNewerVersion;
    if (store.folders.items.len > max_entries or
        store.approved.items.len > max_entries or
        store.disabled.items.len > max_entries)
    {
        return error.TrustFileTooManyEntries;
    }

    const text = try render(alloc, store);
    defer alloc.free(text);
    if (text.len > max_file_bytes) return error.TrustFileTooLarge;

    const leaf = std.Io.Dir.path.basename(file_path);
    if (leaf.len == 0) return error.DurablePathUnsafe;

    var dir = (try openProfileDir(file_path, true)) orelse return error.DurablePathUnsafe;
    defer dir.close();

    const backed_up = if (store.version == 1)
        try backupV1(alloc, &dir, leaf)
    else
        false;

    try io_mod.durableReplaceVerified(alloc, &dir, leaf, text);
    return .{ .backed_up_v1 = backed_up };
}

/// The store as the JSON text `save` writes. The caller owns the result.
pub fn render(alloc: std.mem.Allocator, store: *const Store) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    writeStore(&json, store) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeStore(json: *std.json.Stringify, store: *const Store) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("version");
    try json.write(current_version);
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
    try json.endObject();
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

/// Writes a fixture file that load accepts: mode 0600.
fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

/// A private (0700) temp profile folder and the trust file path inside it, for one test.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    profile_dir: []u8,
    file_path: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = io_mod.getIo();
        try tmp.dir.createDir(io, "profile", .fromMode(0o700));
        try tmp.dir.setFilePermissions(io, "profile", .fromMode(0o700), .{});
        const profile_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "profile");
        errdefer alloc.free(profile_dir);
        const file_path = try std.Io.Dir.path.join(alloc, &.{ profile_dir, trust_file_name });
        return .{ .tmp = tmp, .profile_dir = profile_dir, .file_path = file_path };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.file_path);
        alloc.free(self.profile_dir);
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
    try std.testing.expectEqual(SaveResult{ .backed_up_v1 = false }, try save(alloc, fixture.file_path, &store));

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

test "a v1 trust file loads empty with version 1, backs up to .v1.bak on upgrade, and drops old entries" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    const digest = hex(testHash(0x55));
    const old = try alloc.print(
        "{{\"version\":1,\"trusted\":[{{\"digest\":\"{s}\",\"label\":\"old\"}}],\"folders\":[\"/w\",\"/other\"],\"approved\":[{{\"path\":\"/other/.fx/hooks.json\",\"hooks_sha256\":\"{s}\"}}],\"disabled\":[{{\"workspace\":\"/w\",\"id\":\"lint\"}}]}}",
        .{ digest[0..], digest[0..] },
    );
    defer alloc.free(old);
    try writeFixture(alloc, fixture.file_path, old);

    var loaded = try load(alloc, fixture.file_path);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 1), loaded.version);
    try std.testing.expectEqual(@as(usize, 0), loaded.folders.items.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.approved.items.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.disabled.items.len);
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&loaded, .person, true, .{ .path = "/p/hooks.json" }, testHash(0x55)));

    _ = try loaded.trustFolder(alloc, "/w");
    _ = try loaded.approve(alloc, .{ .path = "/w/.fx/hooks.json" }, testHash(0x77));
    // Even with a freshly added approval, a version 1 store never executes hooks via decide.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&loaded, .repo, true, .{ .path = "/w/.fx/hooks.json" }, testHash(0x77)));

    try std.testing.expectEqual(SaveResult{ .backed_up_v1 = true }, try save(alloc, fixture.file_path, &loaded));
    const backup_path = try alloc.print("{s}.v1.bak", .{fixture.file_path});
    defer alloc.free(backup_path);
    {
        var bak = try std.Io.Dir.openFileAbsolute(io, backup_path, .{});
        defer bak.close(io);
        const bak_bytes = try io_mod.readFileToEnd(alloc, &bak, 4096);
        defer alloc.free(bak_bytes);
        try std.testing.expectEqualStrings(old, bak_bytes);
    }
    {
        var file = try std.Io.Dir.openFileAbsolute(io, fixture.file_path, .{});
        defer file.close(io);
        const raw = try io_mod.readFileToEnd(alloc, &file, 4096);
        defer alloc.free(raw);
        try std.testing.expect(std.mem.find(u8, raw, "\"version\":2") != null);
        try std.testing.expect(std.mem.find(u8, raw, "\"trusted\"") == null);
    }

    // Saving again with the same version 1 Store preserves the original .v1.bak instead of overwriting it.
    try std.testing.expectEqual(SaveResult{ .backed_up_v1 = false }, try save(alloc, fixture.file_path, &loaded));
    {
        var bak = try std.Io.Dir.openFileAbsolute(io, backup_path, .{});
        defer bak.close(io);
        const bak_bytes = try io_mod.readFileToEnd(alloc, &bak, 4096);
        defer alloc.free(bak_bytes);
        try std.testing.expectEqualStrings(old, bak_bytes);
    }

    var again = try load(alloc, fixture.file_path);
    defer again.deinit(alloc);
    try std.testing.expectEqual(current_version, again.version);
    try std.testing.expect(again.isFolderTrusted("/w"));
    try std.testing.expect(!again.isFolderTrusted("/other"));
    try std.testing.expect(again.approvalOf(.{ .path = "/w/.fx/hooks.json" }) != null);
    try std.testing.expectEqual(@as(?HashHex, null), again.approvalOf(.{ .path = "/other/.fx/hooks.json" }));
    try std.testing.expectEqual(@as(usize, 0), again.disabled.items.len);
}

test "a saved store reads back the same, so a store survives any number of saves" {
    const alloc = std.testing.allocator;
    const digest = hex(testHash(9));
    const text = try alloc.print(
        "{{\"version\":2,\"folders\":[\"/a\",\"/b\"],\"approved\":[{{\"path\":\"/a/.fx/hooks.json\",\"hooks_sha256\":\"{s}\"}},{{\"path\":\"/p\",\"workspace\":\"/a\",\"hooks_sha256\":\"{s}\"}}],\"disabled\":[{{\"workspace\":\"/a\",\"id\":\"x\"}}]}}",
        .{ digest[0..], digest[0..] },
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

test "a trust file that is not what fx wrote is refused, and newer versions load read-only" {
    const alloc = std.testing.allocator;
    const refused = [_][]const u8{
        "{not json}",
        "[]",
        "{\"folders\":[]}",
        "{\"version\":0}",
        "{\"version\":-1}",
        "{\"version\":1.5}",
        "{\"version\":\"2\"}",
        "{\"version\":null}",
        "{\"version\":2,\"folders\":\"/a\"}",
        "{\"version\":2,\"folders\":[\"\"]}",
        "{\"version\":2,\"folders\":[1]}",
        "{\"version\":2,\"approved\":[{\"path\":\"\"}]}",
        "{\"version\":2,\"approved\":[{\"path\":\"/a\"}]}",
        "{\"version\":2,\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"zz\"}]}",
        "{\"version\":2,\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"abab\"}]}",
        "{\"version\":2,\"approved\":[{\"path\":\"/a\",\"workspace\":7,\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}]}",
        "{\"version\":2,\"disabled\":\"lint\"}",
        "{\"version\":2,\"disabled\":[{\"workspace\":\"/w\"}]}",
    };
    for (refused) |text| {
        try std.testing.expectError(error.TrustFileInvalid, parse(alloc, text));
    }

    var deep: [(json_depth.max_depth + 1) * 2]u8 = undefined;
    @memset(deep[0 .. json_depth.max_depth + 1], '[');
    @memset(deep[json_depth.max_depth + 1 ..], ']');
    try std.testing.expectError(error.TrustFileInvalid, parse(alloc, &deep));

    // Version 3 loads empty without parsing unknown fields and refuses saves.
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const v3_raw = "{\"version\":3,\"folders\":123,\"future\":{\"a\":true}}";
    try writeFixture(alloc, fixture.file_path, v3_raw);
    var v3 = try load(alloc, fixture.file_path);
    defer v3.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 3), v3.version);
    try std.testing.expectEqual(@as(usize, 0), v3.folders.items.len);
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&v3, .person, true, .{ .path = "/p" }, testHash(1)));
    try std.testing.expectError(error.TrustFileNewerVersion, save(alloc, fixture.file_path, &v3));

    const io = io_mod.getIo();
    var kept = try std.Io.Dir.openFileAbsolute(io, fixture.file_path, .{});
    defer kept.close(io);
    const kept_bytes = try io_mod.readFileToEnd(alloc, &kept, 256);
    defer alloc.free(kept_bytes);
    try std.testing.expectEqualStrings(v3_raw, kept_bytes);
}

test "a trust file others can write is refused" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    try writeFixture(alloc, fixture.file_path, "{\"version\":2}");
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

test "symlinks, hardlinks, and writable profile dirs are refused without mutating modes or targets" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const root = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, ".");
    defer alloc.free(root);

    // 1. Symlinked trust file is refused on load and save.
    const outside = try std.Io.Dir.path.join(alloc, &.{ root, "outside.json" });
    defer alloc.free(outside);
    try writeFixture(alloc, outside, "{\"version\":2,\"folders\":[\"/work/app\"]}");
    try std.Io.Dir.cwd().symLink(io, outside, fixture.file_path, .{ .is_directory = false });
    try std.testing.expectError(error.TrustFileNotRegular, load(alloc, fixture.file_path));
    var store = Store{};
    defer store.deinit(alloc);
    try std.testing.expectError(error.DurablePathUnsafe, save(alloc, fixture.file_path, &store));
    try std.Io.Dir.deleteFileAbsolute(io, fixture.file_path);

    // 2. Hardlinked v1 trust file is refused on save before creating .v1.bak.
    const backup_path = try alloc.print("{s}.v1.bak", .{fixture.file_path});
    defer alloc.free(backup_path);
    try writeFixture(alloc, fixture.file_path, "{\"version\":1}");
    const alias_path = try std.Io.Dir.path.join(alloc, &.{ root, "alias.json" });
    defer alloc.free(alias_path);
    try std.Io.Dir.cwd().hardLink(fixture.file_path, std.Io.Dir.cwd(), alias_path, io, .{});
    var v1_store: Store = .{ .version = 1 };
    defer v1_store.deinit(alloc);
    try std.testing.expectError(error.DurablePathUnsafe, save(alloc, fixture.file_path, &v1_store));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, backup_path, .{}));
    try std.Io.Dir.deleteFileAbsolute(io, alias_path);

    // 3. Symlinked .v1.bak is refused on v1 upgrade without modifying hooks-trust.json.
    try std.Io.Dir.cwd().symLink(io, outside, backup_path, .{ .is_directory = false });
    try std.testing.expectError(error.DurablePathUnsafe, save(alloc, fixture.file_path, &v1_store));
    try std.Io.Dir.deleteFileAbsolute(io, backup_path);
    try std.Io.Dir.deleteFileAbsolute(io, fixture.file_path);

    // 4. 0755 profile dir loads without changing mode; 0775 is refused without changing mode.
    try std.Io.Dir.cwd().setFilePermissions(io, fixture.profile_dir, .fromMode(0o755), .{});
    {
        var loaded = try load(alloc, fixture.file_path);
        defer loaded.deinit(alloc);
        const st = try io_mod.statFile(std.Io.Dir.cwd(), fixture.profile_dir, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), st.permissions.toMode() & 0o777);
    }
    try std.Io.Dir.cwd().setFilePermissions(io, fixture.profile_dir, .fromMode(0o775), .{});
    try std.testing.expectError(error.TrustFileUnsafe, load(alloc, fixture.file_path));
    {
        const st = try io_mod.statFile(std.Io.Dir.cwd(), fixture.profile_dir, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o775), st.permissions.toMode() & 0o777);
    }
    try std.Io.Dir.cwd().setFilePermissions(io, fixture.profile_dir, .fromMode(0o700), .{});

    // 5. Symlinked profile leaf is refused, while a symlinked parent ($HOME) is allowed.
    const linked_profile = try std.Io.Dir.path.join(alloc, &.{ root, "profile-link" });
    defer alloc.free(linked_profile);
    try std.Io.Dir.cwd().symLink(io, fixture.profile_dir, linked_profile, .{ .is_directory = true });
    const via_profile_link = try std.Io.Dir.path.join(alloc, &.{ linked_profile, trust_file_name });
    defer alloc.free(via_profile_link);
    try std.testing.expectError(error.TrustFileNotRegular, load(alloc, via_profile_link));

    const home_link = try std.Io.Dir.path.join(alloc, &.{ root, "home-link" });
    defer alloc.free(home_link);
    const real_home = try std.Io.Dir.path.join(alloc, &.{ root, "real-home" });
    defer alloc.free(real_home);
    try std.Io.Dir.cwd().createDirPath(io, real_home);
    try std.Io.Dir.cwd().symLink(io, real_home, home_link, .{ .is_directory = true });
    const via_home_link = try std.Io.Dir.path.join(alloc, &.{ home_link, ".fx", trust_file_name });
    defer alloc.free(via_home_link);
    _ = try save(alloc, via_home_link, &store);
    var reloaded = try load(alloc, via_home_link);
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(current_version, reloaded.version);

    // 6. Dangling symlink at .lock does not create the target, and relative/root paths fail safely.
    const missing_lock_target = try std.Io.Dir.path.join(alloc, &.{ root, "must-not-exist" });
    defer alloc.free(missing_lock_target);
    const lock_file = try lockPath(alloc, fixture.file_path);
    defer alloc.free(lock_file);
    try std.Io.Dir.cwd().symLink(io, missing_lock_target, lock_file, .{ .is_directory = false });
    try std.testing.expectError(error.DurablePathUnsafe, lockWriters(alloc, fixture.file_path, 0));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, missing_lock_target, .{}));
    try std.testing.expectError(error.DurablePathUnsafe, openProfileDir("relative/hooks-trust.json", false));
    try std.testing.expectError(error.DurablePathUnsafe, openProfileDir("/hooks-trust.json", false));
}

test "save enforces max_entries and max_file_bytes before creating .v1.bak, and lock cancellation plus openLogsDir work" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const backup_path = try alloc.print("{s}.v1.bak", .{fixture.file_path});
    defer alloc.free(backup_path);
    try writeFixture(alloc, fixture.file_path, "{\"version\":1}");

    // Too many entries fails before creating .v1.bak.
    {
        var store: Store = .{ .version = 1 };
        defer store.deinit(alloc);
        try store.folders.ensureTotalCapacity(alloc, max_entries + 1);
        for (0..max_entries + 1) |_| {
            store.folders.appendAssumeCapacity(try alloc.dupe(u8, "/a"));
        }
        try std.testing.expectError(error.TrustFileTooManyEntries, save(alloc, fixture.file_path, &store));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, backup_path, .{}));
    }

    // Encoded size past 1 MiB fails before creating .v1.bak.
    {
        var store: Store = .{ .version = 1 };
        defer store.deinit(alloc);
        try store.folders.ensureUnusedCapacity(alloc, 1);
        const big = try alloc.alloc(u8, max_file_bytes + 16);
        @memset(big, 'x');
        store.folders.appendAssumeCapacity(big);
        try std.testing.expectError(error.TrustFileTooLarge, save(alloc, fixture.file_path, &store));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, backup_path, .{}));
    }

    // Cancellable lock returns error.Cancelled immediately when cancel is already set.
    const cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, lockWritersCancellable(alloc, fixture.file_path, std.math.maxInt(u64), &cancel));

    // openLogsDir creates missing grandparent, profile, and logs as 0700.
    const root = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, ".");
    defer alloc.free(root);
    const fresh_home = try std.Io.Dir.path.join(alloc, &.{ root, "nested", "home" });
    defer alloc.free(fresh_home);
    var logs_dir = try openLogsDir(fresh_home);
    defer logs_dir.close();
    const logs_stat = try logs_dir.dir.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), logs_stat.permissions.toMode() & 0o777);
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

test "a repo file's hooks run only in a trusted folder, and every file's hooks only while their approved hash holds" {
    const alloc = std.testing.allocator;
    var store = Store{};
    defer store.deinit(alloc);
    const repo: Source = .{ .path = "/work/app/.fx/hooks.json" };
    const own: Source = .{ .path = "/home/p/.fx/hooks.json" };

    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, false, repo, testHash(1)));
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, true, repo, testHash(1)));
    _ = try store.approve(alloc, repo, testHash(1));
    // An approval alone does not run a repo file's hooks: the folder must be trusted too.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .repo, false, repo, testHash(1)));
    try std.testing.expectEqual(FileState.runs, decide(&store, .repo, true, repo, testHash(1)));
    try std.testing.expectEqual(FileState.changed, decide(&store, .repo, true, repo, testHash(2)));

    // The person's own file needs no folder trust, only its approval.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .person, false, own, testHash(3)));
    _ = try store.approve(alloc, own, testHash(3));
    try std.testing.expectEqual(FileState.runs, decide(&store, .person, false, own, testHash(3)));
    try std.testing.expectEqual(FileState.changed, decide(&store, .person, false, own, testHash(4)));
    // The hooks the profile file keeps for one workspace are their own source.
    try std.testing.expectEqual(FileState.waits_for_trust, decide(&store, .person, false, .{ .path = own.path, .workspace = "/work/app" }, testHash(3)));
}

test "the repo layers need the folder's trust and the person's layers do not" {
    try std.testing.expectEqual(Owner.repo, ownerOf(.project));
    try std.testing.expectEqual(Owner.person, ownerOf(.profile));
    try std.testing.expectEqual(Owner.person, ownerOf(.workspace));
}

test "a hook file's hash follows its hooks of one layer, and not its other settings" {
    const alloc = std.testing.allocator;
    const guard = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    const with_model = "{\"model\":\"a\",\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    const edited = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./other.sh\"}]}]}}";
    const added = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"},{\"type\":\"command\",\"command\":\"true\"}]}]}}";
    const options: hooks.config.ParseOptions = .{ .layer = .project };

    var base = try hooks.config.parse(alloc, guard, options);
    defer base.deinit(alloc);
    var other_setting = try hooks.config.parse(alloc, with_model, options);
    defer other_setting.deinit(alloc);
    var changed = try hooks.config.parse(alloc, edited, options);
    defer changed.deinit(alloc);
    var more = try hooks.config.parse(alloc, added, options);
    defer more.deinit(alloc);

    const hash = hooksSha256(base.hooks, .project);
    try std.testing.expectEqualSlices(u8, &hash, &hooksSha256(other_setting.hooks, .project));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(changed.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(more.hooks, .project)));
    // Hooks of another layer in the same file do not count.
    try std.testing.expectEqualSlices(u8, &hooksSha256(&.{}, .profile), &hooksSha256(base.hooks, .profile));
}

test "a hook file's hash changes when a hook's id is renamed or removed, since fx hook disable names hooks by id" {
    const alloc = std.testing.allocator;
    const named = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"./guard.sh\"}]}]}}";
    const renamed = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard2\",\"command\":\"./guard.sh\"}]}]}}";
    const unnamed = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"./guard.sh\"}]}]}}";
    // The id moves from one hook to the other: the same set of ids, in a different order.
    const pair = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"a\",\"command\":\"x\"},{\"type\":\"command\",\"id\":\"b\",\"command\":\"y\"}]}]}}";
    const swapped = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"b\",\"command\":\"x\"},{\"type\":\"command\",\"id\":\"a\",\"command\":\"y\"}]}]}}";
    const options: hooks.config.ParseOptions = .{ .layer = .project };

    var base = try hooks.config.parse(alloc, named, options);
    defer base.deinit(alloc);
    var other_id = try hooks.config.parse(alloc, renamed, options);
    defer other_id.deinit(alloc);
    var no_id = try hooks.config.parse(alloc, unnamed, options);
    defer no_id.deinit(alloc);
    var first = try hooks.config.parse(alloc, pair, options);
    defer first.deinit(alloc);
    var second = try hooks.config.parse(alloc, swapped, options);
    defer second.deinit(alloc);

    const hash = hooksSha256(base.hooks, .project);
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(other_id.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hash, &hooksSha256(no_id.hooks, .project)));
    try std.testing.expect(!std.mem.eql(u8, &hooksSha256(first.hooks, .project), &hooksSha256(second.hooks, .project)));
    // The same file parsed again gives the same hash.
    var again = try hooks.config.parse(alloc, named, options);
    defer again.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &hash, &hooksSha256(again.hooks, .project));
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
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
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
        _ = try save(alloc, fixture.file_path, &store);
    }
    {
        const lock = try lockWriters(alloc, fixture.file_path, 1000);
        defer lock.release();
        var store = try load(alloc, fixture.file_path);
        defer store.deinit(alloc);
        try store.setDisabled(alloc, "/workspace", "guard", true);
        _ = try save(alloc, fixture.file_path, &store);
    }

    var final = try load(alloc, fixture.file_path);
    defer final.deinit(alloc);
    try std.testing.expect(final.isFolderTrusted("/workspace"));
    try std.testing.expect(final.isDisabled("/workspace", "guard"));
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
        _ = try save(alloc, fixture.file_path, &store);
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
    try std.testing.expectError(error.TrustFileNotRegular, load(alloc, parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", trust_file_name });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.TrustFileUnreadable, load(alloc, ancestor_blocked));
}

test "parse deduplicates 500 shared-prefix folders, last-wins approvals in place, and disabled entries quickly" {
    const alloc = std.testing.allocator;
    const unique_count: usize = 500;
    const prefix = "/Users/example/very/long/shared/workspace/prefix/segment/segment/segment/repo-";
    const h1 = hex(testHash(0x11));
    const h2 = hex(testHash(0x22));
    const h3 = hex(testHash(0x33));

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"version\":2,\"folders\":[");
    for (0..unique_count) |i| {
        if (i > 0) try w.writeByte(',');
        try fmt_rt.print(w, "\"{s}{d}\"", .{ prefix, i });
    }
    // Repeat the first 10 folders to confirm dedup preserves first-seen order.
    for (0..10) |i| {
        try fmt_rt.print(w, ",\"{s}{d}\"", .{ prefix, i });
    }
    try fmt_rt.print(
        w,
        "],\"approved\":[{{\"path\":\"/a\",\"hooks_sha256\":\"{s}\"}},{{\"path\":\"/a\",\"workspace\":\"/w\",\"hooks_sha256\":\"{s}\"}},{{\"path\":\"/a\",\"hooks_sha256\":\"{s}\"}},{{\"path\":\"/a\",\"workspace\":\"\",\"hooks_sha256\":\"{s}\"}}],\"disabled\":[{{\"workspace\":\"/w\",\"id\":\"h1\"}},{{\"workspace\":\"/w\",\"id\":\"h2\"}},{{\"workspace\":\"/w\",\"id\":\"h1\"}}]}}",
        .{ h1[0..], h2[0..], h3[0..], h1[0..] },
    );

    const started_ms = io_mod.awakeMilliTimestamp();
    var store = try parse(alloc, out.written());
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
    defer store.deinit(alloc);

    try std.testing.expect(elapsed_ms < 2000);
    try std.testing.expectEqual(unique_count, store.folders.items.len);
    try std.testing.expect(std.mem.endsWith(u8, store.folders.items[0], "repo-0"));
    try std.testing.expect(std.mem.endsWith(u8, store.folders.items[unique_count - 1], "repo-499"));

    try std.testing.expectEqual(@as(usize, 3), store.approved.items.len);
    try std.testing.expectEqual(@as(?[]u8, null), store.approved.items[0].workspace);
    try std.testing.expectEqualStrings(h3[0..], &store.approved.items[0].hooks_sha256);
    try std.testing.expectEqualStrings("/w", store.approved.items[1].workspace.?);
    try std.testing.expectEqualStrings("", store.approved.items[2].workspace.?);

    try std.testing.expectEqual(@as(usize, 2), store.disabled.items.len);
    try std.testing.expectEqualStrings("h1", store.disabled.items[0].id);
    try std.testing.expectEqualStrings("h2", store.disabled.items[1].id);
}
