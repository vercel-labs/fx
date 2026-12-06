//! fx's image snapshot host (`lib.images.SnapshotHost`): the snapshot file
//! work of `src/core/images/image_attachments.zig`, as every fx host and
//! both SDK builds hand it to the engine. The SDK roots may not import
//! `src/core/images/` directly, so they reach it here.

const std = @import("std");
const types = @import("shared").types;
const images = @import("../libfx/images/images.zig");
const image_attachments = @import("../core/images/image_attachments.zig");

const Allocator = std.mem.Allocator;

pub const host: images.SnapshotHost = .{
    .load_verified = loadVerified,
    .verify_file = image_attachments.verifySnapshotFile,
    .capture_snapshot = capture,
    .inline_captured = inlineCaptured,
    .create_temp_dir = createTempDir,
    .cleanup_dir = image_attachments.cleanupSnapshotDir,
    .delete_unreferenced = image_attachments.deleteUnreferencedImageSnapshots,
    .encoded_bytes = image_attachments.attachmentEncodedBytes,
    .withhold_oversized = withholdOversized,
};

fn loadVerified(alloc: Allocator, attachment: types.ImageAttachment, cancel_flag: ?*std.atomic.Value(bool)) anyerror!images.attachment_rules.VerifiedSnapshot {
    return image_attachments.loadVerifiedSnapshot(alloc, attachment, .{ .cancel_flag = cancel_flag });
}

fn capture(alloc: Allocator, attachment: *types.ImageAttachment, snapshot_dir: []const u8) anyerror!void {
    return image_attachments.captureImageSnapshot(alloc, attachment, snapshot_dir);
}

fn inlineCaptured(alloc: Allocator, attachment: *types.ImageAttachment) anyerror!void {
    return image_attachments.inlineCapturedSnapshot(alloc, attachment);
}

fn createTempDir(alloc: Allocator) anyerror![]u8 {
    return image_attachments.createTempSnapshotDir(alloc);
}

fn withholdOversized(
    arena: Allocator,
    cache_alloc: Allocator,
    cache: *images.attachment_rules.AttachmentDimensionCache,
    messages: []const types.ChatMessage,
    max_dimension: u32,
) anyerror!images.attachment_rules.AttachmentProjection {
    return image_attachments.withholdOversizedAttachments(arena, cache_alloc, cache, messages, max_dimension);
}

test "fx's snapshot host sets every field" {
    try std.testing.expect(host.filled());
}

test "an empty snapshot host writes the same request as fx's host for an image whose file is not there (R-L18g-6b)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = images.snapshot_host.missing_file_request;
    var host_cache: images.attachment_rules.AttachmentDimensionCache = .empty;
    const from_host = try host.withholdOversized(arena, arena, &host_cache, &request.messages, 2000);
    const empty: images.SnapshotHost = .{};
    var empty_cache: images.attachment_rules.AttachmentDimensionCache = .empty;
    const from_empty = try empty.withholdOversized(arena, arena, &empty_cache, &request.messages, 2000);
    try std.testing.expectEqualStrings(from_host.messages[0].content.?, from_empty.messages[0].content.?);
    try std.testing.expectEqual(from_host.messages[0].images.len, from_empty.messages[0].images.len);
    try std.testing.expectEqual(from_host.messages[0].images[0].id, from_empty.messages[0].images[0].id);
}
