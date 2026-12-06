//! The image snapshot socket: the file work on prompt image snapshots that
//! the engine asks its host for. A snapshot is the copy of a prompt image
//! the host keeps in a private folder or a session blob, and the engine never
//! opens it itself (`tests/tla/libfx/Sockets.tla` `ImagesThroughSocket`).
//! Every root that reads, writes or deletes snapshots fills every field; an
//! empty field answers as a snapshot that is not there: an error of
//! `error.MissingImageSnapshot`, `false`, `null`, or nothing done.

const std = @import("std");
const types = @import("shared").types;
const attachment_rules = @import("attachment_rules.zig");

const Allocator = std.mem.Allocator;
const ImageAttachment = types.ImageAttachment;
const ChatMessage = types.ChatMessage;
const VerifiedSnapshot = attachment_rules.VerifiedSnapshot;
const AttachmentProjection = attachment_rules.AttachmentProjection;
const AttachmentDimensionCache = attachment_rules.AttachmentDimensionCache;

pub const SnapshotHost = struct {
    /// Reads an image's snapshot, or its bytes, and checks its digest and
    /// media type. The caller owns the result. A set `cancel_flag` stops the
    /// read with `error.Cancelled`.
    load_verified: ?*const fn (alloc: Allocator, attachment: ImageAttachment, cancel_flag: ?*std.atomic.Value(bool)) anyerror!VerifiedSnapshot = null,
    /// Whether a snapshot file is there, a plain file, and of the digest and
    /// media type given.
    verify_file: ?*const fn (snapshot_path: []const u8, expected_sha256: []const u8, expected_media_type: []const u8) bool = null,
    /// Copies the image's file into `snapshot_dir` and sets its snapshot path
    /// and digest, allocated with `alloc`.
    capture_snapshot: ?*const fn (alloc: Allocator, attachment: *ImageAttachment, snapshot_dir: []const u8) anyerror!void = null,
    /// Keeps a captured snapshot's verified bytes on the attachment.
    inline_captured: ?*const fn (alloc: Allocator, attachment: *ImageAttachment) anyerror!void = null,
    /// Makes a private temporary folder for snapshots; the caller frees the path.
    create_temp_dir: ?*const fn (alloc: Allocator) anyerror![]u8 = null,
    /// Removes a temporary snapshot folder and everything in it.
    cleanup_dir: ?*const fn (path: []const u8) void = null,
    /// Deletes each snapshot file of `candidates` that no image of `retained` names.
    delete_unreferenced: ?*const fn (candidates: []const ImageAttachment, retained: []const ImageAttachment) void = null,
    /// The base64 bytes an image adds to a request, or null when its size
    /// cannot be read.
    encoded_bytes: ?*const fn (attachment: ImageAttachment) ?usize = null,
    /// Leaves out of a request the images it cannot send at `max_dimension`,
    /// each with a note in its place. `cache` and its keys use `cache_alloc`.
    withhold_oversized: ?*const fn (arena: Allocator, cache_alloc: Allocator, cache: *AttachmentDimensionCache, messages: []const ChatMessage, max_dimension: u32) anyerror!AttachmentProjection = null,

    pub fn loadVerified(self: SnapshotHost, alloc: Allocator, attachment: ImageAttachment, cancel_flag: ?*std.atomic.Value(bool)) anyerror!VerifiedSnapshot {
        const load = self.load_verified orelse return error.MissingImageSnapshot;
        return load(alloc, attachment, cancel_flag);
    }

    pub fn verifyFile(self: SnapshotHost, snapshot_path: []const u8, expected_sha256: []const u8, expected_media_type: []const u8) bool {
        const verify = self.verify_file orelse return false;
        return verify(snapshot_path, expected_sha256, expected_media_type);
    }

    pub fn capture(self: SnapshotHost, alloc: Allocator, attachment: *ImageAttachment, snapshot_dir: []const u8) anyerror!void {
        const run = self.capture_snapshot orelse return error.MissingImageSnapshot;
        return run(alloc, attachment, snapshot_dir);
    }

    pub fn inlineCaptured(self: SnapshotHost, alloc: Allocator, attachment: *ImageAttachment) anyerror!void {
        const run = self.inline_captured orelse return error.MissingImageSnapshot;
        return run(alloc, attachment);
    }

    pub fn createTempDir(self: SnapshotHost, alloc: Allocator) anyerror![]u8 {
        const create = self.create_temp_dir orelse return error.MissingImageSnapshot;
        return create(alloc);
    }

    pub fn cleanupDir(self: SnapshotHost, path: []const u8) void {
        const cleanup = self.cleanup_dir orelse return;
        cleanup(path);
    }

    pub fn deleteUnreferenced(self: SnapshotHost, candidates: []const ImageAttachment, retained: []const ImageAttachment) void {
        const delete = self.delete_unreferenced orelse return;
        delete(candidates, retained);
    }

    pub fn encodedBytes(self: SnapshotHost, attachment: ImageAttachment) ?usize {
        const measure = self.encoded_bytes orelse return null;
        return measure(attachment);
    }

    pub fn withholdOversized(self: SnapshotHost, arena: Allocator, cache_alloc: Allocator, cache: *AttachmentDimensionCache, messages: []const ChatMessage, max_dimension: u32) anyerror!AttachmentProjection {
        const withhold = self.withhold_oversized orelse return error.MissingImageSnapshot;
        return withhold(arena, cache_alloc, cache, messages, max_dimension);
    }

    /// Whether every field is set, as each fx root's host sets them.
    pub fn filled(self: SnapshotHost) bool {
        inline for (@typeInfo(SnapshotHost).@"struct".field_names) |name| {
            if (@field(self, name) == null) return false;
        }
        return true;
    }
};

test "an empty snapshot host answers as a snapshot that is not there" {
    const alloc = std.testing.allocator;
    const empty: SnapshotHost = .{};
    try std.testing.expect(!empty.filled());
    var image: ImageAttachment = .{
        .id = 1,
        .path = @constCast("/Users/example/a.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/fx-image-snapshots-0000000000000000/a.png"),
        .snapshot_sha256 = @constCast("0000000000000000000000000000000000000000000000000000000000000000"),
    };
    try std.testing.expectError(error.MissingImageSnapshot, empty.loadVerified(alloc, image, null));
    try std.testing.expect(!empty.verifyFile(image.snapshot_path.?, image.snapshot_sha256.?, image.media_type));
    try std.testing.expectError(error.MissingImageSnapshot, empty.capture(alloc, &image, "/tmp"));
    try std.testing.expectError(error.MissingImageSnapshot, empty.inlineCaptured(alloc, &image));
    try std.testing.expectError(error.MissingImageSnapshot, empty.createTempDir(alloc));
    empty.cleanupDir("/tmp/fx-image-snapshots-0000000000000000");
    empty.deleteUnreferenced(&.{image}, &.{});
    try std.testing.expectEqual(@as(?usize, null), empty.encodedBytes(image));
    var cache: AttachmentDimensionCache = .empty;
    defer cache.deinit(alloc);
    const messages = [_]ChatMessage{.{ .role = .user, .content = "look", .images = &.{image} }};
    try std.testing.expectError(error.MissingImageSnapshot, empty.withholdOversized(alloc, alloc, &cache, &messages, 2000));
    // Nothing was written on the image.
    try std.testing.expect(image.inline_data == null);
    try std.testing.expectEqualStrings("/tmp/fx-image-snapshots-0000000000000000/a.png", image.snapshot_path.?);
}

/// One request with a file-backed image whose file is not there and an
/// inline image that fits, as the tests of `withholdOversized` send it.
pub const missing_file_request = if (@import("builtin").is_test) struct {
    pub const inline_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x0a\x00\x00\x00\x0a\x08\x06\x00\x00\x00";
    pub const images = [_]ImageAttachment{
        .{
            .id = 1,
            .path = @constCast("/Users/example/a.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast("/tmp/fx-image-snapshots-0000000000000000/image-1.bin"),
            .snapshot_sha256 = @constCast("0000000000000000000000000000000000000000000000000000000000000000"),
        },
        .{ .id = 2, .path = @constCast("/Users/example/b.png"), .media_type = @constCast("image/png"), .inline_data = @constCast(inline_png) },
    };
    pub const messages = [_]ChatMessage{.{ .role = .user, .content = "look", .images = &images }};
} else struct {};

test "an empty snapshot host withholds a file-backed image as a missing file and sends the text and inline bytes (R-L18g-6b)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty: SnapshotHost = .{};
    var cache: AttachmentDimensionCache = .empty;
    const projection = try empty.withholdOversized(arena, arena, &cache, &missing_file_request.messages, 2000);
    try std.testing.expectEqual(@as(usize, 1), projection.messages.len);
    try std.testing.expectEqual(@as(usize, 1), projection.messages[0].images.len);
    try std.testing.expectEqual(@as(usize, 2), projection.messages[0].images[0].id);
    try std.testing.expectEqualStrings(
        "[Image #1 not sent: its dimensions could not be verified. The original is saved at /tmp/fx-image-snapshots-0000000000000000/image-1.bin. Use an available image tool to save a smaller copy to a new file ending in .png, then read_file the copy. If no image tool is available, ask the user before installing one.]\nlook",
        projection.messages[0].content.?,
    );
}
