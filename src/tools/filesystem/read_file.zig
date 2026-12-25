const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const edit_range = @import("../../core/tooling/edit_range.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const io_mod = @import("../../core/shared/io.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const read_tracker = @import("../../core/workspace/read_tracker.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const image_data = @import("../../core/images/image_data.zig");
const png_downscale = @import("../../core/images/png_downscale.zig");
const core_types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const tool_repair = @import("../../core/tool_repair/tool_repair.zig");

const Allocator = std.mem.Allocator;

// Allow freshness snapshots for files larger than read_file can show the model.
const max_snapshot_file_bytes: usize = 10 * 1024 * 1024;
// Keep one tool result under common model input limits without a tokenizer.
const max_model_output_bytes: usize = 256 * 1024;
// Bound tiny-line files so one read cannot dominate a turn.
const max_line_count: usize = 2000;
const line_truncated_suffix = "... (line truncated)";

const whitespace = " \t\r\n";

/// Typed input for the built-in read_file tool.
pub const Input = struct {
    path: []u8,
    start_line: usize = 1,
    line_count: usize = tool_dispatch.default_read_file_lines,
    requested_start_line: ?usize = null,
    requested_line_count: ?usize = null,
    for_edit: bool = false,

    /// Frees the owned normalized path.
    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.path);
        self.* = .{ .path = &.{} };
    }
};

/// The fields read_file takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "path", "start_line", "line_count", "for_edit" };

/// read_file's rules for validate-then-repair at intake (`src/core/tool_repair/`).
pub const input_rules: tool_repair.ToolRules = .{ .repair_fn = repairCountAlias };

/// `limit`, the line count other read tools take, means line_count. Nothing
/// else is guessed: a typo, or `offset`, whose base could be 0 or 1, gets
/// decode's correction instead.
fn repairCountAlias(_: ?*const anyopaque, arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 {
    return tool_repair.moveAlias(arena, object, "limit", "line_count");
}

/// Decodes read_file JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "read_file" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    args.checkFields(parsed.value.object, &fields, &.{"path"}) catch |err| return .{ .failure = try args.takeFailure(err) };
    const path = args.requiredString(parsed.value.object, "path") catch |err| return .{ .failure = try args.takeFailure(err) };
    // Check the line fields before allocating the input, so a rejected call
    // leaves nothing to free.
    const start_line: ?usize = switch (try parseOptionalPositive(ctx.allocator, parsed.value.object, "start_line")) {
        .missing => null,
        .value => |value| value,
        .failure => |body| return .{ .failure = body },
    };
    const requested_line_count: ?usize = switch (try parseOptionalPositive(ctx.allocator, parsed.value.object, "line_count")) {
        .missing => null,
        .value => |value| value,
        .failure => |body| return .{ .failure = body },
    };
    const for_edit: bool = switch (try parseOptionalBool(ctx.allocator, parsed.value.object, "for_edit")) {
        .value => |flag| flag,
        .failure => |body| return .{ .failure = body },
    };

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .path = try ctx.allocator.dupe(u8, path),
        .for_edit = for_edit,
    };
    if (start_line) |value| {
        input.requested_start_line = value;
        input.start_line = value;
    }
    if (requested_line_count) |value| {
        input.requested_line_count = value;
        input.line_count = @min(value, max_line_count);
    }

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

const PositiveParse = union(enum) {
    missing,
    value: usize,
    failure: []u8,
};

const BoolParse = union(enum) {
    value: bool,
    failure: []u8,
};

/// Zero counts as absent: models send `line_count: 0` to mean "no count" and
/// `start_line: 0` to mean "from the top", so those read with the defaults.
fn parseOptionalPositive(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) tool_dispatch.DispatchError!PositiveParse {
    const value = object.get(key) orelse return .missing;
    if (value == .integer and value.integer == 0) return .missing;
    if (value != .integer or value.integer < 1) {
        return .{ .failure = try fmt_rt.allocPrint(alloc, "read_file field \"{s}\" must be a positive integer", .{key}) };
    }
    return .{ .value = @intCast(value.integer) };
}

fn parseOptionalBool(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) tool_dispatch.DispatchError!BoolParse {
    const value = object.get(key) orelse return .{ .value = false };
    return switch (value) {
        .null => .{ .value = false },
        .bool => |flag| .{ .value = flag },
        else => .{ .failure = try fmt_rt.allocPrint(alloc, "read_file field \"{s}\" must be a boolean", .{key}) },
    };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

/// Normalizes and validates the owned Input before permission checks.
pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    const trimmed = std.mem.trim(u8, input.path, whitespace);
    try replacePath(ctx.allocator, input, trimmed);

    if (input.path.len == 0) {
        return try ctx.allocator.dupe(u8, "read_file field \"path\" must not be empty");
    }
    return null;
}

fn replacePath(alloc: Allocator, input: *Input, next: []const u8) tool_dispatch.DispatchError!void {
    if (std.mem.eql(u8, input.path, next)) return;
    const owned = try alloc.dupe(u8, next);
    replaceOwnedPath(alloc, input, owned);
}

fn replaceOwnedPath(alloc: Allocator, input: *Input, owned: []u8) void {
    alloc.free(input.path);
    input.path = owned;
}

/// Reads the validated file and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    // Scratch memory returns when the call ends; only the result uses ctx.allocator.
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return readFileFailure(ctx.allocator, err, input.path);
    };

    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), target, .no_follow) catch |err| {
        return readFileFailure(
            ctx.allocator,
            if (err == error.DurablePathUnsafe) error.NotRegularFile else err,
            target,
        );
    };
    defer file.close(zio);

    const stat = file.stat(zio) catch |err| {
        return readFileFailure(ctx.allocator, err, target);
    };
    const truncated_by_size = stat.size > max_snapshot_file_bytes;
    const read_len: usize = @intCast(@min(stat.size, max_snapshot_file_bytes));
    const content = try arena.alloc(u8, read_len);
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(zio, &read_buf);
    const actual_len = readIntoBuffer(&reader.interface, content) catch |err| {
        return readFileFailure(ctx.allocator, err, target);
    };
    const raw = content[0..actual_len];
    const snapshot_covers_full_file = !truncated_by_size and actual_len == stat.size;
    const text = trimIncompletePrefix(raw, !snapshot_covers_full_file);
    const rel = try pathing.workspaceRelativePath(arena, ctx.workspace_root, target);

    if (!text_utils.isModelSafeText(text)) {
        if (try imageToolResult(ctx, arena, rel, raw, stat.size, !snapshot_covers_full_file)) |result| return result;
        tool_dispatch.reportToolResultMemory(ctx, .{
            .model_view_covers_full_file = false,
        });
        return .{ .success = try fmt_rt.allocPrint(
            ctx.allocator,
            "<path>{s}</path>\n<content>binary or non-utf8 file omitted ({d} bytes)</content>",
            .{ rel, stat.size },
        ) };
    }

    var selected = input.*;
    selected.line_count = @min(selected.line_count, ctx.max_read_file_lines);

    var records: std.ArrayList(LineRecord) = .empty;
    defer freeLineRecords(arena, &records);
    const scan = try selectLinesFromContent(arena, text, &selected, ctx.max_read_file_line_len, &records);
    const model_view_covers_full_file = snapshot_covers_full_file and modelViewCoversFullFile(&selected, scan, records.items.len);
    try recordSuccessfulRead(ctx, target, stat, scan.content_hash, model_view_covers_full_file, snapshot_covers_full_file);
    tool_dispatch.reportToolResultMemory(ctx, .{
        .model_view_covers_full_file = model_view_covers_full_file,
    });

    const range_token = selectEditRangeToken(target, &selected, records.items.len, scan, snapshot_covers_full_file);
    var range_buf: [edit_range.max_token_bytes]u8 = undefined;
    const range_text: ?[]const u8 = if (range_token) |token| edit_range.format(token, &range_buf) else null;

    return .{ .success = try formatReadOutput(
        ctx.allocator,
        rel,
        &selected,
        records.items,
        scan,
        snapshot_covers_full_file,
        range_text,
        ctx.max_tool_result_bytes,
        ctx.max_read_file_line_len,
    ) };
}

fn readFileFailure(alloc: Allocator, err: anyerror, path: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(alloc, "read_file", path, err) };
    }

    if (err == error.NotRegularFile) {
        const details = [_]tool_result_errors.Detail{
            .{ .name = "field", .value = .{ .string = "path" } },
            .{ .name = "path", .value = .{ .string = path } },
            .{ .name = "error", .value = .{ .string = @errorName(err) } },
        };
        return .{ .failure = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "read_file",
            .message = "read_file requires a regular file",
            .details = &details,
            .suggestion = "Use glob_files to inspect directory contents, then choose a regular file.",
        }) };
    }
    const details = [_]tool_result_errors.Detail{
        .{ .name = "field", .value = .{ .string = "path" } },
        .{ .name = "path", .value = .{ .string = path } },
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return .{ .failure = try tool_result_errors.toolExecutionFailureJson(alloc, .{
        .tool_name = "read_file",
        .message = "read_file failed",
        .details = &details,
        .suggestion = "Run glob_files to discover matching paths, or check the path relative to the workspace.",
    }) };
}

/// Fills `buffer` from `reader` and returns the byte count, which is less than
/// `buffer.len` only when the stream ended. `readSliceShort` keeps reading
/// until the buffer is full or the stream ends, so one call is enough.
fn readIntoBuffer(reader: *std.Io.Reader, buffer: []u8) !usize {
    return reader.readSliceShort(buffer);
}

fn isValidUtf8Prefix(tail: []const u8) bool {
    if (tail.len == 0 or tail.len > text_utils.max_incomplete_utf8_tail) return false;
    for (tail[1..]) |byte| if (byte & 0b1100_0000 != 0b1000_0000) return false;
    return switch (tail[0]) {
        0xC2...0xDF => tail.len == 1,
        0xE0 => tail.len == 1 or (tail.len == 2 and tail[1] >= 0xA0),
        0xE1...0xEC, 0xEE...0xEF => tail.len <= 2,
        0xED => tail.len == 1 or (tail.len == 2 and tail[1] <= 0x9F),
        0xF0 => tail.len == 1 or tail[1] >= 0x90,
        0xF1...0xF3 => true,
        0xF4 => tail.len == 1 or tail[1] <= 0x8F,
        else => false,
    };
}

/// Drops a trailing 1-3 byte incomplete UTF-8 sequence only when the snapshot
/// ended before EOF, rejecting byte prefixes that RFC 3629 can never complete.
fn trimIncompletePrefix(raw: []const u8, truncated: bool) []const u8 {
    if (!truncated) return raw;
    const tail_len = text_utils.incompleteUtf8Tail(raw);
    if (tail_len == 0 or !isValidUtf8Prefix(raw[raw.len - tail_len ..])) return raw;
    return raw[0 .. raw.len - tail_len];
}

/// Raw image bytes that fit the encoded tool-image attach limit.
const max_attach_image_bytes: usize = image_data.max_encoded_image_bytes / 4 * 3;

/// Attaches supported images within the absolute pixel and encoded byte
/// limits. An animated image attaches its first frame only, since some
/// providers refuse an image with more than one frame, and the history
/// would send it again with every request. Oversized, unreadable, or
/// incompletely read images return their source path and recovery guidance.
/// Non-image content uses the binary-omitted summary. `arena` holds the
/// first frame's copy until the call ends.
fn imageToolResult(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    rel: []const u8,
    file_bytes: []const u8,
    file_size: u64,
    incomplete_read: bool,
) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const mime_type = image_data.detectMediaTypeFromBytes(file_bytes) orelse return null;
    const first_frame: ?[]const u8 = switch (try image_data.stillImage(arena, file_bytes)) {
        .first_frame => |copy| copy,
        .already_still => null,
        .unreadable => return try imageNotAttached(ctx, rel, mime_type, file_size, "animated_unreadable", "the image is animated and its first frame could not be read", save_first_frame_advice),
    };
    const bytes = first_frame orelse file_bytes;
    // A read limit that cut the file short can still hold its whole first frame.
    const incomplete = incomplete_read and first_frame == null;
    const dimensions = image_data.imageDimensions(bytes);
    const encoded_len = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(bytes.len);
    if (incomplete or dimensions == null or encoded_len > image_data.max_encoded_image_bytes or
        dimensions.?.exceeds(image_data.max_single_image_dimension))
    {
        const reason_code: []const u8 = if (incomplete)
            "file_too_large"
        else if (dimensions == null)
            "dimensions_unknown"
        else if (encoded_len > image_data.max_encoded_image_bytes)
            "encoded_too_large"
        else
            "dimensions_exceed_limit";
        const reason = if (incomplete)
            "the file exceeds read_file's 10 MiB read limit"
        else if (dimensions == null)
            "the image dimensions could not be verified"
        else if (encoded_len > image_data.max_encoded_image_bytes)
            "the image exceeds the 5 MiB encoded attach limit"
        else
            "the image exceeds 8000 pixels per side";
        return try imageNotAttached(ctx, rel, mime_type, file_size, reason_code, reason, save_smaller_copy_advice);
    }
    var text: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer text.deinit();
    if (first_frame != null) {
        fmt_rt.print(&text.writer, "<path>{s}</path>\n<content>image attached ({s}, {d} bytes): the first frame only, since the image is animated</content>", .{ rel, mime_type, file_size }) catch return error.OutOfMemory;
    } else {
        fmt_rt.print(&text.writer, "<path>{s}</path>\n<content>image attached ({s}, {d} bytes)</content>", .{ rel, mime_type, file_size }) catch return error.OutOfMemory;
    }
    const encoded = try ctx.allocator.alloc(u8, encoded_len);
    errdefer ctx.allocator.free(encoded);
    _ = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(encoded, bytes);
    const owned_mime = try ctx.allocator.dupe(u8, mime_type);
    errdefer ctx.allocator.free(owned_mime);
    const images = try ctx.allocator.alloc(core_types.ToolImage, 1);
    errdefer ctx.allocator.free(images);
    images[0] = .{ .data = encoded, .mime_type = owned_mime };
    tool_dispatch.reportToolResultMemory(ctx, .{
        .model_view_covers_full_file = true,
    });
    return .{ .rich = .{
        .text = try text.toOwnedSlice(),
        .images = images,
        .is_error = false,
    } };
}

const save_smaller_copy_advice = "Use an available image tool to save a smaller copy to a new file, then read_file the copy.";
const save_first_frame_advice = "Use an available image tool to save its first frame as a PNG file, then read_file the copy.";

fn imageNotAttached(
    ctx: tool_dispatch.DispatchContext,
    rel: []const u8,
    mime_type: []const u8,
    file_size: u64,
    reason_code: []const u8,
    reason: []const u8,
    advice: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    debug_trace.logf("images", "event=read_file_image_rejected reason={s} count=1", .{reason_code});
    tool_dispatch.reportToolResultMemory(ctx, .{ .model_view_covers_full_file = false });
    return .{ .success = try fmt_rt.allocPrint(
        ctx.allocator,
        "<path>{s}</path>\n<content>image not attached: {s} ({d} bytes); {s}. {s} If no image tool is available, ask the user before installing one.</content>",
        .{ rel, mime_type, file_size, reason, advice },
    ) };
}

const LineRecord = struct {
    number: usize,
    text: []u8,
};

const ReadScan = struct {
    total_lines: usize,
    content_hash: read_tracker.ContentHash,
    display_truncated: bool,
    content_truncated: bool,
};

const LineSelectionState = struct {
    alloc: Allocator,
    input: *const Input,
    max_line_len: usize,
    records: *std.ArrayList(LineRecord),
    display_truncated: bool = false,
    content_truncated: bool = false,
    stop_display: bool = false,
    budget_bytes: usize = 0,

    fn keepLine(self: *LineSelectionState, line_number: usize, text: []const u8) !void {
        if (self.stop_display) return;
        if (line_number < self.input.start_line) return;
        if (self.records.items.len >= self.input.line_count) {
            self.display_truncated = true;
            self.stop_display = true;
            return;
        }
        const line_truncated = text.len > self.max_line_len;
        const clipped_len = if (line_truncated) text_utils.utf8BackwardBoundary(text, self.max_line_len) else text.len;
        const display_len = clipped_len + if (line_truncated) line_truncated_suffix.len else 0;
        const rendered_bytes = self.budget_bytes + renderedLineBytes(digitCount(line_number), display_len);
        if (rendered_bytes > max_model_output_bytes) {
            self.display_truncated = true;
            self.content_truncated = true;
            self.stop_display = true;
            return;
        }
        const display_text = try self.alloc.alloc(u8, display_len);
        errdefer self.alloc.free(display_text);
        @memcpy(display_text[0..clipped_len], text[0..clipped_len]);
        if (line_truncated) {
            self.display_truncated = true;
            self.content_truncated = true;
            @memcpy(display_text[clipped_len..], line_truncated_suffix);
        }
        try self.records.append(self.alloc, .{
            .number = line_number,
            .text = display_text,
        });
        self.budget_bytes = rendered_bytes;
    }
};

fn selectLinesFromContent(
    alloc: Allocator,
    content: []const u8,
    input: *const Input,
    max_line_len: usize,
    records: *std.ArrayList(LineRecord),
) !ReadScan {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(content);

    var selection = LineSelectionState{
        .alloc = alloc,
        .input = input,
        .max_line_len = max_line_len,
        .records = records,
    };
    var line_number: usize = 1;
    var total_lines: usize = 0;

    var start: usize = 0;
    while (start < content.len) : (line_number += 1) {
        const end = std.mem.findScalarPos(u8, content, start, '\n') orelse content.len;
        const line = content[start..end];
        total_lines = line_number;
        try selection.keepLine(line_number, line);
        if (end == content.len) break;
        start = end + 1;
    }

    return .{
        .total_lines = total_lines,
        .content_hash = hasher.finalResult(),
        .display_truncated = selection.display_truncated,
        .content_truncated = selection.content_truncated,
    };
}

/// Emits a version-checked `edit_range` only when the caller opted in with
/// explicit positive `start_line` and `line_count` and every requested line
/// exists and was shown in full from a complete file read.
fn selectEditRangeToken(
    canonical_path: []const u8,
    input: *const Input,
    returned_lines: usize,
    scan: ReadScan,
    snapshot_covers_full_file: bool,
) ?edit_range.Token {
    if (!input.for_edit or !snapshot_covers_full_file or scan.content_truncated) return null;
    const req_start = input.requested_start_line orelse return null;
    const req_count = input.requested_line_count orelse return null;
    if (returned_lines != req_count or req_start > scan.total_lines) return null;
    const end_line = std.math.add(usize, req_start - 1, req_count) catch return null;
    if (end_line > scan.total_lines) return null;
    return edit_range.create(canonical_path, scan.content_hash, req_start, req_count);
}

fn modelViewCoversFullFile(input: *const Input, scan: ReadScan, returned_lines: usize) bool {
    return !scan.display_truncated and input.start_line == 1 and returned_lines == scan.total_lines;
}

fn recordSuccessfulRead(
    ctx: tool_dispatch.DispatchContext,
    path: []const u8,
    stat: std.Io.File.Stat,
    content_hash: read_tracker.ContentHash,
    model_view_covers_full_file: bool,
    snapshot_covers_full_file: bool,
) tool_dispatch.DispatchError!void {
    const tracker = ctx.read_tracker orelse return;
    try tracker.record(path, .{
        .mtime_ns = stat.mtime.nanoseconds,
        .content_hash = content_hash,
        .model_view_covers_full_file = model_view_covers_full_file,
        .snapshot_covers_full_file = snapshot_covers_full_file,
    });
}

fn formatReadOutput(
    alloc: Allocator,
    rel: []const u8,
    input: *const Input,
    records: []const LineRecord,
    scan: ReadScan,
    snapshot_covers_full_file: bool,
    edit_range_text: ?[]const u8,
    max_tool_result_bytes: usize,
    max_line_len: usize,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    fmt_rt.print(&out.writer, "<path>{s}</path>\n<content>\n", .{rel}) catch return error.OutOfMemory;
    if (records.len > 0) {
        writeRecords(&out.writer, records) catch return error.OutOfMemory;
    } else if (scan.total_lines > 0 and input.start_line > scan.total_lines) {
        fmt_rt.print(&out.writer, "... [start_line {d} is beyond end of file; total lines {d}]\n", .{ input.start_line, scan.total_lines }) catch return error.OutOfMemory;
    }

    const include_sentinel = !modelViewCoversFullFile(input, scan, records.len) or !snapshot_covers_full_file;
    if (include_sentinel and (records.len > 0 or scan.display_truncated)) {
        writeTruncationSentinel(&out.writer, records.len, scan.total_lines, snapshot_covers_full_file, max_line_len) catch return error.OutOfMemory;
    }
    out.writer.writeAll("</content>") catch return error.OutOfMemory;
    if (edit_range_text) |token| {
        const suffix_len = "\n<edit_range></edit_range>".len + token.len;
        const total_len = std.math.add(usize, out.written().len, suffix_len) catch null;
        if (total_len != null and (max_tool_result_bytes == 0 or total_len.? <= max_tool_result_bytes)) {
            fmt_rt.print(&out.writer, "\n<edit_range>{s}</edit_range>", .{token}) catch return error.OutOfMemory;
        }
    }
    return try out.toOwnedSlice();
}

fn writeRecords(writer: *std.Io.Writer, records: []const LineRecord) !void {
    for (records) |record| {
        try fmt_rt.print(writer, "{d}\t", .{record.number});
        try writer.writeAll(record.text);
        try writer.writeByte('\n');
    }
}

fn writeTruncationSentinel(
    writer: *std.Io.Writer,
    shown_lines: usize,
    total_lines: usize,
    snapshot_covers_full_file: bool,
    max_line_len: usize,
) !void {
    if (!snapshot_covers_full_file) {
        try fmt_rt.print(writer, "... [showing {d} of at least {d} lines; file snapshot was capped before EOF.]\n", .{ shown_lines, total_lines });
    } else if (shown_lines < total_lines) {
        try fmt_rt.print(writer, "... [showing {d} of {d} lines; use start_line/line_count to read more.]\n", .{ shown_lines, total_lines });
    } else {
        try fmt_rt.print(writer, "... [showing {d} of {d} lines; some lines were clipped at {d} bytes.]\n", .{ shown_lines, total_lines, max_line_len });
    }
}

fn renderedLineBytes(digits: usize, text_len: usize) usize {
    return digits + 1 + text_len + 1;
}

fn freeLineRecords(alloc: Allocator, records: *std.ArrayList(LineRecord)) void {
    for (records.items) |record| alloc.free(record.text);
    records.deinit(alloc);
}

fn digitCount(value: usize) usize {
    var n = value;
    var count: usize = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}

/// Reports that read_file only observes filesystem state.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that read_file has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const read_file_dispatch_tool = tool_dispatch.Tool{
    .name = "read_file",
    .description = "Read file dispatch test fixture.",
    .model_schema = .{
        .name = "read_file",
        .description = "Read file dispatch test fixture.",
    },
    .executor_kind = .read_file,
    .activity_kind = .read,
    .permission_target_kind = .path_existing,
    .decode = decode,
    .validate = validate,
    .call = call,
    .reads_only_fn = readsOnly,
    .irreversible_fn = isIrreversible,
};

fn dispatchReadFileInWorkspace(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{ .allocator = alloc, .permission_mode = .auto, .workspace_root = workspace_root }, registry, .{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = args_json,
    });
}

fn dispatchReadFile(alloc: Allocator, args_json: []const u8) !tool_dispatch.DispatchResult {
    return dispatchReadFileInWorkspace(alloc, "", args_json);
}

fn dispatchReadFileWithTrackerInWorkspace(alloc: Allocator, workspace_root: []const u8, args_json: []const u8, tracker: *read_tracker.ReadTracker) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
        .read_tracker = tracker,
    }, registry, .{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = args_json,
    });
}

fn dispatchReadFileWithTracker(alloc: Allocator, args_json: []const u8, tracker: *read_tracker.ReadTracker) !tool_dispatch.DispatchResult {
    return dispatchReadFileWithTrackerInWorkspace(alloc, "", args_json, tracker);
}

fn tmpPath(alloc: Allocator, tmp: std.testing.TmpDir, sub_path: []const u8) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, sub_path);
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn readAbsolute(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

fn noopInputDeinit(_: *anyopaque, _: Allocator) void {}

fn validateStackInput(alloc: Allocator, input: *Input, workspace_root: []const u8) !?[]u8 {
    return validate(.{ .allocator = alloc, .workspace_root = workspace_root }, .{ .ptr = input, .deinit_fn = noopInputDeinit });
}

fn longLineText(alloc: Allocator, line_count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < line_count) : (i += 1) {
        try out.appendSlice(alloc, "x\n");
    }
    return try out.toOwnedSlice(alloc);
}

test "read_file decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"path\":\"notes.txt\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("notes.txt", input.path);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "read_file names a field it does not take and a wrong path in one refusal" {
    const alloc = std.testing.allocator;
    const fields_note = "; its fields are path, start_line, line_count, for_edit";
    for ([_][2][]const u8{
        .{ "{\"file\":\"a.txt\"}", "read_file has no field \"file\"; requires string field \"path\"" ++ fields_note },
        .{ "{\"path\":7,\"lines\":3}", "read_file has no field \"lines\"; field \"path\" must be a string" ++ fields_note },
    }) |case| {
        switch (try decode(.{ .allocator = alloc }, case[0])) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |text| {
                defer alloc.free(text);
                try std.testing.expectEqualStrings(case[1], text);
            },
        }
    }
}

test "read_file refuses a field it does not take before reading, and names its fields" {
    const alloc = std.testing.allocator;
    const fields_note = "; its fields are path, start_line, line_count, for_edit";
    for ([_][2][]const u8{
        .{ "{\"path\":\"a.txt\",\"line_cout\":1}", "read_file has no field \"line_cout\"" ++ fields_note },
        .{ "{\"path\":\"a.txt\",\"limit\":1}", "read_file has no field \"limit\"" ++ fields_note },
        .{ "{\"path\":\"a.txt\",\"line_count\":2,\"limit\":1}", "read_file has no field \"limit\"" ++ fields_note },
        .{ "{\"path\":\"a.txt\",\"offset\":5}", "read_file has no field \"offset\"" ++ fields_note },
    }) |case| {
        switch (try decode(.{ .allocator = alloc }, case[0])) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |text| {
                defer alloc.free(text);
                try std.testing.expectEqualStrings(case[1], text);
            },
        }
    }
    // A null asks for nothing, so it changes no range.
    switch (try decode(.{ .allocator = alloc }, "{\"path\":\"a.txt\",\"offset\":null,\"line_count\":3}")) {
        .input => |erased| {
            defer erased.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 3), erased.as(Input).line_count);
        },
        .failure => |text| {
            alloc.free(text);
            return error.TestUnexpectedResult;
        },
    }
}

test "read_file reads workspace-relative path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "notes");
    {
        var file = try tmp.dir.createFile(std.testing.io, "notes/today.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "hello\n");
    }
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{"notes/today.txt"});
    defer alloc.free(args);

    const result = try dispatchReadFileInWorkspace(alloc, workspace, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("<path>notes/today.txt</path>\n<content>\n1\thello\n</content>", result.body);
    try std.testing.expect(result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file keeps its per-call read on the scratch allocator" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const data = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(data);
    @memset(data, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.txt", .data = data });

    var turn_state = std.heap.ArenaAllocator.init(alloc);
    defer turn_state.deinit();
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    const before = turn_state.queryCapacity();
    const result = try tool_dispatch.dispatchToolCall(.{
        .allocator = turn_state.allocator(),
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
    }, registry, .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"big.txt\"}" });
    try std.testing.expectEqual(.success, result.status);
    // The 128 KiB file is read in the call's scratch; the turn keeps only the result text.
    try std.testing.expect(turn_state.queryCapacity() - before < 64 * 1024);
}

fn checkReadFileAllocationFailures(gpa: Allocator, workspace: []const u8) !void {
    var input: Input = .{ .path = @constCast("notes.txt") };
    const result = try call(
        .{ .allocator = gpa, .scratch_allocator = gpa, .workspace_root = workspace },
        .{ .ptr = &input, .deinit_fn = noopInputDeinit },
    );
    defer result.deinit(gpa);
    try std.testing.expect(result == .success);
}

test "out of memory while showing the read path relative to the workspace is returned, never the absolute path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // The file is empty so the call's arena holds no spare room when the path
    // is made relative: with content, the arena serves that allocation from
    // the block it took for the content, and no failure reaches it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "" });
    try testing_allocator.expectEachAllocationFailureReturned(checkReadFileAllocationFailures, .{workspace});
}

test "read_file external absolute path preserves absolute display" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    {
        var file = try tmp.dir.createFile(std.testing.io, "external.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "outside\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external.txt");
    defer alloc.free(external);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{external});
    defer alloc.free(args);

    const result = try dispatchReadFileInWorkspace(alloc, workspace, args);
    defer result.deinit(std.testing.allocator);

    const expected = try alloc.print("<path>{s}</path>\n<content>\n1\toutside\n</content>", .{external});
    defer alloc.free(expected);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file access denial returns structured recovery" {
    const alloc = std.testing.allocator;
    const result = try readFileFailure(alloc, error.AccessDenied, "/tmp/blocked/read.txt");
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(body));
            try std.testing.expect(std.mem.find(u8, body, "\"tool_name\":\"read_file\"") != null);
            try std.testing.expect(std.mem.find(u8, body, "/tmp/blocked/read.txt") != null);
            try std.testing.expect(std.mem.find(u8, body, "AccessDenied") != null);
            try std.testing.expect(std.mem.find(u8, body, "symlink") != null);
        },
        .success => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
    }
}

test "read_file non-regular paths return structured recovery" {
    const alloc = std.testing.allocator;
    const result = try readFileFailure(alloc, error.NotRegularFile, "/tmp/search-pipe");
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(body));
            try std.testing.expect(std.mem.find(u8, body, "read_file requires a regular file") != null);
            try std.testing.expect(std.mem.find(u8, body, "NotRegularFile") != null);
            try std.testing.expect(std.mem.find(u8, body, "glob_files") != null);
        },
        .success => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
    }
}

test "read_file validation keeps active path-only surface" {
    const alloc = std.testing.allocator;
    var input = Input{ .path = try alloc.dupe(u8, " /tmp/report.PDF ") };
    defer input.deinit(alloc);

    try std.testing.expect((try validateStackInput(alloc, &input, "/tmp/workspace")) == null);
    try std.testing.expectEqualStrings("/tmp/report.PDF", input.path);
}

test "read_file trims leading and trailing whitespace" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "hello\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"  {s}  \"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n1\thello\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file honors line range fields and uses active output shape" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\nthree\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\",\"start_line\":2,\"line_count\":2}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n2\ttwo\n3\tthree\n... [showing 2 of 3 lines; use start_line/line_count to read more.]\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file reads line_count 0 with the default count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\nthree\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\",\"start_line\":1,\"line_count\":0}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n1\tone\n2\ttwo\n3\tthree\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file reads start_line 0 from the first line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\nthree\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\",\"start_line\":0,\"line_count\":2}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n1\tone\n2\ttwo\n... [showing 2 of 3 lines; use start_line/line_count to read more.]\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file rejects a negative line_count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\",\"line_count\":-1}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "read_file field \"line_count\" must be a positive integer") != null);
}

test "read_file omits binary content using active success output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "binary.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "hello\x00world\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "binary.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "binary or non-utf8 file omitted") != null);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

const test_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

fn writeTestImage(dir: std.Io.Dir, name: []const u8, base64: []const u8) !void {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(base64);
    const bytes = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(bytes);
    try decoder.decode(bytes, base64);
    var file = try dir.createFile(std.testing.io, name, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

test "read_file attaches a png image to the tool result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(tmp.dir, "pixel.png", test_png_base64);
    const path = try tmpPath(std.testing.allocator, tmp, "pixel.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/png") != null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    try std.testing.expectEqualStrings(test_png_base64, result.images[0].data);
    try std.testing.expect(result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file attaches only the first frame of an animated gif" {
    const alloc = std.testing.allocator;
    const screen = "GIF89a\x01\x00\x01\x00\xf0\x00\x00\xff\x00\x00\x00\x00\xff";
    const loop = "\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00";
    const delay = "\x21\xf9\x04\x04\x32\x00\x00\x00";
    const red = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00";
    const blue = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00";
    const animated = screen ++ loop ++ delay ++ red ++ delay ++ blue ++ "\x3b";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bug.gif", .data = animated });
    const path = try tmpPath(alloc, tmp, "bug.gif");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);

    const result = try dispatchReadFile(alloc, args);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/gif, 85 bytes): the first frame only, since the image is animated") != null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/gif", result.images[0].mime_type);
    var sent: [64]u8 = undefined;
    const sent_len = try std.base64.standard.Decoder.calcSizeForSlice(result.images[0].data);
    try std.base64.standard.Decoder.decode(sent[0..sent_len], result.images[0].data);
    try std.testing.expectEqualSlices(u8, screen ++ delay ++ red ++ "\x3b", sent[0..sent_len]);
}

test "read_file explains an animated image whose first frame it cannot read" {
    const alloc = std.testing.allocator;
    // An extended WebP with the animation flag and no frame.
    const webp = "RIFF\x16\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x01\x00\x00";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "broken.webp", .data = webp });
    const path = try tmpPath(alloc, tmp, "broken.webp");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);

    const result = try dispatchReadFile(alloc, args);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image not attached: image/webp (30 bytes); the image is animated and its first frame could not be read. Use an available image tool to save its first frame as a PNG file") != null);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
}

test "read_file detects images by magic bytes regardless of extension" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestImage(tmp.dir, "pixel.bin", test_png_base64);
    const path = try tmpPath(std.testing.allocator, tmp, "pixel.bin");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
}

test "read_file reports images over the attach limit without pixels" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "big.png", .{});
        defer file.close(io_mod.getIo());
        const header = "\x89PNG\r\n\x1a\n".*;
        try file.writeStreamingAll(io_mod.getIo(), &header);
        var remaining: usize = max_attach_image_bytes + 1 - header.len;
        var filler: [8192]u8 = @splat(0xAB);
        while (remaining > 0) {
            const chunk = @min(remaining, filler.len);
            try file.writeStreamingAll(io_mod.getIo(), filler[0..chunk]);
            remaining -= chunk;
        }
    }
    const path = try tmpPath(std.testing.allocator, tmp, "big.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image not attached") != null);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

fn writeTestPngHeader(dir: std.Io.Dir, name: []const u8, width: u32, height: u32) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = &image_data.testPngHeader(width, height) });
}

test "read_file attaches a PNG within the single request limit unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPngHeader(tmp.dir, "frame.png", 3420, 2224);
    const path = try tmpPath(std.testing.allocator, tmp, "frame.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/png") != null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
}

test "read_file attaches a JPEG that fits the single request limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "photo.jpg", .data = &image_data.testJpeg(4032, 3024) });
    const path = try tmpPath(std.testing.allocator, tmp, "photo.jpg");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/jpeg") != null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqual(@as(?image_data.Dimensions, .{ .width = 4032, .height = 3024 }), image_data.encodedImageDimensions(result.images[0].data));
    try std.testing.expect(result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file keeps a byte-oversized PNG at its source path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = try png_downscale.testSolidGrayPng(alloc, 2400, 8, 128);
    defer alloc.free(png);
    const padded = try png_downscale.testPaddedPng(alloc, png, image_data.max_encoded_image_bytes);
    defer alloc.free(padded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "padded.png", .data = padded });
    const path = try tmpPath(alloc, tmp, "padded.png");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);

    const result = try dispatchReadFile(alloc, args);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image exceeds the 5 MiB encoded attach limit") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "<path>") != null);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file attaches an image exactly at the model pixel limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPngHeader(tmp.dir, "edge.png", image_data.max_single_image_dimension, image_data.max_single_image_dimension);
    const path = try tmpPath(std.testing.allocator, tmp, "edge.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/png") != null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
}

test "read_file gives an actionable path for an image over 8000 pixels" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestPngHeader(tmp.dir, "huge.png", 8001, 1);
    const path = try tmpPath(std.testing.allocator, tmp, "huge.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);
    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image exceeds 8000 pixels per side") != null);
    try std.testing.expect(std.mem.find(u8, result.body, path) != null);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
}

test "read_file traces rejected oversized image with explicit reason and count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(std.testing.allocator, tmp, ".");
    defer std.testing.allocator.free(root);
    const trace_path = try std.testing.allocator.print("{s}/trace.log", .{root});
    defer std.testing.allocator.free(trace_path);
    try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "images");
    defer debug_trace.resetForTest();
    try writeTestPngHeader(tmp.dir, "huge.png", 8001, 1);
    const path = try tmpPath(std.testing.allocator, tmp, "huge.png");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);
    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);
    debug_trace.shutdown();
    var trace_file = try tmp.dir.openFile(std.testing.io, "trace.log", .{});
    defer trace_file.close(std.testing.io);
    const bytes = try io_mod.readFileToEnd(std.testing.allocator, &trace_file, 64 * 1024);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "[images]") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "reason=dimensions_exceed_limit") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "count=1") != null);
}

test "read_file reports start_line beyond file length" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\n");
    }
    const path = try tmpPath(std.testing.allocator, tmp, "file.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\",\"start_line\":5}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n... [start_line 5 is beyond end of file; total lines 2]\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file reports empty file as success" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "empty.txt", .{});
        defer file.close(io_mod.getIo());
    }
    const path = try tmpPath(std.testing.allocator, tmp, "empty.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    const expected = try std.testing.allocator.print("<path>{s}</path>\n<content>\n</content>", .{path});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "read_file reports capped snapshots for oversized text files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try std.testing.allocator.alloc(u8, max_snapshot_file_bytes + 1);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    {
        var file = try tmp.dir.createFile(std.testing.io, "large.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), bytes);
    }
    const path = try tmpPath(std.testing.allocator, tmp, "large.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "file snapshot was capped before EOF") != null);
}

test "read_file sparse oversized files use active byte cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "too-large.txt", .{});
        defer file.close(io_mod.getIo());
        try file.setLength(io_mod.getIo(), max_snapshot_file_bytes + 1);
    }
    const path = try tmpPath(std.testing.allocator, tmp, "too-large.txt");
    defer std.testing.allocator.free(path);
    const args = try std.testing.allocator.print("{{\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(args);

    const result = try dispatchReadFile(std.testing.allocator, args);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "binary or non-utf8 file omitted") != null);
}

test "read_file materializes ENOENT like active tool error output" {
    const result = try dispatchReadFile(std.testing.allocator, "{\"path\":\"/tmp/fx-core-read-file-missing\"}");
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "\"type\":\"tool_execution_failed\"") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "\"tool_name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "\"error\":\"FileNotFound\"") != null);
}

test "read_file classifiers are read-only and reversible" {
    const input = try std.testing.allocator.create(Input);
    input.* = .{ .path = try std.testing.allocator.dupe(u8, "/tmp/file.txt") };
    const erased = tool_dispatch.ToolInput{ .ptr = input, .deinit_fn = inputDeinit };
    defer erased.deinit(std.testing.allocator);

    try std.testing.expect(readsOnly(erased));
    try std.testing.expect(!isIrreversible(erased));
}

test "read_file records display-truncated reads with complete snapshot when possible" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try alloc.alloc(u8, max_model_output_bytes + 128);
    defer alloc.free(content);
    @memset(content, 'a');
    {
        var file = try tmp.dir.createFile(std.testing.io, "between-caps.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    const path = try tmpPath(alloc, tmp, "between-caps.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, line_truncated_suffix) != null);
    const record = tracker.lookup(path).?;
    try std.testing.expect(!record.model_view_covers_full_file);
    try std.testing.expect(record.snapshot_covers_full_file);
    try std.testing.expectEqualSlices(u8, &read_tracker.contentHash(content), &record.content_hash);
}

test "read_file records full coverage for files within both caps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "one\ntwo\n";
    {
        var file = try tmp.dir.createFile(std.testing.io, "small.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    const path = try tmpPath(alloc, tmp, "small.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    const record = tracker.lookup(path).?;
    try std.testing.expect(record.model_view_covers_full_file);
    try std.testing.expect(record.snapshot_covers_full_file);
    try std.testing.expectEqualSlices(u8, &read_tracker.contentHash(content), &record.content_hash);
}

test "read_file display budget counts unpadded line number digits" {
    const alloc = std.testing.allocator;
    var records: std.ArrayList(LineRecord) = .empty;
    defer freeLineRecords(alloc, &records);
    const input = Input{ .path = &.{}, .start_line = 1, .line_count = max_line_count };
    var selection = LineSelectionState{
        .alloc = alloc,
        .input = &input,
        .max_line_len = max_model_output_bytes,
        .records = &records,
    };

    try selection.keepLine(9, "aa");
    try std.testing.expect(!selection.display_truncated);
    try std.testing.expectEqual(renderedLineBytes(1, "aa".len), selection.budget_bytes);

    try selection.keepLine(10, "bbb");
    try std.testing.expect(!selection.display_truncated);
    try std.testing.expectEqual(renderedLineBytes(1, "aa".len) + renderedLineBytes(2, "bbb".len), selection.budget_bytes);
}

test "read_file records full-file hash for successful full read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\n");
    }
    const path = try tmpPath(alloc, tmp, "file.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    const record = tracker.lookup(path).?;
    try std.testing.expect(record.model_view_covers_full_file);
    try std.testing.expect(record.snapshot_covers_full_file);
    try std.testing.expectEqualSlices(u8, &read_tracker.contentHash("one\ntwo\n"), &record.content_hash);
}

test "read_file line range fields narrow model view but preserve full snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\ntwo\nthree\n");
    }
    const path = try tmpPath(alloc, tmp, "file.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\",\"start_line\":2,\"line_count\":1}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    const record = tracker.lookup(path).?;
    try std.testing.expect(!record.model_view_covers_full_file);
    try std.testing.expect(record.snapshot_covers_full_file);
    try std.testing.expectEqualSlices(u8, &read_tracker.contentHash("one\ntwo\nthree\n"), &record.content_hash);
}

test "read_file records capped default reads as truncated model view" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try longLineText(alloc, tool_dispatch.default_read_file_lines + 1);
    defer alloc.free(content);
    {
        var file = try tmp.dir.createFile(std.testing.io, "long.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    const path = try tmpPath(alloc, tmp, "long.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(!tracker.lookup(path).?.model_view_covers_full_file);
    try std.testing.expect(tracker.lookup(path).?.snapshot_covers_full_file);
}

test "read_file records exact default cap as full" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var content_buf: std.ArrayList(u8) = .empty;
    defer content_buf.deinit(alloc);
    var i: usize = 0;
    while (i < tool_dispatch.default_read_file_lines) : (i += 1) {
        if (i != 0) try content_buf.append(alloc, '\n');
        try content_buf.append(alloc, 'x');
    }
    const content = content_buf.items;
    {
        var file = try tmp.dir.createFile(std.testing.io, "exact.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    const path = try tmpPath(alloc, tmp, "exact.txt");
    defer alloc.free(path);
    const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(tracker.lookup(path).?.model_view_covers_full_file);
    try std.testing.expect(tracker.lookup(path).?.snapshot_covers_full_file);
}

test "read_file preserves complete snapshot for truncated model view" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try longLineText(alloc, tool_dispatch.default_read_file_lines + 1);
    defer alloc.free(content);
    {
        var file = try tmp.dir.createFile(std.testing.io, "long.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    const path = try tmpPath(alloc, tmp, "long.txt");
    defer alloc.free(path);
    const read_args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(read_args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    const read_result = try dispatchReadFileWithTracker(alloc, read_args, &tracker);
    defer read_result.deinit(alloc);
    try std.testing.expectEqual(.success, read_result.status);
    try std.testing.expect(!tracker.lookup(path).?.model_view_covers_full_file);
    try std.testing.expect(tracker.lookup(path).?.snapshot_covers_full_file);

    const after = try readAbsolute(alloc, path);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(content, after);
}

test "read_file records empty and beyond-end successes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var empty = try tmp.dir.createFile(std.testing.io, "empty.txt", .{});
        defer empty.close(io_mod.getIo());
        var file = try tmp.dir.createFile(std.testing.io, "file.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "one\n");
    }
    const empty_path = try tmpPath(alloc, tmp, "empty.txt");
    defer alloc.free(empty_path);
    const file_path = try tmpPath(alloc, tmp, "file.txt");
    defer alloc.free(file_path);
    const empty_args = try alloc.print("{{\"path\":\"{s}\"}}", .{empty_path});
    defer alloc.free(empty_args);
    const beyond_args = try alloc.print("{{\"path\":\"{s}\",\"start_line\":5}}", .{file_path});
    defer alloc.free(beyond_args);
    var tracker = read_tracker.ReadTracker.init(alloc);
    defer tracker.deinit();

    var empty_result = try dispatchReadFileWithTracker(alloc, empty_args, &tracker);
    defer empty_result.deinit(alloc);
    var beyond_result = try dispatchReadFileWithTracker(alloc, beyond_args, &tracker);
    defer beyond_result.deinit(alloc);

    try std.testing.expectEqual(.success, empty_result.status);
    try std.testing.expectEqual(.success, beyond_result.status);
    const empty_record = tracker.lookup(empty_path).?;
    try std.testing.expect(empty_record.model_view_covers_full_file);
    try std.testing.expect(empty_record.snapshot_covers_full_file);
    try std.testing.expectEqualSlices(u8, &read_tracker.contentHash(""), &empty_record.content_hash);
    const beyond_record = tracker.lookup(file_path).?;
    try std.testing.expect(!beyond_record.model_view_covers_full_file);
    try std.testing.expect(beyond_record.snapshot_covers_full_file);
}

test "read_file for_edit emits a verified edit_range only for fully shown requested text lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "alpha\nbeta\ngamma\ndelta\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample.txt", .data = content });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "binary.bin", .data = "abc\x00def" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "long.txt", .data = "short\n0123456789abcdef\n" });
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const canonical = try tmpPath(alloc, tmp, "sample.txt");
    defer alloc.free(canonical);

    // Invalid for_edit type is rejected at decode.
    switch (try decode(.{ .allocator = alloc }, "{\"path\":\"sample.txt\",\"for_edit\":\"yes\"}")) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |reason| {
            defer alloc.free(reason);
            try std.testing.expectEqualStrings("read_file field \"for_edit\" must be a boolean", reason);
        },
    }

    // Default (for_edit omitted or false) does not emit edit_range.
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"sample.txt\",\"start_line\":2,\"line_count\":2,\"for_edit\":false}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "<edit_range>") == null);
    }

    // Valid sub-range with for_edit=true emits a verifiable token bound to canonical path and full hash.
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"sample.txt\",\"start_line\":2,\"line_count\":2,\"for_edit\":true}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        const open = std.mem.find(u8, res.body, "\n<edit_range>") orelse return error.TestUnexpectedResult;
        const close = std.mem.find(u8, res.body[open..], "</edit_range>") orelse return error.TestUnexpectedResult;
        const raw_token = res.body[open + "\n<edit_range>".len .. open + close];
        const token = edit_range.parse(raw_token) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), token.start_line);
        try std.testing.expectEqual(@as(usize, 2), token.line_count);
        try std.testing.expect(edit_range.verify(token, canonical, read_tracker.contentHash(content)));
        try std.testing.expect(!edit_range.verify(token, "/other/sample.txt", read_tracker.contentHash(content)));
    }

    // Out-of-bounds, past-EOF, missing/zero range args, empty, and binary reads omit edit_range.
    for ([_][]const u8{
        "{\"path\":\"sample.txt\",\"start_line\":9,\"line_count\":2,\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"start_line\":3,\"line_count\":5,\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"start_line\":1,\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"line_count\":2,\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"start_line\":0,\"line_count\":2,\"for_edit\":true}",
        "{\"path\":\"sample.txt\",\"start_line\":1,\"line_count\":0,\"for_edit\":true}",
        "{\"path\":\"empty.txt\",\"start_line\":1,\"line_count\":1,\"for_edit\":true}",
        "{\"path\":\"binary.bin\",\"start_line\":1,\"line_count\":1,\"for_edit\":true}",
    }) |args| {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, args);
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "<edit_range>") == null);
    }

    // Line-length truncation, line-count cap truncation, and tool-result-byte cap all omit edit_range.
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    const CapCase = struct {
        args: []const u8,
        max_line_len: usize = tool_dispatch.default_max_read_file_line_len,
        max_lines: usize = tool_dispatch.default_max_read_file_lines,
        max_result_bytes: usize = 64 * 1024,
    };
    for ([_]CapCase{
        .{ .args = "{\"path\":\"long.txt\",\"start_line\":1,\"line_count\":2,\"for_edit\":true}", .max_line_len = 8 },
        .{ .args = "{\"path\":\"sample.txt\",\"start_line\":1,\"line_count\":3,\"for_edit\":true}", .max_lines = 2 },
        .{ .args = "{\"path\":\"sample.txt\",\"start_line\":1,\"line_count\":2,\"for_edit\":true}", .max_result_bytes = 80 },
    }) |case| {
        const res = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_read_file_line_len = case.max_line_len,
            .max_read_file_lines = case.max_lines,
            .max_tool_result_bytes = case.max_result_bytes,
        }, registry, .{
            .id = "c_cap",
            .name = "read_file",
            .arguments_json = case.args,
        });
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "<edit_range>") == null);
    }
}

test "read_file keeps default 400-line read while allowing explicit line_count up to 1000" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try longLineText(alloc, 1050);
    defer alloc.free(content);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "many.txt", .data = content });
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    const Case = struct {
        args: []const u8,
        max_lines: usize = tool_dispatch.default_max_read_file_lines,
        expected_footer: []const u8,
    };
    for ([_]Case{
        .{ .args = "{\"path\":\"many.txt\"}", .expected_footer = "... [showing 400 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
        .{ .args = "{\"path\":\"many.txt\",\"line_count\":0}", .expected_footer = "... [showing 400 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
        .{ .args = "{\"path\":\"many.txt\",\"line_count\":1000}", .expected_footer = "... [showing 1000 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
        .{ .args = "{\"path\":\"many.txt\",\"line_count\":1500}", .expected_footer = "... [showing 1000 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
        .{ .args = "{\"path\":\"many.txt\",\"line_count\":750}", .max_lines = 500, .expected_footer = "... [showing 500 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
        .{ .args = "{\"path\":\"many.txt\",\"line_count\":10}", .max_lines = 0, .expected_footer = "... [showing 0 of 1050 lines; use start_line/line_count to read more.]\n</content>" },
    }) |case| {
        const res = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_read_file_lines = case.max_lines,
        }, registry, .{
            .id = "c_lines",
            .name = "read_file",
            .arguments_json = case.args,
        });
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        const start = std.mem.find(u8, res.body, "... [") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.expected_footer, res.body[start..]);
    }

    const edit_res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"many.txt\",\"start_line\":1,\"line_count\":1000,\"for_edit\":true}");
    defer edit_res.deinit(alloc);
    try std.testing.expectEqual(.success, edit_res.status);
    try std.testing.expect(std.mem.find(u8, edit_res.body, "\n<edit_range>") != null);
}

test "read_file clips 2-, 3-, and 4-byte UTF-8 lines on codepoint boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const Case = struct { ascii_len: usize, rune: []const u8 };
    const cases = [_]Case{
        .{ .ascii_len = 1999, .rune = "é" },
        .{ .ascii_len = 1998, .rune = "界" },
        .{ .ascii_len = 1999, .rune = "界" },
        .{ .ascii_len = 1997, .rune = "𐐀" },
        .{ .ascii_len = 1999, .rune = "𐐀" },
    };
    for (cases) |case| {
        var buf: [2008]u8 = undefined;
        @memset(buf[0..case.ascii_len], 'a');
        @memcpy(buf[case.ascii_len..][0..case.rune.len], case.rune);
        buf[case.ascii_len + case.rune.len] = '\n';
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip.txt", .data = buf[0 .. case.ascii_len + case.rune.len + 1] });

        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"clip.txt\"}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(text_utils.isModelSafeText(res.body));
        try std.testing.expect(std.mem.find(u8, res.body, "binary or non-utf8") == null);
        try std.testing.expect(std.mem.find(u8, res.body, case.rune) == null);
        const expected_line = try std.mem.concat(alloc, u8, &.{ "\n1\t", buf[0..case.ascii_len], line_truncated_suffix, "\n" });
        defer alloc.free(expected_line);
        try std.testing.expect(std.mem.find(u8, res.body, expected_line) != null);
        try std.testing.expect(!res.tool_result_memory.?.model_view_covers_full_file.?);
    }

    // Exact 2000-byte fit preserves the multibyte character without clipping.
    var exact: [2001]u8 = undefined;
    @memset(exact[0..1998], 'a');
    @memcpy(exact[1998..2000], "é");
    exact[2000] = '\n';
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "exact_utf8.txt", .data = &exact });
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"exact_utf8.txt\"}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, line_truncated_suffix) == null);
        try std.testing.expect(std.mem.find(u8, res.body, "é\n</content>") != null);
        try std.testing.expect(res.tool_result_memory.?.model_view_covers_full_file.?);
    }

    // max_line_len == 0 or narrower than the first codepoint clips to 0 bytes safely.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "smp.txt", .data = "𐐀\n" });
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    for ([_]usize{ 0, 2 }) |limit| {
        const res = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_read_file_line_len = limit,
        }, registry, .{ .id = "c_tiny", .name = "read_file", .arguments_json = "{\"path\":\"smp.txt\"}" });
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(text_utils.isModelSafeText(res.body));
        try std.testing.expect(std.mem.find(u8, res.body, "\n1\t" ++ line_truncated_suffix ++ "\n") != null);
    }
}

test "read_file trims valid incomplete UTF-8 at 10 MiB prefix and rejects invalid tails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const bytes = try alloc.alloc(u8, max_snapshot_file_bytes + 4);
    defer alloc.free(bytes);
    @memset(bytes, 'a');
    @memcpy(bytes[0..5], "head\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big.txt", .data = bytes });

    var rw = try tmp.dir.openFile(io_mod.getIo(), "big.txt", .{ .mode = .read_write });
    defer rw.close(io_mod.getIo());
    const reset = "aaaaaaaa";

    const ValidSplit = struct { tail_inside: []const u8, rest: []const u8 };
    for ([_]ValidSplit{
        .{ .tail_inside = "\xc3", .rest = "\xa9" },
        .{ .tail_inside = "\xe2", .rest = "\x82\xac" },
        .{ .tail_inside = "\xe2\x82", .rest = "\xac" },
        .{ .tail_inside = "\xf0", .rest = "\x90\x90\x80" },
        .{ .tail_inside = "\xf0\x90", .rest = "\x90\x80" },
        .{ .tail_inside = "\xf0\x90\x90", .rest = "\x80" },
    }) |case| {
        try rw.writePositionalAll(io_mod.getIo(), reset, max_snapshot_file_bytes - 4);
        try rw.writePositionalAll(io_mod.getIo(), case.tail_inside, max_snapshot_file_bytes - case.tail_inside.len);
        try rw.writePositionalAll(io_mod.getIo(), case.rest, max_snapshot_file_bytes);

        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"big.txt\",\"start_line\":1,\"line_count\":1}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(text_utils.isModelSafeText(res.body));
        try std.testing.expect(std.mem.find(u8, res.body, "binary or non-utf8") == null);
        try std.testing.expect(std.mem.find(u8, res.body, "\n1\thead\n") != null);
        try std.testing.expect(std.mem.find(u8, res.body, "file snapshot was capped before EOF") != null);
    }

    // RFC 3629 impossible-to-complete tails at the exact 10 MiB boundary must be rejected.
    for ([_][]const u8{
        "\xc0",
        "\xc1",
        "\xf5",
        "\xf6",
        "\xf7",
        "\xe0\x80",
        "\xe0\x9f",
        "\xed\xa0",
        "\xed\xbf",
        "\xf0\x80",
        "\xf0\x8f",
        "\xf4\x90",
        "\xf4\xbf",
        "\x80",
    }) |bad_tail| {
        try rw.writePositionalAll(io_mod.getIo(), reset, max_snapshot_file_bytes - 4);
        try rw.writePositionalAll(io_mod.getIo(), bad_tail, max_snapshot_file_bytes - bad_tail.len);
        try rw.writePositionalAll(io_mod.getIo(), "\x80\x80\x80", max_snapshot_file_bytes);

        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"big.txt\",\"start_line\":1,\"line_count\":1}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "binary or non-utf8 file omitted") != null);
    }

    // Interior invalid UTF-8 is still rejected even when the 10 MiB boundary splits a valid rune.
    try rw.writePositionalAll(io_mod.getIo(), reset, max_snapshot_file_bytes - 4);
    try rw.writePositionalAll(io_mod.getIo(), "\xc3\xa9", max_snapshot_file_bytes - 1);
    try rw.writePositionalAll(io_mod.getIo(), "\xff", 10);
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"big.txt\",\"start_line\":1,\"line_count\":1}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "binary or non-utf8 file omitted") != null);
    }

    // Unclipped file ending in an incomplete UTF-8 sequence must stay rejected.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "unclipped.txt", .data = "ab\xc3" });
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"unclipped.txt\"}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "binary or non-utf8 file omitted") != null);
    }
}

test "read_file prints truthful clipped footer when all lines are shown and preserves for_edit and paging" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const data = text_utils.repeat("a", 2500) ++ "\nend\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "clip2.txt", .data = data });

    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"clip2.txt\"}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "use start_line/line_count") == null);
        try std.testing.expect(std.mem.endsWith(u8, res.body, "... [showing 2 of 2 lines; some lines were clipped at 2000 bytes.]\n</content>"));
        try std.testing.expect(!res.tool_result_memory.?.model_view_covers_full_file.?);
    }
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"clip2.txt\",\"start_line\":1,\"line_count\":2,\"for_edit\":true}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "<edit_range>") == null);
    }
    {
        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"clip2.txt\",\"start_line\":1,\"line_count\":1}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.endsWith(u8, res.body, "... [showing 1 of 2 lines; use start_line/line_count to read more.]\n</content>"));
    }

    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    const custom = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_read_file_line_len = 80,
    }, registry, .{ .id = "c_80", .name = "read_file", .arguments_json = "{\"path\":\"clip2.txt\"}" });
    defer custom.deinit(alloc);
    try std.testing.expectEqual(.success, custom.status);
    try std.testing.expect(std.mem.endsWith(u8, custom.body, "... [showing 2 of 2 lines; some lines were clipped at 80 bytes.]\n</content>"));
}

test "read_file omits padding spaces before tab for multi-digit line numbers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    for ([_]usize{ 12, 100 }) |count| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (1..count + 1) |i| try out.writer.print("L{d}\n", .{i});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lines.txt", .data = out.written() });

        const res = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"lines.txt\"}");
        defer res.deinit(alloc);
        try std.testing.expectEqual(.success, res.status);
        try std.testing.expect(std.mem.find(u8, res.body, "\n1\tL1\n") != null);
        try std.testing.expect(std.mem.find(u8, res.body, "\n9\tL9\n") != null);
        try std.testing.expect(std.mem.find(u8, res.body, "\n10\tL10\n") != null);
        try std.testing.expect(std.mem.find(u8, res.body, " \t") == null);
        if (count == 100) {
            try std.testing.expect(std.mem.find(u8, res.body, "\n99\tL99\n") != null);
            try std.testing.expect(std.mem.find(u8, res.body, "\n100\tL100\n") != null);
        }
    }
}

fn canCompleteSingleUtf8(prefix: []const u8) bool {
    const seq_len = std.unicode.utf8ByteSequenceLength(prefix[0]) catch return false;
    if (seq_len <= prefix.len) return false;
    var buf: [4]u8 = undefined;
    @memcpy(buf[0..prefix.len], prefix);
    if (prefix.len == 1) {
        for (0x80..0xC0) |b1| {
            buf[1] = @intCast(b1);
            buf[2] = 0x80;
            buf[3] = 0x80;
            if (std.unicode.utf8ValidateSlice(buf[0..seq_len])) return true;
        }
        return false;
    }
    buf[2] = 0x80;
    buf[3] = 0x80;
    return std.unicode.utf8ValidateSlice(buf[0..seq_len]);
}

test "trimIncompletePrefix matches RFC 3629 extendability for all 1- and 2-byte tails and short reads" {
    for (0..256) |b0| {
        const s = [_]u8{@intCast(b0)};
        const expected = canCompleteSingleUtf8(&s);
        try std.testing.expectEqual(expected, isValidUtf8Prefix(&s));
        const input = [_]u8{ 'a', @intCast(b0) };
        try std.testing.expectEqual(@as(usize, if (expected) 1 else 2), trimIncompletePrefix(&input, true).len);
        try std.testing.expectEqual(@as(usize, 2), trimIncompletePrefix(&input, false).len);
    }
    for (0..256) |b0| {
        for (0..256) |b1| {
            const s = [_]u8{ @intCast(b0), @intCast(b1) };
            try std.testing.expectEqual(canCompleteSingleUtf8(&s), isValidUtf8Prefix(&s));
        }
    }
    try std.testing.expectEqualStrings("a", trimIncompletePrefix("a\xf0\x90\x80", true));
    try std.testing.expectEqualStrings("a\xf0\x80\x80", trimIncompletePrefix("a\xf0\x80\x80", true));
    try std.testing.expectEqualStrings("a\xf4\x90\x80", trimIncompletePrefix("a\xf4\x90\x80", true));
    try std.testing.expectEqualStrings("ab", trimIncompletePrefix("ab\xc3", true));
    try std.testing.expectEqualStrings("ab\xc3", trimIncompletePrefix("ab\xc3", false));
    try std.testing.expectEqualStrings("", trimIncompletePrefix("\xc3", true));
    try std.testing.expectEqualStrings("", trimIncompletePrefix("", true));
}

const read_file_clip_format_buffer_bytes: usize = 512;

fn fuzzReadFileClipFormat(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var raw_buf: [read_file_clip_format_buffer_bytes]u8 = undefined;
    const raw = raw_buf[0..smith.slice(&raw_buf)];
    const truncated = smith.value(bool);
    const start_line: usize = smith.valueRangeAtMost(u8, 1, 8);
    const line_count: usize = smith.valueRangeAtMost(u8, 0, 24);
    const max_line_len: usize = smith.valueRangeAtMost(u8, 0, 64);

    const trimmed = trimIncompletePrefix(raw, truncated);
    try std.testing.expect(trimmed.len <= raw.len);
    try std.testing.expect(raw.len - trimmed.len <= text_utils.max_incomplete_utf8_tail);
    if (!truncated) try std.testing.expectEqual(raw.len, trimmed.len);
    if (text_utils.isModelSafeText(raw)) try std.testing.expectEqual(raw.len, trimmed.len);
    if (trimmed.len < raw.len) try std.testing.expect(isValidUtf8Prefix(raw[trimmed.len..]));
    if (!text_utils.isModelSafeText(trimmed)) return;

    const input: Input = .{
        .path = @constCast("fuzz.txt"),
        .start_line = start_line,
        .line_count = line_count,
    };
    var records: std.ArrayList(LineRecord) = .empty;
    defer freeLineRecords(alloc, &records);
    const scan = try selectLinesFromContent(alloc, trimmed, &input, max_line_len, &records);

    var expected_record_bytes: usize = 0;
    for (records.items) |record| {
        expected_record_bytes += renderedLineBytes(digitCount(record.number), record.text.len);
        try std.testing.expect(text_utils.isModelSafeText(record.text));
        try std.testing.expect(std.mem.findScalar(u8, record.text, '\n') == null);
        if (std.mem.endsWith(u8, record.text, line_truncated_suffix)) {
            const prefix = record.text[0 .. record.text.len - line_truncated_suffix.len];
            try std.testing.expect(prefix.len <= max_line_len);
        }
    }
    try std.testing.expect(expected_record_bytes <= max_model_output_bytes);

    var rendered_records: std.Io.Writer.Allocating = .init(alloc);
    defer rendered_records.deinit();
    try writeRecords(&rendered_records.writer, records.items);
    try std.testing.expectEqual(expected_record_bytes, rendered_records.written().len);

    var rec_it = std.mem.splitScalar(u8, rendered_records.written(), '\n');
    while (rec_it.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.findScalar(u8, line, '\t') orelse return error.TestUnexpectedResult;
        try std.testing.expect(tab > 0);
        for (line[0..tab]) |ch| try std.testing.expect(std.ascii.isDigit(ch));
    }

    const snapshot_covers_full_file = !truncated;
    const output = try formatReadOutput(
        alloc,
        "fuzz.txt",
        &input,
        records.items,
        scan,
        snapshot_covers_full_file,
        null,
        0,
        max_line_len,
    );
    defer alloc.free(output);
    try std.testing.expect(text_utils.isModelSafeText(output));

    const header = "<path>fuzz.txt</path>\n<content>\n";
    const close = "</content>";
    try std.testing.expect(std.mem.startsWith(u8, output, header));
    try std.testing.expect(std.mem.endsWith(u8, output, close));
    const footer = output[header.len + rendered_records.written().len .. output.len - close.len];
    if (snapshot_covers_full_file and records.items.len == scan.total_lines) {
        try std.testing.expect(std.mem.find(u8, footer, "use start_line/line_count to read more") == null);
        if (scan.display_truncated) {
            try std.testing.expect(std.mem.find(u8, footer, "some lines were clipped at") != null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), footer.len);
        }
    } else if (records.items.len > 0 or scan.display_truncated) {
        const expected = if (snapshot_covers_full_file) "use start_line/line_count to read more" else "file snapshot was capped before EOF";
        try std.testing.expect(std.mem.find(u8, footer, expected) != null);
    }
}

test "read_file prefix trimming, UTF-8 line clipping, and formatting stay valid and unpadded on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        fuzz_seed.sequence(.{ "", @as(u64, 0), @as(u64, 1), @as(u64, 0), @as(u64, 0) }),
        fuzz_seed.sequence(.{ "aaaaé\n", @as(u64, 0), @as(u64, 1), @as(u64, 10), @as(u64, 5) }),
        fuzz_seed.sequence(.{ "head\nabc\xf0\x90\x90", @as(u64, 1), @as(u64, 1), @as(u64, 10), @as(u64, 16) }),
        fuzz_seed.sequence(.{ "abc\xc0", @as(u64, 1), @as(u64, 1), @as(u64, 10), @as(u64, 16) }),
        fuzz_seed.sequence(.{ "abc\xed\xa0", @as(u64, 1), @as(u64, 1), @as(u64, 10), @as(u64, 16) }),
        fuzz_seed.sequence(.{ "𐐀\n", @as(u64, 0), @as(u64, 1), @as(u64, 4), @as(u64, 2) }),
        fuzz_seed.sequence(.{ "use start_line/line_count to read more\n", @as(u64, 0), @as(u64, 1), @as(u64, 10), @as(u64, 16) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzReadFileClipFormat, &seeds);
    try std.testing.fuzz({}, fuzzReadFileClipFormat, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").read_file_clip_format.*),
    });
}

test "every saved input of the read_file_clip_format fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").read_file_clip_format, read_file_clip_format_buffer_bytes);
}
