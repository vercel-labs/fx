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
//!
//! The store writes nothing until the host says that its terminal answered
//! the image query (`noteTerminalDraws`). From then on every close removes
//! the folder (`removeFolderForClose`, which the host gives the closer). A
//! folder that an fx ended by SIGKILL left goes when the next store makes
//! its own: each store holds a lock on its folder for as long as it runs,
//! and a folder whose lock is free is a dead fx's (`sweepLeftFolders`).

const builtin = @import("builtin");
const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_data = @import("image_data.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const folder_prefix = "fx-images-";
const folder_suffix_bytes = 8;
/// A folder's name while its store makes it, before its lock is held. The
/// sweep looks only at whole names, so it never takes a folder on its way.
const making_suffix = ".new";
const private_dir: std.Io.File.Permissions = .fromMode(0o700);
const private_file: std.Io.File.Permissions = .fromMode(0o600);

/// The most images the store keeps (RULES D8). The oldest file goes first. The
/// transcript owes the terminal at most as many (`inline_images.Screen`).
pub const max_images = 64;

/// A PNG's signature and its size are its first 24 bytes, which 32
/// characters of base64 hold.
const header_bytes = 24;
const header_encoded_bytes = 32;
/// A file's name without `.png`: 32 hex digits of the hash of its data.
const name_bytes = 32;
/// The widest and tallest image the store takes: no terminal draws a larger
/// one, so its rows would stay empty. Ghostty refuses more than this.
const max_side_px = 10_000;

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
    /// The folder this store made, open and locked for as long as it has
    /// it, so a sweep never takes it. Only a folder this store made is
    /// removed.
    dir: ?std.Io.Dir = null,
    /// Set by `removeFolder`: a turn that ends later writes nothing.
    closed: bool = false,
    /// The host's terminal answered the image query: until then the store
    /// makes no view and writes nothing. Read without the lock.
    terminal_draws: std.atomic.Value(bool) = .init(false),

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
        forgetForClose(self);
        self.removeFolder();
        self.alloc.free(self.dir_path);
        self.* = undefined;
    }

    /// The host's terminal answered the image query: `draws` says whether
    /// it draws images. Once it does, the store makes views, and every
    /// close removes its folder (`removeFolderForClose`). Call it where the
    /// store stays for the rest of its life.
    pub fn noteTerminalDraws(self: *Store, draws: bool) void {
        if (!draws) return;
        keepForClose(self);
        self.terminal_draws.store(true, .release);
    }

    /// Removes the folder and every image in it, and keeps the store's
    /// memory: for a process exit, which frees nothing. No image is written
    /// after it.
    pub fn removeFolder(self: *Store) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.names_len = 0;
        const dir = self.dir orelse return;
        self.dir = null;
        // First out of its name, under the store's lock: a turn that makes
        // its file from here on finds no folder, so the removal is one pass
        // that no file joins. The new name is a store's, and the folder's
        // own lock stays held until it is gone, so a sweep takes it only
        // once this fx is dead (`sweepLeftFolders`).
        var gone_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const removed = self.moveAway(io, &gone_buf);
        std.Io.Dir.cwd().deleteTree(io, removed) catch |err| {
            debug_trace.logf("images", "display folder not removed err={t}", .{err});
        };
        dir.close(io);
    }

    /// Moves the folder to a new store name beside it and returns the
    /// folder's path now, its own path when the move fails.
    fn moveAway(self: *Store, io: std.Io, buf: []u8) []const u8 {
        const base = std.Io.Dir.path.dirname(self.dir_path) orelse return self.dir_path;
        var suffix: [folder_suffix_bytes]u8 = undefined;
        io.random(&suffix);
        const hex = std.fmt.bytesToHex(suffix, .lower);
        const gone = std.mem.print(buf, "{s}/" ++ folder_prefix ++ "{s}", .{ base, &hex }) catch return self.dir_path;
        std.Io.Dir.renameAbsolute(self.dir_path, gone, io) catch |err| {
            debug_trace.logf("images", "display folder not moved before its removal err={t}", .{err});
            return self.dir_path;
        };
        return gone;
    }

    /// One view for each PNG among `images`, in order, in `arena`. An image
    /// that is not a PNG, or that could not be written, has no view: the
    /// transcript then shows the call without it. Before the terminal
    /// answered the image query, no image has a view. Safe from any thread.
    pub fn views(self: *Store, arena: Allocator, images: []const types.ToolImage) Allocator.Error![]const types.ToolImageView {
        if (!self.terminal_draws.load(.acquire)) return &.{};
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
        const decoder = base64_decode.standard;
        var header: [header_bytes]u8 = undefined;
        try decoder.decode(&header, image.data[0..header_encoded_bytes]);
        // The bytes decide, not the type the tool named.
        const media_type = image_data.detectMediaTypeFromBytes(&header) orelse return error.NotPng;
        if (!std.mem.eql(u8, media_type, "image/png")) return error.NotPng;
        const size = image_data.imageDimensions(&header) orelse return error.NotPng;
        if (size.width == 0 or size.height == 0) return error.NotPng;
        if (size.width > max_side_px or size.height > max_side_px) return error.ImageTooLarge;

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
            // Its size came from its header alone: a PNG whose rest is not
            // a PNG would take the rows and show nothing.
            if (!wholePng(bytes)) return error.NotPng;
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
        if (self.dir == null) self.dir = try self.makeFolder(io);
        return true;
    }

    /// Makes the store's folder, locked, after it removes the folders that
    /// dead fx processes left. The folder gets its name only once its lock
    /// is held, so a sweep that sees the name sees the lock.
    fn makeFolder(self: *Store, io: std.Io) !std.Io.Dir {
        const base = std.Io.Dir.path.dirname(self.dir_path) orelse return error.BadPathName;
        _ = sweepLeftFolders(io, base);
        var making_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const making = std.mem.print(&making_buf, "{s}" ++ making_suffix, .{self.dir_path}) catch return error.NameTooLong;
        try std.Io.Dir.createDirAbsolute(io, making, private_dir);
        var renamed = false;
        // The make's own error is what the caller hears; a folder left
        // under its making name is never read, and is the user's private
        // folder in the temporary folder.
        defer if (!renamed) std.Io.Dir.cwd().deleteTree(io, making) catch {};
        const dir = try std.Io.Dir.openDirAbsolute(io, making, lock_open);
        errdefer dir.close(io);
        // A folder of its own that it just made: nothing else holds the lock.
        if (!try folderLock(dir).tryLock(io, .exclusive)) return error.FolderLocked;
        try std.Io.Dir.renameAbsolute(making, self.dir_path, io);
        renamed = true;
        return dir;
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

/// The store that every close removes, once its terminal draws images.
/// Guards nothing of the store's own; `removeFolderForClose` takes it before
/// the store's lock, and nothing takes them the other way.
var close_mutex: std.Io.Mutex = .init;
var close_store: ?*Store = null;

fn keepForClose(store: *Store) void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    close_store = store;
}

fn forgetForClose(store: *Store) void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    if (close_store == store) close_store = null;
}

/// Removes the image folder of the store whose terminal draws images, for
/// a close: a close signal, a hang-up, or the exit's own end
/// (`closer.setRemoveFiles`). Safe from any thread.
pub fn removeFolderForClose() void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    if (close_store) |store| store.removeFolder();
}

/// How a folder opens for its lock: never through a link, and readable, as
/// a lock needs, where Linux would otherwise open it only as a path.
const lock_open: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

/// The open folder as a file, for its lock: an exclusive lock on the folder
/// says that its fx runs, and the system frees it however fx ends.
fn folderLock(dir: std.Io.Dir) std.Io.File {
    return .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
}

/// Removes the folders in `base` that a dead fx left, and returns how many.
/// A folder goes only when its name is a store's, it is this user's own
/// private folder and no link, and its lock is free. Nothing here fails the
/// caller: a folder it cannot judge stays, and the reason is traced.
fn sweepLeftFolders(io: std.Io, base: []const u8) usize {
    var base_dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch |err| {
        debug_trace.logf("images", "image folder sweep skipped err={t}", .{err});
        return 0;
    };
    defer base_dir.close(io);
    var removed: usize = 0;
    var entries = base_dir.iterate();
    while (true) {
        const entry = (entries.next(io) catch |err| {
            debug_trace.logf("images", "image folder sweep stopped err={t}", .{err});
            break;
        }) orelse break;
        if (!isFolderName(entry.name)) continue;
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        if (sweepFolder(io, base_dir, entry.name)) removed += 1;
    }
    return removed;
}

/// Whether `name` is a store's folder name: the prefix and 16 lowercase hex digits.
fn isFolderName(name: []const u8) bool {
    if (name.len != folder_prefix.len + 2 * folder_suffix_bytes or !std.mem.startsWith(u8, name, folder_prefix)) return false;
    for (name[folder_prefix.len..]) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn sweepFolder(io: std.Io, base_dir: std.Io.Dir, name: []const u8) bool {
    const dir = base_dir.openDir(io, name, lock_open) catch |err| {
        debug_trace.logf("images", "image folder sweep left name={s}: not opened err={t}", .{ name, err });
        return false;
    };
    defer dir.close(io);
    if (!ownPrivateFolder(dir)) {
        debug_trace.logf("images", "image folder sweep left name={s}: not this user's private folder", .{name});
        return false;
    }
    const free = folderLock(dir).tryLock(io, .exclusive) catch |err| {
        debug_trace.logf("images", "image folder sweep left name={s}: lock not tried err={t}", .{ name, err });
        return false;
    };
    // A running fx holds it.
    if (!free) return false;
    base_dir.deleteTree(io, name) catch |err| {
        debug_trace.logf("images", "image folder sweep left name={s}: not removed err={t}", .{ name, err });
        return false;
    };
    debug_trace.logf("images", "image folder sweep removed a dead fx's folder name={s}", .{name});
    return true;
}

/// Whether the open folder belongs to this user and only this user can use
/// it, as `tool_bridge/sweep.zig` asks of its socket folders.
fn ownPrivateFolder(dir: std.Io.Dir) bool {
    // A WebAssembly host makes no store, and has no user to ask about.
    if (comptime builtin.target.os.tag == .wasi) return false;
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var buf = std.mem.zeroes(linux.Statx);
        if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return false;
        return buf.uid == linux.geteuid() and buf.mode & 0o077 == 0;
    } else {
        var buf = std.mem.zeroes(std.c.Stat);
        if (std.c.fstat(dir.handle, &buf) != 0) return false;
        return buf.uid == std.c.geteuid() and buf.mode & 0o077 == 0;
    }
}

/// Whether `bytes` are a whole PNG: its signature, then chunks whose
/// lengths fit and whose checksums hold, from IHDR through at least one
/// IDAT to IEND. The pixels are the terminal's to decode.
fn wholePng(bytes: []const u8) bool {
    const signature = "\x89PNG\r\n\x1a\n";
    if (!std.mem.startsWith(u8, bytes, signature)) return false;
    var at: usize = signature.len;
    var has_data = false;
    var first = true;
    while (bytes.len - at >= 12) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (len > bytes.len - at - 12) return false;
        const kind_and_data = bytes[at + 4 ..][0 .. 4 + len];
        const kind = kind_and_data[0..4];
        const crc = std.mem.readInt(u32, bytes[at + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(kind_and_data) != crc) return false;
        if (first and !std.mem.eql(u8, kind, "IHDR")) return false;
        first = false;
        if (std.mem.eql(u8, kind, "IDAT")) has_data = true;
        if (std.mem.eql(u8, kind, "IEND")) return has_data;
        at += 12 + len;
    }
    return false;
}

test "a PNG check reads fuzzed bytes and calls whole only a PNG that starts with IHDR and has an IDAT and an IEND" {
    try std.testing.fuzz({}, fuzzWholePng, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x89PNG\r\n\x1a\n",
            "\x89PNG\x0d\x0a\x1a\x0a\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef\x00\x00\x00\x00IEND\xaeB`\x82",
            "\x89PNG\r\n\x1a\n\xff\xff\xff\xffIHDR",
            "\x89PNG\r\n\x1a\n\x00\x00\x00\x00IEND\xaeB`\x82",
        }) ++ @import("fuzz_corpus").whole_png.*),
    });
}

test "every saved input of the whole_png fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").whole_png, whole_png_buffer_bytes);
}

/// The most bytes of an input that `fuzzWholePng` reads.
const whole_png_buffer_bytes = 4096;

fn fuzzWholePng(_: void, smith: *std.testing.Smith) !void {
    var input: [whole_png_buffer_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    if (!wholePng(bytes)) return;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n"));
    try std.testing.expectEqualStrings("IHDR", bytes[12..16]);
    try std.testing.expect(std.mem.find(u8, bytes, "IDAT") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "IEND") != null);
}

fn testImage(alloc: Allocator, bytes: []const u8, mime_type: []const u8) !types.ToolImage {
    const encoder = std.base64.standard.Encoder;
    const data = try alloc.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(data, bytes);
    return .{ .data = data, .mime_type = try alloc.dupe(u8, mime_type) };
}

/// A store whose terminal answered the image query, with its folder in `tmp`.
fn testStore(alloc: Allocator, tmp: *std.testing.TmpDir) !Store {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    return .{ .alloc = alloc, .dir_path = try alloc.print("{s}/" ++ folder_prefix ++ "00000000000000aa", .{root}), .terminal_draws = .init(true) };
}

/// Test fixture shared by image tests: a whole PNG of `width` by `height`
/// whose one IDAT holds `data_len` zero bytes, whole as `wholePng` reads it,
/// not one a terminal decodes. Owned by the caller.
pub fn testPng(alloc: Allocator, width: u32, height: u32, data_len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 2, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    try appendTestChunk(alloc, &out, "IHDR", &ihdr);
    const data = try alloc.alloc(u8, data_len);
    defer alloc.free(data);
    @memset(data, 0);
    try appendTestChunk(alloc, &out, "IDAT", data);
    try appendTestChunk(alloc, &out, "IEND", "");
    return out.toOwnedSlice(alloc);
}

fn appendTestChunk(alloc: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len);
    const start = out.items.len;
    try out.appendSlice(alloc, kind);
    try out.appendSlice(alloc, data);
    var crc: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(out.items[start..]), .big);
    try out.appendSlice(alloc, &crc);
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

    const png = try testPng(arena, 1200, 675, 16);
    const images = [_]types.ToolImage{ try testImage(arena, png, "image/png"), try testImage(arena, png, "image/png") };
    const got = try store.views(arena, &images);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(u32, 1200), got[0].width_px);
    try std.testing.expectEqual(@as(u32, 675), got[0].height_px);
    try std.testing.expectEqualStrings(got[0].path, got[1].path);
    try std.testing.expect(std.mem.startsWith(u8, got[0].path, store.dir_path));

    const read = io_mod.readRegularFile(arena, got[0].path, 1024);
    try std.testing.expectEqualSlices(u8, png, read.bytes);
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
    const png = try testPng(arena, 40, 40, 16);
    const images = [_]types.ToolImage{
        try testImage(arena, &jpeg, "image/jpeg"),
        .{ .data = try arena.dupe(u8, "not base64!"), .mime_type = try arena.dupe(u8, "image/png") },
        // The bytes decide, not the name the tool gave them.
        try testImage(arena, &jpeg, "image/png"),
        try testImage(arena, png, "image/png"),
    };
    const got = try store.views(arena, &images);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u32, 40), got[0].width_px);
}

test "a PNG whose header claims a size it cannot back takes no rows" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();

    // A real header, then bytes that are no PNG.
    var liar: [2048]u8 = undefined;
    @memset(&liar, 0x5a);
    const header = image_data.testPngHeader(1000, 1000);
    @memcpy(liar[0..header.len], &header);
    // Whole, but larger than any terminal draws.
    const huge = try testPng(arena, max_side_px + 1, 10, 16);
    // Whole, then cut short.
    const whole = try testPng(arena, 30, 20, 64);
    const images = [_]types.ToolImage{
        try testImage(arena, &liar, "image/png"),
        try testImage(arena, huge, "image/png"),
        try testImage(arena, whole[0 .. whole.len - 4], "image/png"),
    };
    try std.testing.expectEqual(@as(usize, 0), (try store.views(arena, &images)).len);

    // One changed byte breaks its chunk's checksum.
    const flipped = try arena.dupe(u8, whole);
    flipped[40] ^= 1;
    try std.testing.expect(!wholePng(flipped));
    try std.testing.expect(wholePng(whole));
    try std.testing.expectEqual(@as(usize, max_side_px), (try store.views(arena, &.{try testImage(arena, try testPng(arena, max_side_px, 10, 16), "image/png")}))[0].width_px);
}

test "a store makes no view and writes nothing until its terminal answers the image query" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(alloc, &tmp);
    defer store.deinit();
    store.terminal_draws = .init(false);

    const images = [_]types.ToolImage{try testImage(arena, try testPng(arena, 8, 8, 16), "image/png")};
    try std.testing.expectEqual(@as(usize, 0), (try store.views(arena, &images)).len);
    store.noteTerminalDraws(false);
    try std.testing.expectEqual(@as(usize, 0), (try store.views(arena, &images)).len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), store.dir_path, .{}));

    store.noteTerminalDraws(true);
    try std.testing.expectEqual(@as(usize, 1), (try store.views(arena, &images)).len);
}

test "a close removes the folder of the store whose terminal draws images, and of no store once it is gone" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();

    var store = try testStore(alloc, &tmp);
    store.terminal_draws = .init(false);
    store.noteTerminalDraws(true);
    const images = [_]types.ToolImage{try testImage(arena, try testPng(arena, 8, 8, 16), "image/png")};
    _ = try store.views(arena, &images);
    try std.Io.Dir.accessAbsolute(io, store.dir_path, .{});
    removeFolderForClose();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, store.dir_path, .{}));
    // The close also ends its writes.
    try std.testing.expectEqual(@as(usize, 0), (try store.views(arena, &images)).len);
    store.deinit();
    removeFolderForClose();
    try std.testing.expect(close_store == null);
}

test "a dead fx's image folder is swept, and a running fx's, another user's kind, and one on its way are not" {
    if (comptime !(builtin.target.os.tag == .linux or builtin.target.os.tag.isDarwin())) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = io_mod.getIo();

    // Running: a store that made its folder holds its lock.
    var running = try testStore(alloc, &tmp);
    defer running.deinit();
    _ = try running.views(arena, &.{try testImage(arena, try testPng(arena, 8, 8, 16), "image/png")});
    const running_name = std.Io.Dir.path.basename(running.dir_path);
    // Dead: the same folder with no lock, as SIGKILL leaves it.
    const dead = folder_prefix ++ "00000000000000bb";
    try tmp.dir.createDir(io, dead, private_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = dead ++ "/a.png", .data = "x" });
    // Open to others: no store made it.
    const open = folder_prefix ++ "00000000000000cc";
    try tmp.dir.createDir(io, open, .fromMode(0o755));
    // On its way: a store makes it under another name.
    const making = folder_prefix ++ "00000000000000dd" ++ making_suffix;
    try tmp.dir.createDir(io, making, private_dir);
    // A link to a dead folder.
    const link = folder_prefix ++ "00000000000000ee";
    try tmp.dir.symLink(io, dead, link, .{ .is_directory = true });
    // Not a store's name.
    const other = folder_prefix ++ "notours";
    try tmp.dir.createDir(io, other, private_dir);

    const base = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    try std.testing.expectEqual(@as(usize, 1), sweepLeftFolders(io, base));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, dead, .{}));
    for ([_][]const u8{ running_name, open, making, other }) |kept| try tmp.dir.access(io, kept, .{});
    try tmp.dir.access(io, link, .{ .follow_symlinks = false });

    // A store that makes its folder sweeps first.
    try tmp.dir.createDir(io, dead, private_dir);
    var next: Store = .{ .alloc = alloc, .dir_path = try alloc.print("{s}/" ++ folder_prefix ++ "00000000000000ff", .{base}), .terminal_draws = .init(true) };
    defer next.deinit();
    _ = try next.views(arena, &.{try testImage(arena, try testPng(arena, 9, 9, 16), "image/png")});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, dead, .{}));
    try tmp.dir.access(io, running_name, .{});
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
    const images = [_]types.ToolImage{try testImage(arena, try testPng(arena, 8, 8, 16), "image/png")};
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
        const png = try testPng(arena, width, 8, 16);
        const got = try store.views(arena, &.{try testImage(arena, png, "image/png")});
        try std.testing.expectEqual(@as(usize, 1), got.len);
        if (width == 1) first_path = got[0].path;
        last_path = got[0].path;
    }
    try std.testing.expectEqual(@as(usize, max_images), store.names_len);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io_mod.getIo(), first_path, .{}));
    try std.Io.Dir.accessAbsolute(io_mod.getIo(), last_path, .{});

    store.removeFolder();
    const png = try testPng(arena, 500, 8, 16);
    const late = try store.views(arena, &.{try testImage(arena, png, "image/png")});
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

    // A PNG of 512 KiB.
    const bytes = try testPng(alloc, 64, 64, 512 * 1024);
    defer alloc.free(bytes);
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

test "a close removes the folder in one pass while a turn still makes files in it" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const Maker = struct {
        dir_path: []const u8,
        made: std.atomic.Value(usize) = .init(0),
        /// The maker stopped at its limit, not because the folder was gone.
        hit_limit: bool = false,
        const limit = 100_000;
        /// Makes files in the folder as `Store.write` makes its file, with
        /// no lock held, until it cannot, or up to `limit` files.
        fn run(self: *@This()) void {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            for (0..limit) |index| {
                const path = std.mem.print(&buf, "{s}/{d}.png.tmp", .{ self.dir_path, index }) catch return;
                const file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .permissions = private_file }) catch return;
                file.close(io_mod.getIo());
                _ = self.made.fetchAdd(1, .release);
            }
            self.hit_limit = true;
        }
    };
    var round: usize = 0;
    while (round < 20) : (round += 1) {
        var store: Store = .{ .alloc = alloc, .dir_path = try alloc.print("{s}/" ++ folder_prefix ++ "{x:0>16}", .{ root, round }), .terminal_draws = .init(true) };
        defer store.deinit();
        _ = try store.views(arena, &.{try testImage(arena, try testPng(arena, 8, 8, 16), "image/png")});
        var maker: Maker = .{ .dir_path = store.dir_path };
        const thread = try std.Thread.spawn(.{}, Maker.run, .{&maker});
        // A yield that fails only makes this wait spin.
        while (maker.made.load(.acquire) < 3) std.Thread.yield() catch {};
        store.removeFolder();
        thread.join();
        // The removal ended the files, not the other way round, and
        // nothing of the folder is left under any name.
        try std.testing.expect(!maker.hit_limit);
        var entries = tmp.dir.iterate();
        while (try entries.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, folder_prefix));
    }
}
