const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const image_data = @import("../images/image_data.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_child_store = @import("session_child_store.zig");
const session_codec = @import("session_codec.zig");
const compactor = @import("../compactor/compactor.zig");
const json_decode = @import("../shared/json_decode.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");

const Allocator = std.mem.Allocator;

pub const summary_preview_bytes: usize = 4 * 1024;
pub const read_default_bytes: usize = 8 * 1024;
pub const read_max_bytes: usize = tool_result_limits.default_max_tool_result_bytes;
pub const full_read_chunk_bytes: usize = 64 * 1024;
pub const stored_text_max_bytes: usize = 8 * 1024 * 1024;
const max_query_matches: usize = 50;
const query_header_prefix_head = "<tool_result_query handle=\"";
const query_header_prefix_tail = "\">\nquery: ";
const query_closing_tag = "</tool_result_query>";
const query_count_notice = std.fmt.comptimePrint(
    "... (stopped at {d} matches; more matches omitted - narrow query or use start_byte/byte_count)\n",
    .{max_query_matches},
);
const query_byte_notice_prefix = "... (stopped at ";
const query_byte_notice_mid = "-byte limit after ";
const query_byte_notice_suffix = " matches; more output omitted - narrow query or use start_byte/byte_count)\n";
const query_byte_notice_fmt = query_byte_notice_prefix ++ "{d}" ++ query_byte_notice_mid ++ "{d}" ++ query_byte_notice_suffix;
const range_prefix_head = "<tool_result handle=\"";
const range_prefix_start = "\" start_byte=\"";
const range_prefix_end = "\" end_byte=\"";
const range_prefix_total = "\" total_bytes=\"";
const range_prefix_tail = "\">\n";
const range_footer = "\n</tool_result>";

pub const PreparedResult = struct {
    model_output: []const u8,
    memory: types.ToolResultMemory,
};

const StorageTarget = union(enum) {
    legacy_dir: []const u8,
    managed: *session_child_store.SessionChildCapability,
};

/// Read-only, validated access to persisted tool-result text. The
/// caller chooses bounded raw pages and owns each returned allocation.
pub const ResultReader = struct {
    source: Source,
    size: usize,

    const Source = union(enum) {
        file: session_child_store.ManagedFile,
        /// A v2 session's body, read whole from its blob (D44); owned.
        bytes: struct { alloc: Allocator, data: []u8 },
    };

    pub fn deinit(self: *ResultReader) void {
        switch (self.source) {
            .file => |*file| file.deinit(),
            .bytes => |body| body.alloc.free(body.data),
        }
        self.* = undefined;
    }

    pub fn readPage(
        self: *ResultReader,
        alloc: Allocator,
        offset: usize,
        max_bytes: usize,
    ) ![]u8 {
        if (offset >= self.size or max_bytes == 0) return alloc.dupe(u8, "");
        const len = @min(max_bytes, self.size - offset);
        return switch (self.source) {
            .file => |*file| file.readRange(alloc, offset, len),
            .bytes => |body| alloc.dupe(u8, body.data[offset..][0..len]),
        };
    }
};

pub fn prepare(
    alloc: Allocator,
    result_dir: []const u8,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    return prepareAt(alloc, .{ .legacy_dir = result_dir }, tool_call_id, tool_name, output_bytes, durable_output, inline_cap);
}

pub fn prepareManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    return prepareAt(alloc, .{ .managed = capability }, tool_call_id, tool_name, output_bytes, durable_output, inline_cap);
}

/// Stores the full copy behind a handle in every case. Results at or under
/// `inline_cap` stay inline whole; results over `inline_cap` give the model a
/// head+tail preview fitting within `inline_cap` alongside the handle, while
/// keeping `memory.preview` within `summary_preview_bytes` (4 KiB) for v0.0.19.
fn prepareAt(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    if (durable_output.len > inline_cap) {
        return prepareStoredResult(alloc, target, tool_call_id, tool_name, output_bytes, durable_output, inline_cap);
    }
    return prepareExternallyBackedInlineResult(alloc, target, tool_call_id, tool_name, output_bytes, durable_output);
}

fn prepareExternallyBackedInlineResult(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
) !PreparedResult {
    const handle = try targetHandle(alloc, target, tool_call_id, tool_name, durable_output);
    errdefer alloc.free(handle);
    const model_output = try alloc.dupe(u8, durable_output);
    errdefer alloc.free(model_output);
    const preview = try previewText(alloc, durable_output, summary_preview_bytes);
    errdefer alloc.free(preview);
    switch (target) {
        .legacy_dir => |dir| try storeLargeResultAtHandle(
            alloc,
            dir,
            handle,
            durable_output,
        ),
        .managed => |capability| try storeLargeResultAtHandleManaged(
            alloc,
            capability,
            handle,
            durable_output,
        ),
    }
    return .{
        .model_output = model_output,
        .memory = .{
            .output_handle = handle,
            .preview = preview,
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = false,
        },
    };
}

fn prepareStoredResult(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    const handle = try targetHandle(alloc, target, tool_call_id, tool_name, durable_output);
    errdefer alloc.free(handle);
    const preview_budget = storedPreviewBudget(handle, durable_output.len, inline_cap);
    const model_preview = try previewHeadTailText(alloc, durable_output, preview_budget);
    defer alloc.free(model_preview);
    const saved_preview = if (model_preview.len <= summary_preview_bytes)
        try alloc.dupe(u8, model_preview)
    else
        try previewHeadTailText(alloc, durable_output, summary_preview_bytes);
    errdefer alloc.free(saved_preview);
    const model_output = try formatStoredResultOutput(
        alloc,
        handle,
        model_preview,
        durable_output.len,
    );
    errdefer alloc.free(model_output);
    switch (target) {
        .legacy_dir => |dir| try storeLargeResultAtHandle(
            alloc,
            dir,
            handle,
            durable_output,
        ),
        .managed => |capability| try storeLargeResultAtHandleManaged(
            alloc,
            capability,
            handle,
            durable_output,
        ),
    }
    return .{
        .model_output = model_output,
        .memory = .{
            .output_handle = handle,
            .preview = saved_preview,
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = true,
            .view_cap_bytes = if (model_preview.len > summary_preview_bytes) inline_cap else null,
        },
    };
}

pub fn storeLargeResult(
    alloc: Allocator,
    result_dir: []const u8,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    const handle = try makeHandle(alloc, tool_call_id, tool_name, text);
    errdefer alloc.free(handle);
    try storeLargeResultAtHandle(alloc, result_dir, handle, text);
    return handle;
}

fn storeLargeResultAtHandle(
    alloc: Allocator,
    result_dir: []const u8,
    handle: []const u8,
    text: []const u8,
) !void {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();
    return storeLargeResultAtHandleManaged(
        alloc,
        &capability,
        handle,
        text,
    );
}

pub fn storeToolImages(alloc: Allocator, capability: *session_child_store.SessionChildCapability, call_id: []const u8, tool_name: []const u8, images: []const types.ToolImage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try session_codec.writePersistedToolImages(&out.writer, images);
    if (out.written().len > image_data.max_result_frame_bytes) return error.ResultTooLarge;
    const base = try handleFor(alloc, capability, call_id, tool_name, out.written());
    defer alloc.free(base);
    const handle = try fmt_rt.allocPrint(alloc, "image-{s}", .{base});
    errdefer alloc.free(handle);
    try storeLargeResultAtHandleManaged(alloc, capability, handle, out.written());
    return handle;
}

pub fn isImageHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "image-result-");
}

pub const saved_images_prefix = "Saved images: ";
/// Byte allowance reserved before truncating tool output that will receive a
/// request-time `Saved images:` line. Covers v2 blob handles (155 B) and legacy
/// `makeHandle` names with 48-byte tool slugs (173 B).
pub const saved_image_notice_reserve_bytes: usize = 256;

/// Allocates the request-time `Saved images:` line for `handle` in `alloc`.
pub fn formatSavedImagesNotice(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(alloc, saved_images_prefix ++ "{s}. Use read_tool_result with this handle to load them again.\n", .{handle});
}

const load_scratch_allocator: Allocator = if (@import("builtin").is_test)
    std.testing.allocator
else
    std.heap.c_allocator;

pub fn loadToolImages(alloc: Allocator, capability: *session_child_store.SessionChildCapability, handle: []const u8) ![]types.ToolImage {
    if (!isImageHandle(handle)) return error.InvalidResultHandle;
    // Keep artifact reads and JSON parsing off `alloc`, which is often a
    // request or turn arena that cannot reclaim temporary buffers early.
    const scratch = load_scratch_allocator;
    var reader = try openReaderManaged(scratch, capability, handle);
    defer reader.deinit();
    if (reader.size > image_data.max_result_frame_bytes) return error.ResultTooLarge;
    const bytes = try reader.readPage(scratch, 0, image_data.max_result_frame_bytes);
    defer scratch.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!handleMatchesContentDigest(handle, digest)) return error.ImageArtifactChanged;
    var parsed = try std.json.parseFromSlice(std.json.Value, scratch, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidImageArtifact;
    const parsed_images = try session_codec.parsePersistedToolImages(scratch, parsed.value.array.items);
    defer types.freeToolImages(scratch, parsed_images);
    if (parsed_images.len != parsed.value.array.items.len) return error.InvalidImageArtifact;
    return try types.dupeToolImages(alloc, parsed_images);
}

pub fn storeLargeResultManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    const handle = try handleFor(alloc, capability, tool_call_id, tool_name, text);
    errdefer alloc.free(handle);
    try storeLargeResultAtHandleManaged(alloc, capability, handle, text);
    return handle;
}

/// Bound on one serialized diff content pack (previous + after snapshots of
/// a committed file edit). Oversized packs stay inline and the enclosing
/// record's own size guard covers them.
const diff_content_max_bytes: usize = 2 * stored_text_max_bytes;

/// Restored previous/after contents of a committed file presentation.
/// The caller owns both slices; release with deinit.
const DiffContentPack = struct {
    previous_content: ?[]u8 = null,
    after_content: ?[]u8 = null,

    pub fn deinit(self: *DiffContentPack, alloc: Allocator) void {
        if (self.previous_content) |content| alloc.free(content);
        if (self.after_content) |content| alloc.free(content);
        self.* = undefined;
    }
};

const diff_content_handle_prefix = "diff-";
const diff_content_handle_suffix = ".json";
const diff_content_digest_hex_bytes = 16;
const diff_content_handle_bytes = diff_content_handle_prefix.len +
    diff_content_digest_hex_bytes + 1 + diff_content_digest_hex_bytes +
    diff_content_handle_suffix.len;

fn isDiffContentHandle(handle: []const u8) bool {
    if (handle.len != diff_content_handle_bytes or
        !std.mem.startsWith(u8, handle, diff_content_handle_prefix) or
        !std.mem.endsWith(u8, handle, diff_content_handle_suffix))
    {
        return false;
    }
    const call_start = diff_content_handle_prefix.len;
    const call_end = call_start + diff_content_digest_hex_bytes;
    const content_start = call_end + 1;
    const content_end = content_start + diff_content_digest_hex_bytes;
    return handle[call_end] == '-' and
        artifact_digest.isLowerHex(handle[call_start..call_end]) and
        artifact_digest.isLowerHex(handle[content_start..content_end]);
}

fn diffContentHandleMatchesCall(
    handle: []const u8,
    tool_call_id: []const u8,
) bool {
    if (!isDiffContentHandle(handle)) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tool_call_id, &digest, .{});
    const expected = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const start = diff_content_handle_prefix.len;
    return std.mem.eql(
        u8,
        handle[start .. start + diff_content_digest_hex_bytes],
        &expected,
    );
}

fn diffContentHandleMatchesContentDigest(
    handle: []const u8,
    digest: [32]u8,
) bool {
    return isDiffContentHandle(handle) and
        artifact_digest.handleMatchesContentDigest(
            handle,
            diff_content_handle_suffix,
            digest,
        );
}

/// Loads and digest-verifies a pack v1 wrote.
pub fn loadDiffContentManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    handle: []const u8,
) !DiffContentPack {
    if (!diffContentHandleMatchesCall(handle, tool_call_id)) {
        return error.InvalidResultHandle;
    }
    var reader = try openReaderManaged(alloc, capability, handle);
    defer reader.deinit();
    if (reader.size > diff_content_max_bytes) return error.ResultTooLarge;
    const bytes = try reader.readPage(alloc, 0, diff_content_max_bytes);
    defer alloc.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!diffContentHandleMatchesContentDigest(handle, digest)) {
        return error.DiffContentArtifactChanged;
    }
    // A file's whole contents, which can be any bytes: `std.json` writes
    // bytes that are not UTF-8 as an array of numbers, so this reads both.
    const Wire = struct {
        previous_content: ?[]const u8 = null,
        after_content: ?[]const u8 = null,
    };
    var parsed = json_decode.parseFromSlice(Wire, alloc, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = diff_content_max_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDiffContentArtifact,
    };
    defer parsed.deinit();
    var pack: DiffContentPack = .{};
    errdefer pack.deinit(alloc);
    if (parsed.value.previous_content) |content| {
        pack.previous_content = try alloc.dupe(u8, content);
    }
    if (parsed.value.after_content) |content| {
        pack.after_content = try alloc.dupe(u8, content);
    }
    return pack;
}

fn storeLargeResultAtHandleManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    text: []const u8,
) !void {
    if (capability.holdsBlobs()) {
        const hash = try capability.putBlob(text);
        // `handleFor` names the handle after this very blob.
        std.debug.assert(std.mem.eql(u8, artifact_digest.blobHash(handle).?, &hash));
        return;
    }
    try capability.atomicReplace(
        alloc,
        .tool_results,
        handle,
        text,
    );
}

const preview_prefix_head = "<tool_result_preview handle=\"";
const preview_prefix_mid = "\" stored_bytes=\"";
const preview_prefix_tail = "\">\n";
/// What follows the preview in `formatStoredResultOutput`'s block. The handle and the notice after it are
/// fx's own words, so the last occurrence of this is the one that ends the preview, whatever the preview holds.
const preview_end = "\n</tool_result_preview>\n<tool_result_handle>";
const preview_footer = "</tool_result_handle>\n" ++
    "Full result is stored outside session JSON. Use read_tool_result with this handle to inspect a byte range or literal query.";

/// Exact byte length of a v2 content-addressed blob handle (`result-<64hex>.txt`).
const managed_handle_bytes: usize = "result-".len + artifact_digest.blob_hex_bytes + ".txt".len;
const unsaved_preview_prefix = "<tool_result_preview stored_bytes=\"";
const unsaved_preview_footer = "\n</tool_result_preview>\n" ++
    "Full result was not saved (--no-save); no handle is available.";

fn storedResultWrapperBytesForHandleLen(handle_len: usize, stored_bytes: usize) usize {
    return preview_prefix_head.len + handle_len + preview_prefix_mid.len +
        tool_result_limits.decimalDigitCount(stored_bytes) + preview_prefix_tail.len +
        preview_end.len + handle_len + preview_footer.len;
}

fn previewBudgetForStoredHandleLen(handle_len: usize, stored_bytes: usize, inline_cap: usize) usize {
    const wrapper_bytes = storedResultWrapperBytesForHandleLen(handle_len, stored_bytes);
    return @min(inline_cap -| wrapper_bytes, stored_text_max_bytes);
}

pub fn storedPreviewBudget(handle: []const u8, stored_bytes: usize, inline_cap: usize) usize {
    return previewBudgetForStoredHandleLen(handle.len, stored_bytes, inline_cap);
}

/// Formats an unsaved (`--no-save`) result with the exact same preview budget
/// and head+tail formatter as a saved v2 session (`prepareStoredResult`),
/// omitting only the handle attribute and `<tool_result_handle>` footer.
/// Caller owns `model_output`.
pub fn prepareUnsavedPreview(
    alloc: Allocator,
    output_bytes: usize,
    durable_output: []const u8,
    inline_cap: usize,
) !PreparedResult {
    if (durable_output.len <= inline_cap) {
        return .{
            .model_output = try alloc.dupe(u8, durable_output),
            .memory = .{
                .output_bytes = output_bytes,
                .stored_output_bytes = durable_output.len,
                .truncated = false,
            },
        };
    }
    const preview_budget = previewBudgetForStoredHandleLen(managed_handle_bytes, durable_output.len, inline_cap);
    const model_preview = try previewHeadTailText(alloc, durable_output, preview_budget);
    defer alloc.free(model_preview);
    const model_output = try fmt_rt.allocPrint(
        alloc,
        unsaved_preview_prefix ++ "{d}" ++ preview_prefix_tail ++ "{s}" ++ unsaved_preview_footer,
        .{ durable_output.len, model_preview },
    );
    return .{
        .model_output = model_output,
        .memory = .{
            .output_bytes = output_bytes,
            .stored_output_bytes = durable_output.len,
            .truncated = true,
        },
    };
}

pub fn formatStoredResultOutput(alloc: Allocator, handle: []const u8, preview: []const u8, stored_bytes: usize) ![]u8 {
    return fmt_rt.allocPrint(
        alloc,
        preview_prefix_head ++ "{s}" ++ preview_prefix_mid ++ "{d}" ++ preview_prefix_tail ++
            "{s}" ++ preview_end ++ "{s}" ++ preview_footer,
        .{ handle, stored_bytes, preview, handle },
    );
}

/// The preview that `formatStoredResultOutput` put in `output`. Null when
/// `output` is not that block, such as a result kept inline in the session.
/// (`tests/e2e/mcp-stdio.test.ts` "a project that sets max_tool_result_bytes below a refused call's error
/// text still sees the cause")
pub noinline fn storedPreview(output: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, output, preview_prefix_head)) return null;
    const tag_end = std.mem.find(u8, output, preview_prefix_tail) orelse return null;
    const start = tag_end + preview_prefix_tail.len;
    const end = std.mem.findLast(u8, output, preview_end) orelse return null;
    if (end < start) return null;
    return output[start..end];
}

fn rangeWrapperBytes(handle_len: usize, start_1based: usize, end_byte: usize, total_bytes: usize) usize {
    return range_prefix_head.len + handle_len +
        range_prefix_start.len + tool_result_limits.decimalDigitCount(start_1based) +
        range_prefix_end.len + tool_result_limits.decimalDigitCount(end_byte) +
        range_prefix_total.len + tool_result_limits.decimalDigitCount(total_bytes) +
        range_prefix_tail.len + range_footer.len;
}

pub fn readByRangeWithCap(
    alloc: Allocator,
    result_dir: []const u8,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
    max_response_bytes: usize,
) ![]u8 {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    return readByRangeManagedWithCap(
        alloc,
        &capability,
        handle,
        start_byte,
        byte_count,
        max_response_bytes,
    );
}

pub fn readByRangeManagedWithCap(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    start_byte: usize,
    byte_count: usize,
    max_response_bytes: usize,
) ![]u8 {
    try validateHandle(handle);
    const text = try readStoredTextManaged(alloc, capability, handle);
    defer alloc.free(text);
    const start = if (start_byte == 0) 0 else @min(start_byte - 1, text.len);
    const response_cap = @min(max_response_bytes, read_max_bytes);
    const requested = @min(if (byte_count == 0) read_default_bytes else byte_count, read_max_bytes);
    const end = @min(text.len, start +| requested);
    const safe_start = tool_result_limits.utf8ValidForwardBoundary(text, start);
    var safe_end = @max(safe_start, tool_result_limits.utf8ValidBackwardBoundary(text, end));
    while (safe_end > safe_start) {
        const wrapper_bytes = rangeWrapperBytes(handle.len, safe_start + 1, safe_end, text.len);
        const payload_budget = response_cap -| wrapper_bytes;
        if (safe_end - safe_start <= payload_budget) break;
        const trimmed = tool_result_limits.utf8ValidBackwardBoundary(text, safe_start + payload_budget);
        safe_end = if (trimmed < safe_end) @max(safe_start, trimmed) else safe_start;
    }
    return fmt_rt.allocPrint(
        alloc,
        range_prefix_head ++ "{s}" ++ range_prefix_start ++ "{d}" ++ range_prefix_end ++ "{d}" ++
            range_prefix_total ++ "{d}" ++ range_prefix_tail ++ "{s}" ++ range_footer,
        .{ handle, safe_start + 1, safe_end, text.len, text[safe_start..safe_end] },
    );
}

/// The whole stored text of one handle, for a review that reads it by handle.
/// Fails with `ResultTooLarge` above `read_max_bytes`. The caller owns the text.
pub fn readWholeManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) ![]u8 {
    try validateHandle(handle);
    if (!capability.holdsBlobs()) {
        // A file's size is checked before it is read.
        const stat = try statManaged(capability, handle);
        if (stat.size > read_max_bytes) return error.ResultTooLarge;
    }
    const text = try readStoredTextManaged(alloc, capability, handle);
    if (text.len > read_max_bytes) {
        alloc.free(text);
        return error.ResultTooLarge;
    }
    return text;
}

/// `readWholeManaged` for a legacy tool-result folder, as `readByRangeWithCap` opens one.
pub fn readWhole(alloc: Allocator, result_dir: []const u8, handle: []const u8) ![]u8 {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    return readWholeManaged(alloc, &capability, handle);
}

pub fn readForReplayManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    expected_bytes: usize,
) ![]u8 {
    if (expected_bytes > stored_text_max_bytes) return error.ResultSizeUnsupported;
    // A blob is read once; a file's size is checked before it is read.
    if (!capability.holdsBlobs()) {
        const stat = try statManaged(capability, handle);
        if (stat.size != expected_bytes) return error.ResultSizeMismatch;
    }
    const text = try readStoredTextManaged(alloc, capability, handle);
    if (text.len != expected_bytes) {
        alloc.free(text);
        return error.ResultSizeMismatch;
    }
    return text;
}

pub fn searchByQueryWithCap(
    alloc: Allocator,
    result_dir: []const u8,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    return searchByQueryManagedWithCap(alloc, &capability, handle, query, max_response_bytes);
}

pub fn searchByQueryManagedWithCap(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
    query: []const u8,
    max_response_bytes: usize,
) ![]u8 {
    try validateHandle(handle);
    const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_query.len == 0) return error.InvalidQuery;
    const text = try readStoredTextManaged(alloc, capability, handle);
    defer alloc.free(text);

    const response_cap = @min(max_response_bytes, read_max_bytes);
    const max_byte_notice_bytes = query_byte_notice_prefix.len +
        tool_result_limits.decimalDigitCount(response_cap) +
        query_byte_notice_mid.len +
        tool_result_limits.decimalDigitCount(max_query_matches) +
        query_byte_notice_suffix.len;
    const reserved_tail_bytes = @max(query_count_notice.len, max_byte_notice_bytes) + query_closing_tag.len;
    const header_prefix_len = query_header_prefix_head.len + handle.len + query_header_prefix_tail.len;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, query_header_prefix_head ++ "{s}" ++ query_header_prefix_tail, .{handle});
    if (response_cap >= header_prefix_len + 1 + reserved_tail_bytes + 2) {
        try tool_result_limits.writeBoundedQueryJson(&out.writer, trimmed_query, response_cap - header_prefix_len - 1 - reserved_tail_bytes);
    } else {
        try text_utils.writeJsonCompact(trimmed_query, &out.writer);
    }
    try out.writer.writeAll("\n");

    const match_limit = response_cap -| reserved_tail_bytes;
    var matches: usize = 0;
    var truncated_by_count = false;
    var truncated_by_bytes = false;
    var line_number: usize = 1;
    var line_iter = std.mem.splitScalar(u8, text, '\n');
    while (line_iter.next()) |line| : (line_number += 1) {
        const match_idx = std.mem.find(u8, line, trimmed_query) orelse continue;
        if (matches >= max_query_matches) {
            truncated_by_count = true;
            break;
        }
        const framing_len = tool_result_limits.decimalDigitCount(line_number) + 2; // "|" and "\n"
        if (out.written().len +| framing_len >= match_limit) {
            truncated_by_bytes = true;
            break;
        }
        const remaining = match_limit - out.written().len - framing_len;
        const line_cap = tool_result_limits.default_max_query_line_bytes;
        const clipped = tool_result_limits.clipLineAroundMatch(line, match_idx, trimmed_query.len, @min(remaining, line_cap));
        if (clipped.end == clipped.start and line.len > 0) {
            truncated_by_bytes = true;
            break;
        }
        try fmt_rt.print(&out.writer, "{d}|{s}{s}{s}\n", .{
            line_number,
            if (clipped.clipped_head) tool_result_limits.line_clip_ellipsis else "",
            clipped.slice(line),
            if (clipped.clipped_tail) tool_result_limits.line_clip_ellipsis else "",
        });
        matches += 1;
        if (remaining < line.len and remaining < line_cap) {
            truncated_by_bytes = true;
            break;
        }
    }

    if (matches == 0 and !truncated_by_bytes) {
        try out.writer.writeAll("(no matches)\n");
    } else if (truncated_by_count) {
        try out.writer.writeAll(query_count_notice);
    } else if (truncated_by_bytes) {
        try fmt_rt.print(&out.writer, query_byte_notice_fmt, .{ response_cap, matches });
    }
    try out.writer.writeAll(query_closing_tag);
    return try out.toOwnedSlice();
}

/// A stored file's size; a v2 session's blob is only read whole.
fn statManaged(
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !session_child_store.ManagedStat {
    std.debug.assert(!capability.holdsBlobs());
    try validateHandle(handle);
    return capability.stat(.tool_results, handle) catch |err| switch (err) {
        error.FileNotFound => error.ResultHandleNotFound,
        else => err,
    };
}

/// Opens a persisted tool result for bounded read-only pages. This never
/// materializes the full sidecar in memory.
pub fn openReaderManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !ResultReader {
    try validateHandle(handle);
    if (capability.holdsBlobs()) {
        const data = try readStoredTextManaged(alloc, capability, handle);
        return .{ .source = .{ .bytes = .{ .alloc = alloc, .data = data } }, .size = data.len };
    }
    var file = capability.openFileReadOnly(alloc, .tool_results, handle) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    errdefer file.deinit();
    const stat = try file.stat();
    const size = std.math.cast(usize, stat.size) orelse {
        return error.ResultTooLarge;
    };
    return .{ .source = .{ .file = file }, .size = size };
}

pub fn previewText(alloc: Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    return try alloc.dupe(u8, text_utils.utf8PrefixByBytes(text, max_bytes));
}

pub fn previewHeadTailText(alloc: Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    return tool_result_limits.formatHeadTailOmission(alloc, text, max_bytes);
}

/// The handle `storeLargeResultManaged` gives `text`: the name holds the call
/// and a hash of the content, so the same bytes always get the same name.
pub fn makeHandle(alloc: Allocator, tool_call_id: []const u8, tool_name: []const u8, text: []const u8) ![]u8 {
    var content_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &content_digest, .{});
    const content_hex = std.fmt.bytesToHex(content_digest[0..8].*, .lower);
    var call_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tool_call_id, &call_digest, .{});
    const call_hex = std.fmt.bytesToHex(call_digest[0..8].*, .lower);
    const safe_tool = try safeHandlePart(alloc, tool_name);
    defer alloc.free(safe_tool);
    return fmt_rt.allocPrint(
        alloc,
        "result-{s}-{s}-{s}.txt",
        .{ safe_tool, &call_hex, &content_hex },
    );
}

/// The handle a v2 session gives `text`: `result-`, the name of its blob,
/// and `.txt` (D44).
pub fn blobHandle(alloc: Allocator, text: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return artifact_digest.blobHandle(alloc, "result-", digest, ".txt");
}

/// The handle a store through `capability` gives `text`: its blob's for a
/// v2 session (`blobHandle`), otherwise `makeHandle`'s.
fn handleFor(
    alloc: Allocator,
    capability: *const session_child_store.SessionChildCapability,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    if (capability.holdsBlobs()) return blobHandle(alloc, text);
    return makeHandle(alloc, tool_call_id, tool_name, text);
}

fn targetHandle(
    alloc: Allocator,
    target: StorageTarget,
    tool_call_id: []const u8,
    tool_name: []const u8,
    text: []const u8,
) ![]u8 {
    return switch (target) {
        .legacy_dir => makeHandle(alloc, tool_call_id, tool_name, text),
        .managed => |capability| handleFor(alloc, capability, tool_call_id, tool_name, text),
    };
}

fn isStoredTextHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "result-") and
        std.mem.endsWith(u8, handle, ".txt");
}

/// A compactor record's name, such as `compacted-M12.txt`, which
/// `read_tool_result` opens by its ID (D50).
fn isRecordHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "compacted-") and
        std.mem.endsWith(u8, handle, ".txt");
}

fn handleMatchesContentDigest(
    handle: []const u8,
    digest: [32]u8,
) bool {
    return artifact_digest.handleMatchesContentDigest(
        handle,
        ".txt",
        digest,
    );
}

fn safeHandlePart(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var wrote = false;
    for (text) |byte| {
        if (out.written().len >= 48) break;
        const safe = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        try out.writer.writeByte(if (safe) byte else '-');
        wrote = true;
    }
    if (!wrote) try out.writer.writeAll("call");
    return try out.toOwnedSlice();
}

fn readStoredTextManaged(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
    handle: []const u8,
) ![]u8 {
    if (capability.holdsBlobs()) {
        // Every store's blobs share the session, found by hash alone, so
        // only this store's own handles are its results, its compactor
        // records among them: a command replay's is read by its own store
        // (D44, D50).
        if (!isStoredTextHandle(handle) and !isImageHandle(handle) and !isRecordHandle(handle)) return error.ResultHandleNotFound;
        return capability.readBlob(alloc, .tool_results, handle, stored_text_max_bytes) catch |err| switch (err) {
            error.BlobNotFound => error.ResultHandleNotFound,
            error.BlobTooLarge => error.StreamTooLong,
            else => err,
        };
    }
    var file = capability.openFileReadOnly(
        alloc,
        .tool_results,
        handle,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    defer file.deinit();
    return file.readToEnd(alloc, stored_text_max_bytes);
}

/// This session's tool-results folder as fx-compactor's record store, or on
/// v2 its records kept as blobs (D50). The store borrows `capability`.
pub fn compactorStore(capability: *session_child_store.SessionChildCapability) compactor.Store {
    return .{ .context = capability, .vtable = &.{
        .write = writeCompactorFile,
        .list = listCompactorFiles,
        .read = readCompactorFile,
    } };
}

fn writeCompactorFile(context: *anyopaque, alloc: Allocator, name: []const u8, content: []const u8) compactor.Store.Error!void {
    const capability: *session_child_store.SessionChildCapability = @ptrCast(@alignCast(context));
    if (capability.holdsBlobs()) {
        session_child_store.SessionChildCapability.validateManagedName(name) catch |err| return compactorStoreError("write", name, err);
        return capability.putRecord(name, content) catch |err| compactorStoreError("write", name, err);
    }
    capability.atomicReplace(alloc, .tool_results, name, content) catch |err| return compactorStoreError("write", name, err);
}

fn listCompactorFiles(context: *anyopaque, arena: Allocator) compactor.Store.Error![]const []const u8 {
    const capability: *session_child_store.SessionChildCapability = @ptrCast(@alignCast(context));
    if (capability.holdsBlobs()) return capability.recordNames(arena) catch |err| compactorStoreError("list", "", err);
    const entries = capability.iterate(arena, .tool_results) catch |err| return compactorStoreError("list", "", err);
    return entries.names;
}

fn readCompactorFile(context: *anyopaque, arena: Allocator, name: []const u8, max_bytes: usize) compactor.Store.Error![]const u8 {
    const capability: *session_child_store.SessionChildCapability = @ptrCast(@alignCast(context));
    if (capability.holdsBlobs()) return readRecordBlob(capability, arena, name, max_bytes);
    var file = capability.openFileReadOnly(arena, .tool_results, name) catch |err| return compactorStoreError("open", name, err);
    defer file.deinit();
    const size = (file.stat() catch |err| return compactorStoreError("stat", name, err)).size;
    return file.readRange(arena, 0, @intCast(@min(size, max_bytes))) catch |err| compactorStoreError("read", name, err);
}

/// Up to `max_bytes` from the start of a v2 record's read-only blob file,
/// which may be far larger than what the compactor searches (D50).
fn readRecordBlob(capability: *session_child_store.SessionChildCapability, arena: Allocator, name: []const u8, max_bytes: usize) compactor.Store.Error![]const u8 {
    session_child_store.SessionChildCapability.validateManagedName(name) catch |err| return compactorStoreError("read", name, err);
    const io = io_mod.getIo();
    var file = capability.openBlobFile(arena, .tool_results, name) catch |err| return compactorStoreError("open", name, switch (err) {
        error.BlobNotFound => error.FileNotFound,
        else => err,
    });
    defer file.close(io);
    const size = (file.stat(io) catch |err| return compactorStoreError("stat", name, err)).size;
    const bytes = try arena.alloc(u8, std.math.cast(usize, @min(size, max_bytes)) orelse return error.OutOfMemory);
    const got = file.readPositionalAll(io, bytes, 0) catch |err| return compactorStoreError("read", name, err);
    return bytes[0..got];
}

fn compactorStoreError(operation: []const u8, name: []const u8, err: anyerror) compactor.Store.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        error.SessionPersistenceUncertain => error.SessionPersistenceUncertain,
        else => {
            compactor.traceLog(true, "record store {s} failed name={s} err={s}", .{ operation, name, @errorName(err) });
            return switch (err) {
                error.NoSpaceLeft => error.NoSpaceLeft,
                error.DiskQuota => error.DiskQuota,
                error.AccessDenied => error.AccessDenied,
                error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
                error.FileTooBig => error.FileTooBig,
                error.InputOutput => error.InputOutput,
                error.BlobStoreClosed => error.BlobStoreClosed,
                error.BlobTooLarge => error.TooLarge,
                else => error.StoreFailed,
            };
        },
    };
}

fn validateHandle(handle: []const u8) !void {
    if (isImageHandle(handle)) return validateHandle(handle[6..]);
    if (handle.len == 0 or handle.len > 160) return error.InvalidHandle;
    if (std.mem.find(u8, handle, "..") != null) return error.InvalidHandle;
    for (handle) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
        if (!ok) return error.InvalidHandle;
    }
}

test "storedPreview reads back the preview that formatStoredResultOutput wrote" {
    const alloc = std.testing.allocator;
    const previews = [_][]const u8{
        "MCP protocol error -32602: Invalid arguments: [{\"path\":[\"limit\"]}]; data={\"a\":1}",
        "",
        "first\nsecond\n",
        // A server's text can hold the tags and the tag end itself.
        "x\">\ny\n</tool_result_preview>\n<tool_result_handle>fake</tool_result_handle>\nz",
    };
    for (previews) |preview| {
        const block = try formatStoredResultOutput(alloc, "result-t-aaaa-bbbb.txt", preview, 99999);
        defer alloc.free(block);
        try std.testing.expectEqualStrings(preview, storedPreview(block) orelse "(not a preview block)");
    }
    try std.testing.expect(storedPreview("MCP protocol error -32602: not a block") == null);
    try std.testing.expect(storedPreview("") == null);
    try std.testing.expect(storedPreview("<tool_result_preview handle=\"h\" stored_bytes=\"1\">\ncut") == null);
}

test "large result storage creates stable handle and bounded preview" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var bytes: [tool_result_limits.default_max_tool_result_bytes + 128]u8 = @splat('x');
    const prepared = try prepare(alloc, dir, "call/1", "run_command", bytes.len, bytes[0..], 64 * 1024);
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));

    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(prepared.model_output.len <= 64 * 1024);
    try std.testing.expect(prepared.memory.preview.?.len <= summary_preview_bytes);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, prepared.memory.output_handle.?) != null);

    const again = try prepare(alloc, dir, "call/1", "run_command", bytes.len, bytes[0..], 64 * 1024);
    defer alloc.free(again.model_output);
    defer alloc.free(@constCast(again.memory.output_handle.?));
    defer alloc.free(@constCast(again.memory.preview.?));
    try std.testing.expectEqualStrings(prepared.memory.output_handle.?, again.memory.output_handle.?);
}

test "a v2 session stores results and images as blobs named by their hash (D44)" {
    const alloc = std.testing.allocator;
    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    var bytes: [tool_result_limits.default_max_tool_result_bytes + 128]u8 = @splat('x');
    bytes[3] = '\n';
    const prepared = try prepareManaged(alloc, &capability, "call/1", "run_command", bytes.len, bytes[0..], 64 * 1024);
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));
    const handle = prepared.memory.output_handle.?;
    const expected = try blobHandle(alloc, &bytes);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, handle);
    try std.testing.expect(isStoredTextHandle(handle));
    try std.testing.expect(std.mem.find(u8, prepared.model_output, handle) != null);
    try std.testing.expectEqual(@as(usize, 1), memory.count());

    // The same bytes from another call are the same blob.
    const again = try storeLargeResultManaged(alloc, &capability, "call/2", "read_file", &bytes);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(handle, again);
    try std.testing.expectEqual(@as(usize, 1), memory.count());

    const page = try readByRangeManagedWithCap(alloc, &capability, handle, 2, 4, read_max_bytes);
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "start_byte=\"2\" end_byte=\"5\"") != null);
    const query = try searchByQueryManagedWithCap(alloc, &capability, handle, "xxx", read_max_bytes);
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "2|xxx") != null);
    const replay = try readForReplayManaged(alloc, &capability, handle, bytes.len);
    defer alloc.free(replay);
    try std.testing.expectEqualSlices(u8, &bytes, replay);
    try std.testing.expectError(error.ResultSizeMismatch, readForReplayManaged(alloc, &capability, handle, bytes.len - 1));
    var reader = try openReaderManaged(alloc, &capability, handle);
    defer reader.deinit();
    try std.testing.expectEqual(bytes.len, reader.size);
    const tail = try reader.readPage(alloc, bytes.len - 2, 10);
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("xx", tail);

    // Every store's blobs share the session: the same blob under a command
    // replay's handle is not a result, so the caller asks that store.
    const foreign = try std.mem.concat(alloc, u8, &.{ "fx-command-replay-", artifact_digest.blobHash(handle).?, ".bin" });
    defer alloc.free(foreign);
    try std.testing.expectError(error.ResultHandleNotFound, readByRangeManagedWithCap(alloc, &capability, foreign, 1, 4, read_max_bytes));
    try std.testing.expectError(error.ResultHandleNotFound, searchByQueryManagedWithCap(alloc, &capability, foreign, "xxx", read_max_bytes));

    // An unknown hash is not found.
    const missing = try blobHandle(alloc, "never stored");
    defer alloc.free(missing);
    try std.testing.expectError(error.ResultHandleNotFound, readByRangeManagedWithCap(alloc, &capability, missing, 1, 1, read_max_bytes));

    // Image packs are blobs too, and their handle still routes as an image.
    const png = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0 };
    const encoded = try alloc.alloc(u8, std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(png.len));
    defer alloc.free(encoded);
    _ = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(encoded, &png);
    const images = [_]types.ToolImage{.{ .mime_type = @constCast("image/png"), .data = encoded }};
    const image_handle = try storeToolImages(alloc, &capability, "call/3", "screenshot", &images);
    defer alloc.free(image_handle);
    try std.testing.expect(isImageHandle(image_handle));
    try std.testing.expect(artifact_digest.blobHash(image_handle) != null);
    const loaded = try loadToolImages(alloc, &capability, image_handle);
    defer types.freeToolImages(alloc, loaded);
    try std.testing.expectEqualStrings(encoded, loaded[0].data);

    // A read-only copy reads, but cannot store.
    var read_only = try capability.cloneReadOnly(alloc);
    defer read_only.deinit();
    const through_copy = try readByRangeManagedWithCap(alloc, &read_only, handle, 1, 3, read_max_bytes);
    alloc.free(through_copy);
    try std.testing.expectError(error.SessionChildReadOnly, storeLargeResultManaged(alloc, &read_only, "call/4", "x", "new body"));
}

test "the tool-results folder serves as the compactor's record store" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    const store = compactorStore(&capability);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try store.write(alloc, "compacted-T1.txt", "T1 shell: ls\nResult:\nfirst\n");
    try store.write(alloc, "compacted-T1.txt", "T1 shell: ls\nResult:\nreplaced\n");
    const names = try store.list(arena);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("compacted-T1.txt", names[0]);
    try std.testing.expectEqualStrings("T1 shell: ls\nResult:\nreplaced\n", try store.read(arena, "compacted-T1.txt", 1024));
    try std.testing.expectEqualStrings("T1 shell", try store.read(arena, "compacted-T1.txt", 8));
    try std.testing.expectError(error.FileNotFound, store.read(arena, "compacted-T2.txt", 1024));
    try std.testing.expectError(error.StoreFailed, store.write(alloc, "../escape.txt", "no"));
}

test "a v2 session's compactor records are blobs, replaced and listed by name (D50)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(blob_dir);
    var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();
    const store = compactorStore(&capability);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try store.write(alloc, "compacted-T1.txt", "T1 shell: ls\nResult:\nfirst\n");
    try store.write(alloc, "compacted-T1.txt", "T1 shell: ls\nResult:\nreplaced\n");
    const names = try store.list(arena);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("compacted-T1.txt", names[0]);
    try std.testing.expectEqualStrings("T1 shell: ls\nResult:\nreplaced\n", try store.read(arena, "compacted-T1.txt", 1024));
    try std.testing.expectEqualStrings("T1 shell", try store.read(arena, "compacted-T1.txt", 8));
    try std.testing.expectError(error.FileNotFound, store.read(arena, "compacted-T2.txt", 1024));
    try std.testing.expectError(error.StoreFailed, store.write(alloc, "../escape.txt", "no"));

    // read_tool_result opens a record by its ID through the ordinary reader.
    const page = try readByRangeManagedWithCap(alloc, &capability, "compacted-T1.txt", 1, 64, read_max_bytes);
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "replaced") != null);

    // A read-only copy reads records but cannot keep one.
    var read_only = try capability.cloneReadOnly(alloc);
    defer read_only.deinit();
    try std.testing.expectEqualStrings("T1 shell", try compactorStore(&read_only).read(arena, "compacted-T1.txt", 8));
    try std.testing.expectError(error.StoreFailed, compactorStore(&read_only).write(alloc, "compacted-T2.txt", "x"));
}

test "compactorStore preserves concrete write error causes" {
    const Blobs = session_child_store.Blobs;
    const BlobError = session_child_store.BlobError;
    const RecordError = session_child_store.RecordError;
    const FakeBlobs = struct {
        fail: RecordError = error.BlobStoreFailed,
        refs: usize = 0,

        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn put(_: *anyopaque, _: []const u8) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn putFile(_: *anyopaque, _: std.Io.File, _: u64) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn putRecord(ctx: *anyopaque, _: []const u8, _: []const u8) RecordError!void {
            return from(ctx).fail;
        }
        fn recordNames(_: *anyopaque, _: Allocator) BlobError![]const []const u8 {
            return error.BlobStoreFailed;
        }
        fn resolve(_: *anyopaque, _: session_child_store.ManagedChildKind, _: []const u8) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn get(_: *anyopaque, _: Allocator, _: []const u8, _: usize) BlobError![]u8 {
            return error.BlobStoreFailed;
        }
        fn path(_: *anyopaque, _: Allocator, _: []const u8) BlobError![]u8 {
            return error.BlobStoreFailed;
        }
        fn retain(ctx: *anyopaque) void {
            from(ctx).refs += 1;
        }
        fn release(ctx: *anyopaque) void {
            from(ctx).refs -= 1;
        }

        const vtable: Blobs.VTable = .{
            .put = put,
            .put_file = putFile,
            .put_record = putRecord,
            .record_names = recordNames,
            .resolve = resolve,
            .get = get,
            .path = path,
            .retain = retain,
            .release = release,
        };

        fn recordError(comptime target: []const u8) ?RecordError {
            inline for (comptime @typeInfo(RecordError).error_set.error_names.?) |name| {
                if (comptime std.mem.eql(u8, name, target)) return @field(RecordError, name);
            }
            return null;
        }

        fn expectWriteError(self: *@This(), alloc: Allocator, store: compactor.Store, injected: RecordError, expected: []const u8) !void {
            self.fail = injected;
            if (store.write(alloc, "compacted-T1.txt", "x")) |_| {
                return error.TestUnexpectedResult;
            } else |err| {
                try std.testing.expectEqualStrings(expected, @errorName(err));
            }
        }
    };

    const alloc = std.testing.allocator;
    var fake: FakeBlobs = .{};
    {
        var capability = try session_child_store.SessionChildCapability.initBlobs(
            alloc,
            .{ .ctx = &fake, .vtable = &FakeBlobs.vtable },
            "",
            .writable,
        );
        defer capability.deinit();
        const store = compactorStore(&capability);

        // Invalid names and read-only copies stay collapsed to StoreFailed.
        fake.fail = error.NoSpaceLeft;
        try std.testing.expectError(error.StoreFailed, store.write(alloc, "../escape.txt", "x"));
        var read_only = try capability.cloneReadOnly(alloc);
        defer read_only.deinit();
        try std.testing.expectError(error.StoreFailed, compactorStore(&read_only).write(alloc, "compacted-T1.txt", "x"));
        try fake.expectWriteError(alloc, store, error.SessionChildReadOnly, "StoreFailed");

        // Concrete write causes pass through; errors not yet in RecordError fail
        // at runtime until RecordError is widened, then exercise propagation.
        const cases = .{
            .{ "NoSpaceLeft", "NoSpaceLeft" },
            .{ "AccessDenied", "AccessDenied" },
            .{ "ReadOnlyFileSystem", "ReadOnlyFileSystem" },
            .{ "FileTooBig", "FileTooBig" },
            .{ "BlobTooLarge", "TooLarge" },
            .{ "BlobStoreClosed", "BlobStoreClosed" },
            .{ "DiskQuota", "DiskQuota" },
            .{ "InputOutput", "InputOutput" },
        };
        inline for (cases) |case| {
            if (comptime FakeBlobs.recordError(case[0])) |injected| {
                try fake.expectWriteError(alloc, store, injected, case[1]);
            } else {
                try std.testing.expectEqualStrings(case[0], "missing from RecordError");
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), fake.refs);
}

test "saved preparation externalizes small results" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const prepared = try prepare(
        alloc,
        dir,
        "call-small",
        "read_file",
        4,
        "done",
        64 * 1024,
    );
    defer alloc.free(prepared.model_output);
    defer if (prepared.memory.output_handle) |handle| alloc.free(@constCast(handle));
    defer if (prepared.memory.preview) |preview| alloc.free(@constCast(preview));

    const handle = prepared.memory.output_handle orelse return error.TestExpectedResultHandle;
    const stored = try readByRangeWithCap(
        alloc,
        dir,
        handle,
        0,
        16,
        read_max_bytes,
    );
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "total_bytes=\"4\"") != null);
    try std.testing.expect(std.mem.find(u8, stored, "\ndone\n") != null);
}

test "save-cause fuzz: compactorStore preserves concrete causes across random ops (fixed seed)" {
    const Blobs = session_child_store.Blobs;
    const BlobError = session_child_store.BlobError;
    const RecordError = session_child_store.RecordError;
    const FakeBlobs = struct {
        fail: RecordError = error.BlobStoreFailed,
        refs: usize = 0,
        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn put(_: *anyopaque, _: []const u8) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn putFile(_: *anyopaque, _: std.Io.File, _: u64) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn putRecord(ctx: *anyopaque, _: []const u8, _: []const u8) RecordError!void {
            return from(ctx).fail;
        }
        fn recordNames(_: *anyopaque, _: Allocator) BlobError![]const []const u8 {
            return error.BlobStoreFailed;
        }
        fn resolve(_: *anyopaque, _: session_child_store.ManagedChildKind, _: []const u8) BlobError!Blobs.Hash {
            return error.BlobStoreFailed;
        }
        fn get(_: *anyopaque, _: Allocator, _: []const u8, _: usize) BlobError![]u8 {
            return error.BlobStoreFailed;
        }
        fn path(_: *anyopaque, _: Allocator, _: []const u8) BlobError![]u8 {
            return error.BlobStoreFailed;
        }
        fn retain(ctx: *anyopaque) void {
            from(ctx).refs += 1;
        }
        fn release(ctx: *anyopaque) void {
            from(ctx).refs -= 1;
        }
        const vtable: Blobs.VTable = .{ .put = put, .put_file = putFile, .put_record = putRecord, .record_names = recordNames, .resolve = resolve, .get = get, .path = path, .retain = retain, .release = release };
        fn find(comptime target: []const u8) ?RecordError {
            inline for (comptime @typeInfo(RecordError).error_set.error_names.?) |name| {
                if (comptime std.mem.eql(u8, name, target)) return @field(RecordError, name);
            }
            return null;
        }
    };
    const cases = .{
        .{ "NoSpaceLeft", "NoSpaceLeft" },
        .{ "DiskQuota", "DiskQuota" },
        .{ "AccessDenied", "AccessDenied" },
        .{ "ReadOnlyFileSystem", "ReadOnlyFileSystem" },
        .{ "FileTooBig", "FileTooBig" },
        .{ "BlobTooLarge", "TooLarge" },
        .{ "BlobStoreClosed", "BlobStoreClosed" },
        .{ "InputOutput", "InputOutput" },
        .{ "SessionPersistenceUncertain", "SessionPersistenceUncertain" },
        .{ "SessionChildReadOnly", "StoreFailed" },
        .{ "BlobStoreFailed", "StoreFailed" },
    };
    inline for (.{ "DiskQuota", "InputOutput" }) |required| {
        if (comptime FakeBlobs.find(required) == null) {
            try std.testing.expectEqualStrings(required, "missing from RecordError");
        }
    }
    const invalid_names = [_][]const u8{ "../escape", "", "dir/file.txt" };
    const alloc = std.testing.allocator;
    var fake: FakeBlobs = .{};
    {
        var rw = try session_child_store.SessionChildCapability.initBlobs(alloc, .{ .ctx = &fake, .vtable = &FakeBlobs.vtable }, "", .writable);
        defer rw.deinit();
        var ro = try rw.cloneReadOnly(alloc);
        defer ro.deinit();
        var prng = std.Random.DefaultPrng.init(0x5A7E_CA05_E2);
        const random = prng.random();
        var name_buf: [32]u8 = undefined;
        for (0..128) |i| {
            const pick = random.uintLessThan(usize, cases.len);
            const read_only = random.boolean();
            const invalid = random.uintLessThan(u8, 4) == 0;
            const name = if (invalid) invalid_names[random.uintLessThan(usize, invalid_names.len)] else try std.mem.print(&name_buf, "compacted-T{d}.txt", .{i});
            const store = compactorStore(if (read_only) &ro else &rw);
            inline for (cases, 0..) |case, idx| {
                if (pick == idx) {
                    fake.fail = comptime FakeBlobs.find(case[0]) orelse error.BlobStoreFailed;
                    const expected = if (invalid or read_only) "StoreFailed" else case[1];
                    if (store.write(alloc, name, "x")) |_| return error.TestUnexpectedResult else |err| {
                        try std.testing.expectEqualStrings(expected, @errorName(err));
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), fake.refs);
}

test "a stored preview keeps complete codepoints" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const stored_text = "x" ++ text_utils.repeat("\xc3\xa9", 8200);
    const stored = try prepare(alloc, dir, "call/3", "run_command", stored_text.len, stored_text, 4 * 1024);
    defer alloc.free(stored.model_output);
    defer alloc.free(@constCast(stored.memory.output_handle.?));
    defer alloc.free(@constCast(stored.memory.preview.?));
    try std.testing.expect(stored.memory.preview.?.len <= summary_preview_bytes);
    try std.testing.expect(std.mem.endsWith(u8, stored.memory.preview.?, "\xc3\xa9"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(stored.memory.preview.?));
    try std.testing.expect(std.unicode.utf8ValidateSlice(stored.model_output));
}

test "large result handles never expose token-shaped call ids" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var bytes: [tool_result_limits.default_max_tool_result_bytes + 1]u8 = @splat('x');
    const secret_id = "sk-abcdefghijklmnop";
    const prepared = try prepare(
        alloc,
        dir,
        secret_id,
        "read_file",
        bytes.len,
        bytes[0..],
        tool_result_limits.default_max_tool_result_bytes,
    );
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));

    try std.testing.expect(
        std.mem.find(u8, prepared.memory.output_handle.?, secret_id) == null,
    );
    try std.testing.expect(
        std.mem.find(u8, prepared.model_output, secret_id) == null,
    );
}

const PrepareRoute = enum {
    legacy,
    managed,
};

fn expectLargeResultPreparationLeavesNoOrphan(route: PrepareRoute) !void {
    const base = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const dir = try io_mod.dirRealpathAlloc(base, tmp.dir, "results");
    defer base.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        base,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var bytes: [2 * 1024]u8 = @splat('x');
    var reached_success = false;
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            base,
            .{ .fail_index = fail_index },
        );
        const alloc = failing.allocator();
        const prepared_result = switch (route) {
            .legacy => prepare(
                alloc,
                dir,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                1024,
            ),
            .managed => prepareManaged(
                alloc,
                &capability,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                1024,
            ),
        };
        if (prepared_result) |prepared| {
            defer alloc.free(@constCast(prepared.model_output));
            defer if (prepared.memory.output_handle) |handle| {
                alloc.free(@constCast(handle));
            };
            defer if (prepared.memory.preview) |preview| {
                alloc.free(@constCast(preview));
            };
            if (prepared.memory.output_handle) |handle| {
                try capability.delete(.tool_results, handle);
            }
            reached_success = true;
            break;
        } else |_| {
            var entries = try capability.iterate(base, .tool_results);
            defer entries.deinit();
            try std.testing.expectEqual(@as(usize, 0), entries.names.len);
        }
    }
    try std.testing.expect(reached_success);
}

test "legacy large result preparation removes committed files on later allocation failure" {
    try expectLargeResultPreparationLeavesNoOrphan(.legacy);
}

test "managed large result preparation removes committed files on later allocation failure" {
    try expectLargeResultPreparationLeavesNoOrphan(.managed);
}

fn expectExistingLargeResultSurvivesPreparationFailure(
    route: PrepareRoute,
) !void {
    const base = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const dir = try io_mod.dirRealpathAlloc(base, tmp.dir, "results");
    defer base.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        base,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var bytes: [2 * 1024]u8 = @splat('x');
    const seeded_handle = try storeLargeResultManaged(
        base,
        &capability,
        "call",
        "read_file",
        bytes[0..],
    );
    defer base.free(seeded_handle);
    defer capability.delete(.tool_results, seeded_handle) catch {};

    var reached_success = false;
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            base,
            .{ .fail_index = fail_index },
        );
        const alloc = failing.allocator();
        const prepared_result = switch (route) {
            .legacy => prepare(
                alloc,
                dir,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                bytes.len,
            ),
            .managed => prepareManaged(
                alloc,
                &capability,
                "call",
                "read_file",
                bytes.len,
                bytes[0..],
                bytes.len,
            ),
        };
        if (prepared_result) |prepared| {
            defer alloc.free(@constCast(prepared.model_output));
            defer if (prepared.memory.output_handle) |handle| {
                alloc.free(@constCast(handle));
            };
            defer if (prepared.memory.preview) |preview| {
                alloc.free(@constCast(preview));
            };
            reached_success = true;
            break;
        } else |_| {
            const stored = try readByRangeManagedWithCap(
                base,
                &capability,
                seeded_handle,
                1,
                bytes.len,
                read_max_bytes,
            );
            defer base.free(stored);
            try std.testing.expect(std.mem.find(u8, stored, bytes[0..64]) != null);
        }
    }
    try std.testing.expect(reached_success);
}

test "legacy preparation failure preserves an existing deterministic handle" {
    try expectExistingLargeResultSurvivesPreparationFailure(.legacy);
}

test "managed preparation failure preserves an existing deterministic handle" {
    try expectExistingLargeResultSurvivesPreparationFailure(.managed);
}

test "stored result reads support ranges and literal queries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try storeLargeResult(alloc, dir, "call", "grep_files", "alpha\nneedle one\nbeta\nneedle two\n");
    defer alloc.free(handle);
    const ranged = try readByRangeWithCap(alloc, dir, handle, 1, 5, read_max_bytes);
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "alpha") != null);

    const queried = try searchByQueryWithCap(alloc, dir, handle, "needle", read_max_bytes);
    defer alloc.free(queried);
    try std.testing.expect(std.mem.find(u8, queried, "needle one") != null);
    try std.testing.expect(std.mem.find(u8, queried, "needle two") != null);
}

test "whole stored result reads return the stored bytes exactly, legacy and managed" {
    const alloc = std.testing.allocator;
    const text = "alpha\nneedle one\n\xc3\xa9 beta\x00\n";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const legacy_handle = try storeLargeResult(alloc, dir, "call", "grep_files", text);
    defer alloc.free(legacy_handle);
    const legacy = try readWhole(alloc, dir, legacy_handle);
    defer alloc.free(legacy);
    try std.testing.expectEqualSlices(u8, text, legacy);

    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();
    const managed_handle = try storeLargeResultManaged(alloc, &capability, "call", "grep_files", text);
    defer alloc.free(managed_handle);
    const managed = try readWholeManaged(alloc, &capability, managed_handle);
    defer alloc.free(managed);
    try std.testing.expectEqualSlices(u8, text, managed);
}

test "whole stored result over the read cap is refused, legacy and managed" {
    const alloc = std.testing.allocator;
    const over = try alloc.alloc(u8, read_max_bytes + 1);
    defer alloc.free(over);
    @memset(over, 'x');
    const at_cap = over[0..read_max_bytes];

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const over_handle = try storeLargeResult(alloc, dir, "over", "grep_files", over);
    defer alloc.free(over_handle);
    try std.testing.expectError(error.ResultTooLarge, readWhole(alloc, dir, over_handle));
    const cap_handle = try storeLargeResult(alloc, dir, "cap", "grep_files", at_cap);
    defer alloc.free(cap_handle);
    const whole = try readWhole(alloc, dir, cap_handle);
    defer alloc.free(whole);
    try std.testing.expectEqual(read_max_bytes, whole.len);

    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();
    const managed_handle = try storeLargeResultManaged(alloc, &capability, "over", "grep_files", over);
    defer alloc.free(managed_handle);
    try std.testing.expectError(error.ResultTooLarge, readWholeManaged(alloc, &capability, managed_handle));
}

test "whole stored result of an unknown handle returns ResultHandleNotFound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    // A stored result makes the folder private, which a read requires.
    const known = try storeLargeResult(alloc, dir, "call", "grep_files", "known");
    defer alloc.free(known);
    const found = try readWhole(alloc, dir, known);
    defer alloc.free(found);
    try std.testing.expectEqualStrings("known", found);
    try std.testing.expectError(error.ResultHandleNotFound, readWhole(alloc, dir, "result-missing.txt"));

    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();
    const missing = try blobHandle(alloc, "never stored");
    defer alloc.free(missing);
    try std.testing.expectError(error.ResultHandleNotFound, readWholeManaged(alloc, &capability, missing));
}

test "range reads snap to utf8 rune boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try storeLargeResult(alloc, dir, "call", "grep_files", "ab\xc3\xa9\xc3\xa9cd");
    defer alloc.free(handle);

    const tail = try readByRangeWithCap(alloc, dir, handle, 4, 3, read_max_bytes);
    defer alloc.free(tail);
    try std.testing.expect(std.mem.find(u8, tail, "start_byte=\"5\" end_byte=\"6\"") != null);
    try std.testing.expect(std.mem.find(u8, tail, "\n\xc3\xa9\n") != null);

    const head = try readByRangeWithCap(alloc, dir, handle, 1, 3, read_max_bytes);
    defer alloc.free(head);
    try std.testing.expect(std.mem.find(u8, head, "start_byte=\"1\" end_byte=\"2\"") != null);
    try std.testing.expect(std.mem.find(u8, head, "\nab\n") != null);
}

test "managed result reader reaches head middle and tail through bounded pages" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.appendSlice(alloc, "FULL_READER_HEAD\n");
    try content.appendNTimes(alloc, 'x', 8 * 1024 * 1024);
    try content.appendSlice(alloc, "\nFULL_READER_TAIL\n");
    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "full-reader",
        "read_file",
        content.items,
    );
    defer alloc.free(handle);
    defer capability.delete(.tool_results, handle) catch {};

    var reader = try openReaderManaged(alloc, &capability, handle);
    defer reader.deinit();
    try std.testing.expectEqual(content.items.len, reader.size);

    const head = try reader.readPage(alloc, 0, full_read_chunk_bytes);
    defer alloc.free(head);
    try std.testing.expect(std.mem.startsWith(u8, head, "FULL_READER_HEAD\n"));

    const middle = try reader.readPage(alloc, reader.size / 2, full_read_chunk_bytes);
    defer alloc.free(middle);
    try std.testing.expectEqual(@as(usize, full_read_chunk_bytes), middle.len);
    try std.testing.expect(std.mem.findScalar(u8, middle, 'x') != null);

    const tail_offset = reader.size - "\nFULL_READER_TAIL\n".len;
    const tail = try reader.readPage(alloc, tail_offset, full_read_chunk_bytes);
    defer alloc.free(tail);
    try std.testing.expectEqualStrings("\nFULL_READER_TAIL\n", tail);
}

test "managed replay reads a complete result whose close tag is beyond the range limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);
    try output.appendSlice(alloc, "<stdout>\n");
    try output.appendNTimes(alloc, 'x', read_max_bytes);
    try output.appendSlice(alloc, "\n</stdout>\n");

    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "replay",
        "run_command",
        output.items,
    );
    defer alloc.free(handle);

    const ranged = try readByRangeManagedWithCap(
        alloc,
        &capability,
        handle,
        1,
        read_max_bytes,
        read_max_bytes,
    );
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "</stdout>") == null);

    const replayed = try readForReplayManaged(
        alloc,
        &capability,
        handle,
        output.items.len,
    );
    defer alloc.free(replayed);
    try std.testing.expectEqualStrings(output.items, replayed);
    try std.testing.expectError(
        error.ResultSizeMismatch,
        readForReplayManaged(alloc, &capability, handle, output.items.len - 1),
    );
    try std.testing.expectError(
        error.ResultSizeUnsupported,
        readForReplayManaged(alloc, &capability, handle, stored_text_max_bytes + 1),
    );
}

test "managed result create read stat delete remains contained after route swap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();

    try tmp.dir.rename(
        "results",
        tmp.dir,
        "retained-results",
        io_mod.getIo(),
    );
    try tmp.dir.symLink(
        io_mod.getIo(),
        "outside",
        "results",
        .{ .is_directory = true },
    );

    const handle = try storeLargeResultManaged(
        alloc,
        &capability,
        "managed",
        "grep_files",
        "alpha\nneedle\n",
    );
    defer alloc.free(handle);
    const stat = try statManaged(&capability, handle);
    try std.testing.expectEqual(@as(u64, 13), stat.size);
    const ranged = try readByRangeManagedWithCap(
        alloc,
        &capability,
        handle,
        1,
        5,
        read_max_bytes,
    );
    defer alloc.free(ranged);
    try std.testing.expect(std.mem.find(u8, ranged, "alpha") != null);
    const outside_path = try std.Io.Dir.path.join(
        alloc,
        &.{ "outside", handle },
    );
    defer alloc.free(outside_path);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), outside_path, .{}),
    );

    try capability.delete(.tool_results, handle);
    try std.testing.expectError(
        error.ResultHandleNotFound,
        readByRangeManagedWithCap(alloc, &capability, handle, 1, 5, read_max_bytes),
    );
}

test "managed result read only absence does not create route" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "session",
    );
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .read_only,
        .{},
    );
    defer capability.deinit();

    try std.testing.expectError(
        error.ResultHandleNotFound,
        readByRangeManagedWithCap(alloc, &capability, "missing.txt", 1, 5, read_max_bytes),
    );
    try std.testing.expectError(
        error.FileNotFound,
        session_dir.statFile(io_mod.getIo(), "tool-results", .{}),
    );
}

test "managed result handles authenticate stored content" {
    const alloc = std.testing.allocator;
    const content = "authenticated result";
    const handle = try makeHandle(
        alloc,
        "call-authenticated",
        "run_command",
        content,
    );
    defer alloc.free(handle);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    try std.testing.expect(isStoredTextHandle(handle));
    try std.testing.expect(!isStoredTextHandle("image-result-shell-0123456789abcdef.txt"));
    try std.testing.expect(!isStoredTextHandle("other-0123456789abcdef.txt"));
    try std.testing.expect(handleMatchesContentDigest(handle, digest));
    std.crypto.hash.sha2.Sha256.hash("xuthenticated result", &digest, .{});
    try std.testing.expect(!handleMatchesContentDigest(handle, digest));
    try std.testing.expect(!handleMatchesContentDigest(
        "result-run_command-legacy.txt",
        digest,
    ));
}

test "stored tool image source refs round trip without reading the host source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "images");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "images");
    defer alloc.free(path);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, path, .tool_results, .writable);
    defer capability.deinit();
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    const originals = [_]types.ToolImage{
        .{ .data = @constCast(png), .mime_type = @constCast("image/png"), .source_ref = @constCast("host:original") },
        .{ .data = @constCast(""), .mime_type = @constCast("image/jpeg"), .source_ref = @constCast("/unavailable/host/source") },
    };
    const handle = try storeToolImages(alloc, &capability, "recover", "host_image", &originals);
    defer alloc.free(handle);
    const loaded = try loadToolImages(alloc, &capability, handle);
    defer types.freeToolImages(alloc, loaded);
    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqualStrings(png, loaded[0].data);
    try std.testing.expectEqualStrings("host:original", loaded[0].source_ref.?);
    try std.testing.expectEqualStrings("", loaded[1].data);
    try std.testing.expectEqualStrings("/unavailable/host/source", loaded[1].source_ref.?);
    try std.testing.expectError(error.InvalidSourceRef, storeToolImages(alloc, &capability, "bad", "host_image", &.{.{
        .data = @constCast(""),
        .mime_type = @constCast("image/png"),
        .source_ref = @constCast("bad\nref"),
    }}));
    try std.testing.expectError(error.InvalidImage, storeToolImages(alloc, &capability, "empty", "host_image", &.{.{
        .data = @constCast(""),
        .mime_type = @constCast("image/png"),
    }}));
}

test "stored tool images round trip and reject changed artifacts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "images");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "images");
    defer alloc.free(path);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, path, .tool_results, .writable);
    defer capability.deinit();
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    const handle = try storeToolImages(alloc, &capability, "screenshot", "browser", &.{.{ .data = @constCast(png), .mime_type = @constCast("image/png") }});
    defer alloc.free(handle);
    const loaded = try loadToolImages(alloc, &capability, handle);
    defer types.freeToolImages(alloc, loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings(png, loaded[0].data);
    try std.testing.expectEqualStrings("image/png", loaded[0].mime_type);
    try capability.atomicReplace(alloc, .tool_results, handle, "[]");
    try std.testing.expectError(error.ImageArtifactChanged, loadToolImages(alloc, &capability, handle));
    try std.testing.expectError(error.InvalidHandle, loadToolImages(alloc, &capability, "image-result-../../elsewhere"));
}

test "loadToolImages keeps read and parse scratch off the caller allocator" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "images");
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "images");
    defer alloc.free(path);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, path, .tool_results, .writable);
    defer capability.deinit();

    const raw = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0x5a);
    @memcpy(raw[0..8], "\x89PNG\r\n\x1a\n");
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, raw);

    const handle = try storeToolImages(alloc, &capability, "frame", "read_file", &.{.{
        .data = encoded,
        .mime_type = @constCast("image/png"),
    }});
    defer alloc.free(handle);

    var counting: testing_allocator.Counting = .{};
    const loaded = try loadToolImages(counting.allocator(), &capability, handle);
    defer types.freeToolImages(counting.allocator(), loaded);

    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings(encoded, loaded[0].data);
    try std.testing.expectEqualStrings("image/png", loaded[0].mime_type);
    // Only the returned ToolImage slice and its fields should allocate on the caller's allocator.
    try std.testing.expect(counting.requested_bytes < encoded.len + 4096);
}

test "a result under the inline cap stays inline with full copy behind handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    for ([_]usize{ 24 * 1024, 64 * 1024 }) |size| {
        const body = try alloc.alloc(u8, size);
        defer alloc.free(body);
        @memset(body, 'a');
        @memcpy(body[0..9], "HEAD_KEEP");
        @memcpy(body[size - 9 ..], "TAIL_KEEP");

        const prepared = try prepare(alloc, dir, "call-inline", "read_file", body.len, body, 64 * 1024);
        defer alloc.free(prepared.model_output);
        defer alloc.free(@constCast(prepared.memory.output_handle.?));
        defer alloc.free(@constCast(prepared.memory.preview.?));

        try std.testing.expect(!prepared.memory.truncated);
        try std.testing.expectEqualStrings(body, prepared.model_output);
        try std.testing.expect(prepared.memory.preview.?.len <= 4 * 1024);
        const stored = try readWhole(alloc, dir, prepared.memory.output_handle.?);
        defer alloc.free(stored);
        try std.testing.expectEqualStrings(body, stored);
    }
}

test "a result over the inline cap shows head and tail with handle and no 64 KiB ceiling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    // 64 KiB + 1 at 64 KiB cap, and 210 KiB at 128 KiB cap (no artificial 64 KiB ceiling).
    const cases = [_]struct { size: usize, cap: usize, min_out: usize }{
        .{ .size = 64 * 1024 + 1, .cap = 64 * 1024, .min_out = 60 * 1024 },
        .{ .size = 210 * 1024, .cap = 128 * 1024, .min_out = 120 * 1024 },
    };
    for (cases) |c| {
        const body = try alloc.alloc(u8, c.size);
        defer alloc.free(body);
        @memset(body, 'b');
        @memcpy(body[0..9], "HEAD_OVER");
        @memcpy(body[c.size / 2 .. c.size / 2 + 10], "MID_NEEDLE");
        @memcpy(body[c.size - 9 ..], "TAIL_OVER");

        const prepared = try prepare(alloc, dir, "call-over", "read_file", body.len, body, c.cap);
        defer alloc.free(prepared.model_output);
        defer alloc.free(@constCast(prepared.memory.output_handle.?));
        defer alloc.free(@constCast(prepared.memory.preview.?));

        try std.testing.expect(prepared.memory.truncated);
        try std.testing.expect(prepared.model_output.len >= c.min_out);
        try std.testing.expect(prepared.model_output.len <= c.cap);
        try std.testing.expect(prepared.memory.preview.?.len <= 4 * 1024);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "HEAD_OVER") != null);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "TAIL_OVER") != null);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "omitted ") != null);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, prepared.memory.output_handle.?) != null);
        const stored_mid = try readByRangeWithCap(alloc, dir, prepared.memory.output_handle.?, c.size / 2 + 1, 10, read_max_bytes);
        defer alloc.free(stored_mid);
        try std.testing.expect(std.mem.find(u8, stored_mid, "MID_NEEDLE") != null);
    }
}

test "a head and tail cut preserves 2-, 3-, and 4-byte UTF-8 boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const utf8_bodies = [_][]const u8{
        "H\xc3\xa9" ++ text_utils.repeat("\xc3\xa9", 2500) ++ "\xc3\xa9T",
        "H\xe4\xb8\xad" ++ text_utils.repeat("\xe4\xb8\xad", 1800) ++ "\xe4\xb8\xadT",
        "H\xf0\x9f\x9a\x80" ++ text_utils.repeat("\xf0\x9f\x9a\x80", 1400) ++ "\xf0\x9f\x9a\x80T",
    };
    for (utf8_bodies) |utf8_body| {
        var cap: usize = 2000;
        while (cap <= 2012) : (cap += 1) {
            const prepared = try prepare(alloc, dir, "call-utf8", "read_file", utf8_body.len, utf8_body, cap);
            defer alloc.free(prepared.model_output);
            defer alloc.free(@constCast(prepared.memory.output_handle.?));
            defer alloc.free(@constCast(prepared.memory.preview.?));
            try std.testing.expect(prepared.model_output.len <= cap);
            try std.testing.expect(std.unicode.utf8ValidateSlice(prepared.model_output));
            try std.testing.expect(std.unicode.utf8ValidateSlice(prepared.memory.preview.?));
            try std.testing.expect(std.mem.find(u8, prepared.model_output, "T\n</tool_result_preview>") != null);
        }
    }
}

test "stored result query discloses match-count and byte-limit caps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    // (1) Exactly 50 matching lines: no truncation notice.
    {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..51) |i| try fmt_rt.print(&buf.writer, "hit-{d}\n", .{i});
        const handle = try storeLargeResult(alloc, dir, "call-50", "grep_files", buf.written());
        defer alloc.free(handle);

        const queried = try searchByQueryWithCap(alloc, dir, handle, "hit-", read_max_bytes);
        defer alloc.free(queried);
        try std.testing.expect(std.mem.find(u8, queried, "1|hit-1\n") != null);
        try std.testing.expect(std.mem.find(u8, queried, "50|hit-50\n") != null);
        try std.testing.expect(std.mem.find(u8, queried, "stopped at") == null);
    }

    // (2) 51 matching lines: 50 emitted plus explicit match-count notice.
    {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..52) |i| try fmt_rt.print(&buf.writer, "hit-{d}\n", .{i});
        const handle = try storeLargeResult(alloc, dir, "call-51", "grep_files", buf.written());
        defer alloc.free(handle);

        const queried = try searchByQueryWithCap(alloc, dir, handle, "hit-", read_max_bytes);
        defer alloc.free(queried);
        try std.testing.expect(std.mem.find(u8, queried, "50|hit-50\n") != null);
        try std.testing.expect(std.mem.find(u8, queried, "51|hit-51\n") == null);
        try std.testing.expect(queried.len <= read_max_bytes);
        try std.testing.expect(std.mem.find(u8, queried, "stopped at 50 matches; more matches omitted - narrow query or use start_byte/byte_count)") != null);
        try std.testing.expect(std.mem.find(u8, queried, "\xe2\x80\x94") == null);
    }

    // (3) 40 matching ~1.8 KiB lines exceeding read_max_bytes: explicit byte-limit notice.
    {
        const pad = text_utils.repeat("x", 1800);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        for (1..41) |i| try fmt_rt.print(&buf.writer, "wide-{d}-{s}\n", .{ i, pad });
        const handle = try storeLargeResult(alloc, dir, "call-wide", "grep_files", buf.written());
        defer alloc.free(handle);

        const queried = try searchByQueryWithCap(alloc, dir, handle, "wide-", read_max_bytes);
        defer alloc.free(queried);
        try std.testing.expect(std.unicode.utf8ValidateSlice(queried));
        try std.testing.expect(queried.len <= read_max_bytes);
        try std.testing.expect(std.mem.find(u8, queried, "1|wide-1-") != null);
        try std.testing.expect(std.mem.find(u8, queried, "stopped at 65536-byte limit after ") != null);
        try std.testing.expect(std.mem.find(u8, queried, "(no matches)") == null);
        try std.testing.expect(std.mem.find(u8, queried, "\xe2\x80\x94") == null);
        try std.testing.expect(std.mem.endsWith(u8, queried, "</tool_result_query>"));

        const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
            alloc,
            "read_tool_result",
            queried,
            read_max_bytes,
        );
        defer alloc.free(prepared.model_output);
        try std.testing.expect(!prepared.truncated);
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "... (stopped at 65536-byte limit") != null);
        try std.testing.expect(std.mem.endsWith(u8, prepared.model_output, "</tool_result_query>"));
    }

    // (4) Multiple ~1.8 KiB matching lines exceeding read_max_bytes snap mid-rune across
    // 0..3 prefix padding offsets on the clipped final line, fit within read_max_bytes
    // end-to-end, and zero remaining room before the first match reports byte-limit
    // rather than "(no matches)".
    {
        const rune = "\xf0\x9f\x98\x80";
        const runes = text_utils.repeat(rune, 450);
        const filler = "needle-" ++ text_utils.repeat("f", 1850) ++ "\n";
        var min_len: usize = std.math.maxInt(usize);
        var max_len: usize = 0;
        for (0..4) |pad_len| {
            var line_buf: std.Io.Writer.Allocating = .init(alloc);
            defer line_buf.deinit();
            for (0..35) |_| try line_buf.writer.writeAll(filler);
            try line_buf.writer.writeAll("needle-");
            try line_buf.writer.splatByteAll('p', pad_len);
            try line_buf.writer.writeAll(runes);
            try line_buf.writer.writeByte('\n');
            const handle = try storeLargeResult(alloc, dir, "call-single-wide", "grep_files", line_buf.written());
            defer alloc.free(handle);

            const queried = try searchByQueryWithCap(alloc, dir, handle, "needle-", read_max_bytes);
            defer alloc.free(queried);
            try std.testing.expect(std.unicode.utf8ValidateSlice(queried));
            try std.testing.expect(queried.len <= read_max_bytes);
            const notice_idx = std.mem.find(u8, queried, "... (stopped at 65536-byte limit after 36 matches; more output omitted - narrow query or use start_byte/byte_count)\n").?;
            try std.testing.expect(std.mem.endsWith(u8, queried[0..notice_idx], rune ++ "...\n"));
            try std.testing.expect(std.mem.endsWith(u8, queried, "</tool_result_query>"));
            try std.testing.expect(std.mem.find(u8, queried, "(no matches)") == null);
            try std.testing.expect(std.mem.find(u8, queried, "\xe2\x80\x94") == null);

            const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
                alloc,
                "read_tool_result",
                queried,
                read_max_bytes,
            );
            defer alloc.free(prepared.model_output);
            try std.testing.expect(!prepared.truncated);
            try std.testing.expect(std.mem.find(u8, prepared.model_output, "... (stopped at 65536-byte limit") != null);
            try std.testing.expect(std.mem.endsWith(u8, prepared.model_output, "</tool_result_query>"));

            min_len = @min(min_len, queried.len);
            max_len = @max(max_len, queried.len);
        }
        try std.testing.expectEqual(@as(usize, 3), max_len - min_len);

        const huge_query = try alloc.alloc(u8, read_max_bytes);
        defer alloc.free(huge_query);
        @memset(huge_query, 'q');
        const huge_handle = try storeLargeResult(alloc, dir, "call-huge-query", "grep_files", huge_query);
        defer alloc.free(huge_handle);
        const zero_room = try searchByQueryWithCap(alloc, dir, huge_handle, huge_query, read_max_bytes);
        defer alloc.free(zero_room);
        try std.testing.expect(zero_room.len <= read_max_bytes);
        try std.testing.expect(std.mem.find(u8, zero_room, "(no matches)") == null);
        try std.testing.expect(std.mem.find(u8, zero_room, "stopped at 65536-byte limit after 0 matches; more output omitted") != null);
    }
}

test "readByRangeManaged returns empty valid UTF-8 range inside a multibyte codepoint" {
    const alloc = std.testing.allocator;
    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    const handle = try storeLargeResultManaged(alloc, &capability, "call/utf8", "read_file", "a\xf0\x9f\x98\x80b");
    defer alloc.free(handle);

    const expected_empty_mid = try fmt_rt.allocPrint(
        alloc,
        "<tool_result handle=\"{s}\" start_byte=\"6\" end_byte=\"5\" total_bytes=\"6\">\n\n</tool_result>",
        .{handle},
    );
    defer alloc.free(expected_empty_mid);
    const expected_empty_lead = try fmt_rt.allocPrint(
        alloc,
        "<tool_result handle=\"{s}\" start_byte=\"2\" end_byte=\"1\" total_bytes=\"6\">\n\n</tool_result>",
        .{handle},
    );
    defer alloc.free(expected_empty_lead);

    const cases = [_]struct { start: usize, count: usize, expected: []const u8 }{
        .{ .start = 3, .count = 1, .expected = expected_empty_mid },
        .{ .start = 2, .count = 2, .expected = expected_empty_lead },
        .{ .start = 3, .count = 2, .expected = expected_empty_mid },
    };
    for (cases) |c| {
        const page = try readByRangeManagedWithCap(alloc, &capability, handle, c.start, c.count, read_max_bytes);
        defer alloc.free(page);
        try std.testing.expect(std.unicode.utf8ValidateSlice(page));
        try std.testing.expectEqualStrings(c.expected, page);
    }

    const next_page = try readByRangeManagedWithCap(alloc, &capability, handle, 6, 1, read_max_bytes);
    defer alloc.free(next_page);
    const expected_next = try fmt_rt.allocPrint(
        alloc,
        "<tool_result handle=\"{s}\" start_byte=\"6\" end_byte=\"6\" total_bytes=\"6\">\nb\n</tool_result>",
        .{handle},
    );
    defer alloc.free(expected_next);
    try std.testing.expectEqualStrings(expected_next, next_page);

    const cont_handle = try storeLargeResultManaged(alloc, &capability, "call/cont", "read_file", "\x80\x80\x80");
    defer alloc.free(cont_handle);
    const cont_page = try readByRangeManagedWithCap(alloc, &capability, cont_handle, 1, 1, read_max_bytes);
    defer alloc.free(cont_page);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cont_page));
    const expected_cont = try fmt_rt.allocPrint(
        alloc,
        "<tool_result handle=\"{s}\" start_byte=\"4\" end_byte=\"3\" total_bytes=\"3\">\n\n</tool_result>",
        .{cont_handle},
    );
    defer alloc.free(expected_cont);
    try std.testing.expectEqualStrings(expected_cont, cont_page);
}

test "w11 result_store range read clamps payload to fit wrapper within read_max_bytes" {
    const alloc = std.testing.allocator;
    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    const body = try alloc.alloc(u8, read_max_bytes + 4096);
    defer alloc.free(body);
    @memset(body, 'a');
    const handle = try storeLargeResultManaged(alloc, &capability, "call-wrap", "read_file", body);
    defer alloc.free(handle);

    const page = try readByRangeManagedWithCap(alloc, &capability, handle, 1, read_max_bytes, read_max_bytes);
    defer alloc.free(page);
    try std.testing.expect(page.len <= read_max_bytes);
    try std.testing.expect(page.len > read_max_bytes - 512);
    try std.testing.expect(std.mem.endsWith(u8, page, "\n</tool_result>"));
    const header_end = std.mem.find(u8, page, ">\n").? + 2;
    const footer_start = std.mem.findLast(u8, page, "\n</tool_result>").?;
    const expected_end = try fmt_rt.allocPrint(alloc, "end_byte=\"{d}\"", .{footer_start - header_end});
    defer alloc.free(expected_end);
    try std.testing.expect(std.mem.find(u8, page[0..header_end], expected_end) != null);
}

test "w11 result_store query caps single long line around match and bounds huge query echo" {
    const alloc = std.testing.allocator;
    var memory = session_child_store.MemoryBlobsForTesting.init(alloc);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();

    const needle = "DEEP_NEEDLE_MARKER";
    const prefix = text_utils.repeat("p", 30_000);
    const suffix = text_utils.repeat("q", 30_000);
    const line = prefix ++ needle ++ suffix ++ "\n";
    const handle = try storeLargeResultManaged(alloc, &capability, "call-long", "read_file", line);
    defer alloc.free(handle);

    const queried = try searchByQueryManagedWithCap(alloc, &capability, handle, needle, read_max_bytes);
    defer alloc.free(queried);
    try std.testing.expect(std.unicode.utf8ValidateSlice(queried));
    try std.testing.expect(queried.len <= 2500);
    try std.testing.expect(std.mem.find(u8, queried, "1|...") != null);
    try std.testing.expect(std.mem.find(u8, queried, "...\n") != null);
    try std.testing.expect(std.mem.find(u8, queried, text_utils.repeat("p", 100) ++ needle ++ text_utils.repeat("q", 100)) != null);
    try std.testing.expect(std.mem.find(u8, queried, "stopped at") == null);

    const huge_query = try alloc.alloc(u8, read_max_bytes);
    defer alloc.free(huge_query);
    @memset(huge_query, 'z');
    const huge_handle = try storeLargeResultManaged(alloc, &capability, "call-huge-q", "read_file", huge_query);
    defer alloc.free(huge_handle);
    const huge_out = try searchByQueryManagedWithCap(alloc, &capability, huge_handle, huge_query, read_max_bytes);
    defer alloc.free(huge_out);
    try std.testing.expect(huge_out.len <= read_max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(huge_out));
    try std.testing.expect(std.mem.endsWith(u8, huge_out, "</tool_result_query>"));
}
