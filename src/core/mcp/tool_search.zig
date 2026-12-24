const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const selected_schema = @import("selected_schema.zig");
const tool_names = @import("tool_names.zig");
const tool_words = @import("tool_words.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const capability_retrieval = @import("../tooling/capability_retrieval.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const Allocator = std.mem.Allocator;
const mcp_server_instruction_search_bytes = context_limits.Name.mcp_server_instructions_bytes.defaultBytes();
const mcp_tool_description_search_bytes: usize = 2 * 1024;
const mcp_tool_schema_search_bytes: usize = 4 * 1024;
const catalog_state = @import("catalog_state.zig");
const McpTool = catalog_state.McpTool;

const server_not_found_output = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"server_not_found\"}";

/// The page a search names no configured server for.
pub fn renderServerNotFound(alloc: Allocator) ![]u8 {
    return alloc.dupe(u8, server_not_found_output);
}

/// `page`, a search's JSON object, with why each server it couldn't look in
/// was skipped, so a model that found nothing hears why, within `max_bytes`:
/// the last reasons that don't fit give way to one that counts them, and
/// `page` stays as it is when not even that fits. Takes `page`.
pub fn withUnavailable(alloc: Allocator, page: []u8, reasons: []const []const u8, max_bytes: usize) ![]u8 {
    if (page.len == 0 or page[page.len - 1] != '}') return page;
    var shown = reasons.len;
    while (true) : (shown -= 1) {
        const candidate = try renderWithUnavailable(alloc, page, reasons[0..shown], reasons.len - shown);
        if (candidate.len <= max_bytes) {
            alloc.free(page);
            return candidate;
        }
        alloc.free(candidate);
        if (shown == 0) return page;
    }
}

/// `page` with `reasons`, then a count of the `left_out` ones. The caller
/// owns the result.
fn renderWithUnavailable(alloc: Allocator, page: []const u8, reasons: []const []const u8, left_out: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(page[0 .. page.len - 1]);
    try out.writer.writeAll(",\"unavailable\":[");
    for (reasons, 0..) |reason, i| {
        if (i > 0) try out.writer.writeByte(',');
        try writeEncodedJsonScalar(alloc, &out.writer, reason);
    }
    if (left_out > 0) {
        if (reasons.len > 0) try out.writer.writeByte(',');
        if (left_out == 1)
            try out.writer.writeAll("\"1 more MCP server is unavailable too.\"")
        else
            try fmt_rt.print(&out.writer, "\"{d} more MCP servers are unavailable too.\"", .{left_out});
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

test "a page that matched nothing names the servers the search couldn't look in" {
    const alloc = std.testing.allocator;
    const page = try alloc.dupe(u8, "{\"tools\":[],\"count\":0}");
    // Text for the model is encoded as everywhere else on the page.
    const out = try withUnavailable(alloc, page, &.{ "MCP server 'linear' needs a login.", "MCP server 'say \"hi\"' is unavailable: it did not start" }, 4096);
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "{\"tools\":[],\"count\":0,\"unavailable\":[\"MCP server 'linear' needs a login.\",\"MCP server 'say &quot;hi&quot;' is unavailable: it did not start\"]}",
        out,
    );
}

test "the servers a search couldn't look in stay within its limit, and the ones left out are counted" {
    const alloc = std.testing.allocator;
    const reasons: []const []const u8 = &.{ "MCP server 'a' needs a login.", "MCP server 'b' needs a login.", "MCP server 'c' is unavailable: it did not start, and it said so at length." };
    const cases = [_]struct { max_bytes: usize, expected: []const u8 }{
        .{ .max_bytes = 179, .expected = "{\"tools\":[],\"count\":0,\"unavailable\":[\"MCP server 'a' needs a login.\",\"MCP server 'b' needs a login.\",\"MCP server 'c' is unavailable: it did not start, and it said so at length.\"]}" },
        .{ .max_bytes = 178, .expected = "{\"tools\":[],\"count\":0,\"unavailable\":[\"MCP server 'a' needs a login.\",\"MCP server 'b' needs a login.\",\"1 more MCP server is unavailable too.\"]}" },
        .{ .max_bytes = 141, .expected = "{\"tools\":[],\"count\":0,\"unavailable\":[\"MCP server 'a' needs a login.\",\"2 more MCP servers are unavailable too.\"]}" },
        .{ .max_bytes = 111, .expected = "{\"tools\":[],\"count\":0,\"unavailable\":[\"3 more MCP servers are unavailable too.\"]}" },
        .{ .max_bytes = 79, .expected = "{\"tools\":[],\"count\":0}" },
    };
    for (cases) |case| {
        const page = try alloc.dupe(u8, "{\"tools\":[],\"count\":0}");
        const out = try withUnavailable(alloc, page, reasons, case.max_bytes);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
        try std.testing.expect(out.len <= case.max_bytes);
    }
}

/// One tool a search may return. The strings and the tool are borrowed for
/// the search.
pub const Candidate = struct {
    server_name: []const u8,
    instructions: ?[]const u8,
    tool: *const McpTool,
    binding: tool_mcp_runtime.Binding,
};

/// Whether a rule denies every target of `tool` of `server_name`, by its
/// alias or by its permission name (`permissions.mcpRulesHide`).
pub fn rulesHide(scratch: Allocator, permission_rules: types.PermissionRuleSet, server_name: []const u8, tool: *const McpTool) Allocator.Error!bool {
    if (permission_rules.rules.len == 0) return false;
    const permission_name = try tool_names.permissionNameOf(scratch, server_name, tool.original_name);
    defer scratch.free(permission_name);
    return permissions.mcpRulesHide(permission_rules, .{ .alias = tool.prefixed_name, .permission = permission_name });
}

/// Whether a tool may appear in a search at all: no rule denies it, and the
/// model's text projection keeps its names intact.
pub fn searchable(scratch: Allocator, permission_rules: types.PermissionRuleSet, server_name: []const u8, tool: *const McpTool) !bool {
    if (try rulesHide(scratch, permission_rules, server_name, tool)) return false;
    return try tool_result_limits.modelProjectionPreservesText(scratch, server_name) and
        try tool_result_limits.modelProjectionPreservesText(scratch, tool.prefixed_name);
}

/// Ranks `candidates` for `request` and renders the page the model sees,
/// within the search and schema budgets. A tool whose schema the search loads
/// is marked `schema_loaded`; its schema carries the whole description, so a
/// shortened one on the page is not reported as truncated. `matched`, when
/// given, receives the index of every ranked candidate.
pub fn rank(
    alloc: Allocator,
    candidates: []const Candidate,
    request: capability_retrieval.Request,
    limits: context_limits.Values,
    matched: ?*std.ArrayList(usize),
) !tool_mcp_runtime.SearchResult {
    const documents = try alloc.alloc(capability_retrieval.Document, candidates.len);
    defer alloc.free(documents);
    for (candidates, documents) |candidate, *document| {
        const tool = candidate.tool;
        const searchable_instructions = if (candidate.instructions) |instructions|
            instructions[0..context_limits.utf8PrefixLength(instructions, mcp_server_instruction_search_bytes)]
        else
            "";
        const searchable_description = tool.description[0..context_limits.utf8PrefixLength(
            tool.description,
            mcp_tool_description_search_bytes,
        )];
        const searchable_schema = tool.input_schema_json[0..context_limits.utf8PrefixLength(
            tool.input_schema_json,
            mcp_tool_schema_search_bytes,
        )];
        // In a search of one server, its name is in every tool's server field,
        // alias, and tags (`tool_names.tagsFor`), and its instructions are the
        // same for every tool, so those say nothing about which tool fits and
        // stay out; the alias still names its tool exactly as an identity, and
        // the tags add only the tool's own name.
        const scoped = request.server != null;
        document.* = .{
            .identities = .{ tool.original_name, tool.prefixed_name },
            .stable_key = tool.prefixed_name,
            .primary = .{
                if (scoped) "" else candidate.server_name,
                tool.original_name,
                if (scoped) "" else tool.prefixed_name,
                tool.title orelse "",
            },
            .primary_extra = if (scoped) &.{} else tool.tags,
            .secondary = .{
                searchable_description,
                searchable_schema,
                if (scoped) "" else searchable_instructions,
            },
        };
    }
    var page = try capability_retrieval.retrieve(
        alloc,
        request,
        .mcp,
        documents,
    );
    defer page.deinit(alloc);
    const matches = try alloc.alloc(Candidate, page.matches.len);
    defer alloc.free(matches);
    if (matched) |out| try out.ensureUnusedCapacity(alloc, page.matches.len);
    for (page.matches, matches) |match, *candidate| {
        candidate.* = candidates[match.document_index];
        if (matched) |out| out.appendAssumeCapacity(match.document_index);
    }

    // Schemas are chosen before the page is rendered, so the page can say
    // which tools this search loads in full. A search that puts the schemas
    // in its result loads none.
    var loads = if (request.load_schemas and !request.schemas_in_result)
        try SchemaLoads.init(alloc, matches, limits)
    else
        try SchemaLoads.none(alloc, matches.len);
    defer loads.deinit(alloc);
    var argument_rows: ?ArgumentRows = if (request.schemas_in_result)
        try ArgumentRows.init(alloc, matches, limits)
    else
        null;
    defer if (argument_rows) |*rows| rows.deinit(alloc);
    const arguments: ?*ArgumentRows = if (argument_rows) |*rows| rows else null;

    const effective_bytes = limits.mcp_search_result_bytes.effectiveBytes();
    const full_cursor = try page.cursorAfter(alloc, matches.len);
    defer if (full_cursor) |cursor| alloc.free(cursor);
    var full = try renderSearchResult(
        alloc,
        matches,
        matches.len,
        page.total_matches,
        full_cursor,
        limits.mcp_description_bytes,
        limits.mcp_search_result_bytes,
        &loads,
        arguments,
        0,
        false,
    );
    // Arguments go from the last row first, so every row found stays on the
    // page before any of them is left out.
    if (arguments) |rows| while (full.len > effective_bytes and rows.dropLast(matches.len)) {
        alloc.free(full);
        full = try renderSearchResult(alloc, matches, matches.len, page.total_matches, full_cursor, limits.mcp_description_bytes, limits.mcp_search_result_bytes, &loads, arguments, 0, false);
    };
    const observed_bytes = full.len;
    const limit_triggered = full.len > effective_bytes;
    var shown = matches.len;
    var output = full;
    if (limit_triggered) {
        alloc.free(full);
        while (true) {
            const candidate_cursor = try page.cursorAfter(alloc, shown);
            defer if (candidate_cursor) |cursor| alloc.free(cursor);
            const candidate = try renderSearchResult(
                alloc,
                matches,
                shown,
                page.total_matches,
                candidate_cursor,
                limits.mcp_description_bytes,
                limits.mcp_search_result_bytes,
                &loads,
                arguments,
                observed_bytes,
                true,
            );
            if (candidate.len <= effective_bytes or shown == 0) {
                output = candidate;
                break;
            }
            alloc.free(candidate);
            shown -= 1;
        }
        // With fewer rows, the first ones may have room for their arguments
        // again.
        if (arguments) |rows| {
            const cursor = try page.cursorAfter(alloc, shown);
            defer if (cursor) |value| alloc.free(value);
            output = try restoreArguments(alloc, rows, output, matches, shown, page.total_matches, cursor, limits, &loads, observed_bytes, effective_bytes);
        }
    }
    errdefer alloc.free(output);
    var notice = try renderSearchNotice(alloc, matches, shown, limits, observed_bytes, limit_triggered, &loads);
    errdefer if (notice) |value| alloc.free(value);
    try loads.appendNotices(alloc, shown, &notice);
    const selected = try loads.take(alloc, shown);
    return tool_mcp_runtime.SearchResult{ .model_output = output, .notice = notice, .selected_tools = selected };
}

/// Gives the first `shown` rows of a page their arguments back, in order,
/// while the page stays within `effective_bytes`, up to the first row that
/// doesn't fit. Takes `output`, the page without them, and returns the page
/// with the most rows' arguments; the caller owns it.
fn restoreArguments(
    alloc: Allocator,
    rows: *ArgumentRows,
    output: []u8,
    matches: []const Candidate,
    shown: usize,
    total_matches: usize,
    cursor: ?[]const u8,
    limits: context_limits.Values,
    loads: *const SchemaLoads,
    observed_bytes: usize,
    effective_bytes: usize,
) ![]u8 {
    var best = output;
    errdefer alloc.free(best);
    for (0..shown) |index| {
        if (!rows.restore(index)) continue;
        const candidate = try renderSearchResult(alloc, matches, shown, total_matches, cursor, limits.mcp_description_bytes, limits.mcp_search_result_bytes, loads, rows, observed_bytes, true);
        if (candidate.len > effective_bytes) {
            alloc.free(candidate);
            rows.shown[index] = false;
            break;
        }
        alloc.free(best);
        best = candidate;
    }
    return best;
}

fn appendSearchNotice(alloc: Allocator, notice: *?[]u8, message: []const u8) !void {
    const combined = if (notice.*) |current| try alloc.print("{s}\n{s}", .{ current, message }) else try alloc.dupe(u8, message);
    if (notice.*) |current| alloc.free(current);
    notice.* = combined;
}

/// Which rows of a search page carry their tool's input schema as
/// `arguments`. A row can when its schema is valid JSON within the one-tool
/// `mcp_selected_schema_bytes` budget; a page over its byte budget gives the
/// arguments up from the last row first.
const ArgumentRows = struct {
    /// Whether the row's schema can be shown at all.
    eligible: []bool,
    /// Whether the row shows it now.
    shown: []bool,

    fn init(alloc: Allocator, matches: []const Candidate, limits: context_limits.Values) !ArgumentRows {
        const eligible = try alloc.alloc(bool, matches.len);
        errdefer alloc.free(eligible);
        const per_tool = limits.mcp_selected_schema_bytes.effectiveBytes();
        for (matches, eligible) |match, *row| {
            const schema = match.tool.input_schema_json;
            row.* = schema.len <= per_tool and try std.json.validate(alloc, schema);
        }
        return .{ .eligible = eligible, .shown = try alloc.dupe(bool, eligible) };
    }

    fn deinit(rows: *ArgumentRows, alloc: Allocator) void {
        alloc.free(rows.eligible);
        alloc.free(rows.shown);
        rows.* = undefined;
    }

    /// Takes the arguments off the last of the first `count` rows that shows
    /// them. False when none does.
    fn dropLast(rows: *ArgumentRows, count: usize) bool {
        var index = count;
        while (index > 0) {
            index -= 1;
            if (rows.shown[index]) {
                rows.shown[index] = false;
                return true;
            }
        }
        return false;
    }

    /// Shows row `index`'s arguments again. False when it can't have them or
    /// already shows them.
    fn restore(rows: *ArgumentRows, index: usize) bool {
        if (!rows.eligible[index] or rows.shown[index]) return false;
        rows.shown[index] = true;
        return true;
    }

    fn field(rows: ?*const ArgumentRows, index: usize) ArgumentsField {
        const value = rows orelse return .none;
        return if (value.shown[index]) .shown else .omitted;
    }
};

/// What a search row says about its tool's arguments.
const ArgumentsField = enum {
    /// Nothing: the search doesn't put arguments in its result.
    none,
    /// `arguments`, the tool's input schema.
    shown,
    /// `open_for_arguments`: the row has no room for them.
    omitted,
};

/// The schemas a search loads, one entry per match. The budget is spent in
/// match order and stops at the first schema that doesn't fit, so the loads
/// among the first `n` matches are the ones a page showing only those makes.
const SchemaLoads = struct {
    entries: []Entry,
    /// The match the budget ran out on.
    exhausted_at: ?usize = null,

    const Entry = struct {
        /// The schema the search loads, or null when it was rejected or the
        /// budget ran out first.
        tool: ?tool_mcp_runtime.SelectedTool = null,
        /// The notice the schema's projection raised.
        notice: ?[]u8 = null,
    };

    fn init(alloc: Allocator, matches: []const Candidate, limits: context_limits.Values) !SchemaLoads {
        const entries = try alloc.alloc(Entry, matches.len);
        @memset(entries, .{});
        var loads: SchemaLoads = .{ .entries = entries };
        errdefer loads.deinit(alloc);
        var remaining = limits.mcp_selected_schema_bytes.effectiveBytes();
        for (matches, entries, 0..) |match, *entry, index| {
            const projection = try selected_schema.project(alloc, match.tool.*, match.instructions, limits);
            const payload = switch (projection) {
                .selected, .rejected => |value| value,
            };
            entry.notice = payload.notice;
            if (projection == .rejected) {
                alloc.free(payload.model_output);
                continue;
            }
            if (payload.model_output.len > remaining) {
                alloc.free(payload.model_output);
                loads.exhausted_at = index;
                break;
            }
            errdefer alloc.free(payload.model_output);
            const name = try alloc.dupe(u8, match.tool.prefixed_name);
            entry.tool = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = match.binding };
            remaining -= payload.model_output.len;
        }
        return loads;
    }

    /// Loads nothing: every match keeps its whole description on the page.
    fn none(alloc: Allocator, count: usize) !SchemaLoads {
        const entries = try alloc.alloc(Entry, count);
        @memset(entries, .{});
        return .{ .entries = entries };
    }

    fn deinit(loads: *SchemaLoads, alloc: Allocator) void {
        for (loads.entries) |entry| {
            if (entry.tool) |tool| tool.deinit(alloc);
            if (entry.notice) |notice| alloc.free(notice);
        }
        alloc.free(loads.entries);
        loads.* = undefined;
    }

    fn loaded(loads: *const SchemaLoads, index: usize) bool {
        return loads.entries[index].tool != null;
    }

    /// Appends the notices of the first `shown` matches, in match order.
    fn appendNotices(loads: *const SchemaLoads, alloc: Allocator, shown: usize, notice: *?[]u8) !void {
        for (loads.entries[0..shown], 0..) |entry, index| {
            if (entry.notice) |message| try appendSearchNotice(alloc, notice, message);
            if (loads.exhausted_at == index) {
                try appendSearchNotice(alloc, notice, "More MCP tools matched than fx could load in one search; the model sees the rest by name only");
            }
        }
    }

    /// Hands over the schemas loaded among the first `shown` matches. Caller
    /// owns the slice and its tools.
    fn take(loads: *SchemaLoads, alloc: Allocator, shown: usize) ![]const tool_mcp_runtime.SelectedTool {
        var count: usize = 0;
        for (loads.entries[0..shown]) |entry| count += @intFromBool(entry.tool != null);
        const out = try alloc.alloc(tool_mcp_runtime.SelectedTool, count);
        var next: usize = 0;
        for (loads.entries[0..shown]) |*entry| {
            if (entry.tool) |tool| {
                out[next] = tool;
                next += 1;
                entry.tool = null;
            }
        }
        return out;
    }
};

fn renderSearchResult(
    alloc: Allocator,
    matches: []const Candidate,
    selected_count: usize,
    total_matches: usize,
    next_cursor: ?[]const u8,
    description_limit: context_limits.Resolved,
    result_limit: context_limits.Resolved,
    loads: *const SchemaLoads,
    arguments: ?*const ArgumentRows,
    observed_bytes: usize,
    limit_triggered: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"tools\":[");
    for (matches[0..selected_count], 0..) |match, index| {
        if (index > 0) try out.writer.writeByte(',');
        try writeToolMetadataJson(alloc, &out.writer, match, description_limit, loads.loaded(index), ArgumentRows.field(arguments, index));
    }
    try out.writer.print(
        "],\"count\":{d},\"total_matches\":{d},\"more_available\":{s},\"next_cursor\":",
        .{ selected_count, total_matches, if (next_cursor != null) "true" else "false" },
    );
    try text_utils.writeJsonCompact(next_cursor, &out.writer);
    if (limit_triggered) {
        try out.writer.print(
            ",\"context_limit\":{{\"name\":\"mcp_search_result_bytes\",\"action\":\"omitted\",\"omitted_count\":{d},\"observed_bytes\":{d},\"effective_bytes\":{d},\"source\":",
            .{ matches.len - selected_count, observed_bytes, result_limit.effectiveBytes() },
        );
        try text_utils.writeJsonCompact(result_limit.source.label(), &out.writer);
        try out.writer.writeAll(",\"override\":\"--context-limit mcp_search_result_bytes=BYTES|off\"}");
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn renderSearchNotice(
    alloc: Allocator,
    matches: []const Candidate,
    selected_count: usize,
    limits: context_limits.Values,
    observed_bytes: usize,
    result_limit_triggered: bool,
    loads: *const SchemaLoads,
) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    for (matches[0..selected_count], 0..) |match, index| {
        // A loaded tool's schema carries its whole description.
        if (loads.loaded(index)) continue;
        const tool = match.tool;
        const encoded_description = try encodeScalarAlloc(alloc, tool.description);
        defer alloc.free(encoded_description);
        if (encoded_description.len <= limits.mcp_description_bytes.effectiveBytes()) continue;
        try out.writer.print("The description of {s} was cut: it is {f}, over ", .{ try toolWords(scratch, match), context_limits.byteAmount(encoded_description.len) });
        try context_limits.writeLimit(&out.writer, .mcp_description_bytes, limits.mcp_description_bytes.effectiveBytes(), "bytes", limits.mcp_description_bytes.source);
        try context_limits.writeChangeHint(&out.writer, .mcp_description_bytes);
        try out.writer.writeByte('\n');
    }
    if (result_limit_triggered) {
        const omitted_count = matches.len - selected_count;
        try out.writer.print("MCP search left out {d} tool{s} (", .{ omitted_count, if (omitted_count == 1) "" else "s" });
        for (matches[selected_count..], 0..) |match, index| {
            if (index > 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(try toolWords(scratch, match));
        }
        try out.writer.print("): the results are {f}, over ", .{context_limits.byteAmount(observed_bytes)});
        try context_limits.writeLimit(&out.writer, .mcp_search_result_bytes, limits.mcp_search_result_bytes.effectiveBytes(), "bytes", limits.mcp_search_result_bytes.source);
        try context_limits.writeChangeHint(&out.writer, .mcp_search_result_bytes);
    }
    return if (out.written().len > 0) try out.toOwnedSlice() else null;
}

/// A match's tool as rows name it, such as "Fixture to echo"; lives in `scratch`.
fn toolWords(scratch: Allocator, match: Candidate) Allocator.Error![]const u8 {
    return tool_words.words(scratch, match.tool.prefixed_name, .{ .server = match.server_name, .tool = match.tool.original_name }, match.server_name);
}

fn writeToolMetadataJson(
    alloc: Allocator,
    writer: *std.Io.Writer,
    match: Candidate,
    description_limit: context_limits.Resolved,
    /// The search loads this tool's schema, which carries its whole
    /// description, so a shortened one here is only a preview.
    schema_loaded: bool,
    arguments: ArgumentsField,
) !void {
    const tool = match.tool;
    const bounded = try boundedEncodedScalar(
        alloc,
        tool.description,
        description_limit.effectiveBytes(),
    );
    defer alloc.free(bounded.text);
    try writer.writeAll("{\"name\":");
    try writeEncodedJsonScalar(alloc, writer, tool.prefixed_name);
    try writer.writeAll(",\"server\":");
    try writeEncodedJsonScalar(alloc, writer, match.server_name);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(bounded.text, writer);
    try writer.writeAll(",\"usage\":[");
    for (tool.tags, 0..) |tag, index| {
        if (index > 0) try writer.writeByte(',');
        try writeEncodedJsonScalar(alloc, writer, tag);
    }
    try writer.writeByte(']');
    if (schema_loaded) {
        try writer.writeAll(",\"schema_loaded\":true");
    } else if (bounded.observed_bytes > description_limit.effectiveBytes()) {
        try writer.print(
            ",\"context_limit\":{{\"name\":\"mcp_description_bytes\",\"action\":\"truncated\",\"observed_bytes\":{d},\"effective_bytes\":{d},\"source\":",
            .{ bounded.observed_bytes, description_limit.effectiveBytes() },
        );
        try text_utils.writeJsonCompact(description_limit.source.label(), writer);
        try writer.writeAll(",\"override\":\"--context-limit mcp_description_bytes=BYTES|off\"}");
    }
    switch (arguments) {
        .none => {},
        // Valid JSON, checked when the rows were chosen.
        .shown => {
            try writer.writeAll(",\"arguments\":");
            try writer.writeAll(tool.input_schema_json);
        },
        .omitted => try writer.writeAll(",\"open_for_arguments\":true"),
    }
    try writer.writeByte('}');
}

const BoundedEncodedScalar = struct {
    text: []u8,
    observed_bytes: usize,
};

fn boundedEncodedScalar(alloc: Allocator, value: []const u8, max_bytes: usize) !BoundedEncodedScalar {
    const encoded = try encodeScalarAlloc(alloc, value);
    errdefer alloc.free(encoded);
    const observed = encoded.len;
    if (observed <= max_bytes) return .{ .text = encoded, .observed_bytes = observed };

    var prefix_len = context_limits.utf8PrefixLength(encoded, max_bytes);
    if (std.mem.findScalarLast(u8, encoded[0..prefix_len], '&')) |amp_index| {
        if (std.mem.findScalar(u8, encoded[amp_index..prefix_len], ';') == null) prefix_len = amp_index;
    }
    return .{ .text = try alloc.realloc(encoded, prefix_len), .observed_bytes = observed };
}

const encodeScalarAlloc = model_context_encoding.scalarAlloc;
const writeEncodedJsonScalar = model_context_encoding.writeJsonScalar;

/// Whether `query` names `identity` as a whole word, ignoring case.
pub fn queryContainsCompleteIdentity(query: []const u8, identity: []const u8) bool {
    if (identity.len == 0 or identity.len > query.len) return false;

    var start: usize = 0;
    while (start <= query.len - identity.len) : (start += 1) {
        const end = start + identity.len;
        if (!std.ascii.eqlIgnoreCase(query[start..end], identity)) continue;
        if (start > 0 and tool_names.isIdentifierByte(query[start - 1])) continue;
        if (end < query.len and tool_names.isIdentifierByte(query[end])) continue;
        return true;
    }
    return false;
}

const AuthenticationRequired = union(enum) {
    /// What the user runs to sign in.
    oauth: []const u8,
    /// The variable to set before starting fx.
    bearer_environment: []const u8,
};

/// The page a search returns when the server it names needs a sign-in.
pub fn writeAuthenticationRequired(alloc: Allocator, server_name: []const u8, required: AuthenticationRequired) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"authentication_required\":{\"server\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, server_name);
    switch (required) {
        .oauth => |guidance| {
            try out.writer.writeAll(",\"interactive\":true,\"message\":");
            try writeEncodedJsonScalar(alloc, &out.writer, guidance);
        },
        .bearer_environment => |variable| {
            try out.writer.writeAll(",\"interactive\":false,\"environment\":");
            try writeEncodedJsonScalar(alloc, &out.writer, variable);
            try out.writer.writeAll(",\"message\":\"Set this environment variable before starting fx.\"");
        },
    }
    try out.writer.writeAll("}}");
    return try out.toOwnedSlice();
}

/// What a server held back for an unset variable says, in the words `toolbox open` and a command's
/// `list` and `search` share. The server needs no login, so none is mentioned.
pub fn missingEnvironmentText(alloc: Allocator, server_name: []const u8, variable: []const u8) Allocator.Error![]u8 {
    return alloc.print("MCP server '{s}' needs {s} set before fx starts.", .{ server_name, variable });
}

/// The page a search returns when the server it names is down.
pub fn writeServerFailure(alloc: Allocator, server_name: []const u8, failure: []const u8) ![]u8 {
    const message = try alloc.print("MCP server '{s}' is unavailable: {s}", .{ server_name, failure });
    defer alloc.free(message);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"server_failed\",\"error\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, message);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

/// A search by a subagent whose view of the session's servers has changed
/// under it: nothing, and why. Its `state` and `error` go to the model as the
/// search of a server that is down gives them.
pub fn writeServersChanged(alloc: Allocator, reason: []const u8) ![]u8 {
    const message = try alloc.print("MCP search is not available to this work: {s}", .{reason});
    defer alloc.free(message);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"servers_changed\",\"error\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, message);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

test "MCP search of a changed view says the servers changed" {
    const alloc = std.testing.allocator;
    const output = try writeServersChanged(alloc, "the servers changed.");
    defer alloc.free(output);
    try std.testing.expectEqualStrings(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"servers_changed\"," ++
            "\"error\":\"MCP search is not available to this work: the servers changed.\"}",
        output,
    );
}

test "MCP search names why the server it names is down" {
    const alloc = std.testing.allocator;
    const output = try writeServerFailure(alloc, "devtools", "MCP server exited with code 1 before completing startup: npm error code E401");
    defer alloc.free(output);
    try std.testing.expectEqualStrings(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"server_failed\"," ++
            "\"error\":\"MCP server 'devtools' is unavailable: MCP server exited with code 1 before completing startup: npm error code E401\"}",
        output,
    );
}

const lexical_relevance = @import("../shared/lexical_relevance.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");

/// Three tools on one server, searched by its inventory.
const SearchFixture = struct {
    names: [3][9]u8 = .{ "mcp_srv_a".*, "mcp_srv_b".*, "mcp_srv_c".* },
    descriptions: [3][3000]u8 = undefined,
    schema: [17]u8 = "{\"type\":\"object\"}".*,
    tools: [3]McpTool = undefined,
    candidates: [3]Candidate = undefined,

    /// Points the tools at the fixture's own storage, so it stays in place
    /// after.
    fn init(f: *SearchFixture, description_bytes: [3]usize) void {
        for (&f.tools, &f.candidates, &f.names, &f.descriptions, description_bytes) |*tool, *candidate, *name, *description, len| {
            @memset(description, 'd');
            tool.* = .{ .original_name = name[8..], .prefixed_name = name, .description = description[0..len], .input_schema_json = &f.schema, .tags = &.{} };
            candidate.* = .{
                .server_name = "srv",
                .instructions = null,
                .tool = tool,
                .binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 },
            };
        }
    }

    fn search(f: *const SearchFixture, alloc: Allocator, limits: context_limits.Values) !tool_mcp_runtime.SearchResult {
        const query = try lexical_relevance.prepare("");
        return rank(alloc, &f.candidates, .{ .query = &query, .kind = .mcp, .server = "srv" }, limits, null);
    }

    fn fullDescription(f: *const SearchFixture, name: []const u8) []const u8 {
        for (f.tools) |tool| if (std.mem.eql(u8, tool.prefixed_name, name)) return tool.description;
        unreachable;
    }
};

fn selectedNamed(result: tool_mcp_runtime.SearchResult, name: []const u8) ?tool_mcp_runtime.SelectedTool {
    for (result.selected_tools) |tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    return null;
}

test "MCP search marks the tools it loads and doesn't call their descriptions truncated" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 3000, 12, 12 });
    var result = try f.search(alloc, .{});
    defer result.deinit(alloc);

    try std.testing.expect(result.notice == null);
    try std.testing.expectEqual(@as(usize, 3), result.selected_tools.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tools.len);
    for (tools) |tool| {
        const name = tool.object.get("name").?.string;
        try std.testing.expect(tool.object.get("schema_loaded").?.bool);
        try std.testing.expect(tool.object.get("context_limit") == null);
        try std.testing.expect(tool.object.get("purpose") == null);
        // The page shows a preview; the loaded schema carries all of it.
        const full = f.fullDescription(name);
        try std.testing.expect(tool.object.get("description").?.string.len <= context_limits.Name.mcp_description_bytes.defaultBytes());
        try std.testing.expect(std.mem.find(u8, selectedNamed(result, name).?.schema_json, full) != null);
    }
}

test "MCP search still reports a description truncated when the schema budget leaves the tool out" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 3000, 3000, 3000 });
    var limits: context_limits.Values = .{};
    // Room for one of the schemas, not two.
    limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = 4096 }, .source = .command_line };
    var result = try f.search(alloc, limits);
    defer result.deinit(alloc);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tools.len);
    try std.testing.expectEqual(@as(usize, 1), result.selected_tools.len);
    const loaded_name = tools[0].object.get("name").?.string;
    try std.testing.expectEqualStrings(loaded_name, result.selected_tools[0].name);
    try std.testing.expect(tools[0].object.get("schema_loaded").?.bool);
    try std.testing.expect(tools[0].object.get("context_limit") == null);

    const notice = result.notice.?;
    var buffer: [64]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, notice, try std.mem.print(&buffer, "The description of Srv to {s} was cut", .{loaded_name[8..]})) == null);
    for (tools[1..]) |tool| {
        try std.testing.expect(tool.object.get("schema_loaded") == null);
        const limit = tool.object.get("context_limit").?.object;
        try std.testing.expectEqualStrings("mcp_description_bytes", limit.get("name").?.string);
        try std.testing.expectEqualStrings("truncated", limit.get("action").?.string);
        const named = try std.mem.print(&buffer, "The description of Srv to {s} was cut", .{tool.object.get("name").?.string[8..]});
        try std.testing.expect(std.mem.find(u8, notice, named) != null);
    }
    try std.testing.expect(std.mem.find(u8, notice, "More MCP tools matched than fx could load in one search; the model sees the rest by name only") != null);
    try std.testing.expect(std.mem.find(u8, notice, " was cut: it is ") != null);
    try std.testing.expect(std.mem.find(u8, notice, " bytes, the mcp_description_bytes limit set by default; change it with --context-limit mcp_description_bytes=BYTES|off") != null);
    for ([_][]const u8{ "[context]", "observed=", "effective=", "source=" }) |code| try std.testing.expect(std.mem.find(u8, notice, code) == null);
}

test "MCP search names a description of one byte over its limit in the singular" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 1, 1, 1 });
    var limits: context_limits.Values = .{};
    limits.mcp_description_bytes = .{ .value = .{ .bytes = 0 }, .source = .command_line };
    // No schema fits, so every description is shown cut.
    limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = 0 }, .source = .command_line };
    var result = try f.search(alloc, limits);
    defer result.deinit(alloc);
    const notice = result.notice.?;
    try std.testing.expect(std.mem.find(u8, notice, " was cut: it is 1 byte, over 0 bytes, the mcp_description_bytes limit") != null);
    try std.testing.expect(std.mem.find(u8, notice, "1 bytes") == null);
}

test "MCP search loads only the schemas of the tools its page has room for" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 12, 12, 12 });
    var whole = try f.search(alloc, .{});
    const whole_bytes = whole.model_output.len;
    whole.deinit(alloc);

    var limits: context_limits.Values = .{};
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = whole_bytes - 1 }, .source = .command_line };
    var result = try f.search(alloc, limits);
    defer result.deinit(alloc);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expect(tools.len < 3);
    try std.testing.expectEqualStrings("omitted", parsed.value.object.get("context_limit").?.object.get("action").?.string);
    try std.testing.expectEqual(tools.len, result.selected_tools.len);
    for (tools, result.selected_tools) |tool, selected| {
        try std.testing.expectEqualStrings(tool.object.get("name").?.string, selected.name);
        try std.testing.expect(tool.object.get("schema_loaded").?.bool);
    }
    try std.testing.expect(std.mem.find(u8, result.notice.?, "MCP search left out ") != null);
    try std.testing.expect(std.mem.find(u8, result.notice.?, " bytes, the mcp_search_result_bytes limit set on the command line; change it with --context-limit mcp_search_result_bytes=BYTES|off") != null);
    for ([_][]const u8{ "[context]", "observed=", "effective=", "source=" }) |code| try std.testing.expect(std.mem.find(u8, result.notice.?, code) == null);
}

fn searchUnderPressure(alloc: Allocator) !void {
    var f: SearchFixture = .{};
    f.init(.{ 3000, 3000, 12 });
    var limits: context_limits.Values = .{};
    limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = 4096 }, .source = .command_line };
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 1800 }, .source = .command_line };
    // The page's writer reports a failed allocation as WriteFailed.
    var result = f.search(alloc, limits) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    defer result.deinit(alloc);
    try std.testing.expect(result.selected_tools.len > 0);
}

test "MCP search frees every loaded schema and notice when memory runs out partway" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, searchUnderPressure, .{});
}

/// Text a server may send in a description: plain words, the characters the
/// model encoding escapes, and multibyte UTF-8, so a cut can land inside a
/// sequence or an entity.
const fuzz_text_pieces = [_][]const u8{ "a", "word ", "&", "<", ">", "\"", "\\", "\n", "\x01", "\u{e9}", "\u{20ac}", "\u{6f22}", "\u{1f600}", "&amp;", "</tool>" };

fn fuzzText(smith: *std.testing.Smith, buffer: []u8) []u8 {
    const target: usize = smith.valueRangeAtMost(u16, 0, @intCast(buffer.len));
    var len: usize = 0;
    while (len < target) {
        const piece = fuzz_text_pieces[smith.index(fuzz_text_pieces.len)];
        var repeats: usize = smith.valueRangeAtMost(u16, 1, 256);
        while (repeats > 0 and len + piece.len <= buffer.len) : (repeats -= 1) {
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        if (len + piece.len > buffer.len) break;
    }
    return buffer[0..len];
}

fn fuzzLimit(smith: *std.testing.Smith, name: context_limits.Name, max_bytes: u16) context_limits.Resolved {
    return switch (smith.valueRangeAtMost(u8, 0, 8)) {
        0 => .{ .value = .off, .source = .command_line },
        1, 2 => .{ .value = .{ .bytes = name.defaultBytes() }, .source = .compiled_default },
        else => .{ .value = .{ .bytes = smith.valueRangeAtMost(u16, 0, max_bytes) }, .source = .command_line },
    };
}

fn fuzzSearchPage(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const max_tools = 6;
    var names: [max_tools][9]u8 = undefined;
    var descriptions: [max_tools][3000]u8 = undefined;
    var schemas: [max_tools][1200]u8 = undefined;
    var instruction_buffer: [3000]u8 = undefined;
    var tools: [max_tools]McpTool = undefined;
    var candidates: [max_tools]Candidate = undefined;

    const count: usize = smith.valueRangeAtMost(u8, 0, max_tools);
    const instructions: ?[]const u8 = if (smith.boolWeighted(1, 1)) fuzzText(smith, &instruction_buffer) else null;
    for (0..count) |index| {
        const name = try std.mem.print(&names[index], "mcp_srv_{d}", .{index});
        const schema_open = "{\"type\":\"object\",\"description\":\"";
        const padding: usize = smith.valueRangeAtMost(u16, 0, schemas[index].len - schema_open.len - 2);
        const schema = schemas[index][0 .. schema_open.len + padding + 2];
        @memcpy(schema[0..schema_open.len], schema_open);
        @memset(schema[schema_open.len..][0..padding], 'x');
        @memcpy(schema[schema_open.len + padding ..], "\"}");
        tools[index] = .{
            .original_name = name[8..],
            .prefixed_name = name,
            .description = fuzzText(smith, &descriptions[index]),
            .input_schema_json = schema,
            .tags = &.{},
        };
        candidates[index] = .{
            .server_name = "srv",
            .instructions = instructions,
            .tool = &tools[index],
            .binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 },
        };
    }
    var limits: context_limits.Values = .{};
    limits.mcp_description_bytes = fuzzLimit(smith, .mcp_description_bytes, 2048);
    limits.mcp_search_result_bytes = fuzzLimit(smith, .mcp_search_result_bytes, 24 * 1024);
    limits.mcp_selected_schema_bytes = fuzzLimit(smith, .mcp_selected_schema_bytes, 16 * 1024);
    limits.mcp_server_instructions_bytes = fuzzLimit(smith, .mcp_server_instructions_bytes, 4096);
    const query = try lexical_relevance.prepare("");
    const request: capability_retrieval.Request = .{
        .query = &query,
        .kind = .mcp,
        .server = "srv",
        .limit = smith.valueRangeAtMost(u8, 1, capability_retrieval.max_limit),
    };
    var result = rank(alloc, candidates[0..count], request, limits, null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.TestUnexpectedError,
    };
    defer result.deinit(alloc);
    try expectConsistentSearchPage(alloc, result, tools[0..count], instructions, limits);
}

/// The page, its notice, and its loaded schemas agree: each tool the page
/// marks loaded is the next loaded schema, which carries the tool's whole
/// description, and only a tool left unloaded is called truncated. With the
/// server's instructions after it, the schema's description drops its
/// trailing whitespace, as `selected_schema.project` writes it.
fn expectConsistentSearchPage(
    alloc: Allocator,
    result: tool_mcp_runtime.SearchResult,
    tools: []const McpTool,
    instructions: ?[]const u8,
    limits: context_limits.Values,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const shown = parsed.value.object.get("tools").?.array.items;
    if (result.model_output.len > limits.mcp_search_result_bytes.effectiveBytes()) {
        try std.testing.expectEqual(@as(usize, 0), shown.len);
    }
    var loaded: usize = 0;
    var schema_bytes: usize = 0;
    for (shown) |entry| {
        const object = entry.object;
        const name = object.get("name").?.string;
        const tool = for (tools) |candidate| {
            if (std.mem.eql(u8, candidate.prefixed_name, name)) break candidate;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(object.get("purpose") == null);
        var words_state = std.heap.ArenaAllocator.init(alloc);
        defer words_state.deinit();
        const words = try tool_words.words(words_state.allocator(), name, .{ .server = "srv", .tool = tool.original_name }, "srv");
        const line = try std.mem.concat(words_state.allocator(), u8, &.{ "The description of ", words, " was cut" });
        const in_notice = if (result.notice) |notice| std.mem.find(u8, notice, line) != null else false;
        if (object.get("schema_loaded")) |flag| {
            try std.testing.expect(flag.bool);
            try std.testing.expect(object.get("context_limit") == null);
            try std.testing.expect(!in_notice);
            try std.testing.expect(loaded < result.selected_tools.len);
            const selected = result.selected_tools[loaded];
            try std.testing.expectEqualStrings(name, selected.name);
            var schema = try std.json.parseFromSlice(std.json.Value, alloc, selected.schema_json, .{});
            defer schema.deinit();
            const described = if (instructions != null) std.mem.trimEnd(u8, tool.description, &std.ascii.whitespace) else tool.description;
            const encoded_described = try encodeScalarAlloc(alloc, described);
            defer alloc.free(encoded_described);
            try std.testing.expect(std.mem.startsWith(u8, schema.value.object.get("description").?.string, encoded_described));
            schema_bytes += selected.schema_json.len;
            loaded += 1;
        } else {
            const encoded = try encodeScalarAlloc(alloc, tool.description);
            defer alloc.free(encoded);
            const truncated = encoded.len > limits.mcp_description_bytes.effectiveBytes();
            try std.testing.expectEqual(truncated, object.get("context_limit") != null);
            try std.testing.expectEqual(truncated, in_notice);
        }
    }
    try std.testing.expectEqual(loaded, result.selected_tools.len);
    try std.testing.expect(schema_bytes <= limits.mcp_selected_schema_bytes.effectiveBytes());
}

/// The reads of `fuzzText` that make a text of `piece` said `repeats` times.
fn fuzzTextSeed(comptime piece: []const u8, comptime repeats: u16) [3]@import("fuzz_seed").Read {
    const at = for (fuzz_text_pieces, 0..) |known, i| {
        if (std.mem.eql(u8, known, piece)) break i;
    } else @compileError("not a fuzz text piece: " ++ piece);
    return .{ .{ .int = piece.len * repeats }, .{ .int = at }, .{ .int = repeats } };
}

test "MCP search pages agree with the schemas they load under fuzzed tools and limits" {
    const fuzz_seed = @import("fuzz_seed");
    const Read = fuzz_seed.Read;
    // A limit is its kind (0 off, 1 the default, 3 a byte count) and, for a byte count, the bytes.
    const default_limit = [_]Read{.{ .int = 1 }};
    const wide_tool = comptime [_]Read{.{ .int = 1166 }} ++ fuzzTextSeed("\x01", 1);
    const seeds = [_][]const u8{
        "",
        // Three tools under server instructions: the schema budget loads the first, whose
        // description is past the description limit, and the others are cut.
        fuzz_seed.encode(&([_]Read{ .{ .int = 3 }, .{ .int = 1 } } ++ fuzzTextSeed("</tool>", 3) ++
            [_]Read{.{ .int = 0 }} ++ fuzzTextSeed("\u{1f600}", 30) ++
            [_]Read{.{ .int = 500 }} ++ fuzzTextSeed("word ", 40) ++
            [_]Read{.{ .int = 1166 }} ++ fuzzTextSeed("&amp;", 200) ++
            [_]Read{ .{ .int = 3 }, .{ .int = 64 } } ++ default_limit ++ [_]Read{ .{ .int = 3 }, .{ .int = 300 }, .{ .int = 0 }, .{ .int = 3 } })),
        // Six tools with no instructions and the widest schemas, under budgets that load none: each
        // one-byte description, encoded as \u0001, is one byte past the description limit.
        fuzz_seed.encode(&([_]Read{ .{ .int = 6 }, .{ .int = 0 } } ++
            wide_tool ++ wide_tool ++ wide_tool ++ wide_tool ++ wide_tool ++ wide_tool ++
            [_]Read{ .{ .int = 3 }, .{ .int = 5 }, .{ .int = 3 }, .{ .int = 2000 }, .{ .int = 3 }, .{ .int = 0 } } ++ default_limit ++ [_]Read{.{ .int = 20 }})),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzSearchPage, &seeds);
    try std.testing.fuzz({}, fuzzSearchPage, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_search_page.*) });
}

fn searchWithArguments(f: *const SearchFixture, alloc: Allocator, limits: context_limits.Values) !tool_mcp_runtime.SearchResult {
    const query = try lexical_relevance.prepare("");
    return rank(alloc, &f.candidates, .{ .query = &query, .kind = .mcp, .server = "srv", .load_schemas = false, .schemas_in_result = true }, limits, null);
}

test "a page with room for no row offers no cursor, so a search never hands back its own page" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 100, 100, 100 });
    var limits: context_limits.Values = .{};
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 64 }, .source = .command_line };
    var result = try searchWithArguments(&f, alloc, limits);
    defer result.deinit(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const page = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 0), page.get("tools").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 3), page.get("total_matches").?.integer);
    try std.testing.expect(page.get("next_cursor").? == .null);
    try std.testing.expectEqual(@as(i64, 3), page.get("context_limit").?.object.get("omitted_count").?.integer);
}

test "a search of one server finds its tools by their own words, and a search of every server by the server's name" {
    const alloc = std.testing.allocator;
    const alias_texts = [_][]const u8{ "mcp_shop_get_receipt", "mcp_shop_list_orders", "mcp_shop_echo" };
    const description_texts = [_][]const u8{ "Return a printable invoice for one order.", "List the orders of one customer.", "Echo shop text back." };
    var aliases: [3][24]u8 = undefined;
    var descriptions: [3][48]u8 = undefined;
    var schema = "{\"type\":\"object\"}".*;
    var tools: [3]McpTool = undefined;
    var candidates: [3]Candidate = undefined;
    // Tagged as the catalog tags a listed tool: "mcp", then the server's and
    // the tool's names.
    var tags_made: usize = 0;
    defer for (tools[0..tags_made]) |tool| {
        for (tool.tags) |tag| alloc.free(tag);
        alloc.free(tool.tags);
    };
    for (&tools, &candidates, &aliases, alias_texts, &descriptions, description_texts) |*tool, *candidate, *alias, alias_text, *description, text| {
        @memcpy(alias[0..alias_text.len], alias_text);
        @memcpy(description[0..text.len], text);
        const name = alias["mcp_shop_".len..alias_text.len];
        tool.* = .{ .original_name = name, .prefixed_name = alias[0..alias_text.len], .description = description[0..text.len], .input_schema_json = &schema, .tags = try tool_names.tagsFor(alloc, "shop", name) };
        tags_made += 1;
        candidate.* = .{
            .server_name = "shop",
            // The server's own instructions, the same for each of its tools.
            .instructions = "Use the shop server for any receipt.",
            .tool = tool,
            .binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 },
        };
    }
    const Case = struct { server: ?[]const u8, query: []const u8, found: []const []const u8 };
    const cases = [_]Case{
        .{ .server = "shop", .query = "shop whalebone zzz", .found = &.{} },
        // The instructions name the server and its words for every tool, so
        // they say nothing about which tool fits.
        .{ .server = "shop", .query = "receipt", .found = &.{"mcp_shop_get_receipt"} },
        .{ .server = "shop", .query = "shop receipt extra", .found = &.{} },
        .{ .server = "shop", .query = "shop invoice", .found = &.{"mcp_shop_get_receipt"} },
        .{ .server = "shop", .query = "shop invoice extra", .found = &.{} },
        // Its own description holds the server's name, which counts there.
        .{ .server = "shop", .query = "shop text", .found = &.{"mcp_shop_echo"} },
        .{ .server = "shop", .query = "shop", .found = &.{ "mcp_shop_echo", "mcp_shop_get_receipt", "mcp_shop_list_orders" } },
        .{ .server = null, .query = "shop invoice", .found = &.{ "mcp_shop_get_receipt", "mcp_shop_echo", "mcp_shop_list_orders" } },
    };
    for (cases) |case| {
        const query = try lexical_relevance.prepare(case.query);
        var result = try rank(alloc, &candidates, .{ .query = &query, .kind = .mcp, .server = case.server, .limit = capability_retrieval.max_limit, .relevance_policy = .intent, .load_schemas = false, .schemas_in_result = true }, .{}, null);
        defer result.deinit(alloc);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
        defer parsed.deinit();
        const rows = parsed.value.object.get("tools").?.array.items;
        std.testing.expectEqual(case.found.len, rows.len) catch |err| {
            std.debug.print("server={?s} query=\"{s}\": {s}\n", .{ case.server, case.query, result.model_output });
            return err;
        };
        for (case.found, rows) |name, row| try std.testing.expectEqualStrings(name, row.object.get("name").?.string);
    }
}

test "a search with arguments in its result gives each row its tool's input schema and loads none" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 100, 100, 100 });
    var result = try searchWithArguments(&f, alloc, .{});
    defer result.deinit(alloc);
    // Nothing is loaded for the next step: the tools fx sends never change.
    try std.testing.expectEqual(@as(usize, 0), result.selected_tools.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tools.len);
    for (tools) |tool| {
        try std.testing.expectEqualStrings("object", tool.object.get("arguments").?.object.get("type").?.string);
        try std.testing.expect(tool.object.get("open_for_arguments") == null);
        try std.testing.expect(tool.object.get("schema_loaded") == null);
    }
}

test "a page with room for one row's arguments keeps every row and gives them to the first" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 100, 100, 100 });
    // The page with no arguments at all: no schema fits the one-tool budget.
    var none_limits: context_limits.Values = .{};
    none_limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = 1 }, .source = .command_line };
    var none = try searchWithArguments(&f, alloc, none_limits);
    defer none.deinit(alloc);
    // A row's arguments take this much more room than its open_for_arguments.
    const extra = ",\"arguments\":{\"type\":\"object\"}".len - ",\"open_for_arguments\":true".len;
    var limits: context_limits.Values = .{};
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = none.model_output.len + extra }, .source = .command_line };
    var result = try searchWithArguments(&f, alloc, limits);
    defer result.deinit(alloc);
    try std.testing.expect(result.model_output.len <= none.model_output.len + extra);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("context_limit") == null);
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tools.len);
    try std.testing.expect(tools[0].object.get("arguments") != null);
    for (tools[1..]) |tool| {
        try std.testing.expect(tool.object.get("arguments") == null);
        try std.testing.expect(tool.object.get("open_for_arguments").?.bool);
    }
}

test "a tool whose schema isn't valid JSON is opened for its arguments, never pasted into the page" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 100, 100, 100 });
    var broken_schema = "{\"type\":".*;
    f.tools[1].input_schema_json = &broken_schema;
    var result = try searchWithArguments(&f, alloc, .{});
    defer result.deinit(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    for (parsed.value.object.get("tools").?.array.items) |tool| {
        const broken = std.mem.eql(u8, tool.object.get("name").?.string, "mcp_srv_b");
        try std.testing.expectEqual(broken, tool.object.get("arguments") == null);
        try std.testing.expectEqual(broken, tool.object.get("open_for_arguments") != null);
    }
}

test "at every page budget, the rows that show arguments come first, have no room to spare, and fit" {
    const alloc = std.testing.allocator;
    var f: SearchFixture = .{};
    f.init(.{ 300, 60, 900 });
    const extra = ",\"arguments\":{\"type\":\"object\"}".len - ",\"open_for_arguments\":true".len;
    var budget: usize = 64;
    while (budget <= 4096) : (budget += 13) {
        var limits: context_limits.Values = .{};
        limits.mcp_description_bytes = .{ .value = .{ .bytes = 256 }, .source = .command_line };
        limits.mcp_search_result_bytes = .{ .value = .{ .bytes = budget }, .source = .command_line };
        var result = try searchWithArguments(&f, alloc, limits);
        defer result.deinit(alloc);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("tools").?.array.items;
        if (tools.len > 0) try std.testing.expect(result.model_output.len <= budget);
        var without = false;
        for (tools) |tool| {
            const has = tool.object.get("arguments") != null;
            // Exactly one of the two, and no row with arguments after one without.
            try std.testing.expect(has != (tool.object.get("open_for_arguments") != null));
            if (has) try std.testing.expect(!without) else without = true;
        }
        // The first row without arguments had no room for them: every schema
        // here is valid, so its arguments would have put the page over.
        if (without) try std.testing.expect(result.model_output.len + extra > budget);
        try std.testing.expectEqual(@as(usize, 0), result.selected_tools.len);
    }
}
