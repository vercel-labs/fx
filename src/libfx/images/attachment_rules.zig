//! The engine's rules for image attachments: the image placeholder text and
//! its badges, image ids, the notes that stand for an image a request leaves
//! out or names by its saved file, and an image read from bytes in memory.
//! It reads no file. Loading, writing and deleting snapshots is the host's
//! (`src/core/images/image_attachments.zig`).

const std = @import("std");
const display_width = @import("shared").display_width;
const types = @import("shared").types;
const debug_trace = @import("shared").debug_trace;
const image_data = @import("image_data.zig");
const image_route = @import("../model/model.zig").image_route;

const Sha256 = std.crypto.hash.sha2.Sha256;
const detectMediaTypeFromBytes = image_data.detectMediaTypeFromBytes;

pub const max_image_bytes: usize = 20 * 1024 * 1024;

pub fn findById(
    attachments: []const types.ImageAttachment,
    id: usize,
) ?types.ImageAttachment {
    for (attachments) |attachment| {
        if (attachment.id == id) return attachment;
    }
    return null;
}

/// Captures caller-supplied image bytes for sessions without a filesystem
/// snapshot backend (libfx kernel sessions on native and wasm). Applies the
/// same size, media-type, and digest validation as the filesystem capture,
/// but retains the decoded bytes on the attachment itself so request building
/// and checkpoint serialization never touch a filesystem.
/// The caller owns the returned attachment and must release it with
/// `types.freeImageAttachment` or `discardImageAttachment`.
pub fn captureInlineImageBytesInMemory(
    alloc: std.mem.Allocator,
    image_id: usize,
    declared_media_type: []const u8,
    bytes: []const u8,
) !types.ImageAttachment {
    if (image_id == 0) return error.InvalidImageId;
    if (bytes.len == 0 or declared_media_type.len == 0) return error.UnsupportedImageType;
    if (bytes.len > max_image_bytes) return error.ImageTooLarge;
    const detected = detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType;
    if (!std.mem.eql(u8, detected, declared_media_type)) return error.ImageSnapshotMediaTypeMismatch;

    if (!image_data.fitsEncodedImageLimit(bytes.len)) return error.ImageTooLarge;
    const owned_bytes = try alloc.dupe(u8, bytes);
    errdefer alloc.free(owned_bytes);
    const owned_path = try alloc.print(inline_image_path_prefix ++ "{d}", .{image_id});
    errdefer alloc.free(owned_path);
    const owned_media_type = try alloc.dupe(u8, declared_media_type);
    errdefer alloc.free(owned_media_type);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(owned_bytes, &digest, .{});
    const digest_hex = try alloc.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    errdefer alloc.free(digest_hex);
    return .{
        .id = image_id,
        .path = owned_path,
        .media_type = owned_media_type,
        .snapshot_sha256 = digest_hex,
        .inline_data = owned_bytes,
    };
}

pub const inline_image_path_prefix = "inline://image-";

/// Reports whether a snapshot file is wider or taller than the model pixel
/// limit. Unreadable dimensions report false and keep the byte-limit path.
/// Cached header dimensions of immutable snapshots, keyed by snapshot digest.
/// File size is checked again on each request. Keys are owned by the allocator
/// passed alongside the cache.
pub const AttachmentDimensionCache = std.StringHashMapUnmanaged(?image_data.Dimensions);

/// A request's messages after the host left out the images it could not
/// send (`SnapshotHost.withholdOversized`).
pub const AttachmentProjection = struct {
    messages: []const types.ChatMessage,
};

/// What the withholding rule asks of an image's file: its pixel size from
/// its header, or its size in bytes.
pub const FileFact = enum { dimensions, bytes };

/// The answer to one `FileFact`; null when the file is not there or cannot
/// be read.
pub const FileMeasure = struct {
    dimensions: ?image_data.Dimensions = null,
    bytes: ?usize = null,
};

/// The host's file I/O for the withholding rule (`SnapshotHost.measure_file`).
/// Null answers as a file that is not there.
pub const MeasureFile = ?*const fn (attachment: types.ImageAttachment, fact: FileFact) FileMeasure;

fn hasImageFile(attachment: types.ImageAttachment) bool {
    return attachment.blob_path != null or attachment.snapshot_path != null;
}

fn measureImageFile(measure: MeasureFile, attachment: types.ImageAttachment, fact: FileFact) FileMeasure {
    const run = measure orelse return .{};
    return run(attachment, fact);
}

/// Pixel size of an attachment, or null when it cannot be read. Unreadable
/// snapshots are reported where the request loads them.
pub fn attachmentDimensions(
    cache_alloc: std.mem.Allocator,
    cache: *AttachmentDimensionCache,
    attachment: types.ImageAttachment,
    measure: MeasureFile,
) std.mem.Allocator.Error!?image_data.Dimensions {
    if (attachment.inline_data) |bytes| return image_data.imageDimensions(bytes);
    if (!hasImageFile(attachment)) return null;
    const digest = attachment.snapshot_sha256 orelse return measureImageFile(measure, attachment, .dimensions).dimensions;
    if (cache.get(digest)) |cached| return cached;
    const dimensions = measureImageFile(measure, attachment, .dimensions).dimensions;
    const key = try cache_alloc.dupe(u8, digest);
    errdefer cache_alloc.free(key);
    try cache.put(cache_alloc, key, dimensions);
    return dimensions;
}

/// Bytes of an attachment's image, or null when its size cannot be read.
pub fn attachmentRawBytes(attachment: types.ImageAttachment, measure: MeasureFile) ?usize {
    if (attachment.inline_data) |bytes| return bytes.len;
    if (!hasImageFile(attachment)) return null;
    return measureImageFile(measure, attachment, .bytes).bytes;
}

fn attachmentFitsEncodedLimit(attachment: types.ImageAttachment, measure: MeasureFile) bool {
    const size = attachmentRawBytes(attachment, measure) orelse return false;
    return image_data.fitsEncodedImageLimit(size);
}

fn writeWithheldAttachmentNotice(
    writer: *std.Io.Writer,
    attachment: types.ImageAttachment,
    dimensions: ?image_data.Dimensions,
    max_dimension: u32,
) std.Io.Writer.Error!void {
    if (dimensions) |size| {
        try writer.print("[Image #{d} not sent: {s} is {d}x{d} pixels. This request permits at most {d} per side and 5 MiB encoded per image. ", .{ attachment.id, attachment.media_type, size.width, size.height, max_dimension });
    } else if (attachment.source_ref != null and attachment.inline_data == null and !hasImageFile(attachment)) {
        try writer.print("[Image #{d} not sent: only a host source reference was supplied. This request permits at most {d} per side and 5 MiB encoded per image. ", .{ attachment.id, max_dimension });
    } else {
        try writer.print("[Image #{d} not sent: its dimensions could not be verified. ", .{attachment.id});
    }
    if (attachment.source_ref) |source_ref| {
        try image_data.writeHostImageRecoveryNotice(writer, source_ref, max_dimension);
        return;
    }
    if (savedImagePath(attachment)) |path| {
        try writer.print("The original is saved at {s}. Use an available image tool to save a smaller copy to a new file", .{path});
        // Saved files are named .bin or by their hash, which hides the type
        // from tools that choose a decoder by file name.
        if (mediaTypeExtension(attachment.media_type)) |extension| {
            try writer.print(" ending in {s}", .{extension});
        }
        try writer.writeAll(", then read_file the copy. If no image tool is available, ask the user before installing one.]\n");
        return;
    }
    try writer.writeAll("No local image file is available; ask the user for a smaller copy.]\n");
}

fn mediaTypeExtension(media_type: []const u8) ?[]const u8 {
    const extensions = [_]struct { []const u8, []const u8 }{
        .{ "image/png", ".png" },
        .{ "image/jpeg", ".jpg" },
        .{ "image/gif", ".gif" },
        .{ "image/webp", ".webp" },
    };
    for (extensions) |entry| {
        if (std.mem.eql(u8, media_type, entry[0])) return entry[1];
    }
    return null;
}

/// Leaves unsafe attachments out of the request and gives the model the
/// path of each one's saved copy (`savedImagePath`) when it has one.
/// History is not modified. `cache` and its keys use `cache_alloc` and
/// should outlive the requests of one turn. `measure` reads the files.
pub fn withholdOversizedAttachments(
    arena: std.mem.Allocator,
    cache_alloc: std.mem.Allocator,
    cache: *AttachmentDimensionCache,
    messages: []const types.ChatMessage,
    max_dimension: u32,
    measure: MeasureFile,
) !AttachmentProjection {
    var result: ?[]types.ChatMessage = null;
    for (messages, 0..) |message, index| {
        if (message.images.len == 0) continue;
        var kept: ?std.ArrayList(types.ImageAttachment) = null;
        var notice: std.Io.Writer.Allocating = .init(arena);
        for (message.images, 0..) |image, image_index| {
            const dimensions = try attachmentDimensions(cache_alloc, cache, image, measure);
            if (dimensions != null and !dimensions.?.exceeds(max_dimension) and attachmentFitsEncodedLimit(image, measure)) {
                if (kept) |*list| list.appendAssumeCapacity(image);
                continue;
            }
            if (kept == null) {
                kept = try .initCapacity(arena, message.images.len);
                kept.?.appendSliceAssumeCapacity(message.images[0..image_index]);
            }
            debug_trace.logf("images", "event=attachment_withheld image_id={d} max_dimension={d} dimensions_known={s}", .{ image.id, max_dimension, if (dimensions != null) "true" else "false" });
            writeWithheldAttachmentNotice(&notice.writer, image, dimensions, max_dimension) catch return error.OutOfMemory;
        }
        const kept_images = kept orelse continue;

        const projected = result orelse try arena.dupe(types.ChatMessage, messages);
        result = projected;
        projected[index].images = kept_images.items;
        projected[index].content = try std.mem.concat(arena, u8, &.{ notice.written(), message.content orelse "" });
    }
    return .{ .messages = result orelse messages };
}

/// Leaves the images the session dropped out of a request, each with a note
/// in its place, so no later projection or provider sees an image without
/// bytes. Returns `messages` itself when none were dropped, otherwise a copy
/// allocated in `arena`. History is not modified.
pub fn withholdDroppedImages(arena: std.mem.Allocator, messages: []const types.ChatMessage) ![]const types.ChatMessage {
    var result: ?[]types.ChatMessage = null;
    for (messages, 0..) |message, index| {
        if (message.tool_result_memory) |memory| {
            var dropped_tools: usize = 0;
            for (memory.tool_images) |image| {
                if (image.droppedFromSession()) dropped_tools += 1;
            }
            if (dropped_tools > 0) {
                const projected = result orelse try arena.dupe(types.ChatMessage, messages);
                result = projected;
                const kept = try arena.alloc(types.ToolImage, memory.tool_images.len - dropped_tools);
                var next: usize = 0;
                for (memory.tool_images) |image| {
                    if (image.droppedFromSession()) continue;
                    kept[next] = image;
                    next += 1;
                }
                var withheld = memory;
                withheld.tool_images = kept;
                projected[index].tool_result_memory = withheld;
                const notice = if (dropped_tools == 1)
                    "[1 image from this result is no longer in this session, which keeps only its newest images.]\n"
                else
                    try arena.print("[{d} images from this result are no longer in this session, which keeps only its newest images.]\n", .{dropped_tools});
                projected[index].content = try std.mem.concat(arena, u8, &.{ notice, message.content orelse "" });
            }
        }
        var dropped: usize = 0;
        for (message.images) |image| {
            if (image.droppedFromSession()) dropped += 1;
        }
        if (dropped == 0) continue;
        const projected = result orelse try arena.dupe(types.ChatMessage, messages);
        result = projected;
        const kept = try arena.alloc(types.ImageAttachment, message.images.len - dropped);
        var notice: std.Io.Writer.Allocating = .init(arena);
        var next: usize = 0;
        for (message.images) |image| {
            if (image.droppedFromSession()) {
                notice.writer.print("[Image #{d} is no longer in this session, which keeps only its newest images.]\n", .{image.id}) catch return error.OutOfMemory;
            } else {
                kept[next] = image;
                next += 1;
            }
        }
        projected[index].images = kept;
        projected[index].content = try std.mem.concat(arena, u8, &.{ notice.written(), projected[index].content orelse "" });
    }
    return result orelse messages;
}

/// Leaves the user images in `messages` out of a request when the image
/// route core withholds earlier images (`held`), each with a note in its
/// place that says why, so the model knows an image exists that it cannot
/// see. The core fails a request whose images attached this turn have no
/// route, so on that route every user image left is an earlier one. Images
/// that go inline or through the vision tool are not withheld here, and
/// images the session dropped stay for `withholdDroppedImages` to note.
/// Returns `messages` itself when nothing is withheld, otherwise a copy
/// allocated in `arena`. History is not modified.
pub fn withholdEarlierImages(
    arena: std.mem.Allocator,
    messages: []const types.ChatMessage,
    held: image_route.ToolImages,
) ![]const types.ChatMessage {
    const reason: []const u8 = switch (held) {
        .none, .attached, .withheld_fallback => return messages,
        .withheld_unknown => "fx could not confirm image input support for this model (the model is not listed in the model catalog, or the catalog is unavailable). It stays in this session and can be sent again once support is confirmed; until then, ask the user to describe it if you need it.",
        .withheld_dead_end => "this model does not accept inline images and no vision fallback is available. Ask the user to describe it or switch to a vision-capable model if you need it.",
    };
    var result: ?[]types.ChatMessage = null;
    for (messages, 0..) |message, index| {
        var withheld: usize = 0;
        for (message.images) |image| {
            if (!image.droppedFromSession()) withheld += 1;
        }
        if (withheld == 0) continue;
        const projected = result orelse try arena.dupe(types.ChatMessage, messages);
        result = projected;
        const dropped = try arena.alloc(types.ImageAttachment, message.images.len - withheld);
        var notice: std.Io.Writer.Allocating = .init(arena);
        var next: usize = 0;
        for (message.images) |image| {
            if (image.droppedFromSession()) {
                dropped[next] = image;
                next += 1;
                continue;
            }
            notice.writer.print("[Image #{d} was not sent with this request: {s}]\n", .{ image.id, reason }) catch return error.OutOfMemory;
        }
        projected[index].images = dropped;
        projected[index].content = try std.mem.concat(arena, u8, &.{ notice.written(), message.content orelse "" });
    }
    return result orelse messages;
}

/// The file the model may open for `image`, or null: a session's blob
/// (D89), otherwise the snapshot of an image not held inline. Inline bytes
/// without a blob own the image, and a snapshot beside them lasts only as
/// long as the process.
pub fn savedImagePath(image: types.ImageAttachment) ?[]const u8 {
    if (image.blob_path) |path| return path;
    if (image.inline_data != null) return null;
    return image.snapshot_path;
}

/// Names the saved file behind each image a request sends, so the model can
/// open the image it sees with tools instead of searching the disk for it.
/// Only the session's own copy is named, never the path the user attached
/// from: that file can change after it was attached, and the copy holds
/// the bytes the model sees (`savedImagePath`). Returns `messages` itself
/// when no image has a saved file, otherwise a copy allocated in `arena`.
/// History is not modified.
pub fn noteAttachmentLocations(arena: std.mem.Allocator, messages: []const types.ChatMessage) ![]const types.ChatMessage {
    var result: ?[]types.ChatMessage = null;
    for (messages, 0..) |message, index| {
        var notes: std.Io.Writer.Allocating = .init(arena);
        for (message.images) |image| {
            const path = savedImagePath(image) orelse continue;
            writeSavedImageNote(&notes.writer, image, path) catch return error.OutOfMemory;
            notes.writer.writeAll("\n") catch return error.OutOfMemory;
        }
        if (notes.written().len == 0) continue;
        const projected = result orelse try arena.dupe(types.ChatMessage, messages);
        result = projected;
        projected[index].content = try std.mem.concat(arena, u8, &.{ notes.written(), message.content orelse "" });
    }
    return result orelse messages;
}

pub fn writeSavedImageNote(writer: *std.Io.Writer, image: types.ImageAttachment, path: []const u8) std.Io.Writer.Error!void {
    // Quoted, because a home folder can hold spaces or brackets.
    try writer.print("[Image #{d} ({s}) is saved at ", .{ image.id, image.media_type });
    try std.json.Stringify.value(path, .{}, writer);
    try writer.writeAll(".]");
}

/// `catalog` with the saved file of each image in `saved`, matched by id: a
/// turn's prompt images get theirs once the session saves them (D89), after
/// the catalog was taken. Returns `catalog` itself when nothing changes,
/// otherwise a copy in `arena` that borrows the rest of both.
pub fn withSavedFiles(
    arena: std.mem.Allocator,
    catalog: []types.ImageAttachment,
    saved: []const types.ImageAttachment,
) std.mem.Allocator.Error![]types.ImageAttachment {
    var result: ?[]types.ImageAttachment = null;
    for (catalog, 0..) |image, index| {
        if (image.blob_path != null) continue;
        const match = findById(saved, image.id) orelse continue;
        const blob = match.blob_path orelse continue;
        const copy = result orelse try arena.dupe(types.ImageAttachment, catalog);
        result = copy;
        copy[index].blob_path = blob;
    }
    return result orelse catalog;
}

pub const VerifiedSnapshot = struct {
    bytes: []u8,
    media_type: []const u8,

    pub fn deinit(self: *VerifiedSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

pub fn writeImageBadge(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8) !void {
    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.print("\x1b\\[Image {d}]\x1b]8;;\x1b\\", .{image_id});
}

pub fn writeImageBadgeClipped(writer: *std.Io.Writer, image_id: usize, abs_path: []const u8, max_cells: usize) !void {
    if (max_cells == 0) return;

    var label_buf: [64]u8 = undefined;
    const label = try std.mem.print(&label_buf, "[Image {d}]", .{image_id});
    const clipped_label = display_width.prefixByWidth(label, max_cells);

    try writer.writeAll("\x1b]8;;file://");
    try writePercentEncodedPath(writer, abs_path);
    try writer.writeAll("\x1b\\");
    try writer.writeAll(clipped_label);
    try writer.writeAll("\x1b]8;;\x1b\\");
}

pub fn imageBadgeVisibleWidth(image_id: usize) usize {
    var digits: usize = 1;
    var n = image_id;
    while (n >= 10) {
        digits += 1;
        n /= 10;
    }
    return "[Image ".len + digits + "]".len;
}

pub fn allocateImageId(counter: *usize) usize {
    const id = counter.*;
    counter.* += 1;
    return id;
}

pub const ImagePlaceholderSpan = struct { start: usize, end: usize, id: usize };

const ImagePlaceholderMatch = struct { id: usize, length: usize };

const image_placeholder_prefix = "[Image #";

pub fn writeImagePlaceholder(writer: *std.Io.Writer, id: usize) std.Io.Writer.Error!void {
    return writer.print("{s}{d}]", .{ image_placeholder_prefix, id });
}

pub fn formatImagePlaceholder(buf: []u8, id: usize) error{NoSpaceLeft}![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeImagePlaceholder(&writer, id) catch return error.NoSpaceLeft;
    return writer.buffered();
}

pub fn matchImagePlaceholder(text: []const u8, start: usize) ?ImagePlaceholderMatch {
    if (start > text.len or text.len - start < image_placeholder_prefix.len) return null;
    if (!std.mem.eql(u8, text[start .. start + image_placeholder_prefix.len], image_placeholder_prefix)) return null;

    var i = start + image_placeholder_prefix.len;
    var id: usize = 0;
    var digits: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
        id = std.math.mul(usize, id, 10) catch return null;
        id = std.math.add(usize, id, text[i] - '0') catch return null;
        digits += 1;
    }
    if (digits == 0) return null;
    if (i >= text.len or text[i] != ']') return null;
    return .{ .id = id, .length = i + 1 - start };
}

pub fn imageAttachmentsSortedById(images: []const types.ImageAttachment) bool {
    var previous: ?usize = null;
    for (images) |image| {
        if (previous) |id| {
            if (image.id <= id) return false;
        }
        previous = image.id;
    }
    return true;
}

pub fn findImageIndexByIdSorted(images: []const types.ImageAttachment, id: usize) ?usize {
    var left: usize = 0;
    var right: usize = images.len;
    while (left < right) {
        const mid = left + (right - left) / 2;
        const mid_id = images[mid].id;
        if (mid_id == id) return mid;
        if (mid_id < id) {
            left = mid + 1;
        } else {
            right = mid;
        }
    }
    return null;
}

pub fn findImageIndexById(images: []const types.ImageAttachment, id: usize) ?usize {
    for (images, 0..) |image, index| {
        if (image.id == id) return index;
    }
    return null;
}

pub const ImageIdBounds = struct {
    maximum_id: ?usize,
    next_id: usize,
};

pub fn validate_image_ids(image_ids: []const usize) error{ EmptyImageIds, InvalidImageId, DuplicateImageId }!void {
    if (image_ids.len == 0) return error.EmptyImageIds;
    for (image_ids, 0..) |image_id, index| {
        if (image_id == 0) return error.InvalidImageId;
        for (image_ids[0..index]) |previous_id| {
            if (image_id == previous_id) return error.DuplicateImageId;
        }
    }
}

/// Returns a caller-owned slice of pointers borrowed from `catalog`. The
/// caller frees only the returned slice with `alloc`.
pub fn resolve_authorized_images(
    alloc: std.mem.Allocator,
    catalog: []const types.ImageAttachment,
    requested_ids: []const usize,
) (std.mem.Allocator.Error || error{
    EmptyImageIds,
    InvalidImageId,
    DuplicateImageId,
    InvalidImageCatalog,
    UnauthorizedImageId,
})![]const *const types.ImageAttachment {
    try validate_image_ids(requested_ids);
    if (!imageAttachmentsSortedById(catalog)) return error.InvalidImageCatalog;

    const resolved = try alloc.alloc(*const types.ImageAttachment, requested_ids.len);
    errdefer alloc.free(resolved);
    for (requested_ids, 0..) |image_id, index| {
        const catalog_index = findImageIndexByIdSorted(catalog, image_id) orelse
            return error.UnauthorizedImageId;
        resolved[index] = &catalog[catalog_index];
    }
    return resolved;
}

pub fn calculate_next_image_id(
    images: []const types.ImageAttachment,
) error{ InvalidImageId, ImageIdOverflow }!ImageIdBounds {
    var maximum_id: ?usize = null;
    for (images) |image| {
        if (image.id == 0) return error.InvalidImageId;
        if (maximum_id == null or image.id > maximum_id.?) maximum_id = image.id;
    }
    if (maximum_id) |value| {
        return .{
            .maximum_id = value,
            .next_id = std.math.add(usize, value, 1) catch return error.ImageIdOverflow,
        };
    }
    return .{ .maximum_id = null, .next_id = 1 };
}

/// Returns the placeholder span at `cursor` — either enclosing the cursor or
/// with its closing `]` at `cursor - 1`. Used by backspace to delete the whole
/// `[Image #N]` token atomically.
pub fn findEnclosingImagePlaceholder(text: []const u8, cursor: usize) ?ImagePlaceholderSpan {
    var scan = cursor;
    while (scan > 0) {
        scan -= 1;
        if (text[scan] != '[') continue;
        const match = matchImagePlaceholder(text, scan) orelse continue;
        const end = scan + match.length;
        if (cursor > end) return null;
        return .{ .start = scan, .end = end, .id = match.id };
    }
    return null;
}

/// Returns the placeholder span starting at `byte_offset`, or null if no
/// placeholder begins there. Used by cursor-right to skip the whole token.
pub fn imagePlaceholderSpanStartingAt(text: []const u8, byte_offset: usize) ?ImagePlaceholderSpan {
    if (byte_offset >= text.len or text[byte_offset] != '[') return null;
    const match = matchImagePlaceholder(text, byte_offset) orelse return null;
    return .{ .start = byte_offset, .end = byte_offset + match.length, .id = match.id };
}

/// Returns the placeholder span ending exactly at `byte_offset`, or null if no
/// placeholder ends there. Used by cursor-left to skip the whole token.
pub fn imagePlaceholderSpanEndingAt(text: []const u8, byte_offset: usize) ?ImagePlaceholderSpan {
    if (byte_offset == 0 or byte_offset > text.len) return null;
    if (text[byte_offset - 1] != ']') return null;
    var scan = byte_offset;
    while (scan > 0) {
        scan -= 1;
        if (text[scan] != '[') continue;
        const match = matchImagePlaceholder(text, scan) orelse continue;
        if (scan + match.length == byte_offset) {
            return .{ .start = scan, .end = byte_offset, .id = match.id };
        }
        return null;
    }
    return null;
}

pub const ExpandWithBadgesResult = struct { cursor_out: ?usize, expanded_any: bool };

/// Replaces known image placeholders with path-free badges keyed by attachment ID.
/// Unknown placeholders pass through; `cursor_out` maps `cursor_in` to output bytes.
pub fn expandPlaceholdersWithBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        false,
    );
}

pub fn expandPlaceholdersWithLinkedBadges(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
) !ExpandWithBadgesResult {
    return expandPlaceholdersWithBadgeMode(
        alloc,
        writer,
        text,
        images,
        cursor_in,
        true,
    );
}

fn expandPlaceholdersWithBadgeMode(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    cursor_in: ?usize,
    linked: bool,
) !ExpandWithBadgesResult {
    var cursor_out: ?usize = null;
    var written: usize = 0;
    var expanded_any = false;
    var i: usize = 0;
    while (i < text.len) {
        if (cursor_in) |c| {
            if (cursor_out == null and i >= c) cursor_out = written;
        }
        if (text[i] == '[') {
            if (matchImagePlaceholder(text, i)) |match| {
                if (findImageById(images, match.id)) |img| {
                    expanded_any = true;
                    var badge_buf: std.Io.Writer.Allocating = .init(alloc);
                    defer badge_buf.deinit();
                    if (linked) {
                        try writeImageBadge(&badge_buf.writer, img.id, img.path);
                    } else {
                        try badge_buf.writer.print("[Image {d}]", .{img.id});
                    }
                    const badge_bytes = badge_buf.written();
                    try writer.writeAll(badge_bytes);
                    written += badge_bytes.len;
                } else {
                    try writer.writeAll(text[i .. i + match.length]);
                    written += match.length;
                }
                i += match.length;
                continue;
            }
        }
        try writer.writeByte(text[i]);
        written += 1;
        i += 1;
    }
    if (cursor_in) |c| {
        if (cursor_out == null and c >= text.len) cursor_out = written;
    }
    return .{ .cursor_out = cursor_out, .expanded_any = expanded_any };
}

fn findImageById(images: []const types.ImageAttachment, id: usize) ?types.ImageAttachment {
    for (images) |img| {
        if (img.id == id) return img;
    }
    return null;
}

fn writePercentEncodedPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (isUriPathSafe(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{X:0>2}", .{byte});
        }
    }
}

fn isUriPathSafe(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or
        (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or
        byte == '-' or
        byte == '.' or
        byte == '_' or
        byte == '~' or
        byte == '/';
}
