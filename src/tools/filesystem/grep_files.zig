const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const build_options = @import("build_options");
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
const matches_footer_reserve_bytes: usize = 256;
const trailing_context_omitted_note = "  ... trailing context omitted (output size limit)\n";
comptime {
    std.debug.assert(trailing_context_omitted_note.len + 72 <= matches_footer_reserve_bytes);
}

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
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.Result;
const CollectFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.Result;
const CollectDirectoryFilesFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.FilesResult;
const CollectFileMatchFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.FilesResult;
const CountDirectoryFn = *const fn (
    Allocator,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.CountResult;
const CountFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
    ?*const std.atomic.Value(bool),
) anyerror!grep_search.CountResult;

const CallOps = struct {
    stat_root: StatRootFn = statRoot,
    collect_directory: CollectDirectoryFn = grep_search.collectDirectoryMatchesWithIgnored,
    collect_file: CollectFileFn = grep_search.collectRegularFileRoot,
    collect_directory_files: CollectDirectoryFilesFn = grep_search.collectDirectoryFilesWithIgnored,
    collect_file_match: CollectFileMatchFn = grep_search.collectRegularFileRootMatch,
    count_directory: CountDirectoryFn = grep_search.countDirectoryMatchesWithIgnored,
    count_file: CountFileFn = grep_search.countRegularFileRoot,
};

const SearchOutcome = union(enum) {
    matches: grep_search.Result,
    files: grep_search.FilesResult,
    count: grep_search.CountResult,
    failure: []u8,
};

fn callWithOps(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, ops: CallOps) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const policy = io_mod.dataless_policy.off();
    defer policy.restore();
    const input = erased.as(Input);
    if (ctx.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;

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
            error.TooManyBraceExpansions => {
                debug_trace.logf("tool", "grep_files include rejected reason=too_many_brace_expansions include_len={d} limit={d}", .{ include.len, glob_pattern.max_brace_expansions });
                return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "grep_files field \"include\" must expand to at most {d} brace alternatives", .{glob_pattern.max_brace_expansions}) };
            },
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
        .files => |files_result| .{ .success = try formatFilesWithMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, files_result, input.head_limit, input.offset, ctx.max_list_entries) },
        .matches => |search_result| .{ .success = try formatMatches(ctx.allocator, arena, ctx.workspace_root, absolute_root, input.pattern, search_result, input.head_limit, input.offset, input.context_lines, ctx.max_list_entries, ctx.max_read_file_line_len, ctx.max_tool_result_bytes) },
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
            .count => .{ .count = ops.count_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern, ctx.cancel_flag) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
            .files_with_matches => .{ .files = ops.collect_directory_files(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern, ctx.cancel_flag) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
            .matches => .{ .matches = ops.collect_directory(ctx.scratch_allocator, arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern, ctx.cancel_flag) catch |err| {
                return searchFailure(ctx, absolute_root, "walk grep search root", err);
            } },
        },
        .file => switch (input.mode) {
            .count => .{ .count = ops.count_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern, ctx.cancel_flag) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
            .files_with_matches => .{ .files = ops.collect_file_match(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern, ctx.cancel_flag) catch |err| {
                return searchFailure(ctx, absolute_root, "scan grep file root", err);
            } },
            .matches => .{ .matches = ops.collect_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern, ctx.cancel_flag) catch |err| {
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
    if (err == error.Cancelled) return error.Cancelled;
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
    }
    const hint = if (io_mod.dataless_policy.pathFailedOnCloudStorage(absolute_root)) ". It" ++ io_mod.dataless_policy.lookup_hint else "";
    return .{ .failure = (try tool_dispatch.failureWithScalar(ctx, "Unable to {s}: {f} ({s}){s}", .{ action, model_context_encoding.scalar(absolute_root), @errorName(err), hint })).failure };
}

fn statRoot(absolute_root: []const u8) anyerror!std.Io.File.Stat {
    return io_mod.statFile(std.Io.Dir.cwd(), absolute_root, .{});
}

fn formatMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    search_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    context_lines: usize,
    max_list_entries: usize,
    max_read_file_line_len: usize,
    max_output_bytes: usize,
) tool_dispatch.DispatchError![]u8 {
    const matches = result.matches;
    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, matches.len);
    const end = @min(start + effective_limit, matches.len);
    var emitted_end = end;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var notes_buf: std.Io.Writer.Allocating = .init(arena);
    defer notes_buf.deinit();
    var has_preformatted_notes = false;

    if (matches.len == 0) {
        out.writer.print("[grep] no matches for {f}\n", .{text_utils.terminalSafe(pattern)}) catch return error.OutOfMemory;
    } else if (end == start) {
        out.writer.print("[grep] no matches for {f} at offset {d} ({d} total matches)\n", .{ text_utils.terminalSafe(pattern), offset, matches.len }) catch return error.OutOfMemory;
    } else {
        var body_budget: ?usize = null;
        if (max_output_bytes > 0) {
            try writeGrepResultNotes(&notes_buf.writer, result);
            has_preformatted_notes = true;
            const header_reserve = try maxMatchesHeaderLen(arena, pattern, matches.len);
            body_budget = max_output_bytes -| (header_reserve +| notes_buf.written().len +| matches_footer_reserve_bytes);
        }

        // Format groups in scratch so an early budget stop reports the exact
        // emitted range in the header and keeps only the final output in `alloc`.
        var body: std.Io.Writer.Allocating = .init(arena);
        defer body.deinit();
        emitted_end = start;
        var any_trailing_context_omitted = false;
        const page = matches[start..end];
        var group_start: usize = 0;
        while (group_start < page.len) {
            const group_path = page[group_start].absolute_path;
            var group_end = group_start + 1;
            while (group_end < page.len and std.mem.eql(u8, page[group_end].absolute_path, group_path)) {
                group_end += 1;
            }
            const display_path = displayPath(arena, workspace_root, group_path) catch |err| fallback: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :fallback group_path;
            };
            const written = try writeFileGroup(
                arena,
                &body,
                workspace_root,
                search_root,
                page[group_start..group_end],
                display_path,
                context_lines,
                max_read_file_line_len,
                body_budget,
                emitted_end == start,
            );
            emitted_end += written.emitted;
            if (written.budget_reached) {
                any_trailing_context_omitted = written.trailing_context_omitted;
                debug_trace.logf(
                    "tool",
                    "grep_files budget reached emitted={d} trailing_context_omitted={}",
                    .{ emitted_end - start, any_trailing_context_omitted },
                );
                break;
            }
            group_start = group_end;
        }

        const emitted = emitted_end - start;
        if (start == 0 and emitted_end == matches.len) {
            out.writer.print("[grep] {d} matches for {f}\n", .{ emitted, text_utils.terminalSafe(pattern) }) catch return error.OutOfMemory;
        } else {
            out.writer.print("[grep] {d} matches for {f} (showing {d}-{d} of {d})\n", .{ emitted, text_utils.terminalSafe(pattern), start + 1, emitted_end, matches.len }) catch return error.OutOfMemory;
        }
        out.writer.writeAll(body.written()) catch return error.OutOfMemory;
        if (any_trailing_context_omitted) {
            out.writer.writeAll(trailing_context_omitted_note) catch return error.OutOfMemory;
        }
    }

    if (emitted_end < matches.len) {
        fmt_rt.print(&out.writer, "... more matches available; use offset {d} to continue\n", .{emitted_end}) catch return error.OutOfMemory;
    }
    if (has_preformatted_notes) {
        out.writer.writeAll(notes_buf.written()) catch return error.OutOfMemory;
    } else {
        try writeGrepResultNotes(&out.writer, result);
    }
    if (matches.len == 0 and result.candidate_count > 0) {
        try writeRegexHint(&out.writer, "matches", pattern, result.candidate_count);
    }

    return try out.toOwnedSlice();
}

fn maxMatchesHeaderLen(arena: Allocator, pattern: []const u8, total_matches: usize) error{OutOfMemory}!usize {
    var probe: std.Io.Writer.Allocating = .init(arena);
    defer probe.deinit();
    probe.writer.print(
        "[grep] {d} matches for {f} (showing {d}-{d} of {d})\n",
        .{ total_matches, text_utils.terminalSafe(pattern), total_matches, total_matches, total_matches },
    ) catch return error.OutOfMemory;
    return probe.written().len;
}

fn fitsBudget(len: usize, max_bytes: ?usize) bool {
    return if (max_bytes) |limit| len <= limit else true;
}

const Hunk = struct {
    start: usize,
    end: usize,
};

const ContextStatus = enum {
    ok,
    outside_workspace,
    binary,
    unreadable,
    skipped,
};

const GroupWriteResult = struct {
    emitted: usize,
    budget_reached: bool,
    trailing_context_omitted: bool = false,
};

const StreamResult = struct {
    status: ContextStatus,
    emitted: usize,
    budget_reached: bool,
    trailing_context_omitted: bool = false,
};

fn writeFileGroup(
    arena: Allocator,
    out: *std.Io.Writer.Allocating,
    workspace_root: []const u8,
    search_root: []const u8,
    group: []const grep_search.Match,
    display_path: []const u8,
    context_lines: usize,
    max_read_file_line_len: usize,
    max_bytes: ?usize,
    require_one: bool,
) error{OutOfMemory}!GroupWriteResult {
    const group_saved_len = out.written().len;
    out.writer.print("{f}\n", .{text_utils.terminalSafe(display_path)}) catch return error.OutOfMemory;
    if (!require_one and !fitsBudget(out.written().len, max_bytes)) {
        out.shrinkRetainingCapacity(group_saved_len);
        return .{ .emitted = 0, .budget_reached = true };
    }
    if (context_lines == 0) {
        const written = try writeMatchLinesBounded(arena, out, group, max_read_file_line_len, max_bytes, require_one);
        if (written.emitted == 0) out.shrinkRetainingCapacity(group_saved_len);
        return written;
    }
    const header_end = out.written().len;
    if (!require_one and max_bytes != null and group.len > 0) {
        try writeMatchLine(arena, &out.writer, group[0], max_read_file_line_len);
        const first_match_fits = fitsBudget(out.written().len, max_bytes);
        out.shrinkRetainingCapacity(if (first_match_fits) header_end else group_saved_len);
        if (!first_match_fits) {
            return .{ .emitted = 0, .budget_reached = true, .trailing_context_omitted = false };
        }
    }
    const stream = try streamGroupContext(arena, out, workspace_root, search_root, group, context_lines, max_read_file_line_len, max_bytes, require_one);
    if (stream.status == .ok) {
        if (stream.emitted == 0) out.shrinkRetainingCapacity(group_saved_len);
        return .{
            .emitted = stream.emitted,
            .budget_reached = stream.budget_reached,
            .trailing_context_omitted = stream.trailing_context_omitted,
        };
    }
    debug_trace.logf("tool", "grep_files context omitted reason={s}", .{@tagName(stream.status)});
    out.shrinkRetainingCapacity(header_end);
    const note: []const u8 = switch (stream.status) {
        .ok => unreachable,
        .outside_workspace => "  ... context omitted (outside workspace)\n",
        .binary => "  ... context omitted (binary)\n",
        .unreadable => "  ... context omitted (unreadable)\n",
        .skipped => "",
    };
    const fallback_budget = if (max_bytes) |limit| limit -| note.len else null;
    const fallback = try writeMatchLinesBounded(arena, out, group, max_read_file_line_len, fallback_budget, require_one);
    if (fallback.emitted == 0) {
        out.shrinkRetainingCapacity(group_saved_len);
        return .{ .emitted = 0, .budget_reached = true };
    }
    if (note.len > 0) {
        out.writer.writeAll(note) catch return error.OutOfMemory;
    }
    return fallback;
}

fn isStrictlyAscending(group: []const grep_search.Match) bool {
    if (group.len == 0 or group[0].line_number == 0) return false;
    for (group[1..], group[0 .. group.len - 1]) |cur, prev| {
        if (cur.line_number <= prev.line_number) return false;
    }
    return true;
}

fn nextHunk(group: []const grep_search.Match, index: *usize, context_lines: usize) ?Hunk {
    if (index.* >= group.len) return null;
    const start = @max(@as(usize, 1), group[index.*].line_number -| context_lines);
    var end = group[index.*].line_number +| context_lines;
    index.* += 1;
    while (index.* < group.len) : (index.* += 1) {
        const next_start = @max(@as(usize, 1), group[index.*].line_number -| context_lines);
        if (next_start > end +| 1) break;
        end = @max(end, group[index.*].line_number +| context_lines);
    }
    return .{ .start = start, .end = end };
}

fn appendBounded(arena: Allocator, list: *std.ArrayList(u8), bytes: []const u8, cap: usize) error{OutOfMemory}!void {
    if (list.items.len >= cap) return;
    const take = @min(bytes.len, cap - list.items.len);
    try list.appendSlice(arena, bytes[0..take]);
}

const ContextOpenResult = union(enum) {
    file: std.Io.File,
    err: ContextStatus,
};

fn openContainedContextFile(
    arena: Allocator,
    workspace_root: []const u8,
    search_root: []const u8,
    absolute_path: []const u8,
) error{OutOfMemory}!ContextOpenResult {
    // Both roots are canonical when supplied by `callWithOps`. Guard `.len > 0`
    // because `pathing.pathInside("", "")` returns `true`.
    if (workspace_root.len == 0 and search_root.len == 0) return .{ .err = .outside_workspace };
    const resolved = io_mod.realpathAlloc(arena, absolute_path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .err = .unreadable };
    };
    const allowed = (workspace_root.len > 0 and pathing.pathInside(workspace_root, resolved)) or
        (search_root.len > 0 and pathing.pathInside(search_root, resolved));
    if (!allowed) return .{ .err = .outside_workspace };

    // Walk every parent directory component and open the final entry without
    // following symlinks so a post-scan swap cannot escape containment and
    // hardlinks do not depend on reverse path lookups.
    const parent_path = std.Io.Dir.path.dirname(resolved) orelse return .{ .err = .unreadable };
    const base_name = std.Io.Dir.path.basename(resolved);
    if (base_name.len == 0 or std.mem.eql(u8, base_name, ".") or std.mem.eql(u8, base_name, "..")) {
        return .{ .err = .unreadable };
    }
    const io = io_mod.getIo();
    var parent_dir = io_mod.openDirAbsoluteNoFollow(parent_path, .{}) catch return .{ .err = .unreadable };
    defer parent_dir.close(io);
    const file = io_mod.openExistingReadOnlyRegularFile(parent_dir, base_name, .no_follow) catch return .{ .err = .unreadable };
    return .{ .file = file };
}

fn streamGroupContext(
    arena: Allocator,
    out: *std.Io.Writer.Allocating,
    workspace_root: []const u8,
    search_root: []const u8,
    group: []const grep_search.Match,
    context_lines: usize,
    max_read_file_line_len: usize,
    max_bytes: ?usize,
    require_one: bool,
) error{OutOfMemory}!StreamResult {
    if (!isStrictlyAscending(group)) return .{ .status = .skipped, .emitted = 0, .budget_reached = false };
    var file = switch (try openContainedContextFile(arena, workspace_root, search_root, group[0].absolute_path)) {
        .file => |opened| opened,
        .err => |status| return .{ .status = status, .emitted = 0, .budget_reached = false },
    };
    defer file.close(io_mod.getIo());

    var read_buf: [grep_search.chunk_bytes]u8 = undefined;
    var file_reader = file.reader(io_mod.getIo(), &read_buf);
    return streamGroupContextFromReader(arena, out, &file_reader.interface, group, context_lines, max_read_file_line_len, max_bytes, require_one);
}

fn streamGroupContextFromReader(
    arena: Allocator,
    out: *std.Io.Writer.Allocating,
    reader: *std.Io.Reader,
    group: []const grep_search.Match,
    context_lines: usize,
    max_read_file_line_len: usize,
    max_bytes: ?usize,
    require_one: bool,
) error{OutOfMemory}!StreamResult {
    if (!isStrictlyAscending(group)) return .{ .status = .skipped, .emitted = 0, .budget_reached = false };

    const long_line_cap = @min(max_read_file_line_len, grep_search.chunk_bytes);
    const keep_cap = long_line_cap + 1;
    var long_line: std.ArrayList(u8) = .empty;
    defer long_line.deinit(arena);
    var long_active = false;

    var committed_len = out.written().len;
    var committed_matches: usize = 0;

    var hunk_cursor: usize = 0;
    var current_hunk = nextHunk(group, &hunk_cursor, context_lines);
    var match_idx: usize = 0;
    var need_separator = false;
    var line_number: usize = 1;

    while (current_hunk) |hunk| {
        const is_match = match_idx < group.len and group[match_idx].line_number == line_number;
        const need_text = line_number >= hunk.start and !is_match;
        const line: []const u8, const last = if (reader.peekDelimiterInclusive('\n')) |with_newline|
            .{ with_newline[0 .. with_newline.len - 1], false }
        else |err| switch (err) {
            error.EndOfStream => .{ reader.buffered(), true },
            error.StreamTooLong => {
                const buffered = reader.buffered();
                const piece_len = buffered.len - text_utils.incompleteUtf8Tail(buffered);
                if (piece_len == 0) return .{ .status = .binary, .emitted = 0, .budget_reached = false };
                const piece = buffered[0..piece_len];
                if (!text_utils.isModelSafeText(piece)) return .{ .status = .binary, .emitted = 0, .budget_reached = false };
                if (need_text) try appendBounded(arena, &long_line, piece, keep_cap);
                long_active = true;
                reader.toss(piece_len);
                continue;
            },
            error.ReadFailed => return .{ .status = .unreadable, .emitted = 0, .budget_reached = false },
        };
        if (last and line.len == 0 and !long_active and !is_match) break;
        if (!text_utils.isModelSafeText(line)) return .{ .status = .binary, .emitted = 0, .budget_reached = false };

        if (line_number >= hunk.start) {
            if (need_separator) {
                out.writer.writeAll("  --\n") catch return error.OutOfMemory;
                need_separator = false;
            }
            if (is_match) {
                try writeMatchLine(arena, &out.writer, group[match_idx], max_read_file_line_len);
                match_idx += 1;
                if (fitsBudget(out.written().len, max_bytes)) {
                    committed_len = out.written().len;
                    committed_matches = match_idx;
                } else if (!require_one or committed_matches > 0) {
                    out.shrinkRetainingCapacity(committed_len);
                    return .{ .status = .ok, .emitted = committed_matches, .budget_reached = true, .trailing_context_omitted = false };
                } else {
                    const trailing_omitted = if (context_lines > 0 and !last) blk: {
                        reader.toss(line.len + 1);
                        _ = reader.peekByte() catch |err| switch (err) {
                            error.EndOfStream => break :blk false,
                            error.ReadFailed => break :blk true,
                        };
                        break :blk true;
                    } else false;
                    return .{ .status = .ok, .emitted = 1, .budget_reached = true, .trailing_context_omitted = trailing_omitted };
                }
            } else {
                if (long_active) {
                    try appendBounded(arena, &long_line, line, keep_cap);
                    try writeContextLine(arena, &out.writer, line_number, long_line.items, long_line_cap);
                } else {
                    try writeContextLine(arena, &out.writer, line_number, line, max_read_file_line_len);
                }
                if (!fitsBudget(out.written().len, max_bytes)) {
                    if (!require_one or committed_matches > 0) {
                        out.shrinkRetainingCapacity(committed_len);
                        const trailing_omitted = committed_matches > 0 and line_number <= group[committed_matches - 1].line_number +| context_lines;
                        return .{ .status = .ok, .emitted = committed_matches, .budget_reached = true, .trailing_context_omitted = trailing_omitted };
                    }
                } else if (match_idx > 0 and line_number <= group[match_idx - 1].line_number +| context_lines) {
                    committed_len = out.written().len;
                }
            }
        }
        if (last) break;
        if (line_number == hunk.end) {
            current_hunk = nextHunk(group, &hunk_cursor, context_lines);
            if (current_hunk == null) break;
            need_separator = true;
        }
        reader.toss(line.len + 1);
        line_number += 1;
        long_active = false;
        long_line.clearRetainingCapacity();
    }
    return if (match_idx == group.len)
        .{ .status = .ok, .emitted = match_idx, .budget_reached = false }
    else
        .{ .status = .skipped, .emitted = 0, .budget_reached = false };
}

fn writeMatchLinesBounded(
    arena: Allocator,
    out: *std.Io.Writer.Allocating,
    group: []const grep_search.Match,
    max_read_file_line_len: usize,
    max_bytes: ?usize,
    require_one: bool,
) error{OutOfMemory}!GroupWriteResult {
    for (group, 0..) |match, i| {
        const saved_len = out.written().len;
        try writeMatchLine(arena, &out.writer, match, max_read_file_line_len);
        if (!fitsBudget(out.written().len, max_bytes)) {
            if (!require_one or i > 0) {
                out.shrinkRetainingCapacity(saved_len);
                return .{ .emitted = i, .budget_reached = true };
            }
            return .{ .emitted = 1, .budget_reached = true };
        }
    }
    return .{ .emitted = group.len, .budget_reached = false };
}

fn writeContextLine(
    arena: Allocator,
    writer: *std.Io.Writer,
    line_number: usize,
    line: []const u8,
    max_read_file_line_len: usize,
) error{OutOfMemory}!void {
    fmt_rt.print(writer, "  {d}- ", .{line_number}) catch return error.OutOfMemory;
    try writeClippedLine(arena, writer, line, max_read_file_line_len);
}

fn writeMatchLine(
    arena: Allocator,
    writer: *std.Io.Writer,
    match: grep_search.Match,
    max_read_file_line_len: usize,
) error{OutOfMemory}!void {
    fmt_rt.print(writer, "  {d}: ", .{match.line_number}) catch return error.OutOfMemory;
    try writeClippedLine(arena, writer, match.line, max_read_file_line_len);
}

// File text can hold escape sequences that the terminal would act on (RULES.md S8).
fn writeClippedLine(arena: Allocator, writer: *std.Io.Writer, line: []const u8, max_read_file_line_len: usize) error{OutOfMemory}!void {
    const clipped_len = text_utils.utf8BackwardBoundary(line, max_read_file_line_len);
    var safe_line: std.ArrayList(u8) = .empty;
    defer safe_line.deinit(arena);
    try text_utils.appendTerminalSafeLine(arena, &safe_line, line[0..clipped_len]);
    writer.writeAll(safe_line.items) catch return error.OutOfMemory;
    if (line.len > max_read_file_line_len) {
        writer.writeAll("...") catch return error.OutOfMemory;
    }
    writer.writeByte('\n') catch return error.OutOfMemory;
}

fn formatFilesWithMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.FilesResult,
    head_limit: usize,
    offset: usize,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var seen: std.array_hash_map.String(void) = .empty;
    defer seen.deinit(arena);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(arena);

    for (result.files) |absolute_path| {
        if (seen.contains(absolute_path)) continue;
        try seen.put(arena, absolute_path, {});
        const display_path = displayPath(arena, workspace_root, absolute_path) catch |err| fallback: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :fallback absolute_path;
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
    result: anytype,
) error{OutOfMemory}!void {
    if (result.truncated_reason) |reason| {
        switch (reason) {
            .collection_cap => fmt_rt.print(writer, "... match collection cap reached at {d} matches before all candidate files were scanned\n", .{grep_search.collection_cap}) catch return error.OutOfMemory,
            .file_collection_cap => fmt_rt.print(writer, "... file collection cap reached at {d} files before all candidate files were scanned\n", .{grep_search.file_collection_cap}) catch return error.OutOfMemory,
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
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\na.txt\n  1: needle\there\n", result.body);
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
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\na.txt\n  1: needle éé...\n", result.body);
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
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const matches = [_]grep_search.Match{.{ .absolute_path = path, .line_number = 2, .line = "needle" }};
    const root = std.Io.Dir.path.dirname(path).?;
    const stream = try streamGroupContext(arena_state.allocator(), &out, root, root, &matches, 1, 2000, null, true);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectEqual(ContextStatus.unreadable, stream.status);
    try std.testing.expectEqualStrings("", out.written());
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
            "link.txt\n" ++
            "  1- one\n" ++
            "  2: needle here\n" ++
            "  3- three\n",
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
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const matches = [_]grep_search.Match{.{ .absolute_path = link, .line_number = 2, .line = "needle" }};
    const stream = try streamGroupContext(arena_state.allocator(), &out, workspace, workspace, &matches, 1, 2000, null, true);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;

    try std.testing.expectEqualStrings("[grep] no matches for needle\n", result.body);
    try std.testing.expectEqual(ContextStatus.unreadable, stream.status);
    try std.testing.expectEqualStrings("", out.written());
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

fn countEmittedMatchLines(body: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        var i: usize = 2;
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
        if (i > 2 and std.mem.startsWith(u8, line[i..], ": ")) count += 1;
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
    _: ?*const std.atomic.Value(bool),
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
    _: ?*const std.atomic.Value(bool),
) anyerror!grep_search.Result {
    return error.InjectedScanFailure;
}

test "grep_files returns error.Cancelled when the turn cancel flag is set" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file = try writeTempFile(alloc, &tmp, "corpus/needle.txt", "needle\n");
    defer alloc.free(file);
    var input = Input{
        .pattern = try alloc.dupe(u8, "needle"),
        .path = try alloc.dupe(u8, "corpus"),
        .include = null,
        .case_insensitive = false,
        .head_limit = output_cap,
        .offset = 0,
    };
    defer input.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(true);
    const result = call(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .workspace_root = workspace,
        .cancel_flag = &cancel,
    }, .{ .ptr = &input, .deinit_fn = noopInputDeinit });
    if (result) |value| {
        var owned = value;
        owned.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.Cancelled, err);
    }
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

test "grep_files rejects include patterns exceeding the brace expansion cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const include = "{0,1,2,3,4,5,6,7,8,9,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w}";
    var result = try dispatchGrepFiles(alloc, workspace, "needle", path, include, null, null, null);
    defer result.deinit(alloc);

    const expected = try alloc.print("grep_files field \"include\" must expand to at most {d} brace alternatives", .{glob_pattern.max_brace_expansions});
    defer alloc.free(expected);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings(expected, result.body);

    var matched = try dispatchGrepFiles(alloc, workspace, "needle", path, "*.{txt,md}", null, null, null);
    defer matched.deinit(alloc);
    try std.testing.expectEqual(.success, matched.status);
    try std.testing.expect(std.mem.find(u8, matched.body, "file.txt\n  1: needle\n") != null);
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
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\nsingle.txt\n  2: needle here\n", result.body);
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
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\nsrc/single.zig\n  1: needle\n", basename_match.body);

    // A pattern with a slash matches the path relative to the workspace, as in
    // a search of the whole workspace.
    var path_pattern_match = try dispatchGrepFiles(alloc, workspace, "needle", file_path, "src/*.zig", null, null, null);
    defer path_pattern_match.deinit(alloc);
    try std.testing.expectEqual(.success, path_pattern_match.status);
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\nsrc/single.zig\n  1: needle\n", path_pattern_match.body);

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
    try std.testing.expect(std.mem.find(u8, result.body, "src/a.txt\n  1: needle a\n") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "src/nested/b.txt\n  1: needle b\n") != null);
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
    try std.testing.expect(std.mem.find(u8, result.body, "zzzz/match.txt\n  1: needle late\n") != null);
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
    try std.testing.expect(std.mem.find(u8, result.body, "src/main.zig\n  1: needle in zig\n") != null);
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
    try std.testing.expectEqualStrings("[grep] 1 matches for needle\ncase.txt\n  1: Needle Here\n", result.body);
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
            "matches.txt\n" ++
            "  2: needle two\n" ++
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
            "context.txt\n" ++
            "  2- two\n" ++
            "  3: needle here\n" ++
            "  4- four\n",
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
            "trailing.txt\n" ++
            "  1- before\n" ++
            "  2: needle\n",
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
            "no-trailing.txt\n" ++
            "  1- before\n" ++
            "  2: needle\n",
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
            "blank-context.txt\n" ++
            "  1- before\n" ++
            "  2: needle\n" ++
            "  3- \n",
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
            "paged.txt\n" ++
            "  4- before two\n" ++
            "  5: needle two\n" ++
            "  6- after two\n",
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

test "grep_files files_with_matches scans past collection cap of matching lines in earlier file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var heavy: std.Io.Writer.Allocating = .init(alloc);
    defer heavy.deinit();
    for (0..grep_search.collection_cap + 200) |_| {
        try heavy.writer.writeAll("needle line\n");
    }
    alloc.free(try writeTempFile(alloc, &tmp, "alpha.txt", heavy.written()));
    alloc.free(try writeTempFile(alloc, &tmp, "beta.txt", "needle line\n"));
    alloc.free(try writeTempFile(alloc, &tmp, "gamma.txt", "unrelated\n"));

    var dir_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"files_with_matches\"}");
    defer dir_result.deinit(alloc);
    try std.testing.expectEqual(.success, dir_result.status);
    try std.testing.expectEqualStrings("[grep] 2 files with matches for needle\n - alpha.txt\n - beta.txt\n", dir_result.body);

    var file_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"alpha.txt\",\"mode\":\"files_with_matches\"}");
    defer file_result.deinit(alloc);
    try std.testing.expectEqual(.success, file_result.status);
    try std.testing.expectEqualStrings("[grep] 1 files with matches for needle\n - alpha.txt\n", file_result.body);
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

    const body = try formatMatches(alloc, arena_state.allocator(), "", "", "needle", .{ .matches = matches }, 2, 0, 0, 2, 2000, 0);
    defer alloc.free(body);

    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 1-2 of 3)\n" ++
            "many.txt\n" ++
            "  1: needle\n" ++
            "  2: needle\n" ++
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

    const body = try formatMatches(alloc, arena_state.allocator(), "", "", "needle", .{ .matches = matches }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle\nmany.txt\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedMatchLines(body));
    try std.testing.expect(std.mem.find(u8, body, "more matches available") == null);
}

test "grep_files formatter reports active truncation when cap hides matches" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, tool_dispatch.default_max_list_entries + 1);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "", "needle", .{ .matches = matches }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle (showing 1-100 of 101)\nmany.txt\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedMatchLines(body));
    try std.testing.expect(std.mem.endsWith(u8, body, "... more matches available; use offset 100 to continue\n"));
}

test "grep_files formatter reports collection cap separately from output truncation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = try matchingLines(alloc, grep_search.collection_cap);
    defer alloc.free(matches);

    const body = try formatMatches(alloc, arena_state.allocator(), "", "", "needle", .{
        .matches = matches,
        .truncated_reason = .collection_cap,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[grep] 100 matches for needle (showing 1-100 of 2000)\nmany.txt\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedMatchLines(body));
    try std.testing.expect(std.mem.find(u8, body, "... more matches available; use offset 100 to continue\n") != null);
    try std.testing.expect(std.mem.find(u8, body, "match collection cap reached at 2000 matches") != null);

    const capped_files = [_][]const u8{"a.txt"};
    const files_body = try formatFilesWithMatches(alloc, arena_state.allocator(), "", "needle", .{
        .files = &capped_files,
        .truncated_reason = .file_collection_cap,
    }, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_body);
    try std.testing.expect(std.mem.find(u8, files_body, "... file collection cap reached at 2000 files before all candidate files were scanned\n") != null);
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
    try std.testing.expectEqual(@as(usize, 0), countEmittedMatchLines(result.body));
}

test "grep_files formatter reports candidate cap without output truncation wording" {
    const alloc = std.testing.allocator;

    const body = try formatMatches(alloc, alloc, "", "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_cap_reached = true,
        .candidate_cap = 2,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(body);

    try std.testing.expectEqualStrings("[grep] no matches for needle\n... candidate list may be incomplete; candidate cap 2 reached before all files were discovered\n", body);

    // A listing left incomplete by unreadable folders or git files says so,
    // not that the cap was reached.
    const unreadable = try formatMatches(alloc, alloc, "", "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_cap = 100000,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(unreadable);
    try std.testing.expectEqualStrings("[grep] no matches for needle\n... candidate list may be incomplete; some folders or git files could not be read\n", unreadable);

    const visit_capped = try formatMatches(alloc, alloc, "", "", "needle", .{
        .matches = &.{},
        .candidate_incomplete = true,
        .candidate_visit_limit_reached = true,
        .candidate_cap = 100000,
    }, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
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

test "grep_files merges overlapping and adjacent match context without duplicates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    for (1..91) |ln| {
        if (ln == 80 or ln == 81) {
            try buf.writer.print("line {d} needle\n", .{ln});
        } else {
            try buf.writer.print("line {d}\n", .{ln});
        }
    }
    const overlap_path = try writeTempFile(alloc, &tmp, "overlap.txt", buf.written());
    defer alloc.free(overlap_path);

    var overlap = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"overlap.txt\",\"context_lines\":3}");
    defer overlap.deinit(alloc);
    try std.testing.expectEqual(.success, overlap.status);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle\n" ++
            "overlap.txt\n" ++
            "  77- line 77\n" ++
            "  78- line 78\n" ++
            "  79- line 79\n" ++
            "  80: line 80 needle\n" ++
            "  81: line 81 needle\n" ++
            "  82- line 82\n" ++
            "  83- line 83\n" ++
            "  84- line 84\n",
        overlap.body,
    );

    const adj_path = try writeTempFile(alloc, &tmp, "adjacent.txt", "l1\nl2 needle\nl3\nl4\nl5 needle\nl6\n");
    defer alloc.free(adj_path);
    var adjacent = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"adjacent.txt\",\"context_lines\":1}");
    defer adjacent.deinit(alloc);
    try std.testing.expectEqual(.success, adjacent.status);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle\n" ++
            "adjacent.txt\n" ++
            "  1- l1\n" ++
            "  2: l2 needle\n" ++
            "  3- l3\n" ++
            "  4- l4\n" ++
            "  5: l5 needle\n" ++
            "  6- l6\n",
        adjacent.body,
    );
}

test "grep_files separates non-adjacent context hunks with --" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "gap.txt", "l1\nl2 needle\nl3\nl4\nl5\nl6 needle\nl7\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"gap.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle\n" ++
            "gap.txt\n" ++
            "  1- l1\n" ++
            "  2: l2 needle\n" ++
            "  3- l3\n" ++
            "  --\n" ++
            "  5- l5\n" ++
            "  6: l6 needle\n" ++
            "  7- l7\n",
        result.body,
    );
}

test "grep_files groups multiple files under per-file headers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const a_path = try writeTempFile(alloc, &tmp, "a.txt", "needle a1\nmid\nneedle a2\n");
    defer alloc.free(a_path);
    const b_path = try writeTempFile(alloc, &tmp, "b.txt", "needle b1\n");
    defer alloc.free(b_path);

    var result = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 3 matches for needle\n" ++
            "a.txt\n" ++
            "  1: needle a1\n" ++
            "  3: needle a2\n" ++
            "b.txt\n" ++
            "  1: needle b1\n",
        result.body,
    );

    const interleaved = [_]grep_search.Match{
        .{ .absolute_path = a_path, .line_number = 1, .line = "needle a1" },
        .{ .absolute_path = b_path, .line_number = 1, .line = "needle b1" },
        .{ .absolute_path = a_path, .line_number = 3, .line = "needle a2" },
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const body = try formatMatches(alloc, arena_state.allocator(), workspace, workspace, "needle", .{ .matches = &interleaved }, 10, 0, 0, 100, 2000, 0);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "[grep] 3 matches for needle\n" ++
            "a.txt\n" ++
            "  1: needle a1\n" ++
            "b.txt\n" ++
            "  1: needle b1\n" ++
            "a.txt\n" ++
            "  3: needle a2\n",
        body,
    );
}

test "grep_files streams context past 200 KiB and across chunk boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    // 2,600 lines of 100 bytes (~254 KiB) before the match near EOF.
    var big: std.Io.Writer.Allocating = .init(alloc);
    defer big.deinit();
    for (1..2601) |ln| {
        try big.writer.print("{d:0>4}" ++ text_utils.repeat("x", 95) ++ "\n", .{ln});
    }
    try big.writer.writeAll("before-match\nneedle-near-end\nafter-match\n");
    const big_path = try writeTempFile(alloc, &tmp, "big.txt", big.written());
    defer alloc.free(big_path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle-near-end\",\"path\":\"big.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle-near-end\n" ++
            "big.txt\n" ++
            "  2601- before-match\n" ++
            "  2602: needle-near-end\n" ++
            "  2603- after-match\n",
        result.body,
    );

    // A context line > 64 KiB with a multi-byte UTF-8 sequence straddling the chunk boundary.
    const filler = try alloc.alloc(u8, grep_search.chunk_bytes - 1);
    defer alloc.free(filler);
    @memset(filler, 'a');
    var long_file: std.Io.Writer.Allocating = .init(alloc);
    defer long_file.deinit();
    try long_file.writer.writeAll(filler);
    try long_file.writer.writeAll("éétail\nneedle\n");
    const long_path = try writeTempFile(alloc, &tmp, "long-ctx.txt", long_file.written());
    defer alloc.free(long_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const matches = [_]grep_search.Match{.{ .absolute_path = long_path, .line_number = 2, .line = "needle" }};
    const clipped = try formatMatches(alloc, arena_state.allocator(), workspace, workspace, "needle", .{ .matches = &matches }, 10, 0, 1, 100, 10, 0);
    defer alloc.free(clipped);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "long-ctx.txt\n" ++
            "  1- aaaaaaaaaa...\n" ++
            "  2: needle\n",
        clipped,
    );
}

test "grep_files paginates before grouping and context expansion" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "page.txt", "l1\nneedle 1\nneedle 2\nl4\nl5\nl6\nneedle 3\nl8\n");
    defer alloc.free(path);

    var first = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"page.txt\",\"head_limit\":2,\"offset\":0,\"context_lines\":1}");
    defer first.deinit(alloc);
    try std.testing.expectEqual(.success, first.status);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 1-2 of 3)\n" ++
            "page.txt\n" ++
            "  1- l1\n" ++
            "  2: needle 1\n" ++
            "  3: needle 2\n" ++
            "  4- l4\n" ++
            "... more matches available; use offset 2 to continue\n",
        first.body,
    );

    var second = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"page.txt\",\"head_limit\":2,\"offset\":1,\"context_lines\":1}");
    defer second.deinit(alloc);
    try std.testing.expectEqual(.success, second.status);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 2-3 of 3)\n" ++
            "page.txt\n" ++
            "  2- needle 1\n" ++
            "  3: needle 2\n" ++
            "  4- l4\n" ++
            "  --\n" ++
            "  6- l6\n" ++
            "  7: needle 3\n" ++
            "  8- l8\n",
        second.body,
    );
}

test "grep_files falls back cleanly on binary, unreadable, and shrunk context files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    // NUL byte appears after hunk 1 across a 64 KiB boundary; hunk 1 context is rolled back.
    var nul_buf: std.Io.Writer.Allocating = .init(alloc);
    defer nul_buf.deinit();
    try nul_buf.writer.writeAll("ctx-before\nneedle 1\nctx-after\n");
    const pad = try alloc.alloc(u8, grep_search.chunk_bytes);
    defer alloc.free(pad);
    @memset(pad, 'p');
    try nul_buf.writer.writeAll(pad);
    try nul_buf.writer.writeAll("\x00bad\nneedle 2\n");
    const nul_path = try writeTempFile(alloc, &tmp, "mid-nul.txt", nul_buf.written());
    defer alloc.free(nul_path);

    const utf8_path = try writeTempFile(alloc, &tmp, "bad-utf8.txt", "before\xff\nneedle\n");
    defer alloc.free(utf8_path);
    const shrunk_path = try writeTempFile(alloc, &tmp, "shrunk.txt", "only-line-1\n");
    defer alloc.free(shrunk_path);
    const missing_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "gone.txt" });
    defer alloc.free(missing_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nul_matches = [_]grep_search.Match{
        .{ .absolute_path = nul_path, .line_number = 2, .line = "needle 1" },
        .{ .absolute_path = nul_path, .line_number = 5, .line = "needle 2" },
    };
    const nul_body = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &nul_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(nul_body);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle\n" ++
            "mid-nul.txt\n" ++
            "  2: needle 1\n" ++
            "  5: needle 2\n" ++
            "  ... context omitted (binary)\n",
        nul_body,
    );

    const utf8_matches = [_]grep_search.Match{.{ .absolute_path = utf8_path, .line_number = 2, .line = "needle" }};
    const utf8_body = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &utf8_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(utf8_body);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "bad-utf8.txt\n" ++
            "  2: needle\n" ++
            "  ... context omitted (binary)\n",
        utf8_body,
    );

    const missing_matches = [_]grep_search.Match{.{ .absolute_path = missing_path, .line_number = 1, .line = "needle" }};
    const missing_body = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &missing_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(missing_body);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "gone.txt\n" ++
            "  1: needle\n" ++
            "  ... context omitted (unreadable)\n",
        missing_body,
    );

    const shrunk_matches = [_]grep_search.Match{
        .{ .absolute_path = shrunk_path, .line_number = 1, .line = "only-line-1" },
        .{ .absolute_path = shrunk_path, .line_number = 5, .line = "vanished" },
    };
    const shrunk_body = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &shrunk_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(shrunk_body);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle\n" ++
            "shrunk.txt\n" ++
            "  1: only-line-1\n" ++
            "  5: vanished\n",
        shrunk_body,
    );
}

test "grep_files context formatting is OOM-clean under allocation failures" {
    const setup_alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(setup_alloc, tmp);
    defer setup_alloc.free(workspace);

    const long_prefix = try setup_alloc.alloc(u8, grep_search.chunk_bytes + 32);
    defer setup_alloc.free(long_prefix);
    @memset(long_prefix, 'z');
    var text_buf: std.Io.Writer.Allocating = .init(setup_alloc);
    defer text_buf.deinit();
    try text_buf.writer.writeAll(long_prefix);
    try text_buf.writer.writeAll("\nneedle 1\nneedle 2\nafter\ngap\nbefore\nneedle 3\n");
    const text_path = try writeTempFile(setup_alloc, &tmp, "oom.txt", text_buf.written());
    defer setup_alloc.free(text_path);
    const bin_path = try writeTempFile(setup_alloc, &tmp, "oom-bin.txt", "before\nneedle\n\x00after\n");
    defer setup_alloc.free(bin_path);

    const matches = [_]grep_search.Match{
        .{ .absolute_path = text_path, .line_number = 2, .line = "needle 1" },
        .{ .absolute_path = text_path, .line_number = 3, .line = "needle 2" },
        .{ .absolute_path = text_path, .line_number = 7, .line = "needle 3" },
        .{ .absolute_path = bin_path, .line_number = 2, .line = "needle" },
    };

    const Sweep = struct {
        fn run(alloc: Allocator, root: []const u8, items: []const grep_search.Match) !void {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const body = try formatMatches(alloc, arena_state.allocator(), root, root, "needle", .{ .matches = items }, 10, 0, 1, 100, 16, 4096);
            defer alloc.free(body);
            try std.testing.expect(std.mem.find(u8, body, "  1- zzzzzzzzzzzzzzzz...\n") != null);
            try std.testing.expect(std.mem.find(u8, body, "  --\n") != null);
            try std.testing.expect(std.mem.find(u8, body, "  ... context omitted (binary)\n") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{ workspace, &matches });
}

test "grep_files budget truncation stops cleanly before dropping a file header and makes progress" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const a_path = try writeTempFile(alloc, &tmp, "a.txt", "alpha needle 1\nalpha needle 2\n");
    defer alloc.free(a_path);
    const b_path = try writeTempFile(alloc, &tmp, "b.txt", "beta needle 1\nbeta needle 2\n");
    defer alloc.free(b_path);
    const multi = [_]grep_search.Match{
        .{ .absolute_path = a_path, .line_number = 1, .line = "alpha needle 1" },
        .{ .absolute_path = a_path, .line_number = 2, .line = "alpha needle 2" },
        .{ .absolute_path = b_path, .line_number = 1, .line = "beta needle 1" },
        .{ .absolute_path = b_path, .line_number = 2, .line = "beta needle 2" },
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a_group = "a.txt\n  1: alpha needle 1\n  2: alpha needle 2\n";
    const multi_header_reserve = try maxMatchesHeaderLen(arena, "needle", multi.len);
    const multi_cap = multi_header_reserve + matches_footer_reserve_bytes + a_group.len + 2;

    const page1 = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &multi }, 10, 0, 0, 100, 2000, multi_cap);
    defer alloc.free(page1);
    try std.testing.expect(page1.len <= multi_cap);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 1-2 of 4)\n" ++
            a_group ++
            "... more matches available; use offset 2 to continue\n",
        page1,
    );

    const page2 = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &multi }, 10, 2, 0, 100, 2000, multi_cap);
    defer alloc.free(page2);
    try std.testing.expect(page2.len <= multi_cap);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle (showing 3-4 of 4)\n" ++
            "b.txt\n  1: beta needle 1\n  2: beta needle 2\n",
        page2,
    );

    // Single-file context truncation rolls back any partial second hunk (separator + before-context)
    // and repeats the file header on the resumed page.
    const single_path = try writeTempFile(alloc, &tmp, "single.txt", "l1\nneedle 1\nl3\nl4\nl5\nneedle 2\nl7\n");
    defer alloc.free(single_path);
    const single_matches = [_]grep_search.Match{
        .{ .absolute_path = single_path, .line_number = 2, .line = "needle 1" },
        .{ .absolute_path = single_path, .line_number = 6, .line = "needle 2" },
    };
    const hunk1 = "single.txt\n  1- l1\n  2: needle 1\n  3- l3\n";
    const single_header_reserve = try maxMatchesHeaderLen(arena, "needle", single_matches.len);
    // Allow room for `  --\n  5- l5\n` (13 bytes) without fitting `  6: needle 2\n`.
    const single_cap = single_header_reserve + matches_footer_reserve_bytes + hunk1.len + 15;

    const ctx1 = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &single_matches }, 10, 0, 1, 100, 2000, single_cap);
    defer alloc.free(ctx1);
    try std.testing.expect(ctx1.len <= single_cap);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle (showing 1-1 of 2)\n" ++
            hunk1 ++
            "... more matches available; use offset 1 to continue\n",
        ctx1,
    );

    const ctx2 = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &single_matches }, 10, 1, 1, 100, 2000, single_cap);
    defer alloc.free(ctx2);
    try std.testing.expect(ctx2.len <= single_cap);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle (showing 2-2 of 2)\n" ++
            "single.txt\n  5- l5\n  6: needle 2\n  7- l7\n",
        ctx2,
    );

    // Even when the first match alone exceeds max_output_bytes, emit one match so offset advances.
    const tiny = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &single_matches }, 10, 0, 1, 100, 2000, 32);
    defer alloc.free(tiny);
    try std.testing.expectEqual(@as(usize, 1), countEmittedMatchLines(tiny));
    try std.testing.expect(std.mem.startsWith(u8, tiny, "[grep] 1 matches for needle (showing 1-1 of 2)\nsingle.txt\n"));
    try std.testing.expect(std.mem.endsWith(u8, tiny, "... more matches available; use offset 1 to continue\n"));

    // Verify `DispatchContext.max_tool_result_bytes` flows through `callWithOps`.
    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    var dispatched = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_tool_result_bytes = single_cap,
    }, registry, .{
        .id = "call_budget",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"single.txt\",\"context_lines\":1}",
    });
    defer dispatched.deinit(alloc);
    try std.testing.expectEqual(.success, dispatched.status);
    try std.testing.expectEqualStrings(ctx1, dispatched.body);
}

test "grep_files context_lines strips CRLF line endings cleanly" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "crlf.txt", "before\r\nneedle\r\nafter\r\n");
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"path\":\"crlf.txt\",\"context_lines\":1}");
    defer result.deinit(alloc);
    try std.testing.expectEqual(.success, result.status);
    try expectNoRawEscapeBytes(result.body);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "crlf.txt\n" ++
            "  1- before\n" ++
            "  2: needle\n" ++
            "  3- after\n",
        result.body,
    );

    // Also verify a CRLF pair split directly across a chunk buffer boundary.
    var chunked: ChunkedSliceReader(8) = undefined;
    chunked.init("1234567\r\nneedle\r\nabcdefg\r\n");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const matches = [_]grep_search.Match{.{ .absolute_path = "crlf.txt", .line_number = 2, .line = "needle\r" }};
    const stream = try streamGroupContextFromReader(arena_state.allocator(), &out, &chunked.reader, &matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.ok, stream.status);
    try expectNoRawEscapeBytes(out.written());
    try std.testing.expectEqualStrings("  1- 1234567\n  2: needle\n  3- abcdefg\n", out.written());
}

test "grep_files context_lines handles exact 64 KiB context line at EOF without newline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const exact_line = try alloc.alloc(u8, grep_search.chunk_bytes);
    defer alloc.free(exact_line);
    @memset(exact_line, 'a');
    var file_buf: std.Io.Writer.Allocating = .init(alloc);
    defer file_buf.deinit();
    try file_buf.writer.writeAll("needle\n");
    try file_buf.writer.writeAll(exact_line);
    const path = try writeTempFile(alloc, &tmp, "exact-eof.txt", file_buf.written());
    defer alloc.free(path);

    const matches = [_]grep_search.Match{.{ .absolute_path = path, .line_number = 1, .line = "needle" }};
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const clipped = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &matches }, 10, 0, 1, 100, 16, 0);
    defer alloc.free(clipped);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "exact-eof.txt\n" ++
            "  1: needle\n" ++
            "  2- aaaaaaaaaaaaaaaa...\n",
        clipped,
    );

    const full = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &matches }, 10, 0, 1, 100, grep_search.chunk_bytes, 0);
    defer alloc.free(full);
    const prefix = "[grep] 1 matches for needle\nexact-eof.txt\n  1: needle\n  2- ";
    try std.testing.expect(std.mem.startsWith(u8, full, prefix));
    try std.testing.expectEqual(prefix.len + grep_search.chunk_bytes + 1, full.len);
    try std.testing.expectEqualStrings(exact_line, full[prefix.len .. prefix.len + grep_search.chunk_bytes]);
    try std.testing.expectEqual(@as(u8, '\n'), full[full.len - 1]);
}

test "grep_files context_lines handles max_read_file_line_len of zero" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try writeTempFile(alloc, &tmp, "zero.txt", "before\n\nneedle\néé\n");
    defer alloc.free(path);

    const matches = [_]grep_search.Match{.{ .absolute_path = path, .line_number = 3, .line = "needle" }};
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const body = try formatMatches(alloc, arena_state.allocator(), workspace, workspace, "needle", .{ .matches = &matches }, 10, 0, 2, 100, 0, 0);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++
            "zero.txt\n" ++
            "  1- ...\n" ++
            "  2- \n" ++
            "  3: ...\n" ++
            "  4- ...\n",
        body,
    );

    // Multi-byte UTF-8 line exceeding the reader buffer with zero line limit.
    var chunked: ChunkedSliceReader(8) = undefined;
    chunked.init("éééééééé\nneedle\n");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const stream_matches = [_]grep_search.Match{.{ .absolute_path = "zero.txt", .line_number = 2, .line = "needle" }};
    const stream = try streamGroupContextFromReader(arena_state.allocator(), &out, &chunked.reader, &stream_matches, 1, 0, null, true);
    try std.testing.expectEqual(ContextStatus.ok, stream.status);
    try std.testing.expectEqualStrings("  1- ...\n  2: ...\n", out.written());
}

test "grep_files empty pattern preserves before-context on trailing synthetic empty line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const trail_path = try writeTempFile(alloc, &tmp, "trail.txt", "before\nafter\n");
    defer alloc.free(trail_path);

    var tail_only = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"\",\"path\":\"trail.txt\",\"offset\":2,\"context_lines\":1}");
    defer tail_only.deinit(alloc);
    try std.testing.expectEqual(.success, tail_only.status);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for  (showing 3-3 of 3)\n" ++
            "trail.txt\n" ++
            "  2- after\n" ++
            "  3: \n",
        tail_only.body,
    );

    var all = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"\",\"path\":\"trail.txt\",\"context_lines\":1}");
    defer all.deinit(alloc);
    try std.testing.expectEqual(.success, all.status);
    try std.testing.expectEqualStrings(
        "[grep] 3 matches for \n" ++
            "trail.txt\n" ++
            "  1: before\n" ++
            "  2: after\n" ++
            "  3: \n",
        all.body,
    );
}

test "grep_files omits context when a symlink escapes workspace and search_root while allowing explicit external roots" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var ws_tmp = std.testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    const workspace = try workspaceRoot(alloc, ws_tmp);
    defer alloc.free(workspace);

    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    const outside = try workspaceRoot(alloc, outside_tmp);
    defer alloc.free(outside);

    const secret_path = try writeTempFile(alloc, &outside_tmp, "secret.txt", "secret-before\nsecret-needle\nsecret-after\n");
    defer alloc.free(secret_path);
    try ws_tmp.dir.symLink(std.testing.io, secret_path, "link.txt", .{ .is_directory = false });
    const link_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "link.txt" });
    defer alloc.free(link_path);

    const inside_path = try writeTempFile(alloc, &ws_tmp, "inside.txt", "inside-before\ninside-needle\ninside-after\n");
    defer alloc.free(inside_path);
    try ws_tmp.dir.createDirPath(std.testing.io, "sub");
    try ws_tmp.dir.symLink(std.testing.io, inside_path, "sub/up.txt", .{ .is_directory = false });
    const sub_root = try std.Io.Dir.path.join(alloc, &.{ workspace, "sub" });
    defer alloc.free(sub_root);
    const up_link_path = try std.Io.Dir.path.join(alloc, &.{ sub_root, "up.txt" });
    defer alloc.free(up_link_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Symlink swapped to point outside `workspace` must omit context.
    const link_matches = [_]grep_search.Match{.{ .absolute_path = link_path, .line_number = 2, .line = "match" }};
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const stream = try streamGroupContext(arena, &out, workspace, workspace, &link_matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.outside_workspace, stream.status);
    try std.testing.expectEqualStrings("", out.written());

    const body = try formatMatches(alloc, arena, workspace, workspace, "match", .{ .matches = &link_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for match\n" ++
            "link.txt\n" ++
            "  2: match\n" ++
            "  ... context omitted (outside workspace)\n",
        body,
    );

    // Empty roots fail closed, and a symlink pointing outside `search_root` without `workspace_root` is omitted.
    const up_matches = [_]grep_search.Match{.{ .absolute_path = up_link_path, .line_number = 2, .line = "match" }};
    const empty_roots_stream = try streamGroupContext(arena, &out, "", "", &up_matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.outside_workspace, empty_roots_stream.status);
    const no_ws_stream = try streamGroupContext(arena, &out, "", sub_root, &up_matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.outside_workspace, no_ws_stream.status);

    // When `workspace_root` is supplied, a subdirectory symlink staying inside `workspace` returns context (matching pass 1).
    const up_stream = try streamGroupContext(arena, &out, workspace, sub_root, &up_matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.ok, up_stream.status);
    try std.testing.expectEqualStrings("  1- inside-before\n  2: match\n  3- inside-after\n", out.written());

    // Explicit external `path` sets `search_root` to the resolved external root, so its context still works.
    var ext_args: std.Io.Writer.Allocating = .init(alloc);
    defer ext_args.deinit();
    try ext_args.writer.writeAll("{\"pattern\":\"secret-needle\",\"path\":");
    try text_utils.writeJsonCompact(outside, &ext_args.writer);
    try ext_args.writer.writeAll(",\"context_lines\":1}");
    var ext_result = try dispatchGrepFilesRaw(alloc, workspace, ext_args.written());
    defer ext_result.deinit(alloc);
    try std.testing.expectEqual(.success, ext_result.status);
    try std.testing.expect(std.mem.find(u8, ext_result.body, "  1- secret-before\n") != null);
    try std.testing.expect(std.mem.find(u8, ext_result.body, "  2: secret-needle\n") != null);
    try std.testing.expect(std.mem.find(u8, ext_result.body, "  3- secret-after\n") != null);
}

test "grep_files context allows workspace-contained subdir and external symlinks while omitting escapes" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var ws_tmp = std.testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    const workspace = try workspaceRoot(alloc, ws_tmp);
    defer alloc.free(workspace);

    var ext_tmp = std.testing.tmpDir(.{});
    defer ext_tmp.cleanup();
    const ext = try workspaceRoot(alloc, ext_tmp);
    defer alloc.free(ext);

    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();

    const inside_path = try writeTempFile(alloc, &ws_tmp, "inside.txt", "inside-before\ninside-needle\ninside-after\n");
    defer alloc.free(inside_path);
    try ws_tmp.dir.createDirPath(std.testing.io, "sub");
    try ws_tmp.dir.symLink(std.testing.io, "../inside.txt", "sub/up.txt", .{ .is_directory = false });

    const secret_path = try writeTempFile(alloc, &outside_tmp, "secret.txt", "secret-before\nsecret-needle\nsecret-after\n");
    defer alloc.free(secret_path);
    try ext_tmp.dir.symLink(std.testing.io, inside_path, "link.txt", .{ .is_directory = false });
    try ext_tmp.dir.symLink(std.testing.io, secret_path, "escape.txt", .{ .is_directory = false });
    const escape_path = try std.Io.Dir.path.join(alloc, &.{ ext, "escape.txt" });
    defer alloc.free(escape_path);

    var sub_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"inside-needle\",\"path\":\"sub\",\"context_lines\":1}");
    defer sub_result.deinit(alloc);
    try std.testing.expectEqual(.success, sub_result.status);
    try std.testing.expect(std.mem.find(u8, sub_result.body, "  1- inside-before\n  2: inside-needle\n  3- inside-after\n") != null);
    try std.testing.expect(std.mem.find(u8, sub_result.body, "context omitted") == null);

    var ext_args: std.Io.Writer.Allocating = .init(alloc);
    defer ext_args.deinit();
    try ext_args.writer.writeAll("{\"pattern\":\"inside-needle\",\"path\":");
    try text_utils.writeJsonCompact(ext, &ext_args.writer);
    try ext_args.writer.writeAll(",\"context_lines\":1}");
    var ext_result = try dispatchGrepFilesRaw(alloc, workspace, ext_args.written());
    defer ext_result.deinit(alloc);
    try std.testing.expectEqual(.success, ext_result.status);
    try std.testing.expect(std.mem.find(u8, ext_result.body, "  1- inside-before\n  2: inside-needle\n  3- inside-after\n") != null);
    try std.testing.expect(std.mem.find(u8, ext_result.body, "context omitted") == null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const escape_matches = [_]grep_search.Match{.{ .absolute_path = escape_path, .line_number = 2, .line = "match" }};
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const escape_stream = try streamGroupContext(arena, &out, workspace, ext, &escape_matches, 1, 2000, null, true);
    try std.testing.expectEqual(ContextStatus.outside_workspace, escape_stream.status);
    try std.testing.expectEqualStrings("", out.written());

    const escape_body = try formatMatches(alloc, arena, workspace, ext, "match", .{ .matches = &escape_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(escape_body);
    try std.testing.expect(std.mem.find(u8, escape_body, "  ... context omitted (outside workspace)\n") != null);
    try std.testing.expect(std.mem.find(u8, escape_body, "secret-before") == null);
    try std.testing.expect(std.mem.find(u8, escape_body, "secret-after") == null);

    // Single-file explicit external root also keeps its context.
    var file_args: std.Io.Writer.Allocating = .init(alloc);
    defer file_args.deinit();
    try file_args.writer.writeAll("{\"pattern\":\"secret-needle\",\"path\":");
    try text_utils.writeJsonCompact(secret_path, &file_args.writer);
    try file_args.writer.writeAll(",\"context_lines\":1}");
    var file_result = try dispatchGrepFilesRaw(alloc, workspace, file_args.written());
    defer file_result.deinit(alloc);
    try std.testing.expectEqual(.success, file_result.status);
    try std.testing.expect(std.mem.find(u8, file_result.body, "  1- secret-before\n  2: secret-needle\n  3- secret-after\n") != null);
    try std.testing.expect(std.mem.find(u8, file_result.body, "context omitted") == null);
}

test "grep_files context remains available for hardlinks across sibling opens" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "ws/sub");
    const orig_path = try writeTempFile(alloc, &tmp, "outside/orig.txt", "hl-before\nhl-needle\nhl-after\n");
    defer alloc.free(orig_path);
    const inside_path = try writeTempFile(alloc, &tmp, "ws/inside.txt", "in-before\nin-needle\nin-after\n");
    defer alloc.free(inside_path);

    try std.Io.Dir.hardLink(tmp.dir, "outside/orig.txt", tmp.dir, "ws/hard.txt", io_mod.getIo(), .{});
    try std.Io.Dir.hardLink(tmp.dir, "ws/inside.txt", tmp.dir, "ws/sub/hard_up.txt", io_mod.getIo(), .{});

    var sibling = try tmp.dir.openFile(io_mod.getIo(), "outside/orig.txt", .{});
    defer sibling.close(io_mod.getIo());
    var warm = try tmp.dir.openFile(io_mod.getIo(), "outside/orig.txt", .{});
    warm.close(io_mod.getIo());

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws");
    defer alloc.free(workspace);

    var root_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"hl-needle\",\"path\":\".\",\"context_lines\":1}");
    defer root_result.deinit(alloc);
    try std.testing.expectEqual(.success, root_result.status);
    try std.testing.expect(std.mem.find(u8, root_result.body, "  1- hl-before\n  2: hl-needle\n  3- hl-after\n") != null);
    try std.testing.expect(std.mem.find(u8, root_result.body, "context omitted") == null);

    var sub_result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"in-needle\",\"path\":\"sub\",\"context_lines\":1}");
    defer sub_result.deinit(alloc);
    try std.testing.expectEqual(.success, sub_result.status);
    try std.testing.expect(std.mem.find(u8, sub_result.body, "  1- in-before\n  2: in-needle\n  3- in-after\n") != null);
    try std.testing.expect(std.mem.find(u8, sub_result.body, "context omitted") == null);
}

test "grep_files notes budget-dropped trailing context without false positives at EOF" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Final-match after-context overflow (no continuation footer).
    const final_path = try writeTempFile(alloc, &tmp, "final.txt", "l1\nneedle\nl3-after\n");
    defer alloc.free(final_path);
    const final_matches = [_]grep_search.Match{.{ .absolute_path = final_path, .line_number = 2, .line = "needle" }};
    const final_kept = "final.txt\n  1- l1\n  2: needle\n";
    const final_header = try maxMatchesHeaderLen(arena, "needle", final_matches.len);
    const final_cap = final_header + matches_footer_reserve_bytes + final_kept.len + 2;
    const final_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &final_matches }, 10, 0, 1, 100, 2000, final_cap);
    defer alloc.free(final_out);
    try std.testing.expect(final_out.len <= final_cap);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle\n" ++ final_kept ++ trailing_context_omitted_note,
        final_out,
    );

    // Intermediate-page after-context overflow places the note before the offset footer.
    const mid_path = try writeTempFile(alloc, &tmp, "mid.txt", "l1\nneedle 1\nl3-after\nl4\nl5\nneedle 2\nl7\n");
    defer alloc.free(mid_path);
    const mid_matches = [_]grep_search.Match{
        .{ .absolute_path = mid_path, .line_number = 2, .line = "needle 1" },
        .{ .absolute_path = mid_path, .line_number = 6, .line = "needle 2" },
    };
    const mid_kept = "mid.txt\n  1- l1\n  2: needle 1\n";
    const mid_header = try maxMatchesHeaderLen(arena, "needle", mid_matches.len);
    const mid_cap = mid_header + matches_footer_reserve_bytes + mid_kept.len + 2;
    const mid_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &mid_matches }, 10, 0, 1, 100, 2000, mid_cap);
    defer alloc.free(mid_out);
    try std.testing.expect(mid_out.len <= mid_cap);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle (showing 1-1 of 2)\n" ++
            mid_kept ++
            trailing_context_omitted_note ++
            "... more matches available; use offset 1 to continue\n",
        mid_out,
    );

    // Overflowing the next match's before-context after emitting match 1's full after-context emits no note.
    const mid_hunk1 = "mid.txt\n  1- l1\n  2: needle 1\n  3- l3-after\n";
    const before_ctx_cap = mid_header + matches_footer_reserve_bytes + mid_hunk1.len + 2;
    const before_ctx_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &mid_matches }, 10, 0, 1, 100, 2000, before_ctx_cap);
    defer alloc.free(before_ctx_out);
    try std.testing.expect(std.mem.find(u8, before_ctx_out, trailing_context_omitted_note) == null);

    // `require_one` at EOF emits no note for a trailing newline or bare EOF,
    // while a real following blank line does emit the note.
    const eof_nl_path = try writeTempFile(alloc, &tmp, "eof-nl.txt", "needle\n");
    defer alloc.free(eof_nl_path);
    const eof_nl_matches = [_]grep_search.Match{.{ .absolute_path = eof_nl_path, .line_number = 1, .line = "needle" }};
    const eof_nl_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &eof_nl_matches }, 10, 0, 1, 100, 2000, 32);
    defer alloc.free(eof_nl_out);
    try std.testing.expect(std.mem.find(u8, eof_nl_out, trailing_context_omitted_note) == null);

    const eof_bare_path = try writeTempFile(alloc, &tmp, "eof-bare.txt", "needle");
    defer alloc.free(eof_bare_path);
    const eof_bare_matches = [_]grep_search.Match{.{ .absolute_path = eof_bare_path, .line_number = 1, .line = "needle" }};
    const eof_bare_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &eof_bare_matches }, 10, 0, 1, 100, 2000, 32);
    defer alloc.free(eof_bare_out);
    try std.testing.expect(std.mem.find(u8, eof_bare_out, trailing_context_omitted_note) == null);

    const eof_blank_path = try writeTempFile(alloc, &tmp, "eof-blank.txt", "needle\n\n");
    defer alloc.free(eof_blank_path);
    const eof_blank_matches = [_]grep_search.Match{.{ .absolute_path = eof_blank_path, .line_number = 1, .line = "needle" }};
    const eof_blank_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &eof_blank_matches }, 10, 0, 1, 100, 2000, 32);
    defer alloc.free(eof_blank_out);
    try std.testing.expect(std.mem.find(u8, eof_blank_out, trailing_context_omitted_note) != null);

    // Check chunk-size parity for the `require_one` EOF probe, including an exact 8-byte boundary.
    const boundary_matches = [_]grep_search.Match{.{ .absolute_path = "eof.txt", .line_number = 1, .line = "1234567" }};
    try checkGrepContextStreamInvariants(alloc, "1234567\n", &boundary_matches, 1, 2000, 1, true);
    try checkGrepContextStreamInvariants(alloc, "1234567\n\n", &boundary_matches, 1, 2000, 1, true);

    // Binary fallback under budget emits only `(binary)`, not the trailing-context note.
    const bin_path = try writeTempFile(alloc, &tmp, "bin-eof.txt", "\x00before\nneedle\nafter\n");
    defer alloc.free(bin_path);
    const bin_matches = [_]grep_search.Match{.{ .absolute_path = bin_path, .line_number = 2, .line = "needle" }};
    const bin_out = try formatMatches(alloc, arena, workspace, workspace, "needle", .{ .matches = &bin_matches }, 10, 0, 1, 100, 2000, 32);
    defer alloc.free(bin_out);
    try std.testing.expect(std.mem.find(u8, bin_out, "  ... context omitted (binary)\n") != null);
    try std.testing.expect(std.mem.find(u8, bin_out, trailing_context_omitted_note) == null);
}

test "grep_files skips opening oversized second file and traces omissions without content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    const outside_secret = try writeTempFile(alloc, &outside_tmp, "secret-canary.txt", "top-secret-line\n");
    defer alloc.free(outside_secret);

    var trace_tmp = std.testing.tmpDir(.{});
    defer trace_tmp.cleanup();
    const trace_dir = try workspaceRoot(alloc, trace_tmp);
    defer alloc.free(trace_dir);

    const a_path = try writeTempFile(alloc, &tmp, "a.txt", "a-before-canary\nneedle-canary-pat\na-after-canary\n");
    defer alloc.free(a_path);
    const missing_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "missing-canary-file.txt" });
    defer alloc.free(missing_path);
    const b_path = try writeTempFile(alloc, &tmp, "b.txt", "needle-canary-pat\r\n");
    defer alloc.free(b_path);
    const bin_path = try writeTempFile(alloc, &tmp, "bin-canary.txt", "\x00before\nneedle-canary-pat\nafter\n");
    defer alloc.free(bin_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const skip_matches = [_]grep_search.Match{
        .{ .absolute_path = a_path, .line_number = 2, .line = "needle-canary-pat" },
        .{ .absolute_path = missing_path, .line_number = 1, .line = "needle-canary-pat-very-long-second-line" },
    };
    const a_group = "a.txt\n  1- a-before-canary\n  2: needle-canary-pat\n  3- a-after-canary\n";
    const missing_header = "missing-canary-file.txt\n";
    const header_reserve = try maxMatchesHeaderLen(arena, "needle-canary-pat", skip_matches.len);
    const skip_cap = header_reserve + matches_footer_reserve_bytes + a_group.len + missing_header.len + 4;

    const skip_trace_path = try std.Io.Dir.path.join(alloc, &.{ trace_dir, "skip.log" });
    defer alloc.free(skip_trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, skip_trace_path, "tool");
    const skipped_out = try formatMatches(alloc, arena, workspace, workspace, "needle-canary-pat", .{ .matches = &skip_matches }, 10, 0, 1, 100, 2000, skip_cap);
    defer alloc.free(skipped_out);
    debug_trace.shutdown();

    try std.testing.expect(skipped_out.len <= skip_cap);
    try std.testing.expectEqualStrings(
        "[grep] 1 matches for needle-canary-pat (showing 1-1 of 2)\n" ++
            a_group ++
            "... more matches available; use offset 1 to continue\n",
        skipped_out,
    );
    if (comptime build_options.trace_log) {
        var skip_trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), skip_trace_path, .{});
        defer skip_trace_file.close(io_mod.getIo());
        const skip_trace = try io_mod.readFileToEnd(alloc, &skip_trace_file, 64 * 1024);
        defer alloc.free(skip_trace);
        try std.testing.expect(std.mem.find(u8, skip_trace, "grep_files context omitted") == null);
        try std.testing.expect(std.mem.find(u8, skip_trace, "grep_files budget reached emitted=1 trailing_context_omitted=false") != null);
        try std.testing.expect(std.mem.find(u8, skip_trace, "missing-canary-file") == null);
        try std.testing.expect(std.mem.find(u8, skip_trace, "needle-canary-pat") == null);
        try std.testing.expect(std.mem.find(u8, skip_trace, "a-before-canary") == null);
    }

    // Control: exact formatted width (after stripping trailing `\r`) still fits and emits `b.txt`.
    const fit_matches = [_]grep_search.Match{
        .{ .absolute_path = a_path, .line_number = 2, .line = "needle-canary-pat" },
        .{ .absolute_path = b_path, .line_number = 1, .line = "needle-canary-pat\r" },
    };
    const b_group = "b.txt\n  1: needle-canary-pat\n";
    const fit_cap = header_reserve + matches_footer_reserve_bytes + a_group.len + b_group.len;
    const fit_out = try formatMatches(alloc, arena, workspace, workspace, "needle-canary-pat", .{ .matches = &fit_matches }, 10, 0, 1, 100, 2000, fit_cap);
    defer alloc.free(fit_out);
    try std.testing.expect(fit_out.len <= fit_cap);
    try std.testing.expectEqualStrings(
        "[grep] 2 matches for needle-canary-pat\n" ++ a_group ++ b_group,
        fit_out,
    );

    // Control: when files are opened and omitted, each reason is traced without paths, patterns, or line text.
    const omit_matches = [_]grep_search.Match{
        .{ .absolute_path = missing_path, .line_number = 1, .line = "needle-canary-pat" },
        .{ .absolute_path = bin_path, .line_number = 2, .line = "needle-canary-pat" },
        .{ .absolute_path = outside_secret, .line_number = 1, .line = "top-secret-line" },
    };
    const omit_trace_path = try std.Io.Dir.path.join(alloc, &.{ trace_dir, "omit.log" });
    defer alloc.free(omit_trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, omit_trace_path, "tool");
    const omit_out = try formatMatches(alloc, arena, workspace, workspace, "needle-canary-pat", .{ .matches = &omit_matches }, 10, 0, 1, 100, 2000, 0);
    defer alloc.free(omit_out);
    debug_trace.shutdown();

    if (comptime build_options.trace_log) {
        var omit_trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), omit_trace_path, .{});
        defer omit_trace_file.close(io_mod.getIo());
        const omit_trace = try io_mod.readFileToEnd(alloc, &omit_trace_file, 64 * 1024);
        defer alloc.free(omit_trace);
        try std.testing.expect(std.mem.find(u8, omit_trace, "grep_files context omitted reason=unreadable") != null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "grep_files context omitted reason=binary") != null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "grep_files context omitted reason=outside_workspace") != null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "missing-canary-file") == null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "bin-canary") == null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "secret-canary") == null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "needle-canary-pat") == null);
        try std.testing.expect(std.mem.find(u8, omit_trace, "top-secret-line") == null);
    }
}

fn ChunkedSliceReader(comptime buf_len: usize) type {
    return struct {
        const Self = @This();
        const vtable: std.Io.Reader.VTable = .{ .stream = streamImpl };

        remaining: []const u8,
        buf: [buf_len]u8 = undefined,
        reader: std.Io.Reader = undefined,

        fn init(self: *Self, bytes: []const u8) void {
            self.remaining = bytes;
            self.reader = .{ .vtable = &vtable, .buffer = &self.buf, .seek = 0, .end = 0 };
        }

        fn streamImpl(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @fieldParentPtr("reader", reader);
            if (self.remaining.len == 0) return error.EndOfStream;
            const take = limit.minInt(self.remaining.len);
            writer.writeAll(self.remaining[0..take]) catch return error.WriteFailed;
            self.remaining = self.remaining[take..];
            return take;
        }
    };
}

const grep_context_stream_buffer_bytes: usize = 512;

fn checkGrepContextStreamInvariants(
    alloc: Allocator,
    data: []const u8,
    group: []const grep_search.Match,
    context_lines: usize,
    max_line_len: usize,
    max_bytes: ?usize,
    require_one: bool,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ref_reader = std.Io.Reader.fixed(data);
    var ref_out: std.Io.Writer.Allocating = .init(alloc);
    defer ref_out.deinit();
    const ref = try streamGroupContextFromReader(arena, &ref_out, &ref_reader, group, context_lines, max_line_len, max_bytes, require_one);

    inline for (.{ 8, 16 }) |buf_len| {
        var chunked: ChunkedSliceReader(buf_len) = undefined;
        chunked.init(data);
        var chunk_out: std.Io.Writer.Allocating = .init(alloc);
        defer chunk_out.deinit();
        const got = try streamGroupContextFromReader(arena, &chunk_out, &chunked.reader, group, context_lines, max_line_len, max_bytes, require_one);
        try std.testing.expectEqual(ref.status, got.status);
        if (ref.status == .ok) {
            try std.testing.expectEqual(ref.emitted, got.emitted);
            try std.testing.expectEqual(ref.budget_reached, got.budget_reached);
            try std.testing.expectEqual(ref.trailing_context_omitted, got.trailing_context_omitted);
            try std.testing.expectEqualStrings(ref_out.written(), chunk_out.written());
        }
    }

    if (ref.status != .ok) return;
    const written = ref_out.written();
    try std.testing.expect(ref.emitted <= group.len);
    if (!ref.budget_reached) try std.testing.expectEqual(group.len, ref.emitted);
    if (ref.trailing_context_omitted) {
        try std.testing.expect(ref.budget_reached);
        try std.testing.expect(ref.emitted > 0);
        try std.testing.expect(context_lines > 0);
    }
    if (require_one and group.len > 0) try std.testing.expect(ref.emitted >= 1);
    if (max_bytes) |cap| {
        if (!require_one or ref.emitted != 1) try std.testing.expect(written.len <= cap);
    }
    if (ref.emitted == 0) try std.testing.expectEqual(@as(usize, 0), written.len);
    if (written.len > 0) try std.testing.expectEqual(@as(u8, '\n'), written[written.len - 1]);
    try std.testing.expect(!std.mem.endsWith(u8, written, "  --\n"));
    try std.testing.expect(text_utils.isTerminalSafeText(written));
    try std.testing.expectEqual(ref.emitted, countEmittedMatchLines(written));
}

fn fuzzGrepContextStream(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var raw_buf: [grep_context_stream_buffer_bytes]u8 = undefined;
    const data = raw_buf[0..smith.slice(&raw_buf)];
    const context_lines: usize = smith.valueRangeAtMost(u8, 0, context_lines_cap);
    const max_line_len: usize = smith.valueRangeAtMost(u8, 0, 64);
    const match_count: usize = smith.valueRangeAtMost(u8, 0, 6);
    const budget_raw: usize = smith.valueRangeAtMost(u16, 0, 256);
    const require_one: bool = smith.value(bool);

    var group_buf: [6]grep_search.Match = undefined;
    var line_no: usize = 0;
    for (0..match_count) |i| {
        line_no += smith.valueRangeAtMost(u8, 1, 5);
        group_buf[i] = .{ .absolute_path = "fuzz.txt", .line_number = line_no, .line = "m" };
    }
    const group = group_buf[0..match_count];

    try checkGrepContextStreamInvariants(alloc, data, group, context_lines, max_line_len, null, require_one);
    if (budget_raw > 0) {
        try checkGrepContextStreamInvariants(alloc, data, group, context_lines, max_line_len, budget_raw, require_one);
    }
}

test "grep context streaming matches whole-buffer output and stays bounded and terminal-safe across chunk sizes for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        fuzz_seed.sequence(.{ "", @as(u64, 1), @as(u64, 16), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 1) }),
        fuzz_seed.sequence(.{ "before\nafter\n", @as(u64, 1), @as(u64, 16), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 3) }),
        fuzz_seed.sequence(.{ "1234567\r\nm\r\nabcdefg\r\n", @as(u64, 1), @as(u64, 16), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 2) }),
        fuzz_seed.sequence(.{ "aaaaaaaéééé\nm\n12345678", @as(u64, 1), @as(u64, 9), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 2) }),
        fuzz_seed.sequence(.{ "aaaaaaa\xf0\x9f\x98\x80tail\nm\n", @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 8), @as(u64, 1), @as(u64, 2) }),
        fuzz_seed.sequence(.{ "l1\nm\nl3\nl4\nl5\nm\nl7\n", @as(u64, 1), @as(u64, 16), @as(u64, 2), @as(u64, 24), @as(u64, 1), @as(u64, 2), @as(u64, 4) }),
        fuzz_seed.sequence(.{ "l1\nm\nl3\nl4\nl5\nm\nl7\n", @as(u64, 1), @as(u64, 16), @as(u64, 2), @as(u64, 4), @as(u64, 0), @as(u64, 2), @as(u64, 4) }),
        fuzz_seed.sequence(.{ "ok\x1b[31mred\nm\n\x00bin\n", @as(u64, 2), @as(u64, 32), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 2) }),
        fuzz_seed.sequence(.{ "aaaaaaa\xc3\nm\n", @as(u64, 1), @as(u64, 16), @as(u64, 1), @as(u64, 0), @as(u64, 1), @as(u64, 2) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzGrepContextStream, &seeds);
    try std.testing.fuzz({}, fuzzGrepContextStream, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").grep_context_stream.*),
    });
}

test "every saved input of the grep_context_stream fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").grep_context_stream, grep_context_stream_buffer_bytes);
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
    const files_empty: grep_search.FilesResult = .{ .files = &.{}, .candidate_count = 1 };
    const single = [_]grep_search.Match{.{
        .absolute_path = "/tmp/a.txt",
        .line_number = 1,
        .line = "foo|bar",
    }};
    const single_file = [_][]const u8{"/tmp/a.txt"};
    const one: grep_search.Result = .{ .matches = &single, .candidate_count = 1 };
    const files_one: grep_search.FilesResult = .{ .files = &single_file, .candidate_count = 1 };

    const matches_miss = try formatMatches(alloc, arena, "", "", "foo|bar", empty, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(matches_miss);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n" ++ regex_hint_line, matches_miss);

    const files_miss = try formatFilesWithMatches(alloc, arena, "", "foo|bar", files_empty, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_miss);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n" ++ regex_hint_line, files_miss);

    const count_miss = try formatCount(alloc, "foo|bar", .{ .candidate_count = 1 });
    defer alloc.free(count_miss);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n" ++ regex_hint_line, count_miss);

    const literal_miss = try formatMatches(alloc, arena, "", "", "PORT || 3000", empty, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(literal_miss);
    try std.testing.expectEqualStrings("[grep] no matches for PORT || 3000\n", literal_miss);

    const matches_hit = try formatMatches(alloc, arena, "", "", "foo|bar", one, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(matches_hit);
    try std.testing.expect(std.mem.find(u8, matches_hit, regex_hint_line) == null);

    const matches_past_offset = try formatMatches(alloc, arena, "", "", "foo|bar", one, output_cap, 1, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(matches_past_offset);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar at offset 1 (1 total matches)\n", matches_past_offset);

    const files_hit = try formatFilesWithMatches(alloc, arena, "", "foo|bar", files_one, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_hit);
    try std.testing.expect(std.mem.find(u8, files_hit, regex_hint_line) == null);

    const files_past_offset = try formatFilesWithMatches(alloc, arena, "", "foo|bar", files_one, output_cap, 1, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_past_offset);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar at offset 1 (1 total files)\n", files_past_offset);

    const count_hit = try formatCount(alloc, "foo|bar", .{ .matching_lines = 1, .matching_files = 1, .candidate_count = 1 });
    defer alloc.free(count_hit);
    try std.testing.expectEqualStrings("[grep] count 1 matching lines in 1 files for foo|bar\n", count_hit);
}

test "grep_files skips regex hint on zero candidates and prints hint after notes" {
    const alloc = std.testing.allocator;
    const zero: grep_search.Result = .{ .matches = &.{}, .candidate_count = 0 };
    const files_zero_result: grep_search.FilesResult = .{ .files = &.{}, .candidate_count = 0 };

    const matches_zero = try formatMatches(alloc, alloc, "", "", "foo|bar", zero, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(matches_zero);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n", matches_zero);

    const files_zero = try formatFilesWithMatches(alloc, alloc, "", "foo|bar", files_zero_result, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_zero);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n", files_zero);

    const count_zero = try formatCount(alloc, "foo|bar", .{ .candidate_count = 0 });
    defer alloc.free(count_zero);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n", count_zero);

    const skipped_names = [_][]const u8{"build"};
    const skipped: tool_files.SkippedByName = .{ .count = 1, .names = &skipped_names };
    const with_note: grep_search.Result = .{ .matches = &.{}, .candidate_count = 1, .skipped_by_name = skipped };
    const files_with_note: grep_search.FilesResult = .{ .files = &.{}, .candidate_count = 1, .skipped_by_name = skipped };
    const note = "... skipped 1 entry named build outside a git repository; pass path to search one\n";

    const matches_noted = try formatMatches(alloc, alloc, "", "", "foo|bar", with_note, output_cap, 0, 0, tool_dispatch.default_max_list_entries, 2000, 0);
    defer alloc.free(matches_noted);
    try std.testing.expectEqualStrings("[grep] no matches for foo|bar\n" ++ note ++ regex_hint_line, matches_noted);

    const files_noted = try formatFilesWithMatches(alloc, alloc, "", "foo|bar", files_with_note, output_cap, 0, tool_dispatch.default_max_list_entries);
    defer alloc.free(files_noted);
    try std.testing.expectEqualStrings("[grep] no files with matches for foo|bar\n" ++ note ++ regex_hint_line, files_noted);

    const count_noted = try formatCount(alloc, "foo|bar", .{ .candidate_count = 1, .skipped_by_name = skipped });
    defer alloc.free(count_noted);
    try std.testing.expectEqualStrings("[grep] count 0 matching lines in 0 files for foo|bar\n" ++ note ++ regex_hint_line, count_noted);
}
