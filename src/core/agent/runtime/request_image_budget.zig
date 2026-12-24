//! Keeps the images re-sent with every request under the provider's request
//! size limit. Each request carries every earlier image, so its body grows
//! with every screenshot while its token estimate barely moves. The oldest
//! images leave the request first, each with a note for loading it again.
//! History is never changed.
const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const types = @import("../../shared/types.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const image_data = @import("../../images/image_data.zig");
const model_provider = @import("../../config/model_provider.zig");
const text_utils = @import("../../shared/text_utils.zig");
const execution_memory = @import("execution_memory.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// Claude routes reject request bodies over 32 MiB, the strictest limit
/// measured through AI Gateway. Gemini and OpenAI routes accept larger ones.
const default_max_request_bytes: usize = 30 * 1024 * 1024;
/// Conservative default image cap; providers override via `ImageLimits`.
const default_max_request_images: usize = image_data.ImageLimits.conservative.max_images;
/// Planning allowance for the note that replaces each withheld image.
const notice_reserve_bytes: usize = 320;

pub const Limits = struct {
    max_request_bytes: usize = default_max_request_bytes,
    max_images: usize = default_max_request_images,
};

pub const EvictionReason = enum {
    size,
    count,

    pub fn limitPhrase(self: EvictionReason) []const u8 {
        return switch (self) {
            .size => "size limit",
            .count => "image limit",
        };
    }

    pub fn traceReason(self: EvictionReason) []const u8 {
        return switch (self) {
            .size => "size_limit",
            .count => "image_limit",
        };
    }
};

const WithholdPlan = struct {
    count: usize,
    for_bytes: bool,
};

/// The size a request must fit: the limit learned from the provider, else
/// the default, and never more than the transport can carry.
pub fn maxRequestBytes(learned: ?usize, transport: ?usize) usize {
    const limit = learned orelse default_max_request_bytes;
    return if (transport) |cap| @min(limit, cap) else limit;
}

/// Returns how many of the oldest images must leave a request of
/// `request_bytes` for it to fit `limits`, and whether the byte limit triggered
/// any eviction (`false` iff strictly count-triggered). `image_bytes` holds each
/// image's serialized size, oldest first.
fn oldestImagesToWithhold(image_bytes: []const usize, request_bytes: usize, limits: Limits) WithholdPlan {
    var withheld: usize = 0;
    var bytes = request_bytes;
    var for_bytes = false;
    while (withheld < image_bytes.len) : (withheld += 1) {
        const over_bytes = bytes > limits.max_request_bytes;
        if (image_bytes.len - withheld <= limits.max_images and !over_bytes) break;
        if (over_bytes) for_bytes = true;
        bytes = (bytes -| image_bytes[withheld]) +| notice_reserve_bytes;
    }
    return .{ .count = withheld, .for_bytes = for_bytes };
}

pub const Projection = struct {
    messages: []const ChatMessage,
    withheld: usize = 0,
    for_bytes: bool = false,
};

/// Leaves the oldest images out of a request whose serialized size is
/// `request_bytes` until it fits `limits`. Returned messages are `messages`
/// itself when nothing is withheld, otherwise a copy allocated in `arena`.
/// `tool_text_limit` bounds tool result content after the note is added.
pub fn withholdOldestImages(
    arena: Allocator,
    messages: []const ChatMessage,
    request_bytes: usize,
    limits: Limits,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    const plan = oldestImagesToWithhold(sizes, request_bytes, limits);
    return withhold(arena, messages, plan.count, if (plan.for_bytes) .size else .count, tool_text_limit);
}

/// The number of oldest images to leave out when the fewest that fit is
/// `minimal`, rounded up to the end of a block. Leaving out one more image
/// for each new one would change the cached prompt at its oldest image on
/// every request. Blocks count from the oldest image: each holds a quarter of
/// `limits.max_images` images, or ends sooner at the image that brings it to
/// a quarter of `limits.max_request_bytes`. A new image never moves an
/// earlier block, so as a session grows the cut moves only forward, about
/// once per block. The newest block is never left out to round, and a
/// request that needs nothing left out leaves nothing out. `sizes` holds
/// every image's serialized size, oldest first.
pub fn blockCut(sizes: []const usize, minimal: usize, limits: Limits) usize {
    if (minimal == 0 or minimal >= sizes.len) return minimal;
    const block_images = @max(1, limits.max_images / 4);
    const block_bytes = @max(1, limits.max_request_bytes / 4);
    var count: usize = 0;
    var bytes: usize = 0;
    for (sizes, 0..) |size, index| {
        count += 1;
        bytes +|= size;
        if (count < block_images and bytes < block_bytes) continue;
        const end = index + 1;
        if (end >= sizes.len) return minimal;
        if (end >= minimal) return end;
        count = 0;
        bytes = 0;
    }
    return minimal;
}

/// A size no request is fit below: the default, or a larger limit learned
/// from a provider's rejection. A transport may lower either, never raise it.
fn largestRequestBytes(learned: ?usize) usize {
    return @max(default_max_request_bytes, learned orelse 0);
}

/// Leaves out the oldest images a request within `limits` can't carry by their
/// serialized size or count alone, before the request is built. A body is never
/// smaller than its images, so this withholds no image `withholdOldestImages`
/// would keep for the same `limits`.
fn withholdImagesPastLimit(
    arena: Allocator,
    messages: []const ChatMessage,
    limits: Limits,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    var images_bytes: usize = 0;
    for (sizes) |size| images_bytes +|= size;
    const plan = oldestImagesToWithhold(sizes, images_bytes, limits);
    return withhold(arena, messages, plan.count, if (plan.for_bytes) .size else .count, tool_text_limit);
}

const NativeProjection = struct {
    messages: []const ChatMessage,
    block_sizes: []const usize,
    absolute_withheld: usize = 0,
    prebuild_withheld: usize = 0,
    prebuild_for_bytes: bool = false,
    cliff_withheld: usize = 0,
};

/// Runs `absolute_cap -> prebuild -> cliff` across interleaved attachments and
/// tool images (called immediately after `withholdRefused`). `block_sizes` is
/// computed after `absolute_cap` as `pre_build_sizes[0..pre_cut] ++ post_cliff_sizes`
/// so mid-sequence cliff drops never inflate `holdImagesToBlocks`.
pub noinline fn projectNativeImages(
    arena: Allocator,
    cache_alloc: Allocator,
    cache: *image_attachments.AttachmentDimensionCache,
    messages: []const ChatMessage,
    provider_limits: image_data.ImageLimits,
    learned_request_bytes: ?usize,
    tool_text_limit: usize,
) Allocator.Error!NativeProjection {
    const absolute = try filterImageDimensions(arena, cache_alloc, cache, messages, provider_limits.max_dimension_px, std.math.maxInt(usize), tool_text_limit);
    const pre_build_sizes = try imageSizes(arena, absolute.messages);
    const prebuild = try withholdImagesPastLimit(arena, absolute.messages, .{
        .max_request_bytes = largestRequestBytes(learned_request_bytes),
        .max_images = provider_limits.max_images,
    }, tool_text_limit);
    const remaining = pre_build_sizes.len - prebuild.withheld;
    const cliff = if (provider_limits.cliff) |c|
        if (remaining > c.max_full_res_images)
            try filterImageDimensions(arena, cache_alloc, cache, prebuild.messages, c.max_dimension_px, remaining - c.max_full_res_images, tool_text_limit)
        else
            Projection{ .messages = prebuild.messages }
    else
        Projection{ .messages = prebuild.messages };
    const block_sizes = if (cliff.withheld == 0)
        pre_build_sizes
    else
        try std.mem.concat(arena, usize, &.{ pre_build_sizes[0..prebuild.withheld], try imageSizes(arena, cliff.messages) });
    return .{
        .messages = cliff.messages,
        .block_sizes = block_sizes,
        .absolute_withheld = absolute.withheld,
        .prebuild_withheld = prebuild.withheld,
        .prebuild_for_bytes = prebuild.for_bytes,
        .cliff_withheld = cliff.withheld,
    };
}

fn filterImageDimensions(
    arena: Allocator,
    cache_alloc: Allocator,
    cache: *image_attachments.AttachmentDimensionCache,
    messages: []const ChatMessage,
    max_dimension: u32,
    max_drops: usize,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const check_encoding = max_drops == std.math.maxInt(usize);
    var drops_left = max_drops;
    var projected: ?[]ChatMessage = null;
    for (messages, 0..) |message, index| {
        if (drops_left == 0) break;
        var notes: std.Io.Writer.Allocating = .init(arena);
        var kept_attachments: ?std.ArrayList(types.ImageAttachment) = null;
        for (message.images, 0..) |image, image_index| {
            if (drops_left == 0) {
                if (kept_attachments) |*list| list.appendSliceAssumeCapacity(message.images[image_index..]);
                break;
            }
            const dimensions = try image_attachments.attachmentDimensions(cache_alloc, cache, image);
            const fits = if (dimensions) |size|
                !size.exceeds(max_dimension) and
                    (!check_encoding or (image_attachments.attachmentFitsEncodedLimit(image) and image_data.supportedMediaType(image.media_type)))
            else
                false;
            if (fits) {
                if (kept_attachments) |*list| list.appendAssumeCapacity(image);
                continue;
            }
            if (kept_attachments == null) {
                kept_attachments = try .initCapacity(arena, message.images.len);
                kept_attachments.?.appendSliceAssumeCapacity(message.images[0..image_index]);
            }
            image_attachments.writeWithheldAttachmentNotice(&notes.writer, image, dimensions, max_dimension) catch return error.OutOfMemory;
            drops_left -= 1;
        }
        if (kept_attachments) |kept| {
            const out = projected orelse try arena.dupe(ChatMessage, messages);
            projected = out;
            out[index].images = kept.items;
            out[index].content = try std.mem.concat(arena, u8, &.{ notes.written(), out[index].content orelse "" });
            notes = .init(arena);
        }
        if (drops_left == 0) break;
        var kept_tool_images: ?std.ArrayList(types.ToolImage) = null;
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images, 0..) |image, image_index| {
                if (drops_left == 0) {
                    if (kept_tool_images) |*list| list.appendSliceAssumeCapacity(memory.tool_images[image_index..]);
                    break;
                }
                if (execution_memory.requestToolImageFits(image, max_dimension)) {
                    if (kept_tool_images) |*list| list.appendAssumeCapacity(image);
                    continue;
                }
                if (kept_tool_images == null) {
                    kept_tool_images = try .initCapacity(arena, memory.tool_images.len);
                    kept_tool_images.?.appendSliceAssumeCapacity(memory.tool_images[0..image_index]);
                }
                execution_memory.writeWithheldToolImageNotice(&notes.writer, image, max_dimension) catch return error.OutOfMemory;
                drops_left -= 1;
            }
        }
        if (kept_tool_images) |kept| {
            const out = projected orelse try arena.dupe(ChatMessage, messages);
            projected = out;
            out[index].tool_result_memory.?.tool_images = kept.items;
            out[index].content = try prependNotice(arena, notes.written(), out[index].content orelse "", tool_text_limit);
        }
    }
    return .{ .messages = projected orelse messages, .withheld = max_drops - drops_left };
}

/// Each image's serialized size, oldest first, allocated in `arena`.
pub noinline fn imageSizes(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const usize {
    var sizes: std.ArrayList(usize) = .empty;
    for (messages) |message| {
        for (message.images) |image| {
            // An unreadable attachment cannot be serialized either; it
            // still counts toward the image limit.
            try sizes.append(arena, image_attachments.attachmentEncodedBytes(image) orelse 0);
        }
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images) |image| try sizes.append(arena, image.data.len);
        }
    }
    return sizes.items;
}

/// `messages` with its `withheld` oldest images replaced by notes.
pub noinline fn withhold(arena: Allocator, messages: []const ChatMessage, withheld: usize, reason: EvictionReason, tool_text_limit: usize) Allocator.Error!Projection {
    if (withheld == 0) return .{ .messages = messages };

    const projected = try arena.dupe(ChatMessage, messages);
    var remaining = withheld;
    for (projected) |*message| {
        if (remaining == 0) break;
        if (message.images.len > 0) {
            const count = @min(remaining, message.images.len);
            const existing = message.content orelse "";
            var notice: std.Io.Writer.Allocating = .init(arena);
            for (message.images[0..count]) |image| try writeAttachmentNotice(arena, &notice.writer, image, reason, existing);
            message.images = message.images[count..];
            message.content = try std.mem.concat(arena, u8, &.{ notice.written(), existing });
            remaining -= count;
        }
        if (remaining == 0) break;
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len == 0) continue;
            const count = @min(remaining, memory.tool_images.len);
            const existing = message.content orelse "";
            const notice = try toolImagesNotice(arena, count, memory.tool_image_handle, reason, existing);
            memory.tool_images = memory.tool_images[count..];
            message.content = try prependNotice(arena, notice, existing, tool_text_limit);
            remaining -= count;
        }
    }
    return .{ .messages = projected, .withheld = withheld, .for_bytes = reason == .size };
}

noinline fn contentContainsPath(arena: Allocator, content: []const u8, path: []const u8) Allocator.Error!bool {
    if (std.mem.find(u8, content, path) != null) return true;
    const needs_escape = for (path) |c| {
        if (c == '"' or c == '\\' or c < 0x20 or c >= 0x7f) break true;
    } else false;
    if (!needs_escape) return false;
    var quoted: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(path, &quoted.writer) catch return error.OutOfMemory;
    return std.mem.find(u8, content, quoted.written()) != null;
}

noinline fn writeAttachmentNotice(arena: Allocator, writer: *std.Io.Writer, image: types.ImageAttachment, reason: EvictionReason, existing_content: []const u8) Allocator.Error!void {
    fmt_rt.print(writer, "[Image #{d} not sent to keep the request under the provider's {s}.", .{ image.id, reason.limitPhrase() }) catch return error.OutOfMemory;
    if (image.savedPath()) |path| {
        if (!try contentContainsPath(arena, existing_content, path)) {
            fmt_rt.print(writer, " The original is saved at {s}; read_file it to see it again.", .{path}) catch return error.OutOfMemory;
        }
    }
    writer.writeAll("]\n") catch return error.OutOfMemory;
}

noinline fn toolImagesNotice(arena: Allocator, count: usize, handle: ?[]const u8, reason: EvictionReason, existing_content: []const u8) Allocator.Error![]u8 {
    const subject = if (count == 1) "1 image" else try fmt_rt.allocPrint(arena, "{d} images", .{count});
    if (handle) |value| if (std.mem.find(u8, existing_content, value) == null) {
        const object = if (count == 1) "it" else "them";
        return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's {s}. Use read_tool_result with handle {s} to load {s} again.]\n", .{ subject, reason.limitPhrase(), value, object });
    };
    return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's {s}.]\n", .{ subject, reason.limitPhrase() });
}

fn prependNotice(arena: Allocator, notice: []const u8, content: []const u8, limit: usize) Allocator.Error![]u8 {
    return execution_memory.prependImageNotice(arena, notice, content, limit);
}

// Images a provider refused.
//
// A provider can refuse a request for one image it carries, such as an
// animated GIF, and every later request carries that image again. When a
// refused request carries images this model has not taken before, fx sends
// it once more without them, each replaced by a note. When that request
// succeeds, the images stay out of every later request of the conversation.

/// Names one image across requests: the same image, rebuilt from the same
/// history, gets the same key in every request.
fn attachmentKey(image: types.ImageAttachment) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("attachment");
    hasher.update(image.media_type);
    if (image.snapshot_sha256) |digest| {
        hasher.update(digest);
    } else if (image.inline_data) |bytes| {
        hasher.update(bytes);
    } else {
        hasher.update(image.blob_path orelse image.path);
    }
    return hasher.final();
}

fn toolImageKey(image: types.ToolImage) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("tool");
    hasher.update(image.mime_type);
    if (image.data.len > 0) {
        hasher.update(image.data);
    } else if (image.name) |*name| {
        hasher.update(name);
    } else {
        hasher.update(image.source_ref orelse "");
    }
    return hasher.final();
}

/// The keys of every image `messages` carries, oldest first.
pub fn imageKeys(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const u64 {
    var keys: std.ArrayList(u64) = .empty;
    for (messages) |message| {
        for (message.images) |image| try keys.append(arena, attachmentKey(image));
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images) |image| try keys.append(arena, toolImageKey(image));
        }
    }
    return keys.items;
}

/// What one conversation learned about its images: the ones its provider and
/// model (`model_provider.routeKey`) took in the last request that succeeded,
/// and the ones a provider refused. `accepted` grows on demand up to
/// `max_accepted_images` and must be freed via `clear`.
pub const ImageRefusals = struct {
    route: [model_provider.max_route_key_bytes]u8 = undefined,
    /// 0 when nothing was accepted, or the route was too long to keep.
    route_len: usize = 0,
    accepted: std.ArrayList(u64) = .empty,
    refused: [max_refused_images]u64 = undefined,
    refused_len: usize = 0,

    /// Matches the largest supported per-request image cap (Google AI Studio).
    pub const max_accepted_images: usize = 3600;
    /// The most refused images a conversation keeps out. A newer refusal
    /// replaces the oldest.
    pub const max_refused_images = 64;

    pub noinline fn clear(self: *ImageRefusals, alloc: Allocator) void {
        self.accepted.deinit(alloc);
        self.* = .{};
    }

    fn isRefused(self: *const ImageRefusals, key: u64) bool {
        return std.mem.findScalar(u64, self.refused[0..self.refused_len], key) != null;
    }

    /// Records the images a request to `route` carried when it succeeded.
    /// Allocates before updating `route` so OOM leaves prior state intact.
    pub noinline fn noteAccepted(self: *ImageRefusals, alloc: Allocator, route: []const u8, keys: []const u64) Allocator.Error!void {
        if (route.len > self.route.len) {
            self.route_len = 0;
            self.accepted.clearRetainingCapacity();
            return;
        }
        const keep = @min(keys.len, max_accepted_images);
        try self.accepted.ensureTotalCapacity(alloc, keep);
        @memcpy(self.route[0..route.len], route);
        self.route_len = route.len;
        self.accepted.clearRetainingCapacity();
        self.accepted.appendSliceAssumeCapacity(keys[0..keep]);
    }

    pub fn noteRefused(self: *ImageRefusals, keys: []const u64) void {
        for (keys) |key| {
            if (self.isRefused(key)) continue;
            if (self.refused_len == self.refused.len) {
                @memmove(self.refused[0 .. self.refused.len - 1], self.refused[1..]);
                self.refused_len -= 1;
            }
            self.refused[self.refused_len] = key;
            self.refused_len += 1;
        }
    }

    /// The keys among `keys` that `route` has not taken in the last request
    /// that succeeded: every key when that request went to another provider
    /// or model. Returned keys are allocated in `arena`.
    pub fn untried(self: *const ImageRefusals, arena: Allocator, route: []const u8, keys: []const u64) Allocator.Error![]const u64 {
        const accepted: []const u64 = if (self.route_len > 0 and std.mem.eql(u8, self.route[0..self.route_len], route))
            self.accepted.items
        else
            &.{};
        var result: std.ArrayList(u64) = .empty;
        for (keys) |key| {
            if (std.mem.findScalar(u64, accepted, key) == null) try result.append(arena, key);
        }
        return result.items;
    }
};

/// Leaves out of `messages` every image whose key is in `refused`, each with
/// a note. Returned messages are `messages` itself when nothing is left out,
/// otherwise a copy allocated in `arena`. `tool_text_limit` bounds tool
/// result content after the note is added.
pub fn withholdRefused(
    arena: Allocator,
    messages: []const ChatMessage,
    refused: []const u64,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    if (refused.len == 0) return .{ .messages = messages };
    var projected: ?[]ChatMessage = null;
    var withheld: usize = 0;
    for (messages, 0..) |message, index| {
        var kept_attachments: std.ArrayList(types.ImageAttachment) = .empty;
        var attachment_notes: std.Io.Writer.Allocating = .init(arena);
        for (message.images) |image| {
            if (std.mem.findScalar(u64, refused, attachmentKey(image)) == null) {
                try kept_attachments.append(arena, image);
            } else {
                fmt_rt.print(&attachment_notes.writer, "[Image #{d} not sent: the provider refused a request that carried it.]\n", .{image.id}) catch return error.OutOfMemory;
            }
        }
        var kept_tool_images: std.ArrayList(types.ToolImage) = .empty;
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images) |image| {
                if (std.mem.findScalar(u64, refused, toolImageKey(image)) == null) try kept_tool_images.append(arena, image);
            }
        }
        const left_attachments = message.images.len - kept_attachments.items.len;
        const tool_images_len = if (message.tool_result_memory) |memory| memory.tool_images.len else 0;
        const left_tool_images = tool_images_len - kept_tool_images.items.len;
        if (left_attachments == 0 and left_tool_images == 0) continue;

        const copy = projected orelse try arena.dupe(ChatMessage, messages);
        projected = copy;
        const target = &copy[index];
        if (left_attachments > 0) {
            target.images = kept_attachments.items;
            target.content = try std.mem.concat(arena, u8, &.{ attachment_notes.written(), target.content orelse "" });
        }
        if (left_tool_images > 0) {
            target.tool_result_memory.?.tool_images = kept_tool_images.items;
            const subject = if (left_tool_images == 1) "1 image" else try fmt_rt.allocPrint(arena, "{d} images", .{left_tool_images});
            const notice = try fmt_rt.allocPrint(arena, "[{s} from this result not sent: the provider refused a request that carried {s}.]\n", .{ subject, if (left_tool_images == 1) "it" else "them" });
            target.content = try prependNotice(arena, notice, target.content orelse "", tool_text_limit);
        }
        withheld += left_attachments + left_tool_images;
    }
    return .{ .messages = projected orelse messages, .withheld = withheld };
}

test "a refused image leaves every request with a note, and the others stay" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gif = types.ToolImage{ .data = @constCast("R0lGODlh"), .mime_type = @constCast("image/gif") };
    const png = types.ToolImage{ .data = @constCast("iVBORw0K"), .mime_type = @constCast("image/png") };
    const tool_images = [_]types.ToolImage{ gif, png };
    const pasted = [_]types.ImageAttachment{.{ .id = 2, .path = @constCast("/tmp/a.gif"), .media_type = @constCast("image/gif") }};
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "look", .images = &pasted },
        .{ .role = .tool, .content = "image attached", .tool_result_memory = .{ .tool_images = &tool_images } },
    };

    const none = try withholdRefused(arena, &messages, &.{}, 1000);
    try std.testing.expectEqual(@as(usize, 0), none.withheld);
    try std.testing.expectEqual(@as([*]const ChatMessage, &messages), none.messages.ptr);

    const refused = [_]u64{ toolImageKey(gif), attachmentKey(pasted[0]) };
    const projection = try withholdRefused(arena, &messages, &refused, 1000);
    try std.testing.expectEqual(@as(usize, 2), projection.withheld);
    try std.testing.expectEqual(@as(usize, 0), projection.messages[0].images.len);
    try std.testing.expectEqualStrings("[Image #2 not sent: the provider refused a request that carried it.]\nlook", projection.messages[0].content.?);
    const kept = projection.messages[1].tool_result_memory.?.tool_images;
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("image/png", kept[0].mime_type);
    try std.testing.expectEqualStrings("[1 image from this result not sent: the provider refused a request that carried it.]\nimage attached", projection.messages[1].content.?);
    // History is never changed.
    try std.testing.expectEqual(@as(usize, 2), messages[1].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings("look", messages[0].content.?);

    // The same image in another result, or rebuilt, has the same key.
    const again = types.ToolImage{ .data = @constCast("R0lGODlh"), .mime_type = @constCast("image/gif") };
    try std.testing.expectEqual(toolImageKey(gif), toolImageKey(again));
}

test "a conversation knows which images its model took, and keeps the newest refusals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alloc = std.testing.allocator;
    var refusals: ImageRefusals = .{};
    defer refusals.clear(alloc);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, try refusals.untried(arena, "a/model", &.{ 1, 2 }));
    try refusals.noteAccepted(alloc, "a/model", &.{ 1, 2 });
    try std.testing.expectEqualSlices(u64, &.{3}, try refusals.untried(arena, "a/model", &.{ 1, 2, 3 }));
    // Another model has taken none of them.
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, try refusals.untried(arena, "b/model", &.{ 1, 2, 3 }));
    // A model id too long to keep forgets what was taken.
    try refusals.noteAccepted(alloc, &@as([model_provider.max_route_key_bytes + 1]u8, @splat('m')), &.{1});
    try std.testing.expectEqualSlices(u64, &.{1}, try refusals.untried(arena, "a/model", &.{1}));
    // Another provider that names the same model has taken none of them.
    try refusals.noteAccepted(alloc, try model_provider.routeKey(arena, .gateway, "a/model"), &.{ 1, 2 });
    try std.testing.expectEqualSlices(u64, &.{}, try refusals.untried(arena, try model_provider.routeKey(arena, .gateway, "a/model"), &.{ 1, 2 }));
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, try refusals.untried(arena, try model_provider.routeKey(arena, .codex, "a/model"), &.{ 1, 2 }));

    refusals.noteRefused(&.{ 7, 7 });
    try std.testing.expectEqual(@as(usize, 1), refusals.refused_len);
    for (0..ImageRefusals.max_refused_images) |index| refusals.noteRefused(&.{100 + index});
    try std.testing.expect(!refusals.isRefused(7));
    try std.testing.expect(refusals.isRefused(100));
    try std.testing.expect(refusals.isRefused(100 + ImageRefusals.max_refused_images - 1));
    try std.testing.expectEqual(@as(usize, ImageRefusals.max_refused_images), refusals.refused_len);
}

test "oldest images leave until the request fits" {
    const limits = Limits{ .max_request_bytes = 1000, .max_images = 10 };
    const sizes = [_]usize{ 400, 400, 400 };
    try std.testing.expectEqual(@as(usize, 0), oldestImagesToWithhold(&sizes, 1000, limits).count);
    try std.testing.expectEqual(@as(usize, 1), oldestImagesToWithhold(&sizes, 1001, limits).count);
    // 1300 - 400 + 320 = 1220, then 1220 - 400 + 320 = 1140, then 1060.
    try std.testing.expectEqual(@as(usize, 3), oldestImagesToWithhold(&sizes, 1300, limits).count);
    try std.testing.expectEqual(@as(usize, 3), oldestImagesToWithhold(&sizes, 50_000, limits).count);
    try std.testing.expectEqual(@as(usize, 0), oldestImagesToWithhold(&.{}, 50_000, limits).count);
}

test "a request fits the transport's limit as well as the provider's" {
    try std.testing.expectEqual(default_max_request_bytes, maxRequestBytes(null, null));
    try std.testing.expectEqual(@as(usize, 4000), maxRequestBytes(4000, null));
    // A host transport that carries less lowers either limit.
    try std.testing.expectEqual(@as(usize, 8000), maxRequestBytes(null, 8000));
    try std.testing.expectEqual(@as(usize, 4000), maxRequestBytes(4000, 8000));
    try std.testing.expectEqual(@as(usize, 3000), maxRequestBytes(4000, 3000));
}

test "oldest images leave when a request carries too many" {
    const limits = Limits{ .max_request_bytes = 1_000_000, .max_images = 2 };
    const sizes = [_]usize{ 10, 10, 10, 10 };
    try std.testing.expectEqual(@as(usize, 2), oldestImagesToWithhold(&sizes, 100, limits).count);
    try std.testing.expectEqual(@as(usize, 0), oldestImagesToWithhold(sizes[0..2], 100, limits).count);
}

test "a session past the image limit leaves images out a block at a time" {
    const limits = Limits{ .max_request_bytes = 1_000_000, .max_images = 100 };
    const sizes: [130]usize = @splat(10);
    // The fewest that fit is one per image past 100; blocks hold 25.
    try std.testing.expectEqual(@as(usize, 0), blockCut(sizes[0..100], 0, limits));
    try std.testing.expectEqual(@as(usize, 25), blockCut(sizes[0..101], 1, limits));
    try std.testing.expectEqual(@as(usize, 25), blockCut(sizes[0..125], 25, limits));
    try std.testing.expectEqual(@as(usize, 50), blockCut(sizes[0..126], 26, limits));
    // Rounding never leaves out the newest block.
    try std.testing.expectEqual(@as(usize, 26), blockCut(sizes[0..30], 26, limits));
    // Large images end a block sooner: a quarter of the byte limit each.
    const large = [_]usize{ 300_000, 300_000, 300_000, 300_000 };
    try std.testing.expectEqual(@as(usize, 1), blockCut(&large, 1, limits));
    try std.testing.expectEqual(@as(usize, 3), blockCut(&large, 3, limits));
}

fn blockEnds(sizes: []const usize, limits: Limits, ends: *std.bit_set.Static(16)) void {
    const block_images = @max(1, limits.max_images / 4);
    const block_bytes = @max(1, limits.max_request_bytes / 4);
    var count: usize = 0;
    var bytes: usize = 0;
    for (sizes, 0..) |size, index| {
        count += 1;
        bytes += size;
        if (count < block_images and bytes < block_bytes) continue;
        ends.set(index + 1);
        count = 0;
        bytes = 0;
    }
}

test "a block cut covers the fewest that fit, keeps the newest block, and only grows" {
    const limits = Limits{ .max_request_bytes = 40, .max_images = 8 };
    const alphabet = [_]usize{ 1, 4, 9 };
    var sizes: [8]usize = undefined;
    var len: usize = 0;
    while (len <= 7) : (len += 1) {
        var combos: usize = 1;
        for (0..len) |_| combos *= alphabet.len;
        for (0..combos) |combo| {
            var rest = combo;
            for (sizes[0..len]) |*size| {
                size.* = alphabet[rest % alphabet.len];
                rest /= alphabet.len;
            }
            const seq = sizes[0..len];
            var ends: std.bit_set.Static(16) = .empty;
            blockEnds(seq, limits, &ends);
            var previous: usize = 0;
            for (0..len + 1) |minimal| {
                const cut = blockCut(seq, minimal, limits);
                try std.testing.expect(cut >= minimal and cut <= len);
                if (minimal == 0) try std.testing.expectEqual(@as(usize, 0), cut);
                if (minimal < len) try std.testing.expect(cut < len);
                if (cut != minimal) try std.testing.expect(ends.isSet(cut));
                try std.testing.expect(cut >= previous);
                previous = cut;
                // A new image never pulls the cut back.
                for (alphabet) |next| {
                    sizes[len] = next;
                    try std.testing.expect(blockCut(sizes[0 .. len + 1], minimal, limits) >= cut);
                }
            }
        }
    }
}

test "a growing session moves its cut forward and rarely" {
    const limits = Limits{ .max_request_bytes = 100_000, .max_images = 20 };
    var sizes: [80]usize = undefined;
    var previous: usize = 0;
    var minimal_changes: usize = 0;
    var cut_changes: usize = 0;
    var previous_minimal: usize = 0;
    for (0..sizes.len) |index| {
        sizes[index] = 2_000 + (index * 7_919) % 3_000;
        const seq = sizes[0 .. index + 1];
        var image_bytes: usize = 0;
        for (seq) |size| image_bytes += size;
        const text_bytes = 10_000 + index * 400;
        const minimal = oldestImagesToWithhold(seq, text_bytes + image_bytes, limits).count;
        const cut = blockCut(seq, minimal, limits);
        try std.testing.expect(cut >= previous);
        if (minimal != previous_minimal) minimal_changes += 1;
        if (cut != previous) cut_changes += 1;
        previous = cut;
        previous_minimal = minimal;
    }
    try std.testing.expect(minimal_changes > 40);
    try std.testing.expect(cut_changes * 3 <= minimal_changes);
}

fn testToolImage(arena: Allocator, encoded_len: usize) !types.ToolImage {
    const data = try arena.alloc(u8, encoded_len);
    @memset(data, 'A');
    return .{ .data = data, .mime_type = try arena.dupe(u8, "image/png") };
}

test "withholding keeps history and names how to reload each image" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inline_bytes = try arena.alloc(u8, 3000);
    @memset(inline_bytes, 0);
    const attachments = [_]types.ImageAttachment{.{
        .id = 1,
        .path = try arena.dupe(u8, "shot.png"),
        .media_type = try arena.dupe(u8, "image/png"),
        .inline_data = inline_bytes,
    }};
    const tool_images = [_]types.ToolImage{ try testToolImage(arena, 4000), try testToolImage(arena, 4000) };
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "compare these", .images = &attachments },
        .{ .role = .tool, .content = "<path>a.png</path>", .tool_result_memory = .{ .tool_images = &tool_images, .tool_image_handle = "image-result-call_a" } },
    };

    // 12,500 bytes against 9,000: the attachment (4,000 encoded) is enough.
    const first = try withholdOldestImages(arena, &messages, 12_500, .{ .max_request_bytes = 9000 }, 4096);
    try std.testing.expectEqual(@as(usize, 1), first.withheld);
    try std.testing.expectEqual(@as(usize, 0), first.messages[0].images.len);
    try std.testing.expect(std.mem.startsWith(u8, first.messages[0].content.?, "[Image #1 not sent to keep the request under the provider's size limit.]\n"));
    try std.testing.expect(std.mem.endsWith(u8, first.messages[0].content.?, "compare these"));
    try std.testing.expectEqual(@as(usize, 2), first.messages[1].tool_result_memory.?.tool_images.len);

    // Against 5,000 every image leaves, oldest first.
    const second = try withholdOldestImages(arena, &messages, 12_500, .{ .max_request_bytes = 5000 }, 4096);
    try std.testing.expectEqual(@as(usize, 3), second.withheld);
    try std.testing.expectEqual(@as(usize, 0), second.messages[1].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings(
        "[2 images from this result not sent to keep the request under the provider's size limit. Use read_tool_result with handle image-result-call_a to load them again.]\n<path>a.png</path>",
        second.messages[1].content.?,
    );

    // The caller's messages are unchanged.
    try std.testing.expectEqual(@as(usize, 1), messages[0].images.len);
    try std.testing.expectEqual(@as(usize, 2), messages[1].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings("compare these", messages[0].content.?);

    // A request that already fits is returned as is.
    const unchanged = try withholdOldestImages(arena, &messages, 9000, .{ .max_request_bytes = 9000 }, 4096);
    try std.testing.expectEqual(@as(usize, 0), unchanged.withheld);
    try std.testing.expectEqual(@as([*]const ChatMessage, &messages), unchanged.messages.ptr);
}

test "images no request can carry leave before it is built, and none it can" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool_images: [6]types.ToolImage = undefined;
    for (&tool_images) |*image| image.* = try testToolImage(arena, 4000);
    const messages = [_]ChatMessage{
        .{ .role = .tool, .content = "<path>a.png</path>", .tool_result_memory = .{ .tool_images = tool_images[0..3], .tool_image_handle = "image-result-a" } },
        .{ .role = .tool, .content = "<path>b.png</path>", .tool_result_memory = .{ .tool_images = tool_images[3..], .tool_image_handle = "image-result-b" } },
    };

    // 24,000 bytes of images against 10,000: the oldest four leave, whatever
    // the text adds, and the newest two stay for the exact fit.
    const before = try withholdImagesPastLimit(arena, &messages, .{ .max_request_bytes = 10_000 }, 4096);
    try std.testing.expectEqual(@as(usize, 4), before.withheld);
    try std.testing.expectEqual(@as(usize, 0), before.messages[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 2), before.messages[1].tool_result_memory.?.tool_images.len);
    // Fitting the whole body withholds at least as many.
    const sizes = [_]usize{ 4000, 4000, 4000, 4000, 4000, 4000 };
    for ([_]usize{ 24_000, 24_100, 30_000 }) |body_bytes| {
        try std.testing.expect(oldestImagesToWithhold(&sizes, body_bytes, .{ .max_request_bytes = 10_000 }).count >= before.withheld);
    }

    // Images that fit by size stay for the exact fit to decide.
    const fits = try withholdImagesPastLimit(arena, &messages, .{ .max_request_bytes = 30_000 }, 4096);
    try std.testing.expectEqual(@as(usize, 0), fits.withheld);
    try std.testing.expectEqual(@as([*]const ChatMessage, &messages), fits.messages.ptr);

    // The image count limit applies too.
    const many: [default_max_request_images + 5]usize = @splat(1);
    try std.testing.expectEqual(@as(usize, 5), oldestImagesToWithhold(&many, many.len, .{ .max_request_bytes = largestRequestBytes(null) }).count);
}

test "no learned limit lowers the bound a request is fit below" {
    try std.testing.expectEqual(default_max_request_bytes, largestRequestBytes(null));
    try std.testing.expectEqual(default_max_request_bytes, largestRequestBytes(1000));
    // A rejected request that was mostly text can teach a larger limit.
    try std.testing.expectEqual(default_max_request_bytes + 1, largestRequestBytes(default_max_request_bytes + 1));
}

test "withheld snapshot attachments point at their saved file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var notice: std.Io.Writer.Allocating = .init(arena);
    try writeAttachmentNotice(arena, &notice.writer, .{
        .id = 3,
        .path = try arena.dupe(u8, "screen.png"),
        .media_type = try arena.dupe(u8, "image/png"),
        .snapshot_path = try arena.dupe(u8, "/home/u/.fx/sessions/s/images/3.bin"),
    }, .size, "");
    try std.testing.expectEqualStrings(
        "[Image #3 not sent to keep the request under the provider's size limit. The original is saved at /home/u/.fx/sessions/s/images/3.bin; read_file it to see it again.]\n",
        notice.written(),
    );
}

test "a prompt image left out for size names its session's blob (D89)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image = try image_attachments.captureInlineImageBytesInMemory(arena, 1, "image/png", &image_data.testPngHeader(10, 10));
    image.snapshot_path = try arena.dupe(u8, "/tmp/fx-image-snapshots-0123456789abcdef/image-1.bin");
    image.blob_path = try arena.dupe(u8, "/Users/example/.fx/sessions/v2/s/blobs/0123abcd");
    const in_blob = [_]ChatMessage{.{ .role = .user, .content = "look", .images = &.{image} }};
    const named = try withholdImagesPastLimit(arena, &in_blob, .{ .max_request_bytes = 1 }, 4096);
    try std.testing.expectEqual(@as(usize, 1), named.withheld);
    try std.testing.expect(std.mem.find(u8, named.messages[0].content.?, "The original is saved at /Users/example/.fx/sessions/v2/s/blobs/0123abcd;") != null);
    // Inline bytes without a blob have no saved file to name.
    var unsaved = image;
    unsaved.blob_path = null;
    const inline_only = [_]ChatMessage{.{ .role = .user, .content = "look", .images = &.{unsaved} }};
    const unnamed = try withholdImagesPastLimit(arena, &inline_only, .{ .max_request_bytes = 1 }, 4096);
    try std.testing.expect(std.mem.find(u8, unnamed.messages[0].content.?, "saved at") == null);
}

test "a withheld tool image without a saved handle says so plainly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "[1 image from this result not sent to keep the request under the provider's size limit.]\n",
        try toolImagesNotice(arena, 1, null, .size, ""),
    );
    try std.testing.expectEqualStrings(
        "[1 image from this result not sent to keep the request under the provider's size limit. Use read_tool_result with handle image-result-a to load it again.]\n",
        try toolImagesNotice(arena, 1, "image-result-a", .size, ""),
    );
}

test "withholdOldestImages uses image limit wording when strictly count-triggered" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]types.ToolImage{ try testToolImage(arena, 64), try testToolImage(arena, 64) };
    const messages = [_]ChatMessage{.{ .role = .tool, .content = "<path>a.png</path>", .tool_result_memory = .{ .tool_images = &images } }};
    const projected = try withholdOldestImages(arena, &messages, 256, .{ .max_request_bytes = 1_000_000, .max_images = 1 }, 4096);
    try std.testing.expect(std.mem.find(u8, projected.messages[0].content.?, "the provider's image limit") != null);
    try std.testing.expect(std.mem.find(u8, projected.messages[0].content.?, "the provider's size limit") == null);
}

test "ImageRefusals keeps more than 100 accepted keys" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var refusals: ImageRefusals = .{};
    defer refusals.clear(alloc);
    var keys: [200]u64 = undefined;
    for (&keys, 0..) |*k, i| k.* = i + 1;
    try refusals.noteAccepted(alloc, "google/gemini", &keys);
    try std.testing.expectEqual(@as(usize, 0), (try refusals.untried(arena, "google/gemini", &keys)).len);
}

test "withhold omits duplicate saved handle and path already in content" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const att = types.ImageAttachment{
        .id = 1,
        .path = try arena.dupe(u8, "a.png"),
        .media_type = try arena.dupe(u8, "image/png"),
        .snapshot_path = try arena.dupe(u8, "/tmp/img 1.bin"),
    };
    const quoted_att = types.ImageAttachment{
        .id = 2,
        .path = try arena.dupe(u8, "b.png"),
        .media_type = try arena.dupe(u8, "image/png"),
        .snapshot_path = try arena.dupe(u8, "/tmp/img\"2\\x.bin"),
    };
    const img = try testToolImage(arena, 64);
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "[Image #1 (image/png) is saved at \"/tmp/img 1.bin\".]\n[Image #2 (image/png) is saved at \"/tmp/img\\\"2\\\\x.bin\".]\nlook", .images = &.{ att, quoted_att } },
        .{ .role = .tool, .content = "Saved images: image-result-a. Use read_tool_result with this handle to load them again.\nok", .tool_result_memory = .{ .tool_images = &.{img}, .tool_image_handle = "image-result-a" } },
    };
    const projected = try withhold(arena, &messages, 3, .count, 4096);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, projected.messages[0].content.?, "/tmp/img 1.bin"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, projected.messages[0].content.?, "The original is saved at"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, projected.messages[1].content.?, "image-result-a"));
}

fn testEncodedPngToolImage(arena: Allocator, width: u32, height: u32) Allocator.Error!types.ToolImage {
    const raw = image_data.testPngHeader(width, height);
    const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    _ = std.base64.standard.Encoder.encode(encoded, &raw);
    return .{ .data = encoded, .mime_type = @constCast("image/png") };
}

test "projectNativeImages runs absolute_cap before prebuild before interleaved cliff and computes block_sizes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: image_attachments.AttachmentDimensionCache = .empty;
    defer cache.deinit(arena);

    // 100 valid + 1 invalid 9000px image against max_images=100: absolute_cap drops
    // the 9000px image first so prebuild does not evict the oldest valid image.
    var msgs: [101]ChatMessage = undefined;
    for (0..100) |i| {
        const imgs = try arena.alloc(types.ToolImage, 1);
        imgs[0] = try testEncodedPngToolImage(arena, 64, 64);
        msgs[i] = .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = imgs } };
    }
    const huge = try arena.alloc(types.ToolImage, 1);
    huge[0] = try testEncodedPngToolImage(arena, 9000, 1);
    msgs[100] = .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = huge } };
    const abs_first = try projectNativeImages(arena, arena, &cache, &msgs, .conservative, null, 4096);
    try std.testing.expectEqual(@as(usize, 1), abs_first.absolute_withheld);
    try std.testing.expectEqual(@as(usize, 0), abs_first.prebuild_withheld);
    try std.testing.expectEqual(@as(usize, 0), abs_first.cliff_withheld);
    try std.testing.expectEqual(@as(usize, 1), abs_first.messages[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 0), abs_first.messages[100].tool_result_memory.?.tool_images.len);

    // Interleaved user attachment (3000px, oldest) + tool image (3000px, newest) + 19 small tool images:
    // cliff drops ONLY the oldest oversized (the attachment), stopping at 20.
    const wide_att = try image_attachments.captureInlineImageBytesInMemory(arena, 1, "image/png", &image_data.testPngHeader(3000, 100));
    var mix: [21]ChatMessage = undefined;
    mix[0] = .{ .role = .user, .content = "u", .images = &.{wide_att} };
    for (1..20) |i| {
        const imgs = try arena.alloc(types.ToolImage, 1);
        imgs[0] = try testEncodedPngToolImage(arena, 64, 64);
        mix[i] = .{ .role = .tool, .content = "t", .tool_result_memory = .{ .tool_images = imgs } };
    }
    const wide_tool = try arena.alloc(types.ToolImage, 1);
    wide_tool[0] = try testEncodedPngToolImage(arena, 3000, 100);
    mix[20] = .{ .role = .tool, .content = "t", .tool_result_memory = .{ .tool_images = wide_tool } };
    const mix_proj = try projectNativeImages(arena, arena, &cache, &mix, .conservative, null, 4096);
    try std.testing.expectEqual(@as(usize, 1), mix_proj.cliff_withheld);
    try std.testing.expectEqual(@as(usize, 0), mix_proj.messages[0].images.len);
    try std.testing.expectEqual(@as(usize, 1), mix_proj.messages[20].tool_result_memory.?.tool_images.len);
    // block_sizes excludes mid-sequence cliff drop (20, not 21).
    try std.testing.expectEqual(@as(usize, 20), mix_proj.block_sizes.len);

    // DeepSeek: 14x5000 kept, 15x5000 drops 1 leaving 14, 21x2500 kept, 8192 kept, 8193 dropped.
    const ds = image_data.ImageLimits{ .max_images = 600, .max_dimension_px = 8192, .cliff = .{ .max_full_res_images = 14, .max_dimension_px = 4096 } };
    var ds_5k: [15]ChatMessage = undefined;
    for (&ds_5k) |*m| {
        const imgs = try arena.alloc(types.ToolImage, 1);
        imgs[0] = try testEncodedPngToolImage(arena, 5000, 5000);
        m.* = .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = imgs } };
    }
    try std.testing.expectEqual(@as(usize, 0), (try projectNativeImages(arena, arena, &cache, ds_5k[0..14], ds, null, 4096)).cliff_withheld);
    try std.testing.expectEqual(@as(usize, 1), (try projectNativeImages(arena, arena, &cache, &ds_5k, ds, null, 4096)).cliff_withheld);
    var ds_2500: [21]ChatMessage = undefined;
    for (&ds_2500) |*m| {
        const imgs = try arena.alloc(types.ToolImage, 1);
        imgs[0] = try testEncodedPngToolImage(arena, 2500, 2500);
        m.* = .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = imgs } };
    }
    try std.testing.expectEqual(@as(usize, 0), (try projectNativeImages(arena, arena, &cache, &ds_2500, ds, null, 4096)).cliff_withheld);
    const edge_ok = try arena.alloc(types.ToolImage, 1);
    edge_ok[0] = try testEncodedPngToolImage(arena, 8192, 1);
    const edge_bad = try arena.alloc(types.ToolImage, 1);
    edge_bad[0] = try testEncodedPngToolImage(arena, 8193, 1);
    const edge_msgs = [_]ChatMessage{
        .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = edge_ok } },
        .{ .role = .tool, .content = "ok", .tool_result_memory = .{ .tool_images = edge_bad } },
    };
    const edge_proj = try projectNativeImages(arena, arena, &cache, &edge_msgs, ds, null, 4096);
    try std.testing.expectEqual(@as(usize, 1), edge_proj.absolute_withheld);
    try std.testing.expectEqual(@as(usize, 1), edge_proj.messages[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 0), edge_proj.messages[1].tool_result_memory.?.tool_images.len);
}

test "count caps at 601, 1501, 3001, and 3601 and ImageRefusals 3600 cap + OOM sweep" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]usize{ 600, 1500, 3000, 3600 }) |cap| {
        const sizes = try arena.alloc(usize, cap + 1);
        @memset(sizes, 1);
        const plan = oldestImagesToWithhold(sizes, sizes.len, .{ .max_request_bytes = default_max_request_bytes, .max_images = cap });
        try std.testing.expectEqual(@as(usize, 1), plan.count);
        try std.testing.expect(!plan.for_bytes);
    }

    // 3600 cap
    var keys: [ImageRefusals.max_accepted_images + 5]u64 = undefined;
    for (&keys, 0..) |*k, i| k.* = i + 1;
    var refusals: ImageRefusals = .{};
    defer refusals.clear(std.testing.allocator);
    try refusals.noteAccepted(std.testing.allocator, "google/gemini", &keys);
    try std.testing.expectEqual(ImageRefusals.max_accepted_images, refusals.accepted.items.len);
    try std.testing.expectEqual(@as(usize, 5), (try refusals.untried(arena, "google/gemini", &keys)).len);

    // OOM preserves prior route and accepted keys with zero leaks
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            var state: ImageRefusals = .{};
            defer state.clear(alloc);
            try state.noteAccepted(alloc, "route/a", &.{ 1, 2 });
            var big: [64]u64 = undefined;
            for (&big, 0..) |*k, i| k.* = 100 + i;
            state.noteAccepted(alloc, "route/b", &big) catch |err| {
                try std.testing.expectEqualStrings("route/a", state.route[0..state.route_len]);
                try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, state.accepted.items);
                return err;
            };
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}
