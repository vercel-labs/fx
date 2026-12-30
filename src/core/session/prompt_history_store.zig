const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const session_codec = @import("session_codec.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const history_file = profile_paths.prompt_history_file_name;
const history_lock_file = "history.lock";
const lock_deadline_ms: u64 = 2000;
const default_scan_block_bytes: usize = 1024 * 1024;
const max_record_bytes: usize = 256 * 1024;
const compaction_threshold_bytes: u64 = 1024 * 1024;
const compaction_record_limit: usize = 1000;
const compaction_byte_limit: usize = 1024 * 1024;
const private_dir_permissions = std.Io.File.Permissions.fromMode(0o700);
const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

pub const LoadedPromptHistoryEntry = struct {
    text: []u8,
    timestamp_ms: i64 = 0,
};

pub const AppendOutcome = enum {
    appended,
    duplicate,
    record_too_large,
    compaction_stale,
    compaction_indeterminate,
};

const Scope = union(enum) {
    workspace: []const u8,
    session: []const u8,
};

const ParsedRecord = struct {
    timestamp_ms: i64,
    workspace_root: []u8,
    session_id: ?[]u8 = null,
    text: []u8,

    fn deinit(self: *ParsedRecord, alloc: Allocator) void {
        alloc.free(self.workspace_root);
        if (self.session_id) |id| alloc.free(id);
        alloc.free(self.text);
        self.* = undefined;
    }
};

const LineRead = struct {
    bytes: []u8,
    next_offset: u64,
};

pub const Store = struct {
    home_path: []u8,
    display_path: []u8,
    durable_home: ?io_mod.VerifiedDir = null,
    indeterminate: bool = false,
    scan_block_bytes: usize = default_scan_block_bytes,
    lock_ops: io_mod.LockOps = .{},
    fail_compaction_before_rename: bool = false,
    fail_clear_after_rename: bool = false,
    fail_layout_creation: bool = false,
    fail_private_mode: bool = false,
    fail_history_parent_sync: bool = false,

    pub fn initFromHome(alloc: Allocator, home_path: []const u8) !Store {
        const zio = io_mod.getIo();
        var home = try std.Io.Dir.openDirAbsolute(zio, profile_paths.rootParent(home_path), .{ .iterate = true });
        defer home.close(zio);

        var durable_home: ?io_mod.VerifiedDir = null;
        if (home.openDir(zio, profile_paths.rootName(), .{
            .iterate = true,
            .follow_symlinks = false,
        })) |dir| {
            errdefer dir.close(zio);
            const stat = try dir.stat(zio);
            if (stat.kind != .directory) return error.DurablePathUnsafe;
            durable_home = .{ .dir = dir };
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
            else => return err,
        }

        errdefer if (durable_home) |*dir| dir.close();

        const owned_home_path = try alloc.dupe(u8, home_path);
        errdefer alloc.free(owned_home_path);
        const display_path = try profile_paths.promptHistoryPath(alloc, home_path);

        return .{
            .home_path = owned_home_path,
            .display_path = display_path,
            .durable_home = durable_home,
        };
    }

    pub fn deinit(self: *Store, alloc: Allocator) void {
        if (self.durable_home) |*dir| dir.close();
        alloc.free(self.home_path);
        alloc.free(self.display_path);
        self.* = undefined;
    }

    pub fn append(
        self: *Store,
        alloc: Allocator,
        timestamp_ms: i64,
        workspace_root: []const u8,
        session_id: ?[]const u8,
        text: []const u8,
    ) !AppendOutcome {
        try validateWorkspaceRoot(workspace_root);
        if (session_id) |id| try validateSessionId(id);
        const line = try serializeRecord(alloc, timestamp_ms, workspace_root, session_id, text);
        defer alloc.free(line);
        if (line.len > max_record_bytes) return .record_too_large;

        try self.ensureWritable();
        var lock = self.acquireLock() catch |err| switch (err) {
            error.LockBusy => return error.PromptHistoryLockBusy,
            error.LockUnsupported => return error.PromptHistoryLockUnsupported,
            error.DirectorySyncFailed => return error.DurableLayoutFailed,
            else => return err,
        };
        defer lock.release();
        try self.resolveIndeterminate();

        var file = (try self.openHistory(true, true)).?;
        defer file.close(io_mod.getIo());
        try repairIncompleteTail(file);

        const boundary = try file.length(io_mod.getIo());
        const dedup_scope: Scope = if (session_id) |id|
            .{ .session = id }
        else
            .{ .workspace = workspace_root };
        const latest = try self.loadRecentAtBoundary(
            alloc,
            dedup_scope,
            1,
            boundary,
        );
        defer freeLoadedEntries(alloc, latest);
        if (latest.len == 1 and std.mem.eql(u8, latest[0].text, text)) {
            return .duplicate;
        }

        try file.writePositionalAll(io_mod.getIo(), line, boundary);
        file.sync(io_mod.getIo()) catch return error.PromptHistoryWriteFailed;
        const committed_length = boundary + line.len;
        if (committed_length <= compaction_threshold_bytes) return .appended;

        self.compact(alloc) catch |err| switch (err) {
            error.PromptHistoryCompactionStale => return .compaction_stale,
            error.PromptHistoryCommitIndeterminate => return .compaction_indeterminate,
            else => return .compaction_stale,
        };
        return .appended;
    }

    pub fn loadRecentForWorkspace(
        self: *Store,
        alloc: Allocator,
        workspace_root: []const u8,
        limit: usize,
    ) ![]LoadedPromptHistoryEntry {
        try validateWorkspaceRoot(workspace_root);
        return self.loadRecentForScope(alloc, .{ .workspace = workspace_root }, limit);
    }

    pub fn loadRecentForSession(
        self: *Store,
        alloc: Allocator,
        session_id: []const u8,
        limit: usize,
    ) ![]LoadedPromptHistoryEntry {
        try validateSessionId(session_id);
        return self.loadRecentForScope(alloc, .{ .session = session_id }, limit);
    }

    noinline fn loadRecentForScope(
        self: *Store,
        alloc: Allocator,
        scope: Scope,
        limit: usize,
    ) ![]LoadedPromptHistoryEntry {
        try self.resolveIndeterminate();
        if (limit == 0) return alloc.alloc(LoadedPromptHistoryEntry, 0);
        var file = (try self.openHistory(false, false)) orelse
            return alloc.alloc(LoadedPromptHistoryEntry, 0);
        defer file.close(io_mod.getIo());
        const boundary = try file.length(io_mod.getIo());
        return self.loadRecentFromFile(alloc, file, scope, limit, boundary);
    }

    pub fn clearWorkspace(
        self: *Store,
        alloc: Allocator,
        workspace_root: []const u8,
    ) !void {
        try validateWorkspaceRoot(workspace_root);
        if (self.durable_home == null) return;
        var probe = (try self.openHistory(false, false)) orelse return;
        probe.close(io_mod.getIo());

        try self.ensureWritable();
        var lock = self.acquireLock() catch |err| switch (err) {
            error.LockBusy => return error.PromptHistoryLockBusy,
            error.LockUnsupported => return error.PromptHistoryLockUnsupported,
            error.DirectorySyncFailed => return error.DurableLayoutFailed,
            else => return err,
        };
        defer lock.release();
        try self.resolveIndeterminate();

        var file = (try self.openHistory(false, false)) orelse return;
        defer file.close(io_mod.getIo());
        const length = try file.length(io_mod.getIo());
        const replacement = try filterOtherWorkspaceRecords(
            alloc,
            file,
            length,
            workspace_root,
        );
        defer alloc.free(replacement);

        const ops = if (self.fail_clear_after_rename)
            io_mod.DurableOps{ .sync_dir = failParentSync }
        else
            io_mod.DurableOps{};
        io_mod.durableReplaceVerifiedWithOps(
            alloc,
            &self.durable_home.?,
            history_file,
            replacement,
            ops,
        ) catch |err| switch (err) {
            error.DurableReplacePostRenameFailed => {
                self.indeterminate = true;
                return error.PromptHistoryCommitIndeterminate;
            },
            error.DurableReplacePreRenameFailed => return error.PromptHistoryWriteFailed,
            else => return err,
        };
    }

    pub fn displayPath(self: *const Store) []const u8 {
        return self.display_path;
    }

    fn ensureWritable(self: *Store) !void {
        if (self.fail_private_mode) return error.PrivateStatePermissionsUnsupported;
        if (self.durable_home == null) {
            if (self.fail_layout_creation) return error.DurableLayoutFailed;
            const zio = io_mod.getIo();
            var home = io_mod.VerifiedDir{
                .dir = std.Io.Dir.openDirAbsolute(zio, profile_paths.rootParent(self.home_path), .{
                    .iterate = true,
                }) catch return error.DurableLayoutFailed,
            };
            defer home.close();
            self.durable_home = io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName()) catch |err| switch (err) {
                error.PrivateStatePermissionsUnsupported, error.DurablePathUnsafe => return err,
                else => return error.DurableLayoutFailed,
            };
        }

        self.durable_home.?.dir.setPermissions(
            io_mod.getIo(),
            private_dir_permissions,
        ) catch return error.PrivateStatePermissionsUnsupported;
        const stat = try self.durable_home.?.dir.stat(io_mod.getIo());
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        if (stat.permissions.toMode() & 0o777 != 0o700) {
            return error.PrivateStatePermissionsUnsupported;
        }
    }

    fn acquireLock(self: *Store) !io_mod.TimedAdvisoryLock {
        return io_mod.acquireTimedAdvisoryLockWithOps(
            &self.durable_home.?,
            history_lock_file,
            lock_deadline_ms,
            self.lock_ops,
        );
    }

    fn openHistory(
        self: *Store,
        writable: bool,
        create: bool,
    ) !?std.Io.File {
        if (self.durable_home == null) return null;
        const zio = io_mod.getIo();
        var created = false;
        // The read-only open goes through the regular-file helper, which refuses a FIFO without waiting for a writer.
        var file = (if (writable) self.durable_home.?.dir.openFile(zio, history_file, .{
            .mode = .read_write,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) else io_mod.openExistingReadOnlyRegularFile(self.durable_home.?.dir, history_file, .no_follow)) catch |err| switch (err) {
            error.FileNotFound => create: {
                if (!create) return null;
                const new_file = self.durable_home.?.dir.createFile(zio, history_file, .{
                    .read = true,
                    .truncate = false,
                    .exclusive = true,
                    .permissions = private_file_permissions,
                    .resolve_beneath = true,
                }) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => return self.openHistory(writable, false),
                    else => return create_err,
                };
                created = true;
                break :create new_file;
            },
            error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
            else => return err,
        };
        errdefer file.close(zio);

        const initial = try file.stat(zio);
        if (initial.kind != .file or initial.nlink != 1) return error.DurablePathUnsafe;
        if (writable) {
            file.setPermissions(zio, private_file_permissions) catch {
                return error.PrivateStatePermissionsUnsupported;
            };
        }
        const verified = if (writable) try file.stat(zio) else initial;
        if (verified.permissions.toMode() & 0o777 != 0o600) {
            return error.PrivateStatePermissionsUnsupported;
        }
        if (created) {
            if (self.fail_history_parent_sync) {
                return error.DurableLayoutFailed;
            }
            io_mod.syncVerifiedDir(self.durable_home.?.dir) catch {
                return error.DurableLayoutFailed;
            };
        }
        return file;
    }

    fn resolveIndeterminate(self: *Store) !void {
        if (!self.indeterminate) return;
        var file = (try self.openHistory(true, false)) orelse
            return error.PromptHistoryWriteFailed;
        defer file.close(io_mod.getIo());
        const length = try file.length(io_mod.getIo());
        if (length > 0) {
            var trailing: [1]u8 = undefined;
            const count = try file.readPositionalAll(
                io_mod.getIo(),
                &trailing,
                length - 1,
            );
            if (count != 1 or trailing[0] != '\n') {
                return error.PromptHistoryWriteFailed;
            }
        }
        self.indeterminate = false;
    }

    fn compact(self: *Store, alloc: Allocator) !void {
        if (self.fail_compaction_before_rename) {
            return error.PromptHistoryCompactionStale;
        }
        var file = (try self.openHistory(false, false)) orelse return;
        defer file.close(io_mod.getIo());
        const length = try file.length(io_mod.getIo());
        const replacement = try compactRecords(alloc, file, length);
        defer alloc.free(replacement);

        io_mod.durableReplaceVerified(
            alloc,
            &self.durable_home.?,
            history_file,
            replacement,
        ) catch |err| switch (err) {
            error.DurableReplacePostRenameFailed => {
                self.indeterminate = true;
                return error.PromptHistoryCommitIndeterminate;
            },
            error.DurableReplacePreRenameFailed => return error.PromptHistoryCompactionStale,
            else => return err,
        };
    }

    fn loadRecentAtBoundary(
        self: *Store,
        alloc: Allocator,
        scope: Scope,
        limit: usize,
        boundary: u64,
    ) ![]LoadedPromptHistoryEntry {
        var file = (try self.openHistory(false, false)) orelse
            return alloc.alloc(LoadedPromptHistoryEntry, 0);
        defer file.close(io_mod.getIo());
        return self.loadRecentFromFile(
            alloc,
            file,
            scope,
            limit,
            boundary,
        );
    }

    fn loadRecentFromFile(
        self: *Store,
        alloc: Allocator,
        file: std.Io.File,
        scope: Scope,
        limit: usize,
        requested_boundary: u64,
    ) ![]LoadedPromptHistoryEntry {
        const length = try file.length(io_mod.getIo());
        const boundary = @min(length, requested_boundary);
        if (boundary == 0 or limit == 0) {
            return alloc.alloc(LoadedPromptHistoryEntry, 0);
        }

        var last: [1]u8 = undefined;
        const last_count = try file.readPositionalAll(
            io_mod.getIo(),
            &last,
            boundary - 1,
        );
        var ignore_incomplete_tail = last_count != 1 or last[0] != '\n';
        var entries: collections.List(LoadedPromptHistoryEntry) = .empty;
        errdefer {
            for (entries.items) |entry| alloc.free(entry.text);
            entries.deinit(alloc);
        }
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(alloc);
        var pending_oversized = false;
        var cursor = boundary;

        while (cursor > 0 and entries.items.len < limit) {
            const block_len_u64 = @min(
                cursor,
                @as(u64, @intCast(self.scan_block_bytes)),
            );
            const start = cursor - block_len_u64;
            const block_len: usize = @intCast(block_len_u64);
            const block = try alloc.alloc(u8, block_len);
            defer alloc.free(block);
            const count = try file.readPositionalAll(
                io_mod.getIo(),
                block,
                start,
            );
            if (count != block_len) return error.PromptHistoryWriteFailed;

            var segment_end = count;
            var index = count;
            while (index > 0 and entries.items.len < limit) {
                index -= 1;
                if (block[index] != '\n') continue;
                const piece = block[index + 1 .. segment_end];
                if (ignore_incomplete_tail) {
                    ignore_incomplete_tail = false;
                    pending.clearRetainingCapacity();
                    pending_oversized = false;
                } else {
                    try processReverseLine(
                        alloc,
                        piece,
                        &pending,
                        pending_oversized,
                        scope,
                        limit,
                        &entries,
                    );
                    pending.clearRetainingCapacity();
                    pending_oversized = false;
                }
                segment_end = index;
            }

            if (!ignore_incomplete_tail and segment_end > 0) {
                if (pending_oversized or
                    segment_end + pending.items.len + 1 > max_record_bytes)
                {
                    pending.clearRetainingCapacity();
                    pending_oversized = true;
                } else {
                    try pending.insertSlice(alloc, 0, block[0..segment_end]);
                }
            }
            cursor = start;
        }

        if (cursor == 0 and !ignore_incomplete_tail and
            !pending_oversized and pending.items.len > 0 and
            entries.items.len < limit)
        {
            try processCompleteLine(
                alloc,
                pending.items,
                scope,
                &entries,
            );
        }

        std.mem.reverse(LoadedPromptHistoryEntry, entries.items);
        return entries.toOwnedSlice(alloc);
    }

    fn setScanBlockBytesForTest(self: *Store, bytes: usize) void {
        self.scan_block_bytes = @max(bytes, 1);
    }

    fn historyLengthForTest(self: *Store) !u64 {
        var file = (try self.openHistory(false, false)) orelse
            return error.FileNotFound;
        defer file.close(io_mod.getIo());
        return file.length(io_mod.getIo());
    }

    fn loadRecentAtBoundaryForTest(
        self: *Store,
        alloc: Allocator,
        workspace_root: []const u8,
        limit: usize,
        boundary: u64,
    ) ![]LoadedPromptHistoryEntry {
        return self.loadRecentAtBoundary(
            alloc,
            .{ .workspace = workspace_root },
            limit,
            boundary,
        );
    }

    fn validRecordCountForTest(self: *Store) !usize {
        var file = (try self.openHistory(false, false)) orelse return 0;
        defer file.close(io_mod.getIo());
        const length = try file.length(io_mod.getIo());
        var offset: u64 = 0;
        var count: usize = 0;
        while (try readLineAt(std.testing.allocator, file, offset, length)) |line| {
            defer std.testing.allocator.free(line.bytes);
            offset = line.next_offset;
            var record = parseRecord(std.testing.allocator, line.bytes[0 .. line.bytes.len - 1]) catch continue;
            record.deinit(std.testing.allocator);
            count += 1;
        }
        return count;
    }

    pub fn setLockOpsForTest(self: *Store, ops: io_mod.LockOps) void {
        self.lock_ops = ops;
    }

    pub fn clearTestControls(self: *Store) void {
        self.lock_ops = .{};
        self.fail_compaction_before_rename = false;
        self.fail_clear_after_rename = false;
        self.fail_layout_creation = false;
        self.fail_private_mode = false;
        self.fail_history_parent_sync = false;
    }

    fn failCompactionBeforeRenameForTest(self: *Store) void {
        self.fail_compaction_before_rename = true;
    }

    fn failClearAfterRenameForTest(self: *Store) void {
        self.fail_clear_after_rename = true;
    }

    fn clearFailureControlsForTest(self: *Store) void {
        self.clearTestControls();
    }

    fn failLayoutCreationForTest(self: *Store) void {
        self.fail_layout_creation = true;
        self.fail_private_mode = false;
    }

    fn failPrivateModeForTest(self: *Store) void {
        self.fail_layout_creation = false;
        self.fail_private_mode = true;
    }

    fn failHistoryParentSyncForTest(self: *Store) void {
        self.fail_history_parent_sync = true;
    }
};

pub fn freeLoadedEntries(
    alloc: Allocator,
    entries: []LoadedPromptHistoryEntry,
) void {
    for (entries) |entry| alloc.free(entry.text);
    alloc.free(entries);
}

fn failParentSync(_: ?*anyopaque, _: std.Io.Dir) anyerror!void {
    return error.InjectedParentSyncFailure;
}

fn validateWorkspaceRoot(workspace_root: []const u8) !void {
    if (workspace_root.len == 0 or workspace_root.len > std.Io.Dir.max_path_bytes) {
        return error.InvalidDurableField;
    }
    if (!std.Io.Dir.path.isAbsolute(workspace_root) or
        !std.unicode.utf8ValidateSlice(workspace_root))
    {
        return error.InvalidDurableField;
    }
}

fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > 255 or session_id[0] == '.') {
        return error.InvalidDurableField;
    }
    for (session_id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') {
            return error.InvalidDurableField;
        }
    }
}

fn serializeRecord(
    alloc: Allocator,
    timestamp_ms: i64,
    workspace_root: []const u8,
    session_id: ?[]const u8,
    text: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"schema_version\":1,\"timestamp_ms\":");
    try fmt_rt.print(&out.writer, "{d}", .{timestamp_ms});
    try out.writer.writeAll(",\"workspace_root\":");
    try text_utils.writeJsonCompact(workspace_root, &out.writer);
    if (session_id) |id| {
        try out.writer.writeAll(",\"session_id\":");
        try text_utils.writeJsonCompact(id, &out.writer);
    }
    try out.writer.writeAll(",\"text\":");
    try session_codec.writeDurableBytes(&out.writer, text);
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn parseRecord(alloc: Allocator, line: []const u8) !ParsedRecord {
    // Strings may point into `line`, which outlives the parse; everything
    // returned is copied before `parsed` is freed.
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        line,
        .{ .allocate = .alloc_if_needed },
    );
    defer parsed.deinit();
    if (parsed.value != .object) {
        return error.InvalidPromptHistoryRecord;
    }
    const field_count = parsed.value.object.count();
    if (field_count != 4 and field_count != 5) {
        return error.InvalidPromptHistoryRecord;
    }
    const schema = parsed.value.object.get("schema_version") orelse
        return error.InvalidPromptHistoryRecord;
    const timestamp = parsed.value.object.get("timestamp_ms") orelse
        return error.InvalidPromptHistoryRecord;
    const workspace = parsed.value.object.get("workspace_root") orelse
        return error.InvalidPromptHistoryRecord;
    const text = parsed.value.object.get("text") orelse
        return error.InvalidPromptHistoryRecord;
    const session_val = parsed.value.object.get("session_id");
    if ((field_count == 5) != (session_val != null)) {
        return error.InvalidPromptHistoryRecord;
    }
    if (schema != .integer or schema.integer != 1 or
        timestamp != .integer or workspace != .string)
    {
        return error.InvalidPromptHistoryRecord;
    }
    try validateWorkspaceRoot(workspace.string);
    var owned_session: ?[]u8 = null;
    errdefer if (owned_session) |id| alloc.free(id);
    if (session_val) |val| {
        if (val != .string) return error.InvalidPromptHistoryRecord;
        validateSessionId(val.string) catch return error.InvalidPromptHistoryRecord;
        owned_session = try alloc.dupe(u8, val.string);
    }
    const owned_workspace = try alloc.dupe(u8, workspace.string);
    errdefer alloc.free(owned_workspace);
    const owned_text = session_codec.parseDurableBytes(alloc, text) catch
        return error.InvalidPromptHistoryRecord;
    return .{
        .timestamp_ms = timestamp.integer,
        .workspace_root = owned_workspace,
        .session_id = owned_session,
        .text = owned_text,
    };
}

fn processReverseLine(
    alloc: Allocator,
    piece: []const u8,
    pending: *std.ArrayList(u8),
    pending_oversized: bool,
    scope: Scope,
    limit: usize,
    entries: *collections.List(LoadedPromptHistoryEntry),
) !void {
    if (entries.items.len >= limit or pending_oversized) return;
    if (piece.len + pending.items.len + 1 > max_record_bytes) return;
    if (pending.items.len == 0) {
        if (piece.len == 0) return;
        return processCompleteLine(alloc, piece, scope, entries);
    }
    const line = try alloc.alloc(u8, piece.len + pending.items.len);
    defer alloc.free(line);
    @memcpy(line[0..piece.len], piece);
    @memcpy(line[piece.len..], pending.items);
    try processCompleteLine(alloc, line, scope, entries);
}

fn processCompleteLine(
    alloc: Allocator,
    line: []const u8,
    scope: Scope,
    entries: *collections.List(LoadedPromptHistoryEntry),
) !void {
    if (line.len + 1 > max_record_bytes) return;
    // Most lines belong to other workspaces or sessions; skip them before the
    // full parse, which costs far more and runs before the first frame.
    const may_match = switch (scope) {
        .workspace => |workspace_root| mayBelongToWorkspace(line, workspace_root),
        .session => |session_id| mayBelongToSession(line, session_id),
    };
    if (!may_match) return;
    var record = parseRecord(alloc, line) catch |err| {
        debug_trace.logf(
            "prompt_history",
            "skipped malformed record bytes={d} err={t}",
            .{ line.len + 1, err },
        );
        return;
    };
    const matched = switch (scope) {
        .workspace => |workspace_root| std.mem.eql(u8, record.workspace_root, workspace_root),
        .session => |session_id| record.session_id != null and std.mem.eql(u8, record.session_id.?, session_id),
    };
    if (!matched) {
        record.deinit(alloc);
        return;
    }
    // Scanning newest-to-oldest: collapse consecutive identical prompts
    // (for example, two sessions in the same workspace both ending in /quit).
    if (entries.items.len > 0 and std.mem.eql(u8, entries.items[entries.items.len - 1].text, record.text)) {
        record.deinit(alloc);
        return;
    }
    const text = record.text;
    const timestamp_ms = record.timestamp_ms;
    alloc.free(record.workspace_root);
    if (record.session_id) |id| alloc.free(id);
    entries.append(alloc, .{ .text = text, .timestamp_ms = timestamp_ms }) catch |err| {
        alloc.free(text);
        return err;
    };
}

/// False only when `line` can't be a record for `workspace_root`: every
/// `"workspace_root":"` in it has a value with no escape that differs from
/// it, and a value with no escape decodes to its own bytes. That key can't
/// occur inside a string, where each quote is escaped. Anything else, such
/// as an escaped value or a key written with spaces, goes to the full parse,
/// which decides the line as before.
fn mayBelongToWorkspace(line: []const u8, workspace_root: []const u8) bool {
    return mayBelongToJsonStringField(line, "\"workspace_root\"", "\"workspace_root\":\"", workspace_root, false);
}

/// False only when `line` can't be a record for `session_id`. Also skips
/// legacy 4-field lines that carry no `session_id` key at all.
fn mayBelongToSession(line: []const u8, session_id: []const u8) bool {
    return mayBelongToJsonStringField(line, "\"session_id\"", "\"session_id\":\"", session_id, true);
}

fn mayBelongToJsonStringField(
    line: []const u8,
    field_name: []const u8,
    key: []const u8,
    expected: []const u8,
    require_key: bool,
) bool {
    var found = false;
    var i: usize = 0;
    // Hopping between quotes is a vector scan; a substring search costs
    // more than the lines it skips.
    while (std.mem.findScalarPos(u8, line, i, '"')) |quote| {
        i = quote + 1;
        if (quote > 0 and line[quote - 1] == '\\') continue;
        if (!std.mem.startsWith(u8, line[quote..], field_name)) continue;
        if (!std.mem.startsWith(u8, line[quote..], key)) {
            // A key written with spaces around `:` (or non-string value) falls
            // through to the full parse, including when it follows a compact key.
            return true;
        }
        found = true;
        const start = quote + key.len;
        const end = std.mem.findAnyPos(u8, line, start, "\"\\") orelse return true;
        if (line[end] == '\\' or std.mem.eql(u8, line[start..end], expected)) return true;
        i = end + 1;
    }
    if (std.mem.find(u8, line, "\\u") != null) return true;
    return if (require_key) false else !found;
}

fn repairIncompleteTail(file: std.Io.File) !void {
    const length = try file.length(io_mod.getIo());
    if (length == 0) return;
    var last: [1]u8 = undefined;
    const count = try file.readPositionalAll(io_mod.getIo(), &last, length - 1);
    if (count == 1 and last[0] == '\n') return;

    var cursor = length;
    var buffer: [8192]u8 = undefined;
    while (cursor > 0) {
        const start = cursor - @min(cursor, buffer.len);
        const read_len: usize = @intCast(cursor - start);
        const read_count = try file.readPositionalAll(
            io_mod.getIo(),
            buffer[0..read_len],
            start,
        );
        if (read_count != read_len) return error.PromptHistoryWriteFailed;
        if (std.mem.findScalarLast(u8, buffer[0..read_count], '\n')) |newline| {
            try file.setLength(io_mod.getIo(), start + newline + 1);
            try file.sync(io_mod.getIo());
            return;
        }
        cursor = start;
    }
    try file.setLength(io_mod.getIo(), 0);
    try file.sync(io_mod.getIo());
}

fn readLineAt(
    alloc: Allocator,
    file: std.Io.File,
    offset: u64,
    max_end: u64,
) !?LineRead {
    if (offset >= max_end) return null;
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    var cursor = offset;
    var chunk: [8192]u8 = undefined;
    while (cursor < max_end) {
        const limit: usize = @intCast(@min(
            @as(u64, chunk.len),
            max_end - cursor,
        ));
        const count = try file.readPositionalAll(
            io_mod.getIo(),
            chunk[0..limit],
            cursor,
        );
        if (count == 0) return null;
        if (std.mem.findScalar(u8, chunk[0..count], '\n')) |newline| {
            try line.appendSlice(alloc, chunk[0 .. newline + 1]);
            cursor += newline + 1;
            if (line.items.len > max_record_bytes) {
                return .{
                    .bytes = try line.toOwnedSlice(alloc),
                    .next_offset = cursor,
                };
            }
            return .{
                .bytes = try line.toOwnedSlice(alloc),
                .next_offset = cursor,
            };
        }
        try line.appendSlice(alloc, chunk[0..count]);
        cursor += count;
        if (line.items.len > max_record_bytes) {
            while (cursor < max_end) {
                const skip_limit: usize = @intCast(@min(
                    @as(u64, chunk.len),
                    max_end - cursor,
                ));
                const skip_count = try file.readPositionalAll(
                    io_mod.getIo(),
                    chunk[0..skip_limit],
                    cursor,
                );
                if (skip_count == 0) return null;
                if (std.mem.findScalar(u8, chunk[0..skip_count], '\n')) |newline| {
                    cursor += newline + 1;
                    break;
                }
                cursor += skip_count;
            }
            return .{
                .bytes = try line.toOwnedSlice(alloc),
                .next_offset = cursor,
            };
        }
    }
    return null;
}

fn compactRecords(
    alloc: Allocator,
    file: std.Io.File,
    length: u64,
) ![]u8 {
    var retained: collections.List([]u8) = .empty;
    defer {
        for (retained.items) |line| alloc.free(line);
        retained.deinit(alloc);
    }
    var retained_bytes: usize = 0;
    var offset: u64 = 0;
    while (try readLineAt(alloc, file, offset, length)) |line| {
        defer alloc.free(line.bytes);
        offset = line.next_offset;
        if (line.bytes.len == 0 or line.bytes.len > max_record_bytes or
            line.bytes[line.bytes.len - 1] != '\n')
        {
            continue;
        }
        var record = parseRecord(
            alloc,
            line.bytes[0 .. line.bytes.len - 1],
        ) catch continue;
        defer record.deinit(alloc);
        const canonical = try serializeRecord(
            alloc,
            record.timestamp_ms,
            record.workspace_root,
            record.session_id,
            record.text,
        );
        if (canonical.len > max_record_bytes) {
            alloc.free(canonical);
            continue;
        }
        try retained.append(alloc, canonical);
        retained_bytes += canonical.len;
        while (retained.items.len > compaction_record_limit or
            retained_bytes > compaction_byte_limit)
        {
            const oldest = retained.orderedRemove(0);
            retained_bytes -= oldest.len;
            alloc.free(oldest);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, retained_bytes);
    for (retained.items) |line| try out.appendSlice(alloc, line);
    return out.toOwnedSlice(alloc);
}

fn filterOtherWorkspaceRecords(
    alloc: Allocator,
    file: std.Io.File,
    length: u64,
    workspace_root: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var offset: u64 = 0;
    while (try readLineAt(alloc, file, offset, length)) |line| {
        defer alloc.free(line.bytes);
        offset = line.next_offset;
        if (line.bytes.len == 0 or line.bytes.len > max_record_bytes or
            line.bytes[line.bytes.len - 1] != '\n')
        {
            continue;
        }
        var record = parseRecord(
            alloc,
            line.bytes[0 .. line.bytes.len - 1],
        ) catch continue;
        defer record.deinit(alloc);
        if (std.mem.eql(u8, record.workspace_root, workspace_root)) continue;
        const canonical = try serializeRecord(
            alloc,
            record.timestamp_ms,
            record.workspace_root,
            record.session_id,
            record.text,
        );
        defer alloc.free(canonical);
        try out.appendSlice(alloc, canonical);
    }
    return out.toOwnedSlice(alloc);
}

fn historyPath(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.promptHistoryPath(alloc, home);
}

fn ensureFixtureHome(home: []const u8) !void {
    const fx_dir = try profile_paths.rootDir(std.testing.allocator, home);
    defer std.testing.allocator.free(fx_dir);
    std.Io.Dir.createDirAbsolute(
        std.testing.io,
        fx_dir,
        std.Io.File.Permissions.fromMode(0o700),
    ) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn writeFixture(home: []const u8, bytes: []const u8) !void {
    try ensureFixtureHome(home);
    const path = try historyPath(std.testing.allocator, home);
    defer std.testing.allocator.free(path);
    var file = try std.Io.Dir.createFileAbsolute(std.testing.io, path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
    try file.sync(std.testing.io);
}

fn fixtureLine(
    alloc: Allocator,
    timestamp_ms: i64,
    workspace_root: []const u8,
    text: []const u8,
) ![]u8 {
    return fmt_rt.allocPrint(
        alloc,
        "{{\"schema_version\":1,\"timestamp_ms\":{d},\"workspace_root\":\"{s}\",\"text\":\"{s}\"}}\n",
        .{ timestamp_ms, workspace_root, text },
    );
}

fn expectTexts(entries: []const LoadedPromptHistoryEntry, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, entries.len);
    for (entries, expected) |entry, text| {
        try std.testing.expectEqualStrings(text, entry.text);
    }
}

test "reverse load filters workspace bounds results and preserves chronology" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);

    for (0..105) |index| {
        const text = try alloc.print("a-{d}", .{index});
        defer alloc.free(text);
        try std.testing.expectEqual(
            AppendOutcome.appended,
            try store.append(alloc, @intCast(index), "/tmp/workspace-a", null, text),
        );
        _ = try store.append(alloc, @intCast(index), "/tmp/workspace-b", null, "other");
    }

    const all = try store.loadRecentForWorkspace(alloc, "/tmp/workspace-a", 200);
    defer freeLoadedEntries(alloc, all);
    try std.testing.expectEqual(@as(usize, 105), all.len);
    try std.testing.expectEqualStrings("a-0", all[0].text);
    try std.testing.expectEqualStrings("a-104", all[104].text);

    const bounded = try store.loadRecentForWorkspace(alloc, "/tmp/workspace-a", 100);
    defer freeLoadedEntries(alloc, bounded);
    try std.testing.expectEqual(@as(usize, 100), bounded.len);
    try std.testing.expectEqualStrings("a-5", bounded[0].text);
    try std.testing.expectEqualStrings("a-104", bounded[99].text);

    const other = try store.loadRecentForWorkspace(alloc, "/tmp/workspace-b", 100);
    defer freeLoadedEntries(alloc, other);
    try std.testing.expectEqual(@as(usize, 1), other.len);
    try std.testing.expectEqualStrings("other", other[0].text);
}

test "the workspace prefilter skips only lines that can't be the workspace's" {
    const root = "/tmp/workspace-a";
    try std.testing.expect(mayBelongToWorkspace("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/workspace-a\",\"text\":\"x\"}", root));
    try std.testing.expect(!mayBelongToWorkspace("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/workspace-b\",\"text\":\"x\"}", root));
    // A prefix of the root, or the root inside a longer path, is another workspace.
    try std.testing.expect(!mayBelongToWorkspace("{\"workspace_root\":\"/tmp/workspace\",\"text\":\"x\"}", root));
    try std.testing.expect(!mayBelongToWorkspace("{\"workspace_root\":\"/tmp/workspace-a/sub\",\"text\":\"x\"}", root));
    // Text that quotes a matching key doesn't count: its quotes are escaped.
    try std.testing.expect(!mayBelongToWorkspace("{\"workspace_root\":\"/tmp/workspace-b\",\"text\":\"\\\"workspace_root\\\":\\\"/tmp/workspace-a\\\"\"}", root));
    // Otherwise the full parse decides: an escaped value, a key with spaces,
    // a second key, a value with no end, or a line with no key at all.
    try std.testing.expect(mayBelongToWorkspace("{\"workspace_root\":\"\\/tmp\\/workspace-a\"}", root));
    try std.testing.expect(mayBelongToWorkspace("{\"workspace_root\" : \"/tmp/workspace-b\"}", root));
    try std.testing.expect(mayBelongToWorkspace("{\"workspace_root\":\"/tmp/workspace-b\",\"workspace_root\":\"/tmp/workspace-a\"}", root));
    try std.testing.expect(mayBelongToWorkspace("{\"workspace_root\":\"/tmp/workspace-a", root));
    try std.testing.expect(mayBelongToWorkspace("{malformed}", root));
}

test "reverse load keeps a record whose workspace is written with escapes or spaces" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const plain = try fixtureLine(alloc, 1, "/tmp/workspace-a", "plain");
    defer alloc.free(plain);
    const escaped = try fixtureLine(alloc, 2, "\\/tmp\\/workspace-a", "escaped");
    defer alloc.free(escaped);
    const other = try fixtureLine(alloc, 3, "/tmp/workspace-b", "other");
    defer alloc.free(other);
    const bytes = try std.mem.concat(alloc, u8, &.{
        plain,
        escaped,
        "{\"schema_version\":1, \"timestamp_ms\":4, \"workspace_root\" : \"/tmp/workspace-a\", \"text\":\"spaced\"}\n",
        other,
    });
    defer alloc.free(bytes);
    try writeFixture(home, bytes);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace-a", 100);
    defer freeLoadedEntries(alloc, entries);
    try expectTexts(entries, &.{ "plain", "escaped", "spaced" });
}

test "reverse load scans beyond one mebibyte of newer interleaved workspace records" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    for (0..100) |index| {
        const text = try alloc.print("kept-{d}", .{index});
        defer alloc.free(text);
        const line = try fixtureLine(alloc, @intCast(index), "/tmp/workspace-a", text);
        defer alloc.free(line);
        try bytes.appendSlice(alloc, line);
    }
    const filler = text_utils.repeat("x", 2048);
    var index: usize = 0;
    while (bytes.items.len < 1200 * 1024) : (index += 1) {
        const line = try fixtureLine(
            alloc,
            @intCast(1000 + index),
            "/tmp/workspace-b",
            filler,
        );
        defer alloc.free(line);
        try bytes.appendSlice(alloc, line);
    }
    try writeFixture(home, bytes.items);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace-a", 100);
    defer freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 100), entries.len);
    try std.testing.expectEqualStrings("kept-0", entries[0].text);
    try std.testing.expectEqualStrings("kept-99", entries[99].text);
}

test "reverse load reconstructs block-spanning records and ignores malformed or incomplete tail" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const long_text = "block-spanning-" ++ text_utils.repeat("x", 160);
    const first = try fixtureLine(alloc, 1, "/tmp/workspace", long_text);
    defer alloc.free(first);
    const second = try fixtureLine(alloc, 2, "/tmp/workspace", "newer");
    defer alloc.free(second);
    const bytes = try std.mem.concat(alloc, u8, &.{
        first,
        "{malformed}\n",
        second,
        "{\"schema_version\":1,\"timestamp_ms\":3",
    });
    defer alloc.free(bytes);
    try writeFixture(home, bytes);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    store.setScanBlockBytesForTest(32);

    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    defer freeLoadedEntries(alloc, entries);
    try expectTexts(entries, &.{ long_text, "newer" });
}

test "reverse load excludes records appended after captured boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/workspace", null, "before");
    const boundary = try store.historyLengthForTest();
    _ = try store.append(alloc, 2, "/tmp/workspace", null, "after");

    const entries = try store.loadRecentAtBoundaryForTest(
        alloc,
        "/tmp/workspace",
        100,
        boundary,
    );
    defer freeLoadedEntries(alloc, entries);
    try expectTexts(entries, &.{"before"});
}

test "invalid utf8 prompt bytes round trip and suppress exact decoded duplicate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const invalid = [_]u8{ 0xff, 0x00, 0xfe };

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.append(alloc, 1, "/tmp/workspace", null, &invalid),
    );
    try std.testing.expectEqual(
        AppendOutcome.duplicate,
        try store.append(alloc, 2, "/tmp/workspace", null, &invalid),
    );

    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    defer freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualSlices(u8, &invalid, entries[0].text);
}

test "oversized prompt history record is skipped without creating durable state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const oversized = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(oversized);
    @memset(oversized, 'x');

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.record_too_large,
        try store.append(alloc, 1, "/tmp/workspace", null, oversized),
    );

    const fx_path = try profile_paths.rootDir(alloc, home);
    defer alloc.free(fx_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(std.testing.io, fx_path, .{}),
    );
}

test "compaction retains newest one thousand valid records within one mebibyte" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var fixture: std.ArrayList(u8) = .empty;
    defer fixture.deinit(alloc);
    for (0..1005) |index| {
        const text = try alloc.print(
            "{d:0>4}-{s}",
            .{ index, text_utils.repeat("x", 1024) },
        );
        defer alloc.free(text);
        const line = try fixtureLine(alloc, @intCast(index), "/tmp/workspace", text);
        defer alloc.free(line);
        try fixture.appendSlice(alloc, line);
    }
    try writeFixture(home, fixture.items);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.append(alloc, 2000, "/tmp/workspace", null, "newest"),
    );
    const retained_count = try store.validRecordCountForTest();
    try std.testing.expect(retained_count > 0);
    try std.testing.expect(retained_count <= 1000);
    try std.testing.expect((try store.historyLengthForTest()) <= 1024 * 1024);

    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    defer freeLoadedEntries(alloc, entries);
    try std.testing.expectEqualStrings("newest", entries[entries.len - 1].text);
}

test "compaction failure after append reports stale while keeping appended record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var fixture: std.ArrayList(u8) = .empty;
    defer fixture.deinit(alloc);
    for (0..5) |index| {
        const line = try fixtureLine(
            alloc,
            @intCast(index),
            "/tmp/other",
            text_utils.repeat("x", 220 * 1024),
        );
        defer alloc.free(line);
        try fixture.appendSlice(alloc, line);
    }
    try writeFixture(home, fixture.items);
    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    store.failCompactionBeforeRenameForTest();

    try std.testing.expectEqual(
        AppendOutcome.compaction_stale,
        try store.append(alloc, 10, "/tmp/workspace", null, "committed"),
    );
    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    defer freeLoadedEntries(alloc, entries);
    try expectTexts(entries, &.{"committed"});
}

test "workspace clear preserves other workspaces and chronological order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/a", null, "a-1");
    _ = try store.append(alloc, 2, "/tmp/b", null, "b-1");
    _ = try store.append(alloc, 3, "/tmp/a", null, "a-2");
    _ = try store.append(alloc, 4, "/tmp/b", null, "b-2");

    try store.clearWorkspace(alloc, "/tmp/a");

    const cleared = try store.loadRecentForWorkspace(alloc, "/tmp/a", 100);
    defer freeLoadedEntries(alloc, cleared);
    try std.testing.expectEqual(@as(usize, 0), cleared.len);

    const retained = try store.loadRecentForWorkspace(alloc, "/tmp/b", 100);
    defer freeLoadedEntries(alloc, retained);
    try expectTexts(retained, &.{ "b-1", "b-2" });
}

const LockFailureState = struct {
    now_ms: i64 = 0,
};

fn alwaysBusy(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return false;
}

fn unsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

fn lockNow(ctx: ?*anyopaque) i64 {
    const state: *LockFailureState = @ptrCast(@alignCast(ctx.?));
    return state.now_ms;
}

fn lockSleep(ctx: ?*anyopaque, millis: u64) void {
    const state: *LockFailureState = @ptrCast(@alignCast(ctx.?));
    state.now_ms += @intCast(millis);
}

test "history writes fail closed when lock is busy or unsupported" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    var state = LockFailureState{};
    store.setLockOpsForTest(.{
        .ctx = &state,
        .try_lock = alwaysBusy,
        .now_ms = lockNow,
        .sleep_ms = lockSleep,
    });
    try std.testing.expectError(
        error.PromptHistoryLockBusy,
        store.append(alloc, 1, "/tmp/workspace", null, "busy"),
    );

    store.setLockOpsForTest(.{ .try_lock = unsupported });
    try std.testing.expectError(
        error.PromptHistoryLockUnsupported,
        store.append(alloc, 2, "/tmp/workspace", null, "unsupported"),
    );
}

test "indeterminate clear preserves complete primary and next operation reopens it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/a", null, "a");
    _ = try store.append(alloc, 2, "/tmp/b", null, "b");
    store.failClearAfterRenameForTest();

    try std.testing.expectError(
        error.PromptHistoryCommitIndeterminate,
        store.clearWorkspace(alloc, "/tmp/a"),
    );
    store.clearFailureControlsForTest();
    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.append(alloc, 3, "/tmp/b", null, "after"),
    );
    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/b", 100);
    defer freeLoadedEntries(alloc, entries);
    try expectTexts(entries, &.{ "b", "after" });
}

test "indeterminate reopen rejects an incomplete current primary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/workspace", null, "before");
    store.failClearAfterRenameForTest();
    try std.testing.expectError(
        error.PromptHistoryCommitIndeterminate,
        store.clearWorkspace(alloc, "/tmp/workspace"),
    );
    try writeFixture(home, "{\"schema_version\":1");
    store.clearFailureControlsForTest();

    try std.testing.expectError(
        error.PromptHistoryWriteFailed,
        store.append(alloc, 2, "/tmp/workspace", null, "after"),
    );
}

test "indeterminate read rejects an incomplete current primary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/workspace", null, "before");
    store.failClearAfterRenameForTest();
    try std.testing.expectError(
        error.PromptHistoryCommitIndeterminate,
        store.clearWorkspace(alloc, "/tmp/workspace"),
    );
    try writeFixture(home, "{\"schema_version\":1");
    store.clearFailureControlsForTest();

    try std.testing.expectError(
        error.PromptHistoryWriteFailed,
        store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100),
    );
}

test "read-only empty home load creates no prompt history state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    const entries = try store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    defer freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);

    const fx_path = try profile_paths.rootDir(alloc, home);
    defer alloc.free(fx_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(std.testing.io, fx_path, .{}),
    );
}

test "first append creates only private prompt history layout and reports layout failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/workspace", null, "first");

    const fx_path = try profile_paths.rootDir(alloc, home);
    defer alloc.free(fx_path);
    var fx_dir = try std.Io.Dir.openDirAbsolute(
        std.testing.io,
        fx_path,
        .{ .iterate = true },
    );
    defer fx_dir.close(std.testing.io);
    const fx_stat = try fx_dir.stat(std.testing.io);
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o700),
        fx_stat.permissions.toMode() & 0o777,
    );
    const history_stat = try fx_dir.statFile(std.testing.io, "history.jsonl", .{});
    const lock_stat = try fx_dir.statFile(std.testing.io, "history.lock", .{});
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o600),
        history_stat.permissions.toMode() & 0o777,
    );
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o600),
        lock_stat.permissions.toMode() & 0o777,
    );

    var failed_tmp = std.testing.tmpDir(.{});
    defer failed_tmp.cleanup();
    const failed_home = try io_mod.dirRealpathAlloc(alloc, failed_tmp.dir, ".");
    defer alloc.free(failed_home);
    var failed = try Store.initFromHome(alloc, failed_home);
    defer failed.deinit(alloc);
    failed.failLayoutCreationForTest();
    try std.testing.expectError(
        error.DurableLayoutFailed,
        failed.append(alloc, 1, "/tmp/workspace", null, "nope"),
    );
    failed.failPrivateModeForTest();
    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        failed.append(alloc, 1, "/tmp/workspace", null, "nope"),
    );

    var sync_tmp = std.testing.tmpDir(.{});
    defer sync_tmp.cleanup();
    const sync_home = try io_mod.dirRealpathAlloc(alloc, sync_tmp.dir, ".");
    defer alloc.free(sync_home);
    var sync_failed = try Store.initFromHome(alloc, sync_home);
    defer sync_failed.deinit(alloc);
    sync_failed.failHistoryParentSyncForTest();
    try std.testing.expectError(
        error.DurableLayoutFailed,
        sync_failed.append(alloc, 1, "/tmp/workspace", null, "nope"),
    );
}

test "a FIFO history file fails a read-only load at once, and the load never waits for a writer" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const fx_dir = try profile_paths.rootDir(alloc, home);
    defer alloc.free(fx_dir);
    try io_mod.makeDirRecursive(fx_dir);
    const history = try profile_paths.promptHistoryPath(alloc, home);
    defer alloc.free(history);
    const history_z = try alloc.dupeSentinel(u8, history, 0);
    defer alloc.free(history_z);
    try testing_fifo.makeFifo(history_z.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(history_z.ptr);
    defer guard.finish();

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    const loaded = store.loadRecentForWorkspace(alloc, "/tmp/workspace", 100);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, loaded);
}

test "symlinked durable home is rejected before prompt history reads or writes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    tmp.dir.symLink(
        io_mod.getIo(),
        "../outside",
        "home/.fx",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try std.testing.expectError(error.DurablePathUnsafe, Store.initFromHome(alloc, home));
}

test "session load isolates interleaved sessions in the same workspace and scopes duplicate suppression per session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);

    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 1, "/tmp/ws", "sess-a", "prompt A"));
    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 2, "/tmp/ws", "sess-b", "prompt B"));
    // Sending the same text in session B that session A sent is not suppressed;
    // repeating within session A still is.
    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 3, "/tmp/ws", "sess-b", "shared"));
    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 4, "/tmp/ws", "sess-a", "shared"));
    try std.testing.expectEqual(AppendOutcome.duplicate, try store.append(alloc, 5, "/tmp/ws", "sess-a", "shared"));
    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 6, "/tmp/ws", "sess-a", "/help"));

    const a_entries = try store.loadRecentForSession(alloc, "sess-a", 100);
    defer freeLoadedEntries(alloc, a_entries);
    try expectTexts(a_entries, &.{ "prompt A", "shared", "/help" });
    try std.testing.expectEqual(@as(i64, 1), a_entries[0].timestamp_ms);
    try std.testing.expectEqual(@as(i64, 6), a_entries[2].timestamp_ms);

    const b_entries = try store.loadRecentForSession(alloc, "sess-b", 100);
    defer freeLoadedEntries(alloc, b_entries);
    try expectTexts(b_entries, &.{ "prompt B", "shared" });

    // Workspace load still sees entries across sessions and collapses adjacent
    // identical texts written by different sessions.
    const ws_entries = try store.loadRecentForWorkspace(alloc, "/tmp/ws", 100);
    defer freeLoadedEntries(alloc, ws_entries);
    try expectTexts(ws_entries, &.{ "prompt A", "prompt B", "shared", "/help" });

    // Legacy 4-field lines belong to the workspace, never to a session query.
    try std.testing.expectEqual(AppendOutcome.appended, try store.append(alloc, 7, "/tmp/ws", null, "legacy"));
    const a_after_legacy = try store.loadRecentForSession(alloc, "sess-a", 100);
    defer freeLoadedEntries(alloc, a_after_legacy);
    try expectTexts(a_after_legacy, &.{ "prompt A", "shared", "/help" });
}

test "compaction and workspace clear preserve session_id on retained records" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    _ = try store.append(alloc, 1, "/tmp/ws-drop", "sess-drop", "gone");
    _ = try store.append(alloc, 2, "/tmp/ws-keep", "sess-keep", "stays-1");
    _ = try store.append(alloc, 3, "/tmp/ws-keep", "sess-keep", "stays-2");

    try store.clearWorkspace(alloc, "/tmp/ws-drop");

    const after_clear = try store.loadRecentForSession(alloc, "sess-keep", 100);
    defer freeLoadedEntries(alloc, after_clear);
    try expectTexts(after_clear, &.{ "stays-1", "stays-2" });

    // Trigger compaction with >1 MiB of filler and confirm session_id survives.
    var fixture: std.ArrayList(u8) = .empty;
    defer fixture.deinit(alloc);
    const filler = text_utils.repeat("x", 1024);
    for (0..1005) |index| {
        const line = try serializeRecord(alloc, @intCast(index), "/tmp/ws-keep", "sess-other", filler);
        defer alloc.free(line);
        try fixture.appendSlice(alloc, line);
    }
    const kept_line = try serializeRecord(alloc, 2000, "/tmp/ws-keep", "sess-keep", "survives-compaction");
    defer alloc.free(kept_line);
    try fixture.appendSlice(alloc, kept_line);
    try writeFixture(home, fixture.items);

    try std.testing.expectEqual(
        AppendOutcome.appended,
        try store.append(alloc, 2001, "/tmp/ws-keep", "sess-keep", "after-compaction"),
    );
    const after_compact = try store.loadRecentForSession(alloc, "sess-keep", 100);
    defer freeLoadedEntries(alloc, after_compact);
    try expectTexts(after_compact, &.{ "survives-compaction", "after-compaction" });
}

test "session_id validation rejects unsafe ids and session prefilter skips non-matching lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try Store.initFromHome(alloc, home);
    defer store.deinit(alloc);
    for ([_][]const u8{ "", ".hidden", "../escape", "bad/id", "has space" }) |bad_id| {
        try std.testing.expectError(
            error.InvalidDurableField,
            store.append(alloc, 1, "/tmp/ws", bad_id, "x"),
        );
        try std.testing.expectError(
            error.InvalidDurableField,
            store.loadRecentForSession(alloc, bad_id, 10),
        );
    }

    try std.testing.expect(mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"session_id\":\"sess-1\",\"text\":\"x\"}", "sess-1"));
    try std.testing.expect(!mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"session_id\":\"sess-2\",\"text\":\"x\"}", "sess-1"));
    try std.testing.expect(!mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"text\":\"legacy\"}", "sess-1"));
    try std.testing.expect(!mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"text\":\"\\\"session_id\\\":\\\"sess-1\\\"\"}", "sess-1"));
    try std.testing.expect(mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"session_id\" : \"sess-1\",\"text\":\"x\"}", "sess-1"));
    try std.testing.expect(mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"session_id\":\"sess-2\",\"session_id\" : \"sess-1\",\"text\":\"x\"}", "sess-1"));
    try std.testing.expect(mayBelongToSession("{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/tmp/a\",\"session\\u005fid\":\"sess-1\",\"text\":\"x\"}", "sess-1"));
}

const prompt_history_record_buffer_bytes = 4096;

fn fuzzPromptHistoryRecord(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [prompt_history_record_buffer_bytes]u8 = undefined;
    const line = buffer[0..@intCast(smith.slice(&buffer))];
    const alloc = std.testing.allocator;
    var record = parseRecord(alloc, line) catch return;
    defer record.deinit(alloc);

    // Every valid record must pass its fast-path prefilter and round-trip.
    try std.testing.expect(mayBelongToWorkspace(line, record.workspace_root));
    if (record.session_id) |id| {
        try std.testing.expect(mayBelongToSession(line, id));
    }
    const serialized = try serializeRecord(
        alloc,
        record.timestamp_ms,
        record.workspace_root,
        record.session_id,
        record.text,
    );
    defer alloc.free(serialized);
    try std.testing.expect(serialized.len > 0 and serialized[serialized.len - 1] == '\n');
    var reparsed = try parseRecord(alloc, serialized[0 .. serialized.len - 1]);
    defer reparsed.deinit(alloc);
    try std.testing.expectEqual(record.timestamp_ms, reparsed.timestamp_ms);
    try std.testing.expectEqualStrings(record.workspace_root, reparsed.workspace_root);
    if (record.session_id) |id| {
        try std.testing.expect(reparsed.session_id != null);
        try std.testing.expectEqualStrings(id, reparsed.session_id.?);
    } else {
        try std.testing.expect(reparsed.session_id == null);
    }
    try std.testing.expectEqualSlices(u8, record.text, reparsed.text);
}

test "a prompt history record decodes or is refused on fuzzed bytes, and what decodes writes back the same" {
    try std.testing.fuzz({}, fuzzPromptHistoryRecord, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"schema_version\":1,\"timestamp_ms\":1,\"workspace_root\":\"/Users/example/ws\",\"text\":\"hello\"}",
            "{\"schema_version\":1,\"timestamp_ms\":2,\"workspace_root\":\"/Users/example/ws\",\"session_id\":\"abc123_X-9\",\"text\":\"/help\"}",
            "{\"schema_version\":1,\"timestamp_ms\":3,\"workspace_root\":\"\\/Users\\/example\\/ws\",\"session_id\":\"s1\",\"text\":{\"utf8\":false,\"bytes\":[255,0,254]}}",
            "{\"schema_version\":1, \"timestamp_ms\":4, \"workspace_root\" : \"/Users/example/ws\", \"session_id\" : \"s1\", \"text\":\"spaced\"}",
            "{\"schema_version\":1,\"timestamp_ms\":5,\"workspace_root\":\"/Users/example/ws\",\"session_id\":\"../bad\",\"text\":\"x\"}",
            "{\"schema_version\":1,\"timestamp_ms\":6,\"workspace_root\":\"/Users/example/ws\",\"extra\":\"nope\",\"text\":\"x\"}",
            "{\"schema_version\":2,\"timestamp_ms\":7,\"workspace_root\":\"/Users/example/ws\",\"text\":\"x\"}",
            "{\"schema_version\":1,\"timestamp_ms\":8,\"workspace_root\":\"relative\",\"text\":\"x\"}",
            "\xff\x00{",
            "[]",
        }) ++ @import("fuzz_corpus").prompt_history_record.*),
    });
}

test "the prompt_history_record fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").prompt_history_record, prompt_history_record_buffer_bytes);
}
