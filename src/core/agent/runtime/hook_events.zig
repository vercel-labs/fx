//! Connects one agent turn to the host hooks front door. It holds the turn's
//! hook scope, turns hook outcomes into messages and context, and writes the
//! trace steps the hook runner does not write itself.
const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const host_hooks = @import("../../hooks_host/hooks.zig");
const hooks_lib = @import("libfx_hooks");
const mcp_tool_names = @import("../../mcp/tool_names.zig");
const permissions = @import("../../permissions/permissions.zig");
const types = @import("../../shared/types.zig");
const runtime_deps = @import("deps.zig");
const runtime_lifecycle = @import("lifecycle.zig");

const Allocator = std.mem.Allocator;

/// Starts the person's Notification hooks and records that fx is about to
/// show a question. The caller shows the question after this returns.
pub fn notifyAttention(
    hooks: ?*host_hooks.Hooks,
    scope: host_hooks.Scope,
    kind: runtime_lifecycle.AttentionKind,
    detail: ?[]const u8,
) void {
    const active = hooks orelse return;
    const notification_kind: hooks_lib.NotificationKind = switch (kind) {
        .permission => .permission_prompt,
        .question => .question,
        .route_recovery => return,
    };
    const prefix = switch (kind) {
        .permission => "fx needs your permission to continue",
        .question => "fx has a question for you",
        .route_recovery => unreachable,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const text = if (nonEmpty(detail)) |value|
        fmt_rt.allocPrint(arena_state.allocator(), "{s}: {s}", .{ prefix, value }) catch {
            debug_trace.logf("hooks", "dropped notification hook run: out of memory", .{});
            return;
        }
    else
        prefix;
    if (!active.notify(.{ .kind = notification_kind, .message = text }, scope)) return;
    active.step(scope, .{ .question = notification_kind });
}

/// The hook scope for a lifecycle context: the main session's ID, the folder,
/// and the agent that does the step.
const HookTool = struct { name: []const u8, permission_name: ?[]const u8 = null, mcp: bool = false };

const mcp_name_rules: hooks_lib.McpNameRules = .{ .older_name = mcp_tool_names.olderFxAliasOf, .allow_stands = permissions.mcpAllowStands };

fn hookToolOf(call: types.ToolCall) HookTool {
    if (call.toolbox_lookup) |lookup| {
        if (std.mem.eql(u8, lookup.permission, "skill")) return .{ .name = "skill", .permission_name = call.name };
    }
    const mcp_name = if (types.isMcpToolName(call.name)) if (call.mcp_permission) |mcp_permission| mcp_permission.name else null else null;
    return .{ .name = call.name, .permission_name = mcp_name, .mcp = mcp_name != null };
}

pub fn scopeForLifecycle(lifecycle: runtime_lifecycle.LifecycleContext) host_hooks.Scope {
    const session_id = nonEmpty(lifecycle.scope.session_id) orelse nonEmpty(lifecycle.unsaved_hook_session_id) orelse "unsaved";
    const main_agent = lifecycle.scope.kind != .subagent;
    const main_session: []const u8 = if (main_agent)
        session_id
    else blk: {
        if (lifecycle.program_identity) |identity| if (nonEmpty(identity.session_id)) |id| break :blk id;
        break :blk nonEmpty(lifecycle.parent_session_id) orelse session_id;
    };
    const agent: []const u8 = if (main_agent)
        session_id
    else if (lifecycle.program_identity) |identity|
        nonEmpty(identity.agent) orelse session_id
    else
        session_id;
    return .{
        .session_id = main_session,
        .cwd = lifecycle.scope.workspace_root,
        .agent = agent,
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len > 0) text else null;
}

fn firstLine(text: []const u8) []const u8 {
    return if (std.mem.findScalar(u8, text, '\n')) |index| text[0..index] else text;
}

fn messageFirstLine(arena: Allocator, comptime write: anytype, args: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    @call(.auto, write, .{&out.writer} ++ args) catch return error.OutOfMemory;
    return firstLine(try out.toOwnedSlice());
}

pub const TurnEvents = struct {
    deps: *const runtime_deps.AgentRuntimeDeps,
    hooks: ?*host_hooks.Hooks = null,
    session_hooks: ?*runtime_lifecycle.SessionHooksState = null,
    scope: host_hooks.Scope = .{ .session_id = "", .cwd = "", .agent = "" },
    cancel: host_hooks.Cancel = .none,
    main_agent: bool = true,
    request_count: u32 = 0,

    pub fn init(lifecycle: runtime_lifecycle.LifecycleContext, deps: *const runtime_deps.AgentRuntimeDeps, cancel_flag: ?*const std.atomic.Value(bool)) TurnEvents {
        const hooks = lifecycle.hooks orelse return .{ .deps = deps };
        return .{
            .deps = deps,
            .hooks = hooks,
            .session_hooks = lifecycle.session_hooks,
            .scope = scopeForLifecycle(lifecycle),
            .cancel = .{ .flag = cancel_flag },
            .main_agent = lifecycle.scope.kind != .subagent,
        };
    }

    pub fn active(self: *const TurnEvents) bool {
        return self.hooks != null and self.scope.session_id.len > 0;
    }

    pub fn matchesPreToolUse(self: *const TurnEvents, tool_name: []const u8) bool {
        if (!self.active()) return false;
        return self.hooks.?.matchesPreToolUse(tool_name);
    }

    fn pushMessages(self: *const TurnEvents, messages: []const []const u8) void {
        for (messages) |message| self.deps.pushHookNotice(.warning, message) catch |err| {
            debug_trace.logf("hooks", "dropped a hook notice: {t}", .{err});
        };
    }

    fn frameContext(arena: Allocator, event: []const u8, tool: ?[]const u8, text: []const u8) Allocator.Error![]u8 {
        if (tool) |name| return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\" tool=\"{s}\">\n{s}\n</hook-context>", .{ event, name, text });
        return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\">\n{s}\n</hook-context>", .{ event, text });
    }

    pub fn check(self: *TurnEvents, arena: Allocator) error{ OutOfMemory, Cancelled }!bool {
        if (!self.active()) return true;
        const hooks = self.hooks.?;
        const report = try hooks.check(arena, self.scope, self.cancel);
        for (report.messages) |message| self.deps.pushHookNotice(.neutral, message) catch |err| {
            debug_trace.logf("hooks", "dropped a hook notice: {t}", .{err});
        };
        if (report.stop) |stop_text| {
            self.deps.pushHookNotice(.warning, stop_text) catch |err| {
                debug_trace.logf("hooks", "dropped a hook notice: {t}", .{err});
            };
            return false;
        }
        return true;
    }

    /// Runs SessionStart once for a new open session. A resumed session runs
    /// no SessionStart. Its context stays pending until a turn that includes
    /// it is kept in history.
    pub fn sessionStart(self: *TurnEvents, arena: Allocator) error{ OutOfMemory, Cancelled }!?[]const u8 {
        if (!self.active() or !self.main_agent) return null;
        if (self.session_hooks) |state| {
            if (state.resumed) return null;
            if (state.session_started) {
                if (state.pending_context) |text| return try frameContext(arena, "SessionStart", null, text);
                return null;
            }
        }
        const hooks = self.hooks.?;
        const outcome = try hooks.run(arena, .session_start, {}, self.scope, self.cancel);
        if (self.cancel.requested()) return error.Cancelled;
        self.pushMessages(outcome.messages);
        if (self.session_hooks) |state| {
            if (outcome.context) |text| try state.setPending(text);
            state.session_started = true;
        }
        if (outcome.context) |text| if (text.len > 0) return try frameContext(arena, "SessionStart", null, text);
        return null;
    }

    pub const PromptResult = struct {
        denied: bool = false,
        context: ?[]const u8 = null,
    };

    pub fn submitPrompt(self: *TurnEvents, arena: Allocator, prompt: []const u8) error{ OutOfMemory, Cancelled }!PromptResult {
        if (!self.active() or !self.main_agent) return .{};
        const hooks = self.hooks.?;
        const outcome = try hooks.run(arena, .user_prompt_submit, .{ .prompt = prompt }, self.scope, self.cancel);
        if (self.cancel.requested()) return error.Cancelled;
        self.pushMessages(outcome.messages);
        if (outcome.deny != null) return .{ .denied = true };
        return .{ .context = if (outcome.context) |text| try frameContext(arena, "UserPromptSubmit", null, text) else null };
    }

    pub const PreToolResult = struct {
        allow: bool = false,
        blocked: bool = false,
        reason: []const u8 = "",
    };

    pub fn preToolUse(self: *TurnEvents, arena: Allocator, call: types.ToolCall) error{ OutOfMemory, Cancelled }!PreToolResult {
        if (!self.active()) return .{};
        const hooks = self.hooks.?;
        const input = if (call.arguments_json.len > 0) call.arguments_json else "{}";
        const hook_tool = hookToolOf(call);
        const outcome = try hooks.run(arena, .pre_tool_use, .{
            .tool_use_id = call.id,
            .tool_name = hook_tool.name,
            .tool_input = input,
            .tool_permission_name = hook_tool.permission_name,
            .mcp_name_rules = if (hook_tool.mcp) mcp_name_rules else null,
        }, self.scope, self.cancel);
        if (self.cancel.requested()) return error.Cancelled;
        self.pushMessages(outcome.messages);
        if (outcome.deny) |deny| {
            return .{ .blocked = true, .reason = switch (deny) {
                .denied => |d| d.reason,
                .broken => |b| try messageFirstLine(arena, hooks_lib.messages.writeHookBlocked, .{ b.hook, hook_tool.name, b.cause }),
                .changed => |c| try messageFirstLine(arena, hooks_lib.messages.writeChangedTool, .{ c.hook, hook_tool.name, hooks_lib.Place.elsewhere.reviewHint() }),
            } };
        }
        return .{ .allow = outcome.allow };
    }

    pub fn postToolUse(self: *TurnEvents, arena: Allocator, call: types.ToolCall, result: []const u8) error{OutOfMemory}!?[]const u8 {
        if (!self.active()) return null;
        const hooks = self.hooks.?;
        const input = if (call.arguments_json.len > 0) call.arguments_json else "{}";
        const hook_tool = hookToolOf(call);
        const outcome = hooks.run(arena, .post_tool_use, .{
            .tool_use_id = call.id,
            .tool_name = hook_tool.name,
            .tool_input = input,
            .tool_result = result,
            .tool_permission_name = hook_tool.permission_name,
            .mcp_name_rules = if (hook_tool.mcp) mcp_name_rules else null,
        }, self.scope, self.cancel) catch |err| switch (err) {
            error.Cancelled => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (self.cancel.requested()) return null;
        self.pushMessages(outcome.messages);
        if (outcome.context) |text| if (text.len > 0) return try frameContext(arena, "PostToolUse", hook_tool.name, text);
        return null;
    }

    pub fn stopNeeded(self: *const TurnEvents) bool {
        if (!self.active() or !self.main_agent) return false;
        return self.hooks.?.listens(.stop);
    }

    pub fn stop(self: *TurnEvents, arena: Allocator, continuations: u8) error{OutOfMemory}!?[]const u8 {
        if (!self.active() or !self.main_agent) return null;
        const hooks = self.hooks.?;
        const outcome = hooks.run(arena, .stop, .{
            .continuation_active = continuations > 0,
            .continuations = continuations,
        }, self.scope, self.cancel) catch |err| switch (err) {
            error.Cancelled => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (self.cancel.requested()) return null;
        self.pushMessages(outcome.messages);
        if (outcome.continue_reason) |text| if (text.len > 0) return try frameContext(arena, "Stop", null, text);
        return null;
    }

    pub fn permission(self: *TurnEvents, call_id: []const u8, result: host_hooks.PermissionResult, by: host_hooks.PermissionBy) void {
        if (!self.active()) return;
        self.hooks.?.step(self.scope, .{ .permission = .{ .call = call_id, .result = result, .by = by } });
    }

    pub fn toolStart(self: *TurnEvents, call_id: []const u8) void {
        if (!self.active()) return;
        self.hooks.?.step(self.scope, .{ .tool_start = call_id });
    }

    pub fn toolEnd(self: *TurnEvents, call_id: []const u8) void {
        if (!self.active()) return;
        self.hooks.?.step(self.scope, .{ .tool_end = call_id });
    }

    pub fn modelRequest(self: *TurnEvents) void {
        self.request_count += 1;
        if (!self.active()) return;
        self.hooks.?.step(self.scope, .{ .model_request = self.request_count });
    }

    /// The turn that carried the pending SessionStart context ended with that
    /// context in its saved or kept history.
    pub fn sessionContextKept(self: *TurnEvents) void {
        if (self.session_hooks) |state| state.clearPending();
    }

    pub fn turnEnd(self: *TurnEvents) void {
        if (!self.active()) return;
        self.hooks.?.step(self.scope, .turn_end);
    }
};

test "hookToolOf names a skill open skill, leaves toolbox searches and server opens toolbox, and keeps MCP names" {
    const skill: types.ToolCall = .{ .id = "1", .name = "toolbox", .arguments_json = "{}", .toolbox_lookup = .{ .permission = "skill", .target = "demo" } };
    const skill_tool = hookToolOf(skill);
    try std.testing.expectEqualStrings("skill", skill_tool.name);
    try std.testing.expectEqualStrings("toolbox", skill_tool.permission_name.?);

    const search: types.ToolCall = .{ .id = "2", .name = "toolbox", .arguments_json = "{}", .toolbox_lookup = .{ .permission = "capability_search", .target = "*" } };
    const search_tool = hookToolOf(search);
    try std.testing.expectEqualStrings("toolbox", search_tool.name);
    try std.testing.expect(search_tool.permission_name == null);

    const server: types.ToolCall = .{ .id = "3", .name = "toolbox", .arguments_json = "{}", .toolbox_lookup = .{ .permission = "mcp_select_tool", .target = "fixture" } };
    const server_tool = hookToolOf(server);
    try std.testing.expectEqualStrings("toolbox", server_tool.name);
    try std.testing.expect(server_tool.permission_name == null);

    const mcp: types.ToolCall = .{ .id = "4", .name = "mcp_fixture_echo", .arguments_json = "{}", .mcp_permission = .{ .name = "mcp_fixture_echo" } };
    const mcp_tool = hookToolOf(mcp);
    try std.testing.expectEqualStrings("mcp_fixture_echo", mcp_tool.name);
    try std.testing.expectEqualStrings("mcp_fixture_echo", mcp_tool.permission_name.?);
}
