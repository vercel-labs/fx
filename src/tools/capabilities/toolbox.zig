//! The `toolbox` tool: opens, runs, and searches what the toolbox menu lists
//! (`src/core/tooling/toolbox.zig`).
//!
//! It never adds anything to the tools fx sends. What it opens comes back as
//! its result, at the end of the conversation, so every later request starts
//! with exactly the bytes of the earlier ones (`tests/tla/toolbox/Toolbox.tla`
//! ToolsFixed and PrefixStable). A run reaches the real MCP tool through the
//! same permission check and call as a shell command's `fx mcp call`
//! (`src/core/tooling/mcp_call_capability.zig`): the configured and saved
//! rules, the prompt, and automatic review all see the real tool
//! (RunNeedsAdmission). A run does not need an earlier open, so compaction
//! strands nothing (RunWorksWhenAllowed).
const std = @import("std");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const core_types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const mcp_call_capability = @import("../../core/tooling/mcp_call_capability.zig");
const capability_retrieval = @import("../../core/tooling/capability_retrieval.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const lexical_relevance = @import("../../core/shared/lexical_relevance.zig");
const capability_search_impl = @import("capability_search.zig");
const skill_impl = @import("../skills/skill.zig");
const skill_invocation = @import("../../core/skills/skill_invocation.zig");
const toolbox_core = @import("../../core/tooling/toolbox.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const Action = enum { open, run, search };

const Input = struct {
    action: Action,
    /// The entry to open, the tool to run, or what to search for.
    target: []u8,
    /// A file inside a skill, for open.
    resource: ?[]u8 = null,
    /// Where to continue reading a skill file, for open.
    offset: ?u64 = null,
    /// The MCP server to search, for search.
    server: ?[]u8 = null,
    /// Which menu heading the name to open is under, for a name under more
    /// than one.
    kind: ?toolbox_core.Kind = null,
    /// How many matches a search returns.
    limit: usize = capability_retrieval.default_limit,
    /// An earlier search's next_cursor, for its next page.
    cursor: ?[]u8 = null,
    /// The run's arguments as a JSON object.
    arguments_json: []u8,

    fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.target);
        if (self.resource) |value| alloc.free(value);
        if (self.server) |value| alloc.free(value);
        if (self.cursor) |value| alloc.free(value);
        alloc.free(self.arguments_json);
        self.* = undefined;
    }
};

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn failure(alloc: Allocator, message: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try alloc.dupe(u8, message) };
}

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "toolbox arguments must be valid JSON"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failure(ctx.allocator, "toolbox arguments must be an object");
    const args = parsed.value.object;

    var action: ?Action = null;
    var target: []const u8 = "";
    for ([_]Action{ .open, .run, .search }) |candidate| {
        const value = args.get(@tagName(candidate)) orelse continue;
        if (value != .string) return failure(ctx.allocator, "toolbox open, run, and search take a string");
        // An empty search of one server lists its tools; that is checked
        // once server is read.
        if (candidate != .search and std.mem.trim(u8, value.string, " \t\r\n").len == 0) return failure(ctx.allocator, "toolbox open and run must not be empty");
        if (action != null) return failure(ctx.allocator, "toolbox takes exactly one of open, run, or search");
        action = candidate;
        target = value.string;
    }
    const chosen = action orelse return failure(ctx.allocator, "toolbox needs one of open, run, or search");

    const resource_value = args.get("resource");
    if (resource_value) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox resource goes with open");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox resource must be a file name inside the skill");
    }
    const server_value = args.get("server");
    if (server_value) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox server goes with search");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox server must be an MCP server's name");
    }
    const offset_value = args.get("offset");
    if (offset_value) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox offset goes with open");
        if (value != .integer or value.integer < 0) return failure(ctx.allocator, "toolbox offset must be a non-negative integer");
    }
    var arguments_value = args.get("arguments");
    if (arguments_value) |value| {
        if (chosen != .run) return failure(ctx.allocator, "toolbox arguments go with run");
        // The same reading as toolbox_core.carriedCall, which carries the run.
        arguments_value = (try toolbox_core.runArguments(parsed.arena.allocator(), value)) orelse
            return failure(ctx.allocator, "toolbox arguments must be an object");
    }
    var kind: ?toolbox_core.Kind = null;
    if (args.get("kind")) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox kind goes with open");
        if (value != .string) return failure(ctx.allocator, "toolbox kind must be skill, mcp_server, or tool");
        kind = std.meta.stringToEnum(toolbox_core.Kind, value.string) orelse
            return failure(ctx.allocator, "toolbox kind must be skill, mcp_server, or tool");
    }
    var limit: usize = capability_retrieval.default_limit;
    if (args.get("limit")) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox limit goes with search");
        if (value != .integer or value.integer < 1 or value.integer > capability_retrieval.max_limit) {
            return failure(ctx.allocator, std.fmt.comptimePrint("toolbox limit must be a whole number from 1 to {d}", .{capability_retrieval.max_limit}));
        }
        limit = @intCast(value.integer);
    }
    const cursor_value = args.get("cursor");
    if (cursor_value) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox cursor goes with search");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox cursor must be an earlier search's next_cursor");
        // Skills and MCP tools page apart, so a cursor pages one server's.
        if (server_value == null) return failure(ctx.allocator, "toolbox cursor goes with a search of one server: pass the same server again");
    }
    if (chosen == .search) {
        if (std.mem.trim(u8, target, " \t\r\n").len == 0) {
            if (server_value == null) return failure(ctx.allocator, "toolbox search needs what you are looking for. To list one MCP server's tools, give its name as server and leave search empty.");
            target = "";
        }
        _ = lexical_relevance.prepare(target) catch return failure(ctx.allocator, "toolbox search is too long");
    }

    const owned_target = try ctx.allocator.dupe(u8, target);
    errdefer ctx.allocator.free(owned_target);
    const resource = if (resource_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (resource) |value| ctx.allocator.free(value);
    const server = if (server_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (server) |value| ctx.allocator.free(value);
    const cursor = if (cursor_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (cursor) |value| ctx.allocator.free(value);
    const arguments_json = if (arguments_value) |value| arguments: {
        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer out.deinit();
        text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
        break :arguments try out.toOwnedSlice();
    } else try ctx.allocator.dupe(u8, "{}");
    errdefer ctx.allocator.free(arguments_json);

    const input = try ctx.allocator.create(Input);
    input.* = .{
        .action = chosen,
        .target = owned_target,
        .resource = resource,
        .offset = if (offset_value) |value| @intCast(value.integer) else null,
        .server = server,
        .kind = kind,
        .limit = limit,
        .cursor = cursor,
        .arguments_json = arguments_json,
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    return switch (input.action) {
        .open => open(ctx, input),
        .run => run(ctx, input),
        .search => search(ctx, input),
    };
}

/// A skill location: as the menu gives a skill whose name another shares,
/// or the path toolbox search reports.
fn isSkillLocation(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "skill:") or std.Io.Dir.path.isAbsolute(target);
}

fn hasSkill(ctx: tool_dispatch.DispatchContext, name: []const u8) bool {
    if (isSkillLocation(name)) return true;
    const locations = ctx.skill_locations orelse return false;
    for (locations.skills) |skill| {
        if (skill.disable_model_invocation) continue;
        if (std.mem.eql(u8, skill.name, name)) return true;
    }
    return false;
}

/// A server with at most this many tools opens with all of them and their
/// arguments; a bigger one opens with its list, to search for what is needed.
const small_server_tools: usize = 10;
/// The most the tools of a server that opens whole may take, arguments and all.
const small_server_bytes: usize = 8 * 1024;

/// A skill's instructions, a tool's arguments, or an MCP server's tools.
/// `kind` picks one, and skill-only arguments (`resource` or `offset`) pick a
/// skill. Otherwise a name is opened as what the menu lists it under, looked up
/// as a visible skill, a tool, then a server; a visible skill's name the menu
/// also lists as a server or tool opens nothing and names both, since either
/// could be meant (`toolbox.lookupOf` decides it in the same order). A name
/// admitted as a behind-toolbox built-in, an MCP tool, or a listed MCP server
/// never falls through to reading a skill.
fn open(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.kind) |kind| return switch (kind) {
        .skill => openSkillOrNothing(ctx, input),
        .tool => (try openTool(ctx, input)) orelse nothingNamed(ctx, "tool", input.target),
        .mcp_server => (try openServer(ctx, input)) orelse (try changedServer(ctx, input.target)) orelse nothingNamed(ctx, "MCP server", input.target),
    };
    if (input.resource != null or input.offset != null) return openSkillOrNothing(ctx, input);
    if (hasSkill(ctx, input.target)) {
        if (alsoListedAs(ctx, input.target)) |other| return tool_dispatch.failureWithScalar(
            ctx,
            "{f} is in the toolbox menu as a skill and as {s}. Open it again with kind \"skill\" or kind \"{s}\".",
            .{ model_context_encoding.scalar(input.target), if (other == .mcp_server) "an MCP server" else "a tool", @tagName(other) },
        );
        return openSkillOrNothing(ctx, input);
    }
    if (try openTool(ctx, input)) |result| return result;
    if (try openServer(ctx, input)) |result| return result;
    if (try changedServer(ctx, input.target)) |result| return result;
    if (alsoListedAs(ctx, input.target)) |listed| return nothingNamed(
        ctx,
        if (listed == .mcp_server) "MCP server" else "tool",
        input.target,
    );
    if (core_types.isMcpToolName(input.target)) return nothingNamed(ctx, "tool", input.target);
    // A skill installed since the turn started, or a manual-only skill, isn't
    // in the visible menu; reading it by name finds it (and lookupOf admitted
    // it under `skill`).
    return openSkillOrNothing(ctx, input);
}

/// The other heading the menu lists skill `name` under, if any. A location
/// names one skill only.
fn alsoListedAs(ctx: tool_dispatch.DispatchContext, name: []const u8) ?toolbox_core.Kind {
    if (isSkillLocation(name)) return null;
    for (ctx.toolbox_mcp_servers) |server| if (std.mem.eql(u8, server, name)) return .mcp_server;
    for (ctx.toolbox_behind) |tool| if (std.mem.eql(u8, tool, name)) return .tool;
    return null;
}

/// What `toolbox {open}` says of a server its menu lists when a subagent's
/// view of the session's servers has changed under it: that, and not that no
/// such server is in the menu. Null for any other name, or any other view.
fn changedServer(ctx: tool_dispatch.DispatchContext, name: []const u8) Allocator.Error!?tool_dispatch.ToolResult {
    if (!tool_dispatch.mcpViewChanged(ctx)) return null;
    const listed = for (ctx.toolbox_mcp_servers) |server| {
        if (std.mem.eql(u8, server, name)) break true;
    } else false;
    if (!listed) return null;
    return try tool_dispatch.failureWithScalar(
        ctx,
        "MCP server {f} is not available to this work: {s}",
        .{ model_context_encoding.scalar(name), tool_mcp_runtime.servers_changed_reason },
    );
}

fn nothingNamed(ctx: tool_dispatch.DispatchContext, noun: []const u8, name: []const u8) Allocator.Error!tool_dispatch.ToolResult {
    return tool_dispatch.failureWithScalar(
        ctx,
        "No {s} named {f} is in the toolbox menu. Use toolbox search to find it.",
        .{ noun, model_context_encoding.scalar(name) },
    );
}

/// A built-in or MCP tool's definition, or null when no tool has `name`.
fn openTool(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const runner = ctx.toolbox_run orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const described = runner.describe(arena_state.allocator(), input.target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const description = described orelse return null;
    switch (description) {
        .definition => |definition| {
            if (definition.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
            return .{ .success = try ctx.allocator.print(
                "{s}\nRun it with toolbox run: \"{s}\" and arguments matching this schema.",
                .{ definition.json, input.target },
            ) };
        },
        .unavailable => |why| {
            if (why.display) |plain| {
                tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
            }
            return .{ .failure = try ctx.allocator.dupe(u8, why.model) };
        },
    }
}

/// An MCP server's tools, or null when no server has `name`. A small server
/// gives every tool with its arguments, so the model can run one next; a
/// bigger one gives its list, and the model searches it for the tools it
/// needs rather than loading every schema.
fn openServer(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const capability = ctx.mcp_call_capability orelse return null;
    if (try smallServerTools(ctx, input.target)) |page| {
        defer ctx.allocator.free(page);
        return .{ .success = try ctx.allocator.print(
            "Tools of MCP server {s}, each with its arguments:\n{s}\n" ++
                "Run one with toolbox run: its name and arguments matching its schema.",
            .{ input.target, page },
        ) };
    }
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const flag = ctx.cancel_flag orelse &cancel;
    const listed = capability.lookup(arena, .{ .list = input.target }, flag) catch |err| return try lookupError(ctx, input.target, err);
    if (listed.status != .ok) return null;
    return .{ .success = try ctx.allocator.print(
        "Tools of MCP server {s}, one per line with what it does:\n{s}\n" ++
            "Search this server for the tools you need, with toolbox search and server \"{s}\", which gives their arguments. " ++
            "Then run one with toolbox run. Or open one tool by its name.",
        .{ input.target, std.mem.trimEnd(u8, listed.bytes, "\n"), input.target },
    ) };
}

/// The search page of every tool of menu server `server`, each with its
/// arguments, or null when the server isn't in the menu, has more than
/// `small_server_tools` tools, or they and their arguments don't fit in
/// `small_server_bytes`. The caller owns the page.
fn smallServerTools(ctx: tool_dispatch.DispatchContext, server: []const u8) tool_dispatch.DispatchError!?[]u8 {
    const listed = for (ctx.toolbox_mcp_servers) |name| {
        if (std.mem.eql(u8, name, server)) break true;
    } else false;
    if (!listed) return null;
    const runtime_context = ctx.mcp_ctx orelse return null;
    const search_tools = ctx.mcp_search_tools orelse return null;
    const everything = lexical_relevance.prepare("") catch return null;
    var limits = ctx.context_limits;
    limits.mcp_search_result_bytes.value = .{ .bytes = @min(small_server_bytes, limits.mcp_search_result_bytes.effectiveBytes()) };
    var result = search_tools(runtime_context, ctx.allocator, .{
        .query = &everything,
        .kind = .mcp,
        .server = server,
        // One past the most, to tell a small server from a bigger one.
        .limit = small_server_tools + 1,
        .load_schemas = false,
        .schemas_in_result = true,
    }, ctx.mcp_permission_rules, limits, ctx.mcp_access, ctx.cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return null,
    };
    defer result.deinit(ctx.allocator);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    if (!try wholeWithArguments(arena_state.allocator(), result.model_output)) return null;
    if (result.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
    return try ctx.allocator.dupe(u8, result.model_output);
}

/// Whether search page `page` holds every tool it found, no more than
/// `small_server_tools`, each with its arguments.
fn wholeWithArguments(arena: Allocator, page: []const u8) Allocator.Error!bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, page, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    if (parsed.object.get("state") != null or parsed.object.get("context_limit") != null) return false;
    const tools = parsed.object.get("tools") orelse return false;
    const total = parsed.object.get("total_matches") orelse return false;
    if (tools != .array or total != .integer) return false;
    if (tools.array.items.len == 0 or tools.array.items.len > small_server_tools) return false;
    if (total.integer != @as(i64, @intCast(tools.array.items.len))) return false;
    for (tools.array.items) |tool| {
        if (tool != .object or tool.object.get("arguments") == null) return false;
    }
    return true;
}

/// A skill's instructions. A skill fx found and couldn't read, such as a
/// name two skills share, says why; a name or location no skill has gets the
/// menu's next step, by the name the model gave.
fn openSkillOrNothing(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const result = try openSkill(ctx, input);
    if (result != .failure or !skill_invocation.isNotFound(result.failure)) return result;
    result.deinit(ctx.allocator);
    return tool_dispatch.failureWithScalar(
        ctx,
        "Nothing named {f} is in the toolbox menu. Use toolbox search to find it.",
        .{model_context_encoding.scalar(input.target)},
    );
}

fn openSkill(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const chunked = input.offset != null or ctx.context_limits.skill_chunk_bytes.source != .compiled_default;
    const location = try skillLocation(ctx, arena_state.allocator(), input, chunked);
    var args: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer args.deinit();
    writeSkillArgs(&args.writer, input, location, chunked) catch return error.OutOfMemory;
    const decoded = try skill_impl.decode(ctx, args.written());
    switch (decoded) {
        .failure => |reason| return .{ .failure = reason },
        .input => |skill_input| {
            defer skill_input.deinit(ctx.allocator);
            return skill_impl.call(ctx, skill_input);
        },
    }
}

/// The retained location to read a skill at. Model-visible skills take
/// precedence over `disable-model-invocation` copies sharing the same name so
/// adding a hidden copy never breaks an advertised bare name or leaks the
/// hidden path. A hidden skill in a root omitted from `locations.roots` keeps
/// its retained canonical path so whole-file reads match visible skills without
/// adding the hidden root to the prompt namespace.
fn skillLocation(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: *const Input,
    chunked: bool,
) Allocator.Error!?[]const u8 {
    if (isSkillLocation(input.target)) return if (chunked) null else input.target;
    const locations = ctx.skill_locations orelse return null;
    const path = retainedSkillPath(locations.skills, input.target) orelse return null;
    return (try locations.locationOf(arena, path)) orelse path;
}

fn retainedSkillPath(skills: []const @import("../../core/skills/skill_contract.zig").Skill, name: []const u8) ?[]const u8 {
    var visible: ?[]const u8 = null;
    var visible_count: usize = 0;
    var hidden: ?[]const u8 = null;
    var hidden_count: usize = 0;
    for (skills) |skill| {
        if (!std.mem.eql(u8, skill.name, name)) continue;
        if (skill.disable_model_invocation) {
            hidden_count += 1;
            hidden = skill.path;
        } else {
            visible_count += 1;
            visible = skill.path;
        }
    }
    if (visible_count == 1) return visible;
    if (visible_count > 1) return null;
    return if (hidden_count == 1) hidden else null;
}

fn writeSkillArgs(w: *std.Io.Writer, input: *const Input, location: ?[]const u8, chunked: bool) std.Io.Writer.Error!void {
    if (chunked) {
        try w.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(input.target, w);
        if (location) |value| {
            try w.writeAll(",\"location\":");
            try text_utils.writeJsonCompact(value, w);
        }
    } else {
        try w.writeAll(if (location != null) "{\"location\":" else "{\"name\":");
        try text_utils.writeJsonCompact(location orelse input.target, w);
    }
    if (input.resource) |resource| {
        try w.writeAll(",\"resource\":");
        try text_utils.writeJsonCompact(resource, w);
    }
    if (input.offset) |offset| try w.print(",\"offset\":{d}", .{offset});
    try w.writeByte('}');
}

/// The agent loop runs what a run carries as its own direct call of it,
/// admitted as that call (`tests/tla/toolbox/Toolbox.tla`
/// RunNeedsAdmission), so a run that gets here didn't run: this says why.
fn run(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runner = ctx.toolbox_run orelse return tool_dispatch.failureWithScalar(
        ctx,
        "{f} can't run here: this host runs no tools through toolbox.",
        .{model_context_encoding.scalar(input.target)},
    );
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const why = runner.explainTexts(arena_state.allocator(), input.target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return tool_dispatch.failureWithScalar(
            ctx,
            "{f} didn't run ({s}). Open it with toolbox to check its name and arguments, then run it again.",
            .{ model_context_encoding.scalar(input.target), @errorName(err) },
        ),
    };
    if (why.display) |plain| {
        tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
    }
    return .{ .failure = try ctx.allocator.dupe(u8, why.model) };
}

/// Skills and MCP tools that match the query, with no side effect: nothing
/// found becomes callable or joins the tools list. Each tool found carries
/// its arguments, so the model can run it next; a row with no room for them
/// says to open it. Server states and sign-in hints are included.
fn search(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const prepared = lexical_relevance.prepare(input.target) catch
        return .{ .failure = try ctx.allocator.dupe(u8, "toolbox search is too long") };
    const found = try capability_search_impl.search(ctx, .{
        .query = &prepared,
        // A server's search wakes that server only.
        .kind = if (input.server == null) .all else .mcp,
        .server = input.server,
        .limit = input.limit,
        .cursor = input.cursor,
        .relevance_policy = .intent,
        .load_schemas = false,
        .schemas_in_result = true,
    });
    // The built-in tools behind toolbox are found too, except by a search of
    // one server.
    if (input.server != null) return found;
    const runner = ctx.toolbox_run orelse return found;
    const text = switch (found) {
        .success => |body| body,
        .failure, .rich => return found,
    };
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const matches = runner.searchBuiltins(arena, &prepared) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return found,
    };
    if (matches.len == 0) return found;
    const merged = (try withBuiltins(ctx.allocator, arena, text, matches, runner)) orelse return found;
    ctx.allocator.free(text);
    return .{ .success = merged };
}

/// `result`, a search's JSON, with `matches` as its `tools`, each with its
/// arguments as `runner` describes them, their count in `counts` and
/// `total_matches`, and no `no_match` state. Null when `result` isn't the
/// JSON object a search returns. The caller owns the result.
fn withBuiltins(alloc: Allocator, arena: Allocator, result: []const u8, matches: []const tool_dispatch.ToolboxMatch, runner: tool_dispatch.ToolboxRun) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    var tools: std.json.Array = .init(arena);
    for (matches) |match| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(arena, "name", .{ .string = match.name });
        try entry.put(arena, "description", .{ .string = match.description });
        if (try builtinArguments(arena, runner, match.name)) |arguments| try entry.put(arena, "arguments", arguments);
        try tools.append(.{ .object = entry });
    }
    try parsed.object.put(arena, "tools", .{ .array = tools });
    for ([_][]const u8{ "counts", "total_matches" }) |field| {
        if (parsed.object.getPtr(field)) |counts| if (counts.* == .object) {
            try counts.object.put(arena, "tools", .{ .integer = @intCast(matches.len) });
        };
    }
    // A search states no_match only when it found nothing.
    if (parsed.object.get("state")) |state| {
        if (state == .string and std.mem.eql(u8, state.string, "no_match")) _ = parsed.object.orderedRemove("state");
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    text_utils.writeJsonCompact(parsed, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// The input schema of built-in `name`, or null when `runner` gives none.
fn builtinArguments(arena: Allocator, runner: tool_dispatch.ToolboxRun, name: []const u8) Allocator.Error!?std.json.Value {
    const described = runner.describe(arena, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const definition = switch (described orelse return null) {
        .definition => |value| value,
        .unavailable => return null,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, definition.json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return parsed.object.get("inputSchema");
}

/// A failed MCP lookup of `target`, with its cause and what the model can
/// do next.
fn lookupError(ctx: tool_dispatch.DispatchContext, target: []const u8, err: anyerror) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        else => tool_dispatch.failureWithScalar(
            ctx,
            "fx couldn't look up {f} ({s}). Its MCP server may be starting, stopped, or signed out. Find it with toolbox search, or ask the user to check it with fx mcp.",
            .{ model_context_encoding.scalar(target), @errorName(err) },
        ),
    };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    // Only a skill has files to read, so these read as the skill tool shows them.
    if (args.get("open") != null and (args.get("resource") != null or args.get("offset") != null)) {
        return skill_impl.presentation(args);
    }
    if (args.get("run")) |value| if (value == .string) {
        // An MCP tool's row reads as a direct call of it does. A built-in
        // tool's rows show the call fx runs for it instead
        // (`src/core/tooling/toolbox.zig` shownBuiltinRun), so "Running"
        // names a tool fx doesn't hold.
        const mcp = core_types.isMcpToolName(value.string);
        return .{
            .activity_kind = if (mcp) .mcp else .write,
            .action_label = if (mcp) tool_presentation.mcp_running_label else "Running",
            .completed_action_label = if (mcp) tool_presentation.mcp_ran_label else "Ran",
            .label_arg_kind = .run,
            .label_arg_default = "tool",
        };
    };
    if (args.get("search")) |value| if (value == .string) {
        // An empty search of one server lists that server's tools, so its
        // row names the server.
        const lists = std.mem.trim(u8, value.string, " \t\r\n").len == 0 and args.get("server") != null;
        return .{
            .activity_kind = .read,
            .action_label = "Searching toolbox",
            .completed_action_label = "Searched toolbox",
            .label_arg_kind = if (lists) .server else .search,
            .label_arg_default = "toolbox",
        };
    };
    if (args.get("open")) |value| if (value == .string) return .{
        .activity_kind = .read,
        .action_label = "Opening",
        .completed_action_label = "Opened",
        .label_arg_kind = .open,
        .label_arg_default = "toolbox",
    };
    return null;
}

/// Opening and searching read; a run is whatever the real tool does.
pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action != .run;
}

pub fn isIrreversible(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action == .run;
}

fn decodeForTest(args_json: []const u8) !tool_dispatch.DecodeResult {
    return decode(.{ .allocator = std.testing.allocator }, args_json);
}

test "toolbox takes exactly one of open, run, or search" {
    const cases = [_]struct { args: []const u8, reason: []const u8 }{
        .{ .args = "{}", .reason = "toolbox needs one of open, run, or search" },
        .{ .args = "{\"open\":\"a\",\"run\":\"b\"}", .reason = "toolbox takes exactly one of open, run, or search" },
        .{ .args = "{\"open\":\"  \"}", .reason = "toolbox open and run must not be empty" },
        .{ .args = "{\"run\":3}", .reason = "toolbox open, run, and search take a string" },
        .{ .args = "{\"open\":\"a\",\"arguments\":{}}", .reason = "toolbox arguments go with run" },
        .{ .args = "{\"run\":\"a\",\"arguments\":[]}", .reason = "toolbox arguments must be an object" },
        .{ .args = "{\"run\":\"a\",\"arguments\":\"text\"}", .reason = "toolbox arguments must be an object" },
        .{ .args = "{\"run\":\"a\",\"arguments\":\"[1]\"}", .reason = "toolbox arguments must be an object" },
        .{ .args = "{\"run\":\"a\",\"arguments\":\"\\\"{}\\\"\"}", .reason = "toolbox arguments must be an object" },
        .{ .args = "{\"open\":\"a\",\"arguments\":\"{}\"}", .reason = "toolbox arguments go with run" },
        .{ .args = "{\"run\":\"a\",\"resource\":\"x.md\"}", .reason = "toolbox resource goes with open" },
        .{ .args = "[1]", .reason = "toolbox arguments must be an object" },
        .{ .args = "{", .reason = "toolbox arguments must be valid JSON" },
    };
    for (cases) |case| {
        const decoded = try decodeForTest(case.args);
        switch (decoded) {
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedFailure;
            },
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                try std.testing.expectEqualStrings(case.reason, reason);
            },
        }
    }
}

test "toolbox refuses a run's arguments written as JSON text nested too deep" {
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"run\":\"mcp_fixture_echo\",\"arguments\":\"");
    for (0..300) |_| try json.writer.writeAll("{\\\"a\\\":");
    try json.writer.writeAll("1");
    for (0..300) |_| try json.writer.writeAll("}");
    try json.writer.writeAll("\"}");
    switch (try decodeForTest(json.written())) {
        .input => |input| {
            input.deinit(std.testing.allocator);
            return error.TestExpectedFailure;
        },
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            try std.testing.expectEqualStrings("toolbox arguments must be an object", reason);
        },
    }
}

test "toolbox keeps a run's arguments as JSON and defaults them to an empty object" {
    const decoded = try decodeForTest("{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"text\":\"hello\"}}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            std.testing.allocator.free(reason);
            return error.TestUnexpectedFailure;
        },
    };
    defer input.deinit(std.testing.allocator);
    const typed = input.as(Input);
    try std.testing.expectEqual(Action.run, typed.action);
    try std.testing.expectEqualStrings("mcp_fixture_echo", typed.target);
    try std.testing.expectEqualStrings("{\"text\":\"hello\"}", typed.arguments_json);

    // Some models write the arguments as JSON text; the run gets the object.
    const text = try decodeForTest("{\"run\":\"mcp_fixture_echo\",\"arguments\":\"{\\\"text\\\":\\\"hello\\\"}\"}");
    const text_input = switch (text) {
        .input => |value| value,
        .failure => |reason| {
            std.testing.allocator.free(reason);
            return error.TestUnexpectedFailure;
        },
    };
    defer text_input.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{\"text\":\"hello\"}", text_input.as(Input).arguments_json);

    const bare = try decodeForTest("{\"open\":\"fixture\"}");
    const open_input = switch (bare) {
        .input => |value| value,
        .failure => |reason| {
            std.testing.allocator.free(reason);
            return error.TestUnexpectedFailure;
        },
    };
    defer open_input.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{}", open_input.as(Input).arguments_json);
}

const fuzz_keys = [_][]const u8{ "open", "run", "search", "resource", "server", "offset", "kind", "limit", "cursor", "arguments", "note" };
const fuzz_values = [_][]const u8{ "\"mcp_fixture_echo\"", "\"\"", "\"  \"", "3", "-1", "{}", "{\"text\":\"hi\"}", "[1]", "null", "true", "\"tool\"", "\"a\\u0000b\"", "\"{\\\"text\\\":\\\"hi\\\"}\"", "\"{}\"", "\"[1]\"" };

/// Byte pairs pick an arguments object's keys and values; a first byte of
/// 0xff takes the rest as the arguments' text.
fn fuzzRunShape(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [64]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    if (bytes.len > 0 and bytes[0] == 0xff) try json.writer.writeAll(bytes[1..]) else {
        try json.writer.writeByte('{');
        var index: usize = 0;
        while (index + 1 < bytes.len) : (index += 2) {
            if (index > 0) try json.writer.writeByte(',');
            try json.writer.print("\"{s}\":{s}", .{ fuzz_keys[bytes[index] % fuzz_keys.len], fuzz_values[bytes[index + 1] % fuzz_values.len] });
        }
        try json.writer.writeByte('}');
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const carried = try toolbox_core.carriedCall(arena_state.allocator(), toolbox_core.tool_name, json.written());
    switch (try decodeForTest(json.written())) {
        .failure => |reason| {
            std.testing.allocator.free(reason);
            try std.testing.expect(carried == null);
        },
        .input => |input| {
            defer input.deinit(std.testing.allocator);
            const typed = input.as(Input);
            if (typed.action != .run) return std.testing.expect(carried == null);
            // The agent loop runs what carriedCall gives as that tool, so it
            // must be decode's run, target and arguments alike.
            const run_call = carried orelse return error.TestExpectedEqual;
            try std.testing.expectEqualStrings(typed.target, run_call.name);
            try std.testing.expectEqualStrings(typed.arguments_json, run_call.arguments_json);
        },
    }
}

test "a toolbox call is carried as a run exactly when its decode reads a run" {
    try std.testing.fuzz({}, fuzzRunShape, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00\x00\x01\x00",
            "\x01\x00\x09\x06\x0a\x03",
            "\xff{\"run\":\"mcp_fixture_echo\",\"arguments\":\"text\"}",
            "\xff{\"run\":\"mcp_fixture_echo\",\"arguments\":\"{\\\"text\\\":\\\"hi\\\"}\"}",
        }) ++ @import("fuzz_corpus").toolbox_run_shape.*),
    });
}

test "every saved input of the toolbox_run_shape fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").toolbox_run_shape);
}

/// A runner that describes `glob_files` only, for the search tests.
const DescribingRunner = struct {
    fn explainNothing(_: *anyopaque, _: Allocator, _: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
        return .{ .model = "" };
    }
    fn describeGlob(_: *anyopaque, _: Allocator, tool: []const u8) anyerror!?tool_dispatch.ToolboxDescription {
        if (!std.mem.eql(u8, tool, "glob_files")) return null;
        return .{ .definition = .{ .json = "{\"type\":\"function\",\"name\":\"glob_files\",\"description\":\"Find files.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}}}}" } };
    }
    fn searchNothing(_: *anyopaque, _: Allocator, _: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
        return &.{};
    }
    var unused: u8 = 0;
    const runner: tool_dispatch.ToolboxRun = .{ .context = &unused, .explain_texts_fn = explainNothing, .describe_fn = describeGlob, .search_fn = searchNothing };
};

test "a search's result gains the built-in tools behind toolbox it found, with their arguments" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = "{\"skills\":[],\"mcp_tools\":[],\"counts\":{\"skills\":0,\"mcp_tools\":0},\"total_matches\":{\"skills\":0,\"mcp_tools\":0},\"state\":\"no_match\"}";
    const merged = (try withBuiltins(alloc, arena_state.allocator(), result, &.{
        .{ .name = "glob_files", .description = "Find files." },
        .{ .name = "missing", .description = "Not described." },
    }, DescribingRunner.runner)).?;
    defer alloc.free(merged);
    // The arguments are the definition's input schema, so the model can run
    // the tool next; a tool the runner can't describe keeps its row.
    try std.testing.expect(std.mem.find(u8, merged, "\"tools\":[{\"name\":\"glob_files\",\"description\":\"Find files.\",\"arguments\":{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}}}},{\"name\":\"missing\",\"description\":\"Not described.\"}]") != null);
    try std.testing.expect(std.mem.find(u8, merged, "\"counts\":{\"skills\":0,\"mcp_tools\":0,\"tools\":2}") != null);
    try std.testing.expect(std.mem.find(u8, merged, "\"total_matches\":{\"skills\":0,\"mcp_tools\":0,\"tools\":2}") != null);
    try std.testing.expect(std.mem.find(u8, merged, "no_match") == null);
    try std.testing.expectEqual(@as(?[]u8, null), try withBuiltins(alloc, arena_state.allocator(), "not json", &.{}, DescribingRunner.runner));
}

test "a failed toolbox open says why and what to do next, by the name it was given" {
    const Failing = struct {
        fn authorize(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8) anyerror!mcp_call_capability.Authorization {
            return error.TestUnexpectedCall;
        }
        fn call(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: @FieldType(mcp_call_capability.Authorization, "allow"), _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
            return error.TestUnexpectedCall;
        }
        fn lookup(_: *anyopaque, _: Allocator, _: mcp_call_capability.Lookup, _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
            return error.ServerUnavailable;
        }
    };
    var context: u8 = 0;
    const with_mcp: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .mcp_call_capability = .{ .context = &context, .agent = "", .authorize_fn = Failing.authorize, .call_fn = Failing.call, .lookup_fn = Failing.lookup },
    };
    const Case = struct { ctx: tool_dispatch.DispatchContext, args: []const u8, says: []const []const u8 };
    const cases = [_]Case{
        // The server's lookup fails: its cause, and where to go next.
        .{ .ctx = with_mcp, .args = "{\"open\":\"linear\"}", .says = &.{ "linear", "ServerUnavailable", "toolbox search", "fx mcp" } },
        // A path no skill has is named as given, not as an empty skill.
        .{ .ctx = .{ .allocator = std.testing.allocator }, .args = "{\"open\":\"/nowhere/skill\"}", .says = &.{ "Nothing named /nowhere/skill", "toolbox search" } },
        // A name with control characters stays visible text, so the result
        // is still text the model can read.
        .{ .ctx = .{ .allocator = std.testing.allocator }, .args = "{\"open\":\"bad\\u0000name\\u001b[2J\",\"kind\":\"tool\"}", .says = &.{"No tool named bad&#x00;name&#x1b;[2J"} },
        .{ .ctx = with_mcp, .args = "{\"open\":\"lin\\u0007ear\"}", .says = &.{"fx couldn't look up lin&#x07;ear"} },
    };
    for (cases) |case| {
        const decoded = try decodeForTest(case.args);
        const input = switch (decoded) {
            .input => |value| value,
            .failure => |reason| {
                std.testing.allocator.free(reason);
                return error.TestUnexpectedFailure;
            },
        };
        defer input.deinit(std.testing.allocator);
        const result = try open(case.ctx, input.as(Input));
        defer result.deinit(std.testing.allocator);
        const text = switch (result) {
            .failure => |reason| reason,
            else => return error.TestExpectedFailure,
        };
        for (text) |byte| if (byte < 0x20) {
            std.debug.print("a control byte in: {s}\n", .{text});
            return error.TestExpectedEqual;
        };
        if (std.mem.find(u8, text, "Skill \"\"") != null) {
            std.debug.print("an empty skill name in: {s}\n", .{text});
            return error.TestExpectedEqual;
        }
        for (case.says) |part| {
            if (std.mem.find(u8, text, part) == null) {
                std.debug.print("missing {s} in: {s}\n", .{ part, text });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "toolbox checks kind, limit, and cursor where each goes" {
    const Bad = struct { args: []const u8, says: []const u8 };
    const bad = [_]Bad{
        .{ .args = "{\"open\":\"x\",\"kind\":\"server\"}", .says = "kind must be skill, mcp_server, or tool" },
        .{ .args = "{\"search\":\"x\",\"kind\":\"skill\"}", .says = "kind goes with open" },
        .{ .args = "{\"search\":\"x\",\"limit\":0}", .says = "limit must be a whole number from 1 to 20" },
        .{ .args = "{\"search\":\"x\",\"limit\":21}", .says = "limit must be a whole number from 1 to 20" },
        .{ .args = "{\"search\":\"x\",\"limit\":\"5\"}", .says = "limit must be a whole number from 1 to 20" },
        .{ .args = "{\"open\":\"x\",\"limit\":5}", .says = "limit goes with search" },
        // Skills and MCP tools page apart, so a cursor pages one server's.
        .{ .args = "{\"search\":\"x\",\"cursor\":\"c1\"}", .says = "cursor goes with a search of one server" },
        .{ .args = "{\"open\":\"x\",\"cursor\":\"c1\"}", .says = "cursor goes with search" },
        // An empty search lists one server's tools, and says so when it has none.
        .{ .args = "{\"search\":\"\"}", .says = "To list one MCP server's tools, give its name as server" },
        .{ .args = "{\"search\":\" \",\"limit\":20}", .says = "To list one MCP server's tools, give its name as server" },
        .{ .args = "{\"open\":\" \"}", .says = "toolbox open and run must not be empty" },
    };
    for (bad) |case| switch (try decodeForTest(case.args)) {
        .input => |input| {
            input.deinit(std.testing.allocator);
            return error.TestExpectedFailure;
        },
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            try std.testing.expect(std.mem.find(u8, reason, case.says) != null);
        },
    };
    const paged = (try decodeForTest("{\"search\":\"issues\",\"server\":\"linear\",\"limit\":20,\"cursor\":\"c1\"}")).input;
    defer paged.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 20), paged.as(Input).limit);
    try std.testing.expectEqualStrings("c1", paged.as(Input).cursor.?);
    const plain = (try decodeForTest("{\"search\":\"issues\"}")).input;
    defer plain.deinit(std.testing.allocator);
    try std.testing.expectEqual(capability_retrieval.default_limit, plain.as(Input).limit);
    const listing = (try decodeForTest("{\"search\":\"  \",\"server\":\"linear\",\"limit\":20}")).input;
    defer listing.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", listing.as(Input).target);
    try std.testing.expectEqualStrings("linear", listing.as(Input).server.?);
    const kinded = (try decodeForTest("{\"open\":\"linear\",\"kind\":\"mcp_server\"}")).input;
    defer kinded.deinit(std.testing.allocator);
    try std.testing.expectEqual(toolbox_core.Kind.mcp_server, kinded.as(Input).kind.?);
}

test "a skill's name the menu also lists as a server or tool opens nothing and names both" {
    const skill_contract = @import("../../core/skills/skill_contract.zig");
    const skills = [_]skill_contract.Skill{
        .{ .name = "linear", .description = "", .path = "/skills/linear", .source = .global_fx },
        .{ .name = "install_skill", .description = "", .path = "/skills/install_skill", .source = .global_fx },
    };
    const locations: skill_contract.Locations = .{ .namespace = 7, .roots = &.{"/skills"}, .skills = &skills };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .skill_locations = &locations,
        .toolbox_mcp_servers = &.{"linear"},
        .toolbox_behind = &.{"install_skill"},
    };
    const Case = struct { args: []const u8, says: []const []const u8 };
    const cases = [_]Case{
        .{ .args = "{\"open\":\"linear\"}", .says = &.{ "linear is in the toolbox menu as a skill and as an MCP server", "kind \"skill\"", "kind \"mcp_server\"" } },
        .{ .args = "{\"open\":\"install_skill\"}", .says = &.{ "as a skill and as a tool", "kind \"tool\"" } },
        // A kind with nothing of that kind says which kind is missing.
        .{ .args = "{\"open\":\"linear\",\"kind\":\"mcp_server\"}", .says = &.{"No MCP server named linear"} },
        .{ .args = "{\"open\":\"linear\",\"kind\":\"tool\"}", .says = &.{"No tool named linear"} },
    };
    for (cases) |case| {
        const input = (try decodeForTest(case.args)).input;
        defer input.deinit(std.testing.allocator);
        const result = try open(ctx, input.as(Input));
        defer result.deinit(std.testing.allocator);
        const text = switch (result) {
            .failure => |reason| reason,
            else => return error.TestExpectedFailure,
        };
        for (case.says) |part| {
            if (std.mem.find(u8, text, part) == null) {
                std.debug.print("missing \"{s}\" in: {s}\n", .{ part, text });
                return error.TestExpectedEqual;
            }
        }
    }
}

/// Callbacks that fill the call's scratch arena with `ballast_bytes` before
/// they answer, as a large definition, listing, or search would.
const BallastFixture = struct {
    const ballast_bytes = 256 * 1024;
    const glob_definition = "{\"type\":\"function\",\"name\":\"glob_files\",\"description\":\"Find files.\",\"inputSchema\":{\"type\":\"object\"}}";
    var unused: u8 = 0;
    const runner: tool_dispatch.ToolboxRun = .{ .context = &unused, .explain_texts_fn = explain, .describe_fn = describe, .search_fn = searchBuiltins };
    const mcp: mcp_call_capability.Capability = .{ .context = &unused, .agent = "", .authorize_fn = authorize, .call_fn = callTool, .lookup_fn = lookup };

    fn fill(arena: Allocator) Allocator.Error!void {
        @memset(try arena.alloc(u8, ballast_bytes), 'b');
    }
    fn explain(_: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
        try fill(arena);
        return .{ .model = try arena.print("{s} runs as its own call.", .{tool}) };
    }
    fn describe(_: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?tool_dispatch.ToolboxDescription {
        if (!std.mem.eql(u8, tool, "glob_files")) return null;
        try fill(arena);
        return .{ .definition = .{ .json = try arena.dupe(u8, glob_definition) } };
    }
    fn searchBuiltins(_: *anyopaque, arena: Allocator, _: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
        try fill(arena);
        const matches = try arena.alloc(tool_dispatch.ToolboxMatch, 1);
        matches[0] = .{ .name = try arena.dupe(u8, "glob_files"), .description = try arena.dupe(u8, "Find files.") };
        return matches;
    }
    fn lookup(_: *anyopaque, arena: Allocator, _: mcp_call_capability.Lookup, _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
        try fill(arena);
        return .{ .status = .ok, .bytes = try arena.dupe(u8, "list_issues: Lists issues.\n") };
    }
    fn authorize(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8) anyerror!mcp_call_capability.Authorization {
        return error.TestUnexpectedCall;
    }
    fn callTool(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: @FieldType(mcp_call_capability.Authorization, "allow"), _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
        return error.TestUnexpectedCall;
    }
    /// One server tool with its arguments, so the server opens whole.
    fn searchServer(_: *anyopaque, alloc: Allocator, _: tool_mcp_runtime.SearchRequest, _: core_types.PermissionRuleSet, _: @import("../../core/config/context_limits.zig").Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!tool_mcp_runtime.SearchResult {
        return .{ .model_output = try alloc.dupe(u8, "{\"tools\":[{\"name\":\"mcp_linear_list_issues\",\"arguments\":{\"type\":\"object\"}}],\"count\":1,\"total_matches\":1}") };
    }
};

/// Runs toolbox `args_json` with a turn arena as `ctx.allocator` and a
/// counted `ctx.scratch_allocator`, and checks that the call used the scratch,
/// gave it all back, and left in the turn only its result, which says `says`.
fn expectScratchStaysOutOfTurn(base: tool_dispatch.DispatchContext, args_json: []const u8, says: []const u8) !void {
    const input = (try decodeForTest(args_json)).input;
    defer input.deinit(std.testing.allocator);
    var scratch: testing_allocator.Counting = .{};
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    var ctx = base;
    ctx.allocator = turn.allocator();
    ctx.scratch_allocator = scratch.allocator();
    const text = switch (try call(ctx, input)) {
        .success, .failure => |value| value,
        .rich => return error.TestUnexpectedResult,
    };
    if (std.mem.find(u8, text, says) == null) {
        std.debug.print("missing \"{s}\" in: {s}\n", .{ says, text });
        return error.TestExpectedEqual;
    }
    try std.testing.expect(scratch.requested_bytes > 0);
    try std.testing.expect(turn.requested_bytes < BallastFixture.ballast_bytes / 2);
}

test "each toolbox action works in the scratch allocator and leaves only its result in the turn" {
    const io = std.testing.io;
    const io_mod = @import("../../core/shared/io.zig");
    const skill_contract = @import("../../core/skills/skill_contract.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "skills/workflow");
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/workflow/SKILL.md", .data = "---\nname: workflow\ndescription: Run the workflow.\n---\nWORKFLOW_BODY\n" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);
    const skill_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills/workflow");
    defer alloc.free(skill_path);
    const skills = [_]skill_contract.Skill{.{ .name = "workflow", .description = "Run the workflow.", .path = skill_path, .source = .global_fx }};
    const locations: skill_contract.Locations = .{ .namespace = 3, .roots = &.{skills_dir}, .skills = &skills };
    var mcp_runtime: u8 = 0;

    const with_runner: tool_dispatch.DispatchContext = .{ .allocator = alloc, .workspace_root = root, .skills_dir = skills_dir, .toolbox_run = BallastFixture.runner };
    try expectScratchStaysOutOfTurn(with_runner, "{\"open\":\"glob_files\"}", "Run it with toolbox run: \"glob_files\"");
    try expectScratchStaysOutOfTurn(with_runner, "{\"run\":\"glob_files\"}", "glob_files runs as its own call.");
    try expectScratchStaysOutOfTurn(with_runner, "{\"search\":\"files\"}", "\"name\":\"glob_files\"");
    try expectScratchStaysOutOfTurn(.{ .allocator = alloc, .mcp_call_capability = BallastFixture.mcp }, "{\"open\":\"linear\"}", "list_issues: Lists issues.");
    try expectScratchStaysOutOfTurn(.{
        .allocator = alloc,
        .mcp_call_capability = BallastFixture.mcp,
        .toolbox_mcp_servers = &.{"linear"},
        .mcp_ctx = &mcp_runtime,
        .mcp_search_tools = BallastFixture.searchServer,
    }, "{\"open\":\"linear\"}", "each with its arguments:\n{\"tools\":[{\"name\":\"mcp_linear_list_issues\"");
    try expectScratchStaysOutOfTurn(.{ .allocator = alloc, .workspace_root = root, .skills_dir = skills_dir, .skill_locations = &locations }, "{\"open\":\"workflow\"}", "WORKFLOW_BODY");
}

test "a server opens whole only when every tool it has came back with its arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with = "{\"name\":\"mcp_s_a\",\"arguments\":{\"type\":\"object\"}}";
    const without = "{\"name\":\"mcp_s_b\",\"open_for_arguments\":true}";
    try std.testing.expect(try wholeWithArguments(arena, "{\"tools\":[" ++ with ++ "," ++ with ++ "],\"count\":2,\"total_matches\":2}"));
    // A row with no room for its arguments, a server with tools past the
    // page, one with more than the small limit, a page a limit cut, a state,
    // or no tools all open as a list instead.
    try std.testing.expect(!try wholeWithArguments(arena, "{\"tools\":[" ++ with ++ "," ++ without ++ "],\"count\":2,\"total_matches\":2}"));
    try std.testing.expect(!try wholeWithArguments(arena, "{\"tools\":[" ++ with ++ "],\"count\":1,\"total_matches\":11}"));
    const eleven = "{\"tools\":[" ++ @import("../../core/shared/text_utils.zig").repeat(with ++ ",", 10) ++ with ++ "],\"count\":11,\"total_matches\":11}";
    try std.testing.expect(!try wholeWithArguments(arena, eleven));
    try std.testing.expect(!try wholeWithArguments(arena, "{\"tools\":[" ++ with ++ "],\"count\":1,\"total_matches\":1,\"context_limit\":{}}"));
    try std.testing.expect(!try wholeWithArguments(arena, "{\"tools\":[],\"count\":0,\"total_matches\":0,\"state\":\"server_not_found\"}"));
    try std.testing.expect(!try wholeWithArguments(arena, "{\"tools\":[],\"count\":0,\"total_matches\":0}"));
    try std.testing.expect(!try wholeWithArguments(arena, "not json"));
}

test "toolbox decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    const lines = text_utils.repeat("a line\\n", 4096);
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, "{\"open\":\"" ++ lines ++ "\"}")) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 4096), std.mem.count(u8, input.target, "a line\n"));
    // The turn keeps the input's copy. The parse, another copy, went back
    // when decode returned.
    try std.testing.expect(turn.requested_bytes < input.target.len + 4096);
}

test "toolbox open still reads bundled resources and offsets of a disable-model-invocation skill" {
    const io = @import("../../core/shared/io.zig").getIo();
    const io_mod = @import("../../core/shared/io.zig");
    const skill_contract = @import("../../core/skills/skill_contract.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "skills/manual-only/references");
    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/manual-only/SKILL.md",
        .data = "---\nname: manual-only\ndescription: Manual only.\ndisable-model-invocation: true\n---\nMAIN_BODY\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/manual-only/references/guide.md",
        .data = "FIRST_LINE\nSECOND_LINE\n",
    });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);
    const skill_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills/manual-only");
    defer alloc.free(skill_path);
    const skills = [_]skill_contract.Skill{.{
        .name = "manual-only",
        .description = "Manual only.",
        .path = skill_path,
        .source = .global_fx,
        .disable_model_invocation = true,
    }};
    // Roots are empty when all skills are hidden; open must still load resources and offsets.
    const locations: skill_contract.Locations = .{ .namespace = 0, .roots = &.{}, .skills = &skills };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .workspace_root = root,
        .skills_dir = skills_dir,
        .skill_locations = &locations,
    };

    const res_decoded = try decode(ctx, "{\"open\":\"manual-only\",\"resource\":\"references/guide.md\"}");
    defer res_decoded.input.deinit(alloc);
    const res_result = try call(ctx, res_decoded.input);
    defer res_result.deinit(alloc);
    try std.testing.expect(res_result == .success);
    try std.testing.expect(std.mem.find(u8, res_result.success, "FIRST_LINE\nSECOND_LINE\n") != null);

    const off_decoded = try decode(ctx, "{\"open\":\"manual-only\",\"resource\":\"references/guide.md\",\"offset\":11}");
    defer off_decoded.input.deinit(alloc);
    const off_result = try call(ctx, off_decoded.input);
    defer off_result.deinit(alloc);
    try std.testing.expect(off_result == .success);
    try std.testing.expect(std.mem.find(u8, off_result.success, "SECOND_LINE\n") != null);
    try std.testing.expect(std.mem.find(u8, off_result.success, "FIRST_LINE") == null);

    // A hidden skill sharing a name with an MCP server does not claim it is in the toolbox menu.
    const server_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .workspace_root = root,
        .skills_dir = skills_dir,
        .skill_locations = &locations,
        .toolbox_mcp_servers = &.{"manual-only"},
        .mcp_call_capability = BallastFixture.mcp,
    };
    const srv_decoded = try decode(server_ctx, "{\"open\":\"manual-only\"}");
    defer srv_decoded.input.deinit(alloc);
    const srv_result = try call(server_ctx, srv_decoded.input);
    defer srv_result.deinit(alloc);
    try std.testing.expect(srv_result == .success);
    try std.testing.expect(std.mem.find(u8, srv_result.success, "Tools of MCP server manual-only") != null);

    // Even when the MCP server is unavailable, a bare open admitted as an MCP
    // server never falls through to reading the hidden skill.
    const unavailable_server_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .workspace_root = root,
        .skills_dir = skills_dir,
        .skill_locations = &locations,
        .toolbox_mcp_servers = &.{"manual-only"},
    };
    const unavail_decoded = try decode(unavailable_server_ctx, "{\"open\":\"manual-only\"}");
    defer unavail_decoded.input.deinit(alloc);
    const unavail_result = try call(unavailable_server_ctx, unavail_decoded.input);
    defer unavail_result.deinit(alloc);
    try std.testing.expect(unavail_result == .failure);
    try std.testing.expect(std.mem.find(u8, unavail_result.failure, "No MCP server named manual-only") != null);

    // Passing `resource` or `offset` routes to the hidden skill even when the
    // name matches a listed MCP server or behind-toolbox built-in tool.
    const server_res_decoded = try decode(server_ctx, "{\"open\":\"manual-only\",\"resource\":\"references/guide.md\"}");
    defer server_res_decoded.input.deinit(alloc);
    const server_res_result = try call(server_ctx, server_res_decoded.input);
    defer server_res_result.deinit(alloc);
    try std.testing.expect(server_res_result == .success);
    try std.testing.expect(std.mem.find(u8, server_res_result.success, "FIRST_LINE\nSECOND_LINE\n") != null);

    // A >20 KB guide in a hidden-only root still performs a whole-file read
    // (`complete="true"`) rather than switching to chunked reads.
    const big_guide = try alloc.alloc(u8, 22 * 1024);
    defer alloc.free(big_guide);
    @memset(big_guide, 'a');
    const tail_marker = "\nBIG_GUIDE_TAIL_LINE\n";
    @memcpy(big_guide[big_guide.len - tail_marker.len ..], tail_marker);
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/manual-only/references/big.md", .data = big_guide });
    const big_decoded = try decode(ctx, "{\"open\":\"manual-only\",\"resource\":\"references/big.md\"}");
    defer big_decoded.input.deinit(alloc);
    const big_result = try call(ctx, big_decoded.input);
    defer big_result.deinit(alloc);
    try std.testing.expect(big_result == .success);
    try std.testing.expect(std.mem.find(u8, big_result.success, "complete=\"true\"") != null);
    try std.testing.expect(std.mem.find(u8, big_result.success, "BIG_GUIDE_TAIL_LINE") != null);

    // When a visible skill and a hidden copy share a name across roots, opening
    // by bare name (whole or chunked) resolves the visible skill without
    // ambiguity or leaking the hidden path.
    try tmp.dir.createDirPath(io, "root-a/review");
    try tmp.dir.createDirPath(io, "root-b/review");
    try tmp.dir.writeFile(io, .{
        .sub_path = "root-a/review/SKILL.md",
        .data = "---\nname: review\ndescription: Visible review.\n---\nVISIBLE_REVIEW_BODY\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "root-b/review/SKILL.md",
        .data = "---\nname: review\ndescription: Hidden review.\ndisable-model-invocation: true\n---\nHIDDEN_REVIEW_BODY\n",
    });
    const root_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-a");
    defer alloc.free(root_a);
    const visible_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-a/review");
    defer alloc.free(visible_path);
    const hidden_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "root-b/review");
    defer alloc.free(hidden_path);
    const colliding_skills = [_]skill_contract.Skill{
        .{ .name = "review", .description = "Visible review.", .path = visible_path, .source = .workspace_fx },
        .{ .name = "review", .description = "Hidden review.", .path = hidden_path, .source = .global_fx, .disable_model_invocation = true },
    };
    const colliding_locations: skill_contract.Locations = .{ .namespace = 5, .roots = &.{root_a}, .skills = &colliding_skills };
    const colliding_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .workspace_root = root,
        .skills_dir = skills_dir,
        .skill_locations = &colliding_locations,
    };
    for ([_][]const u8{ "{\"open\":\"review\"}", "{\"open\":\"review\",\"offset\":0}" }) |args| {
        const d = try decode(colliding_ctx, args);
        defer d.input.deinit(alloc);
        const r = try call(colliding_ctx, d.input);
        defer r.deinit(alloc);
        try std.testing.expect(r == .success);
        try std.testing.expect(std.mem.find(u8, r.success, "VISIBLE_REVIEW_BODY") != null);
        try std.testing.expect(std.mem.find(u8, r.success, "HIDDEN_REVIEW_BODY") == null);
    }
}
