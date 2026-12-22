const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const build_options = @import("build_options");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const glob_pattern = @import("../../core/workspace/glob_pattern.zig");
const grep_search = @import("../../core/workspace/grep_search.zig");
const tool_files = @import("../../core/workspace/tool_files.zig");
const io_mod = @import("../../core/shared/io.zig");
const testing_fifo = @import("../../core/shared/testing_fifo.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const tool_repair = @import("../../core/tool_repair/tool_repair.zig");

const Allocator = std.mem.Allocator;

const output_cap = grep_search.output_cap;
pub const context_lines_cap: usize = 5;
const context_file_byte_cap: usize = 200 * 1024;

const OutputMode = enum {
    matches,
    files_with_matches,
    count,
};

/// Typed input for the built-in grep_files tool.
pub const Input = struct {
    pattern: []u8,
    path: []u8,
    include: ?[]u8,
    case_insensitive: bool,
    mode: OutputMode = .matches,
    head_limit: usize,
    offset: usize,
    context_lines: usize = 0,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.pattern);
        alloc.free(self.path);
        if (self.include) |include| alloc.free(include);
        self.* = .{
            .pattern = &.{},
            .path = &.{},
            .include = null,
            .case_insensitive = false,
            .mode = .matches,
            .head_limit = output_cap,
            .offset = 0,
            .context_lines = 0,
        };
    }
};

/// The fields grep_files takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "pattern", "path", "include", "case_insensitive", "mode", "context_lines", "head_limit", "offset" };

/// grep_files's rules for validate-then-repair at intake (`src/core/tool_repair/`).
pub const input_rules: tool_repair.ToolRules = .{ .repair_fn = repairCountAlias };

/// `limit`, the result count other search tools take, means head_limit.
/// Nothing else is guessed: a typo gets decode's correction instead.
fn repairCountAlias(_: ?*const anyopaque, arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 {
    return tool_repair.moveAlias(arena, object, "limit", "head_limit");
}

/// Decodes grep_files JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "grep_files" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    const object = parsed.value.object;
    args.checkFields(object, &fields, &.{"pattern"}) catch |err| return .{ .failure = try args.takeFailure(err) };
    const pattern = args.requiredString(object, "pattern") catch |err| return .{ .failure = try args.takeFailure(err) };
    const path_string = args.optionalString(object, "path") catch |err| return .{ .failure = try args.takeFailure(err) };
    const include_string = args.optionalString(object, "include") catch |err| return .{ .failure = try args.takeFailure(err) };
    const case_insensitive = if (object.get("case_insensitive")) |value| switch (value) {
        .null => false,
        .bool => |enabled| enabled,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "grep_files field \"case_insensitive\" must be a boolean") },
    } else false;
    const raw_mode = args.optionalString(object, "mode") catch |err| return .{ .failure = try args.takeFailure(err) };
    const mode: OutputMode = if (raw_mode) |raw| std.meta.stringToEnum(OutputMode, raw) orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "grep_files field \"mode\" must be one of matches, files_with_matches, count") };
    } else .matches;

    const head_limit = switch (try parseOptionalInteger(ctx.allocator, object, "head_limit", 1, "positive")) {
        .missing => output_cap,
        .value => |value| @min(value, output_cap),
        .failure => |body| return .{ .failure = body },
    };
    const offset = switch (try parseOptionalInteger(ctx.allocator, object, "offset", 0, "non-negative")) {
        .missing => 0,
        .value => |value| value,
        .failure => |body| return .{ .failure = body },
    };
    const context_lines = switch (try parseOptionalInteger(ctx.allocator, object, "context_lines", 0, "non-negative")) {
        .missing => 0,
        .value => |value| @min(value, context_lines_cap),
        .failure => |body| return .{ .failure = body },
    };

    const owned_pattern = try ctx.allocator.dupe(u8, pattern);
    errdefer ctx.allocator.free(owned_pattern);
    const effective_path = if (path_string) |path|
        if (path.len == 0) "." else path
    else
        ".";
    const owned_path = try ctx.allocator.dupe(u8, effective_path);
    errdefer ctx.allocator.free(owned_path);
    const owned_include = if (include_string) |value| try ctx.allocator.dupe(u8, value) else null;
    errdefer if (owned_include) |include| ctx.allocator.free(include);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .pattern = owned_pattern,
        .path = owned_path,
        .include = owned_include,
        .case_insensitive = case_insensitive,
        .mode = mode,
        .head_limit = head_limit,
        .offset = offset,
        .context_lines = context_lines,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

const OptionalIntegerParse = union(enum) {
    missing,
    value: usize,
    failure: []u8,
};

fn parseOptionalInteger(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
    min_value: i64,
    description: []const u8,
) tool_dispatch.DispatchError!OptionalIntegerParse {
    const value = object.get(key) orelse return .missing;
    if (value != .integer or value.integer < min_value) {
        return .{ .failure = try fmt_rt.allocPrint(alloc, "grep_files field \"{s}\" must be a {s} integer", .{ key, description }) };
    }
    return .{ .value = @intCast(value.integer) };
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

/// Searches the resolved root and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const result = try callWithOps(ctx, erased, .{});
    holdForTest();
    return result;
}

// Only tests set `FX_TEST_GREP_RELEASE`, such as
// `tests/e2e/tui-interrupt-recovery.test.ts`: a finished search then waits
// until the file it names exists, so the test can cancel the turn while the
// tool is still running. The libfx artifacts leave it out.
fn holdForTest() void {
    if (comptime build_options.libfx) return;
    const release_path = io_mod.getenvAbsolutePath("FX_TEST_GREP_RELEASE") orelse return;
    while (true) : (io_mod.sleep(std.time.ns_per_ms)) {
        std.Io.Dir.accessAbsolute(io_mod.getIo(), release_path, .{}) catch continue;
        return;
    }
}

const StatRootFn = *const fn ([]const u8) anyerror!std.Io.File.Stat;
const CollectDirectoryFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
) anyerror!grep_search.Result;
const CollectFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.Result;
const CountDirectoryFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
) anyerror!grep_search.CountResult;
const CountFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.CountResult;

const CallOps = struct {
    stat_root: StatRootFn = statRoot,
    collect_directory: CollectDirectoryFn = grep_search.collectDirectoryMatchesWithIgnored,
    collect_file: CollectFileFn = grep_search.collectRegularFileRoot,
    count_directory: CountDirectoryFn = grep_search.countDirectoryMatchesWithIgnored,
    count_file: CountFileFn = grep_search.countRegularFileRoot,
};

const SearchOutcome = union(enum) {
    matches: grep_search.Result,
    count: grep_search.CountResult,
    failure: []u8,
};

fn callWithOps(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, ops: CallOps) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    // The scan and the per-call work use the scratch allocator, so each search
    // returns its memory when it ends; only the result body comes from
    // `ctx.allocator`.
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const absolute_root = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", input.path, err) };
        }
        return tool_dispatch.failureWithScalar(ctx, "Unable to resolve grep search root: {f} ({s})", .{ model_context_encoding.scalar(input.path), @errorName(err) });
    };

    var include_pattern: ?glob_pattern.Pattern = null;
    if (input.include) |include| {
        include_pattern = glob_pattern.Pattern.compile(arena, include) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PatternTooLong => return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "grep_files field \"include\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes}) },
        };
    }

    const root_stat = ops.stat_root(absolute_root) catch |err| {
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
        }
        return tool_dispatch.failureWithScalar(ctx, "Unable to stat grep search root: {f} ({s})", .{ model_context_encoding.scalar(absolute_root), @errorName(err) });
    };

    return switch (try searchGrepRoot(ctx, arena, input, absolute_root, root_stat, include_pattern, ops)) {
        .failure => |body| .{ .failure = body },
        .count => |count_result| .{ .success = try formatCount(ctx.allocator, input.pattern, count_result) },
        .matches => |search_result| switch (input.mode) {
            .matches => .{ .success = try formatMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, input.context_lines, ctx.max_list_entries, ctx.max_read_file_line_len) },
            .files_with_matches => .{ .success = try formatFilesWithMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, ctx.max_list_entries) },
            .count => unreachable,
        },
    };
}

fn searchGrepRoot(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: *const Input,
    absolute_root: []const u8,
    root_stat: std.Io.File.Stat,
    include_pattern: ?glob_pattern.Pattern,
    ops: CallOps,
) tool_dispatch.DispatchError!SearchOutcome {
    return switch (root_stat.kind) {
        .directory => switch (input.mode) {
            .count => .{ .count = ops.count_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
        },
        .file => switch (input.mode) {
            .count => .{ .count = ops.count_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
        },
        else => .{ .failure = (try tool_dispatch.failureWithScalar(ctx, "Not a regular file or directory: {f}", .{model_context_encoding.scalar(absolute_root)})).failure },
    };
}

fn searchFailure(
    ctx: tool_dispatch.DispatchContext,
    absolute_root: []const u8,
    action: []const u8,
    err: anyerror,
) tool_dispatch.DispatchError!SearchOutcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
    }
    return .{ .failure = (try tool_dispatch.failureWithScalar(ctx, "Unable to {s}: {f} ({s})", .{ action, model_context_encoding.scalar(absolute_root), @errorName(err) })).failure };
}

fn statRoot(absolute_root: []const u8) anyerror!std.Io.File.Stat {
    return io_mod.statFile(std.Io.Dir.cwd(), absolute_root, .{});
}

fn formatMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    context_lines: usize,
    max_list_entries: usize,
    max_read_file_line_len: usize,
) tool_dispatch.DispatchError![]u8 {
    const matches = result.matches;
    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, matches.len);
    const end = @min(start + effective_limit, matches.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (matches.len == 0) {
        out.writer.print("[grep] no matches for {f}\n", .{text_utils.terminalSafe(pattern)}) catch return error.OutOfMemory;
    } else if (emitted == 0) {
        out.writer.print("[grep] no matches for {f} at offset {d} ({d} total matches)\n", .{ text_utils.terminalSafe(pattern), offset, matches.len }) catch return error.OutOfMemory;
    } else {
        if (start == 0 and end == matches.len) {
            out.writer.print("[grep] {d} matches for {f}\n", .{ emitted, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
        } else {
            out.writer.print("[grep] {d} matches for {f} (showing {d}-{d} of {d})\n", .{ emitted, text_utils.terminalSafe(pattern), start + 1, end, matches.len }) catch return error.OutOfMemory;
        }
        for (matches[start..end]) |match| {
            const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :fallback match.absolute_path;
            };
            writeMatchWithContext(arena, &out.writer, match, display_path, context_lines, max_read_file_line_len) catch return error.OutOfMemory;
        }
    }

    if (end < matches.len) {
        fmt_rt.print(&out.writer, "... more matches available; use offset {d} to continue\n", .{end}) catch return error.OutOfMemory;
    }
    try writeGrepResultNotes(&out.writer, result);
    if (matches.len == 0 and result.candidate_count > 0) {
        try writeRegexHint(&out.writer, "matches", pattern, result.candidate_count);
    }

    return try out.toOwnedSlice();
}

fn writeMatchWithContext(
    arena: Allocator,
    writer: *std.Io.Writer,
    match: grep_search.Match,
    display_path: []const u8,
    context_lines: usize,
    max_read_file_line_len: usize,
) !void {
    const content = if (context_lines > 0) try readContextContent(arena, match.absolute_path) else null;
    if (content) |text| {
        const first_line = if (match.line_number > context_lines) match.line_number - context_lines else 1;
        try writeContextRange(arena, writer, display_path, text, first_line, match.line_number, max_read_file_line_len);
    }
    try writeMatchLine(arena, writer, display_path, match, max_read_file_line_len);
    if (content) |text| {
        try writeContextRange(arena, writer, display_path, text, match.line_number + 1, match.line_number + context_lines + 1, max_read_file_line_len);
    }
}

fn readContextContent(arena: Allocator, absolute_path: []const u8) !?[]const u8 {
    // Follow a final symlink as the match read does, but refuse a FIFO or other
    // non-regular file swapped in after the match without a blocking open.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow) catch return null;
    defer file.close(io_mod.getIo());
    const content = io_mod.readFileToEnd(arena, &file, context_file_byte_cap + 1) catch return null;
    if (content.len > context_file_byte_cap) return null;
    if (!text_utils.isModelSafeText(content)) return null;
    return content;
}

fn writeContextRange(
    arena: Allocator,
    writer: *std.Io.Writer,
    display_path: []const u8,
    content: []const u8,
    start_line: usize,
    end_line_exclusive: usize,
    max_read_file_line_len: usize,
) !void {
    var line_number: usize = 1;
    var cursor: usize = 0;
    while (nextRealLine(content, &cursor)) |line| : (line_number += 1) {
        if (line_number < start_line) continue;
        if (line_number >= end_line_exclusive) break;
        try writer.print("   {f}:{d}- ", .{ text_utils.terminalSafe(display_path), line_number });
        try writeClippedLine(arena, writer, line, max_read_file_line_len);
    }
}

fn nextRealLine(content: []const u8, cursor: *usize) ?[]const u8 {
    if (cursor.* >= content.len) return null;

    const start = cursor.*;
    if (std.mem.findScalar(u8, content[start..], '\n')) |newline_offset| {
        const end = start + newline_offset;
        cursor.* = end + 1;
        return content[start..end];
    }

    cursor.* = content.len;
    return content[start..];
}

fn writeMatchLine(
    arena: Allocator,
    writer: *std.Io.Writer,
    display_path: []const u8,
    match: grep_search.Match,
    max_read_file_line_len: usize,
) !void {
    try writer.print(" - {f}:{d}: ", .{ text_utils.terminalSafe(display_path), match.line_number });
    try writeClippedLine(arena, writer, match.line, max_read_file_line_len);
}

// File text can hold escape sequences that the terminal would act on (RULES.md R4.6).
fn writeClippedLine(arena: Allocator, writer: *std.Io.Writer, line: []const u8, max_read_file_line_len: usize) !void {
    const clipped_len = text_utils.utf8BackwardBoundary(line, max_read_file_line_len);
    var safe_line: std.ArrayList(u8) = .empty;
    try text_utils.appendTerminalSafeLine(arena, &safe_line, line[0..clipped_len]);
    try writer.writeAll(safe_line.items);
    if (line.len > max_read_file_line_len) {
        try writer.writeAll("...");
    }
    try writer.writeByte('\n');
}

fn formatFilesWithMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(arena);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(arena);

    for (result.matches) |match| {
        if (seen.contains(match.absolute_path)) continue;
        try seen.put(arena, match.absolute_path, {});
        const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :fallback match.absolute_path;
        };
        try files.append(arena, display_path);
    }

    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, files.items.len);
    const end = @min(start + effective_limit, files.items.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (files.items.len == 0) {
        out.writer.print("[grep] no files with matches for {f}\n", .{text_utils.terminalSafe(pattern)}) catch return error.OutOfMemory;
    } else if (emitted == 0) {
        out.writer.print("[grep] no files with matches for {f} at offset {d} ({d} total files)\n", .{ text_utils.terminalSafe(pattern), offset, files.items.len }) catch return error.OutOfMemory;
    } else {
        if (start == 0 and end == files.items.len) {
            out.writer.print("[grep] {d} files with matches for {f}\n", .{ emitted, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
        } else {
            out.writer.print("[grep] {d} files with matches for {f} (showing {d}-{d} of {d})\n", .{ emitted, text_utils.terminalSafe(pattern), start + 1, end, files.items.len }) catch return error.OutOfMemory;
        }
        for (files.items[start..end]) |path| {
            out.writer.print(" - {f}\n", .{text_utils.terminalSafe(path)}) catch return error.OutOfMemory;
        }
    }
    if (end < files.items.len) {
        fmt_rt.print(&out.writer, "... more files available; use offset {d} to continue\n", .{end}) catch return error.OutOfMemory;
    }
    try writeGrepResultNotes(&out.writer, result);
    if (files.items.len == 0 and result.candidate_count > 0) {
        try writeRegexHint(&out.writer, "files_with_matches", pattern, result.candidate_count);
    }

    return try out.toOwnedSlice();
}

fn writeGrepResultNotes(
    writer: *std.Io.Writer,
    result: grep_search.Result,
) error{OutOfMemory}!void {
    if (result.truncated_reason) |reason| {
        switch (reason) {
            .collection_cap => fmt_rt.print(writer, "... match collection cap reached at {d} matches before all candidate files were scanned\n", .{grep_search.collection_cap}) catch return error.OutOfMemory,
        }
    }
    try candidateCompleteness(result).writeNotes(writer);
}

/// The candidate fields of a `grep_search.Result` or `CountResult`.
fn candidateCompleteness(result: anytype) tool_files.Completeness {
    return .{
        .incomplete = result.candidate_incomplete,
        .cap_reached = result.candidate_cap_reached,
        .visit_limit_reached = result.candidate_visit_limit_reached,
        .candidate_cap = result.candidate_cap,
        .skipped_overlong = result.skipped_overlong,
        .skipped_by_name = result.skipped_by_name,
    };
}

fn formatCount(
    alloc: Allocator,
    pattern: []const u8,
    result: grep_search.CountResult,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    out.writer.print("[grep] count {d} matching lines in {d} files for {f}\n", .{ result.matching_lines, result.matching_files, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
    try candidateCompleteness(result).writeNotes(&out.writer);
    if (result.matching_lines == 0 and result.candidate_count > 0) {
        try writeRegexHint(&out.writer, "count", pattern, result.candidate_count);
    }
    return try out.toOwnedSlice();
}

const regex_hint_line = "... grep_files searches literal text, not regex; search for a literal substring or split alternatives into separate calls\n";

fn writeRegexHint(writer: *std.Io.Writer, mode: []const u8, pattern: []const u8, candidate_count: usize) error{OutOfMemory}!void {
    if (looksLikeRegex(pattern)) {
        writer.writeAll(regex_hint_line) catch return error.OutOfMemory;
        debug_trace.logf("tool", "grep_files regex hint emitted mode={s} pattern_len={d} candidates={d}", .{ mode, pattern.len, candidate_count });
    }
}

fn looksLikeRegex(pattern: []const u8) bool {
    if (pattern.len <= 1) return false;
    if (pattern[0] == '^') return true;
    if (pattern[pattern.len - 1] == '$') {
        var slashes: usize = 0;
        var k = pattern.len - 1;
        while (k > 0 and pattern[k - 1] == '\\') : (k -= 1) slashes += 1;
        if (slashes % 2 == 0) return true;
    }

    var i: usize = 0;
    while (i < pattern.len) {
        const byte = pattern[i];
        if (byte == '\\') {
            if (i + 1 >= pattern.len) break;
            const next = pattern[i + 1];
            switch (next) {
                '\\' => {
                    i += 2;
                    continue;
                },
                's', 'd', 'w', 'b', '(', '[', '*', '.', '|' => return true,
                else => {},
            }
            i += 1;
            continue;
        }
        if (byte == '|') {
            if (i > 0 and i + 1 < pattern.len) {
                const prev = pattern[i - 1];
                const next = pattern[i + 1];
                if (prev != '|' and next != '|' and
                    prev != ' ' and prev != '\t' and
                    next != ' ' and next != '\t' and
                    next != '=' and next != '>')
                {
                    return true;
                }
            }
            i += 1;
            continue;
        }
        if (byte == '.' and i + 1 < pattern.len and (pattern[i + 1] == '*' or pattern[i + 1] == '+')) {
            return true;
        }
        i += 1;
    }
    return false;
}

fn displayPath(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8) ![]const u8 {
    if (workspace_root.len == 0) return absolute_path;
    return pathing.workspaceRelativePath(arena, workspace_root, absolute_path);
}

/// Reports that grep_files only observes filesystem content.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that grep_files has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn noopInputDeinit(_: *anyopaque, _: Allocator) void {}

const grep_files_dispatch_tool = tool_dispatch.Tool{
    .name = "grep_files",
    .description = "Grep files dispatch test fixture.",
    .model_schema = .{
        .name = "grep_files",
        .description = "Grep files dispatch test fixture.",
    },
    .executor_kind = .grep_files,
    .activity_kind = .read,
    .permission_target_kind = .path_optional_existing,
    .decode = decode,
    .validate = validate,
    .call = call,
    .reads_only_fn = readsOnly,
    .irreversible_fn = isIrreversible,
};

fn validateStackInput(alloc: Allocator, input: *Input, workspace_root: []const u8) !?[]u8 {
    return validate(.{ .allocator = alloc, .workspace_root = workspace_root }, .{ .ptr = input, .deinit_fn = noopInputDeinit });
}

fn expectDecodeFailure(args_json: []const u8, reason: []const u8) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expectEqualStrings(reason, body);
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expect(false);
        },
    }
}

fn expectDecodeInput(
    args_json: []const u8,
    pattern: []const u8,
    input_path: []const u8,
    include: ?[]const u8,
    case_insensitive: bool,
    head_limit: usize,
    offset: usize,
) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            defer erased.deinit(alloc);
            const input = erased.as(Input);
            try std.testing.expectEqualStrings(pattern, input.pattern);
            try std.testing.expectEqualStrings(input_path, input.path);
            if (include) |expected| {
                try std.testing.expect(input.include != null);
                try std.testing.expectEqualStrings(expected, input.include.?);
            } else {
                try std.testing.expect(input.include == null);
            }
            try std.testing.expectEqual(case_insensitive, input.case_insensitive);
            try std.testing.expectEqual(head_limit, input.head_limit);
            try std.testing.expectEqual(offset, input.offset);
        },
    }
}

fn grepArgsJson(
    alloc: Allocator,
    pattern: []const u8,
    maybe_path: ?[]const u8,
    maybe_include: ?[]const u8,
    case_insensitive: ?bool,
    head_limit: ?usize,
    offset: ?usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"pattern\":");
    try text_utils.writeJsonCompact(pattern, &out.writer);
    if (maybe_path) |path| {
        try out.writer.writeAll(",\"path\":");
        try text_utils.writeJsonCompact(path, &out.writer);
    }
    if (maybe_include) |include| {
        try out.writer.writeAll(",\"include\":");
        try text_utils.writeJsonCompact(include, &out.writer);
    }
    if (case_insensitive) |value| {
        try out.writer.print(",\"case_insensitive\":{}", .{value});
    }
    if (head_limit) |value| {
        try fmt_rt.print(&out.writer, ",\"head_limit\":{d}", .{value});
    }
    if (offset) |value| {
        try fmt_rt.print(&out.writer, ",\"offset\":{d}", .{value});
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn dispatchGrepFiles(
    alloc: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    maybe_path: ?[]const u8,
    maybe_include: ?[]const u8,
    case_insensitive: ?bool,
    head_limit: ?usize,
    offset: ?usize,
) !tool_dispatch.DispatchResult {
    const args = try grepArgsJson(alloc, pattern, maybe_path, maybe_include, case_insensitive, head_limit, offset);
    defer alloc.free(args);

    return dispatchGrepFilesRaw(alloc, workspace_root, args);
}

fn dispatchGrepFilesRaw(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
    }, registry, .{
        .id = "call_1",
        .name = "grep_files",
        .arguments_json = args_json,
    });
}

test "grep_files decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"pattern\":\"needle\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("needle", input.pattern);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "grep_files keeps only its result in the turn's allocator" {
    // fx passes the turn's arena as `allocator`, so a scan left there stays
    // until the turn ends and every search adds another.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    try tmp.dir.createDirPath(io_mod.getIo(), "many");
    for (0..2050) |i| {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "many/file-{d:0>4}.txt", .{i});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = if (i == 1) "needle\n" else "x\n" });
    }
    const args = try grepArgsJson(alloc, "needle", null, null, null, null, null);
    defer alloc.free(args);

    var turn_state = std.heap.ArenaAllocator.init(alloc);
    defer turn_state.deinit();
    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    for (0..2) |_| {
        const before = turn_state.queryCapacity();
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = turn_state.allocator(),
            .scratch_allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
        }, registry, .{ .id = "call_1", .name = "grep_files", .arguments_json = args });
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "many/file-0001.txt") != null);
        // Searching 2,050 files takes far more than this; the result does not.
        try std.testing.expect(turn_state.queryCapacity() - before < 64 * 1024);
    }
}

fn expectNoRawEscapeBytes(body: []const u8) !void {
    try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, '\r') == null);
}

fn expectEscapedText(alloc: Allocator, body: []const u8, raw: []const u8) !void {
    var escaped = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer escaped.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, body, escaped.bytes) != null);
}

test "grep_files writes escape bytes in a match line as visible escapes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "a.txt", "needle \x1b[31mred\x07\tend\r\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try expectNoRawEscapeBytes(result.body);
    try std.testing.expect(std.mem.find(u8, result.body, "\tend\n") != null);
    try expectEscapedText(alloc, result.body, "\x1b[31mred\x07");
}

test "grep_files writes escape bytes in context lines as visible escapes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "context.txt", "\x1b]0;title\x07\nneedle\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"context.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try expectNoRawEscapeBytes(result.body);
    try expectEscapedText(alloc, result.body, "\x1b]0;title\x07");
}

test "grep_files writes escape bytes in file names as visible escapes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const name = "esc\x1b[1mname.txt";
    const path = try writeTempFile(alloc, &tmp, name, "needle\n");
    defer alloc.free(path);

    var files_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"files_with_matches\"}");
    defer files_result.deinit(alloc);
    try std.testing.expectEqual(.success, files_result.status);
    try expectNoRawEscapeBytes(files_result.body);
    try expectEscapedText(alloc, files_result.body, name);

    var matches_result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer matches_result.deinit(alloc);
    try std.testing.expectEqual(.success, matches_result.status);
    try expectNoRawEscapeBytes(matches_result.body);
    try expectEscapedText(alloc, matches_result.body, name);
}

test "grep_files writes escape bytes in the pattern as visible escapes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "a.txt", "needle\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "\x1b[2Jabsent", null, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try expectNoRawEscapeBytes(result.body);
    try expectEscapedText(alloc, result.body, "\x1b[2Jabsent");
}

test "grep_files keeps tabs and plain text unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "a.txt", "needle\there\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - a.txt:1: needle\there\n", result.body);
}

test "grep_files clips a long match line at a whole UTF-8 character" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "a.txt", "needle éééé\n");
    defer alloc.free(path);
    const args = try grepArgsJson(alloc, "needle", null, null, null, null, null);
    defer alloc.free(args);

    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    // "needle " is 7 bytes and each "é" is 2, so byte 12 splits the third "é".
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_read_file_line_len = 12,
    }, registry, .{ .id = "call_1", .name = "grep_files", .arguments_json = args });
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - a.txt:1: needle éé...\n", result.body);
    try std.testing.expect(std.mem.find(u8, result.body, "\\x") == null);
}

test "context read of a match swapped for a FIFO returns no context without hanging" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTempFile(alloc, &tmp, "match.txt", "one\nneedle\nthree\n");
    defer alloc.free(path);
    try tmp.dir.deleteFile(io_mod.getIo(), "match.txt");
    const path_z = try alloc.allocSentinel(u8, path.len, 0);
    defer alloc.free(path_z);
    @memcpy(path_z, path);
    try testing_fifo.makeFifo(path_z.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(path_z.ptr);
    defer guard.finish();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const content = try readContextContent(arena_state.allocator(), path);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expect(content == null);
}

test "context_lines shows the lines around a match in a workspace symlink to a regular file" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const target = try writeTempFile(alloc, &tmp, "target.txt", "one\nneedle here\nthree\n");
    defer alloc.free(target);
    try tmp.dir.symLink(std.testing.io, "target.txt", "link.txt", .{ .is_directory = false });

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\".\",\"include\":\"link.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "   link.txt:1- one\n" ++
            " - link.txt:2: needle here\n" ++
            "   link.txt:3- three\n",
        result.body,
    );
}

test "a symlink to a FIFO gives no context lines and does not hang" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ workspace, "pipe" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);
    try tmp.dir.symLink(std.testing.io, "pipe", "trap.txt", .{ .is_directory = false });
    const link = try std.Io.Dir.path.join(alloc, &.{ workspace, "trap.txt" });
    defer alloc.free(link);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\".\",\"include\":\"trap.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const content = try readContextContent(arena_state.allocator(), link);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;

    try std.testing.expectEqualStrings("[grep] no matches for needle\n", result.body);
    try std.testing.expect(content == null);
}

fn writeTempFile(alloc: Allocator, tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) ![]u8 {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, sub_path);
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn countEmittedResultLines(body: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, " - ")) count += 1;
    }
    return count;
}

fn matchingLines(alloc: Allocator, count: usize) ![]grep_search.Match {
    const matches = try alloc.alloc(grep_search.Match, count);
    for (matches, 0..) |*match, i| {
        match.* = .{
            .absolute_path = "many.txt",
            .line_number = i + 1,
            .line = "needle",
        };
    }
    return matches;
}

fn grepFilesFailureWithOps(
    alloc: Allocator,
    workspace_root: []const u8,
    path: []const u8,
    include: ?[]const u8,
    ops: CallOps,
) ![]u8 {
    var input = Input{
        .pattern = try alloc.dupe(u8, "needle"),
        .path = try alloc.dupe(u8, path),
        .include = if (include) |value| try alloc.dupe(u8, value) else null,
        .case_insensitive = false,
        .head_limit = output_cap,
        .offset = 0,
    };
    defer input.deinit(alloc);

    const result = try callWithOps(.{ .allocator = alloc, .scratch_allocator = alloc, .workspace_root = workspace_root }, .{ .ptr = &input, .deinit_fn = noopInputDeinit }, ops);
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| return body,
        .success => |body| {
            defer alloc.free(body);
            return error.ExpectedFailure;
        },
    }
}

fn fakeStat(kind: std.Io.File.Kind) std.Io.File.Stat {
    return .{
        .inode = 0,
        .nlink = 1,
        .size = 0,
        .permissions = .default_file,
        .kind = kind,
        .atime = null,
        .mtime = .{ .nanoseconds = 0 },
        .ctime = .{ .nanoseconds = 0 },
        .block_size = 1,
    };
}

fn failingStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return error.InjectedStatFailure;
}

fn accessDeniedStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return error.AccessDenied;
}

fn directoryStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.directory);
}

fn fileStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.file);
}

fn namedPipeStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.named_pipe);
}

fn failingCollectDirectory(
    _: Allocator,
    _: Allocator,
    _: []const u8,
    _: []const u8,
    _: []const u8,
    _: bool,
    _: []const []const u8,
    _: ?glob_pattern.Pattern,
) anyerror!grep_search.Result {
    return error.InjectedWalkFailure;
}

fn failingCollectFile(
    _: Allocator,
    _: []const u8,
    _: []const u8,
    _: []const u8,
    _: bool,
    _: ?glob_pattern.Pattern,
) anyerror!grep_search.Result {
    return error.InjectedScanFailure;
}

test "grep_files decodes invalid argument shapes as failures" {
    try expectDecodeFailure("{", "grep_files arguments must be valid JSON");
    try expectDecodeFailure("[]", "grep_files arguments must be an object");
    try expectDecodeFailure("{\"path\":\".\"}", "grep_files requires string field \"pattern\"");
    try expectDecodeFailure("{\"pattern\":1}", "grep_files field \"pattern\" must be a string");
    try expectDecodeFailure("{\"pattern\":\"needle\",\"path\":1}", "grep_files field \"path\" must be a string");
    try expectDecodeFailure("{\"pattern\":\"needle\",\"include\":[\"*.zig\"]}", "grep_files field \"include\" must be a string");
    try expectDecodeFailure("{\"pattern\":\"needle\",\"case_insensitive\":\"true\"}", "grep_files field \"case_insensitive\" must be a boolean");
    try expectDecodeFailure("{\"pattern\":\"needle\",\"mode\":\"files\"}", "grep_files field \"mode\" must be one of matches, files_with_matches, count");
    try expectDecodeFailure("{\"pattern\":\"needle\",\"mode\":2}", "grep_files field \"mode\" must be a string");
}

test "grep_files names the fields it does not take and a wrong pattern in one refusal" {
    const fields_note = "; its fields are pattern, path, include, case_insensitive, mode, context_lines, head_limit, offset";
    try expectDecodeFailure("{\"query\":\"needle\",\"limit\":5}", "grep_files has no fields \"query\", \"limit\"; requires string field \"pattern\"" ++ fields_note);
    try expectDecodeFailure("{\"pattern\":null,\"glob\":\"*.zig\"}", "grep_files has no field \"glob\"; field \"pattern\" must be a string" ++ fields_note);
}

test "grep_files refuses a field it does not take before searching, and names its fields" {
    const fields_note = "; its fields are pattern, path, include, case_insensitive, mode, context_lines, head_limit, offset";
    try expectDecodeFailure("{\"pattern\":\"needle\",\"head_limt\":1}", "grep_files has no field \"head_limt\"" ++ fields_note);
    try expectDecodeFailure("{\"pattern\":\"needle\",\"limit\":1}", "grep_files has no field \"limit\"" ++ fields_note);
    try expectDecodeFailure("{\"pattern\":\"needle\",\"head_limit\":2,\"limit\":1}", "grep_files has no field \"limit\"" ++ fields_note);
    // grep's zero rule stays: head_limit has no zero-as-absent.
    try expectDecodeFailure("{\"pattern\":\"needle\",\"head_limit\":0}", "grep_files field \"head_limit\" must be a positive integer");
    // A null asks for nothing, so it changes no page.
    try expectDecodeInput("{\"pattern\":\"needle\",\"limit\":null,\"head_limit\":2}", "needle", ".", null, false, 2, 0);
}

test "grep_files validate preserves active raw pattern and path values" {
    const alloc = std.testing.allocator;
    var empty = Input{
        .pattern = try alloc.dupe(u8, " \t\n "),
        .path = try alloc.dupe(u8, "   "),
        .include = null,
        .case_insensitive = false,
        .head_limit = output_cap,
        .offset = 0,
    };
    defer empty.deinit(alloc);
    try std.testing.expect((try validateStackInput(alloc, &empty, "/tmp/workspace")) == null);
    try std.testing.expectEqualStrings(" \t\n ", empty.pattern);
    try std.testing.expectEqualStrings("   ", empty.path);
}

test "grep_files decodes defaults and all fields" {
    try expectDecodeInput("{\"pattern\":\"needle\"}", "needle", ".", null, false, output_cap, 0);
    try expectDecodeInput("{\"pattern\":\"needle\",\"path\":\"\"}", "needle", ".", null, false, output_cap, 0);
    try expectDecodeInput(
        "{\"pattern\":\"needle\",\"path\":\"src\",\"include\":\"*.zig\",\"case_insensitive\":true,\"head_limit\":5,\"offset\":2}",
        "needle",
        "src",
        "*.zig",
        true,
        5,
        2,
    );
    try expectDecodeInput("{\"pattern\":\"needle\",\"path\":null,\"include\":null,\"case_insensitive\":null,\"mode\":null}", "needle", ".", null, false, output_cap, 0);
}

test "grep_files decodes context_lines above cap as bounded" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"pattern\":\"needle\",\"context_lines\":99}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            defer erased.deinit(alloc);
            const input = erased.as(Input);
            try std.testing.expectEqual(context_lines_cap, input.context_lines);
        },
    }
}

test "grep_files Input ownership duplicates and frees under testing allocator" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"pattern\":\"needle\",\"path\":\"src\",\"include\":\"*.zig\"}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            const input = erased.as(Input);
            try std.testing.expectEqualStrings("needle", input.pattern);
            try std.testing.expectEqualStrings("src", input.path);
            try std.testing.expectEqualStrings("*.zig", input.include.?);
            erased.deinit(alloc);
        },
    }
}

test "grep_files reports resolver errors as model-visible failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", "missing.txt", null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(std.mem.startsWith(u8, result.body, "Unable to resolve grep search root: missing.txt ("));
}

test "grep_files reports overlong include patterns before scanning" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);
    const include = try alloc.alloc(u8, glob_pattern.max_pattern_bytes + 1);
    defer alloc.free(include);
    @memset(include, 'a');

    var result = try dispatchGrepFiles(alloc, workspace, "needle", path, include, null, null, null);
    defer result.deinit(alloc);

    const expected = try alloc.print("grep_files field \"include\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes});
    defer alloc.free(expected);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "grep_files reports stat failures after root resolution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{ .stat_root = failingStatRoot });
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "Unable to stat grep search root: "));
    try std.testing.expect(std.mem.endsWith(u8, body, "(InjectedStatFailure)"));
}

test "grep_files encodes control bytes in resolve and stat failure paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const missing_path = "bad\x1b[31m\x07\npath";
    var missing_result = try dispatchGrepFiles(alloc, workspace, "needle", missing_path, null, null, null, null);
    defer missing_result.deinit(alloc);
    try std.testing.expectEqual(.failure, missing_result.status);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, '\n') == null);
    try std.testing.expectEqualStrings(
        "Unable to resolve grep search root: bad&#x1b;[31m&#x07;&#x0a;path (FileNotFound)",
        missing_result.body,
    );

    const existing_path = try writeTempFile(alloc, &tmp, "bad\x1b[31m\x07\nfile.txt", "needle\n");
    defer alloc.free(existing_path);
    const stat_body = try grepFilesFailureWithOps(alloc, workspace, existing_path, null, .{ .stat_root = failingStatRoot });
    defer alloc.free(stat_body);
    try std.testing.expect(std.mem.findScalar(u8, stat_body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, stat_body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, stat_body, '\n') == null);
    try std.testing.expect(std.mem.find(u8, stat_body, "bad&#x1b;[31m&#x07;&#x0a;file.txt (InjectedStatFailure)") != null);
}

test "grep_files keeps plain paths unchanged in resolve and stat failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var missing_result = try dispatchGrepFiles(alloc, workspace, "needle", "missing.txt", null, null, null, null);
    defer missing_result.deinit(alloc);
    try std.testing.expectEqual(.failure, missing_result.status);
    try std.testing.expectEqualStrings("Unable to resolve grep search root: missing.txt (FileNotFound)", missing_result.body);

    const plain_path = try writeTempFile(alloc, &tmp, "plain.txt", "needle\n");
    defer alloc.free(plain_path);
    const stat_body = try grepFilesFailureWithOps(alloc, workspace, plain_path, null, .{ .stat_root = failingStatRoot });
    defer alloc.free(stat_body);
    const expected_stat = try alloc.print("Unable to stat grep search root: {s} (InjectedStatFailure)", .{plain_path});
    defer alloc.free(expected_stat);
    try std.testing.expectEqualStrings(expected_stat, stat_body);
}

test "grep_files access denial returns structured recovery" {
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-grep-files-access-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {};
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const workspace = try io_mod.realpathAlloc(alloc, root);
    defer alloc.free(workspace);
    const path = try std.Io.Dir.path.join(alloc, &.{ workspace, "file.txt" });
    defer alloc.free(path);
    {
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "needle\n");
    }

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{ .stat_root = accessDeniedStatRoot });
    defer alloc.free(body);

    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(body));
    try std.testing.expect(std.mem.find(u8, body, "\"tool_name\":\"grep_files\"") != null);
    try std.testing.expect(std.mem.find(u8, body, path) != null);
    try std.testing.expect(std.mem.find(u8, body, "AccessDenied") != null);
    try std.testing.expect(std.mem.find(u8, body, "symlink") != null);
}

test "grep_files reports walk failures for directory roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const body = try grepFilesFailureWithOps(alloc, workspace, ".", null, .{
        .stat_root = directoryStatRoot,
        .collect_directory = failingCollectDirectory,
    });
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "Unable to walk grep search root: "));
    try std.testing.expect(std.mem.endsWith(u8, body, "(InjectedWalkFailure)"));
}

test "grep_files reports scan failures for regular-file roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{
        .stat_root = fileStatRoot,
        .collect_file = failingCollectFile,
    });
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "Unable to scan grep file root: "));
    try std.testing.expect(std.mem.endsWith(u8, body, "(InjectedScanFailure)"));
}

test "grep_files single-file non-text root returns empty matches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "binary.txt", "needle\x00binary\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", path, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n", result.body);
}

test "grep_files single-file oversized root returns empty matches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const content = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(content);
    @memset(content, 'n');
    const path = try writeTempFile(alloc, &tmp, "large.txt", content);
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", path, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n", result.body);
}

test "grep_files reports non-file non-directory roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{ .stat_root = namedPipeStatRoot });
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "Not a regular file or directory: "));
}

test "grep_files encodes control bytes and quotes in non-file non-directory root failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "bad\x1b[31m\x07\n\"pipe", "needle\n");
    defer alloc.free(path);

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{ .stat_root = namedPipeStatRoot });
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "Not a regular file or directory: "));
    try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, body, '"') == null);
    try std.testing.expect(std.mem.find(u8, body, "bad&#x1b;[31m&#x07;&#x0a;&quot;pipe") != null);
}

test "grep_files encodes control bytes and quotes in walk and scan search failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const dir_path = try writeTempFile(alloc, &tmp, "bad\x1b[31m\x07\n\"dir/entry.txt", "needle\n");
    defer alloc.free(dir_path);
    const dir_only = std.Io.Dir.path.dirname(dir_path).?;
    const walk_body = try grepFilesFailureWithOps(alloc, workspace, dir_only, null, .{
        .stat_root = directoryStatRoot,
        .collect_directory = failingCollectDirectory,
    });
    defer alloc.free(walk_body);
    try std.testing.expect(std.mem.startsWith(u8, walk_body, "Unable to walk grep search root: "));
    try std.testing.expect(std.mem.findScalar(u8, walk_body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, walk_body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, walk_body, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, walk_body, '"') == null);
    try std.testing.expect(std.mem.find(u8, walk_body, "bad&#x1b;[31m&#x07;&#x0a;&quot;dir (InjectedWalkFailure)") != null);

    const file_path = try writeTempFile(alloc, &tmp, "bad\x1b[31m\x07\n\"file.txt", "needle\n");
    defer alloc.free(file_path);
    const scan_body = try grepFilesFailureWithOps(alloc, workspace, file_path, null, .{
        .stat_root = fileStatRoot,
        .collect_file = failingCollectFile,
    });
    defer alloc.free(scan_body);
    try std.testing.expect(std.mem.startsWith(u8, scan_body, "Unable to scan grep file root: "));
    try std.testing.expect(std.mem.findScalar(u8, scan_body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, scan_body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, scan_body, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, scan_body, '"') == null);
    try std.testing.expect(std.mem.find(u8, scan_body, "bad&#x1b;[31m&#x07;&#x0a;&quot;file.txt (InjectedScanFailure)") != null);
}

test "grep_files single-file search returns matching lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file_path = try writeTempFile(alloc, &tmp, "single.txt", "one\nneedle here\n");
    defer alloc.free(file_path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", file_path, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - single.txt:2: needle here\n", result.body);
}

test "grep_files single-file include matches the base name or the workspace path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file_path = try writeTempFile(alloc, &tmp, "src/single.zig", "needle\n");
    defer alloc.free(file_path);

    var basename_match = try dispatchGrepFiles(alloc, workspace, "needle", file_path, "*.zig", null, null, null);
    defer basename_match.deinit(alloc);
    try std.testing.expectEqual(.success, basename_match.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - src/single.zig:1: needle\n", basename_match.body);

    // A pattern with a slash matches the path relative to the workspace, as in
    // a search of the whole workspace.
    var path_pattern_match = try dispatchGrepFiles(alloc, workspace, "needle", file_path, "src/*.zig", null, null, null);
    defer path_pattern_match.deinit(alloc);
    try std.testing.expectEqual(.success, path_pattern_match.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - src/single.zig:1: needle\n", path_pattern_match.body);

    var path_pattern_miss = try dispatchGrepFiles(alloc, workspace, "needle", file_path, "lib/*.zig", null, null, null);
    defer path_pattern_miss.deinit(alloc);
    try std.testing.expectEqual(.success, path_pattern_miss.status);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n", path_pattern_miss.body);
}

test "grep_files walks multiple files without sorting" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const first = try writeTempFile(alloc, &tmp, "src/a.txt", "needle a\n");
    defer alloc.free(first);
    const second = try writeTempFile(alloc, &tmp, "src/nested/b.txt", "needle b\n");
    defer alloc.free(second);
    const miss = try writeTempFile(alloc, &tmp, "src/c.txt", "other\n");
    defer alloc.free(miss);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.startsWith(u8, result.body, "[grep] 2 matches for needle\n"));
    try std.testing.expect(std.mem.find(u8, result.body, "src/a.txt:1: needle a") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "src/nested/b.txt:1: needle b") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "src/c.txt") == null);
}

test "grep_files outside a repository names the entries it skipped by name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // The temporary folder sits below an ignored path, so the skipped names
    // apply as they do outside a repository.
    for ([_][]const u8{ "src/app.py", "build/config.py", "dist/old.py", "coverage/c.py", "app/build/gen.py" }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "MAX_RETRIES = 3\n"));
    }
    const note = "... skipped 4 entries named build, coverage, dist outside a git repository; pass path to search one\n";

    var files = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"MAX_RETRIES\",\"mode\":\"files_with_matches\"}");
    defer files.deinit(alloc);
    try std.testing.expectEqual(.success, files.status);
    try std.testing.expectEqualStrings("[grep] 1 files with matches for MAX_RETRIES\n - src/app.py\n" ++ note, files.body);

    var lines = try dispatchGrepFiles(alloc, workspace, "MAX_RETRIES", null, null, null, null, null);
    defer lines.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, lines.body, note));

    var count = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"MAX_RETRIES\",\"mode\":\"count\"}");
    defer count.deinit(alloc);
    try std.testing.expectEqualStrings("[grep] count 1 matching lines in 1 files for MAX_RETRIES\n" ++ note, count.body);

    var app = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"MAX_RETRIES\",\"mode\":\"files_with_matches\",\"path\":\"app\"}");
    defer app.deinit(alloc);
    try std.testing.expectEqualStrings("[grep] no files with matches for MAX_RETRIES\n... skipped 1 entry named build outside a git repository; pass path to search one\n", app.body);

    var inside = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"MAX_RETRIES\",\"mode\":\"files_with_matches\",\"path\":\"app/build\"}");
    defer inside.deinit(alloc);
    try std.testing.expectEqualStrings("[grep] 1 files with matches for MAX_RETRIES\n - app/build/gen.py\n", inside.body);
}

test "grep_files finds match beyond former traversal cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var i: usize = 0;
    while (i < 2050) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "many/file-{d:0>4}.txt", .{i});
        const path = try writeTempFile(alloc, &tmp, name, "not here\n");
        alloc.free(path);
    }
    const late = try writeTempFile(alloc, &tmp, "zzzz/match.txt", "needle late\n");
    defer alloc.free(late);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "zzzz/match.txt:1: needle late") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "traversal cap") == null);
}

test "grep_files include filters walked files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const kept = try writeTempFile(alloc, &tmp, "src/main.zig", "needle in zig\n");
    defer alloc.free(kept);
    const skipped = try writeTempFile(alloc, &tmp, "src/notes.txt", "needle in text\n");
    defer alloc.free(skipped);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, "*.zig", null, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "src/main.zig:1: needle in zig") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "notes.txt") == null);
}

test "grep_files supports ASCII case-insensitive matching" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "case.txt", "Needle Here\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, true, null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\n - case.txt:1: Needle Here\n", result.body);
}

test "grep_files paginates matching line output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "matches.txt", "needle one\nneedle two\nneedle three\n");
    defer alloc.free(path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", path, null, null, 1, 1);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle (showing 2-2 of 3)\n" ++
            " - matches.txt:2: needle two\n" ++
            "... more matches available; use offset 2 to continue\n",
        result.body,
    );
}

test "grep_files context_lines includes nearby lines around emitted matches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "context.txt", "one\ntwo\nneedle here\nfour\nfive\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"context.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "   context.txt:2- two\n" ++
            " - context.txt:3: needle here\n" ++
            "   context.txt:4- four\n",
        result.body,
    );
}

test "grep_files context_lines skips synthetic trailing line after final newline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "trailing.txt", "before\nneedle\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"trailing.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "   trailing.txt:1- before\n" ++
            " - trailing.txt:2: needle\n",
        result.body,
    );
}

test "grep_files context_lines skips after-context at EOF without final newline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "no-trailing.txt", "before\nneedle");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"no-trailing.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "   no-trailing.txt:1- before\n" ++
            " - no-trailing.txt:2: needle\n",
        result.body,
    );
}

test "grep_files context_lines preserves real blank lines in range" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "blank-context.txt", "before\nneedle\n\nafter\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"blank-context.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "   blank-context.txt:1- before\n" ++
            " - blank-context.txt:2: needle\n" ++
            "   blank-context.txt:3- \n",
        result.body,
    );
}

test "grep_files context_lines follows match pagination" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "paged.txt", "before one\nneedle one\nafter one\nbefore two\nneedle two\nafter two\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"paged.txt\",\"head_limit\":1,\"offset\":1,\"context_lines\":1}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle (showing 2-2 of 2)\n" ++
            "   paged.txt:4- before two\n" ++
            " - paged.txt:5: needle two\n" ++
            "   paged.txt:6- after two\n",
        result.body,
    );
}

test "grep_files context_lines does not affect files_with_matches or count modes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "modes.txt", "before\nneedle\nafter\n");
    defer alloc.free(path);

    var files_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"modes.txt\",\"mode\":\"files_with_matches\",\"context_lines\":1}");
    defer files_result.deinit(alloc);
    try std.testing.expectEqual(.success, files_result.status);
    try std.testing.expectEqualStrings("[grep] 1 files with matches for needle\n - modes.txt\n", files_result.body);

    var count_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"modes.txt\",\"mode\":\"count\",\"context_lines\":1}");
    defer count_result.deinit(alloc);
    try std.testing.expectEqual(.success, count_result.status);
    try std.testing.expectEqualStrings("[grep] count 1 matching lines in 1 files for needle\n", count_result.body);
}

test "grep_files files_with_matches mode returns unique paginated paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const one = try writeTempFile(alloc, &tmp, "one.txt", "needle first\nneedle second\n");
    defer alloc.free(one);
    const two = try writeTempFile(alloc, &tmp, "two.txt", "needle third\n");
    defer alloc.free(two);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"files_with_matches\",\"head_limit\":10}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.startsWith(u8, result.body, "[grep] 2 files with matches for needle\n"));
    try std.testing.expect(std.mem.find(u8, result.body, " - one.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, result.body, " - two.txt\n") != null);
    try std.testing.expectEqual(@as(usize, 2), countEmittedResultLines(result.body));
}

test "grep_files formatter uses active pagination cap" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, 3);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "needle", .{ .matches = matches }, 2, 0, 0, 2, 2000);
    defer alloc.free(body);

    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 1-2 of 3)\n" ++
            " - many.txt:1: needle\n" ++
            " - many.txt:2: needle\n" ++
            "... more matches available; use offset 2 to continue\n",
        body,
    );
}

test "grep_files formatter does not report output truncation for exactly active cap" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, tool_dispatch.default_max_list_entries);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "needle", .{ .matches = matches }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedResultLines(body));
    try std.testing.expect(std.mem.find(u8, body, "more matches available") == null);
}

test "grep_files formatter reports active truncation when cap hides matches" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, tool_dispatch.default_max_list_entries + 1);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "needle", .{ .matches = matches }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle (showing 1-100 of 101)\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedResultLines(body));
    try std.testing.expect(std.mem.endsWith(u8, body, "... more matches available; use offset 100 to continue\n"));
}

test "grep_files formatter reports collection cap separately from output truncation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, grep_search.collection_cap);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "needle", .{
        .matches = matches,
        .truncated_reason = .collection_cap,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle (showing 1-100 of 2000)\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedResultLines(body));
    try std.testing.expect(std.mem.find(u8, body, "... more matches available; use offset 100 to continue\n") != null);
    try std.testing.expect(std.mem.find(u8, body, "match collection cap reached at 2000 matches") != null);
}

test "grep_files count mode reports exact matching lines beyond collection cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    var i: usize = 0;
    while (i < grep_search.collection_cap + 1) : (i += 1) {
        try content.writer.writeAll("needle\n");
    }
    const path = try writeTempFile(alloc, &tmp, "many.txt", content.written());
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"count\"}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[grep] count 2001 matching lines in 1 files for needle\n", result.body);
    try std.testing.expectEqual(@as(usize, 0), countEmittedResultLines(result.body));
}

test "grep_files formatter reports candidate cap without output truncation wording" {
    const alloc = std.testing.allocator;

    const body = try formatMatches(alloc, alloc, "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_cap_reached = true,
        .candidate_cap = 2,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(body);

    try std.testing.expectEqualStrings("[grep] no matches for needle\n... candidate list may be incomplete; candidate cap 2 reached before all files were discovered\n", body);

    // A listing left incomplete by unreadable folders or git files says so,
    // not that the cap was reached.
    const unreadable = try formatMatches(alloc, alloc, "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_cap = 100000,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(unreadable);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n... candidate list may be incomplete; some folders or git files could not be read\n", unreadable);

    const visit_capped = try formatMatches(alloc, alloc, "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_visit_limit_reached = true,
        .candidate_cap = 100000,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(visit_capped);
    try std.testing.expect(std.mem.find(u8, visit_capped, "visited file limit ") != null);
}

test "grep_files classifiers are read-only and reversible" {
    const input = try std.testing.allocator.create(Input);
    input.* = .{
        .pattern = try std.testing.allocator.dupe(u8, "needle"),
        .path = try std.testing.allocator.dupe(u8, "."),
        .include = null,
        .case_insensitive = false,
        .head_limit = output_cap,
        .offset = 0,
    };
    const erased = tool_dispatch.ToolInput{ .ptr = input, .deinit_fn = inputDeinit };
    defer erased.deinit(std.testing.allocator);

    try std.testing.expect(readsOnly(erased));
    try std.testing.expect(!isIrreversible(erased));
}

test "statRoot returns NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/plain.txt", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "plain.txt" });
    defer alloc.free(missing);
    try std.testing.expectError(error.FileNotFound, statRoot(missing));

    const present = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "plain.txt" });
    defer alloc.free(present);
    try std.testing.expectEqual(std.Io.File.Kind.file, (try statRoot(present)).kind);

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "plain.txt" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, statRoot(parent_blocked));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "plain.txt" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, statRoot(ancestor_blocked));
}

test "grep_files looksLikeRegex distinguishes regex-like and literal patterns" {
    const regex_like = [_][]const u8{
        "foo|bar",
        "a.*b",
        "a.+b",
        "\\s+",
        "\\d",
        "\\w",
        "\\bword\\b",
        "^func ",
        "end$",
        "foo\\(bar\\)",
        "\\[a\\]",
        "\\*",
        "\\.",
        "foo\\|bar",
        "end\\\\$",
    };
    for (regex_like) |pattern| {
        try std.testing.expect(looksLikeRegex(pattern));
    }

    const literal_like = [_][]const u8{
        "PORT || 3000",
        "a || b",
        "PORT ||",
        "a | b",
        "| col |",
        "flags |= 1",
        "x |> f",
        "C:\\\\src",
        "C:\\\\data",
        "end\\\\\\$",
        "plain_text",
        "$HOME",
        "foo.bar",
        "[log]",
        "",
        "^",
        "$",
        "|",
        "end\\$",
        "a ^ b",
    };
    for (literal_like) |pattern| {
        try std.testing.expect(!looksLikeRegex(pattern));
    }
}

test "grep_files appends regex hint only on zero matches across all modes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty: grep_search.Result = .{ .matches = &.{}, .candidate_count = 1 };
    const single = [_]grep_search.Match{.{
        .absolute_path = "/tmp/a.txt",
        .line_number = 1,
        .line = "foo|bar",
    }};
    const one: grep_search.Result = .{ .matches = &single, .candidate_count = 1 };

    const matches_miss = try formatMatches(alloc, arena, "", "foo|bar", empty, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(matches_miss);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n" ++ regex_hint_line, matches_miss);

    const files_miss = try formatFilesWithMatches(alloc, arena, "", "foo|bar", empty, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_miss);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n" ++ regex_hint_line, files_miss);

    const count_miss = try formatCount(alloc, "foo|bar", .{ .candidate_count = 1 });
    defer alloc.free(count_miss);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n" ++ regex_hint_line, count_miss);

    const literal_miss = try formatMatches(alloc, arena, "", "PORT || 3000", empty, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(literal_miss);
    try std.testing.expectEqualStrings("[grep] no matches for PORT || 3000\n", literal_miss);

    const matches_hit = try formatMatches(alloc, arena, "", "foo|bar", one, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(matches_hit);
    try std.testing.expect(std.mem.find(u8, matches_hit, regex_hint_line) == null);

    const matches_past_offset = try formatMatches(alloc, arena, "", "foo|bar", one, output_cap, 1, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(matches_past_offset);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar at offset 1 (1 total matches)\n", matches_past_offset);

    const files_hit = try formatFilesWithMatches(alloc, arena, "", "foo|bar", one, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_hit);
    try std.testing.expect(std.mem.find(u8, files_hit, regex_hint_line) == null);

    const files_past_offset = try formatFilesWithMatches(alloc, arena, "", "foo|bar", one, output_cap, 1, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_past_offset);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar at offset 1 (1 total files)\n", files_past_offset);

    const count_hit = try formatCount(alloc, "foo|bar", .{ .matching_lines = 1, .matching_files = 1, .candidate_count = 1 });
    defer alloc.free(count_hit);
    try std.testing.expectEqualStrings("[grep] count 1 matching lines in 1 files for foo|bar\n", count_hit);
}

test "grep_files skips regex hint on zero candidates and prints hint after notes" {
    const alloc = std.testing.allocator;
    const zero: grep_search.Result = .{ .matches = &.{}, .candidate_count = 0 };

    const matches_zero = try formatMatches(alloc, alloc, "", "foo|bar", zero, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(matches_zero);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n", matches_zero);

    const files_zero = try formatFilesWithMatches(alloc, alloc, "", "foo|bar", zero, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_zero);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n", files_zero);

    const count_zero = try formatCount(alloc, "foo|bar", .{ .candidate_count = 0 });
    defer alloc.free(count_zero);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n", count_zero);

    const skipped_names = [_][]const u8{"build"};
    const skipped: tool_files.SkippedByName = .{ .count = 1, .names = &skipped_names };
    const with_note: grep_search.Result = .{ .matches = &.{}, .candidate_count = 1, .skipped_by_name = skipped };
    const note = "... skipped 1 entry named build outside a git repository; pass path to search one\n";

    const matches_noted = try formatMatches(alloc, alloc, "", "foo|bar", with_note, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000);
    defer alloc.free(matches_noted);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n" ++ note ++ regex_hint_line, matches_noted);

    const files_noted = try formatFilesWithMatches(alloc, alloc, "", "foo|bar", with_note, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_noted);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n" ++ note ++ regex_hint_line, files_noted);

    const count_noted = try formatCount(alloc, "foo|bar", .{ .candidate_count = 1, .skipped_by_name = skipped });
    defer alloc.free(count_noted);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n" ++ note ++ regex_hint_line, count_noted);
}
