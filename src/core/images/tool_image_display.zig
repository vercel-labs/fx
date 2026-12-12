//! Copies of tool images that the person's terminal reads to draw them in
//! the transcript (`src/ui/terminal/inline_images.zig`).
//!
//! A terminal that draws images takes one by file name, so fx's frames never
//! carry image bytes. A host whose terminal draws images makes one `Store`
//! and gives it to its turns (`Config.tool_image_display`); every other host
//! leaves it out, and a turn then does no image work for display.
//!
//! The store owns one private folder under the temporary folder, made when
//! the first image arrives and removed with the store. Each image is a file
//! named by the hash of its data, so the same image is written once, and the
//! folder holds a bounded number of them (`max_images`).

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const image_data = @import("image_data.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const folder_prefix = "fx-images-";
const folder_suffix_bytes = 8;
const private_dir: std.Io.File.Permissions = .fromMode(0o700);
const private_file: std.Io.File.Permissions = .fromMode(0o600);

/// The most images the store keeps (R3.7). The oldest file goes first. The
/// transcript owes the terminal at most as many (`inline_images.Screen`).
pub const max_images = 64;

/// A PNG's signature and its size are its first 24 bytes, which 32
/// characters of base64 hold.
const header_bytes = 24;
const header_encoded_bytes = 32;
/// A file's name without `.png`: 32 hex digits of the hash of its data.
const name_bytes = 32;

pub const Store = struct {
    /// Frees `dir_path` and holds an image's bytes while they are written.
    /// Turns on any thread use it, so it must be safe from every thread.
    alloc: Allocator,
    /// The store's folder, absolute. Owned.
    dir_path: []u8,
    /// Guards every field below it.
    mutex: std.Io.Mutex = .init,
    /// The files in the folder, oldest first, by name.
    names: [max_images][name_bytes]u8 = undefined,
    names_len: usize = 0,
    /// Set once a view made the folder, so only a folder this store made
    /// is removed.
    made_dir: bool = false,
    /// Set by `removeFolder`: a turn that ends later writes nothing.
    closed: bool = false,

    /// Names the store's folder. Touches no disk, so a host can make the
    /// store before its first paint.
    pub fn init(alloc: Allocator) Allocator.Error!Store {
        var suffix: [folder_suffix_bytes]u8 = undefined;
        io_mod.getIo().random(&suffix);
        const hex = std.fmt.bytesToHex(suffix, .lower);
        const tmp = std.mem.trimEnd(u8, io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp", "/");
        return .{
            .alloc = alloc,
            .dir_path = try alloc.print("{s}/" ++ folder_prefix ++ "{s}", .{ tmp, &hex }),
        };
    }

    /// Removes the folder and every image in it.
    pub fn deinit(self: *Store) void {
        self.removeFolder();
        self.alloc.free(self.dir_path);
        self.* = undefined;
    }

    /// Removes the folder and every image in it, and keeps the store's
    /// memory: for a process exit, which frees nothing. No image is written
    /// after it. A folder that an fx ended by a signal leaves behind stays
    /// until the system clears its temporary folder.
    pub fn removeFolder(self: *Store) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.names_len = 0;
        if (!self.made_dir) return;
        self.made_dir = false;
        std.Io.Dir.cwd().deleteTree(io, self.dir_path) catch |err| {
            debug_trace.logf("images", "display folder not removed err={t}", .{err});
        };
    }

    /// One view for each PNG among `images`, in order, in `arena`. An image
    /// that is not a PNG, or that could not be written, has no view: the
    /// transcript then shows the call without it. Safe from any thread.
    pub fn views(self: *Store, arena: Allocator, images: []const types.ToolImage) Allocator.Error![]const types.ToolImageView {
        var out: std.ArrayList(types.ToolImageView) = try .initCapacity(arena, images.len);
        for (images) |image| {
            const view = self.viewOf(arena, image) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    debug_trace.logf("images", "image not shown bytes={d} err={t}", .{ image.data.len, err });
                    continue;
                },
            };
            out.appendAssumeCapacity(view);
        }
        return out.items;
    }

    /// Only the view's path is kept in `arena`, which a turn's history
    /// holds: the image's bytes are decoded into `self.alloc` for the write
    /// and freed, and not decoded at all for an image that is no PNG or is
    /// already in the folder.
    fn viewOf(self: *Store, arena: Allocator, image: types.ToolImage) !types.ToolImageView {
        if (image.data.len > image_data.max_encoded_image_bytes) return error.ImageTooLarge;
        if (image.data.len < header_encoded_bytes) return error.NotPng;
        const decoder = std.base64.standard.Decoder;
        var header: [header_bytes]u8 = undefined;
        try decoder.decode(&header, image.data[0..header_encoded_bytes]);
        // The bytes decide, not the type the tool named.
        const media_type = image_data.detectMediaTypeFromBytes(&header) orelse return error.NotPng;
        if (!std.mem.eql(u8, media_type, "image/png")) return error.NotPng;
        const size = image_data.imageDimensions(&header) orelse return error.NotPng;
        if (size.width == 0 or size.height == 0) return error.NotPng;

        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(image.data, &digest, .{});
        const name = std.fmt.bytesToHex(digest[0 .. name_bytes / 2].*, .lower);
        const path = try arena.print("{s}/{s}.png", .{ self.dir_path, &name });

        if (try self.needsFile(&name)) {
            // Outside the lock, so one large image holds up neither another
            // turn's image nor the exit.
            const bytes = try self.alloc.alloc(u8, try decoder.calcSizeForSlice(image.data));
            defer self.alloc.free(bytes);
            try decoder.decode(bytes, image.data);
            try self.write(path, &name, bytes);
        }
        return .{ .path = path, .width_px = size.width, .height_px = size.height };
    }

    /// Whether the folder lacks the file `name`. Makes the folder first.
    fn needsFile(self: *Store, name: *const [name_bytes]u8) !bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return error.StoreClosed;
        if (self.holds(name)) return false;
        std.Io.Dir.createDirAbsolute(io, self.dir_path, private_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        self.made_dir = true;
        return true;
    }

    fn holds(self: *const Store, name: *const [name_bytes]u8) bool {
        for (self.names[0..self.names_len]) |*held| {
            if (std.mem.eql(u8, held, name)) return true;
        }
        return false;
    }

    /// Writes `bytes` at `path` and removes the oldest file when the folder
    /// is full. The bytes go to a file of the writer's own, with no lock
    /// held, and take the name in one rename under the lock, so the terminal
    /// never reads part of a file and two turns with the same image keep one.
    fn write(self: *Store, path: []const u8, name: *const [name_bytes]u8, bytes: []const u8) !void {
        const io = io_mod.getIo();
        var suffix: [folder_suffix_bytes]u8 = undefined;
        io.random(&suffix);
        const hex = std.fmt.bytesToHex(suffix, .lower);
        var temp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const temp_path = std.mem.print(&temp_buf, "{s}.{s}.tmp", .{ path, &hex }) catch return error.NameTooLong;
        var renamed = false;
        // The write's own error is what the caller hears; a part of a file
        // left here goes with the folder.
        defer if (!renamed) std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};
        {
            var file = try std.Io.Dir.createFileAbsolute(io, temp_path, .{ .truncate = true, .permissions = private_file });
            defer file.close(io);
            try file.writeStreamingAll(io, bytes);
        }

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return error.StoreClosed;
        // Another turn wrote the same image meanwhile.
        if (self.holds(name)) return;
        // Named before the rename, so a full folder that cannot name its
        // oldest file takes no new one.
        var oldest_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const oldest: ?[]const u8 = if (self.names_len == max_images)
            std.mem.print(&oldest_buf, "{s}/{s}.png", .{ self.dir_path, &self.names[0] }) catch return error.NameTooLong
        else
            null;
        try std.Io.Dir.renameAbsolute(temp_path, path, io);
        renamed = true;

        if (oldest) |oldest_path| {
            std.Io.Dir.deleteFileAbsolute(io, oldest_path) catch |err| {
                debug_trace.logf("images", "oldest image not removed err={t}", .{err});
            };
            @memmove(self.names[0 .. max_images - 1], self.names[1..max_images]);
            self.names_len -= 1;
        }
        self.names[self.names_len] = name.*;
        self.names_len += 1;
    }
};

fn testImage(alloc: Allocator, bytes: []const u8, mime_type: []const u8) !types.ToolImage {
    const encoder = std.base64.standard.Encoder;
    const data = try alloc.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(data, bytes);
    return .{ .data = data, .mime_type = try alloc.dupe(u8, mime_type) };
}

fn testStore(alloc: Allocator, tmp: *std.testing.TmpDir) !Store {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    return .{ .alloc = alloc, .dir_path = try alloc.print("{s}/images", .{root}) };
}

test "a PNG gets a private file and its size; the same PNG is written once" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();

    const png = image_data.testPngHeader(1200, 675);
    const images = [_]types.ToolImage{ try testImage(arena, &png, "image/png"), try testImage(arena, &png, "image/png") };
    const got = try store.views(arena, &images);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(u32, 1200), got[0].width_px);
    try std.testing.expectEqual(@as(u32, 675), got[0].height_px);
    try std.testing.expectEqualStrings(got[0].path, got[1].path);
    try std.testing.expect(std.mem.startsWith(u8, got[0].path, store.dir_path));

    const read = io_mod.readRegularFile(arena, got[0].path, 1024);
    try std.testing.expectEqualSlices(u8, &png, read.bytes);
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), got[0].path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "an image that is not a PNG, or not base64, has no view" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();

    const jpeg = image_data.testJpeg(64, 64);
    const png = image_data.testPngHeader(40, 40);
    const images = [_]types.ToolImage{
        try testImage(arena, &jpeg, "image/jpeg"),
        .{ .data = try arena.dupe(u8, "not base64!"), .mime_type = try arena.dupe(u8, "image/png") },
        // The bytes decide, not the name the tool gave them.
        try testImage(arena, &jpeg, "image/png"),
        try testImage(arena, &png, "image/png"),
    };
    const got = try store.views(arena, &images);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u32, 40), got[0].width_px);
}

test "a store that showed nothing leaves no folder, and one that did removes it" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var idle = try testStore(alloc, &tmp);
    const idle_dir = try arena.dupe(u8, idle.dir_path);
    idle.deinit();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), idle_dir, .{}));

    var used = try testStore(alloc, &tmp);
    const used_dir = try arena.dupe(u8, used.dir_path);
    const png = image_data.testPngHeader(8, 8);
    const images = [_]types.ToolImage{try testImage(arena, &png, "image/png")};
    _ = try used.views(arena, &images);
    try std.Io.Dir.accessAbsolute(io_mod.getIo(), used_dir, .{});
    used.deinit();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), used_dir, .{}));
}

test "a store names its folder under the temporary folder and touches no disk until an image arrives" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc);
    defer store.deinit();
    const tmp = std.mem.trimEnd(u8, io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp", "/");
    try std.testing.expect(std.mem.startsWith(u8, store.dir_path, tmp));
    try std.testing.expect(std.mem.startsWith(u8, store.dir_path[tmp.len..], "/" ++ folder_prefix));
    try std.testing.expectEqual(tmp.len + 1 + folder_prefix.len + 2 * folder_suffix_bytes, store.dir_path.len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), store.dir_path, .{}));

    var other = try Store.init(alloc);
    defer other.deinit();
    try std.testing.expect(!std.mem.eql(u8, store.dir_path, other.dir_path));
}

test "a full folder loses its oldest image, and a removed folder takes no more" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();

    var first_path: []const u8 = "";
    var last_path: []const u8 = "";
    var width: u32 = 1;
    while (width <= max_images + 1) : (width += 1) {
        const png = image_data.testPngHeader(width, 8);
        const got = try store.views(arena, &.{try testImage(arena, &png, "image/png")});
        try std.testing.expectEqual(@as(usize, 1), got.len);
        if (width == 1) first_path = got[0].path;
        last_path = got[0].path;
    }
    try std.testing.expectEqual(@as(usize, max_images), store.names_len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), first_path, .{}));
    try std.Io.Dir.accessAbsolute(io_mod.getIo(), last_path, .{});

    store.removeFolder();
    const png = image_data.testPngHeader(500, 8);
    const late = try store.views(arena, &.{try testImage(arena, &png, "image/png")});
    try std.testing.expectEqual(@as(usize, 0), late.len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), store.dir_path, .{}));
}

test "showing an image keeps only its path in the turn's arena" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();

    // A PNG header and 512 KiB after it.
    const bytes = try alloc.alloc(u8, 512 * 1024);
    defer alloc.free(bytes);
    @memset(bytes, 0);
    const header = image_data.testPngHeader(64, 64);
    @memcpy(bytes[0..header.len], &header);
    const image = try testImage(alloc, bytes, "image/png");
    defer {
        alloc.free(image.data);
        alloc.free(image.mime_type);
    }

    const before = arena_state.queryCapacity();
    const got = try store.views(arena, &.{image});
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expect(arena_state.queryCapacity() - before < 16 * 1024);
}
