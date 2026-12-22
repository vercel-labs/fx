//! Reads every hook file for one workspace into a snapshot, decides for each file whether its hooks run
//! (`trust.decide`), and tells whether any file it read has changed since.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("../workspace/pathing.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");

const max_file_bytes = 1024 * 1024;
const trace_mask_bytes: usize = 256;

/// The repo's own hook files, relative to the workspace root. Their hooks need the folder's trust, and
/// `fx hook untrust` forgets their approvals.
const project_hook_file = ".fx/hooks.json";
pub const repo_hook_files = [_][]const u8{project_hook_file};

/// Where to look. Borrowed for one call.
pub const Paths = struct {
    /// The user's home, or null when fx has none; then only the project file loads and nothing is trusted.
    home: ?[]const u8,
    workspace_root: []const u8,
};

/// What fx saw of one file, so a later check can tell whether it changed.
pub const Stamp = union(enum) {
    missing,
    present: struct { size: u64, mtime: i96, ctime: i96, inode: u64, device: u64 },
};

/// Which enabled hooks `Snapshot.runnableFiltered` includes when the trust file is neither refused nor newer.
pub const RunFilter = enum { all, trusted_and_changed, trusted_only };

/// One file the snapshot depends on. Owns `path`.
const Watched = struct { path: []u8, stamp: Stamp };

/// One problem fx found while loading. Owns its strings.
pub const Problem = struct { path: []u8, where: []u8, message: []u8 };

/// One hook source: the hooks that one file gives one layer. The profile file can be two sources, its own hooks and
/// the hooks it keeps for this workspace, so the person approves each one once. `path` is borrowed from the snapshot.
pub const HookFile = struct {
    path: []const u8,
    /// Index into `Snapshot.files`.
    file_index: usize,
    /// The layer the file is read as, which says how to parse it again.
    file_layer: hooks.config.Layer,
    /// The layer of this source's hooks: `file_layer`, or `workspace` for the profile file's hooks for this workspace.
    layer: hooks.config.Layer,
    hooks_sha256: trust.Hash,
    state: trust.FileState,

    pub fn owner(self: HookFile) trust.Owner {
        return trust.ownerOf(self.layer);
    }

    /// What the person's approval of this source is keyed by. Borrows from `self` and `workspace_root`.
    pub fn source(self: HookFile, workspace_root: []const u8) trust.Source {
        return .{ .path = self.path, .workspace = if (self.layer == .workspace) workspace_root else null };
    }
};

/// Everything fx read for one workspace. Owns its memory; free it with deinit.
pub const Snapshot = struct {
    /// The parsed files, in run order.
    files: []hooks.config.File = &.{},
    /// Every hook that may run, in run order, pointing into `files`.
    hooks: []*const hooks.config.Hook = &.{},
    /// Every hook source, in file order.
    hook_files: []HookFile = &.{},
    /// Parallel to `hooks`: the index in `hook_files` of each hook's source.
    hook_file_of: []usize = &.{},
    /// Parallel to `hooks`: whether the person disabled the hook for this workspace. A disabled hook never runs.
    disabled: []bool = &.{},
    /// Parallel to `hooks`: the path of the file each hook came from (borrowed from `watched`).
    sources: [][]const u8 = &.{},
    problems: []Problem = &.{},
    watched: []Watched = &.{},
    /// The workspace and home the files were read from. The check before each run reads the files again from them.
    workspace_root: []u8 = &.{},
    home: ?[]u8 = null,
    /// Whether the person trusted this workspace's folder, so its repo files' hooks may run.
    folder_trusted: bool = false,
    /// Set when the trust file was refused. No hook runs then, whatever the trust rule or the disabled list.
    trust_refused: bool = false,
    /// Set when the trust file uses schema version 1 and awaits re-trust upgrade to version 2.
    trust_v1_migrating: bool = false,
    /// Set when the trust file uses a schema version newer than `trust.current_version` (opened read-only).
    trust_newer_version: bool = false,

    /// Whether hook `index`'s source runs, waits for trust, or changed since the person approved it.
    pub fn stateOf(self: *const Snapshot, index: usize) trust.FileState {
        return self.hook_files[self.hook_file_of[index]].state;
    }

    pub fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        for (self.files) |*file| file.deinit(alloc);
        if (self.files.len > 0) alloc.free(self.files);
        if (self.hooks.len > 0) alloc.free(self.hooks);
        if (self.hook_files.len > 0) alloc.free(self.hook_files);
        if (self.hook_file_of.len > 0) alloc.free(self.hook_file_of);
        if (self.disabled.len > 0) alloc.free(self.disabled);
        if (self.workspace_root.len > 0) alloc.free(self.workspace_root);
        if (self.home) |text| alloc.free(text);
        if (self.sources.len > 0) alloc.free(self.sources);
        for (self.problems) |problem| {
            alloc.free(problem.path);
            alloc.free(problem.where);
            alloc.free(problem.message);
        }
        if (self.problems.len > 0) alloc.free(self.problems);
        for (self.watched) |entry| alloc.free(entry.path);
        if (self.watched.len > 0) alloc.free(self.watched);
        self.* = undefined;
    }

    /// The enabled hooks matching `filter`. A refused or newer-version trust file runs nothing because its disabled
    /// list cannot be read safely. The caller frees the returned slice (not the hooks).
    pub fn runnableFiltered(self: *const Snapshot, alloc: std.mem.Allocator, filter: RunFilter) std.mem.Allocator.Error![]*const hooks.config.Hook {
        var list: collections.List(*const hooks.config.Hook) = .empty;
        errdefer list.deinit(alloc);
        if (self.trust_refused or self.trust_newer_version) return list.toOwnedSlice(alloc);
        for (self.hooks, 0..) |hook, index| {
            if (self.disabled[index]) continue;
            switch (filter) {
                .all => {},
                .trusted_and_changed => if (self.stateOf(index) == .waits_for_trust) continue,
                .trusted_only => if (self.stateOf(index) != .runs) continue,
            }
            try list.append(alloc, hook);
        }
        return list.toOwnedSlice(alloc);
    }

    /// The hooks to run. With `trust_required`, the hooks whose source runs, and those whose approved source changed,
    /// so the check right before each start can deny for them (`Runtime` RunHost); a hook that waits for trust is
    /// left out. Otherwise all, as a person's `fx hook test` runs them. A refused or newer-version trust file or a
    /// disabled hook runs nothing either way.
    /// The caller frees the returned slice (not the hooks).
    pub fn runnable(self: *const Snapshot, alloc: std.mem.Allocator, trust_required: bool) std.mem.Allocator.Error![]*const hooks.config.Hook {
        return self.runnableFiltered(alloc, if (trust_required) .trusted_and_changed else .all);
    }

    /// How many enabled hooks are in `state`. Zero when the trust file was refused, since then nothing waits on trust.
    pub fn countInState(self: *const Snapshot, state: trust.FileState) usize {
        if (self.trust_refused) return 0;
        var count: usize = 0;
        for (self.disabled, 0..) |is_disabled, index| {
            if (!is_disabled and self.stateOf(index) == state) count += 1;
        }
        return count;
    }

    /// How many hooks the person disabled for this workspace.
    pub fn disabledCount(self: *const Snapshot) usize {
        var count: usize = 0;
        for (self.disabled) |is_disabled| {
            if (is_disabled) count += 1;
        }
        return count;
    }
};

/// How fx parses a file it reads as `file_layer`. The load and the check before each run parse the same way.
fn parseOptions(file_layer: hooks.config.Layer, workspace_root: []const u8) hooks.config.ParseOptions {
    return switch (file_layer) {
        .profile, .workspace => .{ .layer = .profile, .workspace_root = workspace_root },
        .project => .{ .layer = .project },
    };
}

/// Whether `a` and `b` name one file: equal strings, or paths that resolve to the same real path, as a symlink
/// makes them. A path that cannot be resolved names no file another path can share, so it is not the same.
fn samePath(alloc: std.mem.Allocator, a: []const u8, b: []const u8) std.mem.Allocator.Error!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = io_mod.realpathAlloc(alloc, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer alloc.free(real_a);
    const real_b = io_mod.realpathAlloc(alloc, b) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer alloc.free(real_b);
    return std.mem.eql(u8, real_a, real_b);
}

/// Reads every hook file for `paths`. Only running out of memory is an error;
/// every other problem is a `Problem` in the snapshot.
pub fn load(alloc: std.mem.Allocator, paths: Paths) std.mem.Allocator.Error!Snapshot {
    var builder: Builder = .{ .alloc = alloc, .paths = paths };
    errdefer builder.deinit();

    const profile_path: ?[]u8 = if (paths.home) |home|
        try profile_paths.rootPath(alloc, home, &.{"hooks.json"})
    else
        null;
    defer if (profile_path) |text| alloc.free(text);

    const project_path = try std.Io.Dir.path.join(alloc, &.{ paths.workspace_root, project_hook_file });
    defer alloc.free(project_path);

    if (profile_path) |text| try builder.readCandidate(text, .profile);
    const same_as_profile = if (profile_path) |text| try samePath(alloc, text, project_path) else false;
    if (!same_as_profile) {
        try builder.readCandidate(project_path, .project);
    } else {
        // Loaded once, as the profile file. Its own path is still watched, so a symlink that is replaced by a
        // separate project file reloads the hooks.
        _ = try builder.watch(project_path, statStamp(project_path) orelse .missing);
    }

    var store: trust.Store = .{};
    defer store.deinit(alloc);
    // A refused trust file stops every hook: its folders, approvals, and disabled list are unknown, and it may have
    // been tampered with.
    var trust_refused = false;
    var trust_refused_reason: ?[]const u8 = null;
    var trust_v1_migrating = false;
    var trust_newer_version = false;
    if (paths.home) |home| {
        const trust_file = try trust.path(alloc, home);
        defer alloc.free(trust_file);
        _ = try builder.watch(trust_file, statStamp(trust_file) orelse .missing);

        if (trust.load(alloc, trust_file)) |loaded| {
            store = loaded;
            if (store.version == 1) {
                trust_v1_migrating = true;
            } else if (store.version > trust.current_version) {
                trust_newer_version = true;
            }
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            trust_refused = true;
            trust_refused_reason = @errorName(err);
            switch (err) {
                error.OutOfMemory => unreachable,
                error.TrustFileUnsafe => try builder.problem(trust_file, "", "other users can write this file; fx runs no hook until you run chmod go-w on it"),
                error.TrustFileNotRegular => try builder.problem(trust_file, "", "this is not a regular file; fx runs no hook until you replace it with a file"),
                error.TrustFileInvalid => try builder.problem(trust_file, "", "is not a trust file fx wrote; fx runs no hook until you fix or remove it"),
                error.TrustFileUnreadable => try builder.problem(trust_file, "", "could not read this file; fx runs no hook until it can"),
            }
        }
    }

    try builder.collectSources();
    try builder.collectHooks();
    builder.folder_trusted = store.isFolderTrusted(paths.workspace_root);
    builder.markTrust(&store);
    try builder.markDisabled(&store);
    builder.trust_refused = trust_refused;
    builder.trust_v1_migrating = trust_v1_migrating;
    builder.trust_newer_version = trust_newer_version;
    if (debug_trace.isScopeEnabled("hooks")) {
        var ws_buf: [trace_mask_bytes]u8 = undefined;
        const masked_ws = text_utils.maskSecretsCutShortInto(trace_mask_bytes, &ws_buf, paths.workspace_root);
        if (trust_refused) {
            debug_trace.logf("hooks", "the trust file is refused, reason={s}, so no hook runs for {s}", .{
                trust_refused_reason orelse "unknown",
                masked_ws,
            });
        }
        debug_trace.logf("hooks", "loaded {d} hooks from {d} hook files for {s}: folder trusted={}, {d} problems", .{
            builder.hooks.items.len,
            builder.hook_files.items.len,
            masked_ws,
            builder.folder_trusted,
            builder.problems.items.len,
        });
    }

    return builder.finish();
}

/// The state of hook source `file_index` now, from its file and the trust file as they are on disk: the check right
/// before a hook starts (`tests/tla/hooks/FolderTrust.tla` CheckBeforeRun). A file whose hooks are not the snapshot's
/// any more, or that cannot be read now, counts as changed. When the trust file cannot be read, a source that was
/// `.runs` or `.changed` stays `.changed` (fail-closed) rather than downgrading to `.waits_for_trust`.
fn stateNow(alloc: std.mem.Allocator, snapshot: *const Snapshot, file_index: usize) std.mem.Allocator.Error!trust.FileState {
    return fileStateNow(alloc, snapshot, file_index, null);
}

/// Single trust-load check right before starting `snapshot.hooks[hook_index]`: re-hashes its source file, fails
/// closed on trust-file read errors or missing home, returns `.waits_for_trust` immediately when the hook is disabled
/// on disk, and otherwise returns `trust.decide`.
pub fn checkBeforeRun(alloc: std.mem.Allocator, snapshot: *const Snapshot, hook_index: usize) std.mem.Allocator.Error!trust.FileState {
    return fileStateNow(alloc, snapshot, snapshot.hook_file_of[hook_index], snapshot.hooks[hook_index].id);
}

fn fileStateNow(
    alloc: std.mem.Allocator,
    snapshot: *const Snapshot,
    file_index: usize,
    hook_id: ?[]const u8,
) std.mem.Allocator.Error!trust.FileState {
    const hook_file = snapshot.hook_files[file_index];
    const fail_closed: trust.FileState = if (hook_file.state != .waits_for_trust) .changed else .waits_for_trust;
    const now = (try hooksSha256Now(alloc, hook_file.path, hook_file.file_layer, hook_file.layer, snapshot.workspace_root)) orelse return .changed;
    // The snapshot's hooks are the ones that would start, so they must still be the file's hooks: an approval of the
    // file as it is now does not cover the older hooks this snapshot holds.
    if (!std.mem.eql(u8, &now, &hook_file.hooks_sha256)) return .changed;
    const home = snapshot.home orelse return fail_closed;
    const trust_file = try trust.path(alloc, home);
    defer alloc.free(trust_file);
    var store = trust.load(alloc, trust_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_closed,
    };
    defer store.deinit(alloc);
    if (store.version != trust.current_version) {
        debug_trace.logf("hooks", "event=trust_schema_changed expected={d} got={d}", .{ trust.current_version, store.version });
        return fail_closed;
    }
    if (hook_id) |id| {
        if (store.isDisabled(snapshot.workspace_root, id)) return .waits_for_trust;
    }
    const folder_trusted = store.isFolderTrusted(snapshot.workspace_root);
    return trust.decide(&store, hook_file.owner(), folder_trusted, hook_file.source(snapshot.workspace_root), now);
}

/// The hash of the hooks of `layer` in the file at `file_path` as it is now, read as `file_layer`. Null when the file
/// cannot be read as a hook file.
pub fn hooksSha256Now(
    alloc: std.mem.Allocator,
    file_path: []const u8,
    file_layer: hooks.config.Layer,
    layer: hooks.config.Layer,
    workspace_root: []const u8,
) std.mem.Allocator.Error!?trust.Hash {
    const bytes = switch (try readHookFile(alloc, file_path, file_layer == .profile)) {
        .bytes => |bytes| bytes,
        .missing, .refused, .failed => return null,
    };
    defer alloc.free(bytes);
    var parsed = try hooks.config.parse(alloc, bytes, parseOptions(file_layer, workspace_root));
    defer parsed.deinit(alloc);
    return trust.hooksSha256(parsed.hooks, layer);
}

/// What reading one hook file gave: its bytes (the caller frees them), no file, a file fx refuses with the reason,
/// or a read that failed.
const ReadResult = union(enum) {
    bytes: []u8,
    missing,
    refused: []const u8,
    failed: anyerror,
};

/// Reads a hook file if it is a regular file of at most `max_file_bytes`. With `check_mode`, a file that the group
/// or others can write is refused, because someone else could change what runs.
fn readHookFile(alloc: std.mem.Allocator, file_path: []const u8, check_mode: bool) std.mem.Allocator.Error!ReadResult {
    const io = io_mod.getIo();
    // Follow symlinks on hook config files (protected by SHA-256 trust), opening first so kind, size, and mode
    // checks inspect the opened descriptor instead of a separate pre-open stat.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), file_path, .follow) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.DurablePathUnsafe => return .{ .refused = "is not a regular file" },
        else => return .{ .failed = err },
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| return .{ .failed = err };
    if (stat.kind != .file) return .{ .refused = "is not a regular file" };
    if (stat.size > max_file_bytes) return .{ .refused = "is larger than 1 MiB; fx ignores it" };
    if (check_mode and stat.permissions.toMode() & trust.group_or_other_write != 0) {
        return .{ .refused = "other users can write this file; fx ignores it until you run chmod go-w on it" };
    }
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .refused = "is larger than 1 MiB; fx ignores it" },
        else => return .{ .failed = err },
    };
    return .{ .bytes = bytes };
}

/// A hook file's name as the person reads it: a file in the workspace by its path there, such as `.fx/hooks.json`,
/// and any other file in full, with `~/.fx` for the default profile. Allocated with `arena`, or borrowed from
/// `file_path`.
pub fn shownName(arena: std.mem.Allocator, file_path: []const u8, workspace_root: []const u8) std.mem.Allocator.Error![]const u8 {
    if (file_path.len > workspace_root.len + 1 and std.mem.startsWith(u8, file_path, workspace_root) and file_path[workspace_root.len] == '/') {
        return file_path[workspace_root.len + 1 ..];
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    profile_paths.writeDisplayText(&out.writer, file_path) catch return error.OutOfMemory;
    return out.written();
}

/// Whether any watched file changed since `snapshot` was read. It only stats files.
pub fn changed(snapshot: *const Snapshot) bool {
    for (snapshot.watched) |entry| {
        const now = statStamp(entry.path) orelse return true;
        switch (entry.stamp) {
            .missing => if (now != .missing) return true,
            .present => |before| {
                const after = switch (now) {
                    .missing => return true,
                    .present => |value| value,
                };
                if (after.size != before.size or
                    after.mtime != before.mtime or
                    after.ctime != before.ctime or
                    after.inode != before.inode or
                    after.device != before.device) return true;
            },
        }
    }
    return false;
}

/// One hook id and the file that claimed it.
const SeenId = struct { id: []const u8, path: []const u8 };

/// Collects the snapshot while the files are read, and owns it until finish.
const Builder = struct {
    alloc: std.mem.Allocator,
    paths: Paths,
    files: collections.List(hooks.config.File) = .empty,
    /// Parallel to `files`: the watched path each file came from.
    file_paths: collections.List([]const u8) = .empty,
    /// Parallel to `files`: the layer each file was read as.
    file_layers: collections.List(hooks.config.Layer) = .empty,
    hook_files: collections.List(HookFile) = .empty,
    hooks: collections.List(*const hooks.config.Hook) = .empty,
    hook_file_of: collections.List(usize) = .empty,
    /// Parallel to `hooks`: whether the person disabled each hook for this workspace.
    disabled: collections.List(bool) = .empty,
    sources: collections.List([]const u8) = .empty,
    problems: collections.List(Problem) = .empty,
    watched: collections.List(Watched) = .empty,
    folder_trusted: bool = false,
    trust_refused: bool = false,
    trust_v1_migrating: bool = false,
    trust_newer_version: bool = false,

    fn deinit(self: *Builder) void {
        const alloc = self.alloc;
        for (self.files.items) |*file| file.deinit(alloc);
        self.files.deinit(alloc);
        self.file_paths.deinit(alloc);
        self.file_layers.deinit(alloc);
        self.hook_files.deinit(alloc);
        self.hooks.deinit(alloc);
        self.hook_file_of.deinit(alloc);
        self.disabled.deinit(alloc);
        self.sources.deinit(alloc);
        for (self.problems.items) |entry| {
            alloc.free(entry.path);
            alloc.free(entry.where);
            alloc.free(entry.message);
        }
        self.problems.deinit(alloc);
        for (self.watched.items) |entry| alloc.free(entry.path);
        self.watched.deinit(alloc);
    }

    fn finish(self: *Builder) std.mem.Allocator.Error!Snapshot {
        var snapshot = Snapshot{
            .folder_trusted = self.folder_trusted,
            .trust_refused = self.trust_refused,
            .trust_v1_migrating = self.trust_v1_migrating,
            .trust_newer_version = self.trust_newer_version,
        };
        errdefer snapshot.deinit(self.alloc);
        snapshot.files = try self.files.toOwnedSlice(self.alloc);
        snapshot.hooks = try self.hooks.toOwnedSlice(self.alloc);
        snapshot.hook_files = try self.hook_files.toOwnedSlice(self.alloc);
        snapshot.hook_file_of = try self.hook_file_of.toOwnedSlice(self.alloc);
        snapshot.disabled = try self.disabled.toOwnedSlice(self.alloc);
        snapshot.sources = try self.sources.toOwnedSlice(self.alloc);
        snapshot.problems = try self.problems.toOwnedSlice(self.alloc);
        snapshot.watched = try self.watched.toOwnedSlice(self.alloc);
        snapshot.workspace_root = try self.alloc.dupe(u8, self.paths.workspace_root);
        snapshot.home = if (self.paths.home) |home| try self.alloc.dupe(u8, home) else null;
        // Borrowed paths only; the buffers have no owner after the file list is gone.
        self.file_paths.deinit(self.alloc);
        self.file_layers.deinit(self.alloc);
        return snapshot;
    }

    /// Records one candidate read as `file_layer`, and keeps the file when it parses.
    fn readCandidate(self: *Builder, file_path: []const u8, file_layer: hooks.config.Layer) std.mem.Allocator.Error!void {
        const watched_path = try self.watch(file_path, statStamp(file_path) orelse .missing);
        const bytes = switch (try readHookFile(self.alloc, file_path, file_layer == .profile)) {
            .bytes => |bytes| bytes,
            .missing => return,
            .refused => |message| {
                try self.problem(file_path, "", message);
                return;
            },
            .failed => |err| {
                try self.problemFormat(file_path, "", "could not read this file: {f}", .{error_words.of(err)});
                return;
            },
        };
        defer self.alloc.free(bytes);

        var parsed = try hooks.config.parse(self.alloc, bytes, parseOptions(file_layer, self.paths.workspace_root));
        var kept = false;
        defer if (!kept) parsed.deinit(self.alloc);
        for (parsed.diagnostics) |diagnostic| {
            // The engine keeps the error behind a problem; fx says it in words here.
            if (diagnostic.cause) |cause| {
                try self.problemFormat(file_path, diagnostic.where, "{s}: {f}", .{ diagnostic.message, error_words.of(cause) });
            } else {
                try self.problem(file_path, diagnostic.where, diagnostic.message);
            }
        }
        // The problems hold their own copies now; drop the file's.
        for (parsed.diagnostics) |diagnostic| {
            self.alloc.free(diagnostic.where);
            self.alloc.free(diagnostic.message);
        }
        if (parsed.diagnostics.len > 0) self.alloc.free(parsed.diagnostics);
        parsed.diagnostics = &.{};
        try self.files.append(self.alloc, parsed);
        kept = true;
        try self.file_paths.append(self.alloc, watched_path);
        try self.file_layers.append(self.alloc, file_layer);
    }

    /// Makes one hook source for each layer a file's hooks have, in the order the layers first appear, with the hash
    /// of that layer's hooks. Every parsed hook counts, even one skipped below for an id another file used.
    fn collectSources(self: *Builder) std.mem.Allocator.Error!void {
        for (self.files.items, 0..) |*file, file_index| {
            for (file.hooks) |*hook| {
                if (self.hookFileIndex(file_index, hook.layer) != null) continue;
                try self.hook_files.append(self.alloc, .{
                    .path = self.file_paths.items[file_index],
                    .file_index = file_index,
                    .file_layer = self.file_layers.items[file_index],
                    .layer = hook.layer,
                    .hooks_sha256 = trust.hooksSha256(file.hooks, hook.layer),
                    .state = .waits_for_trust,
                });
            }
        }
    }

    fn hookFileIndex(self: *const Builder, file_index: usize, layer: hooks.config.Layer) ?usize {
        for (self.hook_files.items, 0..) |hook_file, index| {
            if (hook_file.file_index == file_index and hook_file.layer == layer) return index;
        }
        return null;
    }

    /// Hooks whose id another file already used are skipped with a problem.
    fn collectHooks(self: *Builder) std.mem.Allocator.Error!void {
        var seen: collections.List(SeenId) = .empty;
        defer seen.deinit(self.alloc);

        for (self.files.items, 0..) |*file, file_index| {
            const file_path = self.file_paths.items[file_index];
            for (file.hooks) |*hook| {
                if (claimId(&seen, hook.id)) |earlier| {
                    try self.problemFormat(file_path, hook.where, "id \"{s}\" is also used in {s}; this hook is skipped", .{
                        hook.id,
                        earlier,
                    });
                    continue;
                }
                try seen.append(self.alloc, .{ .id = hook.id, .path = file_path });
                try self.hooks.append(self.alloc, hook);
                try self.sources.append(self.alloc, file_path);
                try self.hook_file_of.append(self.alloc, self.hookFileIndex(file_index, hook.layer).?);
            }
        }
    }

    /// Decides for every hook source whether its hooks run.
    fn markTrust(self: *Builder, store: *const trust.Store) void {
        for (self.hook_files.items) |*hook_file| {
            hook_file.state = trust.decide(store, hook_file.owner(), self.folder_trusted, hook_file.source(self.paths.workspace_root), hook_file.hooks_sha256);
        }
    }

    /// Records whether the person disabled each hook for this workspace. With no trust file read, nothing is disabled.
    fn markDisabled(self: *Builder, store: *const trust.Store) std.mem.Allocator.Error!void {
        for (self.hooks.items) |hook| {
            try self.disabled.append(self.alloc, store.isDisabled(self.paths.workspace_root, hook.id));
        }
    }

    /// Records one watched path once, and returns the stored copy of it.
    fn watch(self: *Builder, file_path: []const u8, stamp: Stamp) std.mem.Allocator.Error![]const u8 {
        for (self.watched.items) |entry| {
            if (std.mem.eql(u8, entry.path, file_path)) return entry.path;
        }
        const copy = try self.alloc.dupe(u8, file_path);
        errdefer self.alloc.free(copy);
        try self.watched.append(self.alloc, .{ .path = copy, .stamp = stamp });
        return copy;
    }

    fn problem(self: *Builder, file_path: []const u8, where: []const u8, message: []const u8) std.mem.Allocator.Error!void {
        const owned_path = try self.alloc.dupe(u8, file_path);
        errdefer self.alloc.free(owned_path);
        const owned_where = try self.alloc.dupe(u8, where);
        errdefer self.alloc.free(owned_where);
        const owned_message = try self.alloc.dupe(u8, message);
        errdefer self.alloc.free(owned_message);
        try self.problems.append(self.alloc, .{ .path = owned_path, .where = owned_where, .message = owned_message });
    }

    fn problemFormat(self: *Builder, file_path: []const u8, where: []const u8, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        const message = try self.alloc.print(fmt, args);
        defer self.alloc.free(message);
        try self.problem(file_path, where, message);
    }
};

/// Claims `id` for a file, or returns the first file that already claimed it.
fn claimId(seen: *collections.List(SeenId), id: []const u8) ?[]const u8 {
    for (seen.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.path;
    }
    return null;
}

fn stampOf(stat: std.Io.File.Stat, device: u64) Stamp {
    return .{ .present = .{
        .size = stat.size,
        .mtime = stat.mtime.nanoseconds,
        .ctime = stat.ctime.nanoseconds,
        .inode = @intCast(stat.inode),
        .device = device,
    } };
}

/// The stamp of `file_path` now, or null when it cannot be read for a reason
/// other than being missing.
fn statStamp(file_path: []const u8) ?Stamp {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return null,
    };
    const identity = pathing.pathIdentity(file_path) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return null,
    };
    return stampOf(stat, identity.device);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn writeProfile(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try fixture.tmp.dir.setFilePermissions(io_mod.getIo(), "home/.fx", .fromMode(0o700), .{});
    const file_path = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn writeProject(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const file_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

fn findProblem(snapshot: *const Snapshot, needle: []const u8) bool {
    for (snapshot.problems) |problem| {
        if (std.mem.find(u8, problem.message, needle) != null) return true;
    }
    return false;
}

test "nothing exists yet" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.problems.len);
    try std.testing.expectEqual(@as(usize, 3), snapshot.watched.len);
    for (snapshot.watched) |entry| {
        try std.testing.expect(entry.stamp == .missing);
    }
    try std.testing.expect(!changed(&snapshot));
}

test "a profile and a project file both load, in run order" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\"}]}]}}");

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.problems.len);
    try std.testing.expectEqual(hooks.EventName.pre_tool_use, snapshot.hooks[0].event);
    try std.testing.expectEqual(hooks.EventName.stop, snapshot.hooks[1].event);
    try std.testing.expectEqual(trust.FileState.waits_for_trust, snapshot.stateOf(0));
    try std.testing.expectEqual(trust.FileState.waits_for_trust, snapshot.stateOf(1));
    try std.testing.expectEqual(@as(usize, 2), snapshot.countInState(.waits_for_trust));
    try std.testing.expectEqual(@as(usize, 2), snapshot.hook_files.len);

    const all = try snapshot.runnable(alloc, false);
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);

    const trusted_only = try snapshot.runnable(alloc, true);
    defer alloc.free(trusted_only);
    try std.testing.expectEqual(@as(usize, 0), trusted_only.len);
}

/// Saves a trust file that trusts `folder` (when given) and approves each source with the hash of its hooks now.
fn approveAll(alloc: std.mem.Allocator, fixture: *const Fixture, folder: ?[]const u8) !void {
    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    var store = try trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    if (folder) |path| _ = try store.trustFolder(alloc, path);
    for (snapshot.hook_files) |hook_file| {
        _ = try store.approve(alloc, hook_file.source(fixture.workspace), hook_file.hooks_sha256);
    }
    _ = try trust.save(alloc, trust_file, &store);
}

const profile_hooks = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}]}}";
const project_hooks = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\"}]}]}}";

test "a repo file's hooks run only in a trusted folder, and the person's own file needs only its approval" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_hooks);
    try writeProject(alloc, &fixture, project_hooks);

    // Both files approved, but the folder is not trusted: only the person's own hook runs.
    try approveAll(alloc, &fixture, null);
    {
        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expect(!snapshot.folder_trusted);
        try std.testing.expectEqual(trust.FileState.runs, snapshot.stateOf(0));
        try std.testing.expectEqual(trust.FileState.waits_for_trust, snapshot.stateOf(1));
        const trusted_only = try snapshot.runnable(alloc, true);
        defer alloc.free(trusted_only);
        try std.testing.expectEqual(@as(usize, 1), trusted_only.len);
        try std.testing.expectEqual(snapshot.hooks[0], trusted_only[0]);
    }

    try approveAll(alloc, &fixture, fixture.workspace);
    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.folder_trusted);
    try std.testing.expectEqual(trust.FileState.runs, snapshot.stateOf(1));
    const all = try snapshot.runnable(alloc, true);
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
}

test "a hook file whose hooks changed since the approval reads as changed, before and after a reload" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, project_hooks);
    try approveAll(alloc, &fixture, fixture.workspace);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(trust.FileState.runs, snapshot.stateOf(0));
    try std.testing.expectEqual(trust.FileState.runs, try stateNow(alloc, &snapshot, 0));

    // The file changes after the snapshot. The check before a run reads it again and holds the hook at once.
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./other.sh\"}]}]}}");
    try std.testing.expect(changed(&snapshot));
    try std.testing.expectEqual(trust.FileState.changed, try stateNow(alloc, &snapshot, 0));

    var reloaded = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(trust.FileState.changed, reloaded.stateOf(0));
    try std.testing.expectEqual(@as(usize, 1), reloaded.countInState(.changed));
    // A changed hook stays in a run that needs trust, so the check right before its start denies for it.
    const runnable_now = try reloaded.runnable(alloc, true);
    defer alloc.free(runnable_now);
    try std.testing.expectEqual(@as(usize, 1), runnable_now.len);
}

test "the check before a run holds a hook once the folder's trust is taken back" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, project_hooks);
    try approveAll(alloc, &fixture, fixture.workspace);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(trust.FileState.runs, snapshot.stateOf(0));

    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    var store = try trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    _ = store.untrustFolder(alloc, fixture.workspace, &.{});
    _ = try trust.save(alloc, trust_file, &store);
    try std.testing.expectEqual(trust.FileState.waits_for_trust, try stateNow(alloc, &snapshot, 0));
}

test "the profile file's hooks for a workspace are a source of their own, apart from its own hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    const text = try alloc.print("{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"a\"}}]}}]}},\"workspaces\":{{\"{s}\":{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"b\"}}]}}]}}}}}}}}", .{fixture.workspace});
    defer alloc.free(text);
    try writeProfile(alloc, &fixture, text);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 2), snapshot.hook_files.len);
    try std.testing.expectEqual(hooks.config.Layer.profile, snapshot.hook_files[0].layer);
    try std.testing.expectEqual(hooks.config.Layer.workspace, snapshot.hook_files[1].layer);
    try std.testing.expectEqual(@as(?[]const u8, null), snapshot.hook_files[0].source(fixture.workspace).workspace);
    try std.testing.expectEqualStrings(fixture.workspace, snapshot.hook_files[1].source(fixture.workspace).workspace.?);
}

test "a profile file others can write is ignored" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}]}}");
    const profile_file = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(profile_file);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), profile_file, std.Io.File.Permissions.fromMode(0o664), .{});

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
    try std.testing.expect(std.mem.find(u8, snapshot.problems[0].message, "other users can write this file") != null);
}

test "a FIFO profile hook file is refused as not a regular file and no writer is waited for" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try fixture.tmp.dir.setFilePermissions(io_mod.getIo(), "home/.fx", .fromMode(0o700), .{});
    const file_path = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(file_path);
    const file_path_z = try alloc.dupeSentinel(u8, file_path, 0);
    defer alloc.free(file_path_z);
    try testing_fifo.makeFifo(file_path_z.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(file_path_z.ptr);
    defer guard.finish();

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectEqual(@as(usize, 0), snapshot.hooks.len);
    try std.testing.expect(findProblem(&snapshot, "is not a regular file"));
}

test "Claude Code settings files never load or get watched, even when the profile still asks for them" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.claude");
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.claude");
    const claude_hooks = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"bye\"}]}]}}";
    for ([_][]const u8{ fixture.home, fixture.workspace }) |root| {
        for ([_][]const u8{ ".claude/settings.json", ".claude/settings.local.json" }) |relative| {
            const settings = try std.Io.Dir.path.join(alloc, &.{ root, relative });
            defer alloc.free(settings);
            try writeFixture(alloc, settings, claude_hooks);
        }
    }

    try writeProfile(alloc, &fixture, "{\"claude_settings\":true}");
    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), snapshot.hooks.len);
    for (snapshot.watched) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.path, "/.claude/") == null);
    }
    // The person who set it learns why their Claude Code hooks stopped.
    try std.testing.expect(findProblem(&snapshot, "fx no longer reads Claude Code settings files"));
}

test "a home reached through a symlink loads each hook file once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "base/home/.fx");
    try tmp.dir.setFilePermissions(io_mod.getIo(), "base/home/.fx", .fromMode(0o700), .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "base/home");
    defer alloc.free(home);
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "base");
    defer alloc.free(base);
    const link = try std.Io.Dir.path.join(alloc, &.{ base, "link" });
    defer alloc.free(link);
    try tmp.dir.symLink(io_mod.getIo(), home, "base/link", .{ .is_directory = true });

    const profile_file = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(profile_file);
    try writeFixture(alloc, profile_file, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"home-stop\",\"command\":\"./stop.sh\"}]}]}}");

    // The profile reaches the home folder through the symlink, and the workspace is its real path, so the
    // project hooks.json is the profile's own file.
    var snapshot = try load(alloc, .{ .home = link, .workspace_root = home });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
    try std.testing.expectEqualStrings("home-stop", snapshot.hooks[0].id);
    try std.testing.expectEqual(@as(usize, 0), snapshot.problems.len);
}

test "an id another file used is skipped" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\",\"id\":\"same\"}]}]}}");
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\",\"id\":\"same\"}]}]}}");

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
    try std.testing.expectEqual(hooks.EventName.pre_tool_use, snapshot.hooks[0].event);
    try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
    try std.testing.expect(std.mem.find(u8, snapshot.problems[0].message, "is also used in") != null);
}

test "a matcher the matcher language does not know is a problem that names it, and its hook does not load" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"\\\\b\",\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]},{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./q.sh\"}]}]}}");

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
    try std.testing.expectEqualStrings("Bash", snapshot.hooks[0].matcher_text);
    try std.testing.expect(findProblem(&snapshot, "matcher \"\\b\" is not valid"));
}

test "creating or deleting a watched file counts as a change" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    var missing = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer missing.deinit(alloc);
    try std.testing.expect(!changed(&missing));

    try writeProfile(alloc, &fixture, "{}");
    try std.testing.expect(changed(&missing));

    var present = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer present.deinit(alloc);
    try std.testing.expect(!changed(&present));

    const profile_file = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(profile_file);
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), profile_file);
    try std.testing.expect(changed(&present));
}

test "a project hook file that links to the profile's is watched, so replacing the link reloads" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);

    // The project hooks.json is a link to the profile's file, so it loads once.
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"./guard.sh\"}]}]}}");
    const profile_file = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(profile_file);
    try fixture.tmp.dir.createDirPath(io, "workspace/.fx");
    try fixture.tmp.dir.symLink(io, profile_file, "workspace/.fx/hooks.json", .{});

    var linked = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer linked.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), linked.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), linked.problems.len);
    try std.testing.expect(!changed(&linked));

    // The link is replaced by a separate project file, and the profile file stays as it was.
    try fixture.tmp.dir.deleteFile(io, "workspace/.fx/hooks.json");
    const project_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(project_file);
    try writeFixture(alloc, project_file, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"project-stop\",\"command\":\"./stop.sh\"}]}]}}");
    try std.testing.expect(changed(&linked));
}

test "a trust file others can write trusts nothing" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}]}}");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try writeFixture(alloc, trust_file, "{\"version\":1,\"trusted\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), trust_file, std.Io.File.Permissions.fromMode(0o664), .{});

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
    try std.testing.expect(snapshot.stateOf(0) != .runs);
    try std.testing.expect(findProblem(&snapshot, "fx runs no hook"));
}

test "a trust path that is not a regular file trusts nothing and says so" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}]}}");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), trust_file);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
    try std.testing.expect(snapshot.stateOf(0) != .runs);
    try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
    try std.testing.expectEqualStrings(
        "this is not a regular file; fx runs no hook until you replace it with a file",
        snapshot.problems[0].message,
    );
}

test "a refused trust file stops every hook, whatever the trust rule" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\"}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\"}]}]}}");
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    try writeFixture(alloc, trust_file, "{\"version\":1,\"trusted\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), trust_file, std.Io.File.Permissions.fromMode(0o664), .{});

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
    try std.testing.expectEqualStrings(
        "other users can write this file; fx runs no hook until you run chmod go-w on it",
        snapshot.problems[0].message,
    );

    const open = try snapshot.runnable(alloc, false);
    defer alloc.free(open);
    try std.testing.expectEqual(@as(usize, 0), open.len);
    const trusted_only = try snapshot.runnable(alloc, true);
    defer alloc.free(trusted_only);
    try std.testing.expectEqual(@as(usize, 0), trusted_only.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.countInState(.waits_for_trust));
    // A refused file is its own state: the person disabled nothing, and the snapshot says so.
    try std.testing.expect(snapshot.trust_refused);
    try std.testing.expectEqual(@as(usize, 0), snapshot.disabledCount());
}

test "a hook disabled for this workspace never runs and does not wait for trust" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\",\"id\":\"lint\"}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\",\"id\":\"notes\"}]}]}}");

    var store = trust.Store{};
    defer store.deinit(alloc);
    try store.setDisabled(alloc, fixture.workspace, "lint", true);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    _ = try trust.save(alloc, trust_file, &store);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    // Both hooks are listed, and only the one the person disabled is marked.
    try std.testing.expectEqual(@as(usize, 2), snapshot.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.disabledCount());
    for (snapshot.hooks, snapshot.disabled) |hook, is_disabled| {
        try std.testing.expectEqual(std.mem.eql(u8, hook.id, "lint"), is_disabled);
    }

    // The disabled hook runs under neither trust rule. The other hook is untrusted, so it waits.
    const open = try snapshot.runnable(alloc, false);
    defer alloc.free(open);
    try std.testing.expectEqual(@as(usize, 1), open.len);
    try std.testing.expectEqualStrings("notes", open[0].id);
    const trusted_only = try snapshot.runnable(alloc, true);
    defer alloc.free(trusted_only);
    try std.testing.expectEqual(@as(usize, 0), trusted_only.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.countInState(.waits_for_trust));
}

test "problems from the hook files pass through" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Nope\":[]}}");
    const project_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(project_file);

    var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
    try std.testing.expectEqualStrings(project_file, snapshot.problems[0].path);
    try std.testing.expectEqualStrings("unknown event \"Nope\"", snapshot.problems[0].message);
}

test "a hook file that loops through links, or is not JSON, is a problem said in words" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        try fixture.tmp.dir.createDirPath(io, "workspace/.fx");
        try fixture.tmp.dir.symLink(io, "hooks.json", "workspace/.fx/hooks.json", .{});
        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
        try std.testing.expectEqualStrings("could not read this file: the path loops through links", snapshot.problems[0].message);
    }
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        try writeProject(alloc, &fixture, "{not json");
        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
        try std.testing.expectEqualStrings("not valid JSON: syntax error", snapshot.problems[0].message);
    }
}

test "hooks loader reports a problem when a candidate parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    // Missing candidate -> no hooks, no problems.
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), snapshot.hooks.len);
        try std.testing.expectEqual(@as(usize, 0), snapshot.problems.len);
    }

    // Present candidate -> loads hook with no problems.
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        try writeProject(alloc, &fixture, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./p.sh\",\"id\":\"ok\"}]}]}}");
        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.hooks.len);
        try std.testing.expectEqual(@as(usize, 0), snapshot.problems.len);
    }

    // Regular file in place of parent (`workspace/.fx`).
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        var file = try fixture.tmp.dir.createFile(io, "workspace/.fx", .{});
        file.close(io);
        const project_file = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
        defer alloc.free(project_file);

        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
        try std.testing.expectEqualStrings(project_file, snapshot.problems[0].path);
        try std.testing.expectEqualStrings("could not read this file: a part of the path is not a folder", snapshot.problems[0].message);
    }

    // Regular file in place of higher ancestor (`workspace` itself).
    {
        var fixture = try Fixture.init(alloc);
        defer fixture.deinit(alloc);
        var file = try fixture.tmp.dir.createFile(io, "blocked_workspace", .{});
        file.close(io);
        const blocked_ws = try io_mod.dirRealpathAlloc(alloc, fixture.tmp.dir, "blocked_workspace");
        defer alloc.free(blocked_ws);
        const project_file = try std.Io.Dir.path.join(alloc, &.{ blocked_ws, ".fx/hooks.json" });
        defer alloc.free(project_file);

        var snapshot = try load(alloc, .{ .home = fixture.home, .workspace_root = blocked_ws });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.problems.len);
        try std.testing.expectEqualStrings(project_file, snapshot.problems[0].path);
        try std.testing.expectEqualStrings("could not read this file: a part of the path is not a folder", snapshot.problems[0].message);
    }
}

test "statStamp returns null when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    // Missing -> .missing.
    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "hooks.json" });
    defer alloc.free(missing_path);
    try std.testing.expectEqual(@as(?Stamp, .missing), statStamp(missing_path));

    // Present -> .present.
    try tmp.dir.createDirPath(io, "present");
    const present_path = try std.Io.Dir.path.join(alloc, &.{ root, "present", "hooks.json" });
    defer alloc.free(present_path);
    try writeFixture(alloc, present_path, "{}");
    const present_stamp = statStamp(present_path) orelse return error.TestUnexpectedResult;
    try std.testing.expect(present_stamp == .present);

    // Regular file in place of parent or higher ancestor -> null.
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);
    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "hooks.json" });
    defer alloc.free(parent_blocked);
    try std.testing.expectEqual(@as(?Stamp, null), statStamp(parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "hooks.json" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectEqual(@as(?Stamp, null), statStamp(ancestor_blocked));
}

test "v1 and newer trust files set dedicated flags without refusing, and v3 skips all runnable hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try fixture.tmp.dir.setFilePermissions(io_mod.getIo(), "home/.fx", .fromMode(0o700), .{});
    try writeProject(alloc, &fixture, project_hooks);
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);

    try writeFixture(alloc, trust_file, "{\"version\":1,\"trusted\":[],\"folders\":[\"/Users/example\"]}");
    {
        var snap = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snap.deinit(alloc);
        try std.testing.expect(snap.trust_v1_migrating);
        try std.testing.expect(!snap.trust_newer_version);
        try std.testing.expect(!snap.trust_refused);
        try std.testing.expectEqual(trust.FileState.waits_for_trust, snap.stateOf(0));
    }

    try writeFixture(alloc, trust_file, "{\"version\":3,\"unknown\":{\"x\":1}}");
    {
        var snap = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
        defer snap.deinit(alloc);
        try std.testing.expect(!snap.trust_v1_migrating);
        try std.testing.expect(snap.trust_newer_version);
        try std.testing.expect(!snap.trust_refused);
        try std.testing.expectEqual(trust.FileState.waits_for_trust, snap.stateOf(0));
        const all = try snap.runnableFiltered(alloc, .all);
        defer alloc.free(all);
        try std.testing.expectEqual(@as(usize, 0), all.len);
    }
}

test "checkBeforeRun fails closed on corrupt trust file for runs and changed snapshots, and skips disabled hooks" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"./s.sh\"}]}]}}");
    try approveAll(alloc, &fixture, fixture.workspace);

    var runs_snap = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer runs_snap.deinit(alloc);
    try std.testing.expectEqual(trust.FileState.runs, runs_snap.stateOf(0));

    // Mid-turn disable causes checkBeforeRun to return .waits_for_trust immediately.
    const trust_file = try trust.path(alloc, fixture.home);
    defer alloc.free(trust_file);
    {
        var store = try trust.load(alloc, trust_file);
        defer store.deinit(alloc);
        try store.setDisabled(alloc, fixture.workspace, "guard", true);
        _ = try trust.save(alloc, trust_file, &store);
    }
    try std.testing.expectEqual(trust.FileState.waits_for_trust, try checkBeforeRun(alloc, &runs_snap, 0));

    // Mid-turn schema version changes (v2 -> v1 or v3) fail closed for runs/changed and stay non-blocking for waits_for_trust.
    for ([_][]const u8{ "{\"version\":1}", "{\"version\":3}" }) |raw| {
        try writeFixture(alloc, trust_file, raw);
        runs_snap.hook_files[0].state = .runs;
        try std.testing.expectEqual(trust.FileState.changed, try stateNow(alloc, &runs_snap, 0));
        try std.testing.expectEqual(trust.FileState.changed, try checkBeforeRun(alloc, &runs_snap, 0));
        runs_snap.hook_files[0].state = .changed;
        try std.testing.expectEqual(trust.FileState.changed, try checkBeforeRun(alloc, &runs_snap, 0));
        runs_snap.hook_files[0].state = .waits_for_trust;
        try std.testing.expectEqual(trust.FileState.waits_for_trust, try checkBeforeRun(alloc, &runs_snap, 0));
    }
    runs_snap.hook_files[0].state = .runs;

    // Corrupting the trust file fails closed to .changed for both .runs and .changed snapshots.
    try writeFixture(alloc, trust_file, "{corrupt");
    try std.testing.expectEqual(trust.FileState.changed, try stateNow(alloc, &runs_snap, 0));
    try std.testing.expectEqual(trust.FileState.changed, try checkBeforeRun(alloc, &runs_snap, 0));
    runs_snap.hook_files[0].state = .changed;
    try std.testing.expectEqual(trust.FileState.changed, try checkBeforeRun(alloc, &runs_snap, 0));
    runs_snap.hook_files[0].state = .waits_for_trust;
    try std.testing.expectEqual(trust.FileState.waits_for_trust, try checkBeforeRun(alloc, &runs_snap, 0));

    // Removing the trust file returns .waits_for_trust rather than .changed.
    runs_snap.hook_files[0].state = .runs;
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), trust_file);
    try std.testing.expectEqual(trust.FileState.waits_for_trust, try checkBeforeRun(alloc, &runs_snap, 0));
}

test "runnableFiltered separates all, trusted_and_changed, and trusted_only, and changed checks device" {
    const alloc = std.testing.allocator;
    var fixture = try Fixture.init(alloc);
    defer fixture.deinit(alloc);
    try writeProfile(alloc, &fixture, profile_hooks);
    try writeProject(alloc, &fixture, project_hooks);
    try approveAll(alloc, &fixture, fixture.workspace);

    // Edit project file so profile stays .runs and project becomes .changed.
    try writeProject(alloc, &fixture, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./other.sh\"}]}]}}");
    var snap = try load(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer snap.deinit(alloc);

    const trusted_only = try snap.runnableFiltered(alloc, .trusted_only);
    defer alloc.free(trusted_only);
    try std.testing.expectEqual(@as(usize, 1), trusted_only.len);
    const trusted_and_changed = try snap.runnableFiltered(alloc, .trusted_and_changed);
    defer alloc.free(trusted_and_changed);
    try std.testing.expectEqual(@as(usize, 2), trusted_and_changed.len);
    const all = try snap.runnableFiltered(alloc, .all);
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);

    try std.testing.expect(!changed(&snap));
    snap.watched[0].stamp.present.device ^= 1;
    try std.testing.expect(changed(&snap));
}
