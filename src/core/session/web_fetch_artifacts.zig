const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config_runtime = @import("../config/config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const session_child_store = @import("session_child_store.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const relative_dir = "artifacts/web-fetch";
pub const default_max_bytes: usize = 50 * 1024 * 1024;
pub const default_max_files: usize = 1024;

pub const Limits = struct {
    max_bytes: usize = default_max_bytes,
    max_files: usize = default_max_files,
};

pub const Artifact = struct {
    handle: []u8,
    mime_type: []u8,
    byte_count: usize,
    retention_scope: []const u8 = "session",
    display_path: []u8,

    pub fn deinit(self: *Artifact, alloc: Allocator) void {
        alloc.free(self.handle);
        alloc.free(self.mime_type);
        alloc.free(self.display_path);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: Allocator,
    dir: []u8,
    store_id: []u8,
    limits: Limits,
    mutex: std.Io.Mutex = .init,
    ready: bool = false,
    used_bytes: usize = 0,
    file_count: usize = 0,
    /// A v2 session's store, owned: each download is a blob of the session
    /// and its path is the blob's read-only file (D44, D49). The limits
    /// count this process's downloads.
    blobs: ?session_child_store.SessionChildCapability = null,

    pub fn init(alloc: Allocator, session_dir: []const u8) !Store {
        return initWithLimits(alloc, session_dir, .{});
    }

    /// A store over a v2 session's blobs; `session_id` names it for the
    /// fetch cache.
    pub fn initBlobs(alloc: Allocator, capability: *const session_child_store.SessionChildCapability, session_id: []const u8) !Store {
        std.debug.assert(capability.holdsBlobs());
        var owned = try capability.duplicate(alloc);
        errdefer owned.deinit();
        const dir = try alloc.dupe(u8, "");
        errdefer alloc.free(dir);
        const store_id = try fmt_rt.allocPrint(alloc, "sessions-v2:{s}", .{session_id});
        return .{
            .allocator = alloc,
            .dir = dir,
            .store_id = store_id,
            .limits = .{},
            .ready = true,
            .blobs = owned,
        };
    }

    pub fn initWithLimits(alloc: Allocator, session_dir: []const u8, limits: Limits) !Store {
        const dir = try std.Io.Dir.path.join(alloc, &.{ session_dir, relative_dir });
        errdefer alloc.free(dir);
        const store_id = try alloc.dupe(u8, dir);

        return .{
            .allocator = alloc,
            .dir = dir,
            .store_id = store_id,
            .limits = limits,
        };
    }

    pub fn deinit(self: *Store) void {
        if (self.blobs) |*capability| capability.deinit();
        self.allocator.free(self.dir);
        self.allocator.free(self.store_id);
        self.* = undefined;
    }

    pub fn id(self: *const Store) []const u8 {
        return self.store_id;
    }

    pub fn write(self: *Store, alloc: Allocator, mime_type: []const u8, bytes: []const u8) !Artifact {
        const ext = extensionForMime(mime_type);
        if (self.blobs) |*capability| return self.writeBlob(alloc, capability, ext, mime_type, bytes);
        const handle = try makeHandle(alloc, ext);
        return try self.writeWithOwnedHandle(alloc, handle, mime_type, bytes);
    }

    /// The download as a blob: `artifact-`, its hash and the extension name
    /// it, and its path is the blob's own read-only file (D49).
    fn writeBlob(
        self: *Store,
        alloc: Allocator,
        capability: *session_child_store.SessionChildCapability,
        ext: []const u8,
        mime_type: []const u8,
        bytes: []const u8,
    ) !Artifact {
        try self.reserve(bytes.len);
        var committed = false;
        errdefer if (!committed) self.rollback(bytes.len);
        const hash = try capability.putBlob(bytes);
        const handle = try fmt_rt.allocPrint(alloc, "artifact-{s}.{s}", .{ &hash, ext });
        errdefer alloc.free(handle);
        const display_path = try capability.blobPath(alloc, .browser_artifacts, handle);
        errdefer alloc.free(display_path);
        const normalized_mime = try normalizedMime(alloc, mime_type);
        committed = true;
        return .{
            .handle = handle,
            .mime_type = normalized_mime,
            .byte_count = bytes.len,
            .display_path = display_path,
        };
    }

    pub fn read(self: *Store, alloc: Allocator, handle: []const u8, max_bytes: usize) ![]u8 {
        if (self.blobs) |*capability| {
            try validateHandle(handle);
            return capability.readBlob(alloc, .browser_artifacts, handle, max_bytes) catch |err| switch (err) {
                error.BlobNotFound => error.ArtifactNotFound,
                error.BlobTooLarge => error.StreamTooLong,
                else => err,
            };
        }
        try validateHandle(handle);
        // One open of the folder, then of the file in it, so nothing can
        // change between a check and the open. `openArtifactFile` gives the
        // answers `contains` gives: a missing file is `ArtifactNotFound`, and
        // a link, a FIFO, or a folder is `CorruptArtifactStore`.
        var dir = self.openStoreDir() catch |err| switch (err) {
            error.FileNotFound => return error.ArtifactNotFound,
            else => return err,
        };
        defer dir.close(io_mod.getIo());
        var file = try openArtifactFile(dir, handle);
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, max_bytes);
    }

    /// Opens the store folder, `<session>/artifacts/web-fetch`, without
    /// following a link at `artifacts` or `web-fetch`, the same check
    /// `ensureManagedDir` makes, so every read, scan, and write of the store
    /// stays inside it even when a folder is swapped for a link after
    /// `ensureReady`. A link or non-folder at either name is a corrupt store.
    /// The caller closes the returned folder.
    fn openStoreDir(self: *const Store) !std.Io.Dir {
        const zio = io_mod.getIo();
        const artifacts_path = std.Io.Dir.path.dirname(self.dir) orelse return error.CorruptArtifactStore;
        const session_path = std.Io.Dir.path.dirname(artifacts_path) orelse return error.CorruptArtifactStore;
        var session = try std.Io.Dir.openDirAbsolute(zio, session_path, .{});
        defer session.close(zio);
        var artifacts = try openManagedChild(session, std.Io.Dir.path.basename(artifacts_path));
        defer artifacts.close(zio);
        return openManagedChild(artifacts, std.Io.Dir.path.basename(self.dir));
    }

    /// Opens a stored artifact in the store folder without following a link.
    /// A symlink, a FIFO, or another non-regular file is refused without a
    /// wait, as a corrupt store, the same answer `contains` and `reconcile`
    /// give for such an entry, so a link swapped in after `contains` never
    /// opens a file outside the store.
    fn openArtifactFile(dir: std.Io.Dir, handle: []const u8) !std.Io.File {
        return io_mod.openExistingReadOnlyRegularFile(dir, handle, .no_follow) catch |err| switch (err) {
            error.FileNotFound => return error.ArtifactNotFound,
            error.DurablePathUnsafe => return error.CorruptArtifactStore,
            else => return err,
        };
    }

    pub fn contains(self: *Store, handle: []const u8) !bool {
        try validateHandle(handle);
        if (self.blobs) |*capability| {
            const path = capability.blobPath(self.allocator, .browser_artifacts, handle) catch |err| return switch (err) {
                error.BlobNotFound => false,
                else => err,
            };
            self.allocator.free(path);
            return true;
        }
        var dir = self.openStoreDir() catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer dir.close(io_mod.getIo());
        var iter = dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (!std.mem.eql(u8, entry.name, handle)) continue;
            return switch (entry.kind) {
                .file => true,
                .sym_link => error.CorruptArtifactStore,
                else => error.CorruptArtifactStore,
            };
        }
        return false;
    }

    fn reconcile(self: *Store) !void {
        var dir = try self.openStoreDir();
        defer dir.close(io_mod.getIo());

        var used_bytes: usize = 0;
        var file_count: usize = 0;
        var iter = dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (isTempName(entry.name)) {
                try dir.deleteFile(io_mod.getIo(), entry.name);
                continue;
            }

            switch (entry.kind) {
                .file => {},
                .sym_link => return error.CorruptArtifactStore,
                else => return error.CorruptArtifactStore,
            }
            try validateHandle(entry.name);
            const stat = try dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.CorruptArtifactStore;
            used_bytes = checkedAdd(used_bytes, stat.size) catch return error.ArtifactQuotaExceeded;
            file_count += 1;
            if (used_bytes > self.limits.max_bytes or file_count > self.limits.max_files) {
                return error.ArtifactQuotaExceeded;
            }
        }

        self.used_bytes = used_bytes;
        self.file_count = file_count;
    }

    fn writeWithHandleForTest(self: *Store, alloc: Allocator, handle: []const u8, mime_type: []const u8, bytes: []const u8) !Artifact {
        return try self.writeWithOwnedHandle(alloc, try alloc.dupe(u8, handle), mime_type, bytes);
    }

    fn writeWithOwnedHandle(self: *Store, alloc: Allocator, handle: []u8, mime_type: []const u8, bytes: []const u8) !Artifact {
        errdefer alloc.free(handle);
        try validateHandle(handle);
        try self.ensureReady();

        const normalized_mime = try normalizedMime(alloc, mime_type);
        errdefer alloc.free(normalized_mime);
        const display_path = try self.pathForHandle(alloc, handle);
        errdefer alloc.free(display_path);
        const temp_name = try alloc.print("{s}.tmp.{d}", .{ handle, io_mod.nanoTimestamp() });
        defer alloc.free(temp_name);
        const zio = io_mod.getIo();
        var dir = try self.openStoreDir();
        defer dir.close(zio);

        try self.reserve(bytes.len);
        var committed = false;
        errdefer if (!committed) self.rollback(bytes.len);

        // Set only once this call has made the temp file, so a failed
        // exclusive create never deletes a file another writer owns.
        var cleanup_temp = false;
        // A temp file this cannot remove is removed by the next `reconcile`.
        defer if (cleanup_temp) dir.deleteFile(zio, temp_name) catch {};

        {
            var file = try dir.createFile(zio, temp_name, .{ .exclusive = true });
            cleanup_temp = true;
            defer file.close(zio);
            try file.writeStreamingAll(zio, bytes);
            try file.sync(zio);
        }

        try std.Io.Dir.rename(dir, temp_name, dir, handle, zio);
        cleanup_temp = false;
        committed = true;

        return .{
            .handle = handle,
            .mime_type = normalized_mime,
            .byte_count = bytes.len,
            .display_path = display_path,
        };
    }

    fn reserve(self: *Store, byte_count: usize) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (byte_count > self.limits.max_bytes) return error.ArtifactQuotaExceeded;
        if (self.used_bytes > self.limits.max_bytes - byte_count) return error.ArtifactQuotaExceeded;
        if (self.file_count >= self.limits.max_files) return error.ArtifactFileCapExceeded;
        self.used_bytes += byte_count;
        self.file_count += 1;
    }

    fn ensureReady(self: *Store) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.ready) return;
        const session_dir = std.Io.Dir.path.dirname(self.dir) orelse
            return error.CorruptArtifactStore;
        const root = std.Io.Dir.path.dirname(session_dir) orelse
            return error.CorruptArtifactStore;
        try ensureArtifactDir(root);
        try self.reconcile();
        self.ready = true;
    }

    fn rollback(self: *Store, byte_count: usize) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.used_bytes -= @min(self.used_bytes, byte_count);
        if (self.file_count > 0) self.file_count -= 1;
    }

    fn pathForHandle(self: *const Store, alloc: Allocator, handle: []const u8) ![]u8 {
        try validateHandle(handle);
        return std.Io.Dir.path.join(alloc, &.{ self.dir, handle });
    }

    fn usedBytesForTest(self: *Store) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.used_bytes;
    }

    fn fileCountForTest(self: *Store) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.file_count;
    }

    fn reserveForTest(self: *Store, byte_count: usize) !void {
        try self.reserve(byte_count);
    }

    fn rollbackForTest(self: *Store, byte_count: usize) void {
        self.rollback(byte_count);
    }
};

/// Makes `artifacts/web-fetch` under the session folder through open folders
/// only: each step works inside the folder the step before checked, so a
/// folder swapped for a link between two steps is never followed.
fn ensureArtifactDir(session_path: []const u8) !void {
    const zio = io_mod.getIo();
    var session = try std.Io.Dir.openDirAbsolute(zio, session_path, .{ .iterate = true });
    defer session.close(zio);
    var artifacts = try ensureManagedDir(session, "artifacts");
    defer artifacts.close(zio);
    var web_fetch = try ensureManagedDir(artifacts, "web-fetch");
    web_fetch.close(zio);
}

/// Makes one managed folder of the store under `parent` when it is missing,
/// checks that it is a private folder and not a link, and returns it open.
/// The caller closes the returned folder.
fn ensureManagedDir(parent: std.Io.Dir, child_name: []const u8) !std.Io.Dir {
    const zio = io_mod.getIo();
    for (0..2) |_| {
        var child = openManagedChild(parent, child_name) catch |err| switch (err) {
            error.FileNotFound => {
                parent.createDir(zio, child_name, std.Io.File.Permissions.fromMode(0o700)) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => continue,
                    error.NotDir, error.SymLinkLoop => return error.CorruptArtifactStore,
                    else => return create_err,
                };
                io_mod.syncVerifiedDir(parent) catch return error.CorruptArtifactStore;
                continue;
            },
            else => return err,
        };
        errdefer child.close(zio);
        child.setPermissions(zio, std.Io.File.Permissions.fromMode(0o700)) catch
            return error.CorruptArtifactStore;
        const stat = try child.stat(zio);
        if (stat.kind != .directory or stat.permissions.toMode() & 0o777 != 0o700) {
            return error.CorruptArtifactStore;
        }
        return child;
    }
    return error.CorruptArtifactStore;
}

/// Opens one managed folder of the store under `parent` without following a
/// link. A link or a non-folder at that name is a corrupt store. The caller
/// closes the returned folder.
fn openManagedChild(parent: std.Io.Dir, child_name: []const u8) !std.Io.Dir {
    return parent.openDir(io_mod.getIo(), child_name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return error.CorruptArtifactStore,
        else => return err,
    };
}

fn checkedAdd(a: usize, b: u64) !usize {
    if (b > std.math.maxInt(usize)) return error.Overflow;
    const rhs: usize = @intCast(b);
    if (a > std.math.maxInt(usize) - rhs) return error.Overflow;
    return a + rhs;
}

fn normalizedMime(alloc: Allocator, mime_type: []const u8) ![]u8 {
    const parameter_start = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const trimmed = std.mem.trim(u8, mime_type[0..parameter_start], " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, "application/octet-stream");
    const out = try alloc.alloc(u8, trimmed.len);
    for (trimmed, 0..) |byte, index| out[index] = std.ascii.toLower(byte);
    return out;
}

pub fn extensionForMime(mime_type: []const u8) []const u8 {
    const parameter_start = std.mem.findScalar(u8, mime_type, ';') orelse mime_type.len;
    const trimmed = std.mem.trim(u8, mime_type[0..parameter_start], " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "application/pdf")) return "pdf";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/png")) return "png";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/jpeg")) return "jpg";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/gif")) return "gif";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/webp")) return "webp";
    if (std.ascii.eqlIgnoreCase(trimmed, "image/svg+xml")) return "svg";
    if (std.ascii.eqlIgnoreCase(trimmed, "application/zip")) return "zip";
    return "bin";
}

fn makeHandle(alloc: Allocator, extension: []const u8) ![]u8 {
    var random_bytes: [8]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
    return alloc.print("artifact-{d}-{s}.{s}", .{ io_mod.nanoTimestamp(), &random_hex, extension });
}

fn isTempName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".artifact-") or std.mem.find(u8, name, ".tmp.") != null;
}

fn validateHandle(handle: []const u8) !void {
    if (handle.len == 0 or handle.len > 160) return error.InvalidArtifactHandle;
    if (!std.mem.startsWith(u8, handle, "artifact-")) return error.InvalidArtifactHandle;
    if (std.mem.find(u8, handle, "..") != null) return error.InvalidArtifactHandle;
    for (handle) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.';
        if (!ok) return error.InvalidArtifactHandle;
    }
    if (!hasAllowedExtension(handle)) return error.InvalidArtifactHandle;
}

fn hasAllowedExtension(handle: []const u8) bool {
    inline for (.{ ".pdf", ".png", ".jpg", ".gif", ".webp", ".svg", ".zip", ".bin" }) |ext| {
        if (std.mem.endsWith(u8, handle, ext)) return true;
    }
    return false;
}

fn createFileAbsolute(path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

test "FXC-2762: a FIFO artifact is refused at once as a corrupt store, and the open never waits for a writer" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "artifact-fifo.bin" });
    defer alloc.free(path);
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);
    try testing_fifo.makeFifo(path_z.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(path_z.ptr);
    defer guard.finish();
    const opened = Store.openArtifactFile(tmp.dir, "artifact-fifo.bin");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.CorruptArtifactStore, opened);
}

test "FXC-2762: a regular artifact opens through the regular-file helper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "artifact-plain.bin", .data = "artifact body" });
    var file = try Store.openArtifactFile(tmp.dir, "artifact-plain.bin");
    defer file.close(io_mod.getIo());
    var buffer: [32]u8 = undefined;
    const len = try file.readPositionalAll(io_mod.getIo(), &buffer, 0);
    try std.testing.expectEqualStrings("artifact body", buffer[0..len]);
}

test "FXC-2788: a symlink artifact is refused as a corrupt store, and its target is never opened" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "outside.bin", .data = "outside body" });
    tmp.dir.symLink(io_mod.getIo(), "outside.bin", "artifact-live-link.bin", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(io_mod.getIo(), "missing.bin", "artifact-dangling-link.bin", .{ .is_directory = false });
    for ([_][]const u8{ "artifact-live-link.bin", "artifact-dangling-link.bin" }) |name| {
        try std.testing.expectError(error.CorruptArtifactStore, Store.openArtifactFile(tmp.dir, name));
    }
}

test "FXC-2810: a symlinked store folder is refused by contains and read, and the folder it names is never read" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    // Each layout puts the link at one managed name: `web-fetch`, then `artifacts`.
    const layouts = [_]struct { session: []const u8, link: []const u8, target: []const u8, outside: []const u8 }{
        .{ .session = "sess-a", .link = "sess-a/artifacts/web-fetch", .target = "../../outside-a", .outside = "outside-a" },
        .{ .session = "sess-b", .link = "sess-b/artifacts", .target = "../outside-b", .outside = "outside-b/web-fetch" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (layouts) |layout| {
        try tmp.dir.createDirPath(zio, layout.outside);
        const escape = try std.Io.Dir.path.join(alloc, &.{ layout.outside, "artifact-escape.bin" });
        defer alloc.free(escape);
        try tmp.dir.writeFile(zio, .{ .sub_path = escape, .data = "OUTSIDE" });
        const link_parent = std.Io.Dir.path.dirname(layout.link).?;
        try tmp.dir.createDirPath(zio, link_parent);
        tmp.dir.symLink(zio, layout.target, layout.link, .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied => return error.SkipZigTest,
            else => return err,
        };
        const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, layout.session);
        defer alloc.free(session_dir);
        var store = try Store.init(alloc, session_dir);
        defer store.deinit();
        try std.testing.expectError(error.CorruptArtifactStore, store.contains("artifact-escape.bin"));
        try std.testing.expectError(error.CorruptArtifactStore, store.read(alloc, "artifact-escape.bin", 64));
    }
}

test "FXC-2810: a store folder swapped for a link after the store is ready takes no write" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(zio, "sess");
    try tmp.dir.createDirPath(zio, "outside");
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(session_dir);
    var store = try Store.init(alloc, session_dir);
    defer store.deinit();
    var first = try store.write(alloc, "application/pdf", "first");
    first.deinit(alloc);

    try std.Io.Dir.rename(tmp.dir, "sess/artifacts/web-fetch", tmp.dir, "sess/artifacts/old-web-fetch", zio);
    tmp.dir.symLink(zio, "../../outside", "sess/artifacts/web-fetch", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectError(error.CorruptArtifactStore, store.write(alloc, "application/pdf", "second"));

    var outside = try tmp.dir.openDir(zio, "outside", .{ .iterate = true });
    defer outside.close(zio);
    var iter = outside.iterate();
    try std.testing.expect((try iter.next(zio)) == null);
}

test "FXC-2827: the store setup makes web-fetch inside the artifacts folder it checked, even after that name is swapped for a link" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(zio, "sess");
    try tmp.dir.createDirPath(zio, "outside");
    var session = try tmp.dir.openDir(zio, "sess", .{ .iterate = true });
    defer session.close(zio);
    var artifacts = try ensureManagedDir(session, "artifacts");
    defer artifacts.close(zio);

    // The swap that a concurrent writer could make between the two setup steps.
    try std.Io.Dir.rename(tmp.dir, "sess/artifacts", tmp.dir, "sess/artifacts-checked", zio);
    tmp.dir.symLink(zio, "../outside", "sess/artifacts", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    var web_fetch = try ensureManagedDir(artifacts, "web-fetch");
    web_fetch.close(zio);

    var checked = try tmp.dir.openDir(zio, "sess/artifacts-checked/web-fetch", .{});
    checked.close(zio);
    var outside = try tmp.dir.openDir(zio, "outside", .{ .iterate = true });
    defer outside.close(zio);
    var iter = outside.iterate();
    try std.testing.expect((try iter.next(zio)) == null);
}

test "FXC-2827: read gives ArtifactNotFound for a missing artifact, also before the store folder exists, and refuses a bad name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.init(alloc, session_dir);
    defer store.deinit();
    try std.testing.expectError(error.ArtifactNotFound, store.read(alloc, "artifact-missing.bin", 64));
    try std.testing.expectError(error.InvalidArtifactHandle, store.read(alloc, "../artifact-escape.bin", 64));

    var written = try store.write(alloc, "application/pdf", "body");
    defer written.deinit(alloc);
    try std.testing.expectError(error.ArtifactNotFound, store.read(alloc, "artifact-missing.bin", 64));
    const body = try store.read(alloc, written.handle, 64);
    defer alloc.free(body);
    try std.testing.expectEqualStrings("body", body);
}

test "web_fetch binary artifact write is byte exact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);

    var store = try Store.init(alloc, session_dir);
    defer store.deinit();

    const bytes = "\x00pdf bytes\xff";
    var artifact = try store.write(alloc, "application/pdf", bytes);
    defer artifact.deinit(alloc);

    const read_back = try store.read(alloc, artifact.handle, 1024);
    defer alloc.free(read_back);
    try std.testing.expectEqualSlices(u8, bytes, read_back);
}

test "web_fetch on a v2 session keeps a download as a blob the model opens by path (D44, D49)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(blob_dir);
    var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    var store = try Store.initBlobs(alloc, &capability, "kYIGy8ik0H3K");
    defer store.deinit();
    try std.testing.expectEqualStrings("sessions-v2:kYIGy8ik0H3K", store.id());
    const bytes = "%PDF-1.7\x00 binary \xff";
    var artifact = try store.write(alloc, "application/pdf; charset=binary", bytes);
    defer artifact.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, artifact.handle, "artifact-"));
    try std.testing.expect(std.mem.endsWith(u8, artifact.handle, ".pdf"));
    try std.testing.expectEqualStrings("application/pdf", artifact.mime_type);
    try std.testing.expectEqual(@as(usize, 1), memory.count());

    // The path is the blob's own read-only file.
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), artifact.display_path, .{});
    defer file.close(io_mod.getIo());
    var buffer: [64]u8 = undefined;
    const len = try file.readPositionalAll(io_mod.getIo(), &buffer, 0);
    try std.testing.expectEqualSlices(u8, bytes, buffer[0..len]);
    try std.testing.expectError(error.AccessDenied, std.Io.Dir.openFileAbsolute(io_mod.getIo(), artifact.display_path, .{ .mode = .read_write }));
    const read_back = try store.read(alloc, artifact.handle, 1024);
    defer alloc.free(read_back);
    try std.testing.expectEqualSlices(u8, bytes, read_back);
    try std.testing.expect(try store.contains(artifact.handle));
    try std.testing.expect(!try store.contains("artifact-" ++ text_utils.repeat("0", 64) ++ ".pdf"));
    try std.testing.expectError(error.ArtifactNotFound, store.read(alloc, "artifact-" ++ text_utils.repeat("0", 64) ++ ".pdf", 1024));

    // The same download is the same blob; the limits still count.
    var again = try store.write(alloc, "application/pdf", bytes);
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(artifact.handle, again.handle);
    try std.testing.expectEqual(@as(usize, 1), memory.count());
    var capped = try Store.initBlobs(alloc, &capability, "kYIGy8ik0H3K");
    defer capped.deinit();
    capped.limits = .{ .max_bytes = 4, .max_files = 4 };
    try std.testing.expectError(error.ArtifactQuotaExceeded, capped.write(alloc, "application/pdf", bytes));
    try std.testing.expectEqual(@as(usize, 0), capped.usedBytesForTest());
}

test "web_fetch artifact quota reconciles existing files on resume" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    const artifact_dir = try std.Io.Dir.path.join(alloc, &.{ session_dir, relative_dir });
    defer alloc.free(artifact_dir);
    try config_runtime.makeAbsolutePath(artifact_dir);
    const existing_path = try std.Io.Dir.path.join(alloc, &.{ artifact_dir, "artifact-existing.bin" });
    defer alloc.free(existing_path);
    try createFileAbsolute(existing_path, "abc");

    var store = try Store.initWithLimits(alloc, session_dir, .{ .max_bytes = 4, .max_files = 2 });
    defer store.deinit();
    try std.testing.expectError(error.ArtifactQuotaExceeded, store.writeWithHandleForTest(alloc, "artifact-new.bin", "application/octet-stream", "xy"));
    try std.testing.expectEqual(@as(usize, 3), store.usedBytesForTest());
    try std.testing.expectEqual(@as(usize, 1), store.fileCountForTest());
}

test "web_fetch concurrent artifact reservations cannot exceed byte or file caps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.initWithLimits(alloc, session_dir, .{ .max_bytes = 3, .max_files = 1 });
    defer store.deinit();

    try store.reserveForTest(2);
    defer store.rollbackForTest(2);

    try std.testing.expectError(error.ArtifactQuotaExceeded, store.reserveForTest(2));
    try std.testing.expectEqual(@as(usize, 2), store.usedBytesForTest());
    try std.testing.expectEqual(@as(usize, 1), store.fileCountForTest());
}

test "web_fetch failed artifact write rolls back quota reservation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.initWithLimits(alloc, session_dir, .{ .max_bytes = 3, .max_files = 1 });
    defer store.deinit();
    try store.ensureReady();

    const final_dir = try std.Io.Dir.path.join(alloc, &.{ store.dir, "artifact-conflict.bin" });
    defer alloc.free(final_dir);
    try config_runtime.makeAbsolutePath(final_dir);

    try std.testing.expectError(error.IsDir, store.writeWithHandleForTest(alloc, "artifact-conflict.bin", "application/octet-stream", "ab"));
    try std.testing.expectEqual(@as(usize, 0), store.usedBytesForTest());
    try std.testing.expectEqual(@as(usize, 0), store.fileCountForTest());

    var artifact = try store.writeWithHandleForTest(alloc, "artifact-ok.bin", "application/octet-stream", "ab");
    defer artifact.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), store.usedBytesForTest());
    try std.testing.expectEqual(@as(usize, 1), store.fileCountForTest());
}

test "web_fetch artifact store refuses symlinks and partial temp files deterministically" {
    const alloc = std.testing.allocator;

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(session_dir);
        const artifact_dir = try std.Io.Dir.path.join(alloc, &.{ session_dir, relative_dir });
        defer alloc.free(artifact_dir);
        try config_runtime.makeAbsolutePath(artifact_dir);
        const temp_path = try std.Io.Dir.path.join(alloc, &.{ artifact_dir, ".artifact-leftover.tmp" });
        defer alloc.free(temp_path);
        try createFileAbsolute(temp_path, "partial");

        var store = try Store.init(alloc, session_dir);
        defer store.deinit();
        try store.ensureReady();
        try std.testing.expect(!try store.contains("artifact-leftover.bin"));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), temp_path));
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "artifacts/web-fetch");
        tmp.dir.symLink(io_mod.getIo(), "target", "artifacts/web-fetch/artifact-link.bin", .{ .is_directory = false }) catch |err| switch (err) {
            error.AccessDenied => return error.SkipZigTest,
            else => return err,
        };
        const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(session_dir);
        var store = try Store.init(alloc, session_dir);
        defer store.deinit();
        try std.testing.expectError(error.CorruptArtifactStore, store.ensureReady());
    }
}

test "web_fetch artifact store rejects a symlinked store directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "artifacts");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    tmp.dir.symLink(io_mod.getIo(), "../outside", "artifacts/web-fetch", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);

    var store = try Store.init(alloc, session_dir);
    defer store.deinit();
    try std.testing.expectError(error.CorruptArtifactStore, store.ensureReady());
}

test "web_fetch artifact store creates private managed directories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);

    var store = try Store.init(alloc, session_dir);
    defer store.deinit();

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "artifacts", .{ .follow_symlinks = false }),
    );
    var artifact = try store.write(alloc, "text/plain", "created lazily");
    defer artifact.deinit(alloc);

    const artifacts_stat = try tmp.dir.statFile(io_mod.getIo(), "artifacts", .{ .follow_symlinks = false });
    const web_fetch_stat = try tmp.dir.statFile(io_mod.getIo(), "artifacts/web-fetch", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), artifacts_stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), web_fetch_stat.permissions.toMode() & 0o777);
}

test "web_fetch corrupt durable artifact store fails instead of degrading to storeless metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    const artifact_dir = try std.Io.Dir.path.join(alloc, &.{ session_dir, relative_dir });
    defer alloc.free(artifact_dir);
    try config_runtime.makeAbsolutePath(artifact_dir);
    const corrupt_path = try std.Io.Dir.path.join(alloc, &.{ artifact_dir, "not-managed.bin" });
    defer alloc.free(corrupt_path);
    try createFileAbsolute(corrupt_path, "corrupt");

    var store = try Store.init(alloc, session_dir);
    defer store.deinit();
    try std.testing.expectError(error.InvalidArtifactHandle, store.ensureReady());
}
