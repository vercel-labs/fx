//! The `toolbox` tool: opens, runs, and searches what the toolbox menu lists
//! (`src/core/tooling/toolbox.zig`).
//!
//! It never adds anything to the tools fx sends. What it opens comes back as
//! its result, at the end of the conversation, so every later request starts
//! with exactly the bytes of the earlier ones (`tests/tla/toolbox/Toolbox.tla`
//! ToolsFixed and PrefixStable). A run reaches the real MCP tool through the
//! same permission check and call as a shell command's `fx mcp call`
//! (`src/core/tool_bridge/capability.zig`): the configured and saved
//! rules, the prompt, and automatic review all see the real tool
//! (RunNeedsAdmission). A run does not need an earlier open, so compaction
//! strands nothing (RunWorksWhenAllowed).
const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const core_types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const mcp_call_capability = @import("../../core/tool_bridge/tool_bridge.zig").capability;
const mcp_tool_search = @import("../../core/mcp/tool_search.zig");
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
const json_depth = @import("../../core/shared/json_depth.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");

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

pub const fields = toolbox_core.fields;

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    // std.json.Stringify cannot write back arguments nested this deep, and
    // toolbox_core.carriedCall carries no such run.
    if (json_depth.exceedsDepth(args_json, json_depth.stringify_max_depth)) return failure(ctx.allocator, "toolbox arguments must be valid JSON");
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "toolbox arguments must be valid JSON"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failure(ctx.allocator, "toolbox arguments must be an object");
    const args = parsed.value.object;
    var decoder: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "toolbox" };
    decoder.onlyFields(args, &fields) catch |err| return .{ .failure = try decoder.takeFailure(err) };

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
/// `kind` picks one; without it, `toolbox.lookupOf` order applies and a bare skill adds a note.
fn open(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.kind) |kind| return switch (kind) {
        .skill => openSkillOrNothing(ctx, input),
        .tool => (try openTool(ctx, input)) orelse nothingNamed(ctx, "tool", input.target),
        .mcp_server => (try openServer(ctx, input)) orelse (try listedServerFailure(ctx, input.target)) orelse nothingNamed(ctx, "MCP server", input.target),
    };
    if (hasSkill(ctx, input.target)) {
        const result = try openSkillOrNothing(ctx, input);
        if (input.resource == null and input.offset == null) if (alsoListedAs(ctx, input.target)) |other| return withSharedNote(ctx, result, other);
        return result;
    }
    if (try openTool(ctx, input)) |result| return result;
    if (try openServer(ctx, input)) |result| return result;
    if (try listedServerFailure(ctx, input.target)) |result| return result;
    // A skill installed since the turn started isn't in the catalog yet;
    // reading it by name finds it.
    return openSkillOrNothing(ctx, input);
}

/// Whether `name` appears in the toolbox menu's MCP server list.
fn isListedServer(ctx: tool_dispatch.DispatchContext, name: []const u8) bool {
    for (ctx.toolbox_mcp_servers) |server| if (std.mem.eql(u8, server, name)) return true;
    return false;
}

/// The other heading the menu lists skill `name` under, if any. A location
/// names one skill only.
fn alsoListedAs(ctx: tool_dispatch.DispatchContext, name: []const u8) ?toolbox_core.Kind {
    if (isSkillLocation(name)) return null;
    if (isListedServer(ctx, name)) return .mcp_server;
    for (ctx.toolbox_behind) |tool| if (std.mem.eql(u8, tool, name)) return .tool;
    return null;
}

fn withSharedNote(ctx: tool_dispatch.DispatchContext, result: tool_dispatch.ToolResult, other: toolbox_core.Kind) Allocator.Error!tool_dispatch.ToolResult {
    if (result != .success) return result;
    const note = if (other == .mcp_server) "\nNote: an MCP server with this name also exists; open it with kind \"mcp_server\"." else "\nNote: a tool with this name also exists; open it with kind \"tool\".";
    const fits = note.len <= ctx.max_tool_result_bytes -| result.success.len;
    debug_trace.logf("toolbox", "event=shared_name_opened call={s} other={s} note={s}", .{ ctx.tool_call_id, @tagName(other), if (fits) "appended" else "omitted_limit" });
    if (!fits) return result;
    defer ctx.allocator.free(result.success);
    return .{ .success = try std.mem.concat(ctx.allocator, u8, &.{ result.success, note }) };
}

fn serverChangedFailure(ctx: tool_dispatch.DispatchContext, name: []const u8) Allocator.Error!tool_dispatch.ToolResult {
    debug_trace.logf("toolbox", "event=listed_server_unavailable call={s} reason=view_changed", .{ctx.tool_call_id});
    return tool_dispatch.failureWithScalar(
        ctx,
        "MCP server {f} is not available to this work: {s}",
        .{ model_context_encoding.scalar(name), tool_mcp_runtime.servers_changed_reason },
    );
}

/// Failure for a listed MCP server that yielded no tool page or specific error.
fn listedServerFailure(ctx: tool_dispatch.DispatchContext, name: []const u8) Allocator.Error!?tool_dispatch.ToolResult {
    if (!isListedServer(ctx, name)) return null;
    if (tool_dispatch.mcpViewChanged(ctx)) return try serverChangedFailure(ctx, name);
    debug_trace.logf("toolbox", "event=listed_server_unavailable call={s} reason=unavailable", .{ctx.tool_call_id});
    const text = try fmt_rt.allocPrint(ctx.scratch_allocator, "MCP server {s} is not available right now. Ask the user to check it with fx mcp.", .{name});
    defer ctx.scratch_allocator.free(text);
    return try tool_dispatch.failureWithScalar(ctx, "{f}", .{model_context_encoding.scalar(text)});
}

fn nothingNamed(ctx: tool_dispatch.DispatchContext, noun: []const u8, name: []const u8) Allocator.Error!tool_dispatch.ToolResult {
    debug_trace.logf("toolbox", "event=entry_not_found call={s}", .{ctx.tool_call_id});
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
        error.Cancelled => return error.Cancelled,
        else => null,
    };
    const description = described orelse return null;
    switch (description) {
        .definition => |definition| {
            if (definition.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
            return .{ .success = try fmt_rt.allocPrint(
                ctx.allocator,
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

const SmallServerPage = union(enum) {
    /// Whole search page owned by `ctx.allocator`.
    whole: []u8,
    /// Structured server-level failure owned by `ctx.allocator`.
    failure: tool_dispatch.ToolResult,
    /// Server is absent or did not match the requested name; skip `lookup`.
    not_found,
    /// Fall back to `capability.lookup(.{ .list = ... })` when `search_tools`
    /// did not run or did not return a tool page.
    list_instead,
    /// Fall back to `capability.lookup(.{ .list_cached = ... })` after
    /// `search_tools` already succeeded and returned tools that did not fit.
    list_cached,
};

/// An MCP server's tools, or null when no server has `name`. A small server
/// gives every tool with its arguments, so the model can run one next; a
/// bigger one gives its list, and the model searches it for the tools it
/// needs rather than loading every schema.
fn openServer(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    debug_trace.logf("toolbox", "event=server_lookup_started call={s}", .{ctx.tool_call_id});
    const capability = ctx.mcp_call_capability orelse return null;
    var cancel = std.atomic.Value(bool).init(false);
    const flag = ctx.cancel_flag orelse &cancel;
    if (flag.load(.acquire)) return error.Cancelled;
    const use_cached = switch (try smallServerTools(ctx, input.target)) {
        .whole => |page| {
            defer ctx.allocator.free(page);
            return .{ .success = try fmt_rt.allocPrint(
                ctx.allocator,
                toolbox_core.server_result_prefix ++ "{s}, each with its arguments:\n{s}\n" ++
                    "Run one with toolbox run: its name and arguments matching its schema.",
                .{ input.target, page },
            ) };
        },
        .failure => |result| return result,
        .not_found => return null,
        .list_instead => false,
        .list_cached => true,
    };
    if (flag.load(.acquire)) return error.Cancelled;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const question: mcp_call_capability.Lookup = if (use_cached) .{ .list_cached = input.target } else .{ .list = input.target };
    const listed = capability.lookup(arena, question, flag) catch |err| return try lookupError(ctx, input.target, err);
    if (listed.status != .ok) {
        if (flag.load(.acquire)) return error.Cancelled;
        const why = if (isListedServer(ctx, input.target) and !tool_dispatch.mcpViewChanged(ctx)) std.mem.trim(u8, listed.bytes, &std.ascii.whitespace) else "";
        if (why.len > 0) {
            debug_trace.logf("toolbox", "event=listed_server_unavailable call={s} reason=lookup_failed", .{ctx.tool_call_id});
            return try tool_dispatch.failureWithScalar(ctx, "{f}", .{model_context_encoding.scalar(why)});
        }
        return null;
    }
    return .{ .success = try fmt_rt.allocPrint(
        ctx.allocator,
        toolbox_core.server_result_prefix ++ "{s}, one per line with what it does:\n{s}\n" ++
            "Search this server for the tools you need, with toolbox search and server \"{s}\", which gives their arguments. " ++
            "Then run one with toolbox run. Or open one tool by its name.",
        .{ input.target, std.mem.trimEnd(u8, listed.bytes, "\n"), input.target },
    ) };
}

/// Opens menu server `server` from one `mcp_search_tools` page: returns the
/// whole page when all tools fit with their arguments, a scalar-encoded failure
/// when the server needs login, is missing an environment variable, failed to
/// start, or belongs to a stale view, `.not_found` when absent or mismatched,
/// and `.list_instead` when a caller must paginate through `capability.lookup`.
fn smallServerTools(ctx: tool_dispatch.DispatchContext, server: []const u8) tool_dispatch.DispatchError!SmallServerPage {
    if (!isListedServer(ctx, server)) return .list_instead;
    const runtime_context = ctx.mcp_ctx orelse return .list_instead;
    const search_tools = ctx.mcp_search_tools orelse return .list_instead;
    const everything = lexical_relevance.prepare("") catch return .list_instead;
    var limits = ctx.context_limits;
    limits.mcp_search_result_bytes.value = .{ .bytes = @min(small_server_bytes, limits.mcp_search_result_bytes.effectiveBytes()) };
    var result = search_tools(runtime_context, ctx.scratch_allocator, .{
        .query = &everything,
        .kind = .mcp,
        .server = server,
        // One past the most, to tell a small server from a bigger one.
        .limit = small_server_tools + 1,
        .load_schemas = false,
        .schemas_in_result = true,
        .login_sentence = true,
    }, ctx.mcp_permission_rules, limits, ctx.mcp_access, ctx.cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return .list_instead,
    };
    defer result.deinit(ctx.scratch_allocator);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, result.model_output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .list_instead,
    };
    if (parsed != .object) return .list_instead;
    if (wholeWithArgumentsObject(parsed.object)) {
        if (result.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
        return .{ .whole = try ctx.allocator.dupe(u8, result.model_output) };
    }
    return unavailableServerPage(ctx, arena, parsed.object, server);
}

fn unavailableServerPage(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    page: std.json.ObjectMap,
    server: []const u8,
) Allocator.Error!SmallServerPage {
    if (page.get("tools")) |tools| if (tools == .array and tools.array.items.len > 0) return .list_cached;
    if (tool_args.optionalStringArg(page, "state")) |state| {
        if (std.mem.eql(u8, state, "servers_changed")) {
            return .{ .failure = try serverChangedFailure(ctx, server) };
        }
        if (std.mem.eql(u8, state, "server_not_found")) return .not_found;
        if (std.mem.eql(u8, state, "server_failed")) {
            const raw_error = tool_args.optionalStringArg(page, "error") orelse return .not_found;
            const decoded_error = try model_context_encoding.decodeScalarAlloc(arena, raw_error);
            const trimmed_error = std.mem.trim(u8, decoded_error, &std.ascii.whitespace);
            if (trimmed_error.len == 0) return .not_found;
            return .{ .failure = try tool_dispatch.failureWithScalar(ctx, "{f}", .{model_context_encoding.scalar(trimmed_error)}) };
        }
    }
    if (page.get("authentication_required")) |required_value| if (required_value == .object) {
        const required = required_value.object;
        const raw_server = tool_args.optionalStringArg(required, "server") orelse return .not_found;
        const decoded_server = try model_context_encoding.decodeScalarAlloc(arena, raw_server);
        // Ignore an auth page naming another server.
        if (!std.mem.eql(u8, decoded_server, server)) return .not_found;
        const non_interactive = if (required.get("interactive")) |interactive|
            interactive == .bool and !interactive.bool
        else
            false;
        if (non_interactive) if (tool_args.optionalStringArg(required, "environment")) |raw_env| {
            const decoded_env = try model_context_encoding.decodeScalarAlloc(arena, raw_env);
            const trimmed_env = std.mem.trim(u8, decoded_env, &std.ascii.whitespace);
            const variable = if (trimmed_env.len > 0) trimmed_env else "a variable";
            const text = try mcp_tool_search.missingEnvironmentText(arena, decoded_server, variable);
            return .{ .failure = try tool_dispatch.failureWithScalar(ctx, "{f}", .{model_context_encoding.scalar(text)}) };
        };
        if (tool_args.optionalStringArg(required, "message")) |raw_message| {
            const decoded_message = try model_context_encoding.decodeScalarAlloc(arena, raw_message);
            const trimmed_message = std.mem.trim(u8, decoded_message, &std.ascii.whitespace);
            if (trimmed_message.len > 0) {
                return .{ .failure = try tool_dispatch.failureWithScalar(ctx, "{f}", .{model_context_encoding.scalar(trimmed_message)}) };
            }
        }
        return .{ .failure = try tool_dispatch.failureWithScalar(ctx, "MCP server '{f}' needs a login.", .{model_context_encoding.scalar(decoded_server)}) };
    };
    return .list_instead;
}

/// Whether search page `page` holds every tool it found, no more than
/// `small_server_tools`, each with its arguments.
fn wholeWithArguments(arena: Allocator, page: []const u8) Allocator.Error!bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, page, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    return wholeWithArgumentsObject(parsed.object);
}

fn wholeWithArgumentsObject(page: std.json.ObjectMap) bool {
    if (page.get("state") != null or page.get("context_limit") != null) return false;
    const tools = page.get("tools") orelse return false;
    const total = page.get("total_matches") orelse return false;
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
    debug_trace.logf("toolbox", "event=entry_not_found call={s}", .{ctx.tool_call_id});
    return tool_dispatch.failureWithScalar(
        ctx,
        "Nothing named {f} is in the toolbox menu. Use toolbox search to find it.",
        .{model_context_encoding.scalar(input.target)},
    );
}

fn openSkill(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const location = try skillLocation(ctx, arena_state.allocator(), input);
    var args: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer args.deinit();
    writeSkillArgs(&args.writer, input, location) catch return error.OutOfMemory;
    const decoded = try skill_impl.decode(ctx, args.written());
    switch (decoded) {
        .failure => |reason| return .{ .failure = reason },
        .input => |skill_input| {
            defer skill_input.deinit(ctx.allocator);
            return skill_impl.call(ctx, skill_input);
        },
    }
}

/// The location to read a skill at, as the skill tool reads a catalog
/// skill: its whole files. Null leaves the skill tool's named form, which
/// reads in chunks when `skill_chunk_bytes` is set, continues an `offset`,
/// finds a skill installed since the turn began, and says which skills a
/// shared name could mean.
fn skillLocation(ctx: tool_dispatch.DispatchContext, arena: Allocator, input: *const Input) Allocator.Error!?[]const u8 {
    if (input.offset != null) return null;
    // A set chunk limit asks for chunks; a whole read past it would load
    // nothing.
    if (ctx.context_limits.skill_chunk_bytes.source != .compiled_default) return null;
    if (isSkillLocation(input.target)) return input.target;
    const locations = ctx.skill_locations orelse return null;
    var found: ?[]const u8 = null;
    for (locations.skills) |skill| {
        if (!std.mem.eql(u8, skill.name, input.target)) continue;
        if (found != null) return null;
        found = skill.path;
    }
    return locations.locationOf(arena, found orelse return null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn writeSkillArgs(w: *std.Io.Writer, input: *const Input, location: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(if (location != null) "{\"location\":" else "{\"name\":");
    try text_utils.writeJsonCompact(location orelse input.target, w);
    if (input.resource) |resource| {
        try w.writeAll(",\"resource\":");
        try text_utils.writeJsonCompact(resource, w);
    }
    if (input.offset) |offset| try fmt_rt.print(w, ",\"offset\":{d}", .{offset});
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

/// Skills, MCP tools, and the built-in tools behind toolbox that match the
/// query, with no side effect: nothing found becomes callable or joins the
/// tools list. Each tool found carries its arguments, so the model can run
/// it next; a row with no room for them says to open it. Server states and
/// sign-in hints are included.
fn search(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const prepared = lexical_relevance.prepare(input.target) catch
        return .{ .failure = try ctx.allocator.dupe(u8, "toolbox search is too long") };
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    // The built-in tools behind toolbox are found too, except by a search of
    // one server.
    const builtin_rows = if (input.server == null) try builtinRows(arena_state.allocator(), ctx, &prepared) else &.{};
    return capability_search_impl.search(ctx, .{
        .query = &prepared,
        // A server's search wakes that server only.
        .kind = if (input.server == null) .all else .mcp,
        .server = input.server,
        .limit = input.limit,
        .cursor = input.cursor,
        .relevance_policy = .intent,
        .load_schemas = false,
        .schemas_in_result = true,
    }, builtin_rows);
}

/// The JSON row of each built-in tool behind toolbox that matches `query`,
/// best first, with its arguments as the runner describes them. Allocated in
/// `arena`.
fn builtinRows(arena: Allocator, ctx: tool_dispatch.DispatchContext, query: *const lexical_relevance.PreparedQuery) Allocator.Error![]const []const u8 {
    const runner = ctx.toolbox_run orelse return &.{};
    const matches = runner.searchBuiltins(arena, query) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const rows = try arena.alloc([]const u8, matches.len);
    for (matches, rows) |match, *row| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(arena, "name", .{ .string = match.name });
        try entry.put(arena, "description", .{ .string = match.description });
        if (try builtinArguments(arena, runner, match.name)) |arguments| try entry.put(arena, "arguments", arguments);
        var out: std.Io.Writer.Allocating = .init(arena);
        text_utils.writeJsonCompact(std.json.Value{ .object = entry }, &out.writer) catch return error.OutOfMemory;
        row.* = out.written();
    }
    return rows;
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

/// What a toolbox call's row names before its arguments say what it does.
pub const unnamed_target = toolbox_core.unnamed_opened;

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    // Only a skill has files to read, so these read as the skill tool shows
    // them. Its own SKILL.md from the start reads as a plain open.
    if (args.get("open") != null and (args.get("resource") != null or args.get("offset") != null)) {
        if (skill_impl.presentation(args)) |skill_file| return skill_file;
    }
    if (args.get("run")) |value| if (value == .string) {
        // An MCP tool's row reads as a direct call of it does. A built-in
        // tool's rows show the call fx runs for it instead
        // (`src/core/tooling/toolbox.zig` shownBuiltinRun), so "Running"
        // names a tool fx doesn't hold.
        const mcp = core_types.isMcpToolName(value.string);
        return .{
            .activity_kind = if (mcp) .mcp else .write,
            .action_label = if (mcp) tool_presentation.mcp_using_label else "Running",
            .completed_action_label = if (mcp) tool_presentation.mcp_used_label else "Ran",
            .label_arg_kind = .run,
            .label_arg_default = "tool",
        };
    };
    // The words of a search or a list name what it looks through
    // (`toolbox_core.searchTarget`), never the toolbox.
    if (args.get("search")) |value| if (value == .string) {
        if (toolbox_core.listsServer(args)) return .{
            .activity_kind = .read,
            .action_label = "Listing",
            .completed_action_label = "Listed",
            .label_arg_kind = .server,
            .label_arg_default = toolbox_core.unnamed_server_tools,
        };
        return .{
            .activity_kind = .read,
            .action_label = "Searching",
            .completed_action_label = "Searched",
            .label_arg_kind = .search,
            .label_arg_default = toolbox_core.all_searched,
        };
    };
    if (args.get("open")) |value| if (value == .string) return .{
        .activity_kind = .read,
        .action_label = "Loading",
        .completed_action_label = "Loaded",
        .label_arg_kind = .open,
        .label_arg_default = toolbox_core.unnamed_opened,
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

test "a toolbox open or search names what it does, live and done, and never the toolbox" {
    const cases = [_]struct { args: []const u8, live: []const u8, done: []const u8, kind: tool_dispatch.LabelArgKind }{
        .{ .args = "{\"search\":\"review\"}", .live = "Searching", .done = "Searched", .kind = .search },
        .{ .args = "{\"search\":\"echo\",\"server\":\"fixture\"}", .live = "Searching", .done = "Searched", .kind = .search },
        .{ .args = "{\"search\":\"\",\"server\":\"fixture\"}", .live = "Listing", .done = "Listed", .kind = .server },
        .{ .args = "{\"open\":\"demo-review\"}", .live = "Loading", .done = "Loaded", .kind = .open },
        .{ .args = "{\"open\":\"demo-review\",\"resource\":\"SKILL.md\"}", .live = "Loading", .done = "Loaded", .kind = .open },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.args, .{});
        defer parsed.deinit();
        const shown = presentation(parsed.value.object).?;
        try std.testing.expectEqualStrings(case.live, shown.action_label);
        try std.testing.expectEqualStrings(case.done, shown.completed_action_label);
        try std.testing.expectEqual(case.kind, shown.label_arg_kind);
        for ([_][]const u8{ shown.action_label, shown.completed_action_label, shown.label_arg_default }) |text| {
            try std.testing.expect(std.ascii.findIgnoreCase(text, "toolbox") == null);
        }
    }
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

/// Writes a toolbox run whose object arguments nest `levels` objects, so the
/// call nests one level more.
fn writeNestedRun(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    try writer.writeAll("{\"run\":\"mcp_fixture_echo\",\"arguments\":");
    for (0..levels) |_| try writer.writeAll("{\"a\":");
    try writer.writeByte('1');
    for (0..levels) |_| try writer.writeByte('}');
    try writer.writeByte('}');
}

test "toolbox decode reads a run exactly when carriedCall carries it, at the stringify depth and one level past it" {
    const limit = json_depth.stringify_max_depth;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var at_limit: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer at_limit.deinit();
    try writeNestedRun(&at_limit.writer, limit - 1);
    const carried = (try toolbox_core.carriedCall(arena, toolbox_core.tool_name, at_limit.written())) orelse
        return error.TestExpectedCarried;
    const input = switch (try decodeForTest(at_limit.written())) {
        .input => |value| value,
        .failure => |reason| {
            std.testing.allocator.free(reason);
            return error.TestUnexpectedFailure;
        },
    };
    defer input.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(carried.name, input.as(Input).target);
    try std.testing.expectEqualStrings(carried.arguments_json, input.as(Input).arguments_json);

    var past_limit: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer past_limit.deinit();
    try writeNestedRun(&past_limit.writer, limit);
    try std.testing.expect(try toolbox_core.carriedCall(arena, toolbox_core.tool_name, past_limit.written()) == null);
    switch (try decodeForTest(past_limit.written())) {
        .input => |past_input| {
            past_input.deinit(std.testing.allocator);
            return error.TestExpectedFailure;
        },
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            try std.testing.expectEqualStrings("toolbox arguments must be valid JSON", reason);
        },
    }
}

test "toolbox decode refuses a run whose object arguments nest past the stringify depth, rather than crash" {
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try writeNestedRun(&json.writer, json_depth.stringify_max_depth + 1);
    switch (try decodeForTest(json.written())) {
        .input => |input| {
            input.deinit(std.testing.allocator);
            return error.TestExpectedFailure;
        },
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            try std.testing.expectEqualStrings("toolbox arguments must be valid JSON", reason);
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

/// The most bytes of an input that `fuzzRunShape` reads. A saved input past it
/// reads as empty.
const toolbox_run_shape_buffer_bytes = 64;

/// The most levels `fuzzRunShape` nests a run's arguments: as far past the
/// stringify depth as under it.
const toolbox_run_shape_max_levels = 2 * json_depth.stringify_max_depth;

/// Byte pairs pick an arguments object's keys and values; a first byte of
/// 0xff takes the rest as the arguments' text, and a first byte of 0xfe
/// nests a run's arguments as many objects deep as the next two bytes say.
fn fuzzRunShape(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [toolbox_run_shape_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    if (bytes.len > 0 and bytes[0] == 0xff) try json.writer.writeAll(bytes[1..]) else if (bytes.len >= 3 and bytes[0] == 0xfe) {
        const levels = std.mem.readInt(u16, bytes[1..3], .little) % (toolbox_run_shape_max_levels + 1);
        try writeNestedRun(&json.writer, levels);
    } else {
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
            // Arguments 255 and 256 objects deep: a call at the stringify depth and one past it.
            "\xfe\xff\x00",
            "\xfe\x00\x01",
        }) ++ @import("fuzz_corpus").toolbox_run_shape.*),
    });
}

test "every saved input of the toolbox_run_shape fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").toolbox_run_shape, toolbox_run_shape_buffer_bytes);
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

test "each built-in tool a search found becomes a row with its arguments, and one the runner can't describe keeps its row" {
    const Finding = struct {
        fn searchTwo(_: *anyopaque, _: Allocator, _: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
            return &.{
                .{ .name = "glob_files", .description = "Find files." },
                .{ .name = "missing", .description = "Not described." },
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var runner = DescribingRunner.runner;
    runner.search_fn = Finding.searchTwo;
    const query = try lexical_relevance.prepare("files");
    const rows = try builtinRows(arena_state.allocator(), .{ .allocator = std.testing.allocator, .toolbox_run = runner }, &query);
    // The arguments are the definition's input schema, so the model can run
    // the tool next.
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("{\"name\":\"glob_files\",\"description\":\"Find files.\",\"arguments\":{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}}}}", rows[0]);
    try std.testing.expectEqualStrings("{\"name\":\"missing\",\"description\":\"Not described.\"}", rows[1]);
    // No runner, no rows.
    try std.testing.expectEqual(@as(usize, 0), (try builtinRows(arena_state.allocator(), .{ .allocator = std.testing.allocator }, &query)).len);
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
        .mcp_call_capability = .{ .context = &context, .authorize_fn = Failing.authorize, .call_fn = Failing.call, .lookup_fn = Failing.lookup },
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

test "a cancel during a toolbox open's lookup ends the open as cancelled, not as no tool" {
    const Cancelling = struct {
        fn explainNothing(_: *anyopaque, _: Allocator, _: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
            return .{ .model = "" };
        }
        fn describeCancelled(_: *anyopaque, _: Allocator, _: []const u8) anyerror!?tool_dispatch.ToolboxDescription {
            return error.Cancelled;
        }
        fn searchNothing(_: *anyopaque, _: Allocator, _: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
            return &.{};
        }
    };
    var unused: u8 = 0;
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = std.testing.allocator,
        .toolbox_run = .{ .context = &unused, .explain_texts_fn = Cancelling.explainNothing, .describe_fn = Cancelling.describeCancelled, .search_fn = Cancelling.searchNothing },
    };
    for ([_][]const u8{ "{\"open\":\"mcp_files_read_page\",\"kind\":\"tool\"}", "{\"open\":\"mcp_files_read_page\"}" }) |args| {
        const decoded = try decodeForTest(args);
        const input = switch (decoded) {
            .input => |value| value,
            .failure => |reason| {
                std.testing.allocator.free(reason);
                return error.TestUnexpectedFailure;
            },
        };
        defer input.deinit(std.testing.allocator);
        try std.testing.expectError(error.Cancelled, open(ctx, input.as(Input)));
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

const test_mcp_note = "\nNote: an MCP server with this name also exists; open it with kind \"mcp_server\".";
const test_tool_note = "\nNote: a tool with this name also exists; open it with kind \"tool\".";
const test_io = @import("../../core/shared/io.zig");

fn initTrace(a: Allocator, dir: std.Io.Dir, sub: []const u8) !void {
    const r = try test_io.dirRealpathAlloc(a, dir, ".");
    defer a.free(r);
    const p = try std.Io.Dir.path.join(a, &.{ r, sub });
    defer a.free(p);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(a, p, "toolbox");
}

fn countTrace(a: Allocator, dir: std.Io.Dir, sub: []const u8, want: []const []const u8) !usize {
    const data = try dir.readFileAlloc(std.testing.io, sub, a, .limited(256 * 1024));
    defer a.free(data);
    var n: usize = 0;
    var ls = std.mem.splitScalar(u8, data, '\n');
    while (ls.next()) |line| {
        var m: usize = 0;
        var it = std.mem.splitScalar(u8, line, ' ');
        while (it.next()) |t| for (want, 0..) |w, i| {
            m |= if (std.mem.eql(u8, t, w)) @as(usize, 1) << @intCast(i) else 0;
        };
        n += @intFromBool(m == (@as(usize, 1) << @intCast(want.len)) - 1);
    }
    return n;
}

fn openText(ctx: tool_dispatch.DispatchContext, args: []const u8) !struct { ok: bool, text: []u8 } {
    const in = (try decodeForTest(args)).input;
    defer in.deinit(ctx.allocator);
    return switch (try open(ctx, in.as(Input))) {
        .success => |t| .{ .ok = true, .text = t },
        .failure => |t| .{ .ok = false, .text = t },
        .rich => error.TestUnexpectedResult,
    };
}

test "a skill sharing a name with a server or tool opens the skill with a bounded note, and kind picks the other" {
    const alloc = std.testing.allocator;
    const sc = @import("../../core/skills/skill_contract.zig");
    var arena_s = std.heap.ArenaAllocator.init(alloc);
    defer arena_s.deinit();
    const pa = arena_s.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "s/linear");
    try tmp.dir.createDirPath(std.testing.io, "s/install_skill");
    for ([_][2][]const u8{ .{ "s/linear/SKILL.md", "---\nname: linear\ndescription: d\n---\nLINEAR_SKILL\n" }, .{ "s/linear/ref.md", "REF_BODY\n" }, .{ "s/install_skill/SKILL.md", "---\nname: install_skill\ndescription: d\n---\nINSTALL_SKILL\n" } }) |f| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f[0], .data = f[1] });
    const sdir = try test_io.dirRealpathAlloc(pa, tmp.dir, "s");
    defer debug_trace.resetForTest();
    try initTrace(alloc, tmp.dir, "t.log");
    const locs: sc.Locations = .{ .namespace = 7, .roots = &.{sdir}, .skills = &.{ .{ .name = "linear", .description = "d", .path = try test_io.dirRealpathAlloc(pa, tmp.dir, "s/linear"), .source = .global_fx }, .{ .name = "install_skill", .description = "d", .path = try test_io.dirRealpathAlloc(pa, tmp.dir, "s/install_skill"), .source = .global_fx } } };
    var ck: tool_dispatch.ModelContentKind = .ordinary;
    var ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .scratch_allocator = alloc, .skills_dir = sdir, .skill_locations = &locs, .toolbox_mcp_servers = &.{"linear"}, .toolbox_behind = &.{"install_skill"}, .model_content_kind_sink = &ck };
    const base = try openText(ctx, "{\"open\":\"linear\",\"kind\":\"skill\"}");
    defer alloc.free(base.text);
    try std.testing.expect(base.ok);
    const bl = base.text.len;
    for ([_]struct { id: []const u8, args: []const u8, ok: bool, cap: usize = 64 * 1024, has: []const u8, has2: []const u8 = "", no: []const u8 = "", want_ev: []const []const u8 = &.{}, no_ev: []const []const u8 = &.{} }{
        .{ .id = "c1", .args = "{\"open\":\"linear\"}", .ok = true, .has = "LINEAR_SKILL", .has2 = test_mcp_note, .want_ev = &.{ "event=shared_name_opened", "call=c1", "other=mcp_server", "note=appended" }, .no_ev = &.{ "event=server_lookup_started", "event=entry_not_found" } },
        .{ .id = "c2", .args = "{\"open\":\"install_skill\"}", .ok = true, .has = "INSTALL_SKILL", .has2 = test_tool_note, .want_ev = &.{ "event=shared_name_opened", "call=c2", "other=tool", "note=appended" }, .no_ev = &.{"event=server_lookup_started"} },
        .{ .id = "c3", .args = "{\"open\":\"linear\",\"resource\":\"ref.md\"}", .ok = true, .has = "REF_BODY", .no = "Note:", .no_ev = &.{ "event=shared_name_opened", "event=server_lookup_started" } },
        .{ .id = "c4", .args = "{\"open\":\"linear\",\"offset\":0}", .ok = true, .has = "LINEAR_SKILL", .no = "Note:", .no_ev = &.{ "event=shared_name_opened", "event=server_lookup_started" } },
        .{ .id = "c5", .args = "{\"open\":\"linear\"}", .ok = true, .cap = bl + test_mcp_note.len, .has = test_mcp_note, .want_ev = &.{ "event=shared_name_opened", "call=c5", "note=appended" } },
        .{ .id = "c6", .args = "{\"open\":\"linear\"}", .ok = true, .cap = bl + test_mcp_note.len - 1, .has = "LINEAR_SKILL", .no = "Note:", .want_ev = &.{ "event=shared_name_opened", "call=c6", "note=omitted_limit" } },
        .{ .id = "c7", .args = "{\"open\":\"linear\",\"kind\":\"mcp_server\"}", .ok = false, .has = "MCP server linear is not available right now. Ask the user to check it with fx mcp.", .want_ev = &.{ "event=listed_server_unavailable", "call=c7", "reason=unavailable" }, .no_ev = &.{"event=entry_not_found"} },
        .{ .id = "c8", .args = "{\"open\":\"missing\",\"kind\":\"mcp_server\"}", .ok = false, .has = "No MCP server named missing", .want_ev = &.{ "event=entry_not_found", "call=c8" }, .no_ev = &.{"event=listed_server_unavailable"} },
        .{ .id = "c9", .args = "{\"open\":\"linear\",\"kind\":\"tool\"}", .ok = false, .has = "No tool named linear" },
    }) |c| {
        ck = .ordinary;
        ctx.tool_call_id = c.id;
        ctx.max_tool_result_bytes = c.cap;
        const r = try openText(ctx, c.args);
        defer alloc.free(r.text);
        try std.testing.expect(r.ok == c.ok and std.mem.find(u8, r.text, c.has) != null and (c.has2.len == 0 or std.mem.find(u8, r.text, c.has2) != null) and (c.no.len == 0 or std.mem.find(u8, r.text, c.no) == null) and (!std.mem.eql(u8, c.id, "c6") or (r.text.len == bl and ck == .complete_skill)));
        if (c.want_ev.len > 0) try std.testing.expectEqual(@as(usize, 1), try countTrace(alloc, tmp.dir, "t.log", c.want_ev));
        for (c.no_ev) |ev| try std.testing.expectEqual(@as(usize, 0), try countTrace(alloc, tmp.dir, "t.log", &.{ ev, try pa.print("call={s}", .{c.id}) }));
    }
}

/// Callbacks that fill the call's scratch arena with `ballast_bytes` before
/// they answer, as a large definition, listing, or search would.
const BallastFixture = struct {
    const ballast_bytes = 256 * 1024;
    const glob_definition = "{\"type\":\"function\",\"name\":\"glob_files\",\"description\":\"Find files.\",\"inputSchema\":{\"type\":\"object\"}}";
    var unused: u8 = 0;
    const runner: tool_dispatch.ToolboxRun = .{ .context = &unused, .explain_texts_fn = explain, .describe_fn = describe, .search_fn = searchBuiltins };
    const mcp: mcp_call_capability.Capability = .{ .context = &unused, .authorize_fn = authorize, .call_fn = callTool, .lookup_fn = lookup };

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

test "opening a listed MCP server surfaces auth and startup failures without a second lookup" {
    const FakeMcp = struct {
        page: []const u8 = "",
        search_calls: usize = 0,
        saw_login_sentence: bool = false,
        lookup_calls: usize = 0,
        last_lookup_tag: ?std.meta.Tag(mcp_call_capability.Lookup) = null,
        lookup_outcome: mcp_call_capability.CallOutcome = .{ .status = .failed, .bytes = "stale bridge failure" },
        search_error: ?anyerror = null,
        cancel_on_lookup: bool = false,
        view_changed: bool = false,
        call_id: []const u8 = "t",

        fn accessChanged(raw: *anyopaque, _: tool_mcp_runtime.Access) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).view_changed;
        }

        fn search(
            raw: *anyopaque,
            alloc: Allocator,
            request: tool_mcp_runtime.SearchRequest,
            _: core_types.PermissionRuleSet,
            _: @import("../../core/config/context_limits.zig").Values,
            _: tool_mcp_runtime.Access,
            _: ?*std.atomic.Value(bool),
        ) anyerror!tool_mcp_runtime.SearchResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.search_calls += 1;
            self.saw_login_sentence = request.login_sentence;
            if (self.search_error) |err| return err;
            return .{ .model_output = try alloc.dupe(u8, self.page) };
        }

        fn lookup(
            raw: *anyopaque,
            _: Allocator,
            question: mcp_call_capability.Lookup,
            cancel: *std.atomic.Value(bool),
        ) anyerror!mcp_call_capability.CallOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.lookup_calls += 1;
            self.last_lookup_tag = std.meta.activeTag(question);
            if (self.cancel_on_lookup) {
                cancel.store(true, .release);
                return .{ .status = .failed, .bytes = "The lookup was cancelled." };
            }
            return self.lookup_outcome;
        }

        fn authorize(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8) anyerror!mcp_call_capability.Authorization {
            return error.TestUnexpectedCall;
        }

        fn callTool(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: @FieldType(mcp_call_capability.Authorization, "allow"), _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
            return error.TestUnexpectedCall;
        }
    };

    const alloc = std.testing.allocator;

    const RunResult = struct {
        text: []u8,
        display: ?[]u8,
        ok: bool,
        fn deinit(self: @This(), a: Allocator) void {
            a.free(self.text);
            if (self.display) |d| a.free(d);
        }
    };
    const openCase = struct {
        fn exec(
            a: Allocator,
            fake: *FakeMcp,
            servers: []const []const u8,
            args_json: []const u8,
            skills_dir: ?[]const u8,
            cancel: *std.atomic.Value(bool),
        ) !RunResult {
            var display: ?[]u8 = null;
            errdefer if (display) |d| a.free(d);
            const ctx: tool_dispatch.DispatchContext = .{
                .allocator = a,
                .scratch_allocator = a,
                .skills_dir = skills_dir orelse "",
                .mcp_call_capability = .{
                    .context = fake,
                    .authorize_fn = FakeMcp.authorize,
                    .call_fn = FakeMcp.callTool,
                    .lookup_fn = FakeMcp.lookup,
                },
                .toolbox_mcp_servers = servers,
                .mcp_ctx = fake,
                .mcp_search_tools = FakeMcp.search,
                .display_output_sink = &display,
                .cancel_flag = cancel,
                .tool_call_id = fake.call_id,
                .mcp_access_changed = FakeMcp.accessChanged,
            };
            const decoded = (try decodeForTest(args_json)).input;
            defer decoded.deinit(a);
            const result = try open(ctx, decoded.as(Input));
            return switch (result) {
                .success => |text| .{ .text = text, .display = display, .ok = true },
                .failure => |text| .{ .text = text, .display = display, .ok = false },
                .rich => {
                    result.deinit(a);
                    return error.TestUnexpectedResult;
                },
            };
        }
    }.exec;

    // 1. OAuth needs_login returns the login sentence with login_sentence=true and zero bridge lookups.
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeAuthenticationRequired(alloc, "notion", .{
            .oauth = "MCP server 'notion' needs a login. Ask the user to run /mcp login notion, then try again.",
        });
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"notion\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server 'notion' needs a login. Ask the user to run /mcp login notion, then try again.", res.text);
        try std.testing.expect(fake.saw_login_sentence);
        try std.testing.expectEqual(@as(usize, 1), fake.search_calls);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
        try std.testing.expect(res.display == null);
    }

    // 2. OAuth with empty message falls back to the short login sentence.
    {
        var fake: FakeMcp = .{ .page = "{\"tools\":[],\"count\":0,\"authentication_required\":{\"server\":\"notion\",\"interactive\":true,\"message\":\"  \"}}" };
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"notion\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server 'notion' needs a login.", res.text);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 3. missing_env (named and empty variable) uses missingEnvironmentText instead of generic message.
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeAuthenticationRequired(alloc, "keyed", .{ .bearer_environment = "API_TOKEN" });
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"keyed"}, "{\"open\":\"keyed\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server 'keyed' needs API_TOKEN set before fx starts.", res.text);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeAuthenticationRequired(alloc, "keyed", .{ .bearer_environment = "" });
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"keyed"}, "{\"open\":\"keyed\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server 'keyed' needs a variable set before fx starts.", res.text);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 4. server_failed preserves single scalar encoding in model output and terminal-safe display output.
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeServerFailure(alloc, "a\"b", "boom <tag>\x1b");
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"a\"b"}, "{\"open\":\"a\\\"b\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server 'a&quot;b' is unavailable: boom &lt;tag&gt;&#x1b;", res.text);
        try std.testing.expectEqualStrings("MCP server 'a\"b' is unavailable: boom <tag>\\x1b", res.display.?);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 5. servers_changed reports the server-specific refusal directly without calling lookup.
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeServersChanged(alloc, tool_mcp_runtime.servers_changed_reason);
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"fixture"}, "{\"open\":\"fixture\",\"kind\":\"mcp_server\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings(
            "MCP server fixture is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason,
            res.text,
        );
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 6. server_not_found on a listed server reports unavailability, not missing.
    var tdir = std.testing.tmpDir(.{});
    defer tdir.cleanup();
    defer debug_trace.resetForTest();
    try initTrace(alloc, tdir.dir, "t.log");
    {
        var fake: FakeMcp = .{ .call_id = "u6" };
        const page = try mcp_tool_search.renderServerNotFound(alloc);
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"gone"}, "{\"open\":\"gone\",\"kind\":\"mcp_server\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server gone is not available right now. Ask the user to check it with fx mcp.", res.text);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
        try std.testing.expectEqual(@as(usize, 1), try countTrace(alloc, tdir.dir, "t.log", &.{ "event=listed_server_unavailable", "call=u6", "reason=unavailable" }));
        try std.testing.expectEqual(@as(usize, 0), try countTrace(alloc, tdir.dir, "t.log", &.{ "event=entry_not_found", "call=u6" }));
    }

    // 7. authentication_required for a different server (e.g. "db" vs "db.docs" or "DB") does not leak.
    for ([_][]const u8{ "db.docs", "DB" }) |target| {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeAuthenticationRequired(alloc, "db", .{ .bearer_environment = "PROD_DB_SECRET" });
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const args = try alloc.print("{{\"open\":\"{s}\"}}", .{target});
        defer alloc.free(args);
        const res = try openCase(alloc, &fake, &.{target}, args, null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expect(std.mem.find(u8, res.text, "PROD_DB_SECRET") == null);
        try std.testing.expect(std.mem.find(u8, res.text, "is not available right now") != null);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 8. A newly installed skill not in toolbox_mcp_servers still opens.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "skills/fresh");
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "skills/fresh/SKILL.md",
            .data = "---\nname: fresh\ndescription: fresh skill\n---\nFRESH_SKILL_BODY\n",
        });
        const skills_dir = try @import("../../core/shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "skills");
        defer alloc.free(skills_dir);
        var fake: FakeMcp = .{};
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"fresh\"}", skills_dir, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(res.ok);
        try std.testing.expect(std.mem.find(u8, res.text, "FRESH_SKILL_BODY") != null);
        try std.testing.expectEqual(@as(usize, 0), fake.search_calls);
    }

    // 9. Cancellation before openServer and during bridge lookup returns error.Cancelled.
    {
        var fake: FakeMcp = .{ .page = "{\"tools\":[],\"count\":0}" };
        var cancel = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.Cancelled, openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"notion\"}", null, &cancel));
        try std.testing.expectEqual(@as(usize, 0), fake.search_calls);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }
    {
        var fake: FakeMcp = .{ .page = "{\"tools\":[],\"count\":0}", .cancel_on_lookup = true };
        var cancel = std.atomic.Value(bool).init(false);
        try std.testing.expectError(error.Cancelled, openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"notion\"}", null, &cancel));
        try std.testing.expectEqual(@as(usize, 1), fake.lookup_calls);
    }

    // 10. A server whose tools do not fit in smallServerTools still falls back to lookup and succeeds.
    {
        var fake: FakeMcp = .{
            .page = "{\"tools\":[{\"name\":\"mcp_big_a\",\"open_for_arguments\":true}],\"count\":1,\"total_matches\":1}",
            .lookup_outcome = .{ .status = .ok, .bytes = "mcp_big_a\tDoes A\n" },
        };
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"big"}, "{\"open\":\"big\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(res.ok);
        try std.testing.expectEqual(@as(usize, 1), fake.lookup_calls);
        try std.testing.expectEqual(@as(?std.meta.Tag(mcp_call_capability.Lookup), .list_cached), fake.last_lookup_tag);
        try std.testing.expect(std.mem.find(u8, res.text, "mcp_big_a\tDoes A") != null);
    }
    // 10b. When smallServerTools fails with a non-cancel error, fallback stays `.list` (fresh).
    {
        var fake: FakeMcp = .{
            .search_error = error.TransientFailure,
            .lookup_outcome = .{ .status = .ok, .bytes = "mcp_big_a\tDoes A\n" },
        };
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"big"}, "{\"open\":\"big\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(res.ok);
        try std.testing.expectEqual(@as(usize, 1), fake.lookup_calls);
        try std.testing.expectEqual(@as(?std.meta.Tag(mcp_call_capability.Lookup), .list), fake.last_lookup_tag);
    }

    // 11. Missing server in authentication_required and blank error in server_failed fall through without lookup.
    for ([_][]const u8{
        "{\"tools\":[],\"count\":0,\"authentication_required\":{\"interactive\":true,\"message\":\"login\"}}",
        "{\"tools\":[],\"count\":0,\"state\":\"server_failed\",\"error\":\"   \"}",
    }) |page| {
        var fake: FakeMcp = .{ .page = page };
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"notion"}, "{\"open\":\"notion\",\"kind\":\"mcp_server\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("MCP server notion is not available right now. Ask the user to check it with fx mcp.", res.text);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 12. Scalar-encoded server name in authentication_required matches target and round-trips literal entities.
    {
        var fake: FakeMcp = .{};
        const page = try mcp_tool_search.writeAuthenticationRequired(alloc, "a\"b", .{ .oauth = "literal &lt;ok&gt;" });
        defer alloc.free(page);
        fake.page = page;
        var cancel = std.atomic.Value(bool).init(false);
        const res = try openCase(alloc, &fake, &.{"a\"b"}, "{\"open\":\"a\\\"b\"}", null, &cancel);
        defer res.deinit(alloc);
        try std.testing.expect(!res.ok);
        try std.testing.expectEqualStrings("literal &amp;lt;ok&amp;gt;", res.text);
        try std.testing.expectEqualStrings("literal &lt;ok&gt;", res.display.?);
        try std.testing.expectEqual(@as(usize, 0), fake.lookup_calls);
    }

    // 13-14. Listed lookup failure (scalar encoding, blank fallback, view_changed wins) and unlisted lookup failure.
    var cancel13 = std.atomic.Value(bool).init(false);
    for ([_]struct { id: []const u8, srv: []const u8, args: []const u8, se: ?anyerror, bytes: []const u8, vc: bool, want: []const u8, disp: ?[]const u8, ev: []const []const u8, no: []const []const u8 }{
        .{ .id = "u13a", .srv = "s", .args = "{\"open\":\"s\",\"kind\":\"mcp_server\"}", .se = error.TransientFailure, .bytes = "MCP server 'a<b' failed &lt;ok&gt;", .vc = false, .want = "MCP server 'a&lt;b' failed &amp;lt;ok&amp;gt;", .disp = "MCP server 'a<b' failed &lt;ok&gt;", .ev = &.{ "event=listed_server_unavailable", "call=u13a", "reason=lookup_failed" }, .no = &.{ "event=entry_not_found", "call=u13a" } },
        .{ .id = "u13b", .srv = "s", .args = "{\"open\":\"s\",\"kind\":\"mcp_server\"}", .se = error.TransientFailure, .bytes = "   ", .vc = false, .want = "MCP server s is not available right now. Ask the user to check it with fx mcp.", .disp = null, .ev = &.{ "event=listed_server_unavailable", "call=u13b", "reason=unavailable" }, .no = &.{ "event=entry_not_found", "call=u13b" } },
        .{ .id = "u13c", .srv = "s", .args = "{\"open\":\"s\",\"kind\":\"mcp_server\"}", .se = error.TransientFailure, .bytes = "boom", .vc = true, .want = "MCP server s is not available to this work: " ++ tool_mcp_runtime.servers_changed_reason, .disp = null, .ev = &.{ "event=listed_server_unavailable", "call=u13c", "reason=view_changed" }, .no = &.{ "reason=lookup_failed", "call=u13c" } },
        .{ .id = "u14", .srv = "other", .args = "{\"open\":\"absent\",\"kind\":\"mcp_server\"}", .se = null, .bytes = "nope", .vc = false, .want = "No MCP server named absent is in the toolbox menu. Use toolbox search to find it.", .disp = null, .ev = &.{ "event=entry_not_found", "call=u14" }, .no = &.{ "event=listed_server_unavailable", "call=u14" } },
    }) |c| {
        var fk: FakeMcp = .{ .call_id = c.id, .search_error = c.se, .lookup_outcome = .{ .status = .failed, .bytes = c.bytes }, .view_changed = c.vc };
        const r = try openCase(alloc, &fk, &.{c.srv}, c.args, null, &cancel13);
        defer r.deinit(alloc);
        try std.testing.expect(!r.ok and std.mem.eql(u8, c.want, r.text) and (c.disp == null or std.mem.eql(u8, c.disp.?, r.display.?)));
        try std.testing.expect(try countTrace(alloc, tdir.dir, "t.log", c.ev) == 1 and try countTrace(alloc, tdir.dir, "t.log", c.no) == 0);
    }
}

test "toolbox open fixed-seed fuzz preserves shared-name and listed-server invariants" {
    const alloc = std.testing.allocator;
    const sc = @import("../../core/skills/skill_contract.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "s/alpha");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "s/alpha/SKILL.md", .data = "---\nname: alpha\ndescription: d\n---\nALPHA_BODY\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "s/alpha/ref.md", .data = "R\n" });
    const sdir = try test_io.dirRealpathAlloc(alloc, tmp.dir, "s");
    defer alloc.free(sdir);
    const spath = try test_io.dirRealpathAlloc(alloc, tmp.dir, "s/alpha");
    defer alloc.free(spath);
    defer debug_trace.resetForTest();
    try initTrace(alloc, tmp.dir, "fuzz.log");
    const locs: sc.Locations = .{ .namespace = 3, .roots = &.{sdir}, .skills = &.{.{ .name = "alpha", .description = "d", .path = spath, .source = .global_fx }} };
    const St = struct { page: []const u8, err: bool, out: mcp_call_capability.CallOutcome, vc: bool, sc: usize = 0, lc: usize = 0 };
    const Cb = struct {
        fn sr(p: *anyopaque, a: Allocator, _: tool_mcp_runtime.SearchRequest, _: core_types.PermissionRuleSet, _: @import("../../core/config/context_limits.zig").Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) anyerror!tool_mcp_runtime.SearchResult {
            const s: *St = @ptrCast(@alignCast(p));
            s.sc += 1;
            return if (s.err) error.TransientFailure else .{ .model_output = try a.dupe(u8, s.page) };
        }
        fn lk(p: *anyopaque, _: Allocator, _: mcp_call_capability.Lookup, _: *std.atomic.Value(bool)) anyerror!mcp_call_capability.CallOutcome {
            const s: *St = @ptrCast(@alignCast(p));
            s.lc += 1;
            return s.out;
        }
        fn ch(p: *anyopaque, _: tool_mcp_runtime.Access) bool {
            return @as(*St, @ptrCast(@alignCast(p))).vc;
        }
    };
    const pages = [_][]const u8{ "{\"tools\":[{\"name\":\"mcp_alpha_a\",\"arguments\":{\"type\":\"object\"}}],\"count\":1,\"total_matches\":1}", "{\"tools\":[],\"state\":\"server_not_found\"}", "{\"tools\":[],\"count\":0,\"authentication_required\":{\"server\":\"db\",\"interactive\":false,\"environment\":\"PROD_DB_SECRET\"}}", "{\"tools\":[],\"count\":0,\"state\":\"server_failed\",\"error\":\"   \"}", "{\"tools\":[],\"count\":0,\"authentication_required\":{\"interactive\":true,\"message\":\"login\"}}", "{\"tools\":[],\"count\":0}" };
    const args_t = [_][]const u8{ "{\"open\":\"alpha\"}", "{\"open\":\"alpha\",\"resource\":\"ref.md\"}", "{\"open\":\"alpha\",\"kind\":\"skill\"}", "{\"open\":\"alpha\",\"kind\":\"skill\",\"resource\":\"ref.md\"}", "{\"open\":\"alpha\",\"kind\":\"mcp_server\"}", "{\"open\":\"alpha\",\"kind\":\"mcp_server\",\"resource\":\"ref.md\"}", "{\"open\":\"alpha\",\"kind\":\"tool\"}", "{\"open\":\"alpha\",\"kind\":\"tool\",\"resource\":\"ref.md\"}" };
    const outs = [_]mcp_call_capability.CallOutcome{ .{ .status = .ok, .bytes = "t\td\n" }, .{ .status = .failed, .bytes = "boom" }, .{ .status = .failed, .bytes = "   " } };
    const caps = [_]usize{ 64 * 1024, 512, 260, 128 };
    const kinds = [_]?toolbox_core.Kind{ null, .skill, .mcp_server, .tool };
    var prng = std.Random.DefaultPrng.init(0x5a17_7001);
    const rng = prng.random();
    for (0..128) |i| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fuzz.log", .data = "" });
        const hs, const is, const ib, const ki, const hr, const hc, const pk = .{ rng.boolean(), rng.boolean(), rng.boolean(), rng.uintLessThan(usize, 4), rng.uintLessThan(usize, 2), rng.boolean(), rng.uintLessThan(usize, 7) };
        const kd, const cap = .{ kinds[ki], caps[rng.uintLessThan(usize, 4)] };
        var f: St = .{ .page = if (pk < 6) pages[pk] else "", .err = pk == 6, .out = outs[rng.uintLessThan(usize, 3)], .vc = rng.boolean() };
        var ck: tool_dispatch.ModelContentKind = .ordinary;
        var cb: [16]u8 = undefined;
        const ctok = std.fmt.bufPrint(&cb, "call=fz{d}", .{i}) catch unreachable;
        const r = try openText(.{ .allocator = alloc, .scratch_allocator = alloc, .tool_call_id = ctok[5..], .skills_dir = if (hs) sdir else "", .skill_locations = if (hs) &locs else null, .toolbox_mcp_servers = if (is) &.{"alpha"} else &.{}, .toolbox_behind = if (ib) &.{"alpha"} else &.{}, .mcp_call_capability = if (hc) .{ .context = &f, .authorize_fn = BallastFixture.authorize, .call_fn = BallastFixture.callTool, .lookup_fn = Cb.lk } else null, .mcp_ctx = &f, .mcp_search_tools = Cb.sr, .mcp_access_changed = Cb.ch, .max_tool_result_bytes = cap, .model_content_kind_sink = &ck }, args_t[ki * 2 + hr]);
        defer alloc.free(r.text);
        try std.testing.expect(std.mem.find(u8, r.text, "PROD_DB_SECRET") == null and (!(ck == .complete_skill and r.ok) or r.text.len <= cap));
        if (hs and kd == null) try std.testing.expect(f.sc == 0 and f.lc == 0 and try countTrace(alloc, tmp.dir, "fuzz.log", &.{ "event=server_lookup_started", ctok }) == 0);
        if (is and !r.ok and (kd == .mcp_server or (kd == null and !hs and !ib))) try std.testing.expect(std.mem.find(u8, r.text, "No MCP server named") == null and std.mem.find(u8, r.text, "Nothing named") == null and try countTrace(alloc, tmp.dir, "fuzz.log", &.{ "event=entry_not_found", ctok }) == 0);
        if (!is and kd == .mcp_server and !r.ok) try std.testing.expectEqual(@as(usize, 0), try countTrace(alloc, tmp.dir, "fuzz.log", &.{ "event=listed_server_unavailable", ctok }));
    }
}
