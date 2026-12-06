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
