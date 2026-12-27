const std = @import("std");
const types = @import("../../shared/types.zig");
const durable_model = @import("../../shared/durable_model.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_decode = @import("../../shared/json_decode.zig");
const session_codec = @import("../../session/session_codec.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const magic = "FXCP";
/// Version 2 stores inline image bytes raw in a blob section after the JSON.
/// Its little-endian payload is:
///   u32 json_len | json | u32 blob_count | (u32 blob_len | blob)*
const version: u16 = 2;
/// Version 3 has version 2's layout, and its JSON may name images instead of
/// holding their bytes: ones the host stored (`inline_ref`), or ones the
/// session dropped. Only a checkpoint that names one is version 3, so an fx
/// that reads only version 2 reports a newer checkpoint instead of an
/// invalid one.
const naming_version: u16 = 3;
/// Version 4 has version 3's layout, and its history holds a turn at
/// execution schema 11 or later (`session_codec.executionUsesNotesSchema`:
/// D93, D94, D103, D106), so an fx that reads only up to version 3 reports a
/// newer checkpoint instead of an invalid one.
const notes_version: u16 = 4;
/// Version 5 has version 4's layout, and its history holds a steering
/// handoff (`session_codec.turnHasSteeringHandoff`), so an fx that reads only
/// up to version 4 reports a newer checkpoint instead of an invalid one.
const handoff_version: u16 = 5;
/// Version 6 has version 5's layout, and its history carries durable tool-call
/// `provenance` (`session_codec.turnHasPersistedProvenance`), so an older fx
/// reports a newer checkpoint instead of an invalid one.
const provenance_version: u16 = 6;
/// Version 1 embedded inline image bytes as base64 inside a JSON-only payload.
const json_only_version: u16 = 1;
const header_bytes: usize = 4 + 2 + 2 + 4 + Sha256.digest_length;
const length_bytes: usize = 4;
pub const max_checkpoint_bytes: usize = 4 * 1024 * 1024;
pub const max_history_turns: usize = 1024;

pub const Error = Allocator.Error || error{
    CheckpointTooLarge,
    CorruptCheckpoint,
    InvalidCheckpoint,
    UnsupportedCheckpointVersion,
};

/// What a checkpoint records about the agent that saved it, so a resume can
/// tell when it continues with another libfx, other tools, or another model.
/// Each field is the host's opaque text, empty when it gave none: the model
/// at most `durable_model.max_bytes`, the others at most
/// `max_meta_field_bytes`. Older checkpoints carry none, and readers that
/// predate it ignore it.
pub const Meta = struct {
    libfx_version: []const u8 = "",
    tool_schema_hash: []const u8 = "",
    model: []const u8 = "",

    pub fn isEmpty(self: Meta) bool {
        return self.libfx_version.len == 0 and self.tool_schema_hash.len == 0 and self.model.len == 0;
    }

    pub fn fits(self: Meta) bool {
        return self.libfx_version.len <= max_meta_field_bytes and
            self.tool_schema_hash.len <= max_meta_field_bytes and
            self.model.len <= durable_model.max_bytes;
    }

    /// A copy owned by `alloc`, for `free`.
    pub fn dupe(self: Meta, alloc: Allocator) Allocator.Error!Meta {
        const libfx_version = try alloc.dupe(u8, self.libfx_version);
        errdefer alloc.free(libfx_version);
        const tool_schema_hash = try alloc.dupe(u8, self.tool_schema_hash);
        errdefer alloc.free(tool_schema_hash);
        return .{ .libfx_version = libfx_version, .tool_schema_hash = tool_schema_hash, .model = try alloc.dupe(u8, self.model) };
    }

    /// Frees a `Meta` that `dupe` or `decode` returned.
    pub fn free(self: Meta, alloc: Allocator) void {
        alloc.free(self.libfx_version);
        alloc.free(self.tool_schema_hash);
        alloc.free(self.model);
    }

    /// Writes it as the JSON object `fromJson` reads.
    pub fn writeJson(self: Meta, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("{\"libfxVersion\":");
        try text_utils.writeJsonCompact(self.libfx_version, writer);
        try writer.writeAll(",\"toolSchemaHash\":");
        try text_utils.writeJsonCompact(self.tool_schema_hash, writer);
        try writer.writeAll(",\"model\":");
        try text_utils.writeJsonCompact(self.model, writer);
        try writer.writeByte('}');
    }
};
/// The longest libfx version or tool schema hash a host may give. A model id
/// is bounded by `durable_model.max_bytes` instead.
const max_meta_field_bytes: usize = 1024;

pub const Decoded = struct {
    history: []types.HistoryTurn,
    usage: types.Usage,
    /// Owned by the decoding allocator.
    meta: Meta,

    pub fn deinit(self: *Decoded, alloc: Allocator) void {
        types.freeHistoryTurnSlice(alloc, self.history);
        self.meta.free(alloc);
        self.* = undefined;
    }
};

/// `meta` is recorded when any of its fields is set; each must fit its bound
/// (`Meta.fits`). The checkpoint holds every image's bytes.
pub fn encode(
    alloc: Allocator,
    history: []const types.HistoryTurn,
    usage: types.Usage,
    meta: Meta,
) Error![]u8 {
    return encodeWith(alloc, history, usage, meta, null);
}

/// Like `encode`, but names the images `stored` holds instead of holding
/// their bytes.
pub fn encodeNamingImages(
    alloc: Allocator,
    history: []const types.HistoryTurn,
    usage: types.Usage,
    meta: Meta,
    stored: *const session_codec.StoredImages,
) Error![]u8 {
    return encodeWith(alloc, history, usage, meta, stored);
}

fn encodeWith(
    alloc: Allocator,
    history: []const types.HistoryTurn,
    usage: types.Usage,
    meta: Meta,
    stored: ?*const session_codec.StoredImages,
) Error![]u8 {
    std.debug.assert(meta.fits());
    if (history.len > max_history_turns) return error.CheckpointTooLarge;
    const payload_limit = max_checkpoint_bytes - header_bytes;
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    var blobs: std.ArrayList([]const u8) = .empty;
    defer blobs.deinit(alloc);
    const image_blobs: session_codec.ImageBlobs = .{ .alloc = alloc, .items = &blobs };
    var blob_section_bytes: usize = 0;
    var names_images = false;
    var uses_notes = false;
    var has_handoff = false;
    var has_provenance = false;

    json.writer.writeAll("{\"history\":[") catch return error.OutOfMemory;
    for (history, 0..) |turn, index| {
        if (index > 0) json.writer.writeByte(',') catch return error.OutOfMemory;
        const first_new_blob = blobs.items.len;
        names_images = names_images or session_codec.turnNamesImages(turn, stored);
        uses_notes = uses_notes or session_codec.turnUsesNotesSchema(turn);
        has_handoff = has_handoff or session_codec.turnHasSteeringHandoff(turn);
        has_provenance = has_provenance or session_codec.turnHasPersistedProvenance(turn);
        const written = if (stored) |names|
            session_codec.writeHistoryTurnNamingImages(&json.writer, turn, .{ .stored = names, .blobs = image_blobs })
        else
            session_codec.writeHistoryTurnWithImageBlobs(&json.writer, turn, image_blobs);
        written catch |err| switch (err) {
            error.InvalidSessionFormat => return error.InvalidCheckpoint,
            else => return error.OutOfMemory,
        };
        for (blobs.items[first_new_blob..]) |blob| blob_section_bytes +|= length_bytes +| blob.len;
        if (payloadBytes(json.written().len, blob_section_bytes) > payload_limit) {
            return error.CheckpointTooLarge;
        }
    }
    json.writer.writeAll("],\"usage\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(usage, &json.writer) catch return error.OutOfMemory;
    if (!meta.isEmpty()) {
        json.writer.writeAll(",\"meta\":") catch return error.OutOfMemory;
        meta.writeJson(&json.writer) catch return error.OutOfMemory;
    }
    json.writer.writeByte('}') catch return error.OutOfMemory;
    const payload_len = payloadBytes(json.written().len, blob_section_bytes);
    if (payload_len > payload_limit) return error.CheckpointTooLarge;

    // Every length below is bounded by payload_limit, so each fits in a u32.
    const out = try alloc.alloc(u8, header_bytes + payload_len);
    var cursor: usize = header_bytes;
    writeSection(out, &cursor, json.written());
    writeLength(out, &cursor, blobs.items.len);
    for (blobs.items) |blob| writeSection(out, &cursor, blob);
    std.debug.assert(cursor == out.len);

    @memcpy(out[0..magic.len], magic);
    const checkpoint_version = if (has_provenance)
        provenance_version
    else if (has_handoff)
        handoff_version
    else if (uses_notes)
        notes_version
    else if (names_images)
        naming_version
    else
        version;
    std.mem.writeInt(u16, out[4..6], checkpoint_version, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(payload_len), .little);
    Sha256.hash(out[header_bytes..], out[12..header_bytes], .{});
    return out;
}

fn payloadBytes(json_len: usize, blob_section_bytes: usize) usize {
    return length_bytes +| json_len +| length_bytes +| blob_section_bytes;
}

fn writeLength(out: []u8, cursor: *usize, value: usize) void {
    std.mem.writeInt(u32, out[cursor.*..][0..length_bytes], @intCast(value), .little);
    cursor.* += length_bytes;
}

fn writeSection(out: []u8, cursor: *usize, bytes: []const u8) void {
    writeLength(out, cursor, bytes.len);
    @memcpy(out[cursor.*..][0..bytes.len], bytes);
    cursor.* += bytes.len;
}

pub fn decode(alloc: Allocator, bytes: []const u8) Error!Decoded {
    return decodeWithImages(alloc, bytes, null);
}

/// Like `decode`, but resolves named images through `names`. Without it a
/// checkpoint that names images is invalid. A name `names` cannot resolve is
/// recorded there, and the decoded images it names have no bytes.
pub fn decodeWithImages(alloc: Allocator, bytes: []const u8, names: ?*session_codec.ImageResolver) Error!Decoded {
    if (bytes.len < header_bytes or bytes.len > max_checkpoint_bytes) {
        return error.CorruptCheckpoint;
    }
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.CorruptCheckpoint;
    const checkpoint_version = std.mem.readInt(u16, bytes[4..6], .little);
    if (checkpoint_version == 0 or checkpoint_version > provenance_version) {
        return error.UnsupportedCheckpointVersion;
    }
    if (std.mem.readInt(u16, bytes[6..8], .little) != 0) {
        return error.CorruptCheckpoint;
    }
    const payload_len: usize = std.mem.readInt(u32, bytes[8..12], .little);
    if (payload_len != bytes.len - header_bytes) return error.CorruptCheckpoint;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes[header_bytes..], &digest, .{});
    if (!std.crypto.timing_safe.eql([Sha256.digest_length]u8, digest, bytes[12..header_bytes].*)) {
        return error.CorruptCheckpoint;
    }
    const payload = bytes[header_bytes..];
    if (checkpoint_version == json_only_version) return decodeJson(alloc, payload, .{});

    var reader: PayloadReader = .{ .bytes = payload };
    const json = reader.section() orelse return error.CorruptCheckpoint;
    const blob_count = reader.length() orelse return error.CorruptCheckpoint;
    // Every blob needs at least its length prefix.
    if (blob_count > reader.remaining() / length_bytes) return error.CorruptCheckpoint;
    const blobs = try alloc.alloc([]const u8, blob_count);
    defer alloc.free(blobs);
    for (blobs) |*blob| blob.* = reader.section() orelse return error.CorruptCheckpoint;
    if (reader.remaining() != 0) return error.CorruptCheckpoint;
    var blob_reader: session_codec.ImageBlobReader = .{ .blobs = blobs };
    // Only a checkpoint from version 3 on names images.
    return decodeJson(alloc, json, .{
        .blobs = &blob_reader,
        .names = if (checkpoint_version >= naming_version) names else null,
    });
}

/// Reads length-prefixed sections from a version 2 payload. Returned slices
/// borrow from `bytes`.
const PayloadReader = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn remaining(self: PayloadReader) usize {
        return self.bytes.len - self.offset;
    }

    fn length(self: *PayloadReader) ?usize {
        if (self.remaining() < length_bytes) return null;
        const value = std.mem.readInt(u32, self.bytes[self.offset..][0..length_bytes], .little);
        self.offset += length_bytes;
        return value;
    }

    fn section(self: *PayloadReader) ?[]const u8 {
        const len = self.length() orelse return null;
        if (len > self.remaining()) return null;
        const bytes = self.bytes[self.offset..][0..len];
        self.offset += len;
        return bytes;
    }
};

fn decodeJson(alloc: Allocator, json: []const u8, images: session_codec.ImageSources) Error!Decoded {
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        json,
        .{},
    ) catch return error.InvalidCheckpoint;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCheckpoint;
    const history_value = parsed.value.object.get("history") orelse
        return error.InvalidCheckpoint;
    const usage_value = parsed.value.object.get("usage") orelse
        return error.InvalidCheckpoint;
    if (history_value != .array or history_value.array.items.len > max_history_turns) {
        return error.InvalidCheckpoint;
    }
    const history = try alloc.alloc(types.HistoryTurn, history_value.array.items.len);
    var decoded_count: usize = 0;
    errdefer {
        for (history[0..decoded_count]) |turn| types.freeHistoryTurn(alloc, turn);
        alloc.free(history);
    }
    for (history_value.array.items, 0..) |turn_value, index| {
        history[index] = session_codec.parseHistoryTurnWithImages(alloc, turn_value, images) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidCheckpoint,
        };
        decoded_count += 1;
    }
    if (images.blobs) |blobs| {
        if (!blobs.consumedAll()) return error.InvalidCheckpoint;
    }
    const usage = json_decode.parseFromValueLeaky(types.Usage, alloc, usage_value, .{}) catch
        return error.InvalidCheckpoint;
    const meta = try decodeMeta(alloc, parsed.value.object.get("meta"));
    return .{ .history = history, .usage = usage, .meta = meta };
}

fn decodeMeta(alloc: Allocator, value: ?std.json.Value) Error!Meta {
    const borrowed = if (value) |found| metaFromJson(found) catch return error.InvalidCheckpoint else Meta{};
    return borrowed.dupe(alloc);
}

/// Reads the object `Meta.writeJson` writes; fields it does not know are
/// left alone. The result borrows from `value`.
pub fn metaFromJson(value: std.json.Value) error{InvalidMeta}!Meta {
    if (value != .object) return error.InvalidMeta;
    var meta: Meta = .{};
    inline for (.{ .{ "libfxVersion", "libfx_version" }, .{ "toolSchemaHash", "tool_schema_hash" }, .{ "model", "model" } }) |field| {
        if (value.object.get(field[0])) |text| {
            if (text != .string) return error.InvalidMeta;
            @field(meta, field[1]) = text.string;
        }
    }
    if (!meta.fits()) return error.InvalidMeta;
    return meta;
}

test "kernel checkpoint round trips history and usage" {
    const alloc = std.testing.allocator;
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("hello") },
        .assistant = @constCast("world"),
    } }};
    const bytes = try encode(alloc, &history, .{ .input_tokens = 3, .output_tokens = 2 }, .{});
    defer alloc.free(bytes);
    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), decoded.history.len);
    try std.testing.expectEqualStrings("hello", decoded.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("world", decoded.history[0].assistant.assistant);
    try std.testing.expectEqual(@as(?u64, 3), decoded.usage.input_tokens);
}

test "kernel checkpoint carries the saving agent's libfx, tools and model" {
    const alloc = std.testing.allocator;
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("hello") },
        .assistant = @constCast("world"),
    } }};
    const meta: Meta = .{ .libfx_version = "2", .tool_schema_hash = "1a2b3c4d", .model = "provider/model" };
    const bytes = try encode(alloc, &history, .{}, meta);
    defer alloc.free(bytes);
    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings("2", decoded.meta.libfx_version);
    try std.testing.expectEqualStrings("1a2b3c4d", decoded.meta.tool_schema_hash);
    try std.testing.expectEqualStrings("provider/model", decoded.meta.model);
    try std.testing.expectEqualStrings("world", decoded.history[0].assistant.assistant);

    // A checkpoint saved without it, as older ones were, decodes with none.
    const bare = try encode(alloc, &history, .{}, .{});
    defer alloc.free(bare);
    try std.testing.expect(std.mem.find(u8, bare, "\"meta\"") == null);
    var plain = try decode(alloc, bare);
    defer plain.deinit(alloc);
    try std.testing.expect(plain.meta.isEmpty());
}

test "checkpoint keeps a model id of 300 and 1024 bytes and refuses 1025" {
    const alloc = std.testing.allocator;
    inline for (.{ 300, 1024 }) |len| {
        const json = "{\"history\":[],\"usage\":{},\"meta\":{\"model\":\"" ++ text_utils.repeat("m", len) ++ "\"}}";
        var decoded = try decodeJson(alloc, json, .{});
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, len), decoded.meta.model.len);
    }
    const too_long = "{\"history\":[],\"usage\":{},\"meta\":{\"model\":\"" ++ text_utils.repeat("m", 1025) ++ "\"}}";
    try std.testing.expectError(error.InvalidCheckpoint, decodeJson(alloc, too_long, .{}));
}

test "kernel checkpoint refuses meta that is not short text" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"history\":[],\"usage\":{},\"meta\":7}",
        "{\"history\":[],\"usage\":{},\"meta\":{\"model\":7}}",
        "{\"history\":[],\"usage\":{},\"meta\":{\"model\":\"" ++ text_utils.repeat("m", durable_model.max_bytes + 1) ++ "\"}}",
    };
    for (cases) |json| try std.testing.expectError(error.InvalidCheckpoint, decodeJson(alloc, json, .{}));
    // Fields it does not know are left alone.
    var decoded = try decodeJson(alloc, "{\"history\":[],\"usage\":{},\"meta\":{\"model\":\"m\",\"later\":1}}", .{});
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings("m", decoded.meta.model);
    try std.testing.expectEqualStrings("", decoded.meta.libfx_version);
}

test "kernel checkpoint reports invalid presentation authority" {
    const alloc = std.testing.allocator;
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("edit-1"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = "src/a.zig",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = "before",
            .after_content = "after",
            .content_handle = "diff-0123456789abcdef-0123456789abcdef.json",
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_results = &results }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("edit") },
        .assistant = @constCast("edited"),
        .execution = .{ .tool_steps = &steps },
    } }};
    try std.testing.expectError(error.InvalidCheckpoint, encode(alloc, &history, .{}, .{}));
}

test "kernel checkpoint round trips inline prompt images" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nkernel-checkpoint";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(png, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]types.ImageAttachment{.{
        .id = 5,
        .path = @constCast("inline://image-5"),
        .media_type = @constCast("image/png"),
        .snapshot_sha256 = @constCast(&digest_hex),
        .inline_data = @constCast(png),
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("look [Image #5]"), .images = &images },
        .assistant = @constCast("a red square"),
    } }};
    const bytes = try encode(alloc, &history, .{}, .{});
    defer alloc.free(bytes);

    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    const restored = decoded.history[0].assistant.user.images[0];
    try std.testing.expectEqual(@as(usize, 5), restored.id);
    try std.testing.expectEqual(@as(?[]const u8, null), restored.snapshot_path);
    try std.testing.expectEqualStrings(png, restored.inline_data.?);
    try std.testing.expectEqualStrings(&digest_hex, restored.snapshot_sha256.?);
}

test "kernel checkpoint bound applies to history carrying inline images" {
    const alloc = std.testing.allocator;
    const oversized = try alloc.alloc(u8, max_checkpoint_bytes);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    @memcpy(oversized[0..8], "\x89PNG\r\n\x1a\n");
    var images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("inline://image-1"),
        .media_type = @constCast("image/png"),
        .inline_data = oversized,
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("[Image #1]"), .images = &images },
        .assistant = @constCast("done"),
    } }};
    try std.testing.expectError(error.CheckpointTooLarge, encode(alloc, &history, .{}, .{}));
}

test "kernel checkpoint rejects corruption and unsupported versions" {
    const alloc = std.testing.allocator;
    const bytes = try encode(alloc, &.{}, .{}, .{});
    defer alloc.free(bytes);

    const corrupt = try alloc.dupe(u8, bytes);
    defer alloc.free(corrupt);
    corrupt[corrupt.len - 1] ^= 1;
    try std.testing.expectError(error.CorruptCheckpoint, decode(alloc, corrupt));

    const unsupported = try alloc.dupe(u8, bytes);
    defer alloc.free(unsupported);
    std.mem.writeInt(u16, unsupported[4..6], provenance_version + 1, .little);
    try std.testing.expectError(
        error.UnsupportedCheckpointVersion,
        decode(alloc, unsupported),
    );
}

test "kernel checkpoint with a steering handoff is a version an fx that reads up to version 4 reports as newer" {
    const alloc = std.testing.allocator;
    const plain: types.HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("stop") } } };
    const handoff: types.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("start") },
        .assistant = @constCast("partial"),
        .steering_handoff = true,
    } };
    const before = try encode(alloc, &.{plain}, .{}, .{});
    defer alloc.free(before);
    try std.testing.expectEqual(version, std.mem.readInt(u16, before[4..6], .little));

    const bytes = try encode(alloc, &.{ plain, handoff }, .{}, .{});
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.readInt(u16, bytes[4..6], .little) > notes_version);
    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expect(!decoded.history[0].interrupted.steering_handoff);
    try std.testing.expect(decoded.history[1].interrupted.steering_handoff);
    try std.testing.expectEqualStrings("partial", decoded.history[1].interrupted.assistant.?);
}

fn resealForTest(bytes: []u8) void {
    std.mem.writeInt(u32, bytes[8..12], @intCast(bytes.len - header_bytes), .little);
    Sha256.hash(bytes[header_bytes..], bytes[12..header_bytes], .{});
}

const TestImageHistory = struct {
    digest_hex: [Sha256.digest_length * 2]u8,
    images: [1]types.ImageAttachment,
    history: [1]types.HistoryTurn,

    fn init(self: *TestImageHistory, png: []const u8) void {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(png, &digest, .{});
        self.digest_hex = std.fmt.bytesToHex(digest, .lower);
        self.images = .{.{
            .id = 2,
            .path = @constCast("inline://image-2"),
            .media_type = @constCast("image/png"),
            .snapshot_sha256 = &self.digest_hex,
            .inline_data = @constCast(png),
        }};
        self.history = .{.{ .assistant = .{
            .user = .{ .text = @constCast("[Image #2]"), .images = &self.images },
            .assistant = @constCast("ok"),
        } }};
    }
};

test "kernel checkpoint stores inline image bytes raw beside the JSON" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nraw-checkpoint-bytes";
    var fixture: TestImageHistory = undefined;
    fixture.init(png);
    const bytes = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(bytes);

    try std.testing.expectEqual(version, std.mem.readInt(u16, bytes[4..6], .little));
    // The only blob is the image itself, unencoded, at the end of the payload.
    try std.testing.expect(std.mem.endsWith(u8, bytes, png));
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_blob\":0") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_data\"") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"encoding\":\"base64\"") == null);

    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings(png, decoded.history[0].assistant.user.images[0].inline_data.?);
}

test "kernel checkpoint decodes version 1 checkpoints with base64 images" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nlegacy-checkpoint";
    var fixture: TestImageHistory = undefined;
    fixture.init(png);
    var payload: std.Io.Writer.Allocating = .init(alloc);
    defer payload.deinit();
    try payload.writer.writeAll("{\"history\":[");
    try session_codec.writeHistoryTurn(&payload.writer, fixture.history[0]);
    try payload.writer.writeAll("],\"usage\":");
    try text_utils.writeJsonCompact(types.Usage{}, &payload.writer);
    try payload.writer.writeByte('}');

    const legacy = try alloc.alloc(u8, header_bytes + payload.written().len);
    defer alloc.free(legacy);
    @memcpy(legacy[0..magic.len], magic);
    std.mem.writeInt(u16, legacy[4..6], json_only_version, .little);
    std.mem.writeInt(u16, legacy[6..8], 0, .little);
    @memcpy(legacy[header_bytes..], payload.written());
    resealForTest(legacy);
    try std.testing.expect(std.mem.find(u8, legacy, "\"encoding\":\"base64\"") != null);

    var decoded = try decode(alloc, legacy);
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings(png, decoded.history[0].assistant.user.images[0].inline_data.?);
}

test "kernel checkpoint rejects malformed blob sections" {
    const alloc = std.testing.allocator;
    var fixture: TestImageHistory = undefined;
    fixture.init("\x89PNG\r\n\x1a\nblob-section");
    const bytes = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(bytes);

    const dangling = try alloc.dupe(u8, bytes);
    defer alloc.free(dangling);
    const reference = "\"inline_blob\":";
    const at = std.mem.find(u8, dangling, reference).? + reference.len;
    dangling[at] = '7';
    resealForTest(dangling);
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, dangling));

    const truncated = try alloc.dupe(u8, bytes[0 .. bytes.len - 1]);
    defer alloc.free(truncated);
    resealForTest(truncated);
    try std.testing.expectError(error.CorruptCheckpoint, decode(alloc, truncated));

    const trailing = try alloc.alloc(u8, bytes.len + 1);
    defer alloc.free(trailing);
    @memcpy(trailing[0..bytes.len], bytes);
    trailing[bytes.len] = 0;
    resealForTest(trailing);
    try std.testing.expectError(error.CorruptCheckpoint, decode(alloc, trailing));
}

test "kernel checkpoint requires each image blob once, in order" {
    const alloc = std.testing.allocator;
    var first: TestImageHistory = undefined;
    first.init("\x89PNG\r\n\x1a\nfirst-blob");
    var second: TestImageHistory = undefined;
    second.init("\x89PNG\r\n\x1a\nsecond-blob");
    const history = [_]types.HistoryTurn{ first.history[0], second.history[0] };
    const bytes = try encode(alloc, &history, .{}, .{});
    defer alloc.free(bytes);
    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nsecond-blob", decoded.history[1].assistant.user.images[0].inline_data.?);

    const reference = "\"inline_blob\":";
    const first_digit = std.mem.find(u8, bytes, reference ++ "0").? + reference.len;
    const second_digit = std.mem.find(u8, bytes, reference ++ "1").? + reference.len;

    const swapped = try alloc.dupe(u8, bytes);
    defer alloc.free(swapped);
    swapped[first_digit] = '1';
    swapped[second_digit] = '0';
    resealForTest(swapped);
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, swapped));

    const duplicated = try alloc.dupe(u8, bytes);
    defer alloc.free(duplicated);
    duplicated[second_digit] = '0';
    resealForTest(duplicated);
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, duplicated));

    const extra_blob = "\x89PNG\r\n\x1a\nunreferenced";
    const unreferenced = try alloc.alloc(u8, bytes.len + length_bytes + extra_blob.len);
    defer alloc.free(unreferenced);
    @memcpy(unreferenced[0..bytes.len], bytes);
    var offset = bytes.len;
    writeSection(unreferenced, &offset, extra_blob);
    const json_len = std.mem.readInt(u32, bytes[header_bytes..][0..length_bytes], .little);
    const count_at = header_bytes + length_bytes + json_len;
    std.mem.writeInt(u32, unreferenced[count_at..][0..length_bytes], 3, .little);
    resealForTest(unreferenced);
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, unreferenced));
}

test "kernel checkpoint names stored images and keeps the bytes of the rest" {
    const alloc = std.testing.allocator;
    const stored_png = "\x89PNG\r\n\x1a\nstored-in-host";
    const kept_png = "\x89PNG\r\n\x1a\nnever-stored";
    var stored_image: TestImageHistory = undefined;
    stored_image.init(stored_png);
    var kept_image: TestImageHistory = undefined;
    kept_image.init(kept_png);
    const history = [_]types.HistoryTurn{ stored_image.history[0], kept_image.history[0] };
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, stored_image.digest_hex);

    const bytes = try encodeNamingImages(alloc, &history, .{}, .{}, &stored);
    defer alloc.free(bytes);
    try std.testing.expectEqual(naming_version, std.mem.readInt(u16, bytes[4..6], .little));
    // The stored image is named, not held; the other keeps its raw blob.
    try std.testing.expect(std.mem.find(u8, bytes, stored_png) == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_ref\":\"" ++ stored_image.digest_hex ++ "\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, bytes, kept_png));

    // Without the host's images it cannot be read.
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, bytes));

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, stored_image.digest_hex, try alloc.dupe(u8, stored_png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var decoded = try decodeWithImages(alloc, bytes, &resolver);
    defer decoded.deinit(alloc);
    try std.testing.expectEqualStrings(stored_png, decoded.history[0].assistant.user.images[0].inline_data.?);
    try std.testing.expectEqualStrings(kept_png, decoded.history[1].assistant.user.images[0].inline_data.?);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
    try std.testing.expect(resolver.resolved.contains(stored_image.digest_hex));
}

test "kernel checkpoint names a stored image with its size" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nsized-in-host";
    var fixture: TestImageHistory = undefined;
    fixture.init(png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, fixture.digest_hex);
    const bytes = try encodeNamingImages(alloc, &fixture.history, .{}, .{}, &stored);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, std.fmt.comptimePrint("\"inline_size\":{d}", .{png.len})) != null);

    // A staged image whose size is not the one recorded is refused.
    const sized = "\"inline_size\":";
    const resized = try alloc.dupe(u8, bytes);
    defer alloc.free(resized);
    const at = std.mem.find(u8, resized, sized).? + sized.len;
    resized[at] += 1;
    resealForTest(resized);
    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, fixture.digest_hex, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    try std.testing.expectError(error.InvalidCheckpoint, decodeWithImages(alloc, resized, &resolver));
}

test "kernel checkpoint keeps a dropped image's name alone, at the naming version" {
    const alloc = std.testing.allocator;
    var fixture: TestImageHistory = undefined;
    fixture.init("\x89PNG\r\n\x1a\ndropped-from-the-session");
    fixture.images[0].inline_data = null;
    try std.testing.expect(fixture.images[0].droppedFromSession());

    // Even where no image is named, a dropped one needs the naming version.
    const bytes = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(bytes);
    try std.testing.expectEqual(naming_version, std.mem.readInt(u16, bytes[4..6], .little));
    try std.testing.expect(std.mem.find(u8, bytes, "\"dropped\":true") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_ref\"") == null);

    var decoded = try decode(alloc, bytes);
    defer decoded.deinit(alloc);
    const image = decoded.history[0].assistant.user.images[0];
    try std.testing.expect(image.droppedFromSession());
    try std.testing.expectEqualStrings(&fixture.digest_hex, image.snapshot_sha256.?);
}

/// A history of one turn whose one tool call returned one image, held as
/// base64 and named as the host stored it.
const TestToolImageHistory = struct {
    digest_hex: [Sha256.digest_length * 2]u8,
    encoded: [64]u8,
    images: [1]types.ToolImage,
    calls: [1]types.ToolCall,
    results: [1]types.PersistedToolResult,
    steps: [1]types.ToolExecutionStep,
    history: [1]types.HistoryTurn,

    fn init(self: *TestToolImageHistory, png: []const u8) void {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(png, &digest, .{});
        self.digest_hex = std.fmt.bytesToHex(digest, .lower);
        const data = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&self.encoded, png);
        self.images = .{.{ .data = @constCast(data), .mime_type = @constCast("image/png"), .name = self.digest_hex }};
        self.calls = .{.{ .id = "call-1", .name = "screenshot", .arguments_json = "{}" }};
        self.results = .{.{
            .tool_images = &self.images,
            .tool_call_id = @constCast("call-1"),
            .tool_name = @constCast("screenshot"),
            .status = .success,
            .output = @constCast("took it"),
            .output_bytes = 7,
            .stored_output_bytes = 7,
        }};
        self.steps = .{.{ .tool_calls = &self.calls, .tool_results = &self.results }};
        self.history = .{.{ .assistant = .{
            .user = .{ .text = @constCast("look") },
            .assistant = @constCast("seen"),
            .execution = .{ .tool_steps = &self.steps },
        } }};
    }
};

test "kernel checkpoint names a stored tool image and reads it back from the host's copy" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ntool-image-in-host";
    var fixture: TestToolImageHistory = undefined;
    fixture.init(png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);

    const bytes = try encodeNamingImages(alloc, &fixture.history, .{}, .{}, &stored);
    defer alloc.free(bytes);
    try std.testing.expectEqual(provenance_version, std.mem.readInt(u16, bytes[4..6], .little));
    // Named and sized, never held.
    try std.testing.expect(std.mem.find(u8, bytes, fixture.images[0].data) == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_ref\":\"" ++ fixture.digest_hex ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, std.fmt.comptimePrint("\"inline_size\":{d}", .{png.len})) != null);

    // Without the host's images it cannot be read.
    try std.testing.expectError(error.InvalidCheckpoint, decode(alloc, bytes));

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, fixture.digest_hex, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var decoded = try decodeWithImages(alloc, bytes, &resolver);
    defer decoded.deinit(alloc);
    const image = decoded.history[0].assistant.execution.tool_steps[0].tool_results[0].tool_images[0];
    try std.testing.expectEqualStrings(fixture.images[0].data, image.data);
    try std.testing.expectEqualStrings(&fixture.digest_hex, &image.name.?);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
}

test "kernel checkpoint without a store keeps a tool image's bytes, and a dropped one's name alone" {
    const alloc = std.testing.allocator;
    var fixture: TestToolImageHistory = undefined;
    fixture.init("\x89PNG\r\n\x1a\ntool-image-kept");
    const bytes = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(bytes);
    try std.testing.expectEqual(provenance_version, std.mem.readInt(u16, bytes[4..6], .little));
    try std.testing.expect(std.mem.find(u8, bytes, fixture.images[0].data) != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"inline_ref\"") == null);

    fixture.images[0].data = fixture.images[0].data[0..0];
    try std.testing.expect(fixture.images[0].droppedFromSession());
    const dropped = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(dropped);
    try std.testing.expectEqual(provenance_version, std.mem.readInt(u16, dropped[4..6], .little));
    try std.testing.expect(std.mem.find(u8, dropped, "\"dropped\":true") != null);
    try std.testing.expect(std.mem.find(u8, dropped, "\"inline_size\"") == null);
    var decoded = try decode(alloc, dropped);
    defer decoded.deinit(alloc);
    const image = decoded.history[0].assistant.execution.tool_steps[0].tool_results[0].tool_images[0];
    try std.testing.expect(image.droppedFromSession());
    try std.testing.expectEqualStrings(&fixture.digest_hex, &image.name.?);
}

test "kernel checkpoint naming no stored image stays version 2, byte for byte" {
    const alloc = std.testing.allocator;
    var fixture: TestImageHistory = undefined;
    fixture.init("\x89PNG\r\n\x1a\nnot-in-the-store");
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, session_codec.imageNameOf("some other image"));

    const plain = try encode(alloc, &fixture.history, .{}, .{});
    defer alloc.free(plain);
    const named = try encodeNamingImages(alloc, &fixture.history, .{}, .{}, &stored);
    defer alloc.free(named);
    try std.testing.expectEqualSlices(u8, plain, named);
}

test "kernel checkpoint records a named image the host did not stage" {
    const alloc = std.testing.allocator;
    var fixture: TestImageHistory = undefined;
    fixture.init("\x89PNG\r\n\x1a\nlost-from-the-store");
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, fixture.digest_hex);
    const bytes = try encodeNamingImages(alloc, &fixture.history, .{}, .{}, &stored);
    defer alloc.free(bytes);

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var decoded = try decodeWithImages(alloc, bytes, &resolver);
    defer decoded.deinit(alloc);
    try std.testing.expect(resolver.missing.contains(fixture.digest_hex));
    try std.testing.expect(decoded.history[0].assistant.user.images[0].inline_data == null);
}

test "kernel checkpoint rejects a name that is not the image's digest" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nnamed-wrongly";
    var fixture: TestImageHistory = undefined;
    fixture.init(png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, fixture.digest_hex);
    const bytes = try encodeNamingImages(alloc, &fixture.history, .{}, .{}, &stored);
    defer alloc.free(bytes);

    // Point the reference at another staged image.
    const other = "\x89PNG\r\n\x1a\nsomething-else";
    const other_name = session_codec.imageNameOf(other);
    const renamed = try alloc.dupe(u8, bytes);
    defer alloc.free(renamed);
    const reference = "\"inline_ref\":\"";
    const at = std.mem.find(u8, renamed, reference).? + reference.len;
    @memcpy(renamed[at..][0..other_name.len], &other_name);
    resealForTest(renamed);

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, other_name, try alloc.dupe(u8, other));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    try std.testing.expectError(error.InvalidCheckpoint, decodeWithImages(alloc, renamed, &resolver));
}
