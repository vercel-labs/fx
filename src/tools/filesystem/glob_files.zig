const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const builtin = @import("builtin");
const glob_pattern = @import("../../core/workspace/glob_pattern.zig");
const io_mod = @import("../../core/shared/io.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const tool_files = @import("../../core/workspace/tool_files.zig");

const Allocator = std.mem.Allocator;

const OutputMode = enum {
    matches,
    count,
};

/// Typed input for the built-in glob_files tool.
pub const Input = struct {
    pattern: []u8,
    path: []u8,
    mode: OutputMode = .matches,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.pattern);
        alloc.free(self.path);
        self.* = .{ .pattern = &.{}, .path = &.{}, .mode = .matches };
    }
};

/// The fields glob_files takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "pattern", "path", "mode" };

/// Decodes glob_files JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "glob_files" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    const object = parsed.value.object;
    args.checkFields(object, &fields, &.{"pattern"}) catch |err| return .{ .failure = try args.takeFailure(err) };
    const pattern = args.requiredString(object, "pattern") catch |err| return .{ .failure = try args.takeFailure(err) };
    const path_string = args.optionalString(object, "path") catch |err| return .{ .failure = try args.takeFailure(err) };
    const raw_mode = args.optionalString(object, "mode") catch |err| return .{ .failure = try args.takeFailure(err) };
    const mode: OutputMode = if (raw_mode) |raw| std.meta.stringToEnum(OutputMode, raw) orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "glob_files field \"mode\" must be one of matches, count") };
    } else .matches;

    const owned_pattern = try ctx.allocator.dupe(u8, pattern);
    errdefer ctx.allocator.free(owned_pattern);
    const effective_path = if (path_string) |path|
        if (path.len == 0) "." else path
    else
        ".";
    const owned_path = try ctx.allocator.dupe(u8, effective_path);
    errdefer ctx.allocator.free(owned_path);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .pattern = owned_pattern,
        .path = owned_path,
        .mode = mode,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

const ListFilesFn = *const fn (Allocator, Allocator, []const u8, []const u8, tool_files.Options) tool_files.Error!tool_files.Listing;

/// Searches the resolved root and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const policy = io_mod.dataless_policy.off();
    defer policy.restore();
    return callWithWorkspaceOptions(ctx, erased, .{});
}

fn callWithWorkspaceOptions(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, list_options: tool_files.Options) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return callWithList(ctx, erased, list_options, tool_files.list);
}

fn callWithList(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
    list_options: tool_files.Options,
    list_files: ListFilesFn,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (ctx.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;

    // The scan and the per-call work use the scratch allocator, so each search
    // returns its memory when it ends; only the result body comes from
    // `ctx.allocator`.
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const requested_root = resolveSearchRoot(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "glob_files", input.path, err) };
        }
        return tool_dispatch.failureWithScalar(ctx, "Unable to resolve glob search root: {f} ({s})", .{ model_context_encoding.scalar(input.path), @errorName(err) });
    };
    const static_base = if (requested_root.is_directory)
        extractStaticGlobBase(input.pattern)
    else
        StaticGlobBase{ .base = "", .pattern = input.pattern };
    var normalized_static_base: ?[]const u8 = null;
    const maybe_root = if (requested_root.is_directory)
        resolveStaticBaseRoot(
            arena,
            ctx.workspace_root,
            input.path,
            requested_root.absolute,
            static_base.base,
            &normalized_static_base,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (tool_result_errors.isFilesystemAccessDenied(err)) {
                const denied_path = if (normalized_static_base) |normalized|
                    pathing.workspaceRelative(ctx.workspace_root, normalized)
                else
                    static_base.base;
                return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(
                    ctx.allocator,
                    "glob_files",
                    try previewStaticBase(arena, denied_path),
                    err,
                ) };
            }
            return tool_dispatch.failureWithScalar(ctx, "Unable to resolve glob pattern base: {f} under {f} ({s})", .{
                model_context_encoding.scalar(try previewStaticBase(arena, static_base.base)),
                model_context_encoding.scalar(input.path),
                @errorName(err),
            });
        }
    else
        requested_root;
    const root = maybe_root orelse {
        if (input.mode == .count) {
            return .{ .success = try formatCount(ctx.allocator, input.pattern, 0, .{}) };
        }
        return .{ .success = try formatMatches(ctx.allocator, input.pattern, &.{}, 0, .{}, ctx.max_list_entries) };
    };
    const root_relative = try pathing.workspaceRelativePath(arena, ctx.workspace_root, root.absolute);
    var compiled_pattern = (if (static_base.base.len > 0)
        glob_pattern.Pattern.compileAnchored(arena, static_base.pattern)
    else
        glob_pattern.Pattern.compile(arena, static_base.pattern)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong => return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "glob_files field \"pattern\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes}) },
        error.TooManyBraceExpansions => {
            debug_trace.logf("tool", "glob_files pattern rejected reason=too_many_brace_expansions pattern_len={d} limit={d}", .{ static_base.pattern.len, glob_pattern.max_brace_expansions });
            return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "glob_files field \"pattern\" must expand to at most {d} brace alternatives", .{glob_pattern.max_brace_expansions}) };
        },
    };
    defer compiled_pattern.deinit(arena);

    var matches: std.ArrayList([]u8) = .empty;
    defer matches.deinit(arena);
    var match_count: usize = 0;
    var completeness: tool_files.Completeness = .{};
    const filter = HiddenPatternFilter.init(&compiled_pattern, list_options.include_hidden, root_relative, static_base);
    var options = list_options;
    options.skipped_names = ctx.ignored_list_entries;
    options.cancel = ctx.cancel_flag;
    options.include_hidden = filter.includeHidden();
    if (options.include_hidden and !list_options.include_hidden) {
        debug_trace.logf("tool", "glob_files include_hidden enabled root_allows={} hidden_alts={d} total_alts={d}", .{ filter.root_allows_hidden, filter.hidden_alt_count, compiled_pattern.alternatives.len });
    }
    if (options.file_filter == null) {
        if (filter.restrictsHidden()) {
            options.file_filter = .{ .context = &filter, .matches = HiddenPatternFilter.matches };
        } else {
            options.file_filter = tool_files.patternFilter(&compiled_pattern);
        }
    }
    options.dir_filter = .{ .context = &compiled_pattern, .matches = rootDirMatches };
    if (options.max_depth == null) options.max_depth = compiled_pattern.maxDepth();

    if (root.is_directory) {
        const listing = list_files(ctx.scratch_allocator, arena, ctx.workspace_root, root.absolute, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Cancelled => return error.Cancelled,
            error.FileNotFound => return tool_dispatch.failureWithScalar(ctx, "Unable to discover glob candidates: {f} ({s})", .{ model_context_encoding.scalar(root.absolute), @errorName(err) }),
        };
        const candidate_files = listing.files;
        completeness = .of(listing);

        for (candidate_files) |candidate| {
            if (!filter.matchesCandidate(candidate)) continue;

            match_count += 1;
            if (input.mode == .count) continue;

            if (matches.items.len >= ctx.max_list_entries) continue;

            try matches.append(arena, try joinRelativeSearchPath(arena, root_relative, candidate));
        }
    } else {
        const basename = std.Io.Dir.path.basename(root_relative);
        if (compiled_pattern.matchesPath(basename)) {
            match_count += 1;
            if (input.mode == .matches) {
                try matches.append(arena, try arena.dupe(u8, root_relative));
            }
        }
    }

    if (input.mode == .count) {
        return .{ .success = try formatCount(ctx.allocator, input.pattern, match_count, completeness) };
    }
    return .{ .success = try formatMatches(ctx.allocator, input.pattern, matches.items, match_count, completeness, ctx.max_list_entries) };
}

fn formatCount(
    alloc: Allocator,
    pattern: []const u8,
    match_count: usize,
    completeness: tool_files.Completeness,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    fmt_rt.print(&out.writer, "[glob] count {d} matches for {s}\n", .{ match_count, pattern }) catch return error.OutOfMemory;
    try completeness.writeNotes(&out.writer);
    return try out.toOwnedSlice();
}

fn formatMatches(
    alloc: Allocator,
    pattern: []const u8,
    matches: []const []const u8,
    total_matches: usize,
    completeness: tool_files.Completeness,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (total_matches == 0) {
        fmt_rt.print(&out.writer, "[glob] no matches for {s}\n", .{pattern}) catch return error.OutOfMemory;
        try completeness.writeNotes(&out.writer);
        return try out.toOwnedSlice();
    }

    const output_truncated = total_matches > matches.len;
    if (output_truncated) {
        if (matches.len == 0) {
            fmt_rt.print(&out.writer, "[glob] 0 matches for {s} (showing 0 of {d})\n", .{ pattern, total_matches }) catch return error.OutOfMemory;
        } else {
            fmt_rt.print(&out.writer, "[glob] {d} matches for {s} (showing 1-{d} of {d})\n", .{ matches.len, pattern, matches.len, total_matches }) catch return error.OutOfMemory;
        }
    } else {
        fmt_rt.print(&out.writer, "[glob] {d} matches for {s}\n", .{ matches.len, pattern }) catch return error.OutOfMemory;
    }
    for (matches) |match| {
        out.writer.print(" - {s}\n", .{match}) catch return error.OutOfMemory;
    }
    if (output_truncated) {
        fmt_rt.print(&out.writer, "... truncated to first {d} matches\n", .{max_list_entries}) catch return error.OutOfMemory;
    }
    try completeness.writeNotes(&out.writer);

    return try out.toOwnedSlice();
}

const SearchRoot = struct {
    absolute: []const u8,
    is_directory: bool,
};

fn resolveSearchRoot(arena: Allocator, workspace_root: []const u8, requested: []const u8) !SearchRoot {
    const absolute = try pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, requested);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return .{ .absolute = absolute, .is_directory = false },
        else => return err,
    };
    dir.close(io_mod.getIo());
    return .{ .absolute = absolute, .is_directory = true };
}

const path_entry_whitespace = " \t\r\n";
const static_base_preview_ellipsis = "...";

fn resolveStaticBaseRoot(
    arena: Allocator,
    workspace_root: []const u8,
    requested_path: []const u8,
    requested_root: []const u8,
    static_base: []const u8,
    normalized_base_out: *?[]const u8,
) !?SearchRoot {
    if (static_base.len == 0 or std.mem.eql(u8, static_base, ".")) {
        return .{ .absolute = requested_root, .is_directory = true };
    }
    // Match pathing.resolvePath trimming before the lexical containment check
    // so whitespace-prefixed or external bases collapse non-OOM errors below.
    const cleaned = std.mem.trim(u8, static_base, path_entry_whitespace);
    if (cleaned.len == 0) return error.InvalidPath;
    const lexical = if (std.Io.Dir.path.isAbsolute(cleaned))
        try std.Io.Dir.path.resolveAlloc(arena, &.{cleaned})
    else
        try std.Io.Dir.path.resolveAlloc(arena, &.{ requested_root, cleaned });
    const inside_requested = pathing.pathInside(requested_root, lexical) or
        if (try normalizeLexicalRequestedRoot(arena, workspace_root, requested_path)) |lexical_root|
            pathing.pathInside(lexical_root, lexical)
        else
            false;
    if (inside_requested) normalized_base_out.* = lexical;
    // Pass `cleaned` instead of `lexical` so pathing does not trim a second time
    // after `resolveAlloc` strips trailing slashes or folds `a/..` onto a root
    // ending in whitespace.
    const absolute = pathing.resolveWorkspacePath(arena, requested_root, cleaned, .existing) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (!inside_requested) return error.PathOutsideWorkspace;
        if (err == error.FileNotFound) return null;
        return err;
    };
    normalized_base_out.* = absolute;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return null,
        else => return err,
    };
    dir.close(io_mod.getIo());
    return .{ .absolute = absolute, .is_directory = true };
}

fn normalizeLexicalRequestedRoot(
    arena: Allocator,
    workspace_root: []const u8,
    requested_path: []const u8,
) Allocator.Error!?[]const u8 {
    const cleaned = std.mem.trim(u8, requested_path, path_entry_whitespace);
    if (cleaned.len == 0) return null;
    if (std.Io.Dir.path.isAbsolute(cleaned)) {
        return try std.Io.Dir.path.resolveAlloc(arena, &.{cleaned});
    }
    if (std.mem.eql(u8, cleaned, "~") or std.mem.startsWith(u8, cleaned, "~/")) {
        const home = io_mod.homeDir() orelse return null;
        if (home.len == 0 or !std.Io.Dir.path.isAbsolute(home)) return null;
        const expanded = if (cleaned.len == 1)
            home
        else
            try std.mem.concat(arena, u8, &.{ home, cleaned[1..] });
        return try std.Io.Dir.path.resolveAlloc(arena, &.{expanded});
    }
    if (cleaned[0] == '~' or workspace_root.len == 0) return null;
    return try std.Io.Dir.path.resolveAlloc(arena, &.{ workspace_root, cleaned });
}

fn previewStaticBase(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len <= glob_pattern.max_pattern_bytes) return raw;
    const prefix = text_utils.utf8PrefixByBytes(raw, glob_pattern.max_pattern_bytes - static_base_preview_ellipsis.len);
    return std.mem.concat(arena, u8, &.{ prefix, static_base_preview_ellipsis });
}

const StaticGlobBase = struct {
    base: []const u8,
    pattern: []const u8,
};

fn extractStaticGlobBase(pattern: []const u8) StaticGlobBase {
    const first_glob = firstGlobChar(pattern) orelse {
        const dirname = std.Io.Dir.path.dirname(pattern) orelse return .{ .base = "", .pattern = pattern };
        return .{ .base = dirname, .pattern = std.Io.Dir.path.basename(pattern) };
    };
    const static_prefix = pattern[0..first_glob];
    const last_sep = lastPathSeparator(static_prefix) orelse return .{ .base = "", .pattern = pattern };
    if (last_sep == 0 and isPathSeparator(static_prefix[0])) {
        return .{ .base = static_prefix[0..1], .pattern = pattern[1..] };
    }
    return .{ .base = static_prefix[0..last_sep], .pattern = pattern[last_sep + 1 ..] };
}

fn firstGlobChar(pattern: []const u8) ?usize {
    for (pattern, 0..) |ch, index| {
        switch (ch) {
            '*', '?', '[', '{' => return index,
            else => {},
        }
    }
    return null;
}

fn lastPathSeparator(path: []const u8) ?usize {
    var index = path.len;
    while (index > 0) {
        index -= 1;
        if (isPathSeparator(path[index])) return index;
    }
    return null;
}

fn isPathSeparator(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn joinRelativeSearchPath(arena: Allocator, root_relative: []const u8, child_relative: []const u8) ![]u8 {
    if (std.mem.eql(u8, root_relative, ".") or root_relative.len == 0) {
        return arena.dupe(u8, child_relative);
    }
    return std.Io.Dir.path.join(arena, &.{ root_relative, child_relative });
}

/// Read-only, allocation-free predicate shared across parallel scan workers
/// (borrowing `compiled` on `callWithList`'s stack) so widening `include_hidden`
/// for one brace alternative does not admit hidden-directory matches from others.
const HiddenPatternFilter = struct {
    compiled: *const glob_pattern.Pattern,
    root_allows_hidden: bool,
    hidden_alt_mask: u32,
    hidden_alt_count: usize,

    comptime {
        std.debug.assert(glob_pattern.max_brace_expansions <= @bitSizeOf(u32));
    }

    fn init(
        compiled: *const glob_pattern.Pattern,
        caller_include_hidden: bool,
        root_relative: []const u8,
        static_base: StaticGlobBase,
    ) HiddenPatternFilter {
        var root_allows_hidden = caller_include_hidden or
            tool_files.pathContainsHiddenDirectoryComponent(root_relative) or
            pathHasAnyHiddenComponent(static_base.base);
        var hidden_alt_mask: u32 = 0;
        var hidden_alt_count: usize = 0;

        if (compiled.alternatives.len > 0) {
            for (compiled.alternatives, 0..) |alt, index| {
                if (tool_files.pathContainsHiddenDirectoryComponent(alt.raw)) {
                    hidden_alt_mask |= @as(u32, 1) << @as(u5, @intCast(index));
                    hidden_alt_count += 1;
                }
            }
        } else if (tool_files.pathContainsHiddenDirectoryComponent(static_base.pattern)) {
            root_allows_hidden = true;
        }

        return .{
            .compiled = compiled,
            .root_allows_hidden = root_allows_hidden,
            .hidden_alt_mask = hidden_alt_mask,
            .hidden_alt_count = hidden_alt_count,
        };
    }

    fn includeHidden(self: HiddenPatternFilter) bool {
        return self.root_allows_hidden or self.hidden_alt_count > 0;
    }

    fn restrictsHidden(self: HiddenPatternFilter) bool {
        return !self.root_allows_hidden and self.hidden_alt_count > 0 and self.hidden_alt_count < self.compiled.alternatives.len;
    }

    fn matchesCandidate(self: HiddenPatternFilter, candidate_path: []const u8) bool {
        if (self.root_allows_hidden or !tool_files.pathContainsHiddenDirectoryComponent(candidate_path)) {
            return self.compiled.matchesPath(candidate_path);
        }
        if (self.hidden_alt_count == 0) return false;
        if (self.hidden_alt_count == self.compiled.alternatives.len) {
            return self.compiled.matchesPath(candidate_path);
        }
        for (self.compiled.alternatives, 0..) |alt, index| {
            if ((self.hidden_alt_mask & (@as(u32, 1) << @as(u5, @intCast(index)))) == 0) continue;
            if (alt.matchesPath(candidate_path)) return true;
        }
        return false;
    }

    fn matches(context: ?*const anyopaque, relative_path: []const u8) bool {
        const filter: *const HiddenPatternFilter = @ptrCast(@alignCast(context.?));
        return filter.matchesCandidate(relative_path);
    }
};

fn rootDirMatches(context: ?*const anyopaque, dir_name: []const u8) bool {
    const pattern: *const glob_pattern.Pattern = @ptrCast(@alignCast(context.?));
    return pattern.canMatchBelowDir(dir_name);
}

fn pathHasAnyHiddenComponent(path: []const u8) bool {
    var start: usize = 0;
    for (path, 0..) |ch, index| {
        if (!isPathSeparator(ch)) continue;
        if (tool_files.isHiddenName(path[start..index])) return true;
        start = index + 1;
    }
    return tool_files.isHiddenName(path[start..]);
}

fn shouldIncludeHidden(root_relative: []const u8, pattern: []const u8, compiled: glob_pattern.Pattern) bool {
    return HiddenPatternFilter.init(&compiled, false, root_relative, extractStaticGlobBase(pattern)).includeHidden();
}

/// Reports that glob_files only observes filesystem names and metadata.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that glob_files has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn noopInputDeinit(_: *anyopaque, _: Allocator) void {}

const glob_files_dispatch_tool = tool_dispatch.Tool{
    .name = "glob_files",
    .description = "Glob files dispatch test fixture.",
    .model_schema = .{
        .name = "glob_files",
        .description = "Glob files dispatch test fixture.",
    },
    .executor_kind = .glob_files,
    .activity_kind = .list,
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

fn expectDecodeInput(args_json: []const u8, pattern: []const u8, input_path: []const u8) !void {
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
        },
    }
}

fn globArgsJson(alloc: Allocator, pattern: []const u8, maybe_path: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"pattern\":");
    try text_utils.writeJsonCompact(pattern, &out.writer);
    if (maybe_path) |path| {
        try out.writer.writeAll(",\"path\":");
        try text_utils.writeJsonCompact(path, &out.writer);
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn dispatchGlobFiles(alloc: Allocator, workspace_root: []const u8, pattern: []const u8, maybe_path: ?[]const u8) !tool_dispatch.DispatchResult {
    const args = try globArgsJson(alloc, pattern, maybe_path);
    defer alloc.free(args);

    return dispatchGlobFilesRaw(alloc, workspace_root, args);
}

fn dispatchGlobFilesRaw(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{glob_files_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
    }, registry, .{
        .id = "call_1",
        .name = "glob_files",
        .arguments_json = args_json,
    });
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

fn writeTempFileWithMtime(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
    content: []const u8,
    mtime_ns: i96,
) ![]u8 {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
    try file.setTimestamps(io_mod.getIo(), .{
        .access_timestamp = .{ .new = .{ .nanoseconds = mtime_ns } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = mtime_ns } },
    });
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, sub_path);
}

fn countEmittedResultLines(body: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, " - ")) count += 1;
    }
    return count;
}

fn createNumberedFiles(tmp: *std.testing.TmpDir, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "many/file-{d:0>4}.txt", .{i});
        if (std.Io.Dir.path.dirname(name)) |parent| {
            try tmp.dir.createDirPath(io_mod.getIo(), parent);
        }
        {
            var file = try tmp.dir.createFile(std.testing.io, name, .{});
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), "x\n");
        }
    }
}

test "glob_files decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"pattern\":\"**/*.zig\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("**/*.zig", input.pattern);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "glob_files decodes invalid argument shapes as failures" {
    try expectDecodeFailure("{", "glob_files arguments must be valid JSON");
    try expectDecodeFailure("[]", "glob_files arguments must be an object");
    try expectDecodeFailure("{\"path\":\".\"}", "glob_files requires string field \"pattern\"");
    try expectDecodeFailure("{\"pattern\":1}", "glob_files field \"pattern\" must be a string");
    try expectDecodeFailure("{\"pattern\":\"*.zig\",\"path\":1}", "glob_files field \"path\" must be a string");
    try expectDecodeFailure("{\"pattern\":\"*.zig\",\"mode\":\"files\"}", "glob_files field \"mode\" must be one of matches, count");
    try expectDecodeFailure("{\"pattern\":\"*.zig\",\"mode\":true}", "glob_files field \"mode\" must be a string");
}

test "glob_files names a field it does not take and a wrong pattern in one refusal" {
    const fields_note = "; its fields are pattern, path, mode";
    try expectDecodeFailure("{\"glob\":\"*.py\"}", "glob_files has no field \"glob\"; requires string field \"pattern\"" ++ fields_note);
    try expectDecodeFailure("{\"pattern\":[\"*.py\"],\"head_limit\":1}", "glob_files has no field \"head_limit\"; field \"pattern\" must be a string" ++ fields_note);
}

test "glob_files decodes omitted path and valid input" {
    try expectDecodeInput("{\"pattern\":\"*.zig\"}", "*.zig", ".");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":\"\"}", "*.zig", ".");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":\"src\"}", "*.zig", "src");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":null,\"mode\":null}", "*.zig", ".");
}

test "glob_files validate preserves active raw pattern and path values" {
    const alloc = std.testing.allocator;
    var empty = Input{
        .pattern = try alloc.dupe(u8, " \t\n "),
        .path = try alloc.dupe(u8, "   "),
    };
    defer empty.deinit(alloc);
    try std.testing.expect((try validateStackInput(alloc, &empty, "/tmp/workspace")) == null);
    try std.testing.expectEqualStrings(" \t\n ", empty.pattern);
    try std.testing.expectEqualStrings("   ", empty.path);

    var valid = Input{
        .pattern = try alloc.dupe(u8, "  **/*.zig  "),
        .path = try alloc.dupe(u8, "  src  "),
    };
    defer valid.deinit(alloc);
    try std.testing.expect((try validateStackInput(alloc, &valid, "/tmp/workspace")) == null);
    try std.testing.expectEqualStrings("  **/*.zig  ", valid.pattern);
    try std.testing.expectEqualStrings("  src  ", valid.path);
}

test "glob_files reports overlong patterns during matching" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pattern = try alloc.alloc(u8, glob_pattern.max_pattern_bytes + 1);
    defer alloc.free(pattern);
    @memset(pattern, '*');

    var input = Input{
        .pattern = try alloc.dupe(u8, pattern),
        .path = try alloc.dupe(u8, "."),
    };
    defer input.deinit(alloc);

    const result = try call(.{ .allocator = alloc, .scratch_allocator = alloc, .workspace_root = workspace }, .{ .ptr = &input, .deinit_fn = noopInputDeinit });
    defer result.deinit(alloc);
    const expected = try alloc.print("glob_files field \"pattern\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes});
    defer alloc.free(expected);
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| try std.testing.expectEqualStrings(expected, body),
        .success => try std.testing.expect(false),
    }
}

test "glob_files rejects patterns exceeding the brace expansion cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const pattern = "{0,1,2,3,4,5,6,7,8,9,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w}";
    var result = try dispatchGlobFiles(alloc, workspace, pattern, ".");
    defer result.deinit(alloc);

    const expected = try alloc.print("glob_files field \"pattern\" must expand to at most {d} brace alternatives", .{glob_pattern.max_brace_expansions});
    defer alloc.free(expected);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "glob_files includes hidden directories named inside brace alternatives" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const gh = try writeTempFile(alloc, &tmp, ".github/workflows/ci.yml", "name: ci\n");
    defer alloc.free(gh);
    const circle = try writeTempFile(alloc, &tmp, ".circleci/config.yml", "version: 2\n");
    defer alloc.free(circle);
    const other_hidden = try writeTempFile(alloc, &tmp, ".secret/ci.yml", "secret\n");
    defer alloc.free(other_hidden);
    const nested_hidden = try writeTempFile(alloc, &tmp, "src/.hidden/a.ts", "export const a = 1;\n");
    defer alloc.free(nested_hidden);
    const nested_public = try writeTempFile(alloc, &tmp, "src/public/b.ts", "export const b = 2;\n");
    defer alloc.free(nested_public);

    var ci_result = try dispatchGlobFiles(alloc, workspace, "{.github,.circleci}/**/*.yml", ".");
    defer ci_result.deinit(alloc);
    try std.testing.expectEqual(.success, ci_result.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for {.github,.circleci}/**/*.yml\n - .circleci/config.yml\n - .github/workflows/ci.yml\n",
        ci_result.body,
    );

    var src_result = try dispatchGlobFiles(alloc, workspace, "src/{.hidden,public}/*.ts", ".");
    defer src_result.deinit(alloc);
    try std.testing.expectEqual(.success, src_result.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for src/{.hidden,public}/*.ts\n - src/.hidden/a.ts\n - src/public/b.ts\n",
        src_result.body,
    );

    var visible = try glob_pattern.Pattern.compile(alloc, "{src,lib}/*.ts");
    defer visible.deinit(alloc);
    try std.testing.expect(!shouldIncludeHidden(".", "{src,lib}/*.ts", visible));

    var hidden_files = try glob_pattern.Pattern.compile(alloc, "{.env,.gitignore}");
    defer hidden_files.deinit(alloc);
    try std.testing.expect(!shouldIncludeHidden(".", "{.env,.gitignore}", hidden_files));
}

test "glob_files returns error.Cancelled when the turn cancel flag is set" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const file = try writeTempFile(alloc, &tmp, "circuits-site/vercel.json", "{}\n");
    defer alloc.free(file);
    var input = Input{
        .pattern = try alloc.dupe(u8, "*circuits*/**/vercel.json"),
        .path = try alloc.dupe(u8, "."),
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

test "glob_files still finds matches inside matching root folders after pruning" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const found = try writeTempFile(alloc, &tmp, "my-circuits-site/deep/nested/vercel.json", "{}\n");
    defer alloc.free(found);
    const other = try writeTempFile(alloc, &tmp, "Documents/deep/vercel.json", "{}\n");
    defer alloc.free(other);
    const project = try writeTempFile(alloc, &tmp, "delorean-v2/src/.vercel/project.json", "{}\n");
    defer alloc.free(project);

    var circuits_result = try dispatchGlobFiles(alloc, workspace, "*circuits*/**/vercel.json", ".");
    defer circuits_result.deinit(alloc);
    try std.testing.expectEqual(.success, circuits_result.status);
    try std.testing.expectEqualStrings(
        "[glob] 1 matches for *circuits*/**/vercel.json\n - my-circuits-site/deep/nested/vercel.json\n",
        circuits_result.body,
    );

    var delorean_result = try dispatchGlobFiles(alloc, workspace, "*delorean*/**/.vercel/project.json", ".");
    defer delorean_result.deinit(alloc);
    try std.testing.expectEqual(.success, delorean_result.status);
    try std.testing.expectEqualStrings(
        "[glob] 1 matches for *delorean*/**/.vercel/project.json\n - delorean-v2/src/.vercel/project.json\n",
        delorean_result.body,
    );
}

test "glob_files skipped-name note omits names inside pruned folders" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const kept = try writeTempFile(alloc, &tmp, "keep/a.txt", "x\n");
    defer alloc.free(kept);
    const skipped = try writeTempFile(alloc, &tmp, "Library/build/out.txt", "x\n");
    defer alloc.free(skipped);

    var pruned = try dispatchGlobFiles(alloc, workspace, "keep*/**/*.txt", ".");
    defer pruned.deinit(alloc);
    try std.testing.expectEqual(.success, pruned.status);
    try std.testing.expectEqualStrings(
        "[glob] 1 matches for keep*/**/*.txt\n - keep/a.txt\n",
        pruned.body,
    );

    var plain = try dispatchGlobFiles(alloc, workspace, "**/*.txt", ".");
    defer plain.deinit(alloc);
    try std.testing.expectEqual(.success, plain.status);
    try std.testing.expectEqualStrings(
        "[glob] 1 matches for **/*.txt\n - keep/a.txt\n... skipped 1 entry named build outside a git repository; pass path to search one\n",
        plain.body,
    );
}

fn stubHiddenListing(_: Allocator, arena: Allocator, _: []const u8, _: []const u8, _: tool_files.Options) tool_files.Error!tool_files.Listing {
    const files = try arena.alloc([]const u8, 4);
    files[0] = try arena.dupe(u8, ".github/workflows/ci.yml");
    files[1] = try arena.dupe(u8, ".secret/vault.yml");
    files[2] = try arena.dupe(u8, "src/.hidden/h.yml");
    files[3] = try arena.dupe(u8, "src/public/p.yml");
    return .{
        .files = files,
        .candidate_cap = tool_files.default_candidate_cap,
        .incomplete = false,
        .cap_reached = false,
        .skipped_overlong = 0,
        .skipped_by_name = .{},
    };
}

fn expectGlobCallSuccess(
    alloc: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    list_options: tool_files.Options,
    custom_list: ?ListFilesFn,
    want: []const u8,
) !void {
    const owned_pattern = try alloc.dupe(u8, pattern);
    const owned_path = alloc.dupe(u8, ".") catch |err| {
        alloc.free(owned_pattern);
        return err;
    };
    var input: Input = .{ .pattern = owned_pattern, .path = owned_path };
    defer input.deinit(alloc);
    const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
        .max_list_entries = 10,
    };
    var result = if (custom_list) |list_files|
        try callWithList(ctx, erased, list_options, list_files)
    else
        try callWithWorkspaceOptions(ctx, erased, list_options);
    defer result.deinit(alloc);
    switch (result) {
        .success => |body| try std.testing.expectEqualStrings(want, body),
        else => return error.TestUnexpectedResult,
    }
}

test "glob_files gates hidden directories per brace alternative" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{
        ".../triple.yml",
        "..hidden/double.yml",
        ".circleci/config.yml",
        ".env.yml",
        ".github/.secret/x.yml",
        ".github/workflows/ci.yaml",
        ".github/workflows/ci.yml",
        ".secret/vault.yml",
        "src/.env.yml",
        "src/.hidden/.nested/n.yaml",
        "src/.hidden/h.yml",
        "src/public/p.yml",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    var mixed = try dispatchGlobFiles(alloc, workspace, "{.github/workflows/ci.yml,*.yml}", ".");
    defer mixed.deinit(alloc);
    try std.testing.expectEqual(.success, mixed.status);
    try std.testing.expectEqualStrings(
        "[glob] 4 matches for {.github/workflows/ci.yml,*.yml}\n - .env.yml\n - .github/workflows/ci.yml\n - src/.env.yml\n - src/public/p.yml\n",
        mixed.body,
    );

    var mixed_count = try dispatchGlobFilesRaw(alloc, workspace, "{\"pattern\":\"{.github/workflows/ci.yml,*.yml}\",\"mode\":\"count\"}");
    defer mixed_count.deinit(alloc);
    try std.testing.expectEqual(.success, mixed_count.status);
    try std.testing.expectEqualStrings("[glob] count 4 matches for {.github/workflows/ci.yml,*.yml}\n", mixed_count.body);

    var dot_slash_mixed = try dispatchGlobFiles(alloc, workspace, "{./.github/workflows/ci.yml,*.yml}", ".");
    defer dot_slash_mixed.deinit(alloc);
    try std.testing.expectEqual(.success, dot_slash_mixed.status);
    try std.testing.expectEqualStrings(
        "[glob] 4 matches for {./.github/workflows/ci.yml,*.yml}\n - .env.yml\n - .github/workflows/ci.yml\n - src/.env.yml\n - src/public/p.yml\n",
        dot_slash_mixed.body,
    );

    // Branch naming `.github` retains nested hidden files, while `src` does not.
    var branch_dirs = try dispatchGlobFiles(alloc, workspace, "{.github,src}/**/*.yml", ".");
    defer branch_dirs.deinit(alloc);
    try std.testing.expectEqual(.success, branch_dirs.status);
    try std.testing.expectEqualStrings(
        "[glob] 4 matches for {.github,src}/**/*.yml\n - .github/.secret/x.yml\n - .github/workflows/ci.yml\n - src/.env.yml\n - src/public/p.yml\n",
        branch_dirs.body,
    );

    // Static-base hidden prefix still allows nested hidden files across brace branches.
    var gh_base = try dispatchGlobFiles(alloc, workspace, ".github/**/*.{yml,yaml}", ".");
    defer gh_base.deinit(alloc);
    try std.testing.expectEqual(.success, gh_base.status);
    try std.testing.expectEqualStrings(
        "[glob] 3 matches for .github/**/*.{yml,yaml}\n - .github/.secret/x.yml\n - .github/workflows/ci.yaml\n - .github/workflows/ci.yml\n",
        gh_base.body,
    );

    var nested_base = try dispatchGlobFiles(alloc, workspace, "src/.hidden/**/*.{yml,yaml}", ".");
    defer nested_base.deinit(alloc);
    try std.testing.expectEqual(.success, nested_base.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for src/.hidden/**/*.{yml,yaml}\n - src/.hidden/.nested/n.yaml\n - src/.hidden/h.yml\n",
        nested_base.body,
    );

    // `...` and `..hidden` stay hidden unless named by an alternative.
    var multi_dot = try dispatchGlobFiles(alloc, workspace, "{.../triple.yml,..hidden/double.yml,*.yml}", ".");
    defer multi_dot.deinit(alloc);
    try std.testing.expectEqual(.success, multi_dot.status);
    try std.testing.expectEqualStrings(
        "[glob] 5 matches for {.../triple.yml,..hidden/double.yml,*.yml}\n - .../triple.yml\n - ..hidden/double.yml\n - .env.yml\n - src/.env.yml\n - src/public/p.yml\n",
        multi_dot.body,
    );

    var dot_dot = try glob_pattern.Pattern.compile(alloc, "{../x,*.yml}");
    defer dot_dot.deinit(alloc);
    try std.testing.expect(!shouldIncludeHidden(".", "{../x,*.yml}", dot_dot));

    var dot_empty = try glob_pattern.Pattern.compile(alloc, ".{,}/**/*.yml");
    defer dot_empty.deinit(alloc);
    try std.testing.expect(!shouldIncludeHidden(".", ".{,}/**/*.yml", dot_empty));

    var triple_dot = try glob_pattern.Pattern.compile(alloc, "{.../triple.yml,*.yml}");
    defer triple_dot.deinit(alloc);
    try std.testing.expect(shouldIncludeHidden(".", "{.../triple.yml,*.yml}", triple_dot));
}

test "glob_files does not widen hidden directories for parent or empty-dot braces and keeps root parity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{
        ".config/.other/z.yml",
        ".config/.sub/x.yml",
        ".config/app/.sub/x.yml",
        ".config/app/public/a.yml",
        ".config/public/p.yml",
        ".next/cache.yml",
        ".secret/vault.yml",
        "src/public/p.yml",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    var dot_dot = try dispatchGlobFiles(alloc, workspace, "{../x,*.yml}", ".");
    defer dot_dot.deinit(alloc);
    try std.testing.expectEqual(.success, dot_dot.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for {../x,*.yml}\n - src/public/p.yml\n", dot_dot.body);

    var dot_empty = try dispatchGlobFiles(alloc, workspace, ".{,}/**/*.yml", ".");
    defer dot_empty.deinit(alloc);
    try std.testing.expectEqual(.success, dot_empty.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for .{,}/**/*.yml\n - src/public/p.yml\n", dot_empty.body);

    var under_hidden_parent = try dispatchGlobFiles(alloc, workspace, "{a,*}/*.yml", ".config/app");
    defer under_hidden_parent.deinit(alloc);
    try std.testing.expectEqual(.success, under_hidden_parent.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for {a,*}/*.yml\n - .config/app/.sub/x.yml\n - .config/app/public/a.yml\n",
        under_hidden_parent.body,
    );

    var hidden_root_leaf = try dispatchGlobFiles(alloc, workspace, "{.sub,public}/*.yml", ".config");
    defer hidden_root_leaf.deinit(alloc);
    try std.testing.expectEqual(.success, hidden_root_leaf.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for {.sub,public}/*.yml\n - .config/.sub/x.yml\n - .config/public/p.yml\n",
        hidden_root_leaf.body,
    );
}

test "glob_files enforces hidden gating across include_hidden override, candidate_cap, and callWithList" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{
        ".github/workflows/ci.yml",
        ".secret/vault.yml",
        "src/public/p.yml",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    try expectGlobCallSuccess(
        alloc,
        workspace,
        "{.github/workflows/ci.yml,*.yml}",
        .{ .include_hidden = true },
        null,
        "[glob] 3 matches for {.github/workflows/ci.yml,*.yml}\n - .github/workflows/ci.yml\n - .secret/vault.yml\n - src/public/p.yml\n",
    );

    // Post-loop filtering rejects hidden candidates returned by a custom listing stub.
    try expectGlobCallSuccess(
        alloc,
        workspace,
        "{.github/workflows/ci.yml,*.yml}",
        .{},
        stubHiddenListing,
        "[glob] 2 matches for {.github/workflows/ci.yml,*.yml}\n - .github/workflows/ci.yml\n - src/public/p.yml\n",
    );
    try expectGlobCallSuccess(
        alloc,
        workspace,
        "{../x,*.yml}",
        .{},
        stubHiddenListing,
        "[glob] 1 matches for {../x,*.yml}\n - src/public/p.yml\n",
    );

    // Pre-cap filtering keeps disallowed hidden files from consuming `candidate_cap`.
    var cap_tmp = std.testing.tmpDir(.{});
    defer cap_tmp.cleanup();
    const cap_workspace = try io_mod.dirRealpathAlloc(alloc, cap_tmp.dir, ".");
    defer alloc.free(cap_workspace);
    for ([_][]const u8{
        ".aaa_secret/0.yml",
        ".aaa_secret/1.yml",
        "src/p.yml",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &cap_tmp, sub_path, "x\n"));
    }
    try expectGlobCallSuccess(
        alloc,
        cap_workspace,
        "{.github/ci.yml,*.yml}",
        .{ .candidate_cap = 1 },
        null,
        "[glob] 1 matches for {.github/ci.yml,*.yml}\n - src/p.yml\n",
    );
}

test "glob_files strips leading dot-slash inside brace alternatives" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{
        "a.ts",
        "b.ts",
        "lib/d.zig",
        "nested/a.ts",
        "nested/b.ts",
        "nested/src/a.ts",
        "src/a.ts",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    var single_prefix = try dispatchGlobFiles(alloc, workspace, "{./src,lib}/*.{ts,zig}", ".");
    defer single_prefix.deinit(alloc);
    try std.testing.expectEqual(.success, single_prefix.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for {./src,lib}/*.{ts,zig}\n - lib/d.zig\n - src/a.ts\n",
        single_prefix.body,
    );

    var repeated_prefix = try dispatchGlobFiles(alloc, workspace, "{././src,lib}/*.{ts,zig}", ".");
    defer repeated_prefix.deinit(alloc);
    try std.testing.expectEqual(.success, repeated_prefix.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for {././src,lib}/*.{ts,zig}\n - lib/d.zig\n - src/a.ts\n",
        repeated_prefix.body,
    );

    var anchored = try dispatchGlobFiles(alloc, workspace, "{./a.ts,b.ts}", ".");
    defer anchored.deinit(alloc);
    try std.testing.expectEqual(.success, anchored.status);
    try std.testing.expectEqualStrings(
        "[glob] 3 matches for {./a.ts,b.ts}\n - a.ts\n - b.ts\n - nested/b.ts\n",
        anchored.body,
    );
}

test "glob_files Input ownership duplicates and frees under testing allocator" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"pattern\":\"*.zig\",\"path\":\"src\"}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            const input = erased.as(Input);
            try std.testing.expectEqualStrings("*.zig", input.pattern);
            try std.testing.expectEqualStrings("src", input.path);
            erased.deinit(alloc);
        },
    }
}

test "glob_files regular-file search root matches basename only" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const file_path = try writeTempFile(alloc, &tmp, "single.txt", "one\n");
    defer alloc.free(file_path);

    var one = try dispatchGlobFiles(alloc, workspace, "*.txt", file_path);
    defer one.deinit(alloc);
    try std.testing.expectEqual(.success, one.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for *.txt\n - single.txt\n", one.body);

    var segmented = try dispatchGlobFiles(alloc, workspace, "dir/*.txt", file_path);
    defer segmented.deinit(alloc);
    try std.testing.expectEqual(.success, segmented.status);
    try std.testing.expectEqualStrings("[glob] no matches for dir/*.txt\n", segmented.body);
}

test "glob_files regular-file root follows active basename behavior inside ignored directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const ignored_file = try writeTempFile(alloc, &tmp, "node_modules/pkg/file.zig", "ignored\n");
    defer alloc.free(ignored_file);

    var result = try dispatchGlobFiles(alloc, workspace, "*.zig", ignored_file);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for *.zig\n - node_modules/pkg/file.zig\n", result.body);
}

test "glob_files explicit ignored directory root follows active behavior" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const ignored_file = try writeTempFile(alloc, &tmp, "node_modules/pkg/file.zig", "ignored\n");
    defer alloc.free(ignored_file);

    var result = try dispatchGlobFiles(alloc, workspace, "**/*.zig", "node_modules");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for **/*.zig\n - node_modules/pkg/file.zig\n", result.body);
}

test "glob_files outside a repository skips target by default unless passed explicitly" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    alloc.free(try writeTempFile(alloc, &tmp, "src/lib.rs", "pub fn ok() {}\n"));
    alloc.free(try writeTempFile(alloc, &tmp, "target/debug/gen.rs", "pub fn gen() {}\n"));

    var whole = try dispatchGlobFiles(alloc, workspace, "**/*.rs", null);
    defer whole.deinit(alloc);
    try std.testing.expectEqual(.success, whole.status);
    try std.testing.expectEqualStrings(
        "[glob] 1 matches for **/*.rs\n - src/lib.rs\n... skipped 1 entry named target outside a git repository; pass path to search one\n",
        whole.body,
    );

    var explicit = try dispatchGlobFiles(alloc, workspace, "**/*.rs", "target");
    defer explicit.deinit(alloc);
    try std.testing.expectEqual(.success, explicit.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for **/*.rs\n - target/debug/gen.rs\n", explicit.body);
}

test "glob_files outside a repository names the entries it skipped by name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    // The temporary folder sits below an ignored path, so the skipped names
    // apply as they do outside a repository.
    for ([_][]const u8{ "src/app.py", "build/config.py", "dist/old.py", "coverage/c.py" }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "MAX_RETRIES = 3\n"));
    }
    const note = "... skipped 3 entries named build, coverage, dist outside a git repository; pass path to search one\n";

    var whole = try dispatchGlobFiles(alloc, workspace, "**/*.py", null);
    defer whole.deinit(alloc);
    try std.testing.expectEqual(.success, whole.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for **/*.py\n - src/app.py\n" ++ note, whole.body);

    var count = try dispatchGlobFilesRaw(alloc, workspace, "{\"pattern\":\"**/*.py\",\"mode\":\"count\"}");
    defer count.deinit(alloc);
    try std.testing.expectEqualStrings("[glob] count 1 matches for **/*.py\n" ++ note, count.body);

    var none = try dispatchGlobFiles(alloc, workspace, "**/*.txt", null);
    defer none.deinit(alloc);
    try std.testing.expectEqualStrings("[glob] no matches for **/*.txt\n" ++ note, none.body);

    var inside = try dispatchGlobFiles(alloc, workspace, "**/*.py", "build");
    defer inside.deinit(alloc);
    try std.testing.expectEqualStrings("[glob] 1 matches for **/*.py\n - build/config.py\n", inside.body);

    var static_base = try dispatchGlobFiles(alloc, workspace, "dist/*.py", null);
    defer static_base.deinit(alloc);
    try std.testing.expectEqualStrings("[glob] 1 matches for dist/*.py\n - dist/old.py\n", static_base.body);
}

test "glob_files resolver error for missing path returns failure result" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var result = try dispatchGlobFiles(alloc, workspace, "*.zig", "missing");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expectEqualStrings("Unable to resolve glob search root: missing (FileNotFound)", result.body);
}

test "glob_files encodes control bytes in search root resolution failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var missing_result = try dispatchGlobFiles(alloc, workspace, "*.zig", "bad\x1b[31m\x07\nmissing");
    defer missing_result.deinit(alloc);
    try std.testing.expectEqual(.failure, missing_result.status);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, missing_result.body, '\n') == null);
    try std.testing.expectEqualStrings(
        "Unable to resolve glob search root: bad&#x1b;[31m&#x07;&#x0a;missing (FileNotFound)",
        missing_result.body,
    );

    try tmp.dir.createDirPath(io_mod.getIo(), "escape");
    try tmp.dir.createDirPath(io_mod.getIo(), "bad\x1b[31m\x07\ndir");
    var outside_result = try dispatchGlobFiles(alloc, workspace, "../escape/*.zig", "bad\x1b[31m\x07\ndir");
    defer outside_result.deinit(alloc);
    try std.testing.expectEqual(.failure, outside_result.status);
    try std.testing.expect(std.mem.findScalar(u8, outside_result.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, outside_result.body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, outside_result.body, '\n') == null);
    try std.testing.expectEqualStrings(
        "Unable to resolve glob pattern base: ../escape under bad&#x1b;[31m&#x07;&#x0a;dir (PathOutsideWorkspace)",
        outside_result.body,
    );
}

test "glob_files keeps plain paths unchanged in search root resolution failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    try tmp.dir.createDirPath(io_mod.getIo(), "escape");
    try tmp.dir.createDirPath(io_mod.getIo(), "plain_dir");
    var outside_result = try dispatchGlobFiles(alloc, workspace, "../escape/*.zig", "plain_dir");
    defer outside_result.deinit(alloc);
    try std.testing.expectEqual(.failure, outside_result.status);
    try std.testing.expectEqualStrings(
        "Unable to resolve glob pattern base: ../escape under plain_dir (PathOutsideWorkspace)",
        outside_result.body,
    );
}

test "glob_files closes lexical existence oracle and attributes static base failures" {
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-glob-oracle-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {
        // Best-effort temp cleanup after the test finishes (RULES S6).
    };

    const workspace_dir = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace_dir);
    const external_dir = try std.Io.Dir.path.join(alloc, &.{ root, "external" });
    defer alloc.free(external_dir);
    const plain_dir = try std.Io.Dir.path.join(alloc, &.{ workspace_dir, "plain_dir" });
    defer alloc.free(plain_dir);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), plain_dir);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), external_dir);

    const workspace = try io_mod.realpathAlloc(alloc, workspace_dir);
    defer alloc.free(workspace);
    const external = try io_mod.realpathAlloc(alloc, external_dir);
    defer alloc.free(external);
    const external_file = try std.Io.Dir.path.join(alloc, &.{ external, "outside.txt" });
    defer alloc.free(external_file);
    {
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), external_file, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "outside\n");
    }

    const missing_abs = try std.Io.Dir.path.join(alloc, &.{ root, "missing-outside" });
    defer alloc.free(missing_abs);
    const leading_space_missing = try alloc.print(" {s}", .{missing_abs});
    defer alloc.free(leading_space_missing);
    const sibling_prefix = try alloc.print("{s}-evil", .{workspace});
    defer alloc.free(sibling_prefix);

    const external_file_child = try std.Io.Dir.path.join(alloc, &.{ external_file, "child" });
    defer alloc.free(external_file_child);

    const outside_bases = [_][]const u8{
        external,
        external_file,
        external_file_child,
        "/nonexistent_xyz_oracle",
        missing_abs,
        "../missing",
        leading_space_missing,
        sibling_prefix,
    };
    for (outside_bases) |base| {
        const pattern = try alloc.print("{s}/*.txt", .{base});
        defer alloc.free(pattern);
        var result = try dispatchGlobFiles(alloc, workspace, pattern, ".");
        defer result.deinit(alloc);

        try std.testing.expectEqual(.failure, result.status);
        const expected = try alloc.print("Unable to resolve glob pattern base: {s} under . (PathOutsideWorkspace)", .{base});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, result.body);
    }

    var missing_inside = try dispatchGlobFiles(alloc, workspace, "missing/*.txt", ".");
    defer missing_inside.deinit(alloc);
    try std.testing.expectEqual(.success, missing_inside.status);
    try std.testing.expectEqualStrings("[glob] no matches for missing/*.txt\n", missing_inside.body);

    var blank_base = try dispatchGlobFiles(alloc, workspace, "   /*.txt", ".");
    defer blank_base.deinit(alloc);
    try std.testing.expectEqual(.failure, blank_base.status);
    try std.testing.expectEqualStrings("Unable to resolve glob pattern base:     under . (InvalidPath)", blank_base.body);

    var encoded = try dispatchGlobFiles(alloc, workspace, "../bad\x1b\nescape/*.zig", "plain_dir");
    defer encoded.deinit(alloc);
    try std.testing.expectEqual(.failure, encoded.status);
    try std.testing.expect(std.mem.findScalar(u8, encoded.body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.body, '\n') == null);
    try std.testing.expect(std.mem.find(u8, encoded.body, "&amp;#x1b;") == null);
    try std.testing.expectEqualStrings(
        "Unable to resolve glob pattern base: ../bad&#x1b;&#x0a;escape under plain_dir (PathOutsideWorkspace)",
        encoded.body,
    );

    const inside_abs_pattern = try alloc.print("{s}/*.txt", .{external});
    defer alloc.free(inside_abs_pattern);
    const expected_ok = try alloc.print("[glob] 1 matches for {s}\n - {s}\n", .{ inside_abs_pattern, external_file });
    defer alloc.free(expected_ok);

    var approved_external = try dispatchGlobFiles(alloc, workspace, inside_abs_pattern, external);
    defer approved_external.deinit(alloc);
    try std.testing.expectEqual(.success, approved_external.status);
    try std.testing.expectEqualStrings(expected_ok, approved_external.body);

    var approved_root = try dispatchGlobFiles(alloc, workspace, inside_abs_pattern, "/");
    defer approved_root.deinit(alloc);
    try std.testing.expectEqual(.success, approved_root.status);
    try std.testing.expectEqualStrings(expected_ok, approved_root.body);
}

test "glob_files does not double-trim static base whitespace after lexical normalization" {
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-glob-trim-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {
        // Best-effort temp cleanup after the test finishes (RULES S6).
    };

    const ws_dir = try std.Io.Dir.path.join(alloc, &.{ root, "ws" });
    defer alloc.free(ws_dir);
    const sub_dir = try std.Io.Dir.path.join(alloc, &.{ ws_dir, "sub" });
    defer alloc.free(sub_dir);
    const space_dir = try std.Io.Dir.path.join(alloc, &.{ root, "dir " });
    defer alloc.free(space_dir);
    const sibling_dir = try std.Io.Dir.path.join(alloc, &.{ root, "dir" });
    defer alloc.free(sibling_dir);
    for ([_][]const u8{ sub_dir, space_dir, sibling_dir }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), dir);
    }

    const ws = try io_mod.realpathAlloc(alloc, ws_dir);
    defer alloc.free(ws);
    const ws_space = try io_mod.realpathAlloc(alloc, space_dir);
    defer alloc.free(ws_space);
    const ws_sibling = try io_mod.realpathAlloc(alloc, sibling_dir);
    defer alloc.free(ws_sibling);

    const files = [_][]const u8{
        try std.Io.Dir.path.join(alloc, &.{ ws, "root.txt" }),
        try std.Io.Dir.path.join(alloc, &.{ ws, "sub", "in_sub.txt" }),
        try std.Io.Dir.path.join(alloc, &.{ ws_space, "inside.txt" }),
        try std.Io.Dir.path.join(alloc, &.{ ws_sibling, "sibling.txt" }),
    };
    defer for (files) |path| alloc.free(path);
    for (files) |path| {
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "ok\n");
    }

    var trailing_space = try dispatchGlobFiles(alloc, ws, "sub //*.txt", ".");
    defer trailing_space.deinit(alloc);
    try std.testing.expectEqual(.success, trailing_space.status);
    try std.testing.expectEqualStrings("[glob] no matches for sub //*.txt\n", trailing_space.body);

    var space_segment = try dispatchGlobFiles(alloc, ws, "./ /./*.txt", ".");
    defer space_segment.deinit(alloc);
    try std.testing.expectEqual(.success, space_segment.status);
    try std.testing.expectEqualStrings("[glob] no matches for ./ /./*.txt\n", space_segment.body);

    var root_with_space = try dispatchGlobFiles(alloc, ws_space, "a/../*.txt", ".");
    defer root_with_space.deinit(alloc);
    try std.testing.expectEqual(.success, root_with_space.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for a/../*.txt\n - inside.txt\n", root_with_space.body);
}

test "glob_files accepts absolute static base inside symlinked requested root" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-glob-symlink-root-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {
        // Best-effort temp cleanup after the test finishes (RULES S6).
    };

    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const real_root = try io_mod.realpathAlloc(alloc, root);
    defer alloc.free(real_root);

    const workspace = try std.Io.Dir.path.join(alloc, &.{ real_root, "workspace" });
    defer alloc.free(workspace);
    const real_ws = try std.Io.Dir.path.join(alloc, &.{ real_root, "real_ws" });
    defer alloc.free(real_ws);
    const outside_dir = try std.Io.Dir.path.join(alloc, &.{ real_root, "outside" });
    defer alloc.free(outside_dir);
    for ([_][]const u8{ workspace, real_ws, outside_dir }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), dir);
    }

    const a_txt = try std.Io.Dir.path.join(alloc, &.{ real_ws, "a.txt" });
    defer alloc.free(a_txt);
    {
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), a_txt, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "a\n");
    }

    const link_ws = try std.Io.Dir.path.join(alloc, &.{ real_root, "link_ws" });
    defer alloc.free(link_ws);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), real_ws, link_ws, .{ .is_directory = true });

    const escape_link = try std.Io.Dir.path.join(alloc, &.{ real_ws, "escape" });
    defer alloc.free(escape_link);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), outside_dir, escape_link, .{ .is_directory = true });

    const inside_pattern = try alloc.print("{s}/*.txt", .{link_ws});
    defer alloc.free(inside_pattern);
    const expected_ok = try alloc.print("[glob] 1 matches for {s}\n - {s}\n", .{ inside_pattern, a_txt });
    defer alloc.free(expected_ok);

    var via_path = try dispatchGlobFiles(alloc, workspace, inside_pattern, link_ws);
    defer via_path.deinit(alloc);
    try std.testing.expectEqual(.success, via_path.status);
    try std.testing.expectEqualStrings(expected_ok, via_path.body);

    var via_canonical_ws = try dispatchGlobFiles(alloc, real_ws, inside_pattern, link_ws);
    defer via_canonical_ws.deinit(alloc);
    try std.testing.expectEqual(.success, via_canonical_ws.status);
    const expected_canonical = try alloc.print("[glob] 1 matches for {s}\n - a.txt\n", .{inside_pattern});
    defer alloc.free(expected_canonical);
    try std.testing.expectEqualStrings(expected_canonical, via_canonical_ws.body);

    var via_omitted_path = try dispatchGlobFiles(alloc, real_ws, inside_pattern, null);
    defer via_omitted_path.deinit(alloc);
    try std.testing.expectEqual(.success, via_omitted_path.status);
    try std.testing.expectEqualStrings(expected_canonical, via_omitted_path.body);

    var via_dot_path = try dispatchGlobFiles(alloc, real_ws, inside_pattern, ".");
    defer via_dot_path.deinit(alloc);
    try std.testing.expectEqual(.success, via_dot_path.status);
    try std.testing.expectEqualStrings(expected_canonical, via_dot_path.body);

    var via_rel_link = try dispatchGlobFiles(alloc, real_root, inside_pattern, "link_ws");
    defer via_rel_link.deinit(alloc);
    try std.testing.expectEqual(.success, via_rel_link.status);
    const expected_rel = try alloc.print("[glob] 1 matches for {s}\n - real_ws/a.txt\n", .{inside_pattern});
    defer alloc.free(expected_rel);
    try std.testing.expectEqualStrings(expected_rel, via_rel_link.body);

    const missing_escape = try alloc.print("{s}/../missing/*.txt", .{link_ws});
    defer alloc.free(missing_escape);
    var missing_result = try dispatchGlobFiles(alloc, workspace, missing_escape, link_ws);
    defer missing_result.deinit(alloc);
    try std.testing.expectEqual(.failure, missing_result.status);
    try std.testing.expect(std.mem.find(u8, missing_result.body, "PathOutsideWorkspace") != null);

    var rel_escape = try dispatchGlobFiles(alloc, workspace, "../missing/*.txt", link_ws);
    defer rel_escape.deinit(alloc);
    try std.testing.expectEqual(.failure, rel_escape.status);
    try std.testing.expect(std.mem.find(u8, rel_escape.body, "PathOutsideWorkspace") != null);

    const symlink_escape = try alloc.print("{s}/escape/*.txt", .{link_ws});
    defer alloc.free(symlink_escape);
    var symlink_escape_result = try dispatchGlobFiles(alloc, workspace, symlink_escape, link_ws);
    defer symlink_escape_result.deinit(alloc);
    try std.testing.expectEqual(.failure, symlink_escape_result.status);
    try std.testing.expect(std.mem.find(u8, symlink_escape_result.body, "PathOutsideWorkspace") != null);
}

test "glob_files reports normalized workspace-relative path for blocked static base" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-glob-blocked-base-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {
        // Best-effort temp cleanup after the test finishes (RULES S6).
    };

    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const real_root = try io_mod.realpathAlloc(alloc, root);
    defer alloc.free(real_root);
    const workspace = try std.Io.Dir.path.join(alloc, &.{ real_root, "ws" });
    defer alloc.free(workspace);
    const link_ws = try std.Io.Dir.path.join(alloc, &.{ real_root, "link_ws" });
    defer alloc.free(link_ws);
    const outside_blocked = try std.Io.Dir.path.join(alloc, &.{ real_root, "outside_blocked" });
    defer alloc.free(outside_blocked);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), workspace);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), outside_blocked);
    try std.Io.Dir.cwd().symLink(io_mod.getIo(), workspace, link_ws, .{ .is_directory = true });

    const blocked = try std.Io.Dir.path.join(alloc, &.{ workspace, "blocked" });
    defer alloc.free(blocked);
    const sub_blocked = try std.Io.Dir.path.join(alloc, &.{ workspace, "sub", "blocked" });
    defer alloc.free(sub_blocked);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), blocked);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), sub_blocked);

    std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0), .{}) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0o700), .{}) catch {
        // Best-effort permission restore so deleteTree can clean up (RULES S6).
    };
    std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), sub_blocked, std.Io.File.Permissions.fromMode(0), .{}) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), sub_blocked, std.Io.File.Permissions.fromMode(0o700), .{}) catch {
        // Best-effort permission restore so deleteTree can clean up (RULES S6).
    };

    if (std.Io.Dir.openDirAbsolute(io_mod.getIo(), blocked, .{ .iterate = true })) |dir| {
        var opened = dir;
        opened.close(io_mod.getIo());
        return error.SkipZigTest;
    } else |err| {
        if (!tool_result_errors.isFilesystemAccessDenied(err)) return err;
    }

    std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), outside_blocked, std.Io.File.Permissions.fromMode(0), .{}) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), outside_blocked, std.Io.File.Permissions.fromMode(0o700), .{}) catch {
        // Best-effort permission restore so deleteTree can clean up (RULES S6).
    };

    const link_blocked_pattern = try alloc.print("{s}/blocked/*.zig", .{link_ws});
    defer alloc.free(link_blocked_pattern);
    const cases = [_]struct { path: []const u8, pattern: []const u8, expected_path: []const u8 }{
        .{ .path = ".", .pattern = "blocked/*.zig", .expected_path = "blocked" },
        .{ .path = "sub", .pattern = "blocked/*.zig", .expected_path = "sub/blocked" },
        .{ .path = "sub", .pattern = "a/../a/../blocked/*.zig", .expected_path = "sub/blocked" },
        .{ .path = link_ws, .pattern = link_blocked_pattern, .expected_path = "blocked" },
        .{ .path = ".", .pattern = link_blocked_pattern, .expected_path = "blocked" },
        .{ .path = ".", .pattern = "blocked/nested/*.zig", .expected_path = "blocked/nested" },
    };
    for (cases) |case| {
        var denied = try dispatchGlobFiles(alloc, workspace, case.pattern, case.path);
        defer denied.deinit(alloc);
        try std.testing.expectEqual(.failure, denied.status);
        try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(denied.body));
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, denied.body, .{});
        defer parsed.deinit();
        const details = parsed.value.object.get("error").?.object.get("details").?.object;
        try std.testing.expectEqualStrings("AccessDenied", details.get("error").?.string);
        try std.testing.expectEqualStrings(case.expected_path, details.get("path").?.string);
    }

    const outside_blocked_pattern = try alloc.print("{s}/nested/*.zig", .{outside_blocked});
    defer alloc.free(outside_blocked_pattern);
    const link_nested_pattern = try alloc.print("{s}/blocked/nested/*.zig", .{link_ws});
    defer alloc.free(link_nested_pattern);
    for ([_][]const u8{ outside_blocked_pattern, link_nested_pattern }) |pattern| {
        var outside_denied = try dispatchGlobFiles(alloc, workspace, pattern, ".");
        defer outside_denied.deinit(alloc);
        try std.testing.expectEqual(.failure, outside_denied.status);
        try std.testing.expect(std.mem.find(u8, outside_denied.body, "PathOutsideWorkspace") != null);
        try std.testing.expect(!tool_result_errors.isToolExecutionFailedOutput(outside_denied.body));
    }
}

test "glob_files caps oversized static base previews on a UTF-8 boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const limit = glob_pattern.max_pattern_bytes;
    const prefix = "../";
    const emoji = "\xf0\x9f\x98\x80";
    // Place a 4-byte emoji starting 2 bytes before the ellipsis cut point (limit - 3)
    // so naive byte slicing would split the UTF-8 code point.
    const pad_len = limit - 3 - prefix.len - 2;
    var pattern_buf: std.Io.Writer.Allocating = .init(alloc);
    defer pattern_buf.deinit();
    try pattern_buf.writer.writeAll(prefix);
    try pattern_buf.writer.splatByteAll('a', pad_len);
    try pattern_buf.writer.writeAll(emoji);
    try pattern_buf.writer.splatByteAll('b', 128);
    try pattern_buf.writer.writeAll("/*.txt");

    var result = try dispatchGlobFiles(alloc, workspace, pattern_buf.written(), ".");
    defer result.deinit(alloc);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.body));
    try std.testing.expect(std.mem.find(u8, result.body, "PathOutsideWorkspace") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "... under . (PathOutsideWorkspace)") != null);
    try std.testing.expect(std.mem.find(u8, result.body, emoji) == null);
    try std.testing.expect(result.body.len <= limit + 128);
}

fn failingListFiles(_: Allocator, _: Allocator, _: []const u8, _: []const u8, _: tool_files.Options) tool_files.Error!tool_files.Listing {
    return error.FileNotFound;
}

test "glob_files encodes control bytes and quotes in candidate discovery failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    try tmp.dir.createDirPath(io_mod.getIo(), "bad\x1b[31m\x07\n\"dir");
    var input = Input{
        .pattern = try alloc.dupe(u8, "*.zig"),
        .path = try alloc.dupe(u8, "bad\x1b[31m\x07\n\"dir"),
    };
    defer input.deinit(alloc);

    const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
    var result = try callWithList(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    }, erased, .{}, failingListFiles);
    defer result.deinit(alloc);

    const body = switch (result) {
        .failure => |body| body,
        else => return error.TestExpectedFailure,
    };
    try std.testing.expect(std.mem.startsWith(u8, body, "Unable to discover glob candidates: "));
    try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, body, '"') == null);
    try std.testing.expect(std.mem.find(u8, body, "bad&#x1b;[31m&#x07;&#x0a;&quot;dir (FileNotFound)") != null);
}

test "glob_files permission denied directory returns structured recovery" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const root = try alloc.print("/tmp/fx-glob-files-access-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {};
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const workspace = try io_mod.realpathAlloc(alloc, root);
    defer alloc.free(workspace);
    const blocked = try std.Io.Dir.path.join(alloc, &.{ workspace, "blocked" });
    defer alloc.free(blocked);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), blocked);

    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();
    std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0), .{}) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0o700), .{}) catch {};

    var result = try dispatchGlobFiles(alloc, workspace, "**/*.zig", blocked);
    defer result.deinit(alloc);

    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(result.body));
    try std.testing.expect(std.mem.find(u8, result.body, "\"tool_name\":\"glob_files\"") != null);
    try std.testing.expect(std.mem.find(u8, result.body, blocked) != null);
    try std.testing.expect(std.mem.find(u8, result.body, "AccessDenied") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "symlink") != null);
}

test "glob_files formats zero, one, and multiple results" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const one_path = try writeTempFileWithMtime(alloc, &tmp, "one.txt", "one\n", 1_000_000_000);
    defer alloc.free(one_path);
    const two_path = try writeTempFileWithMtime(alloc, &tmp, "two.txt", "two\n", 2_000_000_000);
    defer alloc.free(two_path);

    var zero = try dispatchGlobFiles(alloc, workspace, "*.zig", null);
    defer zero.deinit(alloc);
    try std.testing.expectEqual(.success, zero.status);
    try std.testing.expectEqualStrings("[glob] no matches for *.zig\n", zero.body);

    var one = try dispatchGlobFiles(alloc, workspace, "one.txt", null);
    defer one.deinit(alloc);
    try std.testing.expectEqual(.success, one.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for one.txt\n - one.txt\n", one.body);

    var multiple = try dispatchGlobFiles(alloc, workspace, "*.txt", null);
    defer multiple.deinit(alloc);
    try std.testing.expectEqual(.success, multiple.status);
    try std.testing.expect(std.mem.startsWith(u8, multiple.body, "[glob] 2 matches for *.txt\n"));
    try std.testing.expect(std.mem.find(u8, multiple.body, " - one.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, multiple.body, " - two.txt\n") != null);
}

test "glob_files truncates output to active max list entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try createNumberedFiles(&tmp, 150);

    const result = try dispatchGlobFiles(alloc, workspace, "**/*.txt", null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.startsWith(u8, result.body, "[glob] 100 matches for **/*.txt (showing 1-100 of 150)\n"));
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, countEmittedResultLines(result.body));
    const expected_tail = try std.testing.allocator.print(
        "... truncated to first {d} matches\n",
        .{tool_dispatch.default_max_list_entries},
    );
    defer std.testing.allocator.free(expected_tail);
    try std.testing.expect(std.mem.find(u8, result.body, expected_tail) != null);
}

test "glob_files count mode reports exact matches without rendering entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try createNumberedFiles(&tmp, 150);

    var result = try dispatchGlobFilesRaw(alloc, workspace, "{\"pattern\":\"**/*.txt\",\"mode\":\"count\"}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[glob] count 150 matches for **/*.txt\n", result.body);
    try std.testing.expectEqual(@as(usize, 0), countEmittedResultLines(result.body));
}

test "glob_files formatter uses active truncation wording" {
    const alloc = std.testing.allocator;
    const matches = [_][]const u8{ "a.txt", "b.txt" };
    const body = try formatMatches(alloc, "*.txt", &matches, 5, .{}, 2);
    defer alloc.free(body);

    try std.testing.expectEqualStrings("[glob] 2 matches for *.txt (showing 1-2 of 5)\n - a.txt\n - b.txt\n... truncated to first 2 matches\n", body);
}

test "glob_files reports total matches when truncated and guards exact and zero caps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |name| {
        const path = try writeTempFile(alloc, &tmp, name, "x\n");
        alloc.free(path);
    }

    const registry = tool_dispatch.Registry{ .tools = &.{glob_files_dispatch_tool} };
    const txt_args = "{\"pattern\":\"*.txt\"}";

    const truncated = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 2,
    }, registry, .{ .id = "call_1", .name = "glob_files", .arguments_json = txt_args });
    defer truncated.deinit(alloc);
    try std.testing.expectEqual(.success, truncated.status);
    try std.testing.expectEqualStrings(
        "[glob] 2 matches for *.txt (showing 1-2 of 3)\n - a.txt\n - b.txt\n... truncated to first 2 matches\n",
        truncated.body,
    );

    const exact = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 3,
    }, registry, .{ .id = "call_1", .name = "glob_files", .arguments_json = txt_args });
    defer exact.deinit(alloc);
    try std.testing.expectEqual(.success, exact.status);
    try std.testing.expectEqualStrings(
        "[glob] 3 matches for *.txt\n - a.txt\n - b.txt\n - c.txt\n",
        exact.body,
    );

    const zero_cap = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 0,
    }, registry, .{ .id = "call_1", .name = "glob_files", .arguments_json = txt_args });
    defer zero_cap.deinit(alloc);
    try std.testing.expectEqual(.success, zero_cap.status);
    try std.testing.expectEqualStrings(
        "[glob] 0 matches for *.txt (showing 0 of 3)\n... truncated to first 0 matches\n",
        zero_cap.body,
    );

    const zero_cap_empty = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 0,
    }, registry, .{
        .id = "call_1",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*.zig\"}",
    });
    defer zero_cap_empty.deinit(alloc);
    try std.testing.expectEqual(.success, zero_cap_empty.status);
    try std.testing.expectEqualStrings("[glob] no matches for *.zig\n", zero_cap_empty.body);
}

test "glob_files pattern filter applies before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const b1 = try writeTempFile(alloc, &tmp, "aaa/blob1.bin", "x\n");
    defer alloc.free(b1);
    const b2 = try writeTempFile(alloc, &tmp, "aaa/blob2.bin", "x\n");
    defer alloc.free(b2);
    const target = try writeTempFile(alloc, &tmp, "zzz/log.jsonl", "x\n");
    defer alloc.free(target);

    var input = Input{
        .pattern = try alloc.dupe(u8, "log.jsonl"),
        .path = try alloc.dupe(u8, "."),
    };
    defer input.deinit(alloc);

    const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
    var result = try callWithWorkspaceOptions(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    }, erased, .{
        .candidate_cap = 1,
    });
    defer result.deinit(alloc);

    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => |body| try std.testing.expectEqualStrings("[glob] 1 matches for log.jsonl\n - zzz/log.jsonl\n", body),
        .failure => try std.testing.expect(false),
    }

    const cases_uncapped = [_]struct { pattern: []const u8, mode: OutputMode, want: []const u8 }{
        .{ .pattern = "log.jsonl", .mode = .count, .want = "[glob] count 1 matches for log.jsonl\n" },
    };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    };
    const runCase = struct {
        fn run(allocator: Allocator, dispatch_ctx: tool_dispatch.DispatchContext, pattern: []const u8, mode: OutputMode, want: []const u8) !void {
            const owned_pattern = try allocator.dupe(u8, pattern);
            errdefer allocator.free(owned_pattern);
            const owned_path = try allocator.dupe(u8, ".");
            var case_input: Input = .{ .pattern = owned_pattern, .path = owned_path, .mode = mode };
            defer case_input.deinit(allocator);
            var case_res = try callWithWorkspaceOptions(dispatch_ctx, .{ .ptr = &case_input, .deinit_fn = noopInputDeinit }, .{ .candidate_cap = 1 });
            defer case_res.deinit(allocator);
            switch (case_res) {
                .rich => return error.TestUnexpectedRichResult,
                .success => |body| try std.testing.expectEqualStrings(want, body),
                .failure => try std.testing.expect(false),
            }
        }
    }.run;
    for (cases_uncapped) |case| try runCase(alloc, ctx, case.pattern, case.mode, case.want);

    // Matching files exceeding the cap still trigger the cap, while slash-containing
    // patterns (both with a static base and a wildcard prefix) stay uncapped.
    const extra = try writeTempFile(alloc, &tmp, "mmm/log.jsonl", "x\n");
    defer alloc.free(extra);
    const cases_after = [_]struct { pattern: []const u8, mode: OutputMode, want: []const u8 }{
        .{ .pattern = "log.jsonl", .mode = .matches, .want = "[glob] 1 matches for log.jsonl\n - mmm/log.jsonl\n... candidate list may be incomplete; candidate cap 1 reached before all files were discovered\n" },
        .{ .pattern = "log.jsonl", .mode = .count, .want = "[glob] count 1 matches for log.jsonl\n... candidate list may be incomplete; candidate cap 1 reached before all files were discovered\n" },
        .{ .pattern = "zzz/*.jsonl", .mode = .matches, .want = "[glob] 1 matches for zzz/*.jsonl\n - zzz/log.jsonl\n" },
        .{ .pattern = "z*/*.jsonl", .mode = .matches, .want = "[glob] 1 matches for z*/*.jsonl\n - zzz/log.jsonl\n" },
    };
    for (cases_after) |case| try runCase(alloc, ctx, case.pattern, case.mode, case.want);
}

test "glob_files path narrowing applies before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const outside = try writeTempFile(alloc, &tmp, "aaa/outside.txt", "outside\n");
    defer alloc.free(outside);
    const target = try writeTempFile(alloc, &tmp, "src/core/workspace/target.zig", "target\n");
    defer alloc.free(target);

    var input = Input{
        .pattern = try alloc.dupe(u8, "target.zig"),
        .path = try alloc.dupe(u8, "src/core/workspace"),
    };
    defer input.deinit(alloc);

    const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
    var result = try callWithWorkspaceOptions(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    }, erased, .{
        .candidate_cap = 1,
    });
    defer result.deinit(alloc);

    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => |body| try std.testing.expectEqualStrings("[glob] 1 matches for target.zig\n - src/core/workspace/target.zig\n", body),
        .failure => try std.testing.expect(false),
    }
}

test "glob_files extracts static base before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const outside = try writeTempFile(alloc, &tmp, "aaa/outside.zig", "outside\n");
    defer alloc.free(outside);
    const target = try writeTempFile(alloc, &tmp, "src/tools/target.zig", "target\n");
    defer alloc.free(target);

    var input = Input{
        .pattern = try alloc.dupe(u8, "src/tools/**/*.zig"),
        .path = try alloc.dupe(u8, "."),
    };
    defer input.deinit(alloc);

    const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
    var result = try callWithWorkspaceOptions(.{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    }, erased, .{
        .candidate_cap = 1,
    });
    defer result.deinit(alloc);

    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => |body| try std.testing.expectEqualStrings("[glob] 1 matches for src/tools/**/*.zig\n - src/tools/target.zig\n", body),
        .failure => try std.testing.expect(false),
    }
}

test "glob_files prunes recursion by pattern depth before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    for ([_][]const u8{
        "aaa/b/c/d/e/f0.zig",
        "aaa/b/c/d/e/f1.zig",
        "aaa/b/c/d/e/f2.zig",
        "aaa/b/c/d/e/f3.zig",
        "aaa/b/c/d/e/f4.zig",
        "dev/fx/build.zig",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 10,
    };

    for ([_]struct { pattern: []const u8, mode: OutputMode, want: []const u8 }{
        .{ .pattern = "*/fx*/build.zig", .mode = .matches, .want = "[glob] 1 matches for */fx*/build.zig\n - dev/fx/build.zig\n" },
        .{ .pattern = "./*/fx*/build.zig", .mode = .matches, .want = "[glob] 1 matches for ./*/fx*/build.zig\n - dev/fx/build.zig\n" },
        .{ .pattern = "*/fx*/build.zig", .mode = .count, .want = "[glob] count 1 matches for */fx*/build.zig\n" },
    }) |case| {
        const owned_pattern = try alloc.dupe(u8, case.pattern);
        const owned_path = alloc.dupe(u8, ".") catch |err| {
            alloc.free(owned_pattern);
            return err;
        };
        var input: Input = .{ .pattern = owned_pattern, .path = owned_path, .mode = case.mode };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithWorkspaceOptions(ctx, erased, .{ .candidate_cap = 2 });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expectEqualStrings(case.want, body),
            else => return error.TestUnexpectedResult,
        }
    }

    // Static-base narrowing computes max_depth relative to the narrowed root.
    for ([_][]const u8{ "dev/aaa/b/c/d0.zig", "dev/aaa/b/c/d1.zig", "dev/aaa/b/c/d2.zig" }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }
    {
        const owned_pattern = try alloc.dupe(u8, "dev/*/build.zig");
        const owned_path = alloc.dupe(u8, ".") catch |err| {
            alloc.free(owned_pattern);
            return err;
        };
        var input: Input = .{ .pattern = owned_pattern, .path = owned_path };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithWorkspaceOptions(ctx, erased, .{ .candidate_cap = 2 });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expectEqualStrings("[glob] 1 matches for dev/*/build.zig\n - dev/fx/build.zig\n", body),
            else => return error.TestUnexpectedResult,
        }
    }

    // Recursive `**` and slash-free patterns remain unbounded.
    for ([_][]const u8{ "**/*.zig", "*.zig" }) |pattern| {
        var result = try dispatchGlobFiles(alloc, workspace, pattern, ".");
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "aaa/b/c/d/e/f0.zig") != null);
        try std.testing.expect(std.mem.find(u8, result.body, "dev/fx/build.zig") != null);
    }

    // Caller-supplied `max_depth` in `list_options` is preserved.
    {
        const owned_pattern = try alloc.dupe(u8, "*.zig");
        const owned_path = alloc.dupe(u8, ".") catch |err| {
            alloc.free(owned_pattern);
            return err;
        };
        var input: Input = .{ .pattern = owned_pattern, .path = owned_path };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithWorkspaceOptions(ctx, erased, .{ .max_depth = 3 });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expectEqualStrings("[glob] 1 matches for *.zig\n - dev/fx/build.zig\n", body),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "glob_files anchors patterns after static base extraction" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    for ([_][]const u8{
        "top.go",
        "sub/nested.go",
        "dir/a",
        "dir/b",
        "dir/c",
        "dir/file.ext",
        "dir/top.ext",
        "dir/top.go",
        "dir/top.yml",
        "dir/aaa/a",
        "dir/aaa/b",
        "dir/aaa/c",
        "dir/aaa/file.ext",
        "dir/aaa/nested.ext",
        "dir/aaa/nested.go",
        "dir/aaa/sub",
        "dir/sub/nested.ext",
        "dir/sub/nested.yml",
        "dir/sub/sub",
        "dir/sub/.hidden/a.yml",
        "dir/.hidden/a.yml",
        "dir/.hidden/b.yml",
        "dir/.other/c.yml",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "x\n"));
    }

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .max_list_entries = 50,
    };

    const DepthSpy = struct {
        threadlocal var called: bool = false;
        threadlocal var max_depth: ?usize = null;

        fn list(_: Allocator, _: Allocator, _: []const u8, _: []const u8, options: tool_files.Options) tool_files.Error!tool_files.Listing {
            called = true;
            max_depth = options.max_depth;
            return .{
                .files = &.{},
                .candidate_cap = options.candidate_cap,
                .incomplete = false,
                .cap_reached = false,
                .skipped_overlong = 0,
                .skipped_by_name = .{},
            };
        }
    };

    for ([_]struct {
        pattern: []const u8,
        path: []const u8 = ".",
        mode: OutputMode = .matches,
        candidate_cap: usize = tool_files.default_candidate_cap,
        want: []const u8,
    }{
        .{
            .pattern = "dir/*",
            .candidate_cap = 7,
            .want = "[glob] 7 matches for dir/*\n - dir/a\n - dir/b\n - dir/c\n - dir/file.ext\n - dir/top.ext\n - dir/top.go\n - dir/top.yml\n",
        },
        .{
            .pattern = "dir/*.ext",
            .candidate_cap = 2,
            .want = "[glob] 2 matches for dir/*.ext\n - dir/file.ext\n - dir/top.ext\n",
        },
        .{
            .pattern = "dir/*.ext",
            .mode = .count,
            .candidate_cap = 2,
            .want = "[glob] count 2 matches for dir/*.ext\n",
        },
        .{
            .pattern = "dir/file.ext",
            .candidate_cap = 1,
            .want = "[glob] 1 matches for dir/file.ext\n - dir/file.ext\n",
        },
        .{
            .pattern = "dir/{a,b}",
            .candidate_cap = 2,
            .want = "[glob] 2 matches for dir/{a,b}\n - dir/a\n - dir/b\n",
        },
        .{
            .pattern = "dir/{.hidden/a.yml,*.yml}",
            .want = "[glob] 2 matches for dir/{.hidden/a.yml,*.yml}\n - dir/.hidden/a.yml\n - dir/top.yml\n",
        },
        .{
            .pattern = "./*.go",
            .candidate_cap = 1,
            .want = "[glob] 1 matches for ./*.go\n - top.go\n",
        },
        .{
            .pattern = "dir/sub/",
            .want = "[glob] no matches for dir/sub/\n",
        },
        .{
            .pattern = "*.go",
            .path = "dir",
            .want = "[glob] 2 matches for *.go\n - dir/aaa/nested.go\n - dir/top.go\n",
        },
    }) |case| {
        const owned_pattern = try alloc.dupe(u8, case.pattern);
        const owned_path = alloc.dupe(u8, case.path) catch |err| {
            alloc.free(owned_pattern);
            return err;
        };
        var input: Input = .{ .pattern = owned_pattern, .path = owned_path, .mode = case.mode };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithWorkspaceOptions(ctx, erased, .{ .candidate_cap = case.candidate_cap });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expectEqualStrings(case.want, body),
            else => return error.TestUnexpectedResult,
        }
    }

    // `dir/**` stays recursive under `dir`.
    {
        var recursive = try dispatchGlobFiles(alloc, workspace, "dir/**", ".");
        defer recursive.deinit(alloc);
        try std.testing.expectEqual(.success, recursive.status);
        try std.testing.expect(std.mem.find(u8, recursive.body, " - dir/a\n") != null);
        try std.testing.expect(std.mem.find(u8, recursive.body, " - dir/aaa/nested.ext\n") != null);
        try std.testing.expect(std.mem.find(u8, recursive.body, " - dir/sub/nested.yml\n") != null);
        try std.testing.expect(std.mem.find(u8, recursive.body, " - top.go\n") == null);
    }

    // Anchoring does not shorten `max_pattern_bytes` for the post-base remainder.
    {
        const boundary = try alloc.alloc(u8, 4 + glob_pattern.max_pattern_bytes);
        defer alloc.free(boundary);
        @memcpy(boundary[0..4], "dir/");
        @memset(boundary[4..], 'a');
        var input: Input = .{
            .pattern = try alloc.dupe(u8, boundary),
            .path = try alloc.dupe(u8, "."),
        };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try call(ctx, erased);
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expect(std.mem.startsWith(u8, body, "[glob] no matches for dir/")),
            else => return error.TestUnexpectedResult,
        }
    }

    // Verify `max_depth` passed into `list_files` after static-base narrowing.
    for ([_]struct { pattern: []const u8, path: []const u8 = ".", want: ?usize }{
        .{ .pattern = "dir/*", .want = 1 },
        .{ .pattern = "dir/*.ext", .want = 1 },
        .{ .pattern = "dir/file.ext", .want = 1 },
        .{ .pattern = "dir/{a,b}", .want = 1 },
        .{ .pattern = "./*.go", .want = 1 },
        .{ .pattern = "dir/sub/", .want = 1 },
        .{ .pattern = "dir/{.hidden/a.yml,*.yml}", .want = 2 },
        .{ .pattern = "dir/**", .want = null },
        .{ .pattern = "*.go", .path = "dir", .want = null },
    }) |case| {
        DepthSpy.called = false;
        DepthSpy.max_depth = null;
        const owned_pattern = try alloc.dupe(u8, case.pattern);
        const owned_path = alloc.dupe(u8, case.path) catch |err| {
            alloc.free(owned_pattern);
            return err;
        };
        var input: Input = .{ .pattern = owned_pattern, .path = owned_path };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithList(ctx, erased, .{}, DepthSpy.list);
        defer result.deinit(alloc);
        try std.testing.expect(DepthSpy.called);
        try std.testing.expectEqual(case.want, DepthSpy.max_depth);
    }

    // Mixed-brace `dir/{a/b,c}` keeps the unslashed `c` branch anchored at depth 1 (max_depth = 2).
    {
        var mixed_tmp = std.testing.tmpDir(.{});
        defer mixed_tmp.cleanup();
        const mixed_workspace = try io_mod.dirRealpathAlloc(alloc, mixed_tmp.dir, ".");
        defer alloc.free(mixed_workspace);
        for ([_][]const u8{
            "dir/a/b",
            "dir/aaa/c",
            "dir/c",
            "dir/sub/a/b",
            "dir/sub/c",
        }) |sub_path| {
            alloc.free(try writeTempFile(alloc, &mixed_tmp, sub_path, "x\n"));
        }
        const mixed_ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = mixed_workspace,
            .max_list_entries = 10,
        };
        var input: Input = .{
            .pattern = try alloc.dupe(u8, "dir/{a/b,c}"),
            .path = try alloc.dupe(u8, "."),
        };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = noopInputDeinit };
        var result = try callWithWorkspaceOptions(mixed_ctx, erased, .{ .candidate_cap = 2 });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| try std.testing.expectEqualStrings(
                "[glob] 2 matches for dir/{a/b,c}\n - dir/a/b\n - dir/c\n",
                body,
            ),
            else => return error.TestUnexpectedResult,
        }

        DepthSpy.called = false;
        DepthSpy.max_depth = null;
        var spy_result = try callWithList(mixed_ctx, erased, .{}, DepthSpy.list);
        defer spy_result.deinit(alloc);
        try std.testing.expect(DepthSpy.called);
        try std.testing.expectEqual(@as(?usize, 2), DepthSpy.max_depth);
    }
}

test "glob_files root git discovery includes untracked files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    try runGitForTest(alloc, workspace, &.{"init"});
    const tracked = try writeTempFile(alloc, &tmp, "tracked.txt", "tracked\n");
    defer alloc.free(tracked);
    try runGitForTest(alloc, workspace, &.{ "add", "tracked.txt" });
    const untracked = try writeTempFile(alloc, &tmp, "untracked-target.txt", "untracked\n");
    defer alloc.free(untracked);

    var result = try dispatchGlobFiles(alloc, workspace, "untracked-*.txt", ".");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("[glob] 1 matches for untracked-*.txt\n - untracked-target.txt\n", result.body);
}

test "glob_files static base extraction handles literal and wildcard patterns" {
    var base = extractStaticGlobBase("src/core/**/*.zig");
    try std.testing.expectEqualStrings("src/core", base.base);
    try std.testing.expectEqualStrings("**/*.zig", base.pattern);

    base = extractStaticGlobBase("src/main.zig");
    try std.testing.expectEqualStrings("src", base.base);
    try std.testing.expectEqualStrings("main.zig", base.pattern);

    base = extractStaticGlobBase("*.zig");
    try std.testing.expectEqualStrings("", base.base);
    try std.testing.expectEqualStrings("*.zig", base.pattern);
}

test "glob_files finds match beyond former traversal cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try createNumberedFiles(&tmp, 2050);
    const late = try writeTempFile(alloc, &tmp, "zzzz/target.zig", "target\n");
    defer alloc.free(late);

    var result = try dispatchGlobFiles(alloc, workspace, "**/*.zig", null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "zzzz/target.zig") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "traversal cap") == null);
}

test "glob_files keeps only its result in the turn's allocator" {
    // fx passes the turn's arena as `allocator`, so a scan left there stays
    // until the turn ends and every search adds another.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try createNumberedFiles(&tmp, 2050);
    const args = try globArgsJson(alloc, "**/file-0001.txt", null);
    defer alloc.free(args);

    var turn_state = std.heap.ArenaAllocator.init(alloc);
    defer turn_state.deinit();
    const registry = tool_dispatch.Registry{ .tools = &.{glob_files_dispatch_tool} };
    for (0..2) |_| {
        const before = turn_state.queryCapacity();
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = turn_state.allocator(),
            .scratch_allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
        }, registry, .{ .id = "call_1", .name = "glob_files", .arguments_json = args });
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "many/file-0001.txt") != null);
        // Listing 2,050 files takes far more than this; the result does not.
        try std.testing.expect(turn_state.queryCapacity() - before < 64 * 1024);
    }
}

test "glob_files distinguishes candidate cap from output cap" {
    const alloc = std.testing.allocator;
    const matches = [_][]const u8{ "a.txt", "b.txt" };
    const body = try formatMatches(alloc, "*.txt", &matches, 3, .{ .incomplete = true, .cap_reached = true, .candidate_cap = 3 }, 2);
    defer alloc.free(body);

    try std.testing.expect(std.mem.startsWith(u8, body, "[glob] 2 matches for *.txt (showing 1-2 of 3)\n"));
    try std.testing.expect(std.mem.find(u8, body, "... truncated to first 2 matches\n") != null);
    try std.testing.expect(std.mem.find(u8, body, "candidate cap 3 reached") != null);
}

test "glob_files allows external absolute path search roots" {
    const alloc = std.testing.allocator;
    // Keep the external root out of std.testing.tmpDir(), whose generated path
    // may contain ignored component names and invalidate this absolute-path case.
    const root = try alloc.print("/tmp/fx-glob-external-{d}", .{io_mod.nanoTimestamp()});
    defer alloc.free(root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), root) catch {};
    const workspace_dir = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
    defer alloc.free(workspace_dir);
    const external_dir = try std.Io.Dir.path.join(alloc, &.{ root, "external" });
    defer alloc.free(external_dir);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), workspace_dir);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), external_dir);

    const workspace = try io_mod.realpathAlloc(alloc, workspace_dir);
    defer alloc.free(workspace);
    const external = try io_mod.realpathAlloc(alloc, external_dir);
    defer alloc.free(external);
    const external_file = try std.Io.Dir.path.join(alloc, &.{ external, "outside.txt" });
    defer alloc.free(external_file);
    {
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), external_file, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "outside\n");
    }

    const result = try dispatchGlobFiles(alloc, workspace, "*.txt", external);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    const expected = try alloc.print("[glob] 1 matches for *.txt\n - {s}\n", .{external_file});
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, result.body);
}

test "glob_files pattern static base cannot escape the approved search root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const outside = try writeTempFile(alloc, &tmp, "external/outside.txt", "outside\n");
    defer alloc.free(outside);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const absolute_pattern = try std.Io.Dir.path.join(alloc, &.{ external, "*.txt" });
    defer alloc.free(absolute_pattern);

    const patterns = [_][]const u8{
        "../external/*.txt",
        absolute_pattern,
    };
    for (patterns) |pattern| {
        var result = try dispatchGlobFiles(alloc, workspace, pattern, ".");
        defer result.deinit(alloc);

        try std.testing.expectEqual(.failure, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "PathOutsideWorkspace") != null);
    }
}

test "glob_files classifiers are read-only and reversible" {
    const input = try std.testing.allocator.create(Input);
    input.* = .{
        .pattern = try std.testing.allocator.dupe(u8, "*.zig"),
        .path = try std.testing.allocator.dupe(u8, ""),
    };
    const erased = tool_dispatch.ToolInput{ .ptr = input, .deinit_fn = inputDeinit };
    defer erased.deinit(std.testing.allocator);

    try std.testing.expect(readsOnly(erased));
    try std.testing.expect(!isIrreversible(erased));
}

fn runGitForTest(alloc: Allocator, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    try argv.appendSlice(alloc, args);

    const result = std.process.run(alloc, std.testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return error.SkipZigTest;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}
