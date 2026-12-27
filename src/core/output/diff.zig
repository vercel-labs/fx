const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const shared_theme = @import("../shared/theme.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const max_preview_lines: usize = 6;
pub const max_encoded_path_bytes: usize = 4 * 1024;
pub const max_encoded_label_bytes: usize = 4 * 1024;
pub const max_encoded_line_bytes: usize = 4 * 1024;
pub const max_encoded_preview_bytes: usize = 24 * 1024;
pub const max_request_projection_bytes: usize = 32 * 1024;

const LineOp = enum(u8) { equal, add, remove };

const EditKind = enum(u8) { edited, added };

pub const diff_block_start_prefix: []const u8 = "\x1b]9050;";
pub const diff_block_end_prefix: []const u8 = "\x1b]9051;";
const osc_bell: u8 = 0x07;
const trailing_newline_added_marker = "(trailing newline added)";
const trailing_newline_removed_marker = "(trailing newline removed)";

pub const DiffEntry = struct {
    id: u32,
    full: ?FullDiff = null,
    /// Set instead of `full` for resumed history: the full review is built
    /// from the saved snapshots only when someone asks to see it.
    deferred: ?DeferredFullDiff = null,

    pub fn deinit(self: *DiffEntry, alloc: Allocator) void {
        if (self.full) |full| full.deinit(alloc);
        if (self.deferred) |deferred| deferred.deinit(alloc);
    }
};

/// A saved edit whose full before/after review has not been built yet. The
/// strings name the session artifact holding both snapshots and the tool call
/// that artifact is bound to. All strings are owned by the holder.
pub const DeferredFullDiff = struct {
    call_id: []u8,
    content_handle: []u8,
    lifecycle_id: types.ToolLifecycleId,

    /// Copies every borrowed string. Caller owns the result.
    pub fn clone(
        alloc: Allocator,
        call_id: []const u8,
        content_handle: []const u8,
        lifecycle_id: types.ToolLifecycleId,
    ) !DeferredFullDiff {
        const owned_call = try alloc.dupe(u8, call_id);
        errdefer alloc.free(owned_call);
        const owned_handle = try alloc.dupe(u8, content_handle);
        errdefer alloc.free(owned_handle);
        const lifecycle_call = try alloc.dupe(u8, lifecycle_id.call_id);
        return .{
            .call_id = owned_call,
            .content_handle = owned_handle,
            .lifecycle_id = .{ .turn_id = lifecycle_id.turn_id, .step_id = lifecycle_id.step_id, .call_id = lifecycle_call },
        };
    }

    pub fn deinit(self: DeferredFullDiff, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.content_handle);
        alloc.free(@constCast(self.lifecycle_id.call_id));
    }

    pub fn matches(self: DeferredFullDiff, lifecycle_id: types.ToolLifecycleId) bool {
        return self.lifecycle_id.eql(lifecycle_id);
    }
};

pub const FullDiff = struct {
    content: []u8,
    lifecycle_id: types.ToolLifecycleId,

    pub fn deinit(self: FullDiff, alloc: Allocator) void {
        alloc.free(self.content);
        alloc.free(@constCast(self.lifecycle_id.call_id));
    }
};

pub const DiffEntryPayload = struct {
    preview: []u8,
    additions: u32 = 0,
    deletions: u32 = 0,
    full: ?FullDiff = null,
    deferred: ?DeferredFullDiff = null,
};

pub fn freeDiffEntryPayload(alloc: Allocator, payload: DiffEntryPayload) void {
    alloc.free(payload.preview);
    if (payload.full) |full| full.deinit(alloc);
    if (payload.deferred) |deferred| deferred.deinit(alloc);
}

test "diff entry payload has one canonical preview" {
    try std.testing.expect(@hasField(DiffEntryPayload, "preview"));
    try std.testing.expect(!@hasField(DiffEntryPayload, "quiet"));
    try std.testing.expect(!@hasField(DiffEntryPayload, "normal"));
    try std.testing.expect(!@hasField(DiffEntryPayload, "active"));
}

pub fn wrapWithMarkers(alloc: Allocator, id: u32, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{d}", .{id});

    try out.appendSlice(alloc, diff_block_start_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    try out.appendSlice(alloc, content);
    try out.appendSlice(alloc, diff_block_end_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    return out.toOwnedSlice(alloc);
}

pub fn markedDiffBlockId(bytes: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, bytes, diff_block_start_prefix)) return null;
    const id_start = diff_block_start_prefix.len;
    const bell_pos = std.mem.findScalarPos(u8, bytes, id_start, osc_bell) orelse
        return null;
    const id_digits = bytes[id_start..bell_pos];
    const id = std.fmt.parseInt(u32, id_digits, 10) catch return null;

    var end_marker: [32]u8 = undefined;
    const end = std.mem.print(
        &end_marker,
        "{s}{s}{c}",
        .{ diff_block_end_prefix, id_digits, osc_bell },
    ) catch return null;
    if (!std.mem.endsWith(u8, bytes, end)) return null;
    return id;
}

const DiffLine = struct {
    op: LineOp,
    old_num: ?u32 = null,
    new_num: ?u32 = null,
    text: []const u8,
};

const PreviewOptions = struct {
    max_lines: usize = max_preview_lines,
    max_indexed_lines: usize = canonical_max_indexed_lines,
    max_matrix_cells: usize = canonical_max_matrix_cells,
    max_encoded_line_bytes: usize = max_encoded_line_bytes,
    max_encoded_preview_bytes: usize = max_encoded_preview_bytes,
};

pub const PreviewOp = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const PreviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const PreviewValidationError = error{
    TooManyLines,
    PathTooLong,
    InvalidPathMetadata,
    LineTooLong,
    PreviewTooLarge,
    InvalidLineNumbers,
};

pub const FileChangePreview = struct {
    path: []const u8,
    path_basename_start: usize = 0,
    path_source_truncated: bool = false,
    lines: []const PreviewLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn validate(self: FileChangePreview) PreviewValidationError!void {
        if (self.path.len > max_encoded_path_bytes) return error.PathTooLong;
        if (self.path.len == 0 or self.path_basename_start >= self.path.len) {
            return error.InvalidPathMetadata;
        }
        if (self.lines.len > max_preview_lines) return error.TooManyLines;

        var encoded_bytes: usize = 0;
        var addition_rows: usize = 0;
        var deletion_rows: usize = 0;
        var elision_rows: usize = 0;
        var notice_rows: usize = 0;
        for (self.lines) |line| {
            if (line.text.len > max_encoded_line_bytes) return error.LineTooLong;
            encoded_bytes = std.math.add(usize, encoded_bytes, line.text.len) catch
                return error.PreviewTooLarge;
            if (encoded_bytes > max_encoded_preview_bytes) return error.PreviewTooLarge;

            const valid_numbers = switch (line.op) {
                .context => line.old_line != null and line.old_line.? > 0 and
                    line.new_line != null and line.new_line.? > 0,
                .addition => line.old_line == null and line.new_line != null and line.new_line.? > 0,
                .deletion => line.old_line != null and line.old_line.? > 0 and line.new_line == null,
                .elision, .notice => line.old_line == null and line.new_line == null,
            };
            if (!valid_numbers) return error.InvalidLineNumbers;

            switch (line.op) {
                .context => {},
                .addition => addition_rows += 1,
                .deletion => deletion_rows += 1,
                .elision => elision_rows += 1,
                .notice => notice_rows += 1,
            }
        }

        if (elision_rows > 1) return error.InvalidLineNumbers;
        if (self.additions == 0 and self.deletions == 0) {
            if (self.lines.len != 1 or notice_rows != 1) return error.InvalidLineNumbers;
            return;
        }
        if (notice_rows != 0 or addition_rows + deletion_rows == 0) {
            return error.InvalidLineNumbers;
        }
        if (addition_rows > self.additions or deletion_rows > self.deletions) {
            return error.InvalidLineNumbers;
        }
    }

    pub fn eql(a: FileChangePreview, b: FileChangePreview) bool {
        if (!std.mem.eql(u8, a.path, b.path)) return false;
        if (a.path_basename_start != b.path_basename_start) return false;
        if (a.path_source_truncated != b.path_source_truncated) return false;
        if (a.lines.len != b.lines.len) return false;
        for (a.lines, b.lines) |a_line, b_line| {
            if (!previewLineEql(a_line, b_line)) return false;
        }
        return a.additions == b.additions and
            a.deletions == b.deletions and
            a.truncated == b.truncated;
    }
};

fn previewLineEql(a: PreviewLine, b: PreviewLine) bool {
    return a.op == b.op and
        a.old_line == b.old_line and
        a.new_line == b.new_line and
        std.mem.eql(u8, a.text, b.text);
}

const ProjectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []u8,
};

const BoundedDiffProjection = struct {
    lines: []ProjectedLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn deinit(self: BoundedDiffProjection, alloc: Allocator) void {
        for (self.lines) |line| alloc.free(line.text);
        alloc.free(self.lines);
    }
};

/// Immutable, borrowed review source for a prepared file mutation.
///
/// Unlike `FileChangePreview`, this never selects a fixed number of changed
/// rows. It borrows the already-frozen file contents and materializes only the
/// requested viewport.
pub const FileReview = struct {
    mode: union(enum) {
        computed: []DiffLine,
        fallback: FallbackReview,
    },
    additions: usize,
    deletions: usize,

    pub fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
    ) FileReviewError!FileReview {
        const old_marker = trailingNewlineMarker(old_text, new_text, true);
        const new_marker = trailingNewlineMarker(old_text, new_text, false);
        const old_line_count = try checkedReviewAdd(
            countTextLines(old_text),
            @intFromBool(old_marker != null),
        );
        const new_line_count = try checkedReviewAdd(
            countTextLines(new_text),
            @intFromBool(new_marker != null),
        );
        const indexed_lines = try checkedReviewAdd(old_line_count, new_line_count);
        const matrix_cells = try checkedReviewMul(
            try checkedReviewAdd(old_line_count, 1),
            try checkedReviewAdd(new_line_count, 1),
        );

        if (indexed_lines <= canonical_max_indexed_lines and
            matrix_cells <= canonical_max_matrix_cells)
        {
            const lines = try compute(alloc, old_text, new_text);
            var additions: usize = 0;
            var deletions: usize = 0;
            for (lines) |line| {
                switch (line.op) {
                    .equal => {},
                    .add => additions += 1,
                    .remove => deletions += 1,
                }
            }
            return .{
                .mode = .{ .computed = lines },
                .additions = additions,
                .deletions = deletions,
            };
        }

        const fallback = try FallbackReview.init(
            alloc,
            old_text,
            new_text,
            old_marker,
            new_marker,
        );
        return .{
            .mode = .{ .fallback = fallback },
            .additions = fallback.additions,
            .deletions = fallback.deletions,
        };
    }

    pub fn deinit(self: *FileReview, alloc: Allocator) void {
        switch (self.mode) {
            .computed => |lines| alloc.free(lines),
            .fallback => |fallback| {
                alloc.free(fallback.old_line_starts);
                alloc.free(fallback.new_line_starts);
            },
        }
        self.* = undefined;
    }

    pub fn rowCount(self: FileReview) usize {
        const changed = self.additions + self.deletions;
        if (changed == 0) return 1;
        return switch (self.mode) {
            .computed => |source| countComputedReviewRows(source),
            .fallback => |source| countFallbackReviewRows(source),
        };
    }

    pub fn viewport(
        self: FileReview,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!ReviewViewport {
        const total_rows = self.rowCount();
        const start = @min(start_row, total_rows);
        const count = @min(max_rows, total_rows - start);
        const lines = try alloc.alloc(ReviewLine, count);
        errdefer alloc.free(lines);

        if (self.additions == 0 and self.deletions == 0) {
            if (count == 1) {
                lines[0] = .{ .op = .notice, .text = "No content changes" };
            }
            return .{ .lines = lines, .total_rows = total_rows };
        }

        switch (self.mode) {
            .computed => |source| fillComputedReviewViewport(lines, source, start),
            .fallback => |fallback| fillFallbackReviewViewport(lines, fallback, start),
        }
        return .{ .lines = lines, .total_rows = total_rows };
    }

    /// Display-only viewport with secrets masked using whole-context preimage
    /// and postimage spans (including multiline JSON keys/values, YAML block
    /// scalars and commented next-line scalars, and PEM private key blocks).
    /// Scans only the visible line window plus enclosing multiline context so
    /// large files stay fast without mutating the canonical `FileReview`.
    pub fn maskedViewport(
        self: FileReview,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!MaskedReviewViewport {
        const raw = try self.viewport(alloc, start_row, max_rows);
        errdefer raw.deinit(alloc);
        if (raw.lines.len == 0 or (self.additions == 0 and self.deletions == 0)) {
            return .{ .lines = raw.lines, .total_rows = raw.total_rows, .storage = &.{} };
        }

        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const arena = scratch.allocator();

        var min_old: usize = std.math.maxInt(usize);
        var max_old: usize = 0;
        var min_new: usize = std.math.maxInt(usize);
        var max_new: usize = 0;
        for (raw.lines) |line| {
            if (line.op == .elision or line.op == .notice) continue;
            if (line.old_line) |n| if (n > 0) {
                min_old = @min(min_old, n);
                max_old = @max(max_old, n);
            };
            if (line.new_line) |n| if (n > 0) {
                min_new = @min(min_new, n);
                max_new = @max(max_new, n);
            };
        }

        const old_ctx = if (min_old <= max_old)
            try scanReviewSideWindow(arena, self, .old, min_old, max_old)
        else
            SideWindowSpans{};
        const new_ctx = if (min_new <= max_new)
            try scanReviewSideWindow(arena, self, .new, min_new, max_new)
        else
            SideWindowSpans{};

        var storage_list: std.ArrayList(u8) = .empty;
        errdefer storage_list.deinit(alloc);
        const modified_ranges = try arena.alloc(?LineByteRange, raw.lines.len);

        for (raw.lines, 0..) |line, i| {
            modified_ranges[i] = null;
            if (line.op == .elision or line.op == .notice) continue;
            const old_range = if (line.old_line) |n| old_ctx.rangeForLine(n) else null;
            const new_range = if (line.new_line) |n| new_ctx.rangeForLine(n) else null;
            const masked = switch (line.op) {
                .deletion => if (old_range) |r|
                    try maskLineForDisplay(arena, line.text, old_ctx.spans, r, &.{}, null)
                else if (lineNeedsDisplayFallback(line.text))
                    try url_reader.maskForDisplay(arena, line.text)
                else
                    line.text,
                .addition => if (new_range) |r|
                    try maskLineForDisplay(arena, line.text, new_ctx.spans, r, &.{}, null)
                else if (lineNeedsDisplayFallback(line.text))
                    try url_reader.maskForDisplay(arena, line.text)
                else
                    line.text,
                .context => blk: {
                    if (old_range != null and new_range != null) {
                        break :blk try maskLineForDisplay(arena, line.text, old_ctx.spans, old_range.?, new_ctx.spans, new_range.?);
                    } else if (old_range) |r| {
                        break :blk try maskLineForDisplay(arena, line.text, old_ctx.spans, r, &.{}, null);
                    } else if (new_range) |r| {
                        break :blk try maskLineForDisplay(arena, line.text, new_ctx.spans, r, &.{}, null);
                    } else if (lineNeedsDisplayFallback(line.text)) {
                        break :blk try url_reader.maskForDisplay(arena, line.text);
                    } else {
                        break :blk line.text;
                    }
                },
                .elision, .notice => unreachable,
            };
            if (masked.ptr != line.text.ptr or masked.len != line.text.len) {
                const start_off = storage_list.items.len;
                try storage_list.appendSlice(alloc, masked);
                modified_ranges[i] = .{ .start = start_off, .end = storage_list.items.len };
            }
        }

        const storage = try storage_list.toOwnedSlice(alloc);
        for (modified_ranges, 0..) |maybe_range, i| {
            if (maybe_range) |r| {
                raw.lines[i].text = storage[r.start..r.end];
            }
        }
        return .{ .lines = raw.lines, .total_rows = raw.total_rows, .storage = storage };
    }
};

/// Display-only review viewport whose masked lines (when any differ from the
/// canonical review) live in `storage`.
pub const MaskedReviewViewport = struct {
    lines: []ReviewLine,
    total_rows: usize,
    storage: []u8,

    pub fn deinit(self: MaskedReviewViewport, alloc: Allocator) void {
        alloc.free(self.lines);
        alloc.free(self.storage);
    }
};

/// A review that owns the text it reads, so a screen can keep it after the tool
/// call that built it has ended (`approval_prompt.zig` keeps one). `review`'s
/// own arrays are freed by its `deinit`; `owned` holds the text those arrays
/// point into.
pub const OwnedReview = struct {
    review: FileReview,
    owned: union(enum) {
        /// Every row's text, in row order, which each row points into.
        computed: []u8,
        /// The two file texts the fallback mode reads its rows from.
        fallback: struct { old: []u8, new: []u8 },
    },

    pub fn init(alloc: Allocator, source: *const FileReview) Allocator.Error!OwnedReview {
        switch (source.mode) {
            .computed => |lines| {
                var text_bytes: usize = 0;
                for (lines) |line| text_bytes += line.text.len;
                const text = try alloc.alloc(u8, text_bytes);
                errdefer alloc.free(text);
                const copy = try alloc.alloc(DiffLine, lines.len);
                errdefer alloc.free(copy);
                var at: usize = 0;
                for (lines, 0..) |line, index| {
                    const owned = text[at..][0..line.text.len];
                    @memcpy(owned, line.text);
                    at += line.text.len;
                    copy[index] = line;
                    copy[index].text = owned;
                }
                return .{
                    .review = .{
                        .mode = .{ .computed = copy },
                        .additions = source.additions,
                        .deletions = source.deletions,
                    },
                    .owned = .{ .computed = text },
                };
            },
            .fallback => |fallback| {
                const old_text = try alloc.dupe(u8, fallback.old_text);
                errdefer alloc.free(old_text);
                const new_text = try alloc.dupe(u8, fallback.new_text);
                errdefer alloc.free(new_text);
                const old_starts = try alloc.alloc(usize, fallback.old_line_starts.len);
                errdefer alloc.free(old_starts);
                @memcpy(old_starts, fallback.old_line_starts);
                const new_starts = try alloc.alloc(usize, fallback.new_line_starts.len);
                errdefer alloc.free(new_starts);
                @memcpy(new_starts, fallback.new_line_starts);
                var copied = fallback;
                copied.old_text = old_text;
                copied.new_text = new_text;
                copied.old_line_starts = old_starts;
                copied.new_line_starts = new_starts;
                return .{
                    .review = .{
                        .mode = .{ .fallback = copied },
                        .additions = source.additions,
                        .deletions = source.deletions,
                    },
                    .owned = .{ .fallback = .{ .old = old_text, .new = new_text } },
                };
            },
        }
    }

    pub fn deinit(self: *OwnedReview, alloc: Allocator) void {
        self.review.deinit(alloc);
        switch (self.owned) {
            .computed => |text| alloc.free(text),
            .fallback => |text| {
                alloc.free(text.old);
                alloc.free(text.new);
            },
        }
        self.* = undefined;
    }

    pub fn view(self: *const OwnedReview) *const FileReview {
        return &self.review;
    }
};

/// Display-only masked preview lines that own their line slice and text storage.
pub const MaskedPreviewLines = struct {
    lines: []PreviewLine,
    storage: []u8,

    pub fn deinit(self: *MaskedPreviewLines, alloc: Allocator) void {
        alloc.free(self.lines);
        alloc.free(self.storage);
        self.* = undefined;
    }
};

/// Masks `lines` using whole-document context reconstructed from the preimage
/// (`context` + `deletion`) and postimage (`context` + `addition`) rows while
/// preserving exact operations, line numbers, and row count.
pub fn maskPreviewLinesForDisplay(
    alloc: Allocator,
    lines: []const PreviewLine,
) Allocator.Error!MaskedPreviewLines {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const old_doc = try joinPreviewSide(arena, lines, .old);
    const new_doc = try joinPreviewSide(arena, lines, .new);
    const old_spans = try collectDocumentSecretSpans(arena, old_doc.bytes);
    const new_spans = try collectDocumentSecretSpans(arena, new_doc.bytes);

    const masked_texts = try arena.alloc([]const u8, lines.len);
    var total_bytes: usize = 0;
    var old_idx: usize = 0;
    var new_idx: usize = 0;
    for (lines, 0..) |line, i| {
        const masked = switch (line.op) {
            .deletion => blk: {
                const range = old_doc.ranges[old_idx];
                old_idx += 1;
                break :blk try maskLineForDisplay(arena, line.text, old_spans, range, &.{}, null);
            },
            .addition => blk: {
                const range = new_doc.ranges[new_idx];
                new_idx += 1;
                break :blk try maskLineForDisplay(arena, line.text, new_spans, range, &.{}, null);
            },
            .context => blk: {
                const old_range = old_doc.ranges[old_idx];
                const new_range = new_doc.ranges[new_idx];
                old_idx += 1;
                new_idx += 1;
                break :blk try maskLineForDisplay(arena, line.text, old_spans, old_range, new_spans, new_range);
            },
            .elision, .notice => line.text,
        };
        masked_texts[i] = masked;
        total_bytes += masked.len;
    }

    const storage = try alloc.alloc(u8, total_bytes);
    errdefer alloc.free(storage);
    const out_lines = try alloc.alloc(PreviewLine, lines.len);
    errdefer alloc.free(out_lines);
    var at: usize = 0;
    for (lines, masked_texts, 0..) |line, masked, i| {
        const owned = storage[at..][0..masked.len];
        @memcpy(owned, masked);
        at += masked.len;
        out_lines[i] = line;
        out_lines[i].text = owned;
    }
    return .{ .lines = out_lines, .storage = storage };
}

const JoinedSide = enum { old, new };

const LineByteRange = struct {
    start: usize,
    end: usize,
};

const JoinedDoc = struct {
    bytes: []u8,
    ranges: []LineByteRange,
};

fn joinPreviewSide(
    arena: Allocator,
    lines: []const PreviewLine,
    side: JoinedSide,
) Allocator.Error!JoinedDoc {
    var count: usize = 0;
    var total_bytes: usize = 0;
    for (lines) |line| {
        const include = switch (side) {
            .old => line.op == .context or line.op == .deletion,
            .new => line.op == .context or line.op == .addition,
        };
        if (!include) continue;
        if (count > 0) total_bytes += 1;
        total_bytes += line.text.len;
        count += 1;
    }
    const bytes = try arena.alloc(u8, total_bytes);
    const ranges = try arena.alloc(LineByteRange, count);
    var at: usize = 0;
    var idx: usize = 0;
    for (lines) |line| {
        const include = switch (side) {
            .old => line.op == .context or line.op == .deletion,
            .new => line.op == .context or line.op == .addition,
        };
        if (!include) continue;
        if (idx > 0) {
            bytes[at] = '\n';
            at += 1;
        }
        const start = at;
        @memcpy(bytes[at..][0..line.text.len], line.text);
        at += line.text.len;
        ranges[idx] = .{ .start = start, .end = at };
        idx += 1;
    }
    return .{ .bytes = bytes, .ranges = ranges };
}

fn fallbackLineRange(text: []const u8, starts: []const usize, index: usize) LineByteRange {
    const start = starts[index];
    const end = if (index + 1 < starts.len)
        starts[index + 1] - 1
    else if (text.len > 0 and text[text.len - 1] == '\n')
        text.len - 1
    else
        text.len;
    return .{ .start = start, .end = end };
}

const SideWindowSpans = struct {
    first_line: usize = 1, // 1-based line number corresponding to ranges[0]
    ranges: []const LineByteRange = &.{},
    spans: []const text_utils.SecretByteSpan = &.{},

    fn rangeForLine(self: SideWindowSpans, line_num: usize) ?LineByteRange {
        if (line_num < self.first_line) return null;
        const idx = line_num - self.first_line;
        if (idx >= self.ranges.len) return null;
        return self.ranges[idx];
    }
};

const max_context_backtrack_lines: usize = 512;

fn startsInPemBeforeText(prefix: []const u8) bool {
    var search_end = prefix.len;
    while (std.mem.findLast(u8, prefix[0..search_end], "-----")) |dash_pos| {
        const line_start = if (std.mem.findScalarLast(u8, prefix[0..dash_pos], '\n')) |nl| nl + 1 else 0;
        const line_end = if (std.mem.findScalarPos(u8, prefix, dash_pos, '\n')) |nl| nl else prefix.len;
        const line = std.mem.trimEnd(u8, prefix[line_start..line_end], "\r");
        if (std.mem.find(u8, line, "-----END ")) |end_pos| {
            if (containsPrivateKeyLabel(line[end_pos..])) return false;
        }
        if (std.mem.find(u8, line, "-----BEGIN ")) |begin_pos| {
            const after_begin = begin_pos + "-----BEGIN ".len;
            if (std.mem.find(u8, line[after_begin..], "-----")) |hdr_end| {
                if (containsPrivateKeyLabel(line[after_begin .. after_begin + hdr_end])) {
                    const after_hdr = after_begin + hdr_end + "-----".len;
                    if (std.mem.find(u8, line[after_hdr..], "-----END ") != null) return false;
                    return true;
                }
            }
        }
        if (line_start == 0) break;
        search_end = line_start - 1;
    }
    return false;
}

fn lineLooksLikePendingKeyHeader(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r");
    if (trimmed.len == 0) return false;
    if (trimmed[trimmed.len - 1] == ':') return true;
    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return false;
    const after = std.mem.trimStart(u8, trimmed[colon + 1 ..], " \t");
    return after.len == 0 or after[0] == '#' or isYamlBlockScalarHeader(after);
}

fn extendContextStartIdx(
    min_idx: usize,
    anchor_indent_in: usize,
    ctx: anytype,
    comptime getLineFn: fn (@TypeOf(ctx), usize) []const u8,
) usize {
    var ctx_start = min_idx;
    var anchor_indent = anchor_indent_in;
    var stepped: usize = 0;
    var k = min_idx;
    while (k > 0 and stepped < max_context_backtrack_lines) {
        k -= 1;
        stepped += 1;
        const prev = std.mem.trimEnd(u8, getLineFn(ctx, k), "\r");
        const trimmed = std.mem.trim(u8, prev, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') {
            ctx_start = k;
            continue;
        }
        const prev_indent = countLeadingSpaces(prev);
        if (anchor_indent == 0) {
            if (lineLooksLikePendingKeyHeader(prev)) {
                ctx_start = k;
            }
            break;
        }
        if (prev_indent < anchor_indent) {
            ctx_start = k;
            anchor_indent = prev_indent;
            if (anchor_indent == 0 or std.mem.findScalar(u8, trimmed, ':') != null) break;
            continue;
        }
        // Same or deeper indent: could be earlier lines of a YAML block scalar.
        ctx_start = k;
    }
    return ctx_start;
}

fn scanReviewSideWindow(
    arena: Allocator,
    review: FileReview,
    side: JoinedSide,
    min_line_1: usize,
    max_line_1: usize,
) Allocator.Error!SideWindowSpans {
    switch (review.mode) {
        .fallback => |fb| {
            const text = if (side == .old) fb.old_text else fb.new_text;
            const starts = if (side == .old) fb.old_line_starts else fb.new_line_starts;
            if (starts.len == 0 or min_line_1 == 0 or min_line_1 > starts.len) return .{};
            const min_idx = min_line_1 - 1;
            const max_idx = @min(max_line_1 - 1, starts.len - 1);

            const FallbackCtx = struct { text: []const u8, starts: []const usize };
            const getFallbackLine = struct {
                fn call(c: FallbackCtx, idx: usize) []const u8 {
                    const r = fallbackLineRange(c.text, c.starts, idx);
                    return c.text[r.start..r.end];
                }
            }.call;
            const fb_ctx: FallbackCtx = .{ .text = text, .starts = starts };

            var anchor_indent: usize = 0;
            var j = min_idx;
            while (j <= max_idx) : (j += 1) {
                const l = std.mem.trimEnd(u8, getFallbackLine(fb_ctx, j), "\r");
                const t = std.mem.trim(u8, l, " \t");
                if (t.len != 0 and t[0] != '#') {
                    anchor_indent = countLeadingSpaces(l);
                    break;
                }
            }
            const ctx_start = extendContextStartIdx(min_idx, anchor_indent, fb_ctx, getFallbackLine);
            const win_start = starts[ctx_start];
            const win_end = fallbackLineRange(text, starts, max_idx).end;
            const starts_in_pem = startsInPemBeforeText(text[0..win_start]);
            const raw_spans = try collectDocumentSecretSpansWithPem(arena, text[win_start..win_end], starts_in_pem);

            const ranges = try arena.alloc(LineByteRange, max_idx - min_idx + 1);
            for (min_idx..max_idx + 1) |idx| {
                const r = fallbackLineRange(text, starts, idx);
                ranges[idx - min_idx] = .{ .start = r.start - win_start, .end = r.end - win_start };
            }
            return .{
                .first_line = min_idx + 1,
                .ranges = ranges,
                .spans = raw_spans,
            };
        },
        .computed => |diff_lines| {
            var side_lines: std.ArrayList([]const u8) = .empty;
            try side_lines.ensureTotalCapacity(arena, diff_lines.len);
            for (diff_lines) |dl| {
                const include = switch (side) {
                    .old => dl.op == .equal or dl.op == .remove,
                    .new => dl.op == .equal or dl.op == .add,
                };
                if (!include) continue;
                side_lines.appendAssumeCapacity(dl.text);
            }
            const all = side_lines.items;
            if (all.len == 0 or min_line_1 == 0 or min_line_1 > all.len) return .{};
            const min_idx = min_line_1 - 1;
            const max_idx = @min(max_line_1 - 1, all.len - 1);

            const getSliceLine = struct {
                fn call(s: []const []const u8, idx: usize) []const u8 {
                    return s[idx];
                }
            }.call;

            var anchor_indent: usize = 0;
            var j = min_idx;
            while (j <= max_idx) : (j += 1) {
                const l = std.mem.trimEnd(u8, all[j], "\r");
                const t = std.mem.trim(u8, l, " \t");
                if (t.len != 0 and t[0] != '#') {
                    anchor_indent = countLeadingSpaces(l);
                    break;
                }
            }
            const ctx_start = extendContextStartIdx(min_idx, anchor_indent, all, getSliceLine);

            // Check PEM state before ctx_start without copying preceding lines.
            var starts_in_pem = false;
            var p = ctx_start;
            while (p > 0) {
                p -= 1;
                const line = std.mem.trimEnd(u8, all[p], "\r");
                if (std.mem.find(u8, line, "-----END ")) |end_pos| {
                    if (containsPrivateKeyLabel(line[end_pos..])) {
                        starts_in_pem = false;
                        break;
                    }
                }
                if (std.mem.find(u8, line, "-----BEGIN ")) |begin_pos| {
                    const after_begin = begin_pos + "-----BEGIN ".len;
                    if (std.mem.find(u8, line[after_begin..], "-----")) |hdr_end| {
                        if (containsPrivateKeyLabel(line[after_begin .. after_begin + hdr_end])) {
                            const after_hdr = after_begin + hdr_end + "-----".len;
                            starts_in_pem = std.mem.find(u8, line[after_hdr..], "-----END ") == null;
                            break;
                        }
                    }
                }
            }

            var total_bytes: usize = 0;
            for (all[ctx_start .. max_idx + 1], 0..) |l, k| {
                if (k > 0) total_bytes += 1;
                total_bytes += l.len;
            }
            const doc = try arena.alloc(u8, total_bytes);
            const ranges = try arena.alloc(LineByteRange, max_idx - min_idx + 1);
            var at: usize = 0;
            for (ctx_start..max_idx + 1) |idx| {
                if (idx > ctx_start) {
                    doc[at] = '\n';
                    at += 1;
                }
                const start = at;
                const l = all[idx];
                @memcpy(doc[at..][0..l.len], l);
                at += l.len;
                if (idx >= min_idx) {
                    ranges[idx - min_idx] = .{ .start = start, .end = at };
                }
            }
            const spans = try collectDocumentSecretSpansWithPem(arena, doc, starts_in_pem);
            return .{
                .first_line = min_idx + 1,
                .ranges = ranges,
                .spans = spans,
            };
        },
    }
}

fn lineNeedsDisplayFallback(text: []const u8) bool {
    return std.mem.find(u8, text, "://") != null or
        std.mem.find(u8, text, "...") != null or
        std.mem.find(u8, text, "\xe2\x80\xa6") != null;
}

fn maskLineForDisplay(
    arena: Allocator,
    line_text: []const u8,
    primary_spans: []const text_utils.SecretByteSpan,
    primary_range: LineByteRange,
    secondary_spans: []const text_utils.SecretByteSpan,
    secondary_range: ?LineByteRange,
) Allocator.Error![]const u8 {
    var local: std.ArrayList(text_utils.SecretByteSpan) = .empty;
    try appendClippedSpans(arena, &local, primary_spans, primary_range, line_text.len);
    if (secondary_range) |sec_range| {
        try appendClippedSpans(arena, &local, secondary_spans, sec_range, line_text.len);
    }
    const merged = mergeSortedSpans(&local);
    if (merged.len == 0) {
        if (!lineNeedsDisplayFallback(line_text)) return line_text;
        return url_reader.maskForDisplay(arena, line_text);
    }

    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    for (merged) |span| {
        if (span.start > pos) try out.appendSlice(arena, line_text[pos..span.start]);
        try out.appendSlice(arena, text_utils.redaction_marker);
        pos = span.end;
    }
    if (pos < line_text.len) try out.appendSlice(arena, line_text[pos..]);
    if (!lineNeedsDisplayFallback(out.items)) return out.items;
    return url_reader.maskForDisplay(arena, out.items);
}

fn appendClippedSpans(
    arena: Allocator,
    out: *std.ArrayList(text_utils.SecretByteSpan),
    spans: []const text_utils.SecretByteSpan,
    range: LineByteRange,
    line_len: usize,
) Allocator.Error!void {
    if (range.end <= range.start or spans.len == 0) return;
    // Binary search for the first span that might end after `range.start`.
    var lo: usize = 0;
    var hi: usize = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (spans[mid].end <= range.start) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var idx = lo;
    while (idx < spans.len and spans[idx].start < range.end) : (idx += 1) {
        const s = spans[idx];
        const a = @max(s.start, range.start) - range.start;
        const b = @min(@min(s.end, range.end) - range.start, line_len);
        if (b > a) try out.append(arena, .{ .start = a, .end = b });
    }
}

fn spanLessThan(_: void, a: text_utils.SecretByteSpan, b: text_utils.SecretByteSpan) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

fn mergeSortedSpans(list: *std.ArrayList(text_utils.SecretByteSpan)) []text_utils.SecretByteSpan {
    if (list.items.len <= 1) return list.items;
    std.mem.sort(text_utils.SecretByteSpan, list.items, {}, spanLessThan);
    var out_len: usize = 1;
    for (list.items[1..]) |span| {
        const prev = &list.items[out_len - 1];
        if (span.start <= prev.end) {
            if (span.end > prev.end) prev.end = span.end;
        } else {
            list.items[out_len] = span;
            out_len += 1;
        }
    }
    list.items.len = out_len;
    return list.items;
}

fn isSensitiveDocumentKey(key: []const u8) bool {
    if (key.len == 0 or text_utils.isCountKey(key)) return false;
    return text_utils.isSecretKey(key) or
        text_utils.hasSecretKeyPart(key) or
        std.ascii.eqlIgnoreCase(key, "authorization") or
        std.ascii.eqlIgnoreCase(key, "proxy-authorization") or
        std.ascii.eqlIgnoreCase(key, "cookie") or
        std.ascii.eqlIgnoreCase(key, "set-cookie");
}

fn collectDocumentSecretSpans(
    arena: Allocator,
    doc: []const u8,
) Allocator.Error![]text_utils.SecretByteSpan {
    return collectDocumentSecretSpansWithPem(arena, doc, false);
}

fn collectDocumentSecretSpansWithPem(
    arena: Allocator,
    doc: []const u8,
    starts_in_pem: bool,
) Allocator.Error![]text_utils.SecretByteSpan {
    var spans: std.ArrayList(text_utils.SecretByteSpan) = .empty;
    if (doc.len == 0) return spans.items;
    try text_utils.collectSecretSpans(arena, doc, &spans);
    try collectMultilineJsonSecretSpans(arena, doc, &spans);
    try collectYamlSecretSpans(arena, doc, &spans);
    try collectPemPrivateKeySpans(arena, doc, starts_in_pem, &spans);
    return mergeSortedSpans(&spans);
}

fn isPrecededByOddBackslashes(text: []const u8, pos: usize) bool {
    var count: usize = 0;
    var i = pos;
    while (i > 0 and text[i - 1] == '\\') : (i -= 1) count += 1;
    return (count & 1) == 1;
}

fn skipDocWhitespace(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and switch (text[i]) {
        ' ', '\t', '\r', '\n' => true,
        else => false,
    }) : (i += 1) {}
    return i;
}

fn collectMultilineJsonSecretSpans(
    arena: Allocator,
    doc: []const u8,
    out: *std.ArrayList(text_utils.SecretByteSpan),
) Allocator.Error!void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, doc, i, '"')) |quote| {
        if (isPrecededByOddBackslashes(doc, quote)) {
            i = quote + 1;
            continue;
        }
        const key_start = quote + 1;
        const max_key_end = @min(doc.len, key_start + 128);
        var key_end = key_start;
        while (key_end < max_key_end) : (key_end += 1) {
            const c = doc[key_end];
            if (c == '"' or c == '\\' or c == '\n' or c == '\r') break;
        }
        if (key_end >= max_key_end or doc[key_end] != '"') {
            i = quote + 1;
            continue;
        }
        const key = doc[key_start..key_end];
        if (!isSensitiveDocumentKey(key)) {
            i = key_end + 1;
            continue;
        }
        const colon = skipDocWhitespace(doc, key_end + 1);
        if (colon >= doc.len or doc[colon] != ':') {
            i = key_end + 1;
            continue;
        }
        const val_quote = skipDocWhitespace(doc, colon + 1);
        if (val_quote >= doc.len or doc[val_quote] != '"') {
            i = colon + 1;
            continue;
        }
        const val_start = val_quote + 1;
        var val_end = val_start;
        while (val_end < doc.len) {
            if (doc[val_end] == '\\') {
                val_end = @min(doc.len, val_end + 2);
                continue;
            }
            if (doc[val_end] == '"') break;
            val_end += 1;
        }
        if (val_end > val_start) {
            try out.append(arena, .{ .start = val_start, .end = val_end });
        }
        i = if (val_end < doc.len) val_end + 1 else doc.len;
    }
}

const DocLine = struct {
    start: usize,
    end: usize, // excludes trailing \r and \n
    next: usize, // start of next line (after \n) or doc.len
};

fn nextDocLine(doc: []const u8, pos: usize) ?DocLine {
    if (pos >= doc.len) return null;
    const nl = std.mem.findScalarPos(u8, doc, pos, '\n');
    const raw_end = nl orelse doc.len;
    const end = if (raw_end > pos and doc[raw_end - 1] == '\r') raw_end - 1 else raw_end;
    const next = if (nl) |n| n + 1 else doc.len;
    return .{ .start = pos, .end = end, .next = next };
}

fn countLeadingSpaces(text: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and text[n] == ' ') : (n += 1) {}
    return n;
}

fn isYamlKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isYamlBlockScalarHeader(rest: []const u8) bool {
    if (rest.len == 0 or (rest[0] != '|' and rest[0] != '>')) return false;
    var i: usize = 1;
    var saw_chomp = false;
    var saw_indent = false;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if ((c == '-' or c == '+') and !saw_chomp) {
            saw_chomp = true;
        } else if (c >= '1' and c <= '9' and !saw_indent) {
            saw_indent = true;
        } else break;
    }
    while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) : (i += 1) {}
    return i == rest.len or rest[i] == '#';
}

fn isYamlTypeOrPlaceholderWord(word: []const u8) bool {
    const words = [_][]const u8{
        "string", "str", "int",  "integer", "float", "bool", "boolean",
        "null",   "nil", "none", "true",    "false", "any",  "object",
        "number",
    };
    for (words) |w| {
        if (std.ascii.eqlIgnoreCase(word, w)) return true;
    }
    return false;
}

fn looksLikeYamlMappingLine(trimmed: []const u8) bool {
    if (trimmed.len == 0) return false;
    if (trimmed[0] == '-' and (trimmed.len == 1 or trimmed[1] == ' ')) return true;
    var i: usize = 0;
    while (i < trimmed.len and isYamlKeyChar(trimmed[i])) : (i += 1) {}
    if (i == 0 or i >= trimmed.len or trimmed[i] != ':') return false;
    return i + 1 == trimmed.len or trimmed[i + 1] == ' ' or trimmed[i + 1] == '\t';
}

fn collectYamlSecretSpans(
    arena: Allocator,
    doc: []const u8,
    out: *std.ArrayList(text_utils.SecretByteSpan),
) Allocator.Error!void {
    var pos: usize = 0;
    while (nextDocLine(doc, pos)) |line| {
        pos = line.next;
        const text = doc[line.start..line.end];
        if (std.mem.findScalar(u8, text, ':') == null) continue;
        const indent = countLeadingSpaces(text);
        var cur = indent;
        if (cur < text.len and text[cur] == '-' and (cur + 1 < text.len and text[cur + 1] == ' ')) {
            cur += 2;
            while (cur < text.len and text[cur] == ' ') : (cur += 1) {}
        }
        if (cur >= text.len) continue;

        var key: []const u8 = "";
        if (text[cur] == '"' or text[cur] == '\'') {
            const q = text[cur];
            const kstart = cur + 1;
            var kend = kstart;
            while (kend < text.len and text[kend] != q) : (kend += 1) {}
            if (kend >= text.len) continue;
            key = text[kstart..kend];
            cur = kend + 1;
        } else {
            const kstart = cur;
            while (cur < text.len and isYamlKeyChar(text[cur])) : (cur += 1) {}
            if (cur == kstart) continue;
            key = text[kstart..cur];
        }
        if (cur >= text.len or text[cur] != ':') continue;
        if (!isSensitiveDocumentKey(key)) continue;

        const after_colon = cur + 1;
        var val_off = after_colon;
        while (val_off < text.len and (text[val_off] == ' ' or text[val_off] == '\t')) : (val_off += 1) {}
        const rest = text[val_off..];

        if (isYamlBlockScalarHeader(rest)) {
            var bpos = pos;
            while (nextDocLine(doc, bpos)) |bline| {
                const btext = doc[bline.start..bline.end];
                const btrim = std.mem.trim(u8, btext, " \t");
                if (btrim.len == 0) {
                    bpos = bline.next;
                    continue;
                }
                const bindent = countLeadingSpaces(btext);
                if (bindent <= indent) break;
                const cstart = bline.start + bindent;
                var cend = bline.end;
                while (cend > cstart and (doc[cend - 1] == ' ' or doc[cend - 1] == '\t')) : (cend -= 1) {}
                if (cend > cstart) {
                    try out.append(arena, .{ .start = cstart, .end = cend });
                }
                bpos = bline.next;
            }
            pos = bpos;
            continue;
        }

        if (rest.len == 0 or rest[0] == '#') {
            var npos = pos;
            while (nextDocLine(doc, npos)) |nline| {
                const ntext = doc[nline.start..nline.end];
                const ntrim = std.mem.trim(u8, ntext, " \t");
                if (ntrim.len == 0 or ntrim[0] == '#') {
                    npos = nline.next;
                    continue;
                }
                const nindent = countLeadingSpaces(ntext);
                if (nindent > indent and !looksLikeYamlMappingLine(ntrim)) {
                    var cstart = nline.start + nindent;
                    var cend = nline.end;
                    while (cend > cstart and (doc[cend - 1] == ' ' or doc[cend - 1] == '\t')) : (cend -= 1) {}
                    if (cend - cstart >= 2 and ((doc[cstart] == '"' and doc[cend - 1] == '"') or (doc[cstart] == '\'' and doc[cend - 1] == '\''))) {
                        cstart += 1;
                        cend -= 1;
                    }
                    if (cend > cstart) {
                        try out.append(arena, .{ .start = cstart, .end = cend });
                    }
                    pos = nline.next;
                }
                break;
            }
            continue;
        }

        if (val_off == after_colon) continue;
        // Single-line YAML scalar: quoted or safe plain scalar.
        if (rest[0] == '"' or rest[0] == '\'') {
            const q = rest[0];
            var qend: usize = 1;
            while (qend < rest.len) {
                if (q == '"' and rest[qend] == '\\') {
                    qend = @min(rest.len, qend + 2);
                    continue;
                }
                if (rest[qend] == q) break;
                qend += 1;
            }
            if (qend > 1) {
                try out.append(arena, .{
                    .start = line.start + val_off + 1,
                    .end = line.start + val_off + qend,
                });
            }
            continue;
        }
        var vend = rest.len;
        while (vend > 0 and (rest[vend - 1] == ' ' or rest[vend - 1] == '\t')) : (vend -= 1) {}
        const scalar = rest[0..vend];
        if (scalar.len < 3) continue;
        if (std.mem.findScalar(u8, "{$%<([", scalar[0]) != null) continue;
        switch (scalar[scalar.len - 1]) {
            ',', ';', '{', '(', '[' => continue,
            else => {},
        }
        if (isYamlTypeOrPlaceholderWord(scalar)) continue;
        try out.append(arena, .{
            .start = line.start + val_off,
            .end = line.start + val_off + vend,
        });
    }
}

fn containsPrivateKeyLabel(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "PRIVATE KEY") != null;
}

fn collectPemPrivateKeySpans(
    arena: Allocator,
    doc: []const u8,
    starts_in_pem: bool,
    out: *std.ArrayList(text_utils.SecretByteSpan),
) Allocator.Error!void {
    var in_pem = starts_in_pem;
    var pos: usize = 0;
    while (pos < doc.len) {
        if (!in_pem) {
            const begin_abs = std.mem.findPos(u8, doc, pos, "-----BEGIN ") orelse break;
            const line_start = if (std.mem.findScalarLast(u8, doc[0..begin_abs], '\n')) |nl| nl + 1 else 0;
            pos = line_start;
        }
        const line = nextDocLine(doc, pos) orelse break;
        pos = line.next;
        const text = doc[line.start..line.end];
        if (!in_pem) {
            const begin_pos = std.mem.find(u8, text, "-----BEGIN ") orelse continue;
            const after_begin = begin_pos + "-----BEGIN ".len;
            const header_end_rel = std.mem.find(u8, text[after_begin..], "-----") orelse continue;
            const label = text[after_begin .. after_begin + header_end_rel];
            if (!containsPrivateKeyLabel(label)) continue;
            const body_after_header = after_begin + header_end_rel + "-----".len;
            if (std.mem.find(u8, text[body_after_header..], "-----END ")) |end_rel| {
                if (end_rel > 0) {
                    try out.append(arena, .{
                        .start = line.start + body_after_header,
                        .end = line.start + body_after_header + end_rel,
                    });
                }
            } else {
                in_pem = true;
            }
            continue;
        }
        if (std.mem.find(u8, text, "-----END ")) |end_pos| {
            if (containsPrivateKeyLabel(text[end_pos..])) {
                in_pem = false;
                continue;
            }
        }
        var cstart = line.start;
        while (cstart < line.end and (doc[cstart] == ' ' or doc[cstart] == '\t')) : (cstart += 1) {}
        var cend = line.end;
        while (cend > cstart and (doc[cend - 1] == ' ' or doc[cend - 1] == '\t')) : (cend -= 1) {}
        if (cend > cstart) {
            try out.append(arena, .{ .start = cstart, .end = cend });
        }
    }
}

fn captureRowTexts(alloc: Allocator, review: *const FileReview, limit: usize) ![][]u8 {
    const viewport = try review.viewport(alloc, 0, limit);
    defer alloc.free(viewport.lines);
    const texts = try alloc.alloc([]u8, viewport.lines.len);
    var filled: usize = 0;
    errdefer {
        for (texts[0..filled]) |text| alloc.free(text);
        alloc.free(texts);
    }
    for (viewport.lines, 0..) |line, index| {
        texts[index] = try alloc.dupe(u8, line.text);
        filled = index + 1;
    }
    return texts;
}

fn freeRowTexts(alloc: Allocator, texts: [][]u8) void {
    for (texts) |text| alloc.free(text);
    alloc.free(texts);
}

fn expectSameRowTexts(alloc: Allocator, review: *const FileReview, expected: [][]u8) !void {
    const actual = try captureRowTexts(alloc, review, expected.len);
    defer freeRowTexts(alloc, actual);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "an owned review keeps its rows after the review it copied is freed" {
    const alloc = std.testing.allocator;
    var source = try FileReview.init(alloc, "one\ntwo\n", "one\nTWO\n");
    var owned = try OwnedReview.init(alloc, &source);
    defer owned.deinit(alloc);

    const rows = source.rowCount();
    try std.testing.expectEqual(rows, owned.view().rowCount());
    const expected = try captureRowTexts(alloc, &source, rows);
    defer freeRowTexts(alloc, expected);

    source.deinit(alloc);
    try expectSameRowTexts(alloc, owned.view(), expected);
}

test "an owned review keeps a fallback review's rows after the source is freed" {
    const alloc = std.testing.allocator;
    const line_count = canonical_max_indexed_lines + 1;
    const text = try alloc.alloc(u8, line_count * 2);
    defer alloc.free(text);
    for (0..line_count) |index| text[index * 2 ..][0..2].* = "x\n".*;

    var source = try FileReview.init(alloc, "", text);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(source.mode)).fallback, std.meta.activeTag(source.mode));
    var owned = try OwnedReview.init(alloc, &source);
    defer owned.deinit(alloc);

    try std.testing.expectEqual(source.rowCount(), owned.view().rowCount());
    const expected = try captureRowTexts(alloc, &source, max_preview_lines);
    defer freeRowTexts(alloc, expected);

    source.deinit(alloc);
    try expectSameRowTexts(alloc, owned.view(), expected);
}

test "an owned review copies a review at the fallback limit with the same rows" {
    const alloc = std.testing.allocator;
    const Case = struct { lines: usize, mode: std.meta.Tag(@TypeOf(@as(FileReview, undefined).mode)) };
    const cases = [_]Case{
        .{ .lines = canonical_max_indexed_lines, .mode = .computed },
        .{ .lines = canonical_max_indexed_lines + 1, .mode = .fallback },
    };
    for (cases) |case| {
        const text = try alloc.alloc(u8, case.lines * 2);
        defer alloc.free(text);
        for (0..case.lines) |index| text[index * 2 ..][0..2].* = "y\n".*;
        var source = try FileReview.init(alloc, "", text);
        defer source.deinit(alloc);
        try std.testing.expectEqual(case.mode, std.meta.activeTag(source.mode));
        var owned = try OwnedReview.init(alloc, &source);
        defer owned.deinit(alloc);
        try std.testing.expectEqual(case.mode, std.meta.activeTag(owned.view().mode));
        try std.testing.expectEqual(source.rowCount(), owned.view().rowCount());
        try std.testing.expectEqual(source.additions, owned.view().additions);
    }
}

const FileReviewError = error{
    OutOfMemory,
    ArithmeticOverflow,
};

pub const ReviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
    elision_count: usize = 0,
};

pub const ReviewViewport = struct {
    lines: []ReviewLine,
    total_rows: usize,

    pub fn deinit(self: ReviewViewport, alloc: Allocator) void {
        alloc.free(self.lines);
    }
};

const FallbackReview = struct {
    old_text: []const u8,
    new_text: []const u8,
    old_line_starts: []usize,
    new_line_starts: []usize,
    prefix_count: usize,
    suffix_count: usize,
    old_middle_count: usize,
    new_middle_count: usize,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    additions: usize,
    deletions: usize,

    fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
        old_marker: ?[]const u8,
        new_marker: ?[]const u8,
    ) FileReviewError!FallbackReview {
        const old_line_starts = try indexLineStarts(alloc, old_text);
        errdefer alloc.free(old_line_starts);
        const new_line_starts = try indexLineStarts(alloc, new_text);
        errdefer alloc.free(new_line_starts);
        const old_normal_count = old_line_starts.len;
        const new_normal_count = new_line_starts.len;
        const comparable_count = @min(old_normal_count, new_normal_count);

        var prefix_count: usize = 0;
        while (prefix_count < comparable_count) {
            const old_line = indexedTextLine(old_text, old_line_starts, prefix_count);
            const new_line = indexedTextLine(new_text, new_line_starts, prefix_count);
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            prefix_count += 1;
        }

        var suffix_count: usize = 0;
        while (prefix_count + suffix_count < comparable_count) {
            const old_line = indexedTextLine(
                old_text,
                old_line_starts,
                old_normal_count - suffix_count - 1,
            );
            const new_line = indexedTextLine(
                new_text,
                new_line_starts,
                new_normal_count - suffix_count - 1,
            );
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            suffix_count += 1;
        }

        const old_middle_count = old_normal_count - prefix_count - suffix_count;
        const new_middle_count = new_normal_count - prefix_count - suffix_count;
        return .{
            .old_text = old_text,
            .new_text = new_text,
            .old_line_starts = old_line_starts,
            .new_line_starts = new_line_starts,
            .prefix_count = prefix_count,
            .suffix_count = suffix_count,
            .old_middle_count = old_middle_count,
            .new_middle_count = new_middle_count,
            .old_marker = old_marker,
            .new_marker = new_marker,
            .additions = try checkedReviewAdd(new_middle_count, @intFromBool(new_marker != null)),
            .deletions = try checkedReviewAdd(old_middle_count, @intFromBool(old_marker != null)),
        };
    }
};

fn checkedReviewAdd(a: usize, b: usize) FileReviewError!usize {
    return std.math.add(usize, a, b) catch error.ArithmeticOverflow;
}

fn checkedReviewMul(a: usize, b: usize) FileReviewError!usize {
    return std.math.mul(usize, a, b) catch error.ArithmeticOverflow;
}

const review_context_lines: usize = 5;

const ReviewRowCounter = struct {
    count: usize = 0,

    fn append(self: *@This(), _: ReviewLine) void {
        self.count += 1;
    }

    fn isFull(_: @This()) bool {
        return false;
    }
};

const ReviewViewportWriter = struct {
    destination: []ReviewLine,
    start_row: usize,
    ordinal: usize = 0,
    written: usize = 0,

    fn append(self: *@This(), line: ReviewLine) void {
        appendReviewViewportLine(
            self.destination,
            &self.ordinal,
            &self.written,
            self.start_row,
            line,
        );
    }

    fn isFull(self: @This()) bool {
        return self.written == self.destination.len;
    }
};

fn countComputedReviewRows(source: []const DiffLine) usize {
    var counter = ReviewRowCounter{};
    visitComputedReviewRows(source, &counter);
    return counter.count;
}

fn countFallbackReviewRows(source: FallbackReview) usize {
    return equalRunRowCount(source.prefix_count) +
        source.deletions +
        source.additions +
        equalRunRowCount(source.suffix_count);
}

fn equalRunRowCount(count: usize) usize {
    return @min(count, review_context_lines) + @intFromBool(count > review_context_lines);
}

fn visitComputedReviewRows(source: []const DiffLine, visitor: anytype) void {
    var source_index: usize = 0;
    while (source_index < source.len) {
        const line = source[source_index];
        switch (line.op) {
            .equal => {
                const run_start = source_index;
                while (source_index < source.len and source[source_index].op == .equal) {
                    source_index += 1;
                }
                appendComputedEqualRun(source, run_start, source_index, visitor);
            },
            .add => {
                visitor.append(.{
                    .op = .addition,
                    .new_line = line.new_num,
                    .text = line.text,
                });
                source_index += 1;
            },
            .remove => {
                visitor.append(.{
                    .op = .deletion,
                    .old_line = line.old_num,
                    .text = line.text,
                });
                source_index += 1;
            },
        }
        if (visitor.isFull()) return;
    }
}

fn appendComputedEqualRun(
    source: []const DiffLine,
    run_start: usize,
    run_end: usize,
    visitor: anytype,
) void {
    if (run_start == 0) {
        const context_start = @max(run_start, run_end -| review_context_lines);
        appendEqualRunElision(visitor, context_start - run_start);
        appendComputedContextRange(source, context_start, run_end, visitor);
        return;
    }

    if (run_end == source.len) {
        const context_end = @min(run_end, run_start + review_context_lines);
        appendComputedContextRange(source, run_start, context_end, visitor);
        appendEqualRunElision(visitor, run_end - context_end);
        return;
    }

    const first_context_end = @min(run_end, run_start + review_context_lines);
    const last_context_start = @max(first_context_end, run_end -| review_context_lines);
    appendComputedContextRange(source, run_start, first_context_end, visitor);
    appendEqualRunElision(visitor, last_context_start - first_context_end);
    appendComputedContextRange(source, last_context_start, run_end, visitor);
}

fn appendComputedContextRange(
    source: []const DiffLine,
    start: usize,
    end: usize,
    visitor: anytype,
) void {
    for (source[start..end]) |line| {
        std.debug.assert(line.op == .equal);
        visitor.append(.{
            .op = .context,
            .old_line = line.old_num,
            .new_line = line.new_num,
            .text = line.text,
        });
    }
}

fn appendEqualRunElision(visitor: anytype, count: usize) void {
    if (count == 0) return;
    visitor.append(.{
        .op = .elision,
        .text = "",
        .elision_count = count,
    });
}

fn fillComputedReviewViewport(
    destination: []ReviewLine,
    source: []const DiffLine,
    start_row: usize,
) void {
    if (destination.len == 0) return;

    var writer = ReviewViewportWriter{
        .destination = destination,
        .start_row = start_row,
    };
    visitComputedReviewRows(source, &writer);
    std.debug.assert(writer.written == destination.len);
}

fn fillFallbackReviewViewport(
    destination: []ReviewLine,
    source: FallbackReview,
    start_row: usize,
) void {
    for (destination, 0..) |*line, offset| {
        line.* = fallbackReviewLineAt(source, start_row + offset);
    }
}

fn fallbackReviewLineAt(source: FallbackReview, ordinal: usize) ReviewLine {
    var section_start: usize = 0;
    const prefix_context_count = @min(source.prefix_count, review_context_lines);
    const prefix_elision_count = source.prefix_count - prefix_context_count;
    if (prefix_elision_count > 0) {
        if (ordinal == section_start) {
            return .{
                .op = .elision,
                .text = "",
                .elision_count = prefix_elision_count,
            };
        }
        section_start += 1;
    }

    if (ordinal < section_start + prefix_context_count) {
        const line_index = prefix_elision_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(line.number),
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += prefix_context_count;

    if (ordinal < section_start + source.old_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.old_middle_count;

    if (ordinal < section_start + source.new_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.new_text, source.new_line_starts, line_index);
        return .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.new_middle_count;

    if (source.old_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .deletion,
                .old_line = projectedLineNumber(source.old_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }
    if (source.new_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .addition,
                .new_line = projectedLineNumber(source.new_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }

    const suffix_context_count = @min(source.suffix_count, review_context_lines);
    if (ordinal < section_start + suffix_context_count) {
        const suffix_offset = ordinal - section_start;
        const old_line_index = source.prefix_count + source.old_middle_count + suffix_offset;
        const new_line_index = source.prefix_count + source.new_middle_count + suffix_offset;
        const old_line = indexedTextLine(source.old_text, source.old_line_starts, old_line_index);
        const new_line = indexedTextLine(source.new_text, source.new_line_starts, new_line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(old_line.number),
            .new_line = projectedLineNumber(new_line.number),
            .text = old_line.text,
        };
    }
    section_start += suffix_context_count;

    const suffix_elision_count = source.suffix_count - suffix_context_count;
    if (suffix_elision_count > 0 and ordinal == section_start) {
        return .{
            .op = .elision,
            .text = "",
            .elision_count = suffix_elision_count,
        };
    }
    unreachable;
}

fn appendReviewViewportLine(
    destination: []ReviewLine,
    ordinal: *usize,
    written: *usize,
    start_row: usize,
    line: ReviewLine,
) void {
    if (ordinal.* >= start_row and written.* < destination.len) {
        destination[written.*] = line;
        written.* += 1;
    }
    ordinal.* += 1;
}

const BoundedPreviewError = error{
    OutOfMemory,
    InvalidPreviewOptions,
    PreviewBudgetExceeded,
    ArithmeticOverflow,
};

pub const Stats = struct {
    additions: u32 = 0,
    deletions: u32 = 0,
};

pub const FormatStyles = struct {
    added_fg: []const u8 = "\x1b[38;5;252m",
    removed_fg: []const u8 = "\x1b[38;5;252m",
    context_fg: []const u8 = "\x1b[38;5;245m",
    // Optional accent for the line number and +/- sign only. Empty means the
    // marker stays in the line color (fully monochrome, the historical look).
    added_marker_fg: []const u8 = "",
    removed_marker_fg: []const u8 = "",
    // Optional style for the changed words of a paired removed/added line.
    // Empty leaves the whole line in its line style.
    added_word: []const u8 = "",
    removed_word: []const u8 = "",
    reset: []const u8 = "\x1b[0m",
};

/// The byte range of a changed line that differs from the line it replaces.
pub const ChangedSpan = struct {
    start: usize,
    end: usize,
};

/// Runs longer than this are not paired, so the pairing walk stays bounded.
const max_word_pair_run: usize = 16;

/// Rows on each side of a row that `changedSpan` may read. A caller that
/// passes a window of a longer review must include this many rows around the
/// rows it renders, or stop at the review's own ends, so each run is seen
/// whole.
pub const word_pair_context_rows: usize = 2 * max_word_pair_run + 3;

const ChangeKind = enum { deletion, addition };

fn changeKind(op: anytype) ?ChangeKind {
    return switch (@TypeOf(op)) {
        PreviewOp => switch (op) {
            .deletion => .deletion,
            .addition => .addition,
            .context, .elision, .notice => null,
        },
        LineOp => switch (op) {
            .remove => .deletion,
            .add => .addition,
            .equal => null,
        },
        else => @compileError("unsupported diff line op"),
    };
}

/// The changed span of `lines[index]`, the way git's diff-highlight finds
/// it: when the line sits in a run of N removed lines followed directly by
/// exactly N added lines, the i-th removed line pairs with the i-th added
/// one, and the span is the line minus the prefix and suffix it shares with
/// its pair. Returns null for an unpaired line, when the pair shares no
/// prefix and no suffix, or when nothing is left between them. Span ends fall
/// on UTF-8 boundaries and never split a `\xNN` or `\u{...}` escape, so text
/// that is already terminal-safe encoded keeps each escape whole. `lines` is
/// a slice of any line type with `op` and `text` fields.
pub fn changedSpan(lines: anytype, index: usize) ?ChangedSpan {
    const counterpart = pairedLineIndex(lines, index) orelse return null;
    return spanAgainst(lines[index].text, lines[counterpart].text);
}

fn pairedLineIndex(lines: anytype, index: usize) ?usize {
    const kind = changeKind(lines[index].op) orelse return null;
    const before = countRunBackward(lines, index, kind);
    const run_len = before + countRunForward(lines, index, kind);
    if (run_len > max_word_pair_run) return null;
    const run_start = index - before;
    const run_end = run_start + run_len;
    return switch (kind) {
        .deletion => if (countRunForward(lines, run_end, .addition) == run_len)
            run_end + before
        else
            null,
        .addition => if (countRunBackward(lines, run_start, .deletion) == run_len)
            run_start - run_len + before
        else
            null,
    };
}

/// Lines of `kind` starting at `start`, counted up to one past the cap.
fn countRunForward(lines: anytype, start: usize, kind: ChangeKind) usize {
    var count: usize = 0;
    while (count <= max_word_pair_run and start + count < lines.len and
        changeKind(lines[start + count].op) == kind) count += 1;
    return count;
}

/// Lines of `kind` directly before `end`, counted up to one past the cap.
fn countRunBackward(lines: anytype, end: usize, kind: ChangeKind) usize {
    var count: usize = 0;
    while (count <= max_word_pair_run and count < end and
        changeKind(lines[end - 1 - count].op) == kind) count += 1;
    return count;
}

fn spanAgainst(text: []const u8, other: []const u8) ?ChangedSpan {
    const limit = @min(text.len, other.len);
    var prefix: usize = 0;
    while (prefix < limit and text[prefix] == other[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < limit - prefix and
        text[text.len - 1 - suffix] == other[other.len - 1 - suffix]) suffix += 1;

    const start = spanStartBoundary(text, prefix);
    const end = spanEndBoundary(text, text.len - suffix);
    if (start == 0 and end == text.len) return null;
    if (start >= end) return null;
    return .{ .start = start, .end = end };
}

/// Moves a span start back so it does not split a UTF-8 sequence or an
/// encoded escape; the split character then belongs to the span.
fn spanStartBoundary(text: []const u8, index: usize) usize {
    var boundary = index;
    while (boundary > 0 and boundary < text.len and isUtf8Continuation(text[boundary])) boundary -= 1;
    if (escapeAround(text, boundary)) |escape_start| boundary = escape_start;
    return boundary;
}

/// Moves a span end forward so it does not split a UTF-8 sequence or an
/// encoded escape; the split character then belongs to the span.
fn spanEndBoundary(text: []const u8, index: usize) usize {
    var boundary = index;
    while (boundary < text.len and isUtf8Continuation(text[boundary])) boundary += 1;
    if (escapeAround(text, boundary)) |escape_start| {
        boundary = escape_start + escapeLen(text[escape_start..]);
    }
    return boundary;
}

fn isUtf8Continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

/// The longest escape `text_utils.encodeTerminalSafe` writes, `\u{` and
/// `}` around up to eight hex digits.
const max_escape_len: usize = 12;

/// The start of an escape that begins before `index` and ends after it.
fn escapeAround(text: []const u8, index: usize) ?usize {
    var start = index -| (max_escape_len - 1);
    while (start < index) : (start += 1) {
        const len = escapeLen(text[start..]);
        if (len > 0 and start + len > index) return start;
    }
    return null;
}

/// The length of the `\xNN` or `\u{...}` escape at the start of `text`, or 0.
fn escapeLen(text: []const u8) usize {
    if (text.len < 4 or text[0] != '\\') return 0;
    if (text[1] == 'x') {
        return if (std.ascii.isHex(text[2]) and std.ascii.isHex(text[3])) 4 else 0;
    }
    if (text[1] != 'u' or text[2] != '{') return 0;
    var index: usize = 3;
    while (index < text.len and index < max_escape_len) : (index += 1) {
        if (text[index] == '}') return if (index > 3) index + 1 else 0;
        if (!std.ascii.isHex(text[index])) return 0;
    }
    return 0;
}

pub fn compute(alloc: Allocator, old_text: []const u8, new_text: []const u8) ![]DiffLine {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(alloc);

    try appendLines(alloc, &old_lines, old_text);
    try appendLines(alloc, &new_lines, new_text);
    try appendTrailingNewlineMarker(alloc, &old_lines, &new_lines, old_text, new_text);

    const old_len = old_lines.items.len;
    const new_len = new_lines.items.len;

    var prefix: usize = 0;
    while (prefix < old_len and prefix < new_len and
        std.mem.eql(u8, old_lines.items[prefix], new_lines.items[prefix])) : (prefix += 1)
    {}
    var suffix: usize = 0;
    while (suffix < old_len - prefix and suffix < new_len - prefix and
        std.mem.eql(u8, old_lines.items[old_len - 1 - suffix], new_lines.items[new_len - 1 - suffix])) : (suffix += 1)
    {}
    const mid_old = old_len - prefix - suffix;
    const mid_new = new_len - prefix - suffix;

    var result: std.ArrayList(DiffLine) = .empty;
    errdefer result.deinit(alloc);

    if (mid_old == 0 and mid_new == 0) {
        try result.ensureTotalCapacity(alloc, old_len);
        for (old_lines.items, 0..) |line, i| {
            result.appendAssumeCapacity(.{
                .op = .equal,
                .old_num = @intCast(i + 1),
                .new_num = @intCast(i + 1),
                .text = line,
            });
        }
        return result.toOwnedSlice(alloc);
    }

    const old_mid = old_lines.items[prefix .. prefix + mid_old];
    const new_mid = new_lines.items[prefix .. prefix + mid_new];
    const stride = mid_new + 1;

    const table = try alloc.alloc(u32, (mid_old + 1) * stride);
    defer alloc.free(table);
    @memset(table, 0);

    var old_index: usize = 1;
    while (old_index <= mid_old) : (old_index += 1) {
        var new_index: usize = 1;
        while (new_index <= mid_new) : (new_index += 1) {
            if (std.mem.eql(u8, old_mid[old_index - 1], new_mid[new_index - 1])) {
                table[old_index * stride + new_index] = table[(old_index - 1) * stride + new_index - 1] + 1;
            } else {
                const left = table[old_index * stride + new_index - 1];
                const up = table[(old_index - 1) * stride + new_index];
                table[old_index * stride + new_index] = @max(left, up);
            }
        }
    }

    var suf_index: usize = 0;
    while (suf_index < suffix) : (suf_index += 1) {
        const oi = old_len - suf_index;
        const ni = new_len - suf_index;
        try result.append(alloc, .{
            .op = .equal,
            .old_num = @intCast(oi),
            .new_num = @intCast(ni),
            .text = old_lines.items[oi - 1],
        });
    }

    var old_cursor = mid_old;
    var new_cursor = mid_new;
    while (old_cursor > 0 or new_cursor > 0) {
        if (old_cursor > 0 and new_cursor > 0 and std.mem.eql(u8, old_mid[old_cursor - 1], new_mid[new_cursor - 1])) {
            try result.append(alloc, .{
                .op = .equal,
                .old_num = @intCast(prefix + old_cursor),
                .new_num = @intCast(prefix + new_cursor),
                .text = old_mid[old_cursor - 1],
            });
            old_cursor -= 1;
            new_cursor -= 1;
        } else if (new_cursor > 0 and (old_cursor == 0 or table[old_cursor * stride + new_cursor - 1] >= table[(old_cursor - 1) * stride + new_cursor])) {
            try result.append(alloc, .{
                .op = .add,
                .new_num = @intCast(prefix + new_cursor),
                .text = new_mid[new_cursor - 1],
            });
            new_cursor -= 1;
        } else {
            try result.append(alloc, .{
                .op = .remove,
                .old_num = @intCast(prefix + old_cursor),
                .text = old_mid[old_cursor - 1],
            });
            old_cursor -= 1;
        }
    }

    var pre_cursor = prefix;
    while (pre_cursor > 0) : (pre_cursor -= 1) {
        try result.append(alloc, .{
            .op = .equal,
            .old_num = @intCast(pre_cursor),
            .new_num = @intCast(pre_cursor),
            .text = old_lines.items[pre_cursor - 1],
        });
    }

    std.mem.reverse(DiffLine, result.items);
    return result.toOwnedSlice(alloc);
}

pub fn buildBoundedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    try validatePreviewOptions(options);

    const old_marker = trailingNewlineMarker(old_text, new_text, true);
    const new_marker = trailingNewlineMarker(old_text, new_text, false);
    const old_line_count = try checkedAdd(countTextLines(old_text), @intFromBool(old_marker != null));
    const new_line_count = try checkedAdd(countTextLines(new_text), @intFromBool(new_marker != null));
    if (try previewUsesCompute(old_line_count, new_line_count, options)) {
        return buildComputedPreview(alloc, old_text, new_text, options);
    }
    return buildFallbackPreview(
        alloc,
        old_text,
        new_text,
        old_marker,
        new_marker,
        options,
    );
}

const FileChangeFullView = struct {
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
};

pub fn formatFileChangePayload(
    alloc: Allocator,
    full_alloc: Allocator,
    preview: FileChangePreview,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !DiffEntryPayload {
    const additions = std.math.cast(u32, preview.additions) orelse
        return error.DiffStatOverflow;
    const deletions = std.math.cast(u32, preview.deletions) orelse
        return error.DiffStatOverflow;
    const formatted_preview = try formatFileChangePreview(alloc, preview, styles);
    errdefer alloc.free(formatted_preview);
    const full = formatFileChangeFullDiff(
        full_alloc,
        previous_content,
        full_view,
        styles,
    ) catch |err| blk: {
        debug_trace.logf(
            "tool",
            "committed file full diff formatting unavailable err={s}",
            .{@errorName(err)},
        );
        break :blk null;
    };
    return .{
        .preview = formatted_preview,
        .additions = additions,
        .deletions = deletions,
        .full = full,
    };
}

pub fn formatPersistedFileChangePayload(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
    styles: FormatStyles,
) !DiffEntryPayload {
    const lines = try previewLinesForPresentation(alloc, presentation.lines);
    defer alloc.free(lines);
    const full_view = if (presentation.after_content) |after_content| if (presentation.lifecycle_id) |lifecycle_id|
        FileChangeFullView{
            .after_content = after_content,
            .lifecycle_id = lifecycle_id,
        }
    else
        null else null;
    var payload = try formatFileChangePayload(
        alloc,
        alloc,
        .{
            .path = presentation.path,
            .lines = lines,
            .additions = presentation.additions,
            .deletions = presentation.deletions,
            .truncated = presentation.truncated,
        },
        presentation.previous_content,
        full_view,
        styles,
    );
    // Captured rows and inline snapshots never coexist, so this never
    // replaces a full diff built above.
    if (payload.full == null) payload.full = capturedFullDiff(alloc, presentation, styles);
    return payload;
}

/// The full diff a presentation's captured rows restore, or null when it has
/// none or they cannot be formatted, which leaves the preview.
fn capturedFullDiff(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
    styles: FormatStyles,
) ?FullDiff {
    const rows = presentation.review_lines orelse return null;
    const lifecycle_id = presentation.lifecycle_id orelse return null;
    return formatCapturedFullDiff(alloc, rows, lifecycle_id, styles) catch |err| {
        debug_trace.logf(
            "tool",
            "persisted file full diff formatting unavailable err={s}",
            .{@errorName(err)},
        );
        return null;
    };
}

pub fn formatFileChangeFullDiff(
    alloc: Allocator,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !?FullDiff {
    const snapshot = full_view orelse return null;
    var review = try FileReview.init(
        alloc,
        previous_content orelse "",
        snapshot.after_content,
    );
    defer review.deinit(alloc);
    var viewport = try review.viewport(alloc, 0, review.rowCount());
    defer viewport.deinit(alloc);

    const content = try formatFileChangeReviewLines(alloc, viewport.lines, styles);
    errdefer alloc.free(content);
    const call_id = try alloc.dupe(u8, snapshot.lifecycle_id.call_id);
    errdefer alloc.free(call_id);
    return .{
        .content = content,
        .lifecycle_id = .{
            .turn_id = snapshot.lifecycle_id.turn_id,
            .step_id = snapshot.lifecycle_id.step_id,
            .call_id = call_id,
        },
    };
}

fn formatFileChangeReviewLines(
    alloc: Allocator,
    lines: []const ReviewLine,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (lines, 0..) |line, index| {
        var elision_text: ElisionText = undefined;
        const text = if (line.op == .elision)
            reviewElisionText(&elision_text, line.elision_count)
        else
            line.text;
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = text,
            .word_span = formatWordSpan(lines, index, styles),
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

/// Holds the longest elision text, a 20-digit count and its label.
const ElisionText = [64]u8;

fn reviewElisionText(buffer: *ElisionText, count: usize) []const u8 {
    return std.mem.print(buffer, "{d} unchanged lines ⋯", .{count}) catch unreachable;
}

/// The rows of a committed edit's full diff, kept so a resumed session shows
/// the same full diff without the file snapshots it was built from.
const CapturedReview = struct {
    /// Owned by the caller. Elision rows carry their rendered text. When rows
    /// were left out, the last row is a notice that says how many.
    rows: []types.CommittedFilePresentationLine,
    /// Rows of the full diff left out because the text budget ran out.
    omitted_rows: usize,
};

/// Captures the rows `formatFileChangeFullDiff` shows for the same contents.
/// Every row's text, plus one byte per row, counts against `max_text_bytes`;
/// once the next row would exceed it, the remaining rows are replaced by one
/// notice row. Borrows both contents only for the duration of the call and
/// builds temporary diff state in `scratch_alloc` so `alloc` retains only the
/// captured rows (safe when `alloc` is a long-lived turn arena).
pub fn captureReviewLines(
    alloc: Allocator,
    scratch_alloc: Allocator,
    previous_content: ?[]const u8,
    after_content: []const u8,
    max_text_bytes: usize,
) FileReviewError!CapturedReview {
    var review = try FileReview.init(scratch_alloc, previous_content orelse "", after_content);
    defer review.deinit(scratch_alloc);

    var capture = ReviewCapture{ .alloc = alloc, .max_text_bytes = max_text_bytes };
    errdefer capture.deinit();
    if (review.additions == 0 and review.deletions == 0) {
        capture.append(.{ .op = .notice, .text = "No content changes" });
    } else switch (review.mode) {
        .computed => |source| visitComputedReviewRows(source, &capture),
        .fallback => |fallback| {
            const row_count = review.rowCount();
            var ordinal: usize = 0;
            while (ordinal < row_count and !capture.isFull()) : (ordinal += 1) {
                capture.append(fallbackReviewLineAt(fallback, ordinal));
            }
        },
    }
    if (capture.failed) return error.OutOfMemory;

    const omitted_rows = review.rowCount() - capture.rows.items.len;
    if (omitted_rows > 0) {
        const notice = try alloc.print("{d} more rows not saved ⋯", .{omitted_rows});
        errdefer alloc.free(notice);
        try capture.rows.append(alloc, .{ .kind = .notice, .text = notice });
    }
    return .{
        .rows = try capture.rows.toOwnedSlice(alloc),
        .omitted_rows = omitted_rows,
    };
}

/// Review-row visitor that copies rows until their text reaches the budget.
/// Visitors cannot return errors, so an allocation failure ends the walk
/// and is reported through `failed`.
const ReviewCapture = struct {
    alloc: Allocator,
    max_text_bytes: usize,
    rows: std.ArrayList(types.CommittedFilePresentationLine) = .empty,
    text_bytes: usize = 0,
    budget_reached: bool = false,
    failed: bool = false,

    fn deinit(self: *ReviewCapture) void {
        for (self.rows.items) |row| self.alloc.free(@constCast(row.text));
        self.rows.deinit(self.alloc);
    }

    fn append(self: *ReviewCapture, line: ReviewLine) void {
        if (self.isFull()) return;
        var elision_text: ElisionText = undefined;
        const text = if (line.op == .elision)
            reviewElisionText(&elision_text, line.elision_count)
        else
            line.text;
        // Saved text must be valid UTF-8, so invalid bytes are kept as the
        // escapes the renderer shows for them.
        const owned_text = text_utils.dupeValidUtf8(self.alloc, text) catch {
            self.failed = true;
            return;
        };
        const charge = owned_text.len +| 1;
        if (self.text_bytes +| charge > self.max_text_bytes) {
            self.alloc.free(owned_text);
            self.budget_reached = true;
            return;
        }
        self.rows.append(self.alloc, .{
            .kind = presentationLineKind(line.op),
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = owned_text,
        }) catch {
            self.alloc.free(owned_text);
            self.failed = true;
            return;
        };
        self.text_bytes += charge;
    }

    fn isFull(self: ReviewCapture) bool {
        return self.budget_reached or self.failed;
    }
};

pub fn presentationLineKind(op: PreviewOp) types.CommittedFilePresentationLineKind {
    return switch (op) {
        .context => .context,
        .addition => .addition,
        .deletion => .deletion,
        .elision => .elision,
        .notice => .notice,
    };
}

fn previewOpForPresentationLine(kind: types.CommittedFilePresentationLineKind) PreviewOp {
    return switch (kind) {
        .context => .context,
        .addition => .addition,
        .deletion => .deletion,
        .elision => .elision,
        .notice => .notice,
    };
}

/// Borrows each line's text. Caller frees only the returned slice.
fn previewLinesForPresentation(
    alloc: Allocator,
    lines: []const types.CommittedFilePresentationLine,
) ![]PreviewLine {
    const preview_lines = try alloc.alloc(PreviewLine, lines.len);
    for (lines, preview_lines) |line, *preview_line| {
        preview_line.* = .{
            .op = previewOpForPresentationLine(line.kind),
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = line.text,
        };
    }
    return preview_lines;
}

/// Renders captured review rows exactly as `formatFileChangeFullDiff` renders
/// the review they came from.
fn formatCapturedFullDiff(
    alloc: Allocator,
    rows: []const types.CommittedFilePresentationLine,
    lifecycle_id: types.ToolLifecycleId,
    styles: FormatStyles,
) !FullDiff {
    const lines = try previewLinesForPresentation(alloc, rows);
    defer alloc.free(lines);
    const content = try formatPreviewLines(alloc, lines, styles);
    errdefer alloc.free(content);
    const call_id = try alloc.dupe(u8, lifecycle_id.call_id);
    return .{
        .content = content,
        .lifecycle_id = .{ .turn_id = lifecycle_id.turn_id, .step_id = lifecycle_id.step_id, .call_id = call_id },
    };
}

pub fn formatFileChangePreview(
    alloc: Allocator,
    preview: FileChangePreview,
    styles: FormatStyles,
) ![]u8 {
    return formatPreviewLines(alloc, preview.lines, styles);
}

fn formatPreviewLines(
    alloc: Allocator,
    lines: []const PreviewLine,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (lines, 0..) |line, index| {
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = line.text,
            .word_span = formatWordSpan(lines, index, styles),
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

const DiffRenderLine = struct {
    op: PreviewOp,
    line_number: ?u32,
    gutter_width: usize,
    text: []const u8,
    /// Bytes of `text` drawn in the op's word style, when it has one.
    word_span: ?ChangedSpan = null,
};

/// The changed span of `lines[index]`, or null when neither word style is
/// set, so themes without word styles skip the pairing walk.
fn formatWordSpan(lines: anytype, index: usize, styles: FormatStyles) ?ChangedSpan {
    if (styles.added_word.len == 0 and styles.removed_word.len == 0) return null;
    return changedSpan(lines, index);
}

fn appendDiffRenderLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: DiffRenderLine,
    styles: FormatStyles,
) !void {
    const line_style = previewLineStyle(line.op, styles);
    const marker_style = previewMarkerStyle(line.op, styles);
    const word_style = previewWordStyle(line.op, styles);
    const accent = marker_style.len != 0;

    try out.appendSlice(alloc, line_style);
    try out.appendSlice(alloc, "  │ ");
    // The number and sign carry the accent; the text falls back to the line
    // color so only the marker is colored.
    if (accent) try out.appendSlice(alloc, marker_style);
    try appendDiffLineNumber(alloc, out, line.line_number, line.gutter_width);
    try out.append(alloc, ' ');
    try out.append(alloc, previewLineSign(line.op));
    if (accent) try out.appendSlice(alloc, line_style);
    try out.append(alloc, ' ');
    // A row's text comes from a file and can hold escape sequences, C1
    // controls, or invalid UTF-8, which the frame's emulator or the user's
    // terminal would act on if written raw.
    if (line.word_span != null and word_style.len != 0) {
        const span = line.word_span.?;
        const text = line.text;
        const start = @min(span.start, text.len);
        const end = @min(@max(span.end, start), text.len);
        try appendTerminalSafeSegment(alloc, out, text[0..start], false);
        try out.appendSlice(alloc, word_style);
        try appendTerminalSafeSegment(alloc, out, text[start..end], end == text.len);
        try out.appendSlice(alloc, shared_theme.closingFor(word_style));
        try out.appendSlice(alloc, line_style);
        try appendTerminalSafeSegment(alloc, out, text[end..], true);
    } else {
        try text_utils.appendTerminalSafeLine(alloc, out, line.text);
    }
    try out.appendSlice(alloc, styles.reset);
    try out.append(alloc, '\n');
}

/// Appends one piece of a line as `text_utils.appendTerminalSafeLine` writes
/// it within the whole line. That function drops a trailing carriage return,
/// which is right only at the end of the line, so a piece that ends before it
/// keeps the escape the whole line would show.
fn appendTerminalSafeSegment(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    segment: []const u8,
    line_end: bool,
) !void {
    if (line_end or segment.len == 0 or segment[segment.len - 1] != '\r') {
        return text_utils.appendTerminalSafeLine(alloc, out, segment);
    }
    try text_utils.appendTerminalSafeLine(alloc, out, segment[0 .. segment.len - 1]);
    try out.print(alloc, "{f}", .{text_utils.terminalSafe("\r")});
}

fn appendDiffElisionLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    gutter_width: usize,
    styles: FormatStyles,
) !void {
    try appendDiffRenderLine(alloc, out, .{
        .op = .elision,
        .line_number = null,
        .gutter_width = gutter_width,
        .text = "⋯",
    }, styles);
}

fn previewLineStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_fg,
        .deletion => styles.removed_fg,
        .context, .elision, .notice => styles.context_fg,
    };
}

fn previewWordStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_word,
        .deletion => styles.removed_word,
        .context, .elision, .notice => "",
    };
}

fn previewMarkerStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_marker_fg,
        .deletion => styles.removed_marker_fg,
        .context, .elision, .notice => "",
    };
}

fn previewLineSign(op: PreviewOp) u8 {
    return switch (op) {
        .addition => '+',
        .deletion => '-',
        .context, .elision, .notice => ' ',
    };
}

fn appendDiffLineNumber(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line_number: ?u32,
    width: usize,
) !void {
    var number_buffer: [10]u8 = undefined;
    const number = if (line_number) |value|
        try std.mem.print(&number_buffer, "{d}", .{value})
    else
        "";
    try out.appendNTimes(alloc, ' ', width - number.len);
    try out.appendSlice(alloc, number);
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) remaining /= 10;
    return digits;
}

fn diffPreviewOp(op: LineOp) PreviewOp {
    return switch (op) {
        .equal => .context,
        .add => .addition,
        .remove => .deletion,
    };
}

fn countStats(diff: []const DiffLine) Stats {
    var stats: Stats = .{};
    for (diff) |line| {
        switch (line.op) {
            .equal => {},
            .add => stats.additions += 1,
            .remove => stats.deletions += 1,
        }
    }
    return stats;
}

pub const context_lines: usize = 2;
const max_display_lines: usize = 6;

fn formatUnified(
    alloc: Allocator,
    diff: []const DiffLine,
    styles: FormatStyles,
    path: ?[]const u8,
    kind: EditKind,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    _ = kind;
    _ = path;

    const include = try alloc.alloc(bool, diff.len);
    defer alloc.free(include);
    @memset(include, false);

    for (diff, 0..) |line, index| {
        if (line.op == .equal) continue;
        const start = if (index >= context_lines) index - context_lines else 0;
        const end = @min(index + context_lines + 1, diff.len);
        for (start..end) |include_index| {
            include[include_index] = true;
        }
    }

    var max_num: u32 = 1;
    for (diff, 0..) |line, index| {
        if (!include[index]) continue;
        const line_num = line.new_num orelse line.old_num orelse 0;
        if (line_num > max_num) max_num = line_num;
    }
    const gutter = decimalDigits(max_num);

    var prev_included = false;
    var emitted_any = false;
    var emitted_lines: usize = 0;
    for (diff, 0..) |line, index| {
        if (!include[index]) {
            prev_included = false;
            continue;
        }
        if (emitted_lines >= max_display_lines) {
            try appendDiffElisionLine(alloc, &out, gutter, styles);
            break;
        }
        if (!prev_included and emitted_any) {
            try appendDiffElisionLine(alloc, &out, gutter, styles);
        }

        try appendDiffRenderLine(alloc, &out, .{
            .op = diffPreviewOp(line.op),
            .line_number = line.new_num orelse line.old_num,
            .gutter_width = gutter,
            .text = line.text,
            .word_span = formatWordSpan(diff, index, styles),
        }, styles);

        prev_included = true;
        emitted_any = true;
        emitted_lines += 1;
    }

    return out.toOwnedSlice(alloc);
}

const canonical_max_indexed_lines: usize = 16_384;
const canonical_max_matrix_cells: usize = 1_000_000;

const SelectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

const SelectionPlan = struct {
    output_count: usize,
    head_count: usize,
    tail_count: usize,
    truncated: bool,
};

const TextLine = struct {
    number: usize,
    text: []const u8,
};

const ForwardLineIterator = struct {
    text: []const u8,
    cursor: usize = 0,
    next_number: usize = 1,

    fn next(self: *ForwardLineIterator) ?TextLine {
        if (self.cursor >= self.text.len) return null;

        const start = self.cursor;
        const newline = std.mem.findScalarPos(u8, self.text, start, '\n');
        const end = newline orelse self.text.len;
        self.cursor = if (newline) |index| index + 1 else self.text.len;

        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..end],
        };
        self.next_number +|= 1;
        return result;
    }
};

const ReverseLineIterator = struct {
    text: []const u8,
    end: usize,
    next_number: usize,

    fn init(text: []const u8, line_count: usize) ReverseLineIterator {
        return .{
            .text = text,
            .end = text.len,
            .next_number = line_count,
        };
    }

    fn next(self: *ReverseLineIterator) ?TextLine {
        if (self.end == 0) return null;

        const logical_end = if (self.text[self.end - 1] == '\n') self.end - 1 else self.end;
        var start = logical_end;
        while (start > 0 and self.text[start - 1] != '\n') start -= 1;
        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..logical_end],
        };
        self.end = start;
        self.next_number -= 1;
        return result;
    }
};

fn validatePreviewOptions(options: PreviewOptions) BoundedPreviewError!void {
    if (options.max_lines == 0 or options.max_lines > max_preview_lines or
        options.max_indexed_lines == 0 or options.max_indexed_lines > canonical_max_indexed_lines or
        options.max_matrix_cells == 0 or options.max_matrix_cells > canonical_max_matrix_cells or
        options.max_encoded_line_bytes == 0 or options.max_encoded_line_bytes > max_encoded_line_bytes or
        options.max_encoded_preview_bytes == 0 or options.max_encoded_preview_bytes > max_encoded_preview_bytes)
    {
        return error.InvalidPreviewOptions;
    }
}

fn previewUsesCompute(
    old_line_count: usize,
    new_line_count: usize,
    options: PreviewOptions,
) BoundedPreviewError!bool {
    try validatePreviewOptions(options);

    const indexed_lines = try checkedAdd(old_line_count, new_line_count);
    if (indexed_lines > options.max_indexed_lines) return false;
    return try checkedMul(
        try checkedAdd(old_line_count, 1),
        try checkedAdd(new_line_count, 1),
    ) <= options.max_matrix_cells;
}

fn buildComputedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const full_diff = compute(alloc, old_text, new_text) catch
        return error.OutOfMemory;
    defer alloc.free(full_diff);

    var additions: usize = 0;
    var deletions: usize = 0;
    for (full_diff) |line| {
        switch (line.op) {
            .equal => {},
            .add => additions = try checkedAdd(additions, 1),
            .remove => deletions = try checkedAdd(deletions, 1),
        }
    }

    const total_changed = try checkedAdd(additions, deletions);
    var selected: [max_preview_lines]SelectedLine = undefined;
    const selection = selectComputedLines(
        full_diff,
        total_changed,
        options.max_lines,
        &selected,
    );

    return materializeProjection(
        alloc,
        selected[0..selection.output_count],
        additions,
        deletions,
        selection.truncated,
        options,
    );
}

const ComputedSelection = struct {
    output_count: usize,
    truncated: bool,
};

fn selectComputedLines(
    full_diff: []const DiffLine,
    total_changed: usize,
    max_lines: usize,
    selected: *[max_preview_lines]SelectedLine,
) ComputedSelection {
    if (total_changed == 0) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
        return .{ .output_count = 1, .truncated = false };
    }
    if (total_changed > max_lines) {
        const plan = selectionPlan(total_changed, max_lines);
        initializeSelection(selected, plan);
        var ordinal: usize = 0;
        for (full_diff) |line| {
            const projected = selectedLineFromDiff(line) orelse continue;
            retainSelected(
                selected,
                ordinal,
                total_changed,
                plan,
                projected,
            );
            ordinal += 1;
        }
        return .{
            .output_count = plan.output_count,
            .truncated = true,
        };
    }

    var first_changed: ?usize = null;
    var last_changed: usize = 0;
    var hunk_count: usize = 0;
    var in_hunk = false;
    for (full_diff, 0..) |line, index| {
        if (line.op == .equal) {
            in_hunk = false;
            continue;
        }
        if (!in_hunk) {
            hunk_count += 1;
            in_hunk = true;
        }
        if (first_changed == null) first_changed = index;
        last_changed = index;
    }

    const first = first_changed.?;
    const before = if (first > 0 and full_diff[first - 1].op == .equal)
        first - 1
    else
        null;
    const after = if (last_changed + 1 < full_diff.len and
        full_diff[last_changed + 1].op == .equal)
        last_changed + 1
    else
        null;
    const context_slots = max_lines - total_changed;
    const include_both = hunk_count == 1 and
        before != null and
        after != null and
        context_slots >= 2;
    const include_before = include_both or
        (hunk_count == 1 and
            before != null and
            after == null and
            context_slots >= 1);
    const include_after = include_both or
        (hunk_count == 1 and
            before == null and
            after != null and
            context_slots >= 1);

    var output_count: usize = 0;
    if (include_before) {
        selected[output_count] = selectedContextLine(
            full_diff[before.?],
        );
        output_count += 1;
    }
    for (full_diff) |line| {
        const projected = selectedLineFromDiff(line) orelse continue;
        selected[output_count] = projected;
        output_count += 1;
    }
    if (include_after) {
        selected[output_count] = selectedContextLine(
            full_diff[after.?],
        );
        output_count += 1;
    }
    return .{ .output_count = output_count, .truncated = false };
}

fn selectedLineFromDiff(line: DiffLine) ?SelectedLine {
    return switch (line.op) {
        .equal => null,
        .add => .{
            .op = .addition,
            .new_line = line.new_num,
            .text = line.text,
        },
        .remove => .{
            .op = .deletion,
            .old_line = line.old_num,
            .text = line.text,
        },
    };
}

fn selectedContextLine(line: DiffLine) SelectedLine {
    std.debug.assert(line.op == .equal);
    return .{
        .op = .context,
        .old_line = line.old_num,
        .new_line = line.new_num,
        .text = line.text,
    };
}

fn buildFallbackPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const old_normal_count = countTextLines(old_text);
    const new_normal_count = countTextLines(new_text);
    const comparable_count = @min(old_normal_count, new_normal_count);

    var prefix_count: usize = 0;
    var old_forward = ForwardLineIterator{ .text = old_text };
    var new_forward = ForwardLineIterator{ .text = new_text };
    while (prefix_count < comparable_count) {
        const old_line = old_forward.next().?;
        const new_line = new_forward.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        prefix_count += 1;
    }

    var suffix_count: usize = 0;
    var old_reverse = ReverseLineIterator.init(old_text, old_normal_count);
    var new_reverse = ReverseLineIterator.init(new_text, new_normal_count);
    while (prefix_count + suffix_count < comparable_count) {
        const old_line = old_reverse.next().?;
        const new_line = new_reverse.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        suffix_count += 1;
    }

    const old_middle_count = old_normal_count - prefix_count - suffix_count;
    const new_middle_count = new_normal_count - prefix_count - suffix_count;
    const deletions = try checkedAdd(old_middle_count, @intFromBool(old_marker != null));
    const additions = try checkedAdd(new_middle_count, @intFromBool(new_marker != null));
    const total_changed = try checkedAdd(additions, deletions);
    const plan = selectionPlan(total_changed, options.max_lines);
    var selected: [max_preview_lines]SelectedLine = undefined;
    initializeSelection(&selected, plan);

    var ordinal: usize = 0;
    old_forward = .{ .text = old_text };
    for (0..prefix_count) |_| _ = old_forward.next();
    for (0..old_middle_count) |_| {
        const line = old_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    new_forward = .{ .text = new_text };
    for (0..prefix_count) |_| _ = new_forward.next();
    for (0..new_middle_count) |_| {
        const line = new_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    if (old_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(try checkedAdd(old_normal_count, 1)),
            .text = marker,
        });
        ordinal += 1;
    }
    if (new_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(try checkedAdd(new_normal_count, 1)),
            .text = marker,
        });
    }

    return materializeProjection(
        alloc,
        selected[0..plan.output_count],
        additions,
        deletions,
        plan.truncated,
        options,
    );
}

fn materializeProjection(
    alloc: Allocator,
    selected: []const SelectedLine,
    additions: usize,
    deletions: usize,
    initially_truncated: bool,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    if (selected.len > options.max_lines) return error.PreviewBudgetExceeded;

    const lines = try alloc.alloc(ProjectedLine, selected.len);
    errdefer alloc.free(lines);

    var initialized: usize = 0;
    errdefer for (lines[0..initialized]) |line| alloc.free(line.text);

    var encoded_bytes: usize = 0;
    var truncated = initially_truncated;
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    for (selected) |source| {
        retained_additions += @intFromBool(source.op == .addition);
        retained_deletions += @intFromBool(source.op == .deletion);
    }
    const omitted_additions = additions - retained_additions;
    const omitted_deletions = deletions - retained_deletions;
    for (selected, 0..) |source, index| {
        const remaining = options.max_encoded_preview_bytes - encoded_bytes;
        const row_limit = @min(options.max_encoded_line_bytes, remaining);
        var elision_buffer: [64]u8 = undefined;
        const source_text = if (source.op == .elision)
            formatElisionText(
                &elision_buffer,
                omitted_additions,
                omitted_deletions,
            )
        else
            source.text;
        const encoded = try text_utils.encodeTerminalSafe(
            alloc,
            source_text,
            row_limit,
        );
        lines[index] = .{
            .op = source.op,
            .old_line = source.old_line,
            .new_line = source.new_line,
            .text = encoded.bytes,
        };
        initialized += 1;
        encoded_bytes += encoded.bytes.len;
        truncated = truncated or encoded.truncated;
    }

    return .{
        .lines = lines,
        .additions = additions,
        .deletions = deletions,
        .truncated = truncated,
    };
}

fn selectionPlan(total_changed: usize, max_lines: usize) SelectionPlan {
    if (total_changed == 0) {
        return .{
            .output_count = 1,
            .head_count = 0,
            .tail_count = 0,
            .truncated = false,
        };
    }
    if (total_changed <= max_lines) {
        return .{
            .output_count = total_changed,
            .head_count = total_changed,
            .tail_count = 0,
            .truncated = false,
        };
    }

    const retained_lines = max_lines - 1;
    const head_count = (retained_lines + 1) / 2;
    return .{
        .output_count = max_lines,
        .head_count = head_count,
        .tail_count = retained_lines - head_count,
        .truncated = true,
    };
}

fn initializeSelection(
    selected: *[max_preview_lines]SelectedLine,
    plan: SelectionPlan,
) void {
    if (plan.output_count == 1 and plan.head_count == 0 and !plan.truncated) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
    } else if (plan.truncated) {
        selected[plan.head_count] = .{ .op = .elision, .text = "" };
    }
}

fn formatElisionText(
    buffer: *[64]u8,
    omitted_additions: usize,
    omitted_deletions: usize,
) []const u8 {
    std.debug.assert(omitted_additions > 0 or omitted_deletions > 0);
    var end: usize = 0;

    if (omitted_additions > 0 and omitted_deletions > 0) {
        const prefix = "⋯ +";
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted_additions, 10, .lower, .{});

        const separator = " -";
        @memcpy(buffer[end..][0..separator.len], separator);
        end += separator.len;
        end += std.fmt.printInt(buffer[end..], omitted_deletions, 10, .lower, .{});
    } else {
        const prefix = if (omitted_additions > 0) "⋯ +" else "⋯ -";
        const omitted = if (omitted_additions > 0) omitted_additions else omitted_deletions;
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted, 10, .lower, .{});
    }

    const suffix = " omitted";
    @memcpy(buffer[end..][0..suffix.len], suffix);
    end += suffix.len;
    return buffer[0..end];
}

fn selectionSlot(
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
) ?usize {
    if (!plan.truncated) return ordinal;
    if (ordinal < plan.head_count) return ordinal;

    const tail_start = total_changed - plan.tail_count;
    if (ordinal >= tail_start) {
        return plan.head_count + 1 + ordinal - tail_start;
    }
    return null;
}

fn retainSelected(
    selected: *[max_preview_lines]SelectedLine,
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
    line: SelectedLine,
) void {
    if (selectionSlot(ordinal, total_changed, plan)) |slot| {
        selected[slot] = line;
    }
}

fn countTextLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    if (text[text.len - 1] != '\n') count += 1;
    return count;
}

fn indexLineStarts(alloc: Allocator, text: []const u8) Allocator.Error![]usize {
    const starts = try alloc.alloc(usize, countTextLines(text));
    var cursor: usize = 0;
    for (starts) |*start| {
        start.* = cursor;
        cursor = if (std.mem.findScalarPos(u8, text, cursor, '\n')) |newline|
            newline + 1
        else
            text.len;
    }
    return starts;
}

fn indexedTextLine(text: []const u8, starts: []const usize, index: usize) TextLine {
    const start = starts[index];
    const end = if (index + 1 < starts.len)
        starts[index + 1] - 1
    else if (text.len > 0 and text[text.len - 1] == '\n')
        text.len - 1
    else
        text.len;
    return .{
        .number = index + 1,
        .text = text[start..end],
    };
}

fn trailingNewlineMarker(
    old_text: []const u8,
    new_text: []const u8,
    old_side: bool,
) ?[]const u8 {
    if (old_text.len == 0 or new_text.len == 0) return null;
    const old_has_trailing_newline = std.mem.endsWith(u8, old_text, "\n");
    const new_has_trailing_newline = std.mem.endsWith(u8, new_text, "\n");
    if (old_has_trailing_newline == new_has_trailing_newline) return null;
    if (old_side and old_has_trailing_newline) return trailing_newline_removed_marker;
    if (!old_side and new_has_trailing_newline) return trailing_newline_added_marker;
    return null;
}

fn checkedAdd(a: usize, b: usize) BoundedPreviewError!usize {
    return std.math.add(usize, a, b) catch error.ArithmeticOverflow;
}

fn checkedMul(a: usize, b: usize) BoundedPreviewError!usize {
    return std.math.mul(usize, a, b) catch error.ArithmeticOverflow;
}

fn projectedLineNumber(number: usize) ?u32 {
    if (number > std.math.maxInt(u32)) return null;
    return @intCast(number);
}

fn appendLines(alloc: Allocator, lines: *std.ArrayList([]const u8), text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            try lines.append(alloc, text[start..index]);
            start = index + 1;
        }
    }
    if (start < text.len) {
        try lines.append(alloc, text[start..]);
    }
}

fn appendTrailingNewlineMarker(
    alloc: Allocator,
    old_lines: *std.ArrayList([]const u8),
    new_lines: *std.ArrayList([]const u8),
    old_text: []const u8,
    new_text: []const u8,
) !void {
    if (old_text.len == 0 or new_text.len == 0) return;
    const old_has_trailing_newline = std.mem.endsWith(u8, old_text, "\n");
    const new_has_trailing_newline = std.mem.endsWith(u8, new_text, "\n");
    if (old_has_trailing_newline == new_has_trailing_newline) return;

    if (old_has_trailing_newline) {
        try old_lines.append(alloc, trailing_newline_removed_marker);
    } else {
        try new_lines.append(alloc, trailing_newline_added_marker);
    }
}

test "compute: identical inputs produce only equal ops" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nb\nc\n", "a\nb\nc\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 3), diff.len);
    for (diff) |line| {
        try std.testing.expectEqual(LineOp.equal, line.op);
    }
    try std.testing.expectEqual(Stats{}, countStats(diff));
}

test "compute: pure insert in the middle" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nb\n", "a\nX\nb\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 3), diff.len);
    try std.testing.expectEqual(LineOp.equal, diff[0].op);
    try std.testing.expectEqual(LineOp.add, diff[1].op);
    try std.testing.expectEqualStrings("X", diff[1].text);
    try std.testing.expectEqual(@as(?u32, null), diff[1].old_num);
    try std.testing.expectEqual(@as(?u32, 2), diff[1].new_num);
    try std.testing.expectEqual(LineOp.equal, diff[2].op);
    try std.testing.expectEqual(Stats{ .additions = 1 }, countStats(diff));
}

test "compute: pure delete" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nb\nc\n", "a\nc\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 3), diff.len);
    try std.testing.expectEqual(LineOp.remove, diff[1].op);
    try std.testing.expectEqualStrings("b", diff[1].text);
    try std.testing.expectEqual(@as(?u32, 2), diff[1].old_num);
    try std.testing.expectEqual(@as(?u32, null), diff[1].new_num);
    try std.testing.expectEqual(Stats{ .deletions = 1 }, countStats(diff));
}

test "compute: replace single line" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold\nc\n", "a\nnew\nc\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 4), diff.len);
    try std.testing.expectEqual(LineOp.remove, diff[1].op);
    try std.testing.expectEqualStrings("old", diff[1].text);
    try std.testing.expectEqual(LineOp.add, diff[2].op);
    try std.testing.expectEqualStrings("new", diff[2].text);
    try std.testing.expectEqual(Stats{ .additions = 1, .deletions = 1 }, countStats(diff));
}

test "compute: trailing-newline-only changes are visible" {
    const alloc = std.testing.allocator;

    const removed = try compute(alloc, "a\n", "a");
    defer alloc.free(removed);
    try std.testing.expectEqual(Stats{ .deletions = 1 }, countStats(removed));
    try std.testing.expectEqual(LineOp.remove, removed[1].op);
    try std.testing.expectEqualStrings(trailing_newline_removed_marker, removed[1].text);

    const added = try compute(alloc, "a", "a\n");
    defer alloc.free(added);
    try std.testing.expectEqual(Stats{ .additions = 1 }, countStats(added));
    try std.testing.expectEqual(LineOp.add, added[1].op);
    try std.testing.expectEqualStrings(trailing_newline_added_marker, added[1].text);
}

test "compute: empty old (new-file creation)" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "", "first\nsecond\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 2), diff.len);
    try std.testing.expectEqual(LineOp.add, diff[0].op);
    try std.testing.expectEqual(@as(?u32, 1), diff[0].new_num);
    try std.testing.expectEqual(LineOp.add, diff[1].op);
    try std.testing.expectEqual(@as(?u32, 2), diff[1].new_num);
    try std.testing.expectEqual(Stats{ .additions = 2 }, countStats(diff));
}

test "compute: line numbers increment monotonically" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nb\nc\n", "a\nX\nb\nc\n");
    defer alloc.free(diff);

    try std.testing.expectEqual(@as(usize, 4), diff.len);
    try std.testing.expectEqual(@as(?u32, 1), diff[0].old_num);
    try std.testing.expectEqual(@as(?u32, 1), diff[0].new_num);
    try std.testing.expectEqual(@as(?u32, null), diff[1].old_num);
    try std.testing.expectEqual(@as(?u32, 2), diff[1].new_num);
    try std.testing.expectEqual(@as(?u32, 2), diff[2].old_num);
    try std.testing.expectEqual(@as(?u32, 3), diff[2].new_num);
    try std.testing.expectEqual(@as(?u32, 3), diff[3].old_num);
    try std.testing.expectEqual(@as(?u32, 4), diff[3].new_num);
}

test "formatUnified: rows contain signs for changed lines" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold\nc\n", "a\nnew\nc\n");
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, null, .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "+ new") != null);
    try std.testing.expect(std.mem.find(u8, out, "- old") != null);
}

test "formatUnified: marker accent colors only the number and sign" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold\nc\n", "a\nnew\nc\n");
    defer alloc.free(diff);
    const styles: FormatStyles = .{
        .added_marker_fg = "[G]",
        .removed_marker_fg = "[R]",
    };
    const out = try formatUnified(alloc, diff, styles, null, .edited);
    defer alloc.free(out);

    // The accent wraps the number and sign, then the line color is reasserted
    // before the text, so the text stays neutral.
    try std.testing.expect(std.mem.find(u8, out, "[G]2 +") != null);
    try std.testing.expect(std.mem.find(u8, out, "[R]2 -") != null);
    try std.testing.expect(std.mem.find(u8, out, "+\x1b[38;5;252m new") != null);
    try std.testing.expect(std.mem.find(u8, out, "-\x1b[38;5;252m old") != null);
    // The text is never inside the accent run.
    try std.testing.expect(std.mem.find(u8, out, "[G]2 + new") == null);
}

fn expectSpan(expected: ?ChangedSpan, actual: ?ChangedSpan) !void {
    try std.testing.expectEqual(expected, actual);
}

test "changedSpan pairs the i-th removed line with the i-th added line" {
    const lines = [_]PreviewLine{
        .{ .op = .context, .old_line = 1, .new_line = 1, .text = "fn main() {" },
        .{ .op = .deletion, .old_line = 2, .text = "    let x = 1;" },
        .{ .op = .deletion, .old_line = 3, .text = "    call(alpha);" },
        .{ .op = .addition, .new_line = 2, .text = "    let x = 22;" },
        .{ .op = .addition, .new_line = 3, .text = "    call(beta);" },
        .{ .op = .context, .old_line = 4, .new_line = 4, .text = "}" },
    };
    try expectSpan(null, changedSpan(&lines, 0));
    try expectSpan(.{ .start = 12, .end = 13 }, changedSpan(&lines, 1));
    try expectSpan(.{ .start = 9, .end = 13 }, changedSpan(&lines, 2));
    try expectSpan(.{ .start = 12, .end = 14 }, changedSpan(&lines, 3));
    try expectSpan(.{ .start = 9, .end = 12 }, changedSpan(&lines, 4));
    try expectSpan(null, changedSpan(&lines, 5));
}

test "changedSpan leaves unequal runs and unrelated lines unpaired" {
    const unequal = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "value = 1" },
        .{ .op = .deletion, .old_line = 2, .text = "value = 2" },
        .{ .op = .addition, .new_line = 1, .text = "value = 3" },
    };
    for (0..unequal.len) |index| try expectSpan(null, changedSpan(&unequal, index));

    // An addition run preceded by context, then a deletion run with no
    // additions after it, pairs nothing.
    const unordered = [_]PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "value = 1" },
        .{ .op = .deletion, .old_line = 1, .text = "value = 2" },
        .{ .op = .context, .old_line = 2, .new_line = 2, .text = "value = 3" },
    };
    for (0..unordered.len) |index| try expectSpan(null, changedSpan(&unordered, index));

    const unrelated = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "first" },
        .{ .op = .addition, .new_line = 1, .text = "other" },
    };
    try expectSpan(null, changedSpan(&unrelated, 0));
    try expectSpan(null, changedSpan(&unrelated, 1));
}

test "changedSpan returns null for an empty span and keeps the other side" {
    const lines = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "abc" },
        .{ .op = .addition, .new_line = 1, .text = "abcabc" },
    };
    try expectSpan(null, changedSpan(&lines, 0));
    try expectSpan(.{ .start = 3, .end = 6 }, changedSpan(&lines, 1));
}

test "changedSpan cuts on UTF-8 boundaries" {
    const lines = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "caf\u{e9} au lait" },
        .{ .op = .addition, .new_line = 1, .text = "caf\u{e8} au lait" },
    };
    // é and è share their first byte; the span takes the whole character.
    try expectSpan(.{ .start = 3, .end = 5 }, changedSpan(&lines, 0));
    try expectSpan(.{ .start = 3, .end = 5 }, changedSpan(&lines, 1));
}

test "changedSpan keeps raw and encoded escapes whole" {
    const raw = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "\x1b[31mred" },
        .{ .op = .addition, .new_line = 1, .text = "\x1b[32mred" },
    };
    try expectSpan(.{ .start = 3, .end = 4 }, changedSpan(&raw, 0));

    // Terminal-safe encoded text: the escape that differs is highlighted
    // whole, never split between the shared part and the span.
    const encoded_prefix = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "a\\x1bz" },
        .{ .op = .addition, .new_line = 1, .text = "a\\x1cz" },
    };
    try expectSpan(.{ .start = 1, .end = 5 }, changedSpan(&encoded_prefix, 0));
    const encoded_suffix = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "\\x1bz" },
        .{ .op = .addition, .new_line = 1, .text = "\\x2bz" },
    };
    try expectSpan(.{ .start = 0, .end = 4 }, changedSpan(&encoded_suffix, 1));
    const encoded_codepoint = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "x\\u{009b}y" },
        .{ .op = .addition, .new_line = 1, .text = "x\\u{009c}y" },
    };
    try expectSpan(.{ .start = 1, .end = 9 }, changedSpan(&encoded_codepoint, 0));
}

test "changedSpan does not pair runs longer than the cap" {
    var lines: [2 * (max_word_pair_run + 1)]PreviewLine = undefined;
    for (lines[0 .. max_word_pair_run + 1]) |*line| line.* = .{ .op = .deletion, .old_line = 1, .text = "x = 1" };
    for (lines[max_word_pair_run + 1 ..]) |*line| line.* = .{ .op = .addition, .new_line = 1, .text = "x = 2" };
    for (0..lines.len) |index| try expectSpan(null, changedSpan(&lines, index));
    try expectSpan(.{ .start = 4, .end = 5 }, changedSpan(lines[1 .. lines.len - 1], 0));
}

test "changedSpan reads diff lines" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold one\nc\n", "a\nnew one\nc\n");
    defer alloc.free(diff);
    try std.testing.expectEqual(LineOp.remove, diff[1].op);
    try expectSpan(.{ .start = 0, .end = 3 }, changedSpan(diff, 1));
    try expectSpan(.{ .start = 0, .end = 3 }, changedSpan(diff, 2));
}

const word_test_lines = [_]PreviewLine{
    .{ .op = .context, .old_line = 1, .new_line = 1, .text = "keep" },
    .{ .op = .deletion, .old_line = 2, .text = "let x = 1;" },
    .{ .op = .addition, .new_line = 2, .text = "let x = 2;" },
};

test "formatter output without word styles is unchanged" {
    const alloc = std.testing.allocator;
    const out = try formatPreviewLines(alloc, &word_test_lines, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "\x1b[38;5;245m  │ 1   keep\x1b[0m\n" ++
            "\x1b[38;5;252m  │ 2 - let x = 1;\x1b[0m\n" ++
            "\x1b[38;5;252m  │ 2 + let x = 2;\x1b[0m\n",
        out,
    );
}

test "formatter draws the changed span in the word style" {
    const alloc = std.testing.allocator;
    const styles: FormatStyles = .{
        .added_fg = "<A>",
        .removed_fg = "<R>",
        .context_fg = "<C>",
        .added_word = "\x1b[48;5;22m",
        .removed_word = "\x1b[48;5;52m",
        .reset = "<0>",
    };
    const out = try formatPreviewLines(alloc, &word_test_lines, styles);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "<C>  │ 1   keep<0>\n" ++
            "<R>  │ 2 - let x = \x1b[48;5;52m1\x1b[39m\x1b[49m<R>;<0>\n" ++
            "<A>  │ 2 + let x = \x1b[48;5;22m2\x1b[39m\x1b[49m<A>;<0>\n",
        out,
    );

    // Only the removed side has a word style here; the added line is plain.
    const removed_only = try formatPreviewLines(alloc, &word_test_lines, .{
        .added_fg = "<A>",
        .removed_fg = "<R>",
        .context_fg = "<C>",
        .removed_word = "<W>",
        .reset = "<0>",
    });
    defer alloc.free(removed_only);
    try std.testing.expect(std.mem.find(u8, removed_only, "<A>  │ 2 + let x = 2;<0>\n") != null);
    try std.testing.expect(std.mem.find(u8, removed_only, "let x = <W>1\x1b[39m<R>;<0>") != null);
}

test "formatter word spans keep file escapes and carriage returns terminal safe" {
    const alloc = std.testing.allocator;
    const lines = [_]PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "\x1b[31mred\rx\r" },
        .{ .op = .addition, .new_line = 1, .text = "\x1b[32mred\ry\r" },
        .{ .op = .deletion, .old_line = 2, .text = "a\rb" },
        .{ .op = .addition, .new_line = 2, .text = "a\rcd" },
        // The added span ends in a carriage return that is not the line's end.
        .{ .op = .deletion, .old_line = 3, .text = "k1\rZ" },
        .{ .op = .addition, .new_line = 3, .text = "k2\r\rZ" },
    };
    const plain = try formatPreviewLines(alloc, &lines, plain_styles);
    defer alloc.free(plain);
    var worded_styles = plain_styles;
    worded_styles.added_word = "<W>";
    worded_styles.removed_word = "<W>";
    const worded = try formatPreviewLines(alloc, &lines, worded_styles);
    defer alloc.free(worded);

    try std.testing.expect(std.mem.find(u8, worded, "\\x1b[3<W>1mred\\x0dx\x1b[39m\n") != null);
    try std.testing.expect(std.mem.find(u8, worded, "a\\x0d<W>cd\x1b[39m\n") != null);
    try std.testing.expect(std.mem.find(u8, worded, "k<W>2\\x0d\x1b[39m\\x0dZ\n") != null);
    // Removing the word escapes gives back the plain rendering byte for byte,
    // so a split never changes how the file's own bytes are shown.
    const stripped = try std.mem.replaceOwned(u8, alloc, worded, "<W>", "");
    defer alloc.free(stripped);
    const unstyled = try std.mem.replaceOwned(u8, alloc, stripped, "\x1b[39m", "");
    defer alloc.free(unstyled);
    try std.testing.expectEqualStrings(plain, unstyled);
    try expectTerminalSafeLines(plain);
}

test "formatUnified and the full review draw word spans" {
    const alloc = std.testing.allocator;
    const styles: FormatStyles = .{ .added_word = "<AW>", .removed_word = "<RW>" };
    const diff = try compute(alloc, "a\nold one\nc\n", "a\nnew one\nc\n");
    defer alloc.free(diff);
    const unified = try formatUnified(alloc, diff, styles, null, .edited);
    defer alloc.free(unified);
    try std.testing.expect(std.mem.find(u8, unified, "- <RW>old\x1b[39m\x1b[38;5;252m one") != null);
    try std.testing.expect(std.mem.find(u8, unified, "+ <AW>new\x1b[39m\x1b[38;5;252m one") != null);

    const full = (try formatFileChangeFullDiff(
        alloc,
        "a\nold one\nc\n",
        .{ .after_content = "a\nnew one\nc\n", .lifecycle_id = .{ .turn_id = 1, .call_id = "edit_1" } },
        styles,
    )).?;
    defer full.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, full.content, "- <RW>old\x1b[39m\x1b[38;5;252m one") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "+ <AW>new\x1b[39m\x1b[38;5;252m one") != null);
}

test "formatUnified: trailing-newline-only edits render markers" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\n", "a");
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, "file.txt", .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "- (trailing newline removed)") != null);
}

test "formatUnified: gutter width fits largest line number" {
    const alloc = std.testing.allocator;
    var old_buf: std.ArrayList(u8) = .empty;
    defer old_buf.deinit(alloc);
    var new_buf: std.ArrayList(u8) = .empty;
    defer new_buf.deinit(alloc);

    var index: u32 = 1;
    while (index <= 12) : (index += 1) {
        const line = try alloc.print("line{d}\n", .{index});
        defer alloc.free(line);
        try old_buf.appendSlice(alloc, line);
        try new_buf.appendSlice(alloc, line);
    }
    try new_buf.appendSlice(alloc, "extra\n");

    const diff = try compute(alloc, old_buf.items, new_buf.items);
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, null, .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "13 + extra") != null);
}

test "formatUnified: only emits changed hunks with limited context" {
    const alloc = std.testing.allocator;
    var old_buf: std.ArrayList(u8) = .empty;
    defer old_buf.deinit(alloc);
    var new_buf: std.ArrayList(u8) = .empty;
    defer new_buf.deinit(alloc);

    var index: u32 = 1;
    while (index <= 20) : (index += 1) {
        const old_line = if (index == 10) "old-line-10\n" else "same\n";
        const new_line = if (index == 10) "new-line-10\n" else "same\n";
        try old_buf.appendSlice(alloc, old_line);
        try new_buf.appendSlice(alloc, new_line);
    }

    const diff = try compute(alloc, old_buf.items, new_buf.items);
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, null, .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "+ new-line-10") != null);
    try std.testing.expect(std.mem.find(u8, out, "- old-line-10") != null);
    try std.testing.expect(std.mem.find(u8, out, " 1   same") == null);
    try std.testing.expect(std.mem.find(u8, out, "20   same") == null);
}

test "formatUnified: single line-number column" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold\nc\n", "a\nnew\nc\n");
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, null, .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "1 1 ") == null);
}

test "freeDiffEntryPayload releases all owned buffers" {
    const alloc = std.testing.allocator;
    freeDiffEntryPayload(alloc, .{
        .preview = try alloc.dupe(u8, "preview"),
        .full = .{
            .content = try alloc.dupe(u8, "full"),
            .lifecycle_id = .{
                .turn_id = 1,
                .call_id = try alloc.dupe(u8, "call"),
            },
        },
    });
}

test "formatUnified: emits diff lines without header" {
    const alloc = std.testing.allocator;
    const diff = try compute(alloc, "a\nold\nc\n", "a\nnew\nc\n");
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, "src/app/page.tsx", .added);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "+ new") != null);
    try std.testing.expect(std.mem.find(u8, out, "- old") != null);
}

test "formatUnified: separated hunks emit vertical elision row" {
    const alloc = std.testing.allocator;
    var old_buf: std.ArrayList(u8) = .empty;
    defer old_buf.deinit(alloc);
    var new_buf: std.ArrayList(u8) = .empty;
    defer new_buf.deinit(alloc);

    var index: u32 = 1;
    while (index <= 16) : (index += 1) {
        const old_line = if (index == 3)
            "old-line-3\n"
        else if (index == 14)
            "old-line-14\n"
        else
            "same\n";
        const new_line = if (index == 3)
            "new-line-3\n"
        else if (index == 14)
            "new-line-14\n"
        else
            "same\n";
        try old_buf.appendSlice(alloc, old_line);
        try new_buf.appendSlice(alloc, new_line);
    }

    const diff = try compute(alloc, old_buf.items, new_buf.items);
    defer alloc.free(diff);
    const out = try formatUnified(alloc, diff, .{}, null, .edited);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "\xe2\x8b\xaf") != null);
    try std.testing.expect(std.mem.find(u8, out, "+ new-line-3") != null);
}

test "persisted edit emits one canonical preview without a full snapshot" {
    const alloc = std.testing.allocator;
    const lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = "changed" },
    };
    const payload = try formatPersistedFileChangePayload(
        alloc,
        .{
            .path = "existing.md",
            .kind = .edited,
            .lines = &lines,
            .additions = 1,
            .deletions = 0,
            .truncated = false,
        },
        .{},
    );
    defer freeDiffEntryPayload(alloc, payload);

    try std.testing.expect(std.mem.find(u8, payload.preview, "changed") != null);
    try std.testing.expectEqual(@as(u32, 1), payload.additions);
    try std.testing.expectEqual(@as(u32, 0), payload.deletions);
    try std.testing.expect(payload.full == null);
}

fn expectCapturedReviewMatchesLive(previous: ?[]const u8, after: []const u8) !void {
    const alloc = std.testing.allocator;
    const lifecycle_id: types.ToolLifecycleId = .{ .turn_id = 3, .call_id = "edit_1" };
    const live = (try formatFileChangeFullDiff(
        alloc,
        previous,
        .{ .after_content = after, .lifecycle_id = lifecycle_id },
        .{},
    )).?;
    defer live.deinit(alloc);

    const captured = try captureReviewLines(alloc, alloc, previous, after, std.math.maxInt(usize));
    defer types.freeCommittedFilePresentationLines(alloc, captured.rows);
    try std.testing.expectEqual(@as(usize, 0), captured.omitted_rows);
    const restored = try formatCapturedFullDiff(alloc, captured.rows, lifecycle_id, .{});
    defer restored.deinit(alloc);

    try std.testing.expectEqualStrings(live.content, restored.content);
    try std.testing.expectEqual(live.lifecycle_id.turn_id, restored.lifecycle_id.turn_id);
    try std.testing.expectEqualStrings(live.lifecycle_id.call_id, restored.lifecycle_id.call_id);
}

fn numberedLines(alloc: Allocator, count: usize, changed: ?usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (0..count) |index| {
        if (changed == index) {
            try out.print(alloc, "changed line {d}\n", .{index});
        } else {
            try out.print(alloc, "line {d}\n", .{index});
        }
    }
    return out.toOwnedSlice(alloc);
}

test "captured review rows render the same full diff as the live review" {
    const alloc = std.testing.allocator;
    // Small files use the computed diff; one change leaves elisions on both sides.
    const small_before = try numberedLines(alloc, 40, null);
    defer alloc.free(small_before);
    const small_after = try numberedLines(alloc, 40, 20);
    defer alloc.free(small_after);
    try expectCapturedReviewMatchesLive(small_before, small_after);

    // Past the indexed-line ceiling the review falls back to prefix and suffix.
    const large_before = try numberedLines(alloc, 20_000, null);
    defer alloc.free(large_before);
    const large_after = try numberedLines(alloc, 20_000, 10_000);
    defer alloc.free(large_after);
    try expectCapturedReviewMatchesLive(large_before, large_after);

    try expectCapturedReviewMatchesLive("a\nb", "a\nb\n");
    try expectCapturedReviewMatchesLive(null, "new\nfile\n");
    try expectCapturedReviewMatchesLive("same\n", "same\n");
    try expectCapturedReviewMatchesLive(hostile_before, hostile_after);
}

/// A file with its own terminal sequences, a C1 control, a tab, CRLF line
/// endings, and invalid UTF-8 around a one-line edit.
const hostile_before = "keep\tx\r\n\x1b[2J\x1b[Hclear\r\n\u{9b}31mcsi\n\xff\xfe\x00\xc3(\nold\ntail\n";
const hostile_after = "keep\tx\r\n\x1b[2J\x1b[Hclear\r\n\u{9b}31mcsi\n\xff\xfe\x00\xc3(\nnew \x1b]0;title\x07\ntail\n";

const plain_styles: FormatStyles = .{ .added_fg = "", .removed_fg = "", .context_fg = "", .reset = "" };

/// Every line of `content` is printable terminal text, apart from tabs,
/// which only move along the row.
fn expectTerminalSafeLines(content: []const u8) !void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        while (parts.next()) |part| try std.testing.expect(text_utils.isTerminalSafe(part));
    }
}

test "diff rows show a file's control bytes as text, never as terminal sequences" {
    const alloc = std.testing.allocator;
    const live = (try formatFileChangeFullDiff(
        alloc,
        hostile_before,
        .{ .after_content = hostile_after, .lifecycle_id = .{ .turn_id = 1, .call_id = "edit_1" } },
        plain_styles,
    )).?;
    defer live.deinit(alloc);
    try expectTerminalSafeLines(live.content);
    try std.testing.expect(std.mem.find(u8, live.content, "keep\tx") != null);
    try std.testing.expect(std.mem.find(u8, live.content, "\\x1b[2J\\x1b[Hclear") != null);
    try std.testing.expect(std.mem.find(u8, live.content, "\\u{009b}31mcsi") != null);
    try std.testing.expect(std.mem.find(u8, live.content, "\\xff\\xfe\\x00\\xc3(") != null);
    try std.testing.expect(std.mem.find(u8, live.content, "new \\x1b]0;title\\x07") != null);

    // The inline preview draws its rows through the same renderer.
    const preview_lines = [_]PreviewLine{
        .{ .op = .context, .old_line = 2, .new_line = 2, .text = "\x1b[2J\x1b[Hclear" },
        .{ .op = .addition, .new_line = 5, .text = "new \u{9b}31m" },
    };
    const preview = try formatFileChangePreview(alloc, .{
        .path = "a.txt",
        .lines = &preview_lines,
        .additions = 1,
        .deletions = 0,
        .truncated = false,
    }, plain_styles);
    defer alloc.free(preview);
    try expectTerminalSafeLines(preview);

    // Saved rows are text the session store accepts.
    const captured = try captureReviewLines(alloc, alloc, hostile_before, hostile_after, std.math.maxInt(usize));
    defer types.freeCommittedFilePresentationLines(alloc, captured.rows);
    for (captured.rows) |row| try std.testing.expect(std.unicode.utf8ValidateSlice(row.text));
}

test "diff rows stay terminal-safe and saveable on fuzzed file text" {
    try std.testing.fuzz({}, fuzzDiffRows, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "keep\nold\n" ++ "keep\nnew\n",
            "\x1b[2J\x1b[Hold\n\u{9b}31m\xff\tx\r\n" ++ "\x1b[2J\x1b[Hnew\n\u{9b}31m\xff\tx\r\n",
            "a\xed\xa0\x80\r\rb\x00\n" ++ "a\xc3(\x1b]52;c;eA==\x07\n",
        }) ++ @import("fuzz_corpus").diff_rows.*),
    });
}

test "every saved input of the diff_rows fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").diff_rows, diff_rows_buffer_bytes);
}

/// The most bytes of an input that `fuzzDiffRows` reads. A saved input past it
/// reads as empty.
const diff_rows_buffer_bytes = 4096;

/// The input's first half is a file before an edit and its second half the
/// file after it. Whatever the bytes, the saved rows must be valid UTF-8,
/// both renderings must be terminal-safe, and the resumed full diff must
/// match the live one.
fn fuzzDiffRows(_: void, smith: *std.testing.Smith) !void {
    var buffer: [diff_rows_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const previous = buffer[0 .. len / 2];
    const after = buffer[len / 2 .. len];
    const alloc = std.testing.allocator;
    const lifecycle_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "fuzz" };

    const captured = captureReviewLines(alloc, alloc, previous, after, std.math.maxInt(usize)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer types.freeCommittedFilePresentationLines(alloc, captured.rows);
    for (captured.rows) |row| try std.testing.expect(std.unicode.utf8ValidateSlice(row.text));

    const restored = try formatCapturedFullDiff(alloc, captured.rows, lifecycle_id, plain_styles);
    defer restored.deinit(alloc);
    try expectTerminalSafeLines(restored.content);

    const live = (try formatFileChangeFullDiff(
        alloc,
        previous,
        .{ .after_content = after, .lifecycle_id = lifecycle_id },
        plain_styles,
    )) orelse return;
    defer live.deinit(alloc);
    try std.testing.expectEqualStrings(live.content, restored.content);
}

test "captured review rows stop at the text budget with one notice row" {
    const alloc = std.testing.allocator;
    const before = "old-0\nold-1\nold-2\nold-3\nold-4\nold-5\nold-6\nold-7\n";
    const after = "new-0\nnew-1\nnew-2\nnew-3\nnew-4\nnew-5\nnew-6\nnew-7\n";
    var review = try FileReview.init(alloc, before, after);
    defer review.deinit(alloc);
    const total_rows = review.rowCount();

    // Each row costs its 5-byte text plus one byte, so 20 bytes keeps 3 rows.
    const captured = try captureReviewLines(alloc, alloc, before, after, 20);
    defer types.freeCommittedFilePresentationLines(alloc, captured.rows);

    try std.testing.expectEqual(@as(usize, 4), captured.rows.len);
    try std.testing.expectEqual(total_rows - 3, captured.omitted_rows);
    for (captured.rows[0..3]) |row| try std.testing.expect(row.kind != .notice);
    const notice = captured.rows[3];
    try std.testing.expectEqual(types.CommittedFilePresentationLineKind.notice, notice.kind);
    const expected = try alloc.print("{d} more rows not saved ⋯", .{total_rows - 3});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, notice.text);
}

test "persisted presentation with captured review rows restores the full diff" {
    const alloc = std.testing.allocator;
    const before = try numberedLines(alloc, 40, null);
    defer alloc.free(before);
    const after = try numberedLines(alloc, 40, 20);
    defer alloc.free(after);
    const captured = try captureReviewLines(alloc, alloc, before, after, std.math.maxInt(usize));
    defer types.freeCommittedFilePresentationLines(alloc, captured.rows);
    const lifecycle_id: types.ToolLifecycleId = .{ .turn_id = 9, .call_id = "edit_9" };
    const preview_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .deletion, .old_line = 21, .text = "line 20" },
        .{ .kind = .addition, .new_line = 21, .text = "changed line 20" },
    };
    const presentation: types.CommittedFilePresentation = .{
        .path = "numbers.txt",
        .kind = .edited,
        .lines = &preview_lines,
        .additions = 1,
        .deletions = 1,
        .truncated = false,
        .lifecycle_id = lifecycle_id,
        .review_lines = captured.rows,
    };
    try std.testing.expect(types.committedFilePresentationContentSourceValid(presentation));

    const payload = try formatPersistedFileChangePayload(alloc, presentation, .{});
    defer freeDiffEntryPayload(alloc, payload);
    const live = (try formatFileChangeFullDiff(
        alloc,
        before,
        .{ .after_content = after, .lifecycle_id = lifecycle_id },
        .{},
    )).?;
    defer live.deinit(alloc);

    try std.testing.expect(payload.deferred == null);
    try std.testing.expectEqualStrings(live.content, payload.full.?.content);
    try std.testing.expectEqualStrings("edit_9", payload.full.?.lifecycle_id.call_id);

    var with_snapshot = presentation;
    with_snapshot.after_content = after;
    try std.testing.expect(!types.committedFilePresentationContentSourceValid(with_snapshot));
}

test "wrapWithMarkers surrounds content with start/end OSC markers" {
    const alloc = std.testing.allocator;
    const out = try wrapWithMarkers(alloc, 7, "hello\n");
    defer alloc.free(out);

    try std.testing.expectEqualStrings("\x1b]9050;7\x07hello\n\x1b]9051;7\x07", out);
}

test "DiffEntry.deinit releases owned full detail" {
    const alloc = std.testing.allocator;
    var entry = DiffEntry{
        .id = 1,
        .full = .{
            .content = try alloc.dupe(u8, "full"),
            .lifecycle_id = .{
                .turn_id = 1,
                .call_id = try alloc.dupe(u8, "call"),
            },
        },
    };

    entry.deinit(alloc);
}

test "buildBoundedPreview preserves admitted compute ordering and line numbers" {
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
    }{
        .{
            .old_text = "a\nb\na\n",
            .new_text = "a\na\nb\n",
        },
        .{
            .old_text = "line\n",
            .new_text = "line",
        },
    };

    for (cases) |case| {
        const full_diff = try compute(std.testing.allocator, case.old_text, case.new_text);
        defer std.testing.allocator.free(full_diff);
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{},
        );
        defer preview.deinit(std.testing.allocator);

        const stats = countStats(full_diff);
        try std.testing.expectEqual(@as(usize, stats.additions), preview.additions);
        try std.testing.expectEqual(@as(usize, stats.deletions), preview.deletions);

        var projected_index: usize = 0;
        for (full_diff) |line| {
            if (line.op == .equal) continue;
            while (preview.lines[projected_index].op == .context) {
                projected_index += 1;
            }
            const projected = preview.lines[projected_index];
            try std.testing.expectEqual(
                switch (line.op) {
                    .equal => unreachable,
                    .add => PreviewOp.addition,
                    .remove => PreviewOp.deletion,
                },
                projected.op,
            );
            try std.testing.expectEqual(line.old_num, projected.old_line);
            try std.testing.expectEqual(line.new_num, projected.new_line);
            try std.testing.expectEqualStrings(line.text, projected.text);
            projected_index += 1;
        }
        while (projected_index < preview.lines.len) : (projected_index += 1) {
            try std.testing.expectEqual(
                PreviewOp.context,
                preview.lines[projected_index].op,
            );
        }
    }
}

test "buildBoundedPreview includes symmetric context for one exact hunk" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "alpha\nbefore\nomega\n",
        "alpha\nafter\nomega\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), preview.lines.len);
    try std.testing.expectEqual(PreviewOp.context, preview.lines[0].op);
    try std.testing.expectEqual(@as(?u32, 1), preview.lines[0].old_line);
    try std.testing.expectEqual(@as(?u32, 1), preview.lines[0].new_line);
    try std.testing.expectEqualStrings("alpha", preview.lines[0].text);
    try std.testing.expectEqual(PreviewOp.deletion, preview.lines[1].op);
    try std.testing.expectEqualStrings("before", preview.lines[1].text);
    try std.testing.expectEqual(PreviewOp.addition, preview.lines[2].op);
    try std.testing.expectEqualStrings("after", preview.lines[2].text);
    try std.testing.expectEqual(PreviewOp.context, preview.lines[3].op);
    try std.testing.expectEqual(@as(?u32, 3), preview.lines[3].old_line);
    try std.testing.expectEqual(@as(?u32, 3), preview.lines[3].new_line);
    try std.testing.expectEqualStrings("omega", preview.lines[3].text);
    try std.testing.expect(!preview.truncated);
}

test "buildBoundedPreview includes one exact context only at a file boundary" {
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
        context_index: usize,
        context_text: []const u8,
    }{
        .{
            .old_text = "before\nomega\n",
            .new_text = "after\nomega\n",
            .context_index = 2,
            .context_text = "omega",
        },
        .{
            .old_text = "alpha\nbefore\n",
            .new_text = "alpha\nafter\n",
            .context_index = 0,
            .context_text = "alpha",
        },
    };
    for (cases) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{},
        );
        defer preview.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 3), preview.lines.len);
        try std.testing.expectEqual(
            PreviewOp.context,
            preview.lines[case.context_index].op,
        );
        try std.testing.expectEqualStrings(
            case.context_text,
            preview.lines[case.context_index].text,
        );
    }
}

test "buildBoundedPreview leaves a lone interior context slot unused" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "alpha\nbefore\nomega\n",
        "alpha\nafter\nomega\n",
        .{ .max_lines = 3 },
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), preview.lines.len);
    for (preview.lines) |line| {
        try std.testing.expect(line.op != .context);
    }
}

test "buildBoundedPreview does not synthesize context for multiple hunks" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "alpha\nbefore\nmiddle\nold\nomega\n",
        "alpha\nafter\nmiddle\nnew\nomega\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), preview.lines.len);
    for (preview.lines) |line| {
        try std.testing.expect(line.op != .context);
    }
}

test "buildBoundedPreview bounds selected rows with explicit elision" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "a\nb\nc\nd\ne\n",
        "v\nw\nx\ny\nz\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), preview.additions);
    try std.testing.expectEqual(@as(usize, 5), preview.deletions);
    try std.testing.expectEqual(@as(usize, 6), preview.lines.len);
    try std.testing.expect(preview.truncated);

    var elisions: usize = 0;
    for (preview.lines) |line| {
        if (line.op == .elision) elisions += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), elisions);
    for (preview.lines) |line| {
        if (line.op != .elision) continue;
        var retained_additions: usize = 0;
        var retained_deletions: usize = 0;
        for (preview.lines) |retained| {
            retained_additions += @intFromBool(retained.op == .addition);
            retained_deletions += @intFromBool(retained.op == .deletion);
        }
        const expected = try std.testing.allocator.print(
            "⋯ +{d} -{d} omitted",
            .{
                preview.additions - retained_additions,
                preview.deletions - retained_deletions,
            },
        );
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, line.text);
    }
}

test "file review exposes every changed line beyond the bounded preview cap" {
    const alloc = std.testing.allocator;
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..31) |line_number| {
        var line: [32]u8 = undefined;
        try after.appendSlice(
            alloc,
            try std.mem.print(&line, "line {d}\n", .{line_number}),
        );
    }

    var review = try FileReview.init(alloc, "", after.items);
    defer review.deinit(alloc);

    var viewport = try review.viewport(alloc, 24, 6);
    defer viewport.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 30), review.rowCount());
    try std.testing.expectEqual(@as(usize, 6), viewport.lines.len);
    try std.testing.expectEqual(@as(?u32, 25), viewport.lines[0].new_line);
    try std.testing.expectEqualStrings("line 25", viewport.lines[0].text);
    try std.testing.expectEqual(@as(?u32, 30), viewport.lines[5].new_line);
    try std.testing.expectEqualStrings("line 30", viewport.lines[5].text);
}

test "fallback file review seeks to replacement boundaries" {
    const alloc = std.testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..2049) |line_number| {
        var line: [32]u8 = undefined;
        try before.appendSlice(
            alloc,
            try std.mem.print(&line, "old-{d:0>4}\n", .{line_number}),
        );
        try after.appendSlice(
            alloc,
            try std.mem.print(&line, "new-{d:0>4}\n", .{line_number}),
        );
    }

    var review = try FileReview.init(alloc, before.items, after.items);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4096), review.rowCount());

    var middle = try review.viewport(alloc, 2047, 2);
    defer middle.deinit(alloc);
    try std.testing.expectEqual(PreviewOp.deletion, middle.lines[0].op);
    try std.testing.expectEqualStrings("old-2048", middle.lines[0].text);
    try std.testing.expectEqual(PreviewOp.addition, middle.lines[1].op);
    try std.testing.expectEqualStrings("new-0001", middle.lines[1].text);

    var tail = try review.viewport(alloc, review.rowCount() - 2, 2);
    defer tail.deinit(alloc);
    try std.testing.expectEqualStrings("new-2047", tail.lines[0].text);
    try std.testing.expectEqualStrings("new-2048", tail.lines[1].text);
}

test "file review projects five context lines and exact computed elisions" {
    const alloc = std.testing.allocator;
    const before =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "old-one\n" ++
        "middle-01\nmiddle-02\nmiddle-03\nmiddle-04\nmiddle-05\nmiddle-06\n" ++
        "middle-07\nmiddle-08\nmiddle-09\nmiddle-10\nmiddle-11\nmiddle-12\n" ++
        "old-two\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";
    const after =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "new-one\n" ++
        "middle-01\nmiddle-02\nmiddle-03\nmiddle-04\nmiddle-05\nmiddle-06\n" ++
        "middle-07\nmiddle-08\nmiddle-09\nmiddle-10\nmiddle-11\nmiddle-12\n" ++
        "new-two\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";

    var review = try FileReview.init(alloc, before, after);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 27), review.rowCount());

    var rows = try review.viewport(alloc, 0, review.rowCount());
    defer rows.deinit(alloc);
    try std.testing.expect(@hasField(ReviewLine, "elision_count"));
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[0].op);
    if (comptime @hasField(ReviewLine, "elision_count")) {
        try std.testing.expectEqual(@as(usize, 3), @field(rows.lines[0], "elision_count"));
    }
    try std.testing.expectEqualStrings("", rows.lines[0].text);

    for (0..5) |index| {
        const line = rows.lines[index + 1];
        try std.testing.expectEqual(PreviewOp.context, line.op);
        try std.testing.expectEqual(@as(?u32, @intCast(index + 4)), line.old_line);
        try std.testing.expectEqual(@as(?u32, @intCast(index + 4)), line.new_line);
    }
    try std.testing.expectEqualStrings("lead-04", rows.lines[1].text);
    try std.testing.expectEqualStrings("lead-08", rows.lines[5].text);
    try std.testing.expectEqual(PreviewOp.deletion, rows.lines[6].op);
    try std.testing.expectEqualStrings("old-one", rows.lines[6].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[7].op);
    try std.testing.expectEqualStrings("new-one", rows.lines[7].text);

    try std.testing.expectEqualStrings("middle-01", rows.lines[8].text);
    try std.testing.expectEqualStrings("middle-05", rows.lines[12].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[13].op);
    if (comptime @hasField(ReviewLine, "elision_count")) {
        try std.testing.expectEqual(@as(usize, 2), @field(rows.lines[13], "elision_count"));
    }
    try std.testing.expectEqualStrings("middle-08", rows.lines[14].text);
    try std.testing.expectEqualStrings("middle-12", rows.lines[18].text);
    try std.testing.expectEqualStrings("tail-01", rows.lines[21].text);
    try std.testing.expectEqualStrings("tail-05", rows.lines[25].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[26].op);
    if (comptime @hasField(ReviewLine, "elision_count")) {
        try std.testing.expectEqual(@as(usize, 3), @field(rows.lines[26], "elision_count"));
    }
}

test "file review projects only proven fallback context with exact elisions" {
    const alloc = std.testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..1001) |line_number| {
        var line: [16]u8 = undefined;
        const formatted = try std.mem.print(&line, "line-{d:0>4}\n", .{line_number});
        try before.appendSlice(alloc, formatted);
        try after.appendSlice(alloc, formatted);
        if (line_number == 500) {
            try after.appendSlice(alloc, "inserted-context-a\ninserted-context-b\n");
        }
    }

    var review = try FileReview.init(alloc, before.items, after.items);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 14), review.rowCount());

    var rows = try review.viewport(alloc, 0, review.rowCount());
    defer rows.deinit(alloc);
    try std.testing.expect(@hasField(ReviewLine, "elision_count"));
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[0].op);
    if (comptime @hasField(ReviewLine, "elision_count")) {
        try std.testing.expectEqual(@as(usize, 495), @field(rows.lines[0], "elision_count"));
    }
    try std.testing.expectEqualStrings("line-0496", rows.lines[1].text);
    try std.testing.expectEqualStrings("line-0500", rows.lines[5].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[6].op);
    try std.testing.expectEqual(@as(?u32, 501), rows.lines[6].new_line);
    try std.testing.expectEqualStrings("inserted-context-a", rows.lines[6].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[7].op);
    try std.testing.expectEqual(@as(?u32, 502), rows.lines[7].new_line);
    try std.testing.expectEqualStrings("inserted-context-b", rows.lines[7].text);
    try std.testing.expectEqualStrings("line-0501", rows.lines[8].text);
    try std.testing.expectEqual(@as(?u32, 501), rows.lines[8].old_line);
    try std.testing.expectEqual(@as(?u32, 503), rows.lines[8].new_line);
    try std.testing.expectEqualStrings("line-0505", rows.lines[12].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[13].op);
    if (comptime @hasField(ReviewLine, "elision_count")) {
        try std.testing.expectEqual(@as(usize, 495), @field(rows.lines[13], "elision_count"));
    }
}

test "file review preserves replacements and trailing-newline markers" {
    const alloc = std.testing.allocator;

    var replacement = try FileReview.init(alloc, "old\n", "new\n");
    defer replacement.deinit(alloc);
    var replacement_rows = try replacement.viewport(alloc, 0, replacement.rowCount());
    defer replacement_rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), replacement_rows.lines.len);
    try std.testing.expectEqual(PreviewOp.deletion, replacement_rows.lines[0].op);
    try std.testing.expectEqualStrings("old", replacement_rows.lines[0].text);
    try std.testing.expectEqual(PreviewOp.addition, replacement_rows.lines[1].op);
    try std.testing.expectEqualStrings("new", replacement_rows.lines[1].text);

    var newline_change = try FileReview.init(alloc, "a\n", "a");
    defer newline_change.deinit(alloc);
    var newline_rows = try newline_change.viewport(alloc, 0, newline_change.rowCount());
    defer newline_rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), newline_rows.lines.len);
    try std.testing.expectEqual(PreviewOp.context, newline_rows.lines[0].op);
    try std.testing.expectEqualStrings("a", newline_rows.lines[0].text);
    try std.testing.expectEqual(PreviewOp.deletion, newline_rows.lines[1].op);
    try std.testing.expectEqualStrings(
        trailing_newline_removed_marker,
        newline_rows.lines[1].text,
    );
}

test "buildBoundedPreview elision reports one-sided omitted polarity" {
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
        expected: []const u8,
    }{
        .{
            .old_text = "",
            .new_text = "1\n2\n3\n4\n5\n6\n7\n",
            .expected = "⋯ +2 omitted",
        },
        .{
            .old_text = "1\n2\n3\n4\n5\n6\n7\n",
            .new_text = "",
            .expected = "⋯ -2 omitted",
        },
    };
    for (cases) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{},
        );
        defer preview.deinit(std.testing.allocator);

        var found = false;
        for (preview.lines) |line| {
            if (line.op != .elision) continue;
            found = true;
            try std.testing.expectEqualStrings(case.expected, line.text);
        }
        try std.testing.expect(found);
    }
}

test "buildBoundedPreview rejects LCS matrix amplification from one-byte lines" {
    const alloc = std.testing.allocator;
    const line_count = 1001;
    var old_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer old_text.deinit(alloc);
    var new_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer new_text.deinit(alloc);

    for (0..line_count) |_| {
        try old_text.appendSlice(alloc, "a\n");
        try new_text.appendSlice(alloc, "b\n");
    }

    var preview = try buildBoundedPreview(alloc, old_text.items, new_text.items, .{});
    defer preview.deinit(alloc);

    try std.testing.expectEqual(@as(usize, line_count), preview.additions);
    try std.testing.expectEqual(@as(usize, line_count), preview.deletions);
}

test "buildBoundedPreview streams fallback without materializing changed middle" {
    const alloc = std.testing.allocator;
    const line_count = 20_000;
    var old_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer old_text.deinit(alloc);
    var new_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer new_text.deinit(alloc);

    for (0..line_count) |_| {
        try old_text.appendSlice(alloc, "a\n");
        try new_text.appendSlice(alloc, "b\n");
    }

    var preview = try buildBoundedPreview(
        alloc,
        old_text.items,
        new_text.items,
        .{},
    );
    defer preview.deinit(alloc);

    try std.testing.expectEqual(@as(usize, line_count), preview.additions);
    try std.testing.expectEqual(@as(usize, line_count), preview.deletions);
    try std.testing.expect(preview.lines.len <= 6);
    try std.testing.expect(preview.truncated);
}

test "buildBoundedPreview fallback retains exact common prefix and suffix counts" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "same\nold-a\nold-b\nlast\n",
        "same\nnew-a\nlast\n",
        .{ .max_matrix_cells = 1 },
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), preview.additions);
    try std.testing.expectEqual(@as(usize, 2), preview.deletions);
    try std.testing.expectEqual(@as(usize, 3), preview.lines.len);
    try std.testing.expectEqualStrings("old-a", preview.lines[0].text);
    try std.testing.expectEqualStrings("old-b", preview.lines[1].text);
    try std.testing.expectEqualStrings("new-a", preview.lines[2].text);
    for (preview.lines) |line| {
        try std.testing.expect(line.op != .context);
    }
}

test "buildBoundedPreview fallback keeps informative elision without context" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "same\n1\n2\n3\n4\n5\n6\nlast\n",
        "same\na\nb\nc\nd\ne\nf\nlast\n",
        .{ .max_matrix_cells = 1 },
    );
    defer preview.deinit(std.testing.allocator);

    var elision_count: usize = 0;
    for (preview.lines) |line| {
        try std.testing.expect(line.op != .context);
        if (line.op == .elision) {
            elision_count += 1;
            try std.testing.expect(std.mem.find(u8, line.text, "omitted") != null);
            try std.testing.expect(std.mem.find(u8, line.text, "+") != null);
            try std.testing.expect(std.mem.find(u8, line.text, "-") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), elision_count);
}

test "buildBoundedPreview fallback never treats an aligned middle as context" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "start\nold-a\nmiddle\nold-b\nend\n",
        "start\nnew-a\nmiddle\nnew-b\nend\n",
        .{ .max_matrix_cells = 1 },
    );
    defer preview.deinit(std.testing.allocator);

    for (preview.lines) |line| {
        try std.testing.expect(line.op != .context);
    }
    try std.testing.expectEqual(@as(usize, 3), preview.deletions);
    try std.testing.expectEqual(@as(usize, 3), preview.additions);
}

test "buildBoundedPreview preserves trailing-newline markers with boundary context" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "alpha\nbeta\n",
        "alpha\nbeta",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), preview.lines.len);
    try std.testing.expectEqual(PreviewOp.context, preview.lines[0].op);
    try std.testing.expectEqualStrings("beta", preview.lines[0].text);
    try std.testing.expectEqual(PreviewOp.deletion, preview.lines[1].op);
    try std.testing.expectEqualStrings(
        trailing_newline_removed_marker,
        preview.lines[1].text,
    );
}

test "buildBoundedPreview bounds rows and escapes terminal controls" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "",
        "\x1b[31mred\nsecond\nthird\nfourth\nfifth\nsixth\nseventh\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(preview.truncated);
    var encoded_bytes: usize = 0;
    for (preview.lines) |line| {
        try std.testing.expect(line.text.len <= 4096);
        try std.testing.expect(std.mem.findScalar(u8, line.text, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, line.text, '\n') == null);
        encoded_bytes += line.text.len;
    }
    try std.testing.expect(encoded_bytes <= max_encoded_preview_bytes);
    try std.testing.expect(std.mem.find(u8, preview.lines[0].text, "\\x1b") != null);
}

test "buildBoundedPreview enforces per-line and aggregate encoded budgets" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "",
        "\x1b\x1b\x1b\x1b\n\x1b\x1b\x1b\x1b\n",
        .{
            .max_encoded_line_bytes = 8,
            .max_encoded_preview_bytes = 12,
        },
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(preview.truncated);
    var encoded_bytes: usize = 0;
    for (preview.lines) |line| {
        try std.testing.expect(line.text.len <= 8);
        encoded_bytes += line.text.len;
    }
    try std.testing.expect(encoded_bytes <= 12);
}

test "buildBoundedPreview encoding truncation does not invent data elision" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "",
        "abcdefghijklmnopqrstuvwxyz\n",
        .{
            .max_encoded_line_bytes = 8,
            .max_encoded_preview_bytes = 8,
        },
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(preview.truncated);
    try std.testing.expectEqual(@as(usize, 1), preview.lines.len);
    try std.testing.expectEqual(PreviewOp.addition, preview.lines[0].op);
}

test "file change preview validates bounds and line number semantics" {
    const valid: FileChangePreview = .{
        .path = "note.txt",
        .lines = &.{
            .{ .op = .context, .old_line = 1, .new_line = 1, .text = "alpha" },
            .{ .op = .deletion, .old_line = 2, .text = "beta" },
            .{ .op = .addition, .new_line = 2, .text = "BETA" },
        },
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    };
    try valid.validate();

    const invalid_lines = [_]PreviewLine{
        .{ .op = .context, .old_line = 1, .text = "missing new" },
        .{ .op = .addition, .old_line = 1, .new_line = 1, .text = "old forbidden" },
        .{ .op = .deletion, .old_line = 1, .new_line = 1, .text = "new forbidden" },
        .{ .op = .elision, .old_line = 1, .text = "..." },
        .{ .op = .notice, .new_line = 1, .text = "notice" },
        .{ .op = .addition, .new_line = 0, .text = "zero" },
    };
    for (invalid_lines) |line| {
        var invalid = valid;
        invalid.lines = &.{line};
        try std.testing.expectError(error.InvalidLineNumbers, invalid.validate());
    }

    var too_many_rows: [max_preview_lines + 1]PreviewLine = undefined;
    for (&too_many_rows) |*line| {
        line.* = .{ .op = .addition, .new_line = 1, .text = "x" };
    }
    var invalid = valid;
    invalid.lines = &too_many_rows;
    try std.testing.expectError(error.TooManyLines, invalid.validate());

    var long_path: [max_encoded_path_bytes + 1]u8 = undefined;
    invalid = valid;
    invalid.path = &long_path;
    try std.testing.expectError(error.PathTooLong, invalid.validate());

    var long_line: [max_encoded_line_bytes + 1]u8 = undefined;
    invalid = valid;
    invalid.lines = &.{.{ .op = .addition, .new_line = 1, .text = &long_line }};
    try std.testing.expectError(error.LineTooLong, invalid.validate());

    var aggregate_lines: [max_preview_lines]PreviewLine = undefined;
    var aggregate_text: [max_encoded_line_bytes]u8 = undefined;
    for (&aggregate_lines) |*line| {
        line.* = .{ .op = .addition, .new_line = 1, .text = &aggregate_text };
    }
    invalid = valid;
    invalid.lines = &aggregate_lines;
    invalid.additions = aggregate_lines.len;
    invalid.deletions = 0;
    try invalid.validate();
}

test "compute trims common prefix and suffix before allocating the LCS matrix" {
    const alloc = std.testing.allocator;
    const before = try numberedLines(alloc, 900, null);
    defer alloc.free(before);
    const after = try numberedLines(alloc, 900, 450);
    defer alloc.free(after);

    // Without prefix/suffix trimming, 901x901 u32 needs > 3 MiB.
    var backing: [128 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const lines = try compute(fba.allocator(), before, after);
    try std.testing.expectEqual(@as(usize, 901), lines.len);
    try std.testing.expectEqual(LineOp.remove, lines[450].op);
    try std.testing.expectEqual(@as(?u32, 451), lines[450].old_num);
    try std.testing.expectEqual(LineOp.add, lines[451].op);
    try std.testing.expectEqual(@as(?u32, 451), lines[451].new_num);

    fba.reset();
    const same = try compute(fba.allocator(), before, before);
    try std.testing.expectEqual(@as(usize, 900), same.len);
    for (same, 0..) |line, i| {
        try std.testing.expectEqual(LineOp.equal, line.op);
        try std.testing.expectEqual(@as(?u32, @intCast(i + 1)), line.old_num);
        try std.testing.expectEqual(@as(?u32, @intCast(i + 1)), line.new_num);
    }
}

test "FileReview.maskedViewport masks multiline secrets in fallback reviews without mutating canonical review" {
    const alloc = std.testing.allocator;
    // Exceed canonical_max_matrix_cells (1_000_000) so FileReview chooses `.fallback`.
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);
    try before.appendSlice(alloc, "{\r\n  \"password\":\r\n    \"FallbackPassCtx901\",\r\n  \"token\":\n    \"FallbackTokenDel902\",\n");
    try after.appendSlice(alloc, "{\r\n  \"password\":\r\n    \"FallbackPassCtx901\",\r\n  \"token\":\n    \"FallbackTokenAdd903\",\n");
    for (0..1010) |i| {
        var line_buf: [64]u8 = undefined;
        const line = try std.mem.print(&line_buf, "  \"k{d}\": \"v{d}\",\n", .{ i, i });
        try before.appendSlice(alloc, line);
        try after.appendSlice(alloc, line);
    }
    try before.appendSlice(alloc, "  \"end\": true\n}\n");
    try after.appendSlice(alloc, "  \"end\": false\n}\n");

    var canonical = try FileReview.init(alloc, before.items, after.items);
    defer canonical.deinit(alloc);
    try std.testing.expect(canonical.mode == .fallback);

    var canon_vp = try canonical.viewport(alloc, 0, 20);
    defer canon_vp.deinit(alloc);
    var mask_vp = try canonical.maskedViewport(alloc, 0, 20);
    defer mask_vp.deinit(alloc);
    try std.testing.expectEqual(canon_vp.total_rows, mask_vp.total_rows);
    try std.testing.expectEqual(canon_vp.lines.len, mask_vp.lines.len);

    var saw_canonical_secret = false;
    for (canon_vp.lines, mask_vp.lines) |c, m| {
        try std.testing.expectEqual(c.op, m.op);
        try std.testing.expectEqual(c.old_line, m.old_line);
        try std.testing.expectEqual(c.new_line, m.new_line);
        if (std.mem.find(u8, c.text, "FallbackTokenDel902") != null) saw_canonical_secret = true;
        try std.testing.expect(std.mem.find(u8, m.text, "FallbackPassCtx901") == null);
        try std.testing.expect(std.mem.find(u8, m.text, "FallbackTokenDel902") == null);
        try std.testing.expect(std.mem.find(u8, m.text, "FallbackTokenAdd903") == null);
    }
    try std.testing.expect(saw_canonical_secret);
}
