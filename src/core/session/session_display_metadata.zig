const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const session = @import("session.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const sidecar_file = "display.json";
const max_sidecar_bytes: usize = 16 * 1024;
const max_title_words: usize = 8;
pub const max_title_bytes: usize = 240;
const max_preview_lines: usize = 2;
const max_preview_bytes: usize = 240;
pub const fallback_title = "Untitled session";
const image_title = "Image session";

pub const DisplayMetadata = struct {
    present: bool = false,
    title: []u8,
    preview: ?[]u8 = null,
    origin_workspace_root: ?[]u8 = null,

    pub fn deinit(self: *DisplayMetadata, alloc: Allocator) void {
        alloc.free(self.title);
        if (self.preview) |preview| alloc.free(preview);
        if (self.origin_workspace_root) |root| alloc.free(root);
        self.* = undefined;
    }
};

pub const TitleError = error{
    EmptyTitle,
    TitleTooLong,
    InvalidTitle,
    MultilineTitle,
};

/// Checks a title the person typed, in the terminal or an ACP client.
/// Returns it trimmed, without one pair of quotes wrapped around the whole
/// title, borrowed from `raw`.
pub fn validateTitle(raw: []const u8) TitleError![]const u8 {
    const title = std.mem.trim(u8, withoutWrappingQuotes(std.mem.trim(u8, raw, " \t\r\n")), " \t");
    if (title.len == 0) return error.EmptyTitle;
    if (title.len > max_title_bytes) return error.TitleTooLong;
    if (!std.unicode.utf8ValidateSlice(title)) return error.InvalidTitle;
    if (std.mem.findAny(u8, title, "\r\n") != null) return error.MultilineTitle;
    for (title) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidTitle;
    }
    return title;
}

/// `"deploy fix"` names the session `deploy fix`; a quote that only
/// opens, or one inside the title, stays.
fn withoutWrappingQuotes(text: []const u8) []const u8 {
    if (text.len < 2) return text;
    const quote = text[0];
    if (quote != '"' and quote != '\'') return text;
    if (text[text.len - 1] != quote) return text;
    const inner = text[1 .. text.len - 1];
    if (std.mem.findScalar(u8, inner, quote) != null) return text;
    return inner;
}

fn missingFallback(alloc: Allocator) !DisplayMetadata {
    return .{
        .present = false,
        .title = try alloc.dupe(u8, fallback_title),
    };
}

/// Whether `history` contains at least one turn whose opening prompt was not
/// authored by a peer session. Shared between `deriveFromHistory`,
/// `maybeStartSessionTitleGeneration`, and `session_adapter.restore` so
/// peer-only histories never freeze auto-titling on `"Untitled session"`.
pub fn hasNonPeerTurn(history: []const session.HistoryTurn) bool {
    for (history) |turn| {
        switch (turn) {
            .assistant => |entry| if (!entry.user.author.framedBySender()) return true,
            .interrupted => |entry| if (!entry.user.author.framedBySender()) return true,
            .compacted_summary => return true,
        }
    }
    return false;
}

pub fn deriveFromHistory(alloc: Allocator, history: []const session.HistoryTurn) !DisplayMetadata {
    const candidate = firstPromptCandidate(history) orelse {
        return if (!hasNonPeerTurn(history)) missingFallback(alloc) else missingFallbackPresent(alloc);
    };
    switch (candidate) {
        .text => |prompt| {
            if (!std.unicode.utf8ValidateSlice(prompt)) return missingFallbackPresent(alloc);

            const first_line = firstNonEmptyLine(prompt) orelse return missingFallbackPresent(alloc);
            const title = try cappedTitle(alloc, first_line);
            errdefer alloc.free(title);
            const preview = try boundedPreview(alloc, prompt);
            errdefer if (preview) |value| alloc.free(value);

            return .{
                .present = true,
                .title = title,
                .preview = preview,
            };
        },
        .image_only => return .{
            .present = true,
            .title = try alloc.dupe(u8, image_title),
        },
    }
}

fn missingFallbackPresent(alloc: Allocator) !DisplayMetadata {
    return .{
        .present = true,
        .title = try alloc.dupe(u8, fallback_title),
    };
}

const PromptCandidate = union(enum) {
    text: []const u8,
    image_only,
};

fn firstPromptCandidate(history: []const session.HistoryTurn) ?PromptCandidate {
    for (history) |turn| {
        switch (turn) {
            .assistant => |entry| if (promptCandidateFromUser(entry.user)) |candidate| return candidate,
            .interrupted => |entry| if (promptCandidateFromUser(entry.user)) |candidate| return candidate,
            .compacted_summary => {},
        }
    }
    return null;
}

fn promptCandidateFromUser(user: session.UserTurn) ?PromptCandidate {
    if (user.author.framedBySender()) return null;
    const trimmed = std.mem.trim(u8, user.text, " \t\r\n");
    if (isCanonicalImageOnlyText(user.text, user.images)) return .image_only;
    if (trimmed.len > 0 and !isSlashCommandOnly(trimmed)) return .{ .text = user.text };
    if (user.images.len > 0) return .image_only;
    return null;
}

fn isCanonicalImageOnlyText(text: []const u8, images: []const session.ImageAttachment) bool {
    if (images.len == 0) return false;

    var text_offset: usize = 0;
    for (images, 0..) |image, index| {
        if (index > 0) {
            if (text_offset >= text.len or text[text_offset] != '\n') return false;
            text_offset += 1;
        }
        const placeholder = image_attachments.matchImagePlaceholder(text, text_offset) orelse return false;
        if (placeholder.id != image.id) return false;
        text_offset += placeholder.length;
    }
    return text_offset == text.len;
}

fn isSlashCommandOnly(trimmed: []const u8) bool {
    return trimmed.len > 0 and trimmed[0] == '/' and std.mem.findScalar(u8, trimmed, '\n') == null;
}

fn firstNonEmptyLine(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

fn cappedTitle(alloc: Allocator, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var words: usize = 0;
    var index: usize = 0;
    while (index < line.len and words < max_title_words) {
        while (index < line.len and std.ascii.isWhitespace(line[index])) index += 1;
        const start = index;
        while (index < line.len and !std.ascii.isWhitespace(line[index])) index += 1;
        if (index == start) break;
        const separator: usize = if (words > 0) 1 else 0;
        const remaining = max_title_bytes - @min(max_title_bytes, out.items.len + separator);
        const take = validUtf8PrefixLen(line[start..index], remaining);
        if (take == 0) break;
        if (words > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, line[start .. start + take]);
        words += 1;
    }

    if (out.items.len == 0) return try alloc.dupe(u8, fallback_title);
    return try out.toOwnedSlice(alloc);
}

fn boundedPreview(alloc: Allocator, text: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line_count == max_preview_lines) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (out.items.len > 0) try out.append(alloc, '\n');
        const remaining = max_preview_bytes - @min(max_preview_bytes, out.items.len);
        if (remaining == 0) break;
        const take = validUtf8PrefixLen(trimmed, remaining);
        try out.appendSlice(alloc, trimmed[0..take]);
        line_count += 1;
        if (take < trimmed.len or out.items.len >= max_preview_bytes) break;
    }

    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}

fn validUtf8PrefixLen(text: []const u8, max_bytes: usize) usize {
    var end = @min(text.len, max_bytes);
    while (end > 0 and !std.unicode.utf8ValidateSlice(text[0..end])) {
        end -= 1;
    }
    return end;
}

fn encodeSidecar(alloc: Allocator, metadata: DisplayMetadata) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"schema_version\":1,\"title\":");
    try text_utils.writeJsonCompact(metadata.title, &out.writer);
    try out.writer.writeAll(",\"preview\":");
    if (metadata.preview) |preview| {
        try text_utils.writeJsonCompact(preview, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeAll(",\"origin_workspace_root\":");
    if (metadata.origin_workspace_root) |root| {
        try text_utils.writeJsonCompact(root, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeByte('}');

    if (out.written().len > max_sidecar_bytes) return error.DisplayMetadataTooLarge;
    return try out.toOwnedSlice();
}

fn decodeSidecar(alloc: Allocator, bytes: []const u8) !DisplayMetadata {
    if (bytes.len == 0 or bytes.len > max_sidecar_bytes) return error.InvalidDisplayMetadata;
    var parse_scratch: [2048]u8 = undefined;
    var parse_buf: std.heap.BufferFirstAllocator = .init(&parse_scratch, alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, parse_buf.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDisplayMetadata,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDisplayMetadata;
    const root = parsed.value.object;
    const schema = root.get("schema_version") orelse return error.InvalidDisplayMetadata;
    if (schema != .integer or schema.integer != 1) return error.InvalidDisplayMetadata;

    const title = try requiredStringDup(alloc, root.get("title"));
    errdefer alloc.free(title);
    if (title.len == 0 or !std.unicode.utf8ValidateSlice(title)) {
        return error.InvalidDisplayMetadata;
    }
    const preview = try optionalStringDup(alloc, root.get("preview"));
    errdefer if (preview) |value| alloc.free(value);
    const origin = try optionalStringDup(alloc, root.get("origin_workspace_root"));
    errdefer if (origin) |value| alloc.free(value);

    return .{
        .present = true,
        .title = title,
        .preview = preview,
        .origin_workspace_root = origin,
    };
}

fn decodeSidecarOrFallback(alloc: Allocator, bytes: []const u8) !DisplayMetadata {
    return decodeSidecar(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=display_sidecar_invalid err={s}", .{@errorName(err)});
            return missingFallback(alloc);
        },
    };
}

pub fn readSidecarOrFallback(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
) !DisplayMetadata {
    // A special file, such as a FIFO, is never opened, so it cannot block.
    var opened = io_mod.openPrivateReadOnlyRegularFileWithStat(session_dir.dir, sidecar_file, true) catch |err| switch (err) {
        error.FileNotFound => return missingFallback(alloc),
        error.DurablePathUnsafe, error.NotDir, error.SymLinkLoop, error.IsDir => return missingFallback(alloc),
        else => return err,
    };
    defer opened.file.close(io_mod.getIo());
    const bytes = io_mod.readOpenedRegularFileToEnd(alloc, &opened.file, opened.stat.size, max_sidecar_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=display_sidecar_unreadable err={s}", .{@errorName(err)});
            return missingFallback(alloc);
        },
    };
    defer alloc.free(bytes);
    return decodeSidecarOrFallback(alloc, bytes);
}

fn requiredStringDup(alloc: Allocator, maybe_value: ?std.json.Value) ![]u8 {
    const value = maybe_value orelse return error.InvalidDisplayMetadata;
    if (value != .string) return error.InvalidDisplayMetadata;
    return try alloc.dupe(u8, value.string);
}

fn optionalStringDup(alloc: Allocator, maybe_value: ?std.json.Value) !?[]u8 {
    const value = maybe_value orelse return error.InvalidDisplayMetadata;
    switch (value) {
        .null => return null,
        .string => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidDisplayMetadata;
            return try alloc.dupe(u8, text);
        },
        else => return error.InvalidDisplayMetadata,
    }
}

test "display metadata derives capped title from first prompt line and bounded preview" {
    const alloc = std.testing.allocator;
    const history = [_]session.HistoryTurn{
        makeAssistantTurn(
            "one two three four five six seven eight nine ten\nsecond line kept\nthird line dropped",
        ),
    };

    var metadata = try deriveFromHistory(alloc, &history);
    defer metadata.deinit(alloc);

    try std.testing.expect(metadata.present);
    try std.testing.expectEqualStrings("one two three four five six seven eight", metadata.title);
    try std.testing.expectEqualStrings(
        "one two three four five six seven eight nine ten\nsecond line kept",
        metadata.preview.?,
    );
}

test "display metadata byte-caps a single-token title" {
    const alloc = std.testing.allocator;
    const long_token = text_utils.repeat("x", 512);
    const history = [_]session.HistoryTurn{makeAssistantTurn(long_token)};

    var metadata = try deriveFromHistory(alloc, &history);
    defer metadata.deinit(alloc);

    try std.testing.expect(metadata.present);
    try std.testing.expectEqual(max_title_bytes, metadata.title.len);
}

test "display metadata falls back for empty or non-text initial history" {
    const alloc = std.testing.allocator;
    var no_history = try deriveFromHistory(alloc, &.{});
    defer no_history.deinit(alloc);
    try std.testing.expect(!no_history.present);
    try std.testing.expect(!hasNonPeerTurn(&.{}));
    var peer_turn = makeAssistantTurn("ping from peer");
    peer_turn.assistant.user.author = .peer;
    const peer_only = [_]session.HistoryTurn{peer_turn};
    var peer_meta = try deriveFromHistory(alloc, &peer_only);
    defer peer_meta.deinit(alloc);
    try std.testing.expect(!peer_meta.present);
    try std.testing.expect(!hasNonPeerTurn(&peer_only));
    try std.testing.expectEqualStrings("Untitled session", no_history.title);

    const empty_history = [_]session.HistoryTurn{
        makeAssistantTurn("   \n\t"),
    };

    var metadata = try deriveFromHistory(alloc, &empty_history);
    defer metadata.deinit(alloc);

    try std.testing.expect(metadata.present);
    try std.testing.expectEqualStrings("Untitled session", metadata.title);
    try std.testing.expect(metadata.preview == null);
}

test "display metadata skips slash-only turns and handles image-only sessions" {
    const alloc = std.testing.allocator;
    const slash_then_prompt = [_]session.HistoryTurn{
        makeAssistantTurn("/resume"),
        makeAssistantTurn("real prompt title"),
    };

    var metadata = try deriveFromHistory(alloc, &slash_then_prompt);
    defer metadata.deinit(alloc);
    try std.testing.expect(metadata.present);
    try std.testing.expectEqualStrings("real prompt title", metadata.title);

    const image = session.ImageAttachment{
        .path = @constCast("/tmp/image.png"),
        .media_type = @constCast("image/png"),
    };
    var images = [_]session.ImageAttachment{image};
    const image_only = [_]session.HistoryTurn{
        makeAssistantTurnWithImages("", images[0..]),
    };

    var image_metadata = try deriveFromHistory(alloc, &image_only);
    defer image_metadata.deinit(alloc);
    try std.testing.expect(image_metadata.present);
    try std.testing.expectEqualStrings("Image session", image_metadata.title);
    try std.testing.expect(image_metadata.preview == null);
}

test "display metadata treats canonical image placeholders as image-only syntax" {
    const alloc = std.testing.allocator;
    const first = session.ImageAttachment{
        .id = 7,
        .path = @constCast("/tmp/first.png"),
        .media_type = @constCast("image/png"),
    };
    const second = session.ImageAttachment{
        .id = 9,
        .path = @constCast("/tmp/second.png"),
        .media_type = @constCast("image/png"),
    };
    var images = [_]session.ImageAttachment{ first, second };

    const image_only = [_]session.HistoryTurn{
        makeAssistantTurnWithImages("[Image #7]\n[Image #9]", images[0..]),
    };
    var image_metadata = try deriveFromHistory(alloc, &image_only);
    defer image_metadata.deinit(alloc);
    try std.testing.expectEqualStrings(image_title, image_metadata.title);
    try std.testing.expect(image_metadata.preview == null);

    const mixed = [_]session.HistoryTurn{
        makeAssistantTurnWithImages("Describe [Image #7]", images[0..1]),
    };
    var mixed_metadata = try deriveFromHistory(alloc, &mixed);
    defer mixed_metadata.deinit(alloc);
    try std.testing.expectEqualStrings("Describe [Image #7]", mixed_metadata.title);

    const mismatched = [_]session.HistoryTurn{
        makeAssistantTurnWithImages("[Image #8]", images[0..1]),
    };
    var mismatched_metadata = try deriveFromHistory(alloc, &mismatched);
    defer mismatched_metadata.deinit(alloc);
    try std.testing.expectEqualStrings("[Image #8]", mismatched_metadata.title);
}

test "display metadata sidecar round trips and invalid sidecar falls back" {
    const alloc = std.testing.allocator;
    const source = DisplayMetadata{
        .present = true,
        .title = @constCast("Plan release notes"),
        .preview = @constCast("Plan release notes\nship checklist"),
        .origin_workspace_root = @constCast("/tmp/origin"),
    };

    const bytes = try encodeSidecar(alloc, source);
    defer alloc.free(bytes);

    var decoded = try decodeSidecar(alloc, bytes);
    defer decoded.deinit(alloc);

    try std.testing.expect(decoded.present);
    try std.testing.expectEqualStrings("Plan release notes", decoded.title);
    try std.testing.expectEqualStrings("Plan release notes\nship checklist", decoded.preview.?);
    try std.testing.expectEqualStrings("/tmp/origin", decoded.origin_workspace_root.?);

    var fallback = try decodeSidecarOrFallback(alloc, "{\"schema_version\":1,\"title\":42}");
    defer fallback.deinit(alloc);
    try std.testing.expect(!fallback.present);
    try std.testing.expectEqualStrings("Untitled session", fallback.title);
    try std.testing.expect(fallback.preview == null);
}

test "a display sidecar of exactly max_sidecar_bytes, the most fx writes, reads back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session_dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    const root = try alloc.alloc(u8, max_sidecar_bytes);
    defer alloc.free(root);
    @memset(root, 'r');
    root[0] = '/';
    var metadata: DisplayMetadata = .{ .present = true, .title = @constCast("Full"), .origin_workspace_root = root[0..1] };
    const short = try encodeSidecar(alloc, metadata);
    const root_len = 1 + max_sidecar_bytes - short.len;
    alloc.free(short);
    metadata.origin_workspace_root = root[0..root_len];
    const full = try encodeSidecar(alloc, metadata);
    defer alloc.free(full);
    try std.testing.expectEqual(max_sidecar_bytes, full.len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sidecar_file, .data = full });

    var read = try readSidecarOrFallback(alloc, &session_dir);
    defer read.deinit(alloc);
    try std.testing.expect(read.present);
    try std.testing.expectEqualStrings("Full", read.title);
    try std.testing.expectEqual(root_len, read.origin_workspace_root.?.len);

    metadata.origin_workspace_root = root[0 .. root_len + 1];
    try std.testing.expectError(error.DisplayMetadataTooLarge, encodeSidecar(alloc, metadata));
}

fn makeAssistantTurn(text: []const u8) session.HistoryTurn {
    return makeAssistantTurnWithImages(text, &.{});
}

fn makeAssistantTurnWithImages(text: []const u8, images: []session.ImageAttachment) session.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast(text), .images = images },
        .assistant = @constCast("reply"),
        .execution = .{},
    } };
}

test "validateTitle accepts printable text and rejects malformed input" {
    const V = validateTitle;
    try std.testing.expectEqualStrings("hello world", try V("  hello world \n"));
    try std.testing.expectEqualStrings("héllo ✓", try V("héllo ✓"));
    try std.testing.expectError(error.EmptyTitle, V("   "));
    try std.testing.expectError(error.InvalidTitle, V("bad\ttitle"));
    try std.testing.expectError(error.InvalidTitle, V("bad\x07title"));
    try std.testing.expectError(error.MultilineTitle, V("line one\nline two"));
    try std.testing.expectEqualStrings("quoted title", try V("\"quoted title\""));
    try std.testing.expectEqualStrings("single", try V("'single'"));
    try std.testing.expectEqualStrings("padded", try V("\" padded \""));
    try std.testing.expectEqualStrings("\"unbalanced", try V("\"unbalanced"));
    try std.testing.expectEqualStrings("\"a\" and \"b\"", try V("\"a\" and \"b\""));
    try std.testing.expectError(error.EmptyTitle, V("\"\""));

    const long = text_utils.repeat("x", max_title_bytes + 1);
    try std.testing.expectError(error.TitleTooLong, V(long));
}

test "session titles keep their rules on fuzzed input" {
    try std.testing.fuzz({}, fuzzSessionTitle, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "  hello world \n",
            "\"quoted title\"",
            "'single quoted'",
            "\"\"",
            "\"unbalanced",
            "\"a\" and \"b\"",
            "\" padded \"",
            "line one\nline two",
            "bad\ttitle",
            "héllo ✓",
            "\xff\xfe",
        }) ++ @import("fuzz_corpus").session_title.*),
    });
}

test "every saved input of the session_title fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_title, session_title_buffer_bytes);
}

/// The most bytes of an input that `fuzzSessionTitle` reads. A saved input past it
/// reads as empty.
const session_title_buffer_bytes = 512;

fn fuzzSessionTitle(_: void, smith: *std.testing.Smith) !void {
    var bytes: [session_title_buffer_bytes]u8 = undefined;
    const raw = bytes[0..@intCast(smith.slice(&bytes))];
    const title = validateTitle(raw) catch |err| switch (err) {
        error.EmptyTitle, error.TitleTooLong, error.InvalidTitle, error.MultilineTitle => return,
    };
    // The title borrows from the input.
    try std.testing.expect(@intFromPtr(title.ptr) >= @intFromPtr(raw.ptr));
    try std.testing.expect(@intFromPtr(title.ptr) - @intFromPtr(raw.ptr) + title.len <= raw.len);
    try std.testing.expect(title.len > 0 and title.len <= max_title_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));
    try std.testing.expectEqual(title.len, std.mem.trim(u8, title, " \t\r\n").len);
    for (title) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    // Either the trimmed input, or the trimmed text inside one pair of quotes.
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (!std.mem.eql(u8, trimmed, title)) {
        try std.testing.expect(trimmed.len >= 2);
        try std.testing.expect(trimmed[0] == '"' or trimmed[0] == '\'');
        try std.testing.expectEqual(trimmed[0], trimmed[trimmed.len - 1]);
        try std.testing.expectEqualStrings(std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t"), title);
    }
}

test "hasNonPeerTurn treats compacted summary as non-peer and skips peer or child framed turns" {
    const compacted = [_]session.HistoryTurn{.{ .compacted_summary = .{ .summary = @constCast("earlier"), .removed_turn_count = 1, .compaction_count = 1 } }};
    try std.testing.expect(hasNonPeerTurn(&compacted));
    var child_turn = makeAssistantTurn("report");
    child_turn.assistant.user.author = .child;
    const child_only = [_]session.HistoryTurn{child_turn};
    try std.testing.expect(!hasNonPeerTurn(&child_only));
}
