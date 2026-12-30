const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const io_mod = @import("../../core/shared/io.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const capability_retrieval = @import("../../core/tooling/capability_retrieval.zig");
const context_limits = @import("../../core/config/context_limits.zig");
const lexical_relevance = @import("../../core/shared/lexical_relevance.zig");
const types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const tool_result_limits = @import("../../core/tooling/tool_result_limits.zig");
const skill_search = @import("../skills/skill_search.zig");

const Allocator = std.mem.Allocator;
/// The most times a search's skill or MCP part is searched again with less
/// room before the result gives up on fitting its limit. Leaving out a
/// built-in row searches nothing again, so it doesn't count.
const max_smaller_searches: usize = 5;
/// The least room the skill part of a result gets: its page with no rows
/// fits in it, and a skill search refuses less. An MCP search gives a page
/// with no rows at any size.
const min_skill_part_bytes: usize = 128;

/// Searches skills and MCP tools for `request`, as toolbox search answers,
/// with `builtin_rows`, the JSON rows of the built-in tools the search found,
/// best first. The whole result fits the result limit: the built-in rows
/// come first, within half of it, since they are few, and skills and MCP
/// tools share the rest. A result still over the limit is made again with
/// its larger part smaller, so each part's own page keeps its rows, its
/// count of what it left out, and a next_cursor after the rows it shows.
pub fn search(
    ctx: tool_dispatch.DispatchContext,
    request: capability_retrieval.Request,
    builtin_rows: []const []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const output_cap = @min(
        ctx.max_tool_result_bytes,
        ctx.context_limits.mcp_search_result_bytes.effectiveBytes(),
    );
    const searches_skills = request.includes(.skill);
    const searches_mcp = request.includes(.mcp);
    var builtin_kept: usize = 0;
    var builtin_bytes: usize = 0;
    for (builtin_rows) |row| {
        if (builtin_bytes + row.len + 1 > output_cap / 2) break;
        builtin_bytes += row.len + 1;
        builtin_kept += 1;
    }
    const shared = output_cap -| builtin_bytes;
    var skill_cap: usize = if (searches_mcp) shared / 2 else shared;
    var mcp_cap: usize = if (searches_skills) shared / 2 else shared;
    // The skill and MCP results are only read to build the combined output,
    // so they are made in the scratch allocator and freed here.
    var scratch_ctx = ctx;
    scratch_ctx.allocator = ctx.scratch_allocator;
    const scratch = ctx.scratch_allocator;
    var skill_result: ?skill_search.SearchResult = null;
    defer if (skill_result) |*result| result.deinit(scratch);
    var mcp_result: ?tool_mcp_runtime.SearchResult = null;
    defer if (mcp_result) |*result| result.deinit(scratch);
    var skills_stale = searches_skills;
    var mcp_stale = searches_mcp;
    var first_mcp_search = true;
    var smaller_searches_left = max_smaller_searches;

    while (true) {
        if (skills_stale) {
            if (skill_result) |*result| result.deinit(scratch);
            skill_result = null;
            skill_result = skill_search.searchRequest(scratch_ctx, request, @max(skill_cap, min_skill_part_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return executionFailure(ctx.allocator, "skill", err),
            };
            skills_stale = false;
        }
        if (mcp_stale) {
            if (mcp_result) |*result| result.deinit(scratch);
            mcp_result = null;
            var mcp_request = request;
            mcp_request.refresh = request.refresh and first_mcp_search;
            first_mcp_search = false;
            mcp_result = switch (try searchMcp(scratch_ctx, mcp_request, mcp_cap)) {
                .page => |page| page,
                .refused => |why| return .{ .failure = try ctx.allocator.dupe(u8, why) },
            };
            mcp_stale = false;
        }
        const combined = combineProjected(
            ctx.allocator,
            scratch,
            if (skill_result) |*result| result else null,
            if (mcp_result) |result| result.model_output else empty_mcp_page,
            builtin_rows[0..builtin_kept],
            builtin_rows.len,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return executionFailure(ctx.allocator, "combined", err),
        };
        if (combined.len <= output_cap) {
            errdefer ctx.allocator.free(combined);
            if (mcp_result) |result| if (result.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
            return .{ .success = combined };
        }
        ctx.allocator.free(combined);
        // Make the larger part that still shows rows smaller by what the
        // result is over, from its own size, so it gives up at least that
        // much; with no such part, give up the last built-in row.
        const over = combined.len - output_cap;
        const skill_bytes = if (skill_result) |result| result.model_output.len else 0;
        const mcp_bytes = if (mcp_result) |result| result.model_output.len else 0;
        const skill_rows = if (skill_result) |result| result.count > 0 else false;
        const mcp_rows = if (mcp_result) |result| !std.mem.startsWith(u8, result.model_output, "{\"tools\":[]") else false;
        const shrinks_mcp = mcp_rows and (!skill_rows or mcp_bytes >= skill_bytes);
        if (shrinks_mcp or skill_rows) {
            if (smaller_searches_left == 0) break;
            smaller_searches_left -= 1;
            if (shrinks_mcp) {
                mcp_cap = mcp_bytes -| over;
                mcp_stale = true;
            } else {
                skill_cap = skill_bytes -| over;
                skills_stale = true;
            }
        } else if (builtin_kept > 0) {
            builtin_kept -= 1;
        } else break;
    }
    return .{ .failure = try fmt_rt.allocPrint(
        ctx.allocator,
        "This toolbox search's result does not fit in its limit of {d} bytes. Ask the user to raise it with --context-limit mcp_search_result_bytes=BYTES, or open a skill or MCP server by name with toolbox.",
        .{output_cap},
    ) };
}

/// The page of an MCP search that searched no MCP server.
const empty_mcp_page = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}";

fn executionFailure(
    alloc: Allocator,
    domain: []const u8,
    err: anyerror,
) Allocator.Error!tool_dispatch.ToolResult {
    return .{ .failure = try fmt_rt.allocPrint(
        alloc,
        "The {s} search failed ({s}). Try it again, or open a skill or MCP server by name with toolbox.",
        .{ domain, @errorName(err) },
    ) };
}

/// An MCP search's page, or why its cursor gives none and what to do instead.
const McpSearch = union(enum) {
    page: tool_mcp_runtime.SearchResult,
    refused: []const u8,
};

/// For a cursor that is not one this search gave: another search's, or text
/// that is no cursor at all.
const foreign_cursor = "That cursor is not one this search gave. Pass a next_cursor only with the same search and server that returned it, or leave cursor out to start from the first page.";
/// For a cursor from a page of the server's tools as they were before.
const stale_cursor = "The server's tools changed after the page that gave this cursor. Search again without cursor.";

fn searchMcp(
    ctx: tool_dispatch.DispatchContext,
    request: capability_retrieval.Request,
    max_bytes: usize,
) tool_dispatch.DispatchError!McpSearch {
    const runtime_context = ctx.mcp_ctx orelse
        return .{ .page = .{ .model_output = try ctx.allocator.dupe(u8, tool_mcp_runtime.unavailable_search_output) } };
    const search_tools = ctx.mcp_search_tools orelse
        return .{ .page = .{ .model_output = try ctx.allocator.dupe(u8, tool_mcp_runtime.unavailable_search_output) } };
    var limits = ctx.context_limits;
    if (max_bytes < limits.mcp_search_result_bytes.effectiveBytes()) {
        limits.mcp_search_result_bytes.value = .{ .bytes = max_bytes };
    }
    const page = search_tools(
        runtime_context,
        ctx.allocator,
        request,
        ctx.mcp_permission_rules,
        limits,
        ctx.mcp_access,
        ctx.cancel_flag,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        error.InvalidCursor => return .{ .refused = foreign_cursor },
        error.StaleCursor => return .{ .refused = stale_cursor },
        else => return .{ .page = .{ .model_output = try fmt_rt.allocPrint(ctx.allocator, "{{\"tools\":[],\"count\":0,\"error\":\"{s}\"}}", .{@errorName(err)}) } },
    };
    return .{ .page = page };
}

/// The search result: the skill page's rows, the MCP page's rows and what it
/// says beside them, and `builtin_rows` of the `builtin_total` built-in tools
/// found. The caller owns the result.
fn combineProjected(
    alloc: Allocator,
    scratch: Allocator,
    skill_result: ?*const skill_search.SearchResult,
    mcp_output: []const u8,
    builtin_rows: []const []const u8,
    builtin_total: usize,
) ![]u8 {
    var mcp_parsed = try std.json.parseFromSlice(std.json.Value, scratch, mcp_output, .{});
    defer mcp_parsed.deinit();
    if (mcp_parsed.value != .object) return error.InvalidCapabilitySearchResult;
    const mcp_tools_value = mcp_parsed.value.object.get("tools") orelse
        return error.InvalidCapabilitySearchResult;
    if (mcp_tools_value != .array) return error.InvalidCapabilitySearchResult;
    const mcp_items = mcp_tools_value.array.items;

    const combined = renderCombined(
        alloc,
        if (skill_result) |result| result.itemsJson() else "",
        if (skill_result) |result| result.count else 0,
        mcp_items,
        if (skill_result) |result| result.total_matches else 0,
        objectNonNegativeCount(mcp_parsed.value, "total_matches"),
        mcp_parsed.value.object.get("authentication_required"),
        mcp_parsed.value.object.get("state"),
        mcp_parsed.value.object.get("error"),
        mcp_parsed.value.object.get("context_limit"),
        mcp_parsed.value.object.get("unavailable"),
        // Skills and MCP tools page apart, so only a search of MCP alone
        // offers its next page.
        if (skill_result == null) mcp_parsed.value.object.get("next_cursor") else null,
        builtin_rows,
        builtin_total,
    ) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return combined;
}

fn renderCombined(
    alloc: Allocator,
    skills_json: []const u8,
    skill_count: usize,
    mcp_tools: []const std.json.Value,
    skill_total_matches: usize,
    mcp_total_matches: usize,
    authentication_required: ?std.json.Value,
    mcp_state: ?std.json.Value,
    mcp_error: ?std.json.Value,
    mcp_context_limit: ?std.json.Value,
    /// Servers a search that matched no tool couldn't look in, and why.
    mcp_unavailable: ?std.json.Value,
    /// The MCP page's next_cursor, for a search of MCP alone.
    mcp_next_cursor: ?std.json.Value,
    builtin_rows: []const []const u8,
    builtin_total: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"skills\":[");
    try out.writer.writeAll(skills_json);
    try out.writer.writeAll("],\"mcp_tools\":[");
    for (mcp_tools, 0..) |value, index| {
        if (index > 0) try out.writer.writeByte(',');
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    try fmt_rt.print(&out.writer, "],\"counts\":{{\"skills\":{d},\"mcp_tools\":{d}", .{ skill_count, mcp_tools.len });
    if (builtin_total > 0) try fmt_rt.print(&out.writer, ",\"tools\":{d}", .{builtin_rows.len});
    try fmt_rt.print(&out.writer, "}},\"total_matches\":{{\"skills\":{d},\"mcp_tools\":{d}", .{ skill_total_matches, mcp_total_matches });
    if (builtin_total > 0) try fmt_rt.print(&out.writer, ",\"tools\":{d}", .{builtin_total});
    try out.writer.writeByte('}');
    if (skill_total_matches == 0 and
        mcp_total_matches == 0 and
        builtin_total == 0 and
        authentication_required == null and
        mcp_state == null and
        mcp_error == null)
    {
        try out.writer.writeAll(",\"state\":\"no_match\"");
    }
    if (authentication_required) |value| {
        try out.writer.writeAll(",\"authentication_required\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    if (mcp_state) |value| {
        try out.writer.writeAll(",\"mcp_state\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    if (mcp_error) |value| {
        try out.writer.writeAll(",\"mcp_error\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    if (mcp_context_limit) |value| {
        try out.writer.writeAll(",\"mcp_context_limit\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    if (mcp_unavailable) |value| {
        try out.writer.writeAll(",\"mcp_unavailable\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    }
    if (mcp_next_cursor) |value| if (value == .string) {
        try out.writer.writeAll(",\"next_cursor\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    };
    if (builtin_total > 0) {
        try out.writer.writeAll(",\"tools\":[");
        for (builtin_rows, 0..) |row, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll(row);
        }
        try out.writer.writeByte(']');
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn objectNonNegativeCount(value: std.json.Value, field: []const u8) usize {
    const candidate = value.object.get(field) orelse return 0;
    if (candidate != .integer or candidate.integer < 0) return 0;
    return std.math.cast(usize, candidate.integer) orelse 0;
}

test "capability search combines bounded skill and MCP results" {
    const alloc = std.testing.allocator;
    const skills =
        "{\"skills\":[{\"name\":\"mail-helper\",\"description\":\"Send email\",\"location\":\"/skills/mail-helper\"}],\"count\":1,\"total_matches\":2,\"more_available\":true,\"next_cursor\":\"c1:s:1:1:1\"}";
    const mcp =
        "{\"tools\":[{\"name\":\"mcp_mail_send\",\"server\":\"mail\",\"description\":\"Send email\"}],\"count\":1,\"total_matches\":3,\"more_available\":true,\"next_cursor\":\"c1:m:1:1:1\",\"authentication_required\":{\"server\":\"TOKEN=runtime-auth-secret\",\"message\":\"authenticate\"}}";
    const skill_result = testSkillResult(skills, 1, 2);
    const output = try combineProjected(alloc, alloc, &skill_result, mcp, &.{}, 0);
    defer alloc.free(output);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    const skill_items = parsed.value.object.get("skills").?.array.items;
    const mcp_items = parsed.value.object.get("mcp_tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), skill_items.len);
    try std.testing.expectEqualStrings("mail-helper", skill_items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), mcp_items.len);
    try std.testing.expectEqualStrings("mcp_mail_send", mcp_items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("total_matches").?.object.get("skills").?.integer);
    try std.testing.expect(parsed.value.object.get("more_available") == null);
    try std.testing.expect(parsed.value.object.get("next_cursors") == null);
    try std.testing.expect(parsed.value.object.get("authentication_required") != null);

    const projected_again = try tool_result_limits.prepareModelOutput(
        alloc,
        "capability_search",
        output,
        output.len,
    );
    defer alloc.free(@constCast(projected_again));
    try std.testing.expectEqualStrings(output, projected_again);
}

test "the built-in tools found join the result as its tools, with their count, so it found something" {
    const alloc = std.testing.allocator;
    const output = try combineProjected(alloc, alloc, null, empty_mcp_page, &.{"{\"name\":\"glob_files\"}"}, 2);
    defer alloc.free(output);
    try std.testing.expectEqualStrings(
        \\{"skills":[],"mcp_tools":[],"counts":{"skills":0,"mcp_tools":0,"tools":1},"total_matches":{"skills":0,"mcp_tools":0,"tools":2},"tools":[{"name":"glob_files"}]}
    ,
        output,
    );
}

/// An MCP search that fills its page's limit as `tool_search.rank` does: as
/// many 100-byte rows as fit, with a next_cursor after them.
const FillingMcpSearch = struct {
    fn searchTools(
        _: *anyopaque,
        alloc: Allocator,
        request: capability_retrieval.Request,
        _: types.PermissionRuleSet,
        limits: context_limits.Values,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!tool_mcp_runtime.SearchResult {
        const total = 30;
        var rows = request.limit;
        while (true) {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try out.writer.writeAll("{\"tools\":[");
            for (0..rows) |index| {
                if (index > 0) try out.writer.writeByte(',');
                try out.writer.print("{{\"name\":\"mcp_srv_tool_{d:0>2}\",\"server\":\"srv\",\"description\":\"{s}\"}}", .{ index, text_utils.repeat("d", 46) });
            }
            try out.writer.print("],\"count\":{d},\"total_matches\":{d},\"more_available\":{},\"next_cursor\":", .{ rows, total, rows > 0 and rows < total });
            if (rows > 0 and rows < total) try out.writer.print("\"c1:m:0123456789abcdef:0123456789abcdef:{d}\"}}", .{rows}) else try out.writer.writeAll("null}");
            if (out.written().len <= limits.mcp_search_result_bytes.effectiveBytes() or rows == 0) return .{ .model_output = try out.toOwnedSlice() };
            rows -= 1;
        }
    }
};

test "a search's whole result fits its limit at every size, also when its MCP page fills its own" {
    const query = try lexical_relevance.prepare("tool");
    var runtime_marker: u8 = 0;
    const builtin = "{\"name\":\"install_skill\",\"description\":\"Install a skill.\",\"arguments\":{\"type\":\"object\"}}";
    for ([_]bool{ true, false }) |one_server| {
        var cap: usize = 200;
        while (cap <= 3000) : (cap += 1) {
            var limits: context_limits.Values = .{};
            limits.mcp_search_result_bytes = .{ .value = .{ .bytes = cap }, .source = .command_line };
            const ctx: tool_dispatch.DispatchContext = .{
                .allocator = std.testing.allocator,
                .scratch_allocator = std.testing.allocator,
                .context_limits = limits,
                .mcp_ctx = &runtime_marker,
                .mcp_search_tools = FillingMcpSearch.searchTools,
            };
            const request: capability_retrieval.Request = if (one_server)
                .{ .query = &query, .kind = .mcp, .server = "srv", .limit = 20 }
            else
                .{ .query = &query, .limit = 20 };
            const result = try search(ctx, request, if (one_server) &.{} else &.{builtin});
            switch (result) {
                .success => |output| {
                    defer std.testing.allocator.free(output);
                    std.testing.expect(output.len <= cap) catch |err| {
                        std.debug.print("one_server={} cap={d} bytes={d}\n", .{ one_server, cap, output.len });
                        return err;
                    };
                },
                .failure => |text| {
                    defer std.testing.allocator.free(text);
                    std.debug.print("one_server={} cap={d}: {s}\n", .{ one_server, cap, text });
                    return error.TestUnexpectedResult;
                },
                else => return error.TestUnexpectedResult,
            }
        }
    }
}

/// An MCP search that matched nothing, with text beside its empty page that
/// a smaller limit doesn't make shorter.
const FixedUnavailableSearch = struct {
    const output = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"unavailable\":[\"" ++ text_utils.repeat("u", 1800) ++ "\"]}";

    fn searchTools(
        _: *anyopaque,
        alloc: Allocator,
        _: capability_retrieval.Request,
        _: types.PermissionRuleSet,
        _: context_limits.Values,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!tool_mcp_runtime.SearchResult {
        return .{ .model_output = try alloc.dupe(u8, output) };
    }
};

/// Ten built-in rows: more than the times a search makes its skill or MCP
/// part smaller.
const test_builtin_rows = rows: {
    var rows: [10][]const u8 = undefined;
    for (&rows, 0..) |*row, index| row.* = std.fmt.comptimePrint("{{\"name\":\"tool_{d:0>2}\",\"description\":\"{s}\"}}", .{ index, text_utils.repeat("d", 60) });
    break :rows rows;
};

test "a search keeps every built-in row that fits beside MCP text it can't make shorter" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("tool");
    var runtime_marker: u8 = 0;
    const rows: []const []const u8 = &test_builtin_rows;
    var rows_bytes: usize = 0;
    for (rows) |row| rows_bytes += row.len + 1;
    const fewest = try combineProjected(alloc, alloc, null, FixedUnavailableSearch.output, rows[0..0], rows.len);
    defer alloc.free(fewest);
    const most = try combineProjected(alloc, alloc, null, FixedUnavailableSearch.output, rows, rows.len);
    defer alloc.free(most);
    // Every row fits in half of each limit, so only the MCP text leaves rows out.
    try std.testing.expect(2 * rows_bytes <= fewest.len);
    var cap = fewest.len;
    while (cap <= most.len) : (cap += 1) {
        var fitting = rows.len;
        while (true) : (fitting -= 1) {
            const candidate = try combineProjected(alloc, alloc, null, FixedUnavailableSearch.output, rows[0..fitting], rows.len);
            defer alloc.free(candidate);
            if (candidate.len <= cap) break;
        }
        var limits: context_limits.Values = .{};
        limits.mcp_search_result_bytes = .{ .value = .{ .bytes = cap }, .source = .command_line };
        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .context_limits = limits,
            .mcp_ctx = &runtime_marker,
            .mcp_search_tools = FixedUnavailableSearch.searchTools,
        };
        const result = try search(ctx, .{ .query = &query, .kind = .mcp, .limit = 20 }, rows);
        switch (result) {
            .success => |output| {
                defer alloc.free(output);
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
                defer parsed.deinit();
                const shown = parsed.value.object.get("counts").?.object.get("tools").?.integer;
                std.testing.expect(output.len <= cap and shown == fitting) catch |err| {
                    std.debug.print("cap={d} bytes={d} rows={d} fitting={d}\n", .{ cap, output.len, shown, fitting });
                    return err;
                };
            },
            .failure => |text| {
                defer alloc.free(text);
                std.debug.print("cap={d} fitting={d}: {s}\n", .{ cap, fitting, text });
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "a search whose limit can't hold even a result with no rows says how to raise it" {
    const query = try lexical_relevance.prepare("tool");
    var runtime_marker: u8 = 0;
    var limits: context_limits.Values = .{};
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 64 }, .source = .command_line };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .scratch_allocator = std.testing.allocator,
        .context_limits = limits,
        .mcp_ctx = &runtime_marker,
        .mcp_search_tools = FillingMcpSearch.searchTools,
    };
    const result = try search(ctx, .{ .query = &query, .kind = .mcp, .limit = 20 }, &.{});
    switch (result) {
        .failure => |text| {
            defer std.testing.allocator.free(text);
            try std.testing.expectEqualStrings(
                "This toolbox search's result does not fit in its limit of 64 bytes. Ask the user to raise it with --context-limit mcp_search_result_bytes=BYTES, or open a skill or MCP server by name with toolbox.",
                text,
            );
        },
        .success => |text| {
            std.testing.allocator.free(text);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a search of skills, alone or with MCP tools, fits its limit at every size, making the larger part smaller" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    for (0..6) |index| {
        var path_buffer: [64]u8 = undefined;
        const path = try fmt_rt.bufPrint(&path_buffer, "skills/quokka-{d:0>2}", .{index});
        try tmp.dir.createDirPath(io, path);
        var skill_dir = try tmp.dir.openDir(io, path, .{});
        defer skill_dir.close(io);
        var file = try skill_dir.createFile(io, "SKILL.md", .{});
        defer file.close(io);
        var text_buffer: [512]u8 = undefined;
        const text = try fmt_rt.bufPrint(&text_buffer, "---\nname: quokka-{d:0>2}\ndescription: Quokka helper {d}. {s}\n---\nBODY\n", .{ index, index, text_utils.repeat("q", 150) });
        try file.writeStreamingAll(io, text);
    }
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "skills");
    defer std.testing.allocator.free(skills_dir);

    // The query matches only these skills, so the skills the environment adds stay out of the result.
    const query = try lexical_relevance.prepare("quokka");
    var runtime_marker: u8 = 0;
    // A search of skills alone shows its own counts in place of the skill
    // page's, which can take more room, so its result can be a few bytes over
    // a limit its skill page fits, and the skill part is made smaller.
    for ([_]bool{ true, false }) |with_mcp| {
        var showed_both = false;
        var cap: usize = 400;
        while (cap <= 3000) : (cap += 1) {
            var limits: context_limits.Values = .{};
            limits.mcp_search_result_bytes = .{ .value = .{ .bytes = cap }, .source = .command_line };
            const ctx: tool_dispatch.DispatchContext = .{
                .allocator = std.testing.allocator,
                .scratch_allocator = std.testing.allocator,
                .context_limits = limits,
                .workspace_root = root,
                .skills_dir = skills_dir,
                .mcp_ctx = &runtime_marker,
                .mcp_search_tools = FillingMcpSearch.searchTools,
            };
            const request: capability_retrieval.Request = if (with_mcp)
                .{ .query = &query, .limit = 20 }
            else
                .{ .query = &query, .kind = .skill, .limit = 20 };
            const result = try search(ctx, request, &.{});
            switch (result) {
                .success => |output| {
                    defer std.testing.allocator.free(output);
                    std.testing.expect(output.len <= cap) catch |err| {
                        std.debug.print("with_mcp={} cap={d} bytes={d}\n", .{ with_mcp, cap, output.len });
                        return err;
                    };
                    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output, .{});
                    defer parsed.deinit();
                    const counts = parsed.value.object.get("counts").?.object;
                    if (counts.get("skills").?.integer > 0 and counts.get("mcp_tools").?.integer > 0) showed_both = true;
                },
                .failure => |text| {
                    defer std.testing.allocator.free(text);
                    std.debug.print("with_mcp={} cap={d}: {s}\n", .{ with_mcp, cap, text });
                    return error.TestUnexpectedResult;
                },
                else => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expectEqual(with_mcp, showed_both);
    }
}

test "a search that matched nothing keeps the MCP servers it couldn't look in" {
    const alloc = std.testing.allocator;
    const mcp =
        \\{"tools":[],"count":0,"total_matches":0,"more_available":false,"next_cursor":null,"unavailable":["MCP server 'linear' needs a login."]}
    ;
    const output = try combineProjected(alloc, alloc, null, mcp, &.{}, 0);
    defer alloc.free(output);
    try std.testing.expectEqualStrings(
        \\{"skills":[],"mcp_tools":[],"counts":{"skills":0,"mcp_tools":0},"total_matches":{"skills":0,"mcp_tools":0},"state":"no_match","mcp_unavailable":["MCP server 'linear' needs a login."]}
    ,
        output,
    );
}

test "capability search combined projection releases every allocation failure" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const skills =
                "{\"skills\":[{\"name\":\"mail-helper\",\"description\":\"Send email\",\"location\":\"/skills/mail-helper\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}";
            const mcp =
                "{\"tools\":[{\"name\":\"mcp_mail_send\",\"server\":\"mail\",\"description\":\"Send email\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}";
            const skill_result = testSkillResult(skills, 1, 1);
            const output = try combineProjected(alloc, alloc, &skill_result, mcp, &.{}, 0);
            alloc.free(output);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{});
}

test "combineProjected parses its MCP output in the scratch allocator and leaves only its output in the turn" {
    const mcp = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const output = try combineProjected(turn.allocator(), std.testing.allocator, null, mcp, &.{}, 0);
    try std.testing.expect(std.mem.find(u8, output, "\"state\":\"no_match\"") != null);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "capability search marks an empty search as terminal" {
    const alloc = std.testing.allocator;
    const skills =
        "{\"skills\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}";
    const mcp =
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}";
    const skill_result = testSkillResult(skills, 0, 0);
    const output = try combineProjected(alloc, alloc, &skill_result, mcp, &.{}, 0);
    defer alloc.free(output);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "no_match",
        parsed.value.object.get("state").?.string,
    );
    try std.testing.expectEqual(@as(usize, 5), parsed.value.object.count());
}

const PaddedMcpSearch = struct {
    fn searchTools(
        _: *anyopaque,
        alloc: Allocator,
        _: capability_retrieval.Request,
        _: types.PermissionRuleSet,
        _: context_limits.Values,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!tool_mcp_runtime.SearchResult {
        const output = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
        return .{ .model_output = try alloc.dupe(u8, output) };
    }
};

test "capability search reads a padded MCP result in the scratch allocator and leaves only its output in the turn" {
    const query = try lexical_relevance.prepare("");
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    var runtime_marker: u8 = 0;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = turn.allocator(),
        .scratch_allocator = std.testing.allocator,
        .mcp_ctx = &runtime_marker,
        .mcp_search_tools = PaddedMcpSearch.searchTools,
    };
    const result = try search(ctx, .{ .query = &query, .kind = .mcp }, &.{});
    switch (result) {
        .success => |output| try std.testing.expect(std.mem.find(u8, output, "\"state\":\"no_match\"") != null),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(turn.requested_bytes < 4096);
}

fn CursorFailure(comptime failure: anyerror) type {
    return struct {
        fn searchTools(
            _: *anyopaque,
            _: Allocator,
            _: capability_retrieval.Request,
            _: types.PermissionRuleSet,
            _: context_limits.Values,
            _: tool_mcp_runtime.Access,
            _: ?*std.atomic.Value(bool),
        ) anyerror!tool_mcp_runtime.SearchResult {
            return failure;
        }
    };
}

test "a cursor from another search, or from before the tools changed, fails with what to do instead" {
    const query = try lexical_relevance.prepare("echo");
    var runtime_marker: u8 = 0;
    const cases = [_]struct { search: tool_mcp_runtime.SearchToolsFn, says: []const u8 }{
        .{ .search = CursorFailure(error.InvalidCursor).searchTools, .says = "That cursor is not one this search gave." },
        .{ .search = CursorFailure(error.StaleCursor).searchTools, .says = "The server's tools changed after the page that gave this cursor." },
    };
    for (cases) |case| {
        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = std.testing.allocator,
            .scratch_allocator = std.testing.allocator,
            .mcp_ctx = &runtime_marker,
            .mcp_search_tools = case.search,
        };
        const result = try search(ctx, .{ .query = &query, .kind = .mcp, .server = "srv", .cursor = "c1:m:1:1:1" }, &.{});
        switch (result) {
            .failure => |text| {
                defer std.testing.allocator.free(text);
                try std.testing.expect(std.mem.startsWith(u8, text, case.says));
            },
            .success => |text| {
                std.testing.allocator.free(text);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "capability search reads a skill with a 62 KiB description in the scratch allocator and leaves only its output in the turn" {
    // The frontmatter of a skill may hold up to 64 KiB, so this description is as long as one can be.
    const skill_text = "---\nname: long\ndescription: " ++ text_utils.repeat("x", 62 * 1024) ++ "\n---\nBODY\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "skills/long");
    var file = try tmp.dir.createFile(io_mod.getIo(), "skills/long/SKILL.md", .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), skill_text);
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "skills");
    defer std.testing.allocator.free(skills_dir);

    // The query matches only this skill, so the skills the environment adds stay out of the result.
    const query = try lexical_relevance.prepare("long");
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = turn.allocator(),
        .scratch_allocator = std.testing.allocator,
        .workspace_root = root,
        .skills_dir = skills_dir,
    };
    const result = try search(ctx, .{ .query = &query, .kind = .skill }, &.{});
    switch (result) {
        .success => |output| {
            try std.testing.expect(std.mem.find(u8, output, "\"name\":\"long\"") != null);
            // The skill search shows 1 KiB of a description, not the 62 KiB in the file.
            try std.testing.expect(std.mem.find(u8, output, text_utils.repeat("x", 1025)) == null);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "shrink-loop MCP retries set refresh = false after the first call" {
    const Recorder = struct {
        calls: usize = 0,
        refreshes: [8]bool = @splat(false),

        fn searchTools(
            raw: *anyopaque,
            alloc: Allocator,
            request: capability_retrieval.Request,
            _: types.PermissionRuleSet,
            _: context_limits.Values,
            _: tool_mcp_runtime.Access,
            _: ?*std.atomic.Value(bool),
        ) anyerror!tool_mcp_runtime.SearchResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(self.calls < self.refreshes.len);
            self.refreshes[self.calls] = request.refresh;
            self.calls += 1;
            const body = if (self.calls == 1)
                "{\"tools\":[{\"name\":\"mcp_srv_t\",\"description\":\"" ++ text_utils.repeat("d", 400) ++ "\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}"
            else
                "{\"tools\":[{\"name\":\"mcp_srv_t\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}";
            return .{ .model_output = try alloc.dupe(u8, body) };
        }
    };
    const query = try lexical_relevance.prepare("tool");
    var limits: context_limits.Values = .{};
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 400 }, .source = .command_line };

    for ([_]bool{ true, false }) |initial_refresh| {
        var rec: Recorder = .{};
        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = std.testing.allocator,
            .scratch_allocator = std.testing.allocator,
            .context_limits = limits,
            .mcp_ctx = &rec,
            .mcp_search_tools = Recorder.searchTools,
        };
        const result = try search(ctx, .{ .query = &query, .kind = .mcp, .refresh = initial_refresh }, &.{});
        switch (result) {
            .success => |output| std.testing.allocator.free(output),
            else => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqual(@as(usize, 2), rec.calls);
        try std.testing.expectEqual(initial_refresh, rec.refreshes[0]);
        try std.testing.expect(!rec.refreshes[1]);
    }
}

fn testSkillResult(output: []const u8, count: usize, total_matches: usize) skill_search.SearchResult {
    const items_start = "{\"skills\":[".len;
    const items_end = std.mem.find(u8, output, "],\"count\":") orelse unreachable;
    return .{
        .model_output = @constCast(output),
        .items_start = items_start,
        .items_end = items_end,
        .count = count,
        .total_matches = total_matches,
    };
}
