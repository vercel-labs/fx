const std = @import("std");
const observation = @import("../agent/runtime/observation.zig");
const capability_retrieval = @import("capability_retrieval.zig");
const types = @import("../shared/types.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const context_limits = @import("../config/context_limits.zig");
const elicitation = @import("../mcp/elicitation.zig");
const mrtr = @import("../mcp/mrtr.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const access_policy = @import("../mcp/access_policy.zig");
const toolbox = @import("toolbox.zig");
const mcp_tool_words = @import("../mcp/tool_words.zig");
const mcp_tool_names = @import("../mcp/tool_names.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// Whether an advertised dynamic MCP tool is usable under `Access`: present and
/// allowed (`.available`), omitted by loaded catalogs (`.absent`), or blocked
/// by lookup failure, access limits, held state, or a missing catalog (`.unavailable`).
pub const ToolAvailability = enum { available, absent, unavailable };

/// Whether the tool alias `name` names is one `Access` may use. A list it reads
/// stops when the cancel flag is set, returning `error.Cancelled`.
pub const HasToolFn = *const fn (*anyopaque, []const u8, Access, ?*std.atomic.Value(bool)) LookupError!ToolAvailability;
/// The server and tool's own name behind alias `name`, for the lines that
/// name it in words; null when no loaded list has it. Lives in the allocator.
pub const ToolNameFn = *const fn (*anyopaque, Allocator, []const u8) Allocator.Error!?types.McpToolName;
/// What the catalog knows of the MCP tool an alias names, for its permission
/// checks (`types.McpPermission`).
pub const PermissionLookup = union(enum) {
    found: types.McpPermission,
    /// No list has the tool, even after fx read again each list that could
    /// have it and whose server answers; the words the model reads about why,
    /// such as a server that is down, when fx knows them.
    missing: ?[]const u8,
    /// The host has no catalog to ask.
    no_catalog,
};

/// A permission lookup fails only for memory, or when the turn is
/// cancelled while it reads a server's list.
pub const LookupError = Allocator.Error || error{Cancelled};
/// `PermissionLookup` for alias `name`, under `rules` and `access`, which
/// decide what a missing tool's words may say. A list it reads stops when
/// the cancel flag is set, and the lookup returns `error.Cancelled`. Lives
/// in the allocator.
pub const PermissionFn = *const fn (*anyopaque, Allocator, []const u8, types.PermissionRuleSet, Access, ?*std.atomic.Value(bool)) LookupError!PermissionLookup;
/// Whether `access` is a subagent's view of servers that have changed since it was given, which allows nothing now.
pub const AccessChangedFn = *const fn (*anyopaque, Access) bool;
/// What a search of MCP says when there is no MCP to search.
pub const unavailable_search_output = "{\"tools\":[],\"count\":0,\"state\":\"unavailable\"}";

/// Why a subagent's lookup of an MCP tool, server or search finds nothing after
/// the session's servers changed under it, in the words every such answer ends with.
pub const servers_changed_reason = "the session's MCP servers changed after it began. Work that starts later sees the current servers.";

/// What a subagent hears for an MCP tool its view of the session's servers no
/// longer holds: the cause, not that the tool is missing. Owned by `arena`.
pub fn staleViewRefusalTexts(arena: Allocator, tool: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(arena, "{f} is not available to this work: {s}", .{ model_context_encoding.scalar(tool), servers_changed_reason });
}
/// Checks a call's arguments for the tool alias `name` names; a list it
/// reads stops when the cancel flag is set, with `error.Cancelled`.
pub const ValidateToolFn = *const fn (*anyopaque, Allocator, []const u8, []const u8, Access, ?*std.atomic.Value(bool)) anyerror!ValidationResult;
pub const CallToolFn = *const fn (*anyopaque, Allocator, []const u8, []const u8, usize, CallOptions) anyerror!?CallResult;
pub const SearchRequest = capability_retrieval.Request;
pub const SearchToolsFn = *const fn (*anyopaque, Allocator, SearchRequest, types.PermissionRuleSet, context_limits.Values, Access, ?*std.atomic.Value(bool)) anyerror!SearchResult;
pub const ToolSchemaFn = *const fn (*anyopaque, Allocator, []const u8, types.PermissionRuleSet, context_limits.Values, Access, ?*std.atomic.Value(bool)) anyerror!?ToolSchemaResult;

pub const Progress = mcp_contract.Progress;
pub const ProgressSink = mcp_contract.ProgressSink;

/// The MCP servers an agent may use, by name: an instance's profile.
const ServerFilter = struct {
    context: *const anyopaque,
    allows_fn: *const fn (*const anyopaque, []const u8) bool,

    pub fn allows(self: ServerFilter, server: []const u8) bool {
        return self.allows_fn(self.context, server);
    }
};

pub const Access = union(enum) {
    unrestricted,
    disabled,
    /// Every tool of a server the filter allows. The host, which knows each
    /// tool's server, decides.
    servers: ServerFilter,
    /// A subagent's view of the servers: the tools and servers its parent had when it was made.
    scoped: struct {
        captured: *const access_policy.View,
    },
};

pub const DefinitionSnapshot = union(enum) {
    current,
    unavailable,
    updated: SelectedTool,
};

pub const SnapshotToolFn = *const fn (*anyopaque, Allocator, []const u8, Binding, types.PermissionRuleSet, context_limits.Values, Access) anyerror!DefinitionSnapshot;

pub const Binding = types.McpToolBinding;

/// Who reads a call's result.
pub const ResultView = enum {
    /// A command, through `fx mcp call`: not an envelope but the data itself,
    /// from every content item the server sent (`src/core/mcp/tool_result.zig`
    /// `commandData`).
    as_sent,
    /// The model: a text item that only repeats `structuredContent` goes when the
    /// structured copy reaches the model whole (`src/core/mcp/tool_result.zig`).
    model,
};

pub const CallOptions = struct {
    observer: ?*observation.Observer = null,
    call_id: ?[]const u8 = null,
    mcp_observation: ?*observation.McpCall = null,
    expected_binding: ?Binding = null,
    expected_runtime_generation: ?u64 = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    progress: ?ProgressSink = null,
    input_responder: ?InputResponder = null,
    continuation: ?Continuation = null,
    access: Access = .unrestricted,
    /// The model, unless the caller is `fx mcp call`'s bridge, which names `.as_sent`.
    view: ResultView = .model,
};

pub const InputRequired = struct {
    /// A 2026 round as the engine read it: the question's requests, in order, as slices of the server's own bytes
    /// that stay valid while the question is asked. Empty for a 2025 question and a test, which give the text form.
    requests: []const mrtr.RawRequest = &.{},
    /// `{key: request, ...}` as text, read when `requests` is empty.
    input_requests_json: []const u8,
    request_state_json: ?[]const u8 = null,
    legacy_retry_without_responses: bool = false,
    legacy_url_phase: LegacyUrlPhase = .consent,
    legacy_url_completion_signal: ?*const LegacyUrlCompletionSignal = null,
};

const LegacyUrlPhase = enum {
    consent,
    await_completion,
};

const LegacyUrlCompletionStatus = enum(u8) {
    pending,
    completed,
    cancelled,
};

/// Borrowed wake state for one legacy URL-required interaction. The runtime
/// owns its lifetime; product adapters may observe it only during a responder
/// callback and must not retain either pointer.
pub const LegacyUrlCompletionSignal = struct {
    wake: std.atomic.Value(bool) = .init(false),
    status: std.atomic.Value(LegacyUrlCompletionStatus) = .init(.pending),
};

/// Who asked. An MCP server asks through its tool call, and its prompts name it.
/// The host (fx itself) asks for its own setup and names no server. Only fx code
/// that builds an origin sets the kind; a server's request data never does.
pub const OriginKind = enum { mcp_server, host };

pub const InputOrigin = struct {
    wire: elicitation.Wire,
    kind: OriginKind = .mcp_server,
    server_name: []const u8,
    operation: elicitation.Operation,
    runtime_generation: u64 = 0,
    connection_generation: u64,
    client_generation: u64,
    catalog_generation: u64,
    request_generation: u64,
    auth_generation: u64,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool) = null,
};

pub const InputIdentityWitness = struct {
    runtime_generation: u64 = 0,
    connection_generation: u64,
    client_generation: u64,
    catalog_generation: u64,
    auth_generation: u64,
};

pub const InputResponder = struct {
    context: *anyopaque,
    capabilities: elicitation.Capabilities = .{},
    legacy_url_manual_completion: bool = false,
    callback: *const fn (*anyopaque, Allocator, InputOrigin, InputRequired) anyerror![]const u8,
    continuation_terminal: ?*const fn (*anyopaque, Allocator, InputOrigin, ContinuationTerminal) void = null,
    /// Tells the user, where this surface shows MCP warnings, that fx declined a question it could not take.
    /// The text is fx's reason (`elicitation_interaction.declinedText`), safe for a terminal, and valid for the call.
    declined_notice: ?*const fn (*anyopaque, text: []const u8) void = null,
    /// Set (release) once the terminal behind this responder has hung up. A reader on another task checks it
    /// with an acquire load, so a question is not asked again on a dead terminal.
    hung_up: ?*const std.atomic.Value(bool) = null,

    pub fn finish(self: InputResponder, alloc: Allocator, origin: InputOrigin, outcome: ContinuationTerminal) void {
        const callback = self.continuation_terminal orelse return;
        callback(self.context, alloc, origin, outcome);
    }

    pub fn declined(self: InputResponder, text: []const u8) void {
        const notice = self.declined_notice orelse return;
        notice(self.context, text);
    }
};

const InputCompletion = struct {
    responder: InputResponder,
    origin: InputOrigin,

    pub fn finish(self: InputCompletion, alloc: Allocator, outcome: ContinuationTerminal) void {
        self.responder.finish(alloc, self.origin, outcome);
    }
};

pub const LegacyUrlCompletion = struct {
    server_name: []const u8,
    elicitation_id: []const u8,
    runtime_generation: u64 = 0,
    connection_generation: u64,
    client_generation: u64,
    auth_generation: u64,
};

pub const LegacyUrlCompletionSink = struct {
    context: *anyopaque,
    /// Accepts the unique outbound ACP elicitation id. The legacy wire id is
    /// not unique across recovered connections and cannot own cleanup.
    accept: *const fn (*anyopaque, InputOrigin, []const u8) LegacyUrlAcceptTransition,
    consume: *const fn (*anyopaque, LegacyUrlCompletion) LegacyUrlConsumeTransition,
    publish: *const fn (*anyopaque, []u8) void,

    /// Publishes a completion that came before the client's consent, and says
    /// what is left; null when the sink no longer knows the elicitation.
    pub fn settleAccept(sink: LegacyUrlCompletionSink, accepted: LegacyUrlAcceptTransition) ?LegacyUrlAcceptStatus {
        return switch (accepted) {
            .missing => null,
            .awaiting_completion => .awaiting_completion,
            .completed => |id| completed: {
                sink.publish(sink.context, id);
                break :completed .completed;
            },
        };
    }

    /// A server's completion, published once the client has consented.
    pub fn complete(sink: LegacyUrlCompletionSink, completion: LegacyUrlCompletion) void {
        switch (sink.consume(sink.context, completion)) {
            .missing => {},
            .consumed => |id| if (id) |owned| sink.publish(sink.context, owned),
        }
    }
};

pub const LegacyUrlConsumeTransition = union(enum) {
    missing,
    consumed: ?[]u8,
};

const LegacyUrlAcceptStatus = enum {
    awaiting_completion,
    completed,
};

pub const LegacyUrlAcceptTransition = union(enum) {
    missing,
    awaiting_completion,
    completed: []u8,
};

pub const ContinuationTerminal = enum {
    completed,
    abandoned,
};

pub const Continuation = struct {
    input_responses_json: []const u8,
    request_state_json: ?[]const u8 = null,
};

pub const CallStatus = enum {
    success,
    tool_failure,
    protocol_failure,
    /// The tool ran, and its answer was larger than fx takes from one call
    /// in the `as_sent` view, so fx kept none of it. A command hears so and
    /// never gets a cut (`tool_result.tooLargeText`).
    too_large,

    pub fn observed(self: CallStatus) observation.McpStatus {
        return switch (self) {
            .success => .success,
            .tool_failure, .protocol_failure, .too_large => .failure,
        };
    }
};

test "MCP hook statuses normalize tool, protocol, and too-large failures" {
    try std.testing.expectEqual(observation.McpStatus.success, CallStatus.success.observed());
    try std.testing.expectEqual(observation.McpStatus.failure, CallStatus.tool_failure.observed());
    try std.testing.expectEqual(observation.McpStatus.failure, CallStatus.protocol_failure.observed());
    try std.testing.expectEqual(observation.McpStatus.failure, CallStatus.too_large.observed());
}

pub const CallResult = struct {
    model_output: []const u8,
    images: []types.ToolImage = &.{},
    status: CallStatus = .success,
    /// Pre-cut cause computed from the full server error when `model_output`
    /// was truncated to fit `max_tool_result_bytes`. Owned.
    status_detail: ?[]const u8 = null,

    pub fn deinit(self: *CallResult, alloc: Allocator) void {
        alloc.free(self.model_output);
        types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| alloc.free(detail);
        self.* = undefined;
    }

    pub fn takeImages(self: *CallResult) []types.ToolImage {
        const images = self.images;
        self.images = &.{};
        return images;
    }

    pub fn takeStatusDetail(self: *CallResult) ?[]u8 {
        const detail = self.status_detail orelse return null;
        self.status_detail = null;
        return @constCast(detail);
    }

    pub fn takeModelOutput(self: *CallResult, alloc: Allocator) []const u8 {
        const model_output = self.model_output;
        types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| alloc.free(detail);
        self.* = undefined;
        return model_output;
    }
};

pub const ValidationResult = union(enum) {
    valid: u64,
    invalid: []const u8,
    not_available,
};

/// Owned by a search result, or borrowed from a tool execution arena.
pub const SelectedTool = struct {
    name: []const u8,
    schema_json: []const u8,
    mcp_binding: ?Binding = null,

    pub fn deinit(self: SelectedTool, alloc: Allocator) void {
        alloc.free(self.name);
        alloc.free(self.schema_json);
    }
};

pub fn freeSelectedTools(alloc: Allocator, tools: []const SelectedTool) void {
    for (tools) |tool| tool.deinit(alloc);
    alloc.free(tools);
}

pub const SearchResult = struct {
    model_output: []u8,
    notice: ?[]u8 = null,
    selected_tools: []const SelectedTool = &.{},

    pub fn deinit(self: *SearchResult, alloc: Allocator) void {
        alloc.free(self.model_output);
        freeSelectedTools(alloc, self.selected_tools);
        if (self.notice) |notice| alloc.free(notice);
        self.* = undefined;
    }
};

pub const ToolSchemaResult = union(enum) {
    selected: Payload,
    rejected: Payload,

    pub const Payload = struct {
        model_output: []u8,
        notice: ?[]u8 = null,
        mcp_binding: ?Binding = null,
    };

    pub fn deinit(self: *ToolSchemaResult, alloc: Allocator) void {
        const payload = switch (self.*) {
            .selected => |value| value,
            .rejected => |value| value,
        };
        alloc.free(payload.model_output);
        if (payload.notice) |notice| alloc.free(notice);
        self.* = undefined;
    }
};

pub const RuntimeCapabilities = struct {
    context: ?*anyopaque = null,
    has_tool: ?HasToolFn = null,
    tool_name: ?ToolNameFn = null,
    permission: ?PermissionFn = null,
    validate_tool: ?ValidateToolFn = null,
    call_tool: ?CallToolFn = null,
    access: Access = .unrestricted,
    /// The turn's cancel flag, which stops a permission lookup that reads a
    /// server's list.
    cancel: ?*std.atomic.Value(bool) = null,
};

/// The server and tool's own name of the MCP tool `call` runs or a toolbox
/// open opens: `call.mcp_tool` when a host already named it, else what
/// `runtime`'s catalog says. Null for any other call and for a tool no
/// loaded list has. Lives in `arena`.
pub fn callToolName(runtime: RuntimeCapabilities, arena: Allocator, call: types.ToolCall) Allocator.Error!?types.McpToolName {
    if (call.mcp_tool) |name| return name;
    const alias = try toolbox.mcpToolTarget(arena, call.name, call.arguments_json) orelse return null;
    const context = runtime.context orelse return null;
    const tool_name = runtime.tool_name orelse return null;
    return tool_name(context, arena, alias);
}

/// What `runtime`'s catalog knows of MCP tool `alias` (`PermissionLookup`).
pub fn lookupPermission(runtime: RuntimeCapabilities, arena: Allocator, alias: []const u8, rules: types.PermissionRuleSet) LookupError!PermissionLookup {
    const context = runtime.context orelse return .no_catalog;
    const permission = runtime.permission orelse return .no_catalog;
    return permission(context, arena, alias, rules, runtime.access, runtime.cancel);
}

/// The names of MCP tool `alias` when its catalog does not know it: the
/// permission name from `named` when the host named the tool, else the
/// alias, and never unique, so only a rule by the alias allows it. Lives in
/// `arena`.
pub fn fallbackPermission(arena: Allocator, alias: []const u8, named: ?types.McpToolName) Allocator.Error!types.McpPermission {
    const tool = named orelse return .{ .name = alias, .alias = alias };
    return .{
        .name = try mcp_tool_names.permissionNameOf(arena, tool.server, tool.tool),
        .alias = alias,
        .identity = try fmt_rt.allocPrint(arena, "{d}:{s}{s}", .{ tool.server.len, tool.server, tool.tool }),
    };
}

/// `call`, named by `callToolName`, for the lines that show it.
pub fn withToolName(runtime: RuntimeCapabilities, arena: Allocator, call: types.ToolCall) Allocator.Error!types.ToolCall {
    var named = call;
    named.mcp_tool = try callToolName(runtime, arena, call);
    return named;
}

pub fn validateAdvertisedDynamicTool(
    input: AvailabilityInput,
    arena: Allocator,
    name: []const u8,
    arguments_json: []const u8,
) !ValidationResult {
    if (input.is_registered_tool) return .not_available;
    const context = input.runtime.context orelse return .not_available;
    const validate_tool = input.runtime.validate_tool orelse return .not_available;
    return try validate_tool(context, arena, name, arguments_json, input.runtime.access, input.runtime.cancel);
}

const AvailabilityInput = struct {
    is_registered_tool: bool,
    advertised_dynamic_tool_names: []const []const u8,
    runtime: RuntimeCapabilities,
};

pub fn isAdvertisedDynamicToolName(
    advertised_dynamic_tool_names: []const []const u8,
    name: []const u8,
) bool {
    for (advertised_dynamic_tool_names) |advertised| {
        if (std.mem.eql(u8, advertised, name)) return true;
    }
    return false;
}

pub fn dynamicToolAvailability(input: AvailabilityInput, name: []const u8) LookupError!ToolAvailability {
    if (input.is_registered_tool) return .absent;
    if (!isAdvertisedDynamicToolName(input.advertised_dynamic_tool_names, name)) return .absent;
    const context = input.runtime.context orelse return .unavailable;
    const has_tool = input.runtime.has_tool orelse return .unavailable;
    return has_tool(context, name, input.runtime.access, input.runtime.cancel);
}

pub fn isAvailableDynamicTool(input: AvailabilityInput, name: []const u8) LookupError!bool {
    return (try dynamicToolAvailability(input, name)) == .available;
}

/// What a call of an advertised MCP tool says when the tool is gone or its
/// catalog cannot supply it: visible model text naming the tool, and a
/// human-readable display line without the raw alias or toolbox wrapper.
pub noinline fn unavailableOutputTexts(
    alloc: Allocator,
    name: []const u8,
    mcp_tool: ?types.McpToolName,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    const model = blk: {
        const encoded = model_context_encoding.scalarAlloc(alloc, name) catch return error.OutOfMemory;
        defer alloc.free(encoded);
        break :blk try fmt_rt.allocPrint(
            alloc,
            "{s} is no longer available. Use toolbox search to find current tools.",
            .{encoded},
        );
    };
    errdefer alloc.free(model);
    const display = if (types.isMcpToolName(name) or mcp_tool != null) blk: {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const shown = try mcp_tool_words.words(scratch.allocator(), name, mcp_tool, "");
        break :blk try fmt_rt.allocPrint(alloc, "{s} is no longer available.", .{shown});
    } else blk: {
        const safe = try alloc.print("{f}", .{text_utils.terminalSafe(name)});
        defer alloc.free(safe);
        break :blk try fmt_rt.allocPrint(alloc, "{s} is no longer available.", .{safe});
    };
    display[0] = std.ascii.toUpper(display[0]);
    return .{ .model = model, .display = display };
}

/// The result of a direct call of an MCP tool the request didn't send, even
/// one the model opened: the model hears how to run it, and the person
/// reads the tool in words, from `mcp_tool` when the catalog names it, never
/// its alias or the toolbox. The name is the model's, so it is written as
/// visible text.
pub fn notSelectedOutputTexts(arena: Allocator, name: []const u8, mcp_tool: ?types.McpToolName) !model_context_encoding.ModelAndDisplay {
    const shown = model_context_encoding.scalar(name);
    const model = try model_context_encoding.formatModelAndDisplay(
        arena,
        "{f} is not one of the tools in this request. Open it with toolbox to see its arguments, then call toolbox with run: \"{f}\" and those arguments.",
        .{ shown, shown },
    );
    const words = try mcp_tool_words.words(arena, name, mcp_tool, "");
    const display = try arena.print("{s} wasn't in this request's tools, so fx didn't run it.", .{words});
    display[0] = std.ascii.toUpper(display[0]);
    return .{ .model = model.model, .display = display };
}

test "a direct call of a tool the request didn't send names it as visible text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = (try notSelectedOutputTexts(arena_state.allocator(), "mcp_x\x00y", null)).model;
    try std.testing.expect(std.mem.find(u8, text, "mcp_x&#x00;y is not one of the tools") != null);
    for (text) |byte| try std.testing.expect(byte >= 0x20);
    // The person reads the tool in words, never the alias or the toolbox.
    const shown = (try notSelectedOutputTexts(arena_state.allocator(), "mcp_fixture_echo", null)).display.?;
    try std.testing.expectEqualStrings("Fixture to echo wasn't in this request's tools, so fx didn't run it.", shown);
    const unsure = (try notSelectedOutputTexts(arena_state.allocator(), "mcp_x\x00y", null)).display.?;
    try std.testing.expectEqualStrings("An MCP tool wasn't in this request's tools, so fx didn't run it.", unsure);
    // The catalog's names say which tool an alias the guess can't be sure of is.
    const named = (try notSelectedOutputTexts(arena_state.allocator(), "mcp_my_srv_echo", .{ .server = "my_srv", .tool = "echo" })).display.?;
    try std.testing.expectEqualStrings("My_srv to echo wasn't in this request's tools, so fx didn't run it.", named);
}
