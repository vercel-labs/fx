const std = @import("std");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const notification_contract = @import("../../notifications/notification_contract.zig");
const types = @import("../../shared/types.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const host_target = @import("../../hosts/target.zig");
const hooks_host = @import("../../hooks_host/hooks_host.zig");
const host_hooks = @import("../../../host/hooks/hooks.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const child_env = @import("../../child_env/child_env.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

pub const UserHooksRuntime = if (host_target.is_wasm) opaque {} else hooks_host.Runtime;

pub const ScopeKind = enum {
    interactive,
    ask,
    acp,
    subagent,
};

pub const Scope = struct {
    kind: ScopeKind,
    workspace_root: []const u8,
    session_id: ?[]const u8 = null,
    subagent_id: ?u64 = null,
};

pub const Invocation = struct {
    scope: Scope,
    turn_id: ?u64 = null,
};

pub const AttentionKind = notification_contract.AttentionKind;

/// One open session's hook state across its turns. The surface owns it and
/// keeps it until the session closes. A resumed session skips SessionStart;
/// otherwise SessionStart runs once, and its context stays pending until a
/// turn that carries it is kept in history.
pub const SessionHooksState = struct {
    alloc: Allocator = std.heap.c_allocator,
    resumed: bool = false,
    session_started: bool = false,
    pending_context: ?[]u8 = null,

    pub fn init(alloc: Allocator) SessionHooksState {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *SessionHooksState) void {
        if (self.pending_context) |text| self.alloc.free(text);
        self.* = undefined;
    }

    pub fn setPending(self: *SessionHooksState, text: []const u8) Allocator.Error!void {
        if (self.pending_context) |old| self.alloc.free(old);
        self.pending_context = null;
        if (text.len == 0) return;
        self.pending_context = try self.alloc.dupe(u8, text);
    }

    pub fn clearPending(self: *SessionHooksState) void {
        if (self.pending_context) |text| {
            self.alloc.free(text);
            self.pending_context = null;
        }
    }

    pub fn resetForNew(self: *SessionHooksState) void {
        self.clearPending();
        self.resumed = false;
        self.session_started = false;
    }

    pub fn resetForResume(self: *SessionHooksState) void {
        self.clearPending();
        self.resumed = true;
        self.session_started = false;
    }
};

pub const PostTurnEndInput = struct {
    invocation: Invocation,
    outcome: types.TurnPresentationOutcome,
    provider_disposition: ?types.ProviderCompletionDisposition = null,
    /// Every message the turn answered was a monitor's event, none the
    /// person's or another agent's.
    monitor_events_only: bool = false,
};

pub const AttentionRequiredInput = struct {
    invocation: Invocation,
    kind: AttentionKind,
};

/// The notification callbacks a surface binds for its turns: the terminal
/// sounds at the end of a turn and when fx needs the person.
pub const RuntimeView = struct {
    post_turn_end: ?*const fn (*anyopaque, PostTurnEndInput) void = null,
    post_turn_end_ctx: ?*anyopaque = null,
    attention_required: ?*const fn (*anyopaque, AttentionRequiredInput) void = null,
    attention_required_ctx: ?*anyopaque = null,

    pub fn empty() RuntimeView {
        return .{};
    }

    pub fn hasPostTurnEnd(self: RuntimeView) bool {
        return self.post_turn_end != null;
    }

    pub fn hasAttentionRequired(self: RuntimeView) bool {
        return self.attention_required != null;
    }

    pub fn runPostTurnEnd(self: RuntimeView, input: PostTurnEndInput) void {
        const handler = self.post_turn_end orelse return;
        handler(self.post_turn_end_ctx.?, input);
    }

    pub fn runAttentionRequired(self: RuntimeView, input: AttentionRequiredInput) void {
        const handler = self.attention_required orelse return;
        handler(self.attention_required_ctx.?, input);
    }
};

pub const LifecycleContext = struct {
    view: RuntimeView = .{},
    scope: Scope,
    /// Must be the same allocator that frees the `Agent` (owns the kept toolbox menu), never a per-turn arena.
    outcome_allocator: Allocator,
    /// The user's hooks runtime, or null when this surface runs none.
    user_hooks: ?*UserHooksRuntime = null,
    /// The host hooks front door for this turn.
    hooks: ?*host_hooks.Hooks = null,
    /// The open session's hook state, when the surface keeps one across turns.
    session_hooks: ?*SessionHooksState = null,
    /// Whether only hooks a person trusted may run. Every surface keeps it on: a waiting hook never
    /// runs, and the default is the safe value.
    trust_required: bool = true,
    /// The turn runs inside the libfx SDK (reported as surface "libfx").
    libfx: bool = false,
    /// A subagent's parent session id, borrowed for the turn. Null for the main agent.
    parent_session_id: ?[]const u8 = null,
    /// A subagent's chat, at the top of its tree, and its names below it,
    /// for its hooks, as its programs get them (`tool_runtime.Context.program_identity`).
    /// Null for an agent whose own session is the chat. Borrowed for the turn.
    program_identity: ?child_env.Identity = null,

    /// Which agent sends the turn's model requests, for the provider's trace headers.
    pub fn agentTrace(self: LifecycleContext) agent_stream_provider.AgentTrace {
        return switch (self.scope.kind) {
            .subagent => .{ .kind = .subagent, .parent_session_id = self.parent_session_id },
            .interactive, .ask, .acp => .{ .kind = .main },
        };
    }
};

const PostTurnEndCheckpoint = struct {
    turn_id: u64,
    outcome: types.TurnPresentationOutcome,
    provider_disposition: ?types.ProviderCompletionDisposition,
    monitor_events_only: bool = false,
};

const AttentionRequiredCheckpoint = struct {
    turn_id: u64,
    kind: AttentionKind,
};

pub const PreparedToolBlockKind = enum {
    malformed_arguments,
    lifecycle_block,
    route_unavailable,
    required_vision,
};

pub const PreparedToolCall = union(enum) {
    provider_executed: ToolCall,
    ready: ToolCall,
    blocked: struct {
        call: ToolCall,
        model_output: ?[]u8,
        kind: PreparedToolBlockKind,
    },

    pub fn call(self: PreparedToolCall) ToolCall {
        return switch (self) {
            .provider_executed => |tool_call| tool_call,
            .ready => |tool_call| tool_call,
            .blocked => |blocked| blocked.call,
        };
    }

    pub fn deinit(self: *PreparedToolCall, alloc: Allocator) void {
        switch (self.*) {
            .provider_executed => |tool_call| types.freeToolCall(alloc, tool_call),
            .ready => |tool_call| types.freeToolCall(alloc, tool_call),
            .blocked => |blocked| {
                types.freeToolCall(alloc, blocked.call);
                if (blocked.model_output) |output| alloc.free(output);
            },
        }
        self.* = undefined;
    }
};

test "agent trace names a subagent's parent and leaves the main agent without one" {
    const main_context = LifecycleContext{
        .scope = .{ .kind = .interactive, .workspace_root = "/tmp/fx-test", .session_id = "main_1" },
        .outcome_allocator = std.testing.allocator,
    };
    const main_trace = main_context.agentTrace();
    try std.testing.expectEqual(agent_stream_provider.AgentTrace.Kind.main, main_trace.kind);
    try std.testing.expect(main_trace.parent_session_id == null);

    const child_context = LifecycleContext{
        .scope = .{ .kind = .subagent, .workspace_root = "/tmp/fx-test", .session_id = "child_1", .subagent_id = 1 },
        .outcome_allocator = std.testing.allocator,
        .parent_session_id = "main_1",
    };
    const child_trace = child_context.agentTrace();
    try std.testing.expectEqual(agent_stream_provider.AgentTrace.Kind.subagent, child_trace.kind);
    try std.testing.expectEqualStrings("main_1", child_trace.parent_session_id.?);
}

test "PreparedToolCall exposes only consuming blocked output access" {
    try std.testing.expect(!@hasDecl(PreparedToolCall, "blockedOutput"));
}

test "non-object function arguments are blocked before hooks with safe replay input" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "[]", "[1]", "42", "null", "true", "\"text\"" }) |arguments| {
        const call = ToolCall{ .id = "rejected", .name = "read_file", .arguments_json = arguments };
        var prepared = try prepareToolCallForLifecycle(alloc, call);
        defer prepared.deinit(alloc);
        try std.testing.expect(prepared == .blocked);
        try std.testing.expectEqualStrings("{}", prepared.call().arguments_json);
        try std.testing.expectEqualStrings("rejected", prepared.call().id);
        try std.testing.expectEqualStrings("read_file", prepared.call().name);
        try std.testing.expect(prepared.call().argument_integrity != .valid);
        try std.testing.expect(std.mem.find(u8, prepared.blocked.model_output.?, "object") != null);
        try std.testing.expectEqualStrings(arguments, call.arguments_json);
    }

    const arguments = " {\"items\":[1,{\"nested\":true}]} ";
    var valid = try prepareToolCallForLifecycle(alloc, .{
        .id = "valid",
        .name = "read_file",
        .arguments_json = arguments,
    });
    defer valid.deinit(alloc);
    try std.testing.expect(valid == .ready);
    try std.testing.expectEqualStrings(arguments, valid.call().arguments_json);
}

test "non-object calls blocked by policy retain the policy result and safe replay input" {
    const alloc = std.testing.allocator;
    const call = ToolCall{ .id = "held", .name = "read_file", .arguments_json = "[]" };
    var prepared = try makePreparedBlocked(alloc, call, .lifecycle_block, "policy held this call");
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("{}", prepared.call().arguments_json);
    try std.testing.expect(prepared.call().argument_integrity != .valid);
    try std.testing.expect(std.mem.find(u8, prepared.blocked.model_output.?, "policy held this call") != null);
    try std.testing.expectEqualStrings("[]", call.arguments_json);
}

test "non-object provider-executed input remains provider owned" {
    const alloc = std.testing.allocator;
    var prepared = try prepareToolCallForLifecycle(alloc, .{
        .id = "native",
        .name = "native_tool",
        .arguments_json = "[]",
        .provenance = .provider_executed,
        .provider_result = "recorded result",
    });
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared == .provider_executed);
    try std.testing.expectEqualStrings("[]", prepared.call().arguments_json);
    try std.testing.expectEqualStrings("recorded result", prepared.call().provider_result.?);
}

fn checkNonObjectPreparationAllocationFailures(alloc: Allocator) !void {
    var prepared = try prepareToolCallForLifecycle(alloc, .{ .id = "call", .name = "read_file", .arguments_json = "[1]" });
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared == .blocked);
    try std.testing.expectEqualStrings("{}", prepared.call().arguments_json);
}

test "non-object preparation cleans every failed allocation" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkNonObjectPreparationAllocationFailures, .{});
}

fn expectMalformedFeedback(model_output: []const u8, failure: []const u8, raw: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, model_output, raw) == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, model_output, .{});
    defer parsed.deinit();
    const details = parsed.value.object.get("error").?.object.get("details").?.object;
    try std.testing.expectEqualStrings(failure, details.get("failure").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(raw.len)), details.get("received_bytes").?.integer);
}

test "malformed function arguments report the diagnosed input they replaced" {
    const alloc = std.testing.allocator;
    const raw = "{\"path\":\"src/main.zig\",\"offset\":";
    var from_raw = try prepareToolCallForLifecycle(alloc, .{
        .id = "raw",
        .name = "read_file",
        .arguments_json = raw,
    });
    defer from_raw.deinit(alloc);
    try std.testing.expect(from_raw == .blocked);
    try std.testing.expectEqualStrings("{}", from_raw.call().arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, from_raw.call().argument_integrity);
    try expectMalformedFeedback(from_raw.blocked.model_output.?, "truncated", raw);

    const provider_raw = "{\"path\":\"a\",}";
    const provider_diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, provider_raw);
    var from_provider = try prepareToolCallForLifecycle(alloc, .{
        .id = "provider",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .argument_diagnostic = provider_diagnostic,
    });
    defer from_provider.deinit(alloc);
    try std.testing.expect(from_provider == .blocked);
    try expectMalformedFeedback(from_provider.blocked.model_output.?, "syntax_error", provider_raw);
}

fn checkMalformedPreparationAllocationFailures(alloc: Allocator) !void {
    var prepared = try prepareToolCallForLifecycle(alloc, .{ .id = "call", .name = "read_file", .arguments_json = "{\"path\":[[[" });
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared == .blocked);
    try std.testing.expect(prepared.call().argument_diagnostic != null);
}

test "malformed preparation cleans every failed allocation" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkMalformedPreparationAllocationFailures, .{});
}

pub noinline fn prepareToolCallForLifecycle(
    result_allocator: Allocator,
    call: ToolCall,
) !PreparedToolCall {
    if (call.provenance == .provider_executed) {
        return .{ .provider_executed = try types.dupeToolCall(result_allocator, call) };
    }
    const integrity = if (call.argument_integrity == .valid)
        try types.ToolArgumentIntegrity.classifyFunctionInput(result_allocator, call.arguments_json)
    else
        call.argument_integrity;
    if (integrity != .valid) {
        var rejected = call;
        rejected.argument_integrity = integrity;
        // Raw arguments reach this point only when the provider did not classify them.
        if (integrity == .malformed_json and call.argument_integrity == .valid) {
            rejected.argument_diagnostic = try types.ToolArgumentDiagnostic.diagnose(result_allocator, call.arguments_json);
        }
        return makePreparedBlocked(
            result_allocator,
            rejected,
            .malformed_arguments,
            null,
        );
    }
    return .{ .ready = try types.dupeToolCall(result_allocator, call) };
}

pub fn dispatchPostTurnEndCheckpoint(
    lifecycle: LifecycleContext,
    checkpoint: PostTurnEndCheckpoint,
) void {
    lifecycle.view.runPostTurnEnd(.{
        .invocation = .{
            .scope = lifecycle.scope,
            .turn_id = checkpoint.turn_id,
        },
        .outcome = checkpoint.outcome,
        .provider_disposition = checkpoint.provider_disposition,
        .monitor_events_only = checkpoint.monitor_events_only,
    });
}

pub fn dispatchAttentionRequiredCheckpoint(
    lifecycle: LifecycleContext,
    checkpoint: AttentionRequiredCheckpoint,
) void {
    lifecycle.view.runAttentionRequired(.{
        .invocation = .{
            .scope = lifecycle.scope,
            .turn_id = checkpoint.turn_id,
        },
        .kind = checkpoint.kind,
    });
}

/// Returns an owned copy for an already-blocked call, never for execution.
pub fn dupeBlockedToolCall(alloc: Allocator, call: ToolCall) !ToolCall {
    var replay = call;
    if (call.provenance != .provider_executed) {
        replay.argument_integrity = if (call.argument_integrity == .valid)
            try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, call.arguments_json)
        else
            call.argument_integrity;
        if (replay.argument_integrity != .valid) replay.arguments_json = "{}";
    }
    return types.dupeToolCall(alloc, replay);
}

test "session hook state replaces pending context and clears it once" {
    var state = SessionHooksState.init(std.testing.allocator);
    defer state.deinit();
    try state.setPending("first");
    try std.testing.expectEqualStrings("first", state.pending_context.?);
    try state.setPending("second");
    try std.testing.expectEqualStrings("second", state.pending_context.?);
    state.clearPending();
    try std.testing.expect(state.pending_context == null);
    try state.setPending("");
    try std.testing.expect(state.pending_context == null);
}

/// Blocks one call with the model-facing output `kind` names.
pub fn makePreparedBlocked(
    alloc: Allocator,
    call: ToolCall,
    kind: PreparedToolBlockKind,
    reason: ?[]const u8,
) !PreparedToolCall {
    const owned_call = try dupeBlockedToolCall(alloc, call);
    errdefer types.freeToolCall(alloc, owned_call);
    const model_output = switch (kind) {
        .malformed_arguments => if (call.argument_integrity == .non_object_json)
            try tool_result_errors.nonObjectToolArgumentsJson(alloc, call.name)
        else
            try tool_result_errors.malformedToolArgumentsJson(alloc, call.name, call.argument_diagnostic),
        .lifecycle_block => try tool_result_errors.preToolUseBlockedJson(
            alloc,
            call.name,
            reason.?,
        ),
        .route_unavailable, .required_vision => unreachable,
    };
    return .{ .blocked = .{
        .call = owned_call,
        .model_output = model_output,
        .kind = kind,
    } };
}
