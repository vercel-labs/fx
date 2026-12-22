//! The agent loop's door to the user's hooks: builds hook events from the
//! turn's data and hands back what the hooks answered.

const std = @import("std");
const experiment_build = @import("../../config/experiment_build.zig");
const loop_job = @import("../../shared/loop_job.zig");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const hooks_engine = @import("../../../hooks/hooks.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_depth = @import("../../shared/json_depth.zig");
const runtime_lifecycle = @import("lifecycle.zig");
const deps_mod = @import("deps.zig");
const types = @import("../../shared/types.zig");
const permissions = @import("../../permissions/permissions.zig");
const mcp_tool_names = @import("../../mcp/tool_names.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const host_target = @import("../../hosts/target.zig");
const io_mod = @import("../../shared/io.zig");
const testing_listener = @import("../../shared/testing_listener.zig");
const testing_pid = @import("../../shared/testing_pid.zig");
const profile_paths = @import("../../shared/profile_paths.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const runtime_tool_batch = @import("tool_batch.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const context_contract = @import("../../workspace/context_contract.zig");

const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;
const file_hooks_included = experiment_build.native and !host_target.is_wasm;
const hooks_host = if (file_hooks_included) @import("../../hooks_host/hooks_host.zig") else struct {};
const testing_hook_signal = if (@import("builtin").is_test)
    @import("../../shared/testing_hook_signal.zig")
else
    struct {};

/// What the user's PreCompact hooks decided about one compaction.
const PreCompactApplied = struct {
    /// Set when a hook blocked the compaction; the caller skips it and shows this notice.
    blocked_notice: ?[]const u8 = null,
    /// Set with `blocked_notice` when the hook that stopped it changed since it was trusted. That hook did
    /// not run, so the caller says fx stopped the compaction rather than that a hook blocked it.
    stopped_by_changed_hook: bool = false,
    /// Extra instructions for the summary, as the hook wrote them.
    instructions: ?[]const u8 = null,
};

/// What the user's UserPromptSubmit hooks decided about one prompt.
const PromptSubmitApplied = struct {
    /// Set when a hook blocked or stopped the prompt. Its text is the notice the person sees.
    blocked_notice: ?[]const u8 = null,
    /// A hook's replacement prompt, which the model sees in place of the person's text.
    prompt: ?[]const u8 = null,
    /// Framed context for this turn, sent as one fx message after the prompt.
    context: ?[]const u8 = null,
    /// Set when the turn was cancelled while `UserPromptSubmit` ran (or before it began).
    cancelled: bool = false,
};

/// What the post-tool hooks changed about one tool result.
const PostToolApplied = struct {
    /// The output the model sees: the tool's own, or a hook's replacement.
    output: []const u8,
    replaced: bool = false,
};

pub const TurnHooks = struct {
    deps: *const AgentRuntimeDeps,
    runtime: ?*runtime_lifecycle.UserHooksRuntime,
    trust_required: bool,
    surface: hooks_engine.Surface,
    session_id: ?[]const u8,
    /// A subagent's chat and names, for its hooks (`LifecycleContext.program_identity`).
    chat_session_id: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    subagent_id: ?u64,
    workspace_root: []const u8,
    turn_id: ?u64,
    cancel: ?*const std.atomic.Value(bool),
    /// PreToolUse context waiting for the step's results; arena memory, never freed one by one.
    pending_notes: std.ArrayList([]const u8) = .empty,
    /// The mode the turn was started in: what its hooks report when neither
    /// the subagent's live mode nor the root's can be read (`reportedMode`).
    captured_mode: types.PermissionMode,
    /// How many PermissionDenied retries hooks gave in this turn; at most `hooks_engine.limits.max_denied_retries`.
    denied_retries: u8 = 0,
    /// The person's tool result limit. A hook's replacement output is cut to it, as a tool's own output is.
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,

    pub fn init(
        lifecycle: runtime_lifecycle.LifecycleContext,
        deps: *const AgentRuntimeDeps,
        turn_id: ?u64,
        cancel: ?*const std.atomic.Value(bool),
        captured_mode: types.PermissionMode,
    ) TurnHooks {
        return .{
            .captured_mode = captured_mode,
            .deps = deps,
            .runtime = lifecycle.user_hooks,
            .trust_required = lifecycle.trust_required,
            .surface = surfaceOf(lifecycle),
            .session_id = lifecycle.scope.session_id,
            .chat_session_id = chatOf(lifecycle),
            .agent = if (lifecycle.program_identity) |identity| identity.agent else null,
            .subagent_id = lifecycle.scope.subagent_id,
            .workspace_root = lifecycle.scope.workspace_root,
            .turn_id = turn_id,
            .cancel = cancel,
        };
    }

    /// Whether any user hook can run in this turn.
    pub fn active(self: *const TurnHooks) bool {
        if (comptime !file_hooks_included) return false;
        return self.runtime != null;
    }

    fn isCancelled(self: *const TurnHooks) bool {
        return cancelRequested(self.cancel);
    }

    /// The permission mode a hook reports now: the mode the agent's actions
    /// run under at this moment, a subagent's own live mode before the
    /// root's, as `permissionModeForAction` chooses it for a tool call. Only
    /// an event that a hook listens for asks it, so a turn without hooks
    /// never looks it up.
    fn reportedMode(self: *const TurnHooks, arena: std.mem.Allocator) types.PermissionMode {
        const child_live = if (self.deps.live_tool_authority) |provider| provider.livePermissionMode(arena) else null;
        const root_live = if (self.deps.snapshot_root_permission_mode) |snapshot| snapshot(self.deps.ctx) else null;
        return deps_mod.permissionModeForAction(self.captured_mode, root_live, child_live);
    }

    fn scope(self: *const TurnHooks, mode: types.PermissionMode) hooks_engine.Scope {
        return .{
            .surface = self.surface,
            .session_id = self.session_id,
            .chat_session_id = self.chat_session_id,
            .agent = self.agent,
            .turn_id = self.turn_id,
            .subagent_id = self.subagent_id,
            .cwd = self.workspace_root,
            .project_dir = self.workspace_root,
            .permission_mode = mode.label(),
            .transcript_path = null,
        };
    }

    /// Whether a hook listens for this event (cheap; no process starts).
    fn wants(self: *const TurnHooks, name: hooks_engine.EventName, match_value: ?[]const u8) bool {
        if (comptime !file_hooks_included) return false;
        if (!self.active()) return false;
        const runtime = self.runtime.?;
        return runtime.wants(name, match_value, self.trust_required);
    }

    /// `wants` for a tool event: a hook listens for the tool's own name or,
    /// for an MCP tool, for its permission name or a name an older fx gave it.
    /// It asks about the event a dispatch would run (`matchingEvent`), so it
    /// never skips a hook that the dispatch would run.
    fn wantsTool(self: *const TurnHooks, name: hooks_engine.EventName, tool: HookTool, mcp: ?types.McpPermission) bool {
        if (comptime !file_hooks_included) return false;
        if (!self.active()) return false;
        return self.runtime.?.wantsEvent(self.matchingEvent(name, tool.name, mcp, tool.also), self.trust_required);
    }

    /// The event hooks match for `name` and `match_value`, with no fields
    /// yet. For an MCP tool, `mcp` holds its names: a matcher on its
    /// permission name fires too, and so does one that spells whole a name an
    /// older fx cut short or numbered (`mcp_tool_names.olderFxAliasOf`). A
    /// hook matched only by an older name runs every action but an allow: it
    /// can deny or ask, change the input or the output, add context, or stop
    /// the turn, and its allow counts as no decision. It runs whatever tools
    /// the MCP servers list now, so a server that lists a tool with that name
    /// never stops a hook the person trusted from running for this tool. Any
    /// other allow stands only as `permissions.mcpAllowStands` says. `also` is
    /// a second name for any other tool (`HookTool.also`). The scope holds the
    /// turn's captured mode; a dispatch puts in the live one, which no matcher
    /// reads.
    fn matchingEvent(self: *const TurnHooks, name: hooks_engine.EventName, match_value: ?[]const u8, mcp: ?types.McpPermission, also: ?[]const u8) hooks_engine.Event {
        const alt: ?[]const u8 = if (mcp) |permission|
            if (match_value != null and std.mem.eql(u8, permission.name, match_value.?)) null else permission.name
        else
            also;
        return .{
            .name = name,
            .scope = self.scope(self.captured_mode),
            .match_value = match_value,
            .alt_match_value = alt,
            .older_name = if (mcp != null) mcp_tool_names.olderFxAliasOf else null,
            // The alias names one tool; the permission name can be several tools', so it only denies or asks.
            .allow_stands = if (mcp != null) permissions.mcpAllowStands else null,
        };
    }

    /// Runs the hooks for one event. Null when none listens. The outcome is
    /// allocated with `arena`; its notices are already shown.
    fn dispatch(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match_value: ?[]const u8,
        fields: []const hooks_engine.Field,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        return self.dispatchWithInputDepth(arena, name, .{ .name = match_value }, fields, json_depth.max_depth, null);
    }

    /// `dispatch` for an event whose hooks may answer `updatedInput`, nested at most `updated_input_max_depth` levels.
    /// For an MCP tool, `mcp` holds its names, which hooks match as `matchingEvent` says.
    fn dispatchWithInputDepth(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match: Match,
        fields: []const hooks_engine.Field,
        updated_input_max_depth: usize,
        mcp: ?types.McpPermission,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        if (comptime !file_hooks_included) return null;
        if (!self.active()) return null;
        if (self.isCancelled()) return null;
        const runtime = self.runtime.?;
        var event = self.matchingEvent(name, match.name, mcp, match.also);
        if (!runtime.wantsEvent(event, self.trust_required)) return null;
        event.scope = self.scope(self.reportedMode(arena));
        event.fields = fields;
        event.updated_input_max_depth = updated_input_max_depth;
        const maybe = try runtime.dispatch(arena, event, self.trust_required, self.cancel);
        if (maybe) |held| {
            var outcome = held;
            if (!outcome.cancelled and !self.isCancelled()) {
                // PreCompact returns a `Compaction stopped:` notice naming the changed decider,
                // which every caller displays; skip that hook's matching `.changed` notice here.
                const skip_changed = if (name == .pre_compact and outcome.decision == .deny and decidedByChangedHook(&outcome))
                    outcome.decided_by
                else
                    null;
                self.applyNoticesSkipping(arena, &outcome, skip_changed);
            }
            return outcome;
        }
        return null;
    }

    /// Shows each notice of `outcome` as a system notice.
    fn applyNotices(self: *const TurnHooks, arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) void {
        self.applyNoticesSkipping(arena, outcome, null);
    }

    fn applyNoticesSkipping(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        outcome: *const hooks_engine.Outcome,
        skip_changed_hook_id: ?[]const u8,
    ) void {
        if (comptime !file_hooks_included) return;
        for (outcome.notices) |notice| {
            if (skip_changed_hook_id) |id| {
                if (notice.kind == .changed and std.mem.eql(u8, notice.hook_id, id)) continue;
            }
            const text = noticeText(arena, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                continue;
            };
            self.deps.pushHookNotice(hookNoticeTone(notice.kind), text) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
        }
    }

    /// The callback that asks the user's PermissionRequest hooks before a person is asked, or null when no hook can run.
    pub fn permissionRequestHook(self: *TurnHooks) ?permission_auto_classifier.PermissionRequestHook {
        if (comptime !file_hooks_included) return null;
        if (!self.active()) return null;
        return .{ .context = self, .checks_tool = checksTool, .run = runPermissionRequest };
    }

    fn checksTool(context: *anyopaque, name: []const u8) bool {
        const self: *TurnHooks = @ptrCast(@alignCast(context));
        return self.wants(.pre_tool_use, name) or self.wants(.permission_request, name);
    }

    /// Runs the PermissionRequest hooks for one prompt. An allow or deny answer
    /// stands in for the person; no answer, or a failed hook, leaves the prompt to them.
    fn runPermissionRequest(
        context: *anyopaque,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        label: []const u8,
    ) ?permission_auto_classifier.PermissionRequestVerdict {
        const self: *TurnHooks = @ptrCast(@alignCast(context));
        if (self.isCancelled()) return .cancelled;
        const mcp = mcpNamesOf(call, call.mcp_permission);
        const tool = hookToolOf(call);
        var buffer = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = tool.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "permission_label", .value = .{ .string = label } },
            undefined,
        };
        const fields = withPermissionName(&buffer, 4, mcp);
        const outcome = (self.dispatchWithInputDepth(arena, .permission_request, tool.match(), fields, json_depth.max_depth, mcp) catch |err| {
            if (self.isCancelled()) return .cancelled;
            debug_trace.logf("hooks", "dropped PermissionRequest hooks: {s}; fx asks the person", .{@errorName(err)});
            return null;
        }) orelse return if (self.isCancelled()) .cancelled else null;
        // A cancel wins over every answer: fx never prompts and never allows after a cancel.
        if (outcome.cancelled or self.isCancelled()) return .cancelled;
        return switch (outcome.decision) {
            .allow => .allow,
            .deny => permissionRequestDenial(&outcome),
            .proceed, .ask => null,
        };
    }

    /// Runs the user's PermissionDenied hooks after the automatic reviewer denied `call`.
    /// True when a hook allows one retry and the turn still has retries left.
    /// `permission` holds an MCP tool's names, which the hooks match beside
    /// its alias; null for any other call.
    pub fn permissionDenied(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        permission: ?types.McpPermission,
        reason: []const u8,
    ) bool {
        if (comptime !file_hooks_included) return false;
        if (!self.active()) return false;
        if (self.isCancelled()) return false;
        // Checked before any hook starts, so a capped turn never runs the hooks again.
        if (self.denied_retries >= hooks_engine.limits.max_denied_retries) return false;
        const mcp = mcpNamesOf(call, permission);
        const tool = hookToolOf(call);
        if (!self.wantsTool(.permission_denied, tool, mcp)) return false;

        var buffer = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = tool.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "reason", .value = .{ .string = reason } },
            undefined,
        };
        const fields = withPermissionName(&buffer, 4, mcp);
        const outcome = (self.dispatchWithInputDepth(arena, .permission_denied, tool.match(), fields, json_depth.max_depth, mcp) catch |err| {
            debug_trace.logf("hooks", "dropped PermissionDenied hooks: {s}", .{@errorName(err)});
            return false;
        }) orelse return false;
        if (outcome.cancelled or self.isCancelled()) return false;
        if (!outcome.retry) return false;
        self.denied_retries += 1;
        return true;
    }

    /// Runs PostToolUse (`succeeded`) or PostToolUseFailure hooks for one tool result.
    /// Added context and a stop request go into `batch`; a replacement output replaces the model's copy.
    pub fn postToolResult(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        call: types.ToolCall,
        output: []const u8,
        succeeded: bool,
    ) PostToolApplied {
        if (comptime !file_hooks_included) return .{ .output = output };
        if (!self.active()) return .{ .output = output };
        if (self.isCancelled()) return .{ .output = output };
        const event_name: hooks_engine.EventName = if (succeeded) .post_tool_use else .post_tool_use_failure;
        const tool = hookToolOf(call);
        if (!self.wantsTool(event_name, tool, mcpNamesOf(call, call.mcp_permission))) return .{ .output = output };
        const outcome = self.postToolDispatch(arena, succeeded, call, output) orelse return .{ .output = output };
        if (outcome.cancelled or self.isCancelled()) return .{ .output = output };

        var applied = PostToolApplied{ .output = output };
        if (succeeded) {
            if (outcome.updated_output) |updated| {
                applied = self.capReplacement(arena, tool.name, updated, output);
            }
        }
        const framed_event: []const u8 = if (succeeded) "PostToolUse" else "PostToolUseFailure";
        if (outcome.additional_context) |text| appendPostToolNote(arena, batch, framed_event, tool.name, text);
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second post-tool stop request for {s}; the first one stands", .{call.name});
            }
        }
        return applied;
    }

    /// Cuts a hook's replacement output to the tool result limit, with the marker a tool's own
    /// output gets, and shows the person a notice when it was cut. A failed cut keeps the tool's output.
    fn capReplacement(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        tool_name: []const u8,
        updated: []const u8,
        original: []const u8,
    ) PostToolApplied {
        const prepared = tool_result_limits.prepareModelOutputWithTruncation(arena, tool_name, updated, self.max_tool_result_bytes) catch |err| {
            debug_trace.logf("hooks", "dropped a post-tool replacement for {s}: {s}; the tool's own output is kept", .{ tool_name, @errorName(err) });
            return .{ .output = original };
        };
        if (prepared.truncated) {
            if (arena.print("Hook output for {f} was cut to {d} bytes, the tool result limit", .{ text_utils.terminalSafe(tool_name), self.max_tool_result_bytes })) |text| {
                self.deps.pushHookNotice(.neutral, text) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            } else |err| {
                debug_trace.logf("hooks", "dropped the cut notice for {s}: {s}", .{ tool_name, @errorName(err) });
            }
        }
        return .{ .output = prepared.model_output, .replaced = true };
    }

    /// Dispatches one post-tool event. A failed dispatch is traced and gives no answer.
    fn postToolDispatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        succeeded: bool,
        call: types.ToolCall,
        output: []const u8,
    ) ?hooks_engine.Outcome {
        const input_json = if (call.arguments_json.len > 0) call.arguments_json else "{}";
        const mcp = mcpNamesOf(call, call.mcp_permission);
        const tool = hookToolOf(call);
        if (succeeded) {
            const response_value = toolResponseValue(arena, output) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
            var buffer = [_]hooks_engine.Field{
                .{ .key = "tool_name", .value = .{ .string = tool.name } },
                .{ .key = "tool_input", .value = .{ .json = input_json } },
                .{ .key = "tool_use_id", .value = .{ .string = call.id } },
                .{ .key = "tool_response", .value = response_value },
                undefined,
            };
            return self.dispatchWithInputDepth(arena, .post_tool_use, tool.match(), withPermissionName(&buffer, 4, mcp), json_depth.max_depth, mcp) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
        }
        var buffer = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = tool.name } },
            .{ .key = "tool_input", .value = .{ .json = input_json } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "error", .value = .{ .string = output } },
            .{ .key = "is_interrupt", .value = .{ .boolean = false } },
            undefined,
        };
        return self.dispatchWithInputDepth(arena, .post_tool_use_failure, tool.match(), withPermissionName(&buffer, 5, mcp), json_depth.max_depth, mcp) catch |err| {
            debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
            return null;
        };
    }

    /// Runs the user's PostToolBatch hooks once, after every call of a step has its result.
    /// Added context and a stop request go into `batch`.
    pub fn postToolBatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        calls: []const types.ToolCall,
    ) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (self.isCancelled()) return;
        if (calls.len == 0) return;
        if (!self.wants(.post_tool_batch, null)) return;

        const tool_calls = toolCallsJson(arena, calls) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        };
        var buffer = [_]hooks_engine.Field{
            .{ .key = "tool_calls", .value = .{ .json = tool_calls } },
            undefined,
        };
        const fields: []const hooks_engine.Field = if (batch.stop_reason) |reason| blk: {
            buffer[1] = .{ .key = "stop_reason", .value = .{ .string = reason } };
            break :blk buffer[0..2];
        } else buffer[0..1];
        const outcome = (self.dispatch(arena, .post_tool_batch, null, fields) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        }) orelse return;
        if (outcome.cancelled or self.isCancelled()) return;

        if (outcome.additional_context) |text| {
            const framed = frameContext(arena, "PostToolBatch", null, text) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
                return;
            };
            runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
            };
        }
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second PostToolBatch stop request; the first one stands", .{});
            }
        }
    }

    /// Runs the user's Stop hooks (SubagentStop in a subagent turn) on a finished reply.
    /// Returns the model message that makes the agent continue, or null to let the turn end.
    pub fn stop(self: *TurnHooks, arena: std.mem.Allocator, last_reply: []const u8, continuations: u8) ?[]const u8 {
        if (comptime !file_hooks_included) return null;
        if (!self.active()) return null;
        if (self.isCancelled()) return null;
        // Checked before any hook starts, so a capped turn never runs the hooks again.
        if (continuations >= self.stopCap()) return null;
        const event_name = self.stopEvent();
        if (!self.wants(event_name, null)) return null;

        const fields = [_]hooks_engine.Field{
            .{ .key = "stop_hook_active", .value = .{ .boolean = continuations > 0 } },
            .{ .key = "last_assistant_message", .value = .{ .string = last_reply } },
        };
        const outcome = (self.dispatch(arena, event_name, null, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped Stop hooks: {s}; the turn ends", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (outcome.cancelled or self.isCancelled()) return null;
        const reason = outcome.continue_reason orelse return null;
        return frameContext(arena, event_name.fileName(), null, reason) catch |err| {
            debug_trace.logf("hooks", "dropped Stop continuation: {s}; the turn ends", .{@errorName(err)});
            return null;
        };
    }

    /// Whether the user's Stop hooks still have to check this reply: they listen, the
    /// reply is not checked yet, and the cap has room. `stop` makes the same checks.
    pub fn stopPending(self: *const TurnHooks, continuations: u8, done: bool) bool {
        if (comptime !file_hooks_included) return false;
        if (!self.active() or done) return false;
        if (continuations >= self.stopCap()) return false;
        return self.wants(self.stopEvent(), null);
    }

    /// Runs the user's SessionStart hooks (SubagentStart in a subagent turn) the first time this
    /// session has a turn in this process, and keeps their context for the session. A turn with no session
    /// (`--no-save`) runs none of them, but still tells the person about hooks that wait for trust.
    pub fn sessionStart(self: *TurnHooks, arena: std.mem.Allocator, resumed: bool) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (self.isCancelled()) return;
        const session_id = self.session_id orelse {
            // The empty id is this turn's key for the trust notices (see `Runtime.heldNoticeDue`).
            self.noticeTrustVersion(arena, null);
            self.noticeHeldHooks(arena, "");
            return;
        };
        const runtime = self.runtime.?;
        const first = runtime.beginSession(.{
            .session_id = session_id,
            .surface = self.surface,
            .cwd = self.workspace_root,
            // Only a SessionEnd at `deinit` reads it, and a surface that ends its session passes the mode it
            // ends in, so the start needs no live lookup.
            .permission_mode = self.captured_mode.label(),
            .trust_required = self.trust_required,
        }) catch |err| {
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        self.noticeTrustVersion(arena, session_id);
        self.noticeHeldHooks(arena, session_id);
        if (!first) return;

        if (self.surface == .subagent) {
            // The subagent's number reaches a SubagentStart hook as the scope's `agent_id`, which
            // protocol.zig writes, so the event adds no field of its own.
            const outcome = self.dispatch(arena, .subagent_start, null, &.{}) catch |err| {
                if (self.isCancelled()) runtime.unmarkSession(session_id);
                debug_trace.logf("hooks", "dropped SubagentStart hooks: {s}", .{@errorName(err)});
                return;
            };
            if (self.isCancelled() or (outcome != null and outcome.?.cancelled)) {
                runtime.unmarkSession(session_id);
                return;
            }
            self.keepStartContext(arena, session_id, "SubagentStart", outcome);
            return;
        }

        // The session's source is both the matcher value and a field, so a matcher can name it.
        const source: []const u8 = if (resumed) "resume" else "startup";
        const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = source } }};
        const outcome = self.dispatch(arena, .session_start, source, &fields) catch |err| {
            if (self.isCancelled()) runtime.unmarkSession(session_id);
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        if (self.isCancelled() or (outcome != null and outcome.?.cancelled)) {
            runtime.unmarkSession(session_id);
            return;
        }
        self.keepStartContext(arena, session_id, "SessionStart", outcome);
    }

    /// Emits a one-time-per-session warning when `hooks-trust.json` uses the legacy `v1`
    /// format or a schema version newer than this build understands.
    fn noticeTrustVersion(self: *const TurnHooks, arena: std.mem.Allocator, session_id: ?[]const u8) void {
        if (comptime !file_hooks_included) return;
        const hint = trustHint(self.surface) orelse return;
        const runtime = self.runtime orelse return;
        if (runtime.shouldWarnV1Migration(session_id)) {
            const text = v1MigrationNotice(arena, hint, self.workspace_root) catch |err| {
                debug_trace.logf("hooks", "dropped the v1 trust migration notice: {s}", .{@errorName(err)});
                return;
            };
            self.deps.pushHookNotice(.warning, text) catch |err| {
                debug_trace.logf("hooks", "dropped the v1 trust migration notice: {s}", .{@errorName(err)});
            };
        }
        if (runtime.shouldWarnNewerVersion(session_id)) {
            self.deps.pushHookNotice(
                .warning,
                "Your hooks trust file was written by a newer version of fx and is opened read-only; no hooks will run until you upgrade fx.",
            ) catch |err| {
                debug_trace.logf("hooks", "dropped the newer trust version notice: {s}", .{@errorName(err)});
            };
        }
    }

    /// Tells the person, at the start of a turn, which hook files do not run here: those that wait for the folder's
    /// trust (or the person's approval of their own file), and those that changed since the person trusted them.
    /// A session is told again only when that changes. The interactive shell, fx ask, and an ACP session are told,
    /// each with the way to trust the folder there; a subagent's turns are not, since the person does not read them.
    fn noticeHeldHooks(self: *const TurnHooks, arena: std.mem.Allocator, session_id: []const u8) void {
        if (comptime !file_hooks_included) return;
        if (!self.trust_required) return;
        const hint = trustHint(self.surface) orelse return;
        const runtime = self.runtime orelse return;
        // A newer trust file is opened read-only; `noticeTrustVersion` tells the person to upgrade instead of trusting.
        if (runtime.traceSnapshot().newer_version) return;
        const notices = heldNotices(arena, runtime.heldHooks(arena) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        }, hint, self.workspace_root) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        };
        if (!runtime.heldNoticeDue(session_id, notices.key())) return;
        if (notices.waiting) |text| self.deps.pushHookNotice(.neutral, text) catch |err| {
            debug_trace.logf("hooks", "dropped the waiting-hooks notice: {s}", .{@errorName(err)});
        };
        if (notices.changed) |text| self.deps.pushHookNotice(.warning, text) catch |err| {
            debug_trace.logf("hooks", "dropped the changed-hooks notice: {s}", .{@errorName(err)});
        };
    }

    /// The session's start context, framed for the model, or null when no start hook added any.
    pub fn sessionContext(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime !file_hooks_included) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.sessionContext(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped session context: {s}", .{@errorName(err)});
            return null;
        };
    }

    /// Keeps the context a start hook added, framed as the event's context, for the rest of the session.
    fn keepStartContext(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        session_id: []const u8,
        event: []const u8,
        outcome: ?hooks_engine.Outcome,
    ) void {
        const raw = (outcome orelse return).additional_context orelse return;
        // Escape before truncating to `text_chars` minus the exact tag overhead so
        // `setSessionContext` never chops the closing tag.
        const framed = frameContextForLimit(arena, event, null, raw, hooks_engine.limits.text_chars) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
            return;
        };
        if (framed.was_cut) debug_trace.logf("hooks", "{s} context cut to fit the session limit of {d} characters", .{ event, hooks_engine.limits.text_chars });
        self.runtime.?.setSessionContext(session_id, framed.text) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
        };
    }

    /// The event a finished reply is checked with: SubagentStop in a subagent turn, else Stop.
    fn stopEvent(self: *const TurnHooks) hooks_engine.EventName {
        return if (self.surface == .subagent) .subagent_stop else .stop;
    }

    /// How many continuations this turn's checks may take: Stop and SubagentStop each have
    /// their own cap in the hooks limits. The caps stop a hook that always asks for more
    /// from holding the turn open.
    fn stopCap(self: *const TurnHooks) u8 {
        return switch (self.stopEvent()) {
            .subagent_stop => hooks_engine.limits.subagent_stop_continuations,
            else => hooks_engine.limits.stop_continuations_per_turn,
        };
    }

    /// Runs the user's UserPromptSubmit hooks on one prompt a person sent. A block or stop
    /// gives the notice the person sees; a rewrite gives the prompt the model sees instead;
    /// added context becomes the turn's fx message after the prompt (`turnStartContext`).
    pub fn userPromptSubmit(self: *TurnHooks, arena: std.mem.Allocator, prompt: []const u8) PromptSubmitApplied {
        if (comptime !file_hooks_included) return .{};
        if (!self.active()) return .{};
        if (self.isCancelled()) return .{ .cancelled = true };
        if (!self.wants(.user_prompt_submit, null)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "prompt", .value = .{ .string = prompt } },
        };
        const outcome = (self.dispatch(arena, .user_prompt_submit, null, &fields) catch |err| {
            if (self.isCancelled()) return .{ .cancelled = true };
            debug_trace.logf("hooks", "dropped UserPromptSubmit hooks: {s}; the prompt goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return if (self.isCancelled()) .{ .cancelled = true } else .{};
        if (outcome.cancelled or self.isCancelled()) return .{ .cancelled = true };

        // A block never turns into a proceed: if the notice cannot be built, a fixed notice is used.
        if (outcome.decision == .deny or outcome.stop_reason != null) {
            return .{ .blocked_notice = promptBlockNotice(arena, &outcome) };
        }

        var applied: PromptSubmitApplied = .{};
        if (outcome.updated_input) |updated| {
            if (std.mem.trim(u8, updated, " \t\r\n").len == 0) {
                self.deps.pushHookNotice(.warning, "ignored empty updatedPrompt") catch |err| {
                    debug_trace.logf("hooks", "dropped empty updatedPrompt notice: {s}", .{@errorName(err)});
                };
            } else {
                const cut = hooks_engine.limits.cutChars(updated, hooks_engine.limits.max_merged_context_chars);
                if (cut.was_cut) {
                    const notice = arena.print(
                        "Hook updatedPrompt was cut to {d} characters, the prompt limit.",
                        .{hooks_engine.limits.max_merged_context_chars},
                    ) catch |err| blk: {
                        debug_trace.logf("hooks", "updatedPrompt cut notice shortened: {s}", .{@errorName(err)});
                        break :blk "Hook updatedPrompt was cut to the prompt limit.";
                    };
                    self.deps.pushHookNotice(.warning, notice) catch |err| {
                        debug_trace.logf("hooks", "dropped updatedPrompt cut notice: {s}", .{@errorName(err)});
                    };
                }
                applied.prompt = cut.text;
            }
        }
        if (outcome.additional_context) |text| {
            applied.context = frameContext(arena, "UserPromptSubmit", null, text) catch |err| blk: {
                debug_trace.logf("hooks", "dropped UserPromptSubmit context: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        return applied;
    }

    /// Runs the user's PreCompact hooks before one compaction. A deny skips it. The hook's
    /// context is not framed: it goes to the summary model as instructions only.
    pub fn preCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8) PreCompactApplied {
        if (comptime !file_hooks_included) return .{};
        if (!self.active()) return .{};
        if (self.isCancelled()) return .{};
        if (!self.wants(.pre_compact, trigger)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "custom_instructions", .value = .null_value },
        };
        const outcome = (self.dispatch(arena, .pre_compact, trigger, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped PreCompact hooks: {s}; the compaction goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return .{};
        if (outcome.cancelled or self.isCancelled()) return .{};

        if (outcome.decision == .deny) return preCompactDenied(arena, &outcome);
        return .{ .instructions = outcome.additional_context };
    }

    /// Runs the user's PostCompact hooks after a compaction committed. The event only observes.
    pub fn postCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8, removed_turns: usize, summary_bytes: usize) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (!self.wants(.post_compact, trigger)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "removed_turns", .value = tokenValue(@as(u64, removed_turns)) },
            .{ .key = "summary_bytes", .value = tokenValue(@as(u64, summary_bytes)) },
        };
        _ = self.dispatch(arena, .post_compact, trigger, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped PostCompact hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// The notes queued for this turn's session, each already framed, joined; or null. Taking them
    /// empties the queue, so each note reaches exactly one turn.
    pub fn takeSessionNotes(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime !file_hooks_included) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.takeSessionNotes(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped queued session notes: {s}", .{@errorName(err)});
            return null;
        };
    }

    /// Runs the user's Interrupt hooks once after the user stopped the turn.
    /// The event cannot change the turn, so only the hooks' notices are used.
    pub fn interrupt(self: *TurnHooks, arena: std.mem.Allocator) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (!self.wants(.interrupt, null)) return;

        _ = self.dispatch(arena, .interrupt, null, &.{}) catch |err| {
            debug_trace.logf("hooks", "dropped Interrupt hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's StopFailure hooks once when the turn ends on a failed model request.
    /// The event cannot change the turn, so only the hooks' notices are used; the answer is dropped.
    pub fn stopFailure(self: *TurnHooks, arena: std.mem.Allocator, status: u16, detail: []const u8) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (!self.wants(.stop_failure, null)) return;

        // A provider's error can quote the key it refused, whole or cut short,
        // and a hook is a program fx does not own (R4.8).
        const masked_detail = text_utils.maskSecretsCutShort(arena, detail) catch |err| {
            debug_trace.logf("hooks", "dropped StopFailure hooks: {s}", .{@errorName(err)});
            return;
        };
        const fields = [_]hooks_engine.Field{
            .{ .key = "error", .value = .{ .string = masked_detail } },
            .{ .key = "status", .value = .{ .integer = status } },
        };
        _ = self.dispatch(arena, .stop_failure, null, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped StopFailure hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's PreModelRequest hooks before one of the turn's model requests.
    pub fn preModelRequest(self: *TurnHooks, arena: std.mem.Allocator, model: []const u8, message_count: usize) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (!self.wants(.pre_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "message_count", .value = .{ .integer = @intCast(message_count) } },
        };
        _ = self.dispatch(arena, .pre_model_request, null, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped PreModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's PostModelRequest hooks after one of the turn's model requests returned. The outcome
    /// is `completed`, `failed`, or the name of the error that ended the request.
    pub fn postModelRequest(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        model: []const u8,
        outcome: []const u8,
        input_tokens: ?u64,
        output_tokens: ?u64,
    ) void {
        if (comptime !file_hooks_included) return;
        if (!self.active()) return;
        if (!self.wants(.post_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "outcome", .value = .{ .string = outcome } },
            .{ .key = "input_tokens", .value = tokenValue(input_tokens) },
            .{ .key = "output_tokens", .value = tokenValue(output_tokens) },
        };
        _ = self.dispatch(arena, .post_model_request, null, &fields) catch |err| {
            debug_trace.logf("hooks", "dropped PostModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// A token count as a hook field. Null when the provider did not report it, or when it does not fit.
    fn tokenValue(count: ?u64) hooks_engine.Value {
        const value = count orelse return .null_value;
        const fits = std.math.cast(i64, value) orelse {
            debug_trace.logf("hooks", "token count {d} does not fit a hook field; sent as null", .{value});
            return .null_value;
        };
        return .{ .integer = fits };
    }

    /// Runs PreToolUse for one ready call and applies the answer to `prepared` and `subject`.
    /// An MCP call's `mcp_permission` holds its names, which the hooks match
    /// beside its alias. A deny or a stop blocks `prepared` and keeps
    /// `subject`, so the rest of the step names the call as its hooks did:
    /// PostToolBatch, the row, and the record.
    pub fn preToolUse(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        prepared: *runtime_lifecycle.PreparedToolCall,
        subject: *?types.ToolCall,
    ) std.mem.Allocator.Error!PreToolUseApplied {
        if (comptime !file_hooks_included) return .{};
        if (!self.active()) return .{};
        if (self.isCancelled()) return .{};
        if (prepared.* != .ready) return .{};

        const call = subject.* orelse prepared.call();
        const tool = hookToolOf(call);
        const name = tool.name;
        const mcp = mcpNamesOf(call, call.mcp_permission);
        if (!self.wantsTool(.pre_tool_use, tool, mcp)) return .{};

        var buffer = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            undefined,
        };
        const fields = withPermissionName(&buffer, 3, mcp);

        // A toolbox run wraps its input one level deeper, so the input it can take is one level shallower.
        const carried = subject.* != null and subject.*.?.carried_by != null;
        const updated_input_depth: usize = if (carried) json_depth.max_depth - 1 else json_depth.max_depth;
        const outcome = (try self.dispatchWithInputDepth(arena, .pre_tool_use, tool.match(), fields, updated_input_depth, mcp)) orelse return .{};
        // The cancel already shows where it happened, and the orchestrator ends the still-ready call as cancelled before it can run.
        if (outcome.cancelled or self.isCancelled()) return .{};

        if (outcome.stop_reason) |stop_reason| {
            if (decidedByChangedHook(&outcome)) {
                const notice = try denyNoticeFor(arena, &outcome, name);
                self.deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            }
            const reason = try fmt_rt.allocPrint(arena, "A hook ended the turn: {s}", .{stop_reason});
            prepared.* = try runtime_lifecycle.makePreparedBlocked(arena, prepared.call(), .lifecycle_block, reason);
            return .{ .stop_reason = stop_reason };
        }

        if (outcome.decision == .deny) {
            const notice = try denyNoticeFor(arena, &outcome, name);
            self.deps.pushHookNotice(.warning, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
            prepared.* = try runtime_lifecycle.makePreparedBlocked(
                arena,
                prepared.call(),
                .lifecycle_block,
                outcome.reason orelse "A hook blocked this call.",
            );
            return .{};
        }

        var input_rewritten = false;
        if (outcome.updated_input) |updated| {
            if (try isJsonObject(arena, updated)) {
                if (try applyUpdatedInput(arena, prepared, subject, updated)) {
                    input_rewritten = true;
                } else {
                    const notice = try arena.print(
                        "Hook updated input for {f} could not be applied to the toolbox call; call blocked.",
                        .{text_utils.terminalSafe(name)},
                    );
                    self.deps.pushHookNotice(.warning, notice) catch |err| {
                        debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                    };
                    prepared.* = try runtime_lifecycle.makePreparedBlocked(
                        arena,
                        prepared.call(),
                        .lifecycle_block,
                        "A hook returned updated input that could not be applied to this toolbox call.",
                    );
                    return .{};
                }
            } else {
                const who = outcome.decided_by orelse "?";
                const notice = try arena.print("Hook {f} returned updated input that is not a JSON object; fx ignores it", .{text_utils.terminalSafe(who)});
                self.deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            }
        }

        if (outcome.additional_context) |text| {
            try self.pending_notes.append(arena, try frameContext(arena, "PreToolUse", name, text));
        }

        return .{
            .permission = switch (outcome.decision) {
                .allow => .allow,
                .ask => .ask,
                else => .none,
            },
            .input_rewritten = input_rewritten,
        };
    }
};

/// What an event's matchers test: its name, and a second name a matcher may
/// name instead (`hooks_engine.Event.alt_match_value`).
const Match = struct {
    name: ?[]const u8,
    also: ?[]const u8 = null,
};

/// The tool a call's tool hooks see. `name` is `tool_name` and what
/// matchers test: the name its permission rule uses, `skill` for a toolbox
/// open of a skill, else the call's own name. `also` is a second name a
/// matcher may name: `toolbox` for that open, which hooks were given before,
/// so a hook written for it still runs.
const HookTool = struct {
    name: []const u8,
    also: ?[]const u8 = null,

    fn match(self: HookTool) Match {
        return .{ .name = self.name, .also = self.also };
    }
};

fn hookToolOf(call: types.ToolCall) HookTool {
    if (call.toolbox_lookup) |lookup| {
        if (std.mem.eql(u8, lookup.permission, "skill")) return .{ .name = "skill", .also = call.name };
    }
    return .{ .name = call.name };
}

/// The names of the MCP tool `call` runs, for its tool hooks: `permission`
/// when `call` is the MCP call itself, not a toolbox call that opens one.
fn mcpNamesOf(call: types.ToolCall, permission: ?types.McpPermission) ?types.McpPermission {
    if (!types.isMcpToolName(call.name)) return null;
    return permission;
}

/// `buffer[0..count]`, the event's fields, and for an MCP tool its
/// permission name as `mcp_permission_name` in the slot after them.
fn withPermissionName(buffer: []hooks_engine.Field, count: usize, mcp: ?types.McpPermission) []const hooks_engine.Field {
    const permission = mcp orelse return buffer[0..count];
    buffer[count] = .{ .key = "mcp_permission_name", .value = .{ .string = permission.name } };
    return buffer[0 .. count + 1];
}

/// The warning a PreToolUse deny shows on screen: the hook, the tool it stopped, and its reason
/// when it gave one. The model gets the bare reason separately, unescaped. The hook's id, its reason,
/// and the tool's name are outside text, so they are escaped here, where the person's text is built (R4.6).
fn denyNoticeText(arena: std.mem.Allocator, hook_id: []const u8, tool: []const u8, reason: ?[]const u8) std.mem.Allocator.Error![]u8 {
    if (reason) |text| {
        if (text.len > 0) return arena.print("Hook {f} blocked {f}: {f}", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
    }
    return arena.print("Hook {f} blocked {f}.", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool) });
}

/// The notice for a compaction that a PreCompact deny stopped. A changed hook did not run, so it did not
/// block anything: fx stopped the compaction, and the notice says how to trust the hook again. Any other
/// deny came from a hook that ran. Allocated with `arena`.
fn compactionStopNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("Compaction stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped compaction notice shortened: {s}", .{@errorName(err)});
            break :blk "Compaction stopped: a hook changed since you trusted this folder.";
        };
    }
    return arena.print("A hook blocked this compaction: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked compaction notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this compaction.";
    };
}

/// Whether the hook that decided an outcome changed since it was trusted: its notice has kind `.changed` and its id.
fn decidedByChangedHook(outcome: *const hooks_engine.Outcome) bool {
    const decider = outcome.decided_by orelse return false;
    for (outcome.notices) |notice| {
        if (notice.kind == .changed and std.mem.eql(u8, notice.hook_id, decider)) return true;
    }
    return false;
}

/// The notice for a UserPromptSubmit deny or stop. A changed hook did not run, so it did not block the prompt:
/// fx stopped it. Every other stop keeps the blocked wording. Allocated with `arena`; a notice that cannot be
/// built falls back to a fixed one.
fn promptBlockNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    if (outcome.decision == .deny and decidedByChangedHook(outcome)) {
        const reason = outcome.reason orelse "no reason given";
        return arena.print("Prompt stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped prompt notice shortened: {s}", .{@errorName(err)});
            break :blk "Prompt stopped: a hook changed since you trusted this folder.";
        };
    }
    const reason = if (outcome.decision == .deny) outcome.reason orelse "no reason given" else outcome.stop_reason orelse "no reason given";
    return arena.print("A hook blocked this prompt: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked prompt notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this prompt.";
    };
}

/// What a PreCompact deny becomes: its notice, and whether a changed hook stopped the compaction.
fn preCompactDenied(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) PreCompactApplied {
    return .{
        .blocked_notice = compactionStopNotice(arena, outcome),
        .stopped_by_changed_hook = decidedByChangedHook(outcome),
    };
}

/// The refusal for a setting or model change that a deny stopped. A changed hook did not run, so it did not
/// refuse the change: fx stopped it. Allocated with `arena`; a refusal that cannot be built falls back to a fixed one.
fn changeRefusal(arena: std.mem.Allocator, kind: ChangeKind, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("{s}: {f}", .{ kind.stoppedLabel(), text_utils.terminalSafe(reason) }) catch |err| blk: {
            debug_trace.logf("hooks", "stopped change notice shortened: {s}", .{@errorName(err)});
            break :blk kind.fallbackStopped();
        };
    }
    return arena.print("A hook refused {s}: {f}", .{ kind.subject(), text_utils.terminalSafe(reason) }) catch |err| blk: {
        debug_trace.logf("hooks", "refusal notice shortened: {s}", .{@errorName(err)});
        break :blk kind.fallbackRefusal();
    };
}

/// The PermissionRequest verdict for a hook's deny. A changed hook did not run, so fx stops the request
/// instead of denying it; tool admission words the two differently.
fn permissionRequestDenial(outcome: *const hooks_engine.Outcome) permission_auto_classifier.PermissionRequestVerdict {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) return .{ .stopped = reason };
    return .{ .deny = reason };
}

/// The warning for a PreToolUse deny. A changed hook did not run, so fx stopped the call rather than a hook
/// blocking it; its reason says how to trust the hook again. Allocated with `arena`.
fn denyNoticeFor(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome, tool: []const u8) std.mem.Allocator.Error![]u8 {
    if (decidedByChangedHook(outcome)) {
        if (outcome.reason) |text| {
            if (text.len > 0) return arena.print("Call to {f} stopped: {f}", .{ text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
        }
        return arena.print("Call to {f} stopped: a hook changed since you trusted this folder.", .{text_utils.terminalSafe(tool)});
    }
    return denyNoticeText(arena, outcome.decided_by orelse "?", tool, outcome.reason);
}

/// The notice a PreToolUse hook's stop shows the person: the reason the hook gave, escaped as the
/// other hook notices are (R4.6). The model's copy of the reason is a tool result, built elsewhere.
pub fn stopNoticeText(arena: std.mem.Allocator, reason: []const u8) std.mem.Allocator.Error![]u8 {
    if (comptime !file_hooks_included) return arena.dupe(u8, "");
    return arena.print("A hook ended the turn: {f}", .{text_utils.terminalSafe(reason)});
}

/// What a PreToolUse hook asked of fx's permission check for one call.
pub const PermissionHint = permission_auto_classifier.HookPermission;

/// What PreToolUse changed beyond the call itself.
const PreToolUseApplied = struct {
    permission: PermissionHint = .none,
    stop_reason: ?[]const u8 = null,
    input_rewritten: bool = false,
};

/// Puts the hook's input on the call. A toolbox run's subject executes the input,
/// while the outer call keeps its `run` and takes the input as its arguments.
/// Returns false without mutating either `prepared` or `subject` when the toolbox
/// wrapper cannot be rewritten.
fn applyUpdatedInput(
    arena: std.mem.Allocator,
    prepared: *runtime_lifecycle.PreparedToolCall,
    subject: *?types.ToolCall,
    updated: []const u8,
) std.mem.Allocator.Error!bool {
    switch (prepared.*) {
        .ready => |*ready| {
            if (subject.*) |*carried| {
                if (carried.carried_by != null) {
                    const rewritten = (try toolboxWithArguments(arena, ready.arguments_json, updated)) orelse return false;
                    ready.arguments_json = rewritten;
                    carried.arguments_json = updated;
                } else {
                    ready.arguments_json = updated;
                    carried.arguments_json = updated;
                }
            } else {
                ready.arguments_json = updated;
            }
            ready.argument_integrity = .valid;
            ready.argument_diagnostic = null;
            return true;
        },
        else => return false,
    }
}

fn isJsonObject(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    if (json_depth.exceeds(text)) return false;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

const hook_context_tag_name = "hook-context";
const hook_context_close_line = "\n</" ++ hook_context_tag_name ++ ">";
const escaped_lt = "&lt;";

const FramedContext = struct {
    text: []u8,
    was_cut: bool,
};

fn escapeHookAttr(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, value, "&<>\"") == null) return value;
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    for (value) |byte| {
        switch (byte) {
            '&' => out.writer.writeAll("&amp;") catch return error.OutOfMemory,
            '<' => out.writer.writeAll("&lt;") catch return error.OutOfMemory,
            '>' => out.writer.writeAll("&gt;") catch return error.OutOfMemory,
            '"' => out.writer.writeAll("&quot;") catch return error.OutOfMemory,
            else => out.writer.writeByte(byte) catch return error.OutOfMemory,
        }
    }
    return out.toOwnedSlice();
}

fn isHookContextTagStart(raw: []const u8, start: usize) bool {
    if (start >= raw.len or raw[start] != '<') return false;
    var pos = start + 1;
    if (pos < raw.len and raw[pos] == '/') pos += 1;
    while (pos < raw.len and std.ascii.isWhitespace(raw[pos])) : (pos += 1) {}
    return raw.len - pos >= hook_context_tag_name.len and
        std.ascii.eqlIgnoreCase(raw[pos..][0..hook_context_tag_name.len], hook_context_tag_name);
}

fn escapeHookBody(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    var i: usize = 0;
    var changed = false;
    while (i < raw.len) : (i += 1) {
        if (isHookContextTagStart(raw, i)) {
            if (!changed) {
                out.writer.writeAll(raw[0..i]) catch return error.OutOfMemory;
                changed = true;
            }
            out.writer.writeAll(escaped_lt) catch return error.OutOfMemory;
        } else if (changed) {
            out.writer.writeByte(raw[i]) catch return error.OutOfMemory;
        }
    }
    if (!changed) return raw;
    return out.toOwnedSlice();
}

fn truncateEscapedBody(escaped: []const u8, max_chars: usize) struct { text: []const u8, was_cut: bool } {
    const cut = hooks_engine.limits.cutChars(escaped, max_chars);
    var end = cut.text.len;
    if (cut.was_cut) {
        // Back off if the cut lands strictly inside `&lt;` so the escape stays whole.
        var back: usize = 1;
        while (back < escaped_lt.len and back <= end) : (back += 1) {
            if (std.mem.startsWith(u8, escaped[end - back ..], escaped_lt)) {
                end -= back;
                break;
            }
        }
    }
    return .{ .text = escaped[0..end], .was_cut = cut.was_cut };
}

fn openHookContextTag(arena: std.mem.Allocator, event: []const u8, tool: ?[]const u8) std.mem.Allocator.Error![]u8 {
    const escaped_event = try escapeHookAttr(arena, event);
    if (tool) |name| {
        const escaped_tool = try escapeHookAttr(arena, name);
        return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\" tool=\"{s}\">\n", .{ escaped_event, escaped_tool });
    }
    return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\">\n", .{escaped_event});
}

/// Frames hook context so the total framed string fits within `max_total_chars` characters,
/// escaping before truncating so the closing tag is never chopped.
fn frameContextForLimit(
    arena: std.mem.Allocator,
    event: []const u8,
    tool: ?[]const u8,
    text: []const u8,
    max_total_chars: usize,
) std.mem.Allocator.Error!FramedContext {
    const open_tag = try openHookContextTag(arena, event, tool);
    const tag_chars = hooks_engine.limits.cutChars(open_tag, std.math.maxInt(usize)).chars + hook_context_close_line.len;
    const escaped = try escapeHookBody(arena, text);
    const body = truncateEscapedBody(escaped, max_total_chars -| tag_chars);
    return .{
        .text = try std.mem.concat(arena, u8, &.{ open_tag, body.text, hook_context_close_line }),
        .was_cut = body.was_cut,
    };
}

/// Frames hook context so the model can tell it came from a hook. Escapes before truncating
/// the body to `hooks_engine.limits.max_merged_context_chars`, then wraps in tags.
fn frameContext(arena: std.mem.Allocator, event: []const u8, tool: ?[]const u8, text: []const u8) std.mem.Allocator.Error![]u8 {
    const open_tag = try openHookContextTag(arena, event, tool);
    const escaped = try escapeHookBody(arena, text);
    const body = truncateEscapedBody(escaped, hooks_engine.limits.max_merged_context_chars);
    return std.mem.concat(arena, u8, &.{ open_tag, body.text, hook_context_close_line });
}

/// The step's calls as one JSON array, in order, for the PostToolBatch hook input.
fn toolCallsJson(arena: std.mem.Allocator, calls: []const types.ToolCall) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeToolCallsJson(&out.writer, arena, calls) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeToolCallsJson(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    calls: []const types.ToolCall,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    try writer.writeAll("[");
    for (calls, 0..) |call, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"tool_name\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, hookToolOf(call).name, .{}));
        try writer.writeAll(",\"tool_use_id\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, call.id, .{}));
        try writer.writeAll(",\"tool_input\":");
        try writer.writeAll(try batchToolInput(arena, call));
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

/// A call's arguments when they are a JSON object, else `{}`, so the hook input stays valid JSON.
fn batchToolInput(arena: std.mem.Allocator, call: types.ToolCall) ![]const u8 {
    if (call.arguments_json.len == 0) return "{}";
    if (try isJsonObject(arena, call.arguments_json)) return call.arguments_json;
    debug_trace.logf("hooks", "PostToolBatch input for {s} is not a JSON object; sent as {{}}", .{call.name});
    return "{}";
}

/// Adds one hook context note to the step. A failure is traced and the note is dropped.
fn appendPostToolNote(
    arena: std.mem.Allocator,
    batch: *runtime_tool_batch.StepBatchState,
    event: []const u8,
    tool: []const u8,
    text: []const u8,
) void {
    const framed = frameContext(arena, event, tool, text) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
        return;
    };
    runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
    };
}

/// The tool's output as hook input: parsed JSON when it parses, else plain text.
fn toolResponseValue(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!hooks_engine.Value {
    if (json_depth.exceeds(output)) return .{ .string = output };
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .string = output },
    };
    return .{ .json = output };
}

/// Runs the user's Notification hooks in the background when fx needs the person: a permission
/// prompt, a question, or a route-recovery choice. The caller does not wait; the runtime's
/// `deinit` waits for the run. Turns refresh hook files at turn start, so this does no sync I/O.
pub fn notification(lifecycle: runtime_lifecycle.LifecycleContext, notification_type: []const u8, message: []const u8) void {
    if (comptime !file_hooks_included) return;
    const runtime = lifecycle.user_hooks orelse return;

    const fields = [_]hooks_engine.Field{
        .{ .key = "notification_type", .value = .{ .string = notification_type } },
        .{ .key = "message", .value = .{ .string = message } },
    };
    const event: hooks_engine.Event = .{
        .name = .notification,
        .scope = noModeScope(lifecycle),
        .match_value = notification_type,
        .fields = &fields,
    };
    runtime.dispatchDetached(event, lifecycle.trust_required);
}

/// The chat a subagent's hooks name: its program identity's chat. A subagent
/// whose chat has none, as in `fx ask --no-save`, names the empty id, which
/// fx gives as no `FX_SESSION_ID`, not its own session. Null for an agent
/// whose own session is the chat.
fn chatOf(lifecycle: runtime_lifecycle.LifecycleContext) ?[]const u8 {
    const identity = lifecycle.program_identity orelse return null;
    return identity.session_id orelse "";
}

/// The scope of an event that fx raises outside `TurnHooks`. Carries the lifecycle's reported
/// permission mode (empty when no mode applies).
fn noModeScope(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Scope {
    return .{
        .surface = surfaceOf(lifecycle),
        .session_id = lifecycle.scope.session_id,
        .chat_session_id = chatOf(lifecycle),
        .agent = if (lifecycle.program_identity) |identity| identity.agent else null,
        .subagent_id = lifecycle.scope.subagent_id,
        .cwd = lifecycle.scope.workspace_root,
        .project_dir = lifecycle.scope.workspace_root,
        .permission_mode = lifecycle.permission_mode,
    };
}

/// Evicts a closed subagent's session record, queued notes, and cached instruction
/// decisions from `runtime` without firing `SessionEnd`.
pub fn closeSubagentSession(runtime: *runtime_lifecycle.UserHooksRuntime, session_id: []const u8) void {
    if (comptime !file_hooks_included) return;
    runtime.evictSession(session_id);
}

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

/// Holds the lifecycle that the instruction filter asks the user's InstructionsLoaded hooks with.
/// `filter` gives the context gather a pointer to this value, so it must outlive that gather.
/// Without a lifecycle, or one without user hooks, there is no filter and every file loads.
pub const InstructionFilterState = struct {
    lifecycle: ?runtime_lifecycle.LifecycleContext = null,
    cancel: ?*const std.atomic.Value(bool) = null,

    fn isCancelled(self: *const InstructionFilterState) bool {
        return cancelRequested(self.cancel);
    }

    /// The filter to pass into a context input, or null when no user hooks can run here. With no
    /// InstructionsLoaded hook for either reason, there is no filter, so the gather does no stat or hook work.
    /// The context gather runs before a turn's first refresh, so this refreshes the hook files first.
    pub fn filter(self: *InstructionFilterState) ?context_contract.InstructionFilter {
        if (comptime !file_hooks_included) return null;
        const lifecycle = self.lifecycle orelse return null;
        const runtime = lifecycle.user_hooks orelse return null;
        if (self.isCancelled()) return null;
        runtime.refresh();
        const trust = lifecycle.trust_required;
        if (!runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.session_start), trust) and
            !runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.nested_traversal), trust)) return null;
        return .{ .context = self, .allow = allowInstruction };
    }
};

/// Asks the user's InstructionsLoaded hooks whether an instruction file may load. A remembered answer
/// for this session, path, and stamp is reused, so each file is asked once per session and stamp. Only
/// a real allow or deny is remembered: a hook that fails leaves the file loading, and a cancelled run
/// skips loading without caching its result, so the next gather asks.
fn allowInstruction(context: *anyopaque, path: []const u8, reason: context_contract.InstructionLoadReason, stamp: u64) bool {
    const state: *InstructionFilterState = @ptrCast(@alignCast(context));
    const lifecycle = state.lifecycle orelse return true;
    const runtime = lifecycle.user_hooks orelse return true;
    if (state.isCancelled()) return false;
    const session_id = lifecycle.scope.session_id;
    if (session_id) |id| {
        if (runtime.instructionDecision(id, path, stamp)) |allow| return allow;
    }
    const reason_name = @tagName(reason);
    if (!runtime.wants(.instructions_loaded, reason_name, lifecycle.trust_required)) return true;

    // The runtime's own allocator, the one its owner passed in at init: no global allocator.
    var arena_state = std.heap.ArenaAllocator.init(runtime.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = [_]hooks_engine.Field{
        .{ .key = "file_path", .value = .{ .string = path } },
        .{ .key = "load_reason", .value = .{ .string = reason_name } },
    };
    const event: hooks_engine.Event = .{
        .name = .instructions_loaded,
        .scope = noModeScope(lifecycle),
        .match_value = reason_name,
        .fields = &fields,
    };
    const outcome = (runtime.dispatch(arena, event, lifecycle.trust_required, state.cancel) catch |err| {
        if (state.isCancelled()) return false;
        debug_trace.logf("hooks", "dropped InstructionsLoaded hooks for {s}: {s}; the file loads", .{ path, @errorName(err) });
        return true;
    }) orelse return !state.isCancelled();
    if (outcome.cancelled or state.isCancelled()) return false;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "InstructionsLoaded notice: kind={s} bytes={d}", .{ @tagName(notice.kind), notice.text.len });
    const allow = outcome.decision != .deny;
    if (session_id) |id| {
        runtime.rememberInstructionDecision(id, path, stamp, allow) catch |err| {
            debug_trace.logf("hooks", "InstructionsLoaded decision not remembered for {s}: {s}", .{ path, @errorName(err) });
        };
    }
    return allow;
}

/// Runs the user's ConfigChange hooks before a setting changes during a session. It runs them
/// synchronously, because a refusal must come back before the change. Returns the refusal to show
/// when a hook refused the change, with the notices of the hooks that ran. A null refusal lets the
/// change go ahead.
pub fn configChange(
    lifecycle: runtime_lifecycle.LifecycleContext,
    arena: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
    old_value: ?[]const u8,
    new_value: []const u8,
) ChangeDecision {
    if (comptime !file_hooks_included) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    // A setting can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.config_change, source, lifecycle.trust_required)) return .{};

    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = if (old_value) |text| hooks_engine.Value{ .string = text } else hooks_engine.Value.null_value },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .setting);
}

/// Runs the user's PreModelSwitch hooks before the active model changes. A deny refuses the
/// change, and the returned refusal says why; a null refusal lets the change go ahead. The
/// notices of the hooks that ran come back with it.
pub fn preModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) ChangeDecision {
    if (comptime !file_hooks_included) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    // A model can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.pre_model_switch, null, lifecycle.trust_required)) return .{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .pre_model_switch, &fields);
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .model);
}

/// The two fields a model-switch event carries: the model before the change and the model it selects.
fn modelSwitchFields(old_model: []const u8, new_model: []const u8) [2]hooks_engine.Field {
    return .{
        .{ .key = "old_model", .value = .{ .string = old_model } },
        .{ .key = "new_model", .value = .{ .string = new_model } },
    };
}

/// A model-switch event over `fields`, which the caller keeps alive while the event is used.
fn modelSwitchEvent(lifecycle: runtime_lifecycle.LifecycleContext, name: hooks_engine.EventName, fields: []const hooks_engine.Field) hooks_engine.Event {
    return .{ .name = name, .scope = noModeScope(lifecycle), .fields = fields };
}

/// What a ChangeDecision is about: a refusal names it, and the fallback text uses it when the reason cannot be written.
/// `observed` is an observe-only event (PostModelSwitch): it never refuses, so its refusal texts are never shown.
const ChangeKind = enum {
    setting,
    model,
    observed,

    fn subject(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "this setting change",
            .model, .observed => "the model change",
        };
    }

    fn fallbackRefusal(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "A hook refused this setting change.",
            .model, .observed => "A hook refused the model change.",
        };
    }

    fn stoppedLabel(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped",
            .model, .observed => "Model change stopped",
        };
    }

    fn fallbackStopped(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped: a hook changed since you trusted this folder.",
            .model, .observed => "Model change stopped: a hook changed since you trusted this folder.",
        };
    }
};

/// The one decision for a ConfigChange or PreModelSwitch event (R1.8). It runs the hooks that listen for `event`
/// with `cancel` (null when nothing can cancel it), and returns the refusal (null when no hook refused) and the
/// notices. The synchronous callers and the HookGate thread both call it, so they decide alike. A dispatch error
/// lets the change go ahead.
fn decideChange(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
    kind: ChangeKind,
) ChangeDecision {
    if (kind == .observed) return observeEvent(runtime, arena, event, trust_required, cancel);
    if (cancelRequested(cancel)) return .{ .cancelled = true };
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        if (cancelRequested(cancel)) return .{ .cancelled = true };
        debug_trace.logf("hooks", "dropped {s} hooks: {s}; the change goes ahead", .{ label, @errorName(err) });
        return .{};
    }) orelse return if (cancelRequested(cancel)) .{ .cancelled = true } else .{};
    if (outcome.cancelled or cancelRequested(cancel)) return .{ .cancelled = true };
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    if (outcome.decision != .deny) return .{ .notices = notices };

    return .{ .refusal = changeRefusal(arena, kind, &outcome), .notices = notices };
}

/// Starts the ConfigChange check for a setting change on `gate` when user hooks are enabled.
/// Returns false when hooks are absent or disabled (no I/O or task spawn on the caller thread).
/// The gate copies the event, so the caller's strings may go away once this returns. Errors when
/// the gate cannot start.
pub fn beginConfigChange(
    gate: *HookGate,
    lifecycle: runtime_lifecycle.LifecycleContext,
    source: []const u8,
    key: []const u8,
    old_value: []const u8,
    new_value: []const u8,
) !bool {
    if (comptime !file_hooks_included) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    if (!runtime.isEnabled()) return false;
    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = .{ .string = old_value } },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    try gate.start(runtime, .setting, event, lifecycle.trust_required);
    return true;
}

/// Runs one ConfigChange or PreModelSwitch decision on a background task, so the UI thread never waits for a hook
/// or refreshes hook files from disk (R2.1). The hook adapter owns it. `start` copies the event into the gate's own
/// arena, so the caller may reuse its buffers. `requestCancel` sets the cooperative cancel flag the hooks poll (R2.4).
/// `take` returns the result once the task has finished, and never waits for it. A gate cancelled while its task still
/// runs stays open until the task ends, and the next `take` frees it. `leaveForExit` cancels and waits until a
/// deadline for shutdown; `deinit` cancels and awaits a gate that is still open (R3.9).
pub const HookGate = struct {
    alloc: std.mem.Allocator,
    job: loop_job.Job(GateWork) = .{},
    wake_fd: loop_job.WakeFd = loop_job.no_wake_fd,

    pub const Outcome = enum { allowed, refused, cancelled };

    /// A finished gate: what it decided, and the text it owns. `deinit` frees that text.
    pub const Result = struct {
        outcome: Outcome,
        /// The refusal text when a hook refused the change; null otherwise.
        refusal: ?[]const u8 = null,
        /// The notices of the hooks that ran, in order.
        notices: []const deps_mod.HookNotice = &.{},
        /// The framed context of an observe-only event, for the session's next turn. Null otherwise, and when cancelled.
        context: ?[]const u8 = null,
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *Result) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };

    const GateWork = struct {
        runtime: *runtime_lifecycle.UserHooksRuntime,
        kind: ChangeKind,
        trust_required: bool,
        /// The copied event and the decision text. Moves to `Result` when `take` returns.
        arena: std.heap.ArenaAllocator,
        event: hooks_engine.Event,
        decision: ChangeDecision = .{},

        pub fn run(self: *GateWork, cancel: *const std.atomic.Value(bool)) void {
            if (comptime !file_hooks_included) return;
            if (cancel.load(.acquire)) {
                self.decision.cancelled = true;
                return;
            }
            self.runtime.refresh();
            if (cancel.load(.acquire)) {
                self.decision.cancelled = true;
                return;
            }
            if (!self.runtime.wantsEvent(self.event, self.trust_required)) return;
            self.decision = decideChange(self.runtime, self.arena.allocator(), self.event, self.trust_required, cancel, self.kind);
        }

        pub fn deinit(self: *GateWork) void {
            self.arena.deinit();
        }
    };

    /// Starts the decision as a background `loop_job` task. `runtime` must outlive the gate: `take`, `leaveForExit`
    /// (returning true), or `deinit` must finish before the runtime is freed. Returns `error.HookGateBusy` while
    /// another gate is open.
    fn start(self: *HookGate, runtime: *runtime_lifecycle.UserHooksRuntime, kind: ChangeKind, event: hooks_engine.Event, trust_required: bool) !void {
        if (comptime !file_hooks_included) return;
        if (self.job.running()) return error.HookGateBusy;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const copied = try hooks_host.copyEvent(arena.allocator(), event);
        self.job.beginBackground(self.alloc, .{
            .runtime = runtime,
            .kind = kind,
            .trust_required = trust_required,
            .arena = arena,
            .event = copied,
        }, .{ .cancel_on_exit = true, .wake_fd = self.wake_fd }) catch |err| switch (err) {
            error.JobBusy => return error.HookGateBusy,
            else => return err,
        };
    }

    /// Sets the optional non-blocking wake descriptor signaled once the gate's task finishes.
    pub fn setWakeFd(self: *HookGate, fd: loop_job.WakeFd) void {
        self.wake_fd = fd;
    }

    /// The finished gate's result, or null while its task still runs or no gate is open. It awaits the task only
    /// once the task has finished, so this never waits on a hook.
    pub fn take(self: *HookGate) ?Result {
        if (comptime !file_hooks_included) return null;
        if (self.job.poll() == null) return null;
        // Read `wasCancelled` before `take`, because `take` destroys the task and sets it to null.
        const cancelled = self.job.wasCancelled();
        const work = self.job.take() orelse return null;
        const outcome: Outcome = if (cancelled or work.decision.cancelled) .cancelled else if (work.decision.refusal != null) .refused else .allowed;
        var context = work.decision.context;
        if (outcome == .cancelled and context != null) {
            debug_trace.logf("hooks", "dropped PostModelSwitch context: its check was cancelled", .{});
            context = null;
        }
        return .{
            .outcome = outcome,
            .refusal = if (outcome == .refused) work.decision.refusal else null,
            .notices = work.decision.notices,
            .context = context,
            .arena = work.arena,
        };
    }

    /// Asks the open decision to stop. The hooks stop within one poll, and the next `take` returns `cancelled`. It
    /// does not wait. Returns false, and sets nothing, when no gate is open or its decision has already finished: the
    /// decision then keeps its meaning, and the key does what it does otherwise.
    pub fn requestCancel(self: *HookGate) bool {
        if (comptime !file_hooks_included) return false;
        return self.job.requestCancel();
    }

    /// Whether Esc can still stop the open gate: it is open and its decision has not finished. It agrees with
    /// `requestCancel`, so a finished gate is not active work while it waits for `take`.
    pub fn cancelable(self: *const HookGate) bool {
        if (comptime !file_hooks_included) return false;
        return self.job.cancelable();
    }

    /// Whether a gate is open: started, and not yet taken.
    pub fn isOpen(self: *const HookGate) bool {
        return self.job.running();
    }

    /// Whether an open gate has finished and waits to be taken.
    pub fn isDone(self: *const HookGate) bool {
        return self.job.poll() != null;
    }

    /// Cancels an open gate and waits until `deadline_ms` on the awake clock for it to finish and be freed.
    /// Returns true when no gate task remains running (including when idle).
    pub fn leaveForExit(self: *HookGate, deadline_ms: i64) bool {
        if (comptime !file_hooks_included) return true;
        self.job.leaveForExit(deadline_ms);
        return !self.job.running();
    }

    /// The event file name currently running in the gate, or null when idle or already finished.
    pub fn inFlightEvent(self: *const HookGate) ?[]const u8 {
        if (comptime !file_hooks_included) return null;
        const task = self.job.task orelse return null;
        if (task.done.load(.acquire)) return null;
        return task.work.event.name.fileName();
    }

    /// Cancels and awaits an open gate, then frees it. The hooks stop within one poll, so exit does not wait on them.
    pub fn deinit(self: *HookGate) void {
        if (comptime !file_hooks_included) return;
        self.job.deinit();
    }
};

/// Runs the user's PostModelSwitch hooks after the active model changed, on the calling thread. Their context is
/// queued for the session's next turn, because the event cannot change the turn it follows. Returns the notices of
/// the hooks that ran. The UI path starts the same check on the hook gate instead (`beginPostModelSwitch`).
pub fn postModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) []const deps_mod.HookNotice {
    if (comptime !file_hooks_included) return &.{};
    const runtime = lifecycle.user_hooks orelse return &.{};
    // A model can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.post_model_switch, null, lifecycle.trust_required)) return &.{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .post_model_switch, &fields);
    const decision = observeEvent(runtime, arena, event, lifecycle.trust_required, null);
    if (decision.context) |framed| queueObservedContext(runtime, lifecycle.scope.session_id, framed);
    return decision.notices;
}

/// Runs an observe-only event's hooks with `cancel` (null when nothing can cancel them). Nothing is refused. The
/// notices come back, and the context the hooks gave comes back framed for the session's next turn. A dispatch
/// error keeps no context and the notices of the hooks that ran.
fn observeEvent(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
) ChangeDecision {
    if (cancelRequested(cancel)) return .{ .cancelled = true };
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        if (cancelRequested(cancel)) return .{ .cancelled = true };
        debug_trace.logf("hooks", "dropped {s} hooks: {s}", .{ label, @errorName(err) });
        return .{};
    }) orelse return if (cancelRequested(cancel)) .{ .cancelled = true } else .{};
    if (outcome.cancelled or cancelRequested(cancel)) return .{ .cancelled = true };
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    const text = outcome.additional_context orelse return .{ .notices = notices };
    const framed = frameContextForLimit(arena, label, null, text, hooks_engine.limits.text_chars) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context: {s}", .{ label, @errorName(err) });
        return .{ .notices = notices };
    };
    if (framed.was_cut) debug_trace.logf("hooks", "{s} context cut to fit the queued note limit of {d} characters", .{ label, hooks_engine.limits.text_chars });
    return .{ .notices = notices, .context = framed.text };
}

/// Queues the framed context of an observe-only event for the session's next turn. A context with no session id, or
/// one the runtime cannot keep, is traced. Its notices show either way.
pub fn queueObservedContext(runtime: *runtime_lifecycle.UserHooksRuntime, session_id: ?[]const u8, framed: []const u8) void {
    if (comptime !file_hooks_included) return;
    const id = session_id orelse {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: the scope has no session id", .{});
        return;
    };
    runtime.queueSessionNote(id, framed) catch |err| {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: {s}", .{@errorName(err)});
    };
}

/// Starts the PreModelSwitch check for a model change on `gate` when user hooks are enabled. Returns false when hooks
/// are absent or disabled (no I/O or task spawn on the caller thread). The gate copies the event, so the caller's
/// strings may go away once this returns. Errors when the gate cannot start.
pub fn beginPreModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime !file_hooks_included) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    if (!runtime.isEnabled()) return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .model, modelSwitchEvent(lifecycle, .pre_model_switch, &fields), lifecycle.trust_required);
    return true;
}

/// Starts the PostModelSwitch check for a model change that already applied, on `gate`, when user hooks are enabled.
/// The check is observe-only: its notices and context come back with the result. Returns false when hooks are absent
/// or disabled. The gate copies the event, as `beginPreModelSwitch` describes.
pub fn beginPostModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime !file_hooks_included) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    if (!runtime.isEnabled()) return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .observed, modelSwitchEvent(lifecycle, .post_model_switch, &fields), lifecycle.trust_required);
    return true;
}

/// The note the model reads when a PermissionDenied hook allowed one retry of
/// `call`, which it names as the call's hooks name it (`hookToolOf`).
pub fn deniedRetryNote(arena: std.mem.Allocator, call: types.ToolCall) ![]u8 {
    if (comptime !file_hooks_included) return arena.dupe(u8, "");
    return frameContext(arena, "PermissionDenied", hookToolOf(call).name, "A user hook allows one retry of this denied call. Try it again only if a change makes it safe.");
}

pub fn toolboxWithArgumentsForTest(arena: std.mem.Allocator, outer_json: []const u8, updated: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (comptime !@import("builtin").is_test) @compileError("test-only");
    return toolboxWithArguments(arena, outer_json, updated);
}

/// Rewrites a toolbox run's outer arguments so its `arguments` key holds `updated`.
/// Returns null when either payload exceeds the JSON depth limit, fails to parse, or is not a JSON object.
fn toolboxWithArguments(arena: std.mem.Allocator, outer_json: []const u8, updated: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (json_depth.exceeds(outer_json)) return null;
    var outer = std.json.parseFromSliceLeaky(std.json.Value, arena, outer_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (outer != .object) return null;
    // A carried call takes one level less than a direct call, so the wrapped arguments stay within `json_depth.max_depth`.
    if (json_depth.exceedsDepth(updated, json_depth.max_depth - 1)) return null;
    const updated_value = std.json.parseFromSliceLeaky(std.json.Value, arena, updated, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (updated_value != .object) return null;
    try outer.object.put(arena, "arguments", updated_value);
    return try std.json.Stringify.valueAlloc(arena, outer, .{});
}

fn surfaceOf(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Surface {
    return switch (lifecycle.scope.kind) {
        .interactive => .interactive,
        .ask => .ask,
        .acp => if (lifecycle.libfx) .libfx else .acp,
        .subagent => .subagent,
    };
}

/// What a ConfigChange or PreModelSwitch hook decided, and the notices its hooks gave. The refusal
/// and the notices are allocated with the call's arena.
pub const ChangeDecision = struct {
    /// The refusal text when a hook denied the change; null lets the change go ahead.
    refusal: ?[]const u8 = null,
    /// The notices of the hooks that ran, in order. Empty when none spoke.
    notices: []const deps_mod.HookNotice = &.{},
    /// The context an observe-only event gave, framed for the session's next turn; null when none did.
    context: ?[]const u8 = null,
    /// Set when the hook run was cancelled before finishing.
    cancelled: bool = false,
};

/// The notice type that settings and model hooks return with their decision.
pub const HookNotice = deps_mod.HookNotice;

/// The notices of a settings or model hook, with the text and tone a turn's notice has. A notice
/// that cannot be built or stored is traced and skipped. Allocated with `arena`.
fn decidedNotices(arena: std.mem.Allocator, notices: []const hooks_engine.answer.Notice) []const deps_mod.HookNotice {
    var out: std.ArrayList(deps_mod.HookNotice) = .empty;
    for (notices) |notice| {
        const text = noticeText(arena, notice) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            continue;
        };
        out.append(arena, .{ .tone = hookNoticeTone(notice.kind), .text = text }) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
        };
    }
    return out.toOwnedSlice(arena) catch |err| {
        debug_trace.logf("hooks", "dropped hook notices: {s}", .{@errorName(err)});
        return &.{};
    };
}

/// The text a person reads for a hook notice. Hook text is escaped here, where the notice is built (R4.6),
/// so every consumer (the screen, `fx ask`, ACP) gets safe text and must not escape it again.
/// Allocated with `arena`.
fn noticeText(arena: std.mem.Allocator, notice: hooks_engine.answer.Notice) std.mem.Allocator.Error![]u8 {
    return switch (notice.kind) {
        .message => arena.print("Hook {f}: {f}", .{ text_utils.terminalSafe(notice.hook_id), text_utils.terminalSafe(notice.text) }),
        else => arena.print("Hook {f}", .{text_utils.terminalSafe(notice.text)}),
    };
}

/// The tone a hook notice shows with: a failure, a dropped answer, or a hook whose file changed is a warning, a
/// message or a cut is neutral.
fn hookNoticeTone(kind: hooks_engine.answer.NoticeKind) deps_mod.HookNoticeTone {
    return switch (kind) {
        .failure, .dropped, .changed => .warning,
        .message, .cut => .neutral,
    };
}

/// How the person trusts a folder on a surface, as the held-hooks notice says it: `/trust` in the interactive shell,
/// `fx hook trust` in the folder elsewhere.
const TrustHint = enum { slash_command, command_in_folder };

/// The trust hint for `surface`, or null when the surface is not told (a subagent, libfx).
fn trustHint(surface: hooks_engine.Surface) ?TrustHint {
    return switch (surface) {
        .interactive => .slash_command,
        .ask, .acp => .command_in_folder,
        .libfx, .subagent => null,
    };
}

/// The held-hooks notices of one turn: the hook files that wait for trust, and those that changed. Allocated with the
/// caller's arena.
const HeldNotices = struct {
    waiting: ?[]const u8 = null,
    changed: ?[]const u8 = null,

    /// A key that names both notices, so a session is told again only when they change. 0 when there is none.
    fn key(self: HeldNotices) u64 {
        if (self.waiting == null and self.changed == null) return 0;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(self.waiting orelse "");
        hasher.update("\x00");
        hasher.update(self.changed orelse "");
        return hasher.final() | 1;
    }
};

/// The notices for `held`, worded for `hint`. Paths are outside text, so they are escaped here (R4.6). Allocated with
/// `arena`.
fn heldNotices(arena: std.mem.Allocator, held: hooks_host.Held, hint: TrustHint, folder: []const u8) std.mem.Allocator.Error!HeldNotices {
    var notices: HeldNotices = .{};
    if (held.waiting_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        if (held.waiting_hooks == 1) {
            w.writeAll("This folder has 1 hook (") catch return error.OutOfMemory;
        } else {
            fmt_rt.print(w, "This folder has {d} hooks (", .{held.waiting_hooks}) catch return error.OutOfMemory;
        }
        writeFileList(w, held.waiting_files) catch return error.OutOfMemory;
        w.writeAll(if (held.waiting_hooks == 1) "). It doesn't run until you trust this folder" else "). They don't run until you trust this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust.") catch return error.OutOfMemory;
        notices.waiting = out.written();
    }
    if (held.changed_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.writeAll("Hooks in ") catch return error.OutOfMemory;
        writeFileList(w, held.changed_files) catch return error.OutOfMemory;
        w.writeAll(" changed since you trusted this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust to review them.") catch return error.OutOfMemory;
        notices.changed = out.written();
    }
    return notices;
}

fn writeFileList(w: *std.Io.Writer, files: []const []const u8) std.Io.Writer.Error!void {
    for (files, 0..) |file, index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("{f}", .{text_utils.terminalSafe(file)});
    }
}

fn writeTrustHint(w: *std.Io.Writer, hint: TrustHint, folder: []const u8, slash_ending: []const u8) std.Io.Writer.Error!void {
    switch (hint) {
        .slash_command => try w.writeAll(slash_ending),
        .command_in_folder => try w.print(": run fx hook trust in {f}.", .{text_utils.terminalSafe(folder)}),
    }
}

fn v1MigrationNotice(arena: std.mem.Allocator, hint: TrustHint, folder: []const u8) std.mem.Allocator.Error![]u8 {
    return switch (hint) {
        .slash_command => arena.dupe(
            u8,
            "Your hooks trust file uses an older format (v1), so hooks wait for trust. Re-apply any `fx hook disable` rules before re-trusting, then run /trust or fx hook trust to re-approve.",
        ),
        .command_in_folder => arena.print(
            "Your hooks trust file uses an older format (v1), so hooks wait for trust. Re-apply any `fx hook disable` rules before re-trusting, then run fx hook trust in {f} to re-approve.",
            .{text_utils.terminalSafe(folder)},
        ),
    };
}

fn testLifecycle(kind: runtime_lifecycle.ScopeKind) runtime_lifecycle.LifecycleContext {
    return .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = kind, .workspace_root = "/fixture" },
        .outcome_allocator = std.testing.allocator,
    };
}

test "with no runtime nothing runs" {
    const lifecycle = testLifecycle(.ask);
    const turn = TurnHooks.init(lifecycle, undefined, 3, null, .auto);

    try std.testing.expect(!turn.active());
    try std.testing.expect(!turn.wants(.pre_tool_use, "shell"));
    const outcome = try turn.dispatch(std.testing.allocator, .pre_tool_use, "shell", &.{});
    try std.testing.expect(outcome == null);
}

test "each surface kind maps to its engine surface" {
    try std.testing.expectEqual(hooks_engine.Surface.interactive, surfaceOf(testLifecycle(.interactive)));
    try std.testing.expectEqual(hooks_engine.Surface.ask, surfaceOf(testLifecycle(.ask)));
    try std.testing.expectEqual(hooks_engine.Surface.acp, surfaceOf(testLifecycle(.acp)));
    try std.testing.expectEqual(hooks_engine.Surface.subagent, surfaceOf(testLifecycle(.subagent)));

    var libfx = testLifecycle(.acp);
    libfx.libfx = true;
    try std.testing.expectEqual(hooks_engine.Surface.libfx, surfaceOf(libfx));
}

/// Records what `applyNotices` hands the host, for the notice tone tests.
const NoticeCapture = struct {
    tones: [4]deps_mod.HookNoticeTone = undefined,
    hook_texts: [4][]const u8 = undefined,
    hook_count: usize = 0,
    system_texts: [4][]const u8 = undefined,
    system_count: usize = 0,

    fn pushHook(ctx: *anyopaque, tone: deps_mod.HookNoticeTone, text: []const u8) anyerror!void {
        const self: *NoticeCapture = @ptrCast(@alignCast(ctx));
        self.tones[self.hook_count] = tone;
        self.hook_texts[self.hook_count] = text;
        self.hook_count += 1;
    }

    fn pushSystem(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *NoticeCapture = @ptrCast(@alignCast(ctx));
        self.system_texts[self.system_count] = text;
        self.system_count += 1;
    }
};

test "applyNotices shows a failure or a dropped answer as a warning and the rest as neutral, under the hook tone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    const turn = TurnHooks.init(testLifecycle(.interactive), &deps, 3, null, .auto);

    var notices = [_]hooks_engine.answer.Notice{
        .{ .kind = .message, .hook_id = @constCast("guard"), .text = @constCast("remember the style guide") },
        .{ .kind = .failure, .hook_id = @constCast("slow"), .text = @constCast("slow failed: timed out") },
        .{ .kind = .cut, .hook_id = @constCast("slow"), .text = @constCast("slow: the added context was cut to 10000 characters") },
        .{ .kind = .dropped, .hook_id = @constCast("slow"), .text = @constCast("slow returned a retry request, which PostToolUse does not accept") },
    };
    var outcome: hooks_engine.Outcome = .{ .notices = &notices };
    turn.applyNotices(arena_state.allocator(), &outcome);

    try std.testing.expectEqual(@as(usize, 4), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.neutral, capture.tones[0]);
    try std.testing.expectEqualStrings("Hook guard: remember the style guide", capture.hook_texts[0]);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[1]);
    try std.testing.expectEqualStrings("Hook slow failed: timed out", capture.hook_texts[1]);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.neutral, capture.tones[2]);
    try std.testing.expectEqualStrings("Hook slow: the added context was cut to 10000 characters", capture.hook_texts[2]);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[3]);
    try std.testing.expectEqualStrings("Hook slow returned a retry request, which PostToolUse does not accept", capture.hook_texts[3]);
    try std.testing.expectEqual(@as(usize, 0), capture.system_count);
}

test "applyNotices falls back to a system notice when the host has no hook tone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = null;
    const turn = TurnHooks.init(testLifecycle(.interactive), &deps, 3, null, .auto);

    var notices = [_]hooks_engine.answer.Notice{
        .{ .kind = .failure, .hook_id = @constCast("slow"), .text = @constCast("slow failed: timed out") },
    };
    var outcome: hooks_engine.Outcome = .{ .notices = &notices };
    turn.applyNotices(arena_state.allocator(), &outcome);

    try std.testing.expectEqual(@as(usize, 0), capture.hook_count);
    try std.testing.expectEqual(@as(usize, 1), capture.system_count);
    try std.testing.expectEqualStrings("Hook slow failed: timed out", capture.system_texts[0]);
}

const guard_hooks_text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\",\"id\":\"guard\"}]}]}}";
const two_hooks_text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\",\"id\":\"guard\"}]}],\"PostToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\",\"id\":\"log\"}]}]}}";

test "a session start looks up no child mode, with hooks off or with no hook file" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const Child = struct {
        mode_lookups: usize = 0,

        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: types.ToolCall, _: []const u8, _: []const u8, _: @import("../../tooling/tool_dispatch.zig").PermissionTargetKind) !deps_mod.ResolvedLiveToolAuthority {
            return error.Unexpected;
        }

        fn mode(raw: *anyopaque, _: std.mem.Allocator) anyerror!types.PermissionMode {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mode_lookups += 1;
            return .auto;
        }
    };

    for ([_]bool{ false, true }) |enabled| {
        var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = enabled, .home = home, .workspace_root = workspace });
        defer runtime.deinit();
        runtime.refresh();
        var lifecycle = testLifecycle(.interactive);
        lifecycle.user_hooks = &runtime;
        lifecycle.scope.session_id = "session-no-lookup";
        lifecycle.scope.workspace_root = workspace;

        var child = Child{};
        var deps = testDeps();
        deps.ctx = &ignoring_notice_ctx;
        deps.push_system_notice = ignoreSystemNoticeForTest;
        deps.push_hook_notice = ignoreHookNoticeForTest;
        deps.live_tool_authority = .{ .context = &child, .resolve_fn = Child.resolve, .permission_mode_fn = Child.mode };
        var turn = TurnHooks.init(lifecycle, &deps, 1, null, .ask);
        turn.sessionStart(arena_state.allocator(), false);
        turn.sessionStart(arena_state.allocator(), false);

        try std.testing.expectEqual(@as(usize, 0), child.mode_lookups);
    }
}

/// Runs `turns` session starts of one session in a workspace whose `.fx/hooks.json` is `hooks_text`
/// (empty: no file). What the host was shown lands in `capture`; its texts live in `arena`.
fn sessionStartsWithHooks(
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    capture: *NoticeCapture,
    hooks_text: []const u8,
    trust_required: bool,
    kind: runtime_lifecycle.ScopeKind,
    turns: usize,
) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    if (hooks_text.len > 0) {
        const hooks_path = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx", "hooks.json" });
        defer alloc.free(hooks_path);
        try io_mod.writeFileAtomic(alloc, hooks_path, hooks_text);
    }

    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer runtime.deinit();
    runtime.refresh();

    var lifecycle = testLifecycle(kind);
    lifecycle.user_hooks = &runtime;
    lifecycle.trust_required = trust_required;
    lifecycle.scope.session_id = "session-trust-notice";
    lifecycle.scope.workspace_root = workspace;

    var deps = testDeps();
    deps.ctx = capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = TurnHooks.init(lifecycle, &deps, 1, null, .auto);
    for (0..turns) |_| turn.sessionStart(arena, false);
}

test "the first interactive turn tells the person once that the folder's hook waits for its trust" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var capture = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena_state.allocator(), &capture, guard_hooks_text, true, .interactive, 2);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.neutral, capture.tones[0]);
    try std.testing.expectEqualStrings(
        "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder. Run /trust.",
        capture.hook_texts[0],
    );
    try std.testing.expectEqual(@as(usize, 0), capture.system_count);
}

test "the held-hooks notice counts several hooks in the plural" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var capture = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena_state.allocator(), &capture, two_hooks_text, true, .interactive, 1);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqualStrings(
        "This folder has 2 hooks (.fx/hooks.json). They don't run until you trust this folder. Run /trust.",
        capture.hook_texts[0],
    );
}

test "fx ask and an ACP session tell the person to run fx hook trust in the folder, and the interactive shell says /trust" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ask_start = "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder: run fx hook trust in ";

    var ask = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena, &ask, guard_hooks_text, true, .ask, 1);
    try std.testing.expectEqual(@as(usize, 1), ask.hook_count);
    try std.testing.expect(std.mem.startsWith(u8, ask.hook_texts[0], ask_start));
    try std.testing.expect(std.mem.endsWith(u8, ask.hook_texts[0], "/workspace."));

    var acp = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena, &acp, two_hooks_text, true, .acp, 1);
    try std.testing.expectEqual(@as(usize, 1), acp.hook_count);
    try std.testing.expect(std.mem.startsWith(u8, acp.hook_texts[0], "This folder has 2 hooks (.fx/hooks.json). They don't run until you trust this folder: run fx hook trust in "));
}

test "a turn with no session still tells the person once that hooks wait for trust" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const hooks_path = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx", "hooks.json" });
    defer alloc.free(hooks_path);
    try io_mod.writeFileAtomic(alloc, hooks_path, guard_hooks_text);

    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer runtime.deinit();
    runtime.refresh();

    var lifecycle = testLifecycle(.ask);
    lifecycle.user_hooks = &runtime;
    lifecycle.trust_required = true;
    lifecycle.scope.session_id = null;
    lifecycle.scope.workspace_root = workspace;

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = TurnHooks.init(lifecycle, &deps, 1, null, .auto);

    turn.sessionStart(arena, false);
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    const expected = try arena.print("This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder: run fx hook trust in {s}.", .{workspace});
    try std.testing.expectEqualStrings(expected, capture.hook_texts[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.system_count);
}

test "the held-hooks notice stays silent without trust, in a subagent, or with no hook waiting" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var without_trust = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena, &without_trust, guard_hooks_text, false, .interactive, 1);
    try std.testing.expectEqual(@as(usize, 0), without_trust.hook_count);

    var subagent = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena, &subagent, guard_hooks_text, true, .subagent, 1);
    try std.testing.expectEqual(@as(usize, 0), subagent.hook_count);

    var nothing_waiting = NoticeCapture{};
    try sessionStartsWithHooks(alloc, arena, &nothing_waiting, "", true, .interactive, 1);
    try std.testing.expectEqual(@as(usize, 0), nothing_waiting.hook_count);
}

test "a change in the held hooks is told again mid-session, and a hook file changed after trust is a warning" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const hooks_path = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx", "hooks.json" });
    defer alloc.free(hooks_path);
    try io_mod.writeFileAtomic(alloc, hooks_path, guard_hooks_text);

    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer runtime.deinit();
    runtime.refresh();

    var lifecycle = testLifecycle(.interactive);
    lifecycle.user_hooks = &runtime;
    lifecycle.trust_required = true;
    lifecycle.scope.session_id = "session-trust-change";
    lifecycle.scope.workspace_root = workspace;

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = TurnHooks.init(lifecycle, &deps, 1, null, .auto);

    // The first turn tells the singular once; a repeat turn with the same hooks tells nothing.
    turn.sessionStart(arena, false);
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);

    // A second waiting hook changes the notice, so it is told once.
    try io_mod.writeFileAtomic(alloc, hooks_path, two_hooks_text);
    runtime.refresh();
    turn.sessionStart(arena, false);
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 2), capture.hook_count);
    try std.testing.expectEqualStrings(
        "This folder has 2 hooks (.fx/hooks.json). They don't run until you trust this folder. Run /trust.",
        capture.hook_texts[1],
    );

    // The person trusts the folder: nothing is held, so nothing is told. Then the file changes outside fx.
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = workspace });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
    runtime.refresh();
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 2), capture.hook_count);

    try io_mod.writeFileAtomic(alloc, hooks_path, guard_hooks_text);
    runtime.refresh();
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 3), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[2]);
    try std.testing.expectEqualStrings(
        "Hooks in .fx/hooks.json changed since you trusted this folder. Run /trust to review them.",
        capture.hook_texts[2],
    );
}

test "the scope carries the turn's data" {
    const turn = TurnHooks{
        .captured_mode = .ask,
        .deps = undefined,
        .runtime = null,
        .trust_required = false,
        .surface = .subagent,
        .session_id = "s1",
        .subagent_id = 7,
        .workspace_root = "/workspace",
        .turn_id = 9,
        .cancel = null,
    };

    const scope = turn.scope(.auto);
    try std.testing.expectEqual(hooks_engine.Surface.subagent, scope.surface);
    try std.testing.expectEqualStrings("s1", scope.session_id.?);
    try std.testing.expectEqual(@as(?u64, 9), scope.turn_id);
    try std.testing.expectEqual(@as(?u64, 7), scope.subagent_id);
    try std.testing.expectEqualStrings("/workspace", scope.cwd);
    try std.testing.expectEqualStrings("/workspace", scope.project_dir);
    try std.testing.expectEqualStrings("auto", scope.permission_mode);
    try std.testing.expect(scope.transcript_path == null);
}

const deny_file =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no rm\"}}'"}]}]}}
;

const allow_file =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\",\"updatedInput\":{\"command\":\"pwd\"}}}'"}]}]}}
;

const stop_file =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"continue\":false,\"stopReason\":\"done\"}'"}]}]}}
;

const context_file =
    \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"additionalContext\":\"use rg\"}}'"}]}]}}
;

const permission_allow_file =
    \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}'"}]}]}}
;

const permission_deny_file =
    \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"not here\"}}}'"}]}]}}
;

const permission_retry_file =
    \\{"hooks":{"PermissionDenied":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionDenied\",\"retry\":true}}'"}]}]}}
;

/// A PermissionDenied hook that touches `marker`, then answers retry. A file
/// appears only when the hook actually ran.
fn permissionDeniedMarkerFile(arena: std.mem.Allocator, marker: []const u8) ![]u8 {
    return arena.print(
        "{{\"hooks\":{{\"PermissionDenied\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'; printf '%s' '{{\\\"hookSpecificOutput\\\":{{\\\"hookEventName\\\":\\\"PermissionDenied\\\",\\\"retry\\\":true}}}}'\"}}]}}]}}}}",
        .{marker},
    );
}

const post_tool_redact_file =
    \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"redacted\"}}'"}]}]}}
;

const post_tool_context_file =
    \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"check the log\"}}'"}]}]}}
;

const post_tool_failure_stop_file =
    \\{"hooks":{"PostToolUseFailure":[{"matcher":"*","hooks":[{"type":"command","command":"printf '%s' '{\"continue\":false,\"stopReason\":\"tool broke\"}'"}]}]}}
;

/// A PostToolUseFailure hook that touches `marker`, then adds a context note.
fn postToolFailureMarkerFile(arena: std.mem.Allocator, marker: []const u8) ![]u8 {
    return arena.print(
        "{{\"hooks\":{{\"PostToolUseFailure\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'; printf '%s' '{{\\\"hookSpecificOutput\\\":{{\\\"hookEventName\\\":\\\"PostToolUseFailure\\\",\\\"additionalContext\\\":\\\"ran\\\"}}}}'\"}}]}}]}}}}",
        .{marker},
    );
}

/// A PostToolBatch hook that copies its input to `path`, then adds a context note.
fn postToolBatchCopyFile(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    return arena.print(
        "{{\"hooks\":{{\"PostToolBatch\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'; printf '%s' '{{\\\"hookSpecificOutput\\\":{{\\\"hookEventName\\\":\\\"PostToolBatch\\\",\\\"additionalContext\\\":\\\"batch checked\\\"}}}}'\"}}]}}]}}}}",
        .{path},
    );
}

const post_batch_stop_file =
    \\{"hooks":{"PostToolBatch":[{"hooks":[{"type":"command","command":"printf '%s' '{\"continue\":false,\"stopReason\":\"enough\"}'"}]}]}}
;

/// A PostToolBatch hook that touches `marker` and answers nothing.
fn postToolBatchMarkerFile(arena: std.mem.Allocator, marker: []const u8) ![]u8 {
    return arena.print(
        "{{\"hooks\":{{\"PostToolBatch\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'; printf '%s' '{{}}'\"}}]}}]}}}}",
        .{marker},
    );
}

const HookFixtures = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !HookFixtures {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *HookFixtures, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn writeHookFile(alloc: std.mem.Allocator, fixture: *const HookFixtures, text: []const u8) !void {
    const file_path = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
    defer alloc.free(file_path);
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn startRuntime(alloc: std.mem.Allocator, fixture: *HookFixtures) !runtime_lifecycle.UserHooksRuntime {
    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    runtime.native.base_env = &fixture.env;
    runtime.refresh();
    return runtime;
}

/// Deps for tests that do not check notices: both notice sinks take a notice and drop it.
var ignoring_notice_deps: AgentRuntimeDeps = undefined;
var ignoring_notice_ctx: u8 = 0;

fn ignoreHookNoticeForTest(_: *anyopaque, _: deps_mod.HookNoticeTone, _: []const u8) anyerror!void {}
fn ignoreSystemNoticeForTest(_: *anyopaque, _: []const u8) anyerror!void {}

/// Deps whose fields a test sets one by one. The two the hooks read for the
/// mode they report start empty, so the turn's own mode is reported.
fn testDeps() AgentRuntimeDeps {
    var deps: AgentRuntimeDeps = undefined;
    deps.live_tool_authority = null;
    deps.snapshot_root_permission_mode = null;
    return deps;
}

fn ignoringNoticeDeps() *const AgentRuntimeDeps {
    ignoring_notice_deps = testDeps();
    ignoring_notice_deps.ctx = &ignoring_notice_ctx;
    ignoring_notice_deps.push_system_notice = ignoreSystemNoticeForTest;
    ignoring_notice_deps.push_hook_notice = ignoreHookNoticeForTest;
    return &ignoring_notice_deps;
}

fn hookTurn(runtime: *runtime_lifecycle.UserHooksRuntime, workspace: []const u8, arena: std.mem.Allocator) TurnHooks {
    return hookTurnWithDeps(runtime, workspace, arena, ignoringNoticeDeps());
}

fn hookTurnWithDeps(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    workspace: []const u8,
    arena: std.mem.Allocator,
    deps: *const AgentRuntimeDeps,
) TurnHooks {
    return TurnHooks.init(.{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = workspace },
        .outcome_allocator = arena,
        .user_hooks = runtime,
        .trust_required = false,
    }, deps, 1, null, .auto);
}

fn readyCall() runtime_lifecycle.PreparedToolCall {
    return .{ .ready = .{
        .id = "call-1",
        .name = "shell",
        .arguments_json = "{\"command\":\"rm -rf /\"}",
    } };
}

test "hook context is framed for the model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "<hook-context event=\"PreToolUse\" tool=\"shell\">\nuse rg\n</hook-context>",
        try frameContext(arena, "PreToolUse", "shell", "use rg"),
    );
    try std.testing.expectEqualStrings(
        "<hook-context event=\"Stop\">\ngo\n</hook-context>",
        try frameContext(arena, "Stop", null, "go"),
    );
}

test "a toolbox run takes the rewritten arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rewritten = (try toolboxWithArguments(arena, "{\"run\":\"shell\",\"arguments\":{\"command\":\"ls\"}}", "{\"command\":\"pwd\"}")).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, rewritten, .{});
    try std.testing.expectEqualStrings("shell", parsed.object.get("run").?.string);
    try std.testing.expectEqualStrings("pwd", parsed.object.get("arguments").?.object.get("command").?.string);

    const replaced = (try toolboxWithArguments(arena, "{\"run\":\"shell\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}", "{\"command\":\"pwd\"}")).?;
    const replaced_value = try std.json.parseFromSliceLeaky(std.json.Value, arena, replaced, .{});
    try std.testing.expectEqualStrings("pwd", replaced_value.object.get("arguments").?.object.get("command").?.string);

    const untouched = "not json";
    try std.testing.expectEqual(@as(?[]const u8, null), try toolboxWithArguments(arena, untouched, "{\"command\":\"pwd\"}"));
    try std.testing.expectEqual(@as(?[]const u8, null), try toolboxWithArguments(arena, "{\"run\":\"shell\",\"arguments\":{}}", "[1,2]"));
}

/// `arrays` nested arrays, as the text of one value.
fn nestedArrays(arena: std.mem.Allocator, arrays: usize) std.mem.Allocator.Error![]u8 {
    const text = try arena.alloc(u8, arrays * 2);
    @memset(text[0..arrays], '[');
    @memset(text[arrays..], ']');
    return text;
}

/// `{"a":` then `arrays` nested arrays and a closing brace. The object is one level, so `arrays` make `arrays + 1` levels.
fn objectWithNestedArrays(arena: std.mem.Allocator, arrays: usize) ![]u8 {
    return arena.print("{{\"a\":{s}}}", .{try nestedArrays(arena, arrays)});
}

test "a toolbox run rejects a hook's input past the json depth limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outer = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"note.txt\"}}";

    // `max_depth - 1` arrays make `max_depth` levels, one past what a carried call takes.
    const too_deep = try objectWithNestedArrays(arena, json_depth.max_depth - 1);
    try std.testing.expectEqual(@as(?[]const u8, null), try toolboxWithArguments(arena, outer, too_deep));

    // `max_depth - 2` arrays make `max_depth - 1` levels, which the outer object wraps to `max_depth`.
    const rewritten = (try toolboxWithArguments(arena, outer, try objectWithNestedArrays(arena, json_depth.max_depth - 2))).?;
    try std.testing.expect(!json_depth.exceedsDepth(rewritten, json_depth.max_depth));
    try std.testing.expect(json_depth.exceedsDepth(rewritten, json_depth.max_depth - 1));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, rewritten, .{});
    try std.testing.expectEqualStrings("read_file", parsed.object.get("run").?.string);

    // An outer payload that already exceeds `max_depth` is also rejected.
    const deep_outer = try objectWithNestedArrays(arena, json_depth.max_depth);
    try std.testing.expectEqual(@as(?[]const u8, null), try toolboxWithArguments(arena, deep_outer, "{\"path\":\"ok.txt\"}"));
}

/// A PreToolUse hook that cats an answer with an `updatedInput` of `arrays` nested arrays under `a`, and runs
/// under `on_failure`. The answer goes in a file, so the command stays short.
fn updatedInputHookFile(arena: std.mem.Allocator, workspace: []const u8, arrays: usize, on_failure: []const u8) ![]u8 {
    const answer_path = try arena.print("{s}/deep-answer.json", .{workspace});
    const answer = try arena.print(
        "{{\"hookSpecificOutput\":{{\"permissionDecision\":\"allow\",\"updatedInput\":{{\"a\":{s}}}}}}}",
        .{try nestedArrays(arena, arrays)},
    );
    try io_mod.writeFileAtomic(arena, answer_path, answer);
    return arena.print(
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat '{s}'\",\"on_failure\":\"{s}\"}}]}}]}}}}",
        .{ answer_path, on_failure },
    );
}

test "a hook's too deep updated input for a carried tool use keeps the call's input" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);

    // `max_depth - 1` arrays make `max_depth` levels, one past what a carried call takes.
    try writeHookFile(alloc, &fixture, try updatedInputHookFile(arena, fixture.workspace, json_depth.max_depth - 1, "proceed"));
    runtime.refresh();
    const outer = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"note.txt\"}}";
    const inner = "{\"path\":\"note.txt\"}";
    var prepared: runtime_lifecycle.PreparedToolCall = .{ .ready = .{ .id = "call-1", .name = "toolbox", .arguments_json = outer } };
    var subject: ?types.ToolCall = .{ .id = "call-1", .name = "read_file", .arguments_json = inner, .carried_by = "toolbox" };
    _ = try turn.preToolUse(arena, &prepared, &subject);

    try std.testing.expectEqualStrings(outer, prepared.ready.arguments_json);
    try std.testing.expectEqualStrings(inner, subject.?.arguments_json);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expect(std.mem.find(u8, capture.hook_texts[0], "updatedInput nests too deeply") != null);
}

test "a block on failure denies a carried tool use whose hook input is too deep" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);

    try writeHookFile(alloc, &fixture, try updatedInputHookFile(arena, fixture.workspace, json_depth.max_depth - 1, "block"));
    runtime.refresh();
    const outer = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"note.txt\"}}";
    const inner = "{\"path\":\"note.txt\"}";
    var prepared: runtime_lifecycle.PreparedToolCall = .{ .ready = .{ .id = "call-1", .name = "toolbox", .arguments_json = outer } };
    var subject: ?types.ToolCall = .{ .id = "call-1", .name = "read_file", .arguments_json = inner, .carried_by = "toolbox" };
    _ = try turn.preToolUse(arena, &prepared, &subject);

    switch (prepared) {
        .blocked => {},
        else => return error.ExpectedBlocked,
    }
    // The blocked run keeps its carried tool, which the step's later hooks name.
    try std.testing.expectEqualStrings("read_file", subject.?.name);
    try std.testing.expectEqualStrings("toolbox", subject.?.carried_by.?);
}

/// Writes one `event` hook that writes its pid to `pid_signal`, then sleeps, and fails into a block.
fn writeSleepingBlockHook(alloc: std.mem.Allocator, fixture: *const HookFixtures, pid_signal: *const testing_hook_signal.Signal, event: []const u8) !void {
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"",
        event,
        "\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\",\"on_failure\":\"block\"}]}]}}",
    });
    defer alloc.free(text);
    try writeHookFile(alloc, fixture, text);
}

/// Sets `cancel` once the hook has written its pid, so a test cancels the turn while the hook runs.
fn cancelWhenHookStarts(pid_signal: *testing_hook_signal.Signal, cancel: *std.atomic.Value(bool)) void {
    var buf: [64]u8 = undefined;
    _ = pid_signal.waitLine(&buf, gate_wait_ms) catch return;
    cancel.store(true, .seq_cst);
}

test "a cancel stops a block-on-failure PreToolUse hook: no notice, and the call stays ready" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "pre.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingBlockHook(alloc, &fixture, &pid_signal, "PreToolUse");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);
    var cancel = std.atomic.Value(bool).init(false);
    turn.cancel = &cancel;

    var canceller = try io_mod.getIo().concurrent(cancelWhenHookStarts, .{ &pid_signal, &cancel });
    defer canceller.await(io_mod.getIo());
    var prepared = readyCall();
    var subject: ?types.ToolCall = prepared.call();
    _ = try turn.preToolUse(arena, &prepared, &subject);

    try std.testing.expect(prepared == .ready);
    try std.testing.expect(subject != null);
    try std.testing.expectEqual(@as(usize, 0), capture.hook_count);
}

test "a cancel stops a block-on-failure PermissionRequest hook, and the request ends as cancelled" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "request.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingBlockHook(alloc, &fixture, &pid_signal, "PermissionRequest");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    var cancel = std.atomic.Value(bool).init(false);
    turn.cancel = &cancel;

    const hook = turn.permissionRequestHook() orelse return error.ExpectedHook;
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    var canceller = try io_mod.getIo().concurrent(cancelWhenHookStarts, .{ &pid_signal, &cancel });
    defer canceller.await(io_mod.getIo());
    const verdict = hook.run(hook.context, arena, call, "shell: rm -rf /") orelse return error.ExpectedVerdict;
    switch (verdict) {
        .cancelled => {},
        .allow, .deny, .stopped => return error.ExpectedCancelled,
    }
}

test "a PermissionRequest hook that allows does not answer once the turn is cancelled" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, permission_allow_file);
    runtime.refresh();
    var cancel = std.atomic.Value(bool).init(true);
    turn.cancel = &cancel;

    const hook = turn.permissionRequestHook() orelse return error.ExpectedHook;
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    const verdict = hook.run(hook.context, arena, call, "shell: rm -rf /") orelse return error.ExpectedVerdict;
    switch (verdict) {
        .cancelled => {},
        .allow, .deny, .stopped => return error.ExpectedCancelled,
    }
}

test "PreToolUse applies deny, allow, stop, and context" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);

    try writeHookFile(alloc, &fixture, deny_file);
    runtime.refresh();
    var denied_call = readyCall();
    var denied_subject: ?types.ToolCall = null;
    const denied = try turn.preToolUse(arena, &denied_call, &denied_subject);
    switch (denied_call) {
        .blocked => |blocked| try std.testing.expectEqual(runtime_lifecycle.PreparedToolBlockKind.lifecycle_block, blocked.kind),
        else => return error.ExpectedBlocked,
    }
    try std.testing.expect(denied_subject == null);
    try std.testing.expectEqual(PermissionHint.none, denied.permission);
    // The person sees which hook blocked which tool, and why.
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[0]);
    try std.testing.expect(std.mem.startsWith(u8, capture.hook_texts[0], "Hook "));
    try std.testing.expect(std.mem.endsWith(u8, capture.hook_texts[0], " blocked shell: no rm"));

    try writeHookFile(alloc, &fixture, allow_file);
    runtime.refresh();
    var allowed_call = readyCall();
    var allowed_subject: ?types.ToolCall = null;
    const allowed = try turn.preToolUse(arena, &allowed_call, &allowed_subject);
    try std.testing.expectEqual(PermissionHint.allow, allowed.permission);
    const rewritten = try std.json.parseFromSliceLeaky(std.json.Value, arena, allowed_call.ready.arguments_json, .{});
    try std.testing.expectEqualStrings("pwd", rewritten.object.get("command").?.string);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, allowed_call.ready.argument_integrity);

    try writeHookFile(alloc, &fixture, stop_file);
    runtime.refresh();
    var stopped_call = readyCall();
    var stopped_subject: ?types.ToolCall = null;
    const stopped = try turn.preToolUse(arena, &stopped_call, &stopped_subject);
    switch (stopped_call) {
        .blocked => {},
        else => return error.ExpectedBlocked,
    }
    try std.testing.expectEqualStrings("done", stopped.stop_reason.?);

    try writeHookFile(alloc, &fixture, context_file);
    runtime.refresh();
    var context_call = readyCall();
    var context_subject: ?types.ToolCall = null;
    _ = try turn.preToolUse(arena, &context_call, &context_subject);
    try std.testing.expectEqual(@as(usize, 1), turn.pending_notes.items.len);
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PreToolUse\" tool=\"shell\">\nuse rg\n</hook-context>",
        turn.pending_notes.items[0],
    );
}

test "a PermissionRequest hook allow answers the prompt" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, permission_allow_file);
    runtime.refresh();

    const hook = turn.permissionRequestHook() orelse return error.ExpectedHook;
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    const verdict = hook.run(hook.context, arena, call, "shell: rm -rf /") orelse return error.ExpectedVerdict;
    switch (verdict) {
        .allow => {},
        .deny, .stopped, .cancelled => return error.ExpectedAllow,
    }
}

test "a PermissionRequest hook deny carries its message" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, permission_deny_file);
    runtime.refresh();

    const hook = turn.permissionRequestHook() orelse return error.ExpectedHook;
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    const verdict = hook.run(hook.context, arena, call, "shell: rm -rf /") orelse return error.ExpectedVerdict;
    switch (verdict) {
        .allow => return error.ExpectedDeny,
        .deny => |reason| try std.testing.expectEqualStrings("not here", reason),
        .stopped, .cancelled => return error.ExpectedDeny,
    }
}

test "a turn with no PermissionRequest hook gives no verdict" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, deny_file);
    runtime.refresh();

    const hook = turn.permissionRequestHook() orelse return error.ExpectedHook;
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    try std.testing.expect(hook.run(hook.context, arena, call, "shell: rm -rf /") == null);
}

test "a PermissionDenied hook that answers retry allows one more try" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, permission_retry_file);
    runtime.refresh();

    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    try std.testing.expect(turn.permissionDenied(arena, call, null, "auto_denied"));
    try std.testing.expectEqual(@as(u8, 1), turn.denied_retries);
}

test "a PermissionDenied retry stops after the turn's cap" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };

    // Control: the hook runs below the cap, so its marker file appears.
    const first_marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "first.txt" });
    try writeHookFile(alloc, &fixture, try permissionDeniedMarkerFile(arena, first_marker));
    runtime.refresh();
    try std.testing.expect(turn.permissionDenied(arena, call, null, "auto_denied"));
    var first = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/first.txt", .{});
    first.close(io_mod.getIo());

    // At the cap, the same hook must not run, so its marker file never appears.
    turn.denied_retries = hooks_engine.limits.max_denied_retries;
    const capped_marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "capped.txt" });
    try writeHookFile(alloc, &fixture, try permissionDeniedMarkerFile(arena, capped_marker));
    runtime.refresh();
    try std.testing.expect(!turn.permissionDenied(arena, call, null, "auto_denied"));
    try std.testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/capped.txt", .{}),
    );
}

test "a turn with no PermissionDenied hook keeps the denial" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, deny_file);
    runtime.refresh();

    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"rm -rf /\"}" };
    try std.testing.expect(!turn.permissionDenied(arena, call, null, "auto_denied"));
    try std.testing.expectEqual(@as(u8, 0), turn.denied_retries);
}

/// Hooks on PreToolUse (deny), PermissionDenied (retry), and PostToolUse
/// (replace the output), each with the matcher `MATCHER`.
const older_name_hooks_template =
    \\{"hooks":{"PreToolUse":[{"matcher":"MATCHER","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"older\"}}'"}]}],"PermissionDenied":[{"matcher":"MATCHER","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionDenied\",\"retry\":true}}'"}]}],"PostToolUse":[{"matcher":"MATCHER","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"redacted\"}}'"}]}]}}
;

/// Checks that hooks whose matcher is `matcher`, a name an older fx gave the
/// MCP tool whose permission name is `permission_name`, run for a call of the
/// tool by `alias`: PreToolUse denies it, PermissionDenied retries it, and
/// PostToolUse replaces its output. Each case is its own call, so a failure's
/// trace names the case.
fn expectOlderNameHooksRun(matcher: []const u8, alias: []const u8, permission_name: []const u8) !void {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    const text = try std.mem.replaceOwned(u8, alloc, older_name_hooks_template, "MATCHER", matcher);
    defer alloc.free(text);
    try writeHookFile(alloc, &fixture, text);
    runtime.refresh();

    const permission: types.McpPermission = .{ .name = permission_name, .alias = alias };
    const call = types.ToolCall{ .id = "call-1", .name = alias, .arguments_json = "{}", .mcp_permission = permission };
    var prepared: runtime_lifecycle.PreparedToolCall = .{ .ready = call };
    var subject: ?types.ToolCall = null;
    _ = try turn.preToolUse(arena, &prepared, &subject);
    switch (prepared) {
        .blocked => |blocked| try std.testing.expectEqual(runtime_lifecycle.PreparedToolBlockKind.lifecycle_block, blocked.kind),
        else => return error.ExpectedBlocked,
    }
    try std.testing.expect(turn.permissionDenied(arena, call, permission, "auto_denied"));
    var batch = runtime_tool_batch.StepBatchState{};
    const applied = turn.postToolResult(arena, &batch, call, "secret", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expectEqualStrings("redacted", applied.output);
}

test "hooks written with a name an older fx cut or numbered run for the tool's PreToolUse, PermissionDenied, and PostToolUse" {
    const long = "mcp_a_server_name_long_enough_that_an_older_fx_cut_its_tool_names_send_message";
    try expectOlderNameHooksRun(long[0..64], long[0..47] ++ "_0123456789abcdef", long);
    try expectOlderNameHooksRun("mcp_fixture_get_item_2", "mcp_fixture_get_item_8010c6f790f03b57", "mcp_fixture_get_item");
    try expectOlderNameHooksRun("Read|mcp_fixture_get_item_2", "mcp_fixture_get_item", "mcp_fixture_get_item");
}

test "hooks written with a hyphenated name an older fx numbered run for the tool, though `-` makes the matcher a regular expression" {
    try expectOlderNameHooksRun("mcp_my-fixture_get_item_2", "mcp_my-fixture_get_item_8010c6f790f03b57", "mcp_my-fixture_get_item");
    try expectOlderNameHooksRun("Read|mcp_my-fixture_get_item_2", "mcp_my-fixture_get_item", "mcp_my-fixture_get_item");
    const long = "mcp_a-server-name-long-enough-that-an-older-fx-cut-its-tool-names_send_message";
    try expectOlderNameHooksRun(long[0..62] ++ "_2", long[0..47] ++ "_0123456789abcdef", long);
    // A cut name already matches as a regular expression: the permission name holds it.
    try expectOlderNameHooksRun(long[0..64], long[0..47] ++ "_0123456789abcdef", long);
}

test "the PermissionDenied retry note is framed for the model" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "<hook-context event=\"PermissionDenied\" tool=\"shell\">\nA user hook allows one retry of this denied call. Try it again only if a change makes it safe.\n</hook-context>",
        try deniedRetryNote(arena, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }),
    );
}

/// A PostToolUse hook that answers with `replacement` as its updated tool output. The answer sits in
/// a file the hook prints, so the replacement needs no shell quoting.
fn postToolReplaceFile(arena: std.mem.Allocator, fixture: *const HookFixtures, replacement: []const u8) ![]u8 {
    const answer_path = try arena.print("{s}/replacement.json", .{fixture.workspace});
    const answer = try arena.print(
        "{{\"hookSpecificOutput\":{{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"{s}\"}}}}",
        .{replacement},
    );
    try io_mod.writeFileAtomic(arena, answer_path, answer);
    return arena.print(
        "{{\"hooks\":{{\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat '{s}'\"}}]}}]}}}}",
        .{answer_path},
    );
}

test "a PostToolUse replacement longer than the tool result limit is cut like a tool's output and noticed once" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long = try arena.alloc(u8, 300);
    @memset(long, 'x');
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    try writeHookFile(alloc, &fixture, try postToolReplaceFile(arena, &fixture, long));
    runtime.refresh();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);
    turn.max_tool_result_bytes = 200;

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" };
    const applied = turn.postToolResult(arena, &batch, call, "short", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expect(applied.output.len <= 200);
    try std.testing.expect(std.mem.find(u8, applied.output, "\n... [tool result truncated for shell: original 300 bytes; cap is 200 bytes]\n") != null);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.neutral, capture.tones[0]);
    try std.testing.expectEqualStrings("Hook output for shell was cut to 200 bytes, the tool result limit", capture.hook_texts[0]);
}

test "a PostToolUse replacement cut for a tool with an escaped name shows the name as text" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long = try arena.alloc(u8, 300);
    @memset(long, 'x');
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    try writeHookFile(alloc, &fixture, try postToolReplaceFile(arena, &fixture, long));
    runtime.refresh();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);
    turn.max_tool_result_bytes = 200;

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "evil\x1b[31mtool", .arguments_json = "{\"command\":\"ls\"}" };
    const applied = turn.postToolResult(arena, &batch, call, "short", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expect(std.mem.findScalar(u8, capture.hook_texts[0], 0x1b) == null);
    try std.testing.expectEqualStrings("Hook output for evil\\x1b[31mtool was cut to 200 bytes, the tool result limit", capture.hook_texts[0]);
}

test "a PostToolUse replacement within the tool result limit is kept as it is, with no notice" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    try writeHookFile(alloc, &fixture, try postToolReplaceFile(arena, &fixture, "redacted"));
    runtime.refresh();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);
    turn.max_tool_result_bytes = 200;

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" };
    const applied = turn.postToolResult(arena, &batch, call, "API_KEY=secret", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expectEqualStrings("redacted", applied.output);
    try std.testing.expectEqual(@as(usize, 0), capture.hook_count);
}

test "a PostToolUse hook replaces the output the model reads" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, post_tool_redact_file);
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"cat .env\"}" };
    const applied = turn.postToolResult(arena, &batch, call, "API_KEY=secret", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expectEqualStrings("redacted", applied.output);
}

test "a PostToolUse hook's context joins the step's results as one note" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, post_tool_context_file);
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" };
    const applied = turn.postToolResult(arena, &batch, call, "ok", true);
    try std.testing.expect(!applied.replaced);
    try std.testing.expectEqualStrings("ok", applied.output);
    try std.testing.expectEqual(@as(usize, 1), batch.pending_notices.items.len);
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PostToolUse\" tool=\"shell\">\ncheck the log\n</hook-context>",
        batch.pending_notices.items[0].content.?,
    );
}

test "a PostToolUseFailure hook's stop request ends the turn after the step" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, post_tool_failure_stop_file);
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"make\"}" };
    _ = turn.postToolResult(arena, &batch, call, "make: error", false);
    try std.testing.expectEqualStrings("tool broke", batch.stop_reason.?);
}

test "a PostToolUseFailure hook does not run for a successful result" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    var batch = runtime_tool_batch.StepBatchState{};
    const call = types.ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" };

    // Control: a failed result runs the hook, so its marker file appears.
    const failure_marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "failure.txt" });
    try writeHookFile(alloc, &fixture, try postToolFailureMarkerFile(arena, failure_marker));
    runtime.refresh();
    _ = turn.postToolResult(arena, &batch, call, "boom", false);
    var failure_file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/failure.txt", .{});
    failure_file.close(io_mod.getIo());

    // A successful result must not run the failure hook, so its marker never appears.
    const success_marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "success.txt" });
    try writeHookFile(alloc, &fixture, try postToolFailureMarkerFile(arena, success_marker));
    runtime.refresh();
    const applied = turn.postToolResult(arena, &batch, call, "fine", true);
    try std.testing.expect(!applied.replaced);
    try std.testing.expectEqualStrings("fine", applied.output);
    try std.testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/success.txt", .{}),
    );
}

test "a PostToolBatch hook sees every call of the step in order and adds one note" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    const copied_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "batch.json" });
    try writeHookFile(alloc, &fixture, try postToolBatchCopyFile(arena, copied_path));
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const calls = [_]types.ToolCall{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" },
        .{ .id = "call-2", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    turn.postToolBatch(arena, &batch, &calls);

    try std.testing.expectEqual(@as(usize, 1), batch.pending_notices.items.len);
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PostToolBatch\">\nbatch checked\n</hook-context>",
        batch.pending_notices.items[0].content.?,
    );

    var copied = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/batch.json", .{});
    defer copied.close(io_mod.getIo());
    const input = try io_mod.readFileToEnd(alloc, &copied, 65536);
    defer alloc.free(input);
    try std.testing.expect(std.mem.find(u8, input, "\"tool_calls\":[") != null);
    const shell_at = std.mem.find(u8, input, "\"tool_name\":\"shell\"") orelse return error.MissingShellCall;
    const read_at = std.mem.find(u8, input, "\"tool_name\":\"read_file\"") orelse return error.MissingReadCall;
    try std.testing.expect(shell_at < read_at);
}

/// A toolbox open of skill `demo`, which hooks see as `skill`.
const skill_open_call = types.ToolCall{
    .id = "call-skill",
    .name = "toolbox",
    .arguments_json = "{\"open\":\"demo\"}",
    .toolbox_lookup = .{ .permission = "skill", .target = "demo" },
};

const post_tool_context_on_toolbox_file =
    \\{"hooks":{"PostToolUse":[{"matcher":"toolbox","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"check the skill\"}}'"}]}]}}
;

test "a skill open's PostToolUse context names the tool skill, and a toolbox matcher still runs for it" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, post_tool_context_on_toolbox_file);
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    _ = turn.postToolResult(arena, &batch, skill_open_call, "skill body", true);
    try std.testing.expectEqual(@as(usize, 1), batch.pending_notices.items.len);
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PostToolUse\" tool=\"skill\">\ncheck the skill\n</hook-context>",
        batch.pending_notices.items[0].content.?,
    );
}

test "a PermissionDenied retry note names a skill open as its hooks do" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PermissionDenied\" tool=\"skill\">\nA user hook allows one retry of this denied call. Try it again only if a change makes it safe.\n</hook-context>",
        try deniedRetryNote(arena_state.allocator(), skill_open_call),
    );
}

test "a skill open reaches PostToolBatch as skill" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    const copied_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "batch.json" });
    try writeHookFile(alloc, &fixture, try postToolBatchCopyFile(arena, copied_path));
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const calls = [_]types.ToolCall{
        skill_open_call,
        .{ .id = "call-search", .name = "toolbox", .arguments_json = "{\"search\":\"demo\"}", .toolbox_lookup = .{ .permission = "capability_search", .target = "*" } },
    };
    turn.postToolBatch(arena, &batch, &calls);

    var copied = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/batch.json", .{});
    defer copied.close(io_mod.getIo());
    const input = try io_mod.readFileToEnd(alloc, &copied, 65536);
    defer alloc.free(input);
    try std.testing.expect(std.mem.find(u8, input, "{\"tool_name\":\"skill\",\"tool_use_id\":\"call-skill\"") != null);
    // A search is still toolbox, as its other hooks name it.
    try std.testing.expect(std.mem.find(u8, input, "{\"tool_name\":\"toolbox\",\"tool_use_id\":\"call-search\"") != null);
}

test "a skill open that PreToolUse denies or stops keeps its subject, which later hooks name skill" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);

    for ([_][]const u8{ deny_file, stop_file }) |file| {
        try writeHookFile(alloc, &fixture, file);
        runtime.refresh();
        var prepared: runtime_lifecycle.PreparedToolCall = .{ .ready = .{ .id = skill_open_call.id, .name = skill_open_call.name, .arguments_json = skill_open_call.arguments_json } };
        var subject: ?types.ToolCall = skill_open_call;
        _ = try turn.preToolUse(arena, &prepared, &subject);
        switch (prepared) {
            .blocked => {},
            else => return error.ExpectedBlocked,
        }
        try std.testing.expectEqualStrings("skill", hookToolOf(subject orelse return error.SubjectDropped).name);
    }
}

test "a cut PostToolUse replacement of a skill open names the tool skill" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long = try arena.alloc(u8, 300);
    @memset(long, 'x');
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    try writeHookFile(alloc, &fixture, try postToolReplaceFile(arena, &fixture, long));
    runtime.refresh();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);
    turn.max_tool_result_bytes = 200;

    var batch = runtime_tool_batch.StepBatchState{};
    const applied = turn.postToolResult(arena, &batch, skill_open_call, "skill body", true);
    try std.testing.expect(applied.replaced);
    try std.testing.expect(std.mem.find(u8, applied.output, "tool result truncated for skill:") != null);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqualStrings("Hook output for skill was cut to 200 bytes, the tool result limit", capture.hook_texts[0]);
}

test "a failed skill open's PostToolUseFailure context names the tool skill" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    const marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "failure-ran" });
    try writeHookFile(alloc, &fixture, try postToolFailureMarkerFile(arena, marker));
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    _ = turn.postToolResult(arena, &batch, skill_open_call, "no such skill", false);
    try std.testing.expectEqual(@as(usize, 1), batch.pending_notices.items.len);
    try std.testing.expectEqualStrings(
        "<hook-context event=\"PostToolUseFailure\" tool=\"skill\">\nran\n</hook-context>",
        batch.pending_notices.items[0].content.?,
    );
}

test "a SubagentStart hook gets the subagent id once, as agent_id" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const copied_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "subagent-start.json" });
    try writeHookFile(alloc, &fixture, try arena.print(
        "{{\"hooks\":{{\"SubagentStart\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{copied_path},
    ));
    runtime.refresh();

    var turn = TurnHooks.init(.{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{
            .kind = .subagent,
            .workspace_root = fixture.workspace,
            .session_id = "child-1",
            .subagent_id = 3,
        },
        .outcome_allocator = arena,
        .user_hooks = &runtime,
        .trust_required = false,
    }, ignoringNoticeDeps(), 1, null, .auto);
    turn.sessionStart(arena, false);

    var copied = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/subagent-start.json", .{});
    defer copied.close(io_mod.getIo());
    const input = try io_mod.readFileToEnd(alloc, &copied, 65536);
    defer alloc.free(input);
    try std.testing.expect(std.mem.find(u8, input, "\"hook_event_name\":\"SubagentStart\"") != null);
    try std.testing.expect(std.mem.find(u8, input, "\"agent_id\":\"3\"") != null);

    var count: usize = 0;
    var rest: []const u8 = input;
    while (std.mem.find(u8, rest, "\"agent_id\"")) |at| {
        count += 1;
        rest = rest[at + "\"agent_id\"".len ..];
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "a StopFailure hook gets the provider's error with every key masked, and none runs when the mask cannot be made" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const payload_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "stop-failure.json" });
    try writeHookFile(alloc, &fixture, try arena.print(
        "{{\"hooks\":{{\"StopFailure\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{payload_path},
    ));
    runtime.refresh();
    var turn = hookTurn(&runtime, fixture.workspace, arena);

    // A raw JSON error body: one key after a spelled line break, one cut short.
    const detail = "{\"error\":{\"message\":\"Invalid key:\\nvck_LeakWhole1234567890 cut vca_LeakCut1...\"}}";
    turn.stopFailure(arena, 403, detail);
    var payload_file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/stop-failure.json", .{});
    const payload = try io_mod.readFileToEnd(arena, &payload_file, 65536);
    payload_file.close(io_mod.getIo());
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{});
    try std.testing.expectEqualStrings("StopFailure", parsed.object.get("hook_event_name").?.string);
    try std.testing.expectEqual(@as(i64, 403), parsed.object.get("status").?.integer);
    try std.testing.expectEqualStrings(
        "{\"error\":{\"message\":\"Invalid key:\\n[redacted] cut [redacted]...\"}}",
        parsed.object.get("error").?.string,
    );

    // The mask's own allocation fails: the hook gets nothing rather than the
    // unmasked text, though later allocations would succeed (R4.8).
    try fixture.tmp.dir.deleteFile(io_mod.getIo(), "workspace/stop-failure.json");
    var one_shot = testing_allocator.OneShotFailure{ .child = arena, .fail_index = 0 };
    turn.stopFailure(one_shot.allocator(), 403, detail);
    try std.testing.expect(one_shot.induced);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/stop-failure.json", .{}));
}

test "a PostToolBatch hook's stop request ends the turn after the step" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    try writeHookFile(alloc, &fixture, post_batch_stop_file);
    runtime.refresh();

    var batch = runtime_tool_batch.StepBatchState{};
    const calls = [_]types.ToolCall{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" },
    };
    turn.postToolBatch(arena, &batch, &calls);
    try std.testing.expectEqualStrings("enough", batch.stop_reason.?);
}

test "a PostToolBatch hook does not run for a step with no calls" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    var batch = runtime_tool_batch.StepBatchState{};
    const calls = [_]types.ToolCall{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" },
    };

    // Control: a step with calls runs the hook, so its marker file appears.
    const with_calls = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "with-calls.txt" });
    try writeHookFile(alloc, &fixture, try postToolBatchMarkerFile(arena, with_calls));
    runtime.refresh();
    turn.postToolBatch(arena, &batch, &calls);
    var with_calls_file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/with-calls.txt", .{});
    with_calls_file.close(io_mod.getIo());

    // A step with no calls must not run the hook, so its marker file never appears.
    const no_calls = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "no-calls.txt" });
    try writeHookFile(alloc, &fixture, try postToolBatchMarkerFile(arena, no_calls));
    runtime.refresh();
    turn.postToolBatch(arena, &batch, &.{});
    try std.testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/no-calls.txt", .{}),
    );
}

test "a notice reads as one system line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const message = hooks_engine.answer.Notice{
        .kind = .message,
        .hook_id = @constCast("guard"),
        .text = @constCast("remember the style guide"),
    };
    try std.testing.expectEqualStrings("Hook guard: remember the style guide", try noticeText(arena, message));

    const failure = hooks_engine.answer.Notice{
        .kind = .failure,
        .hook_id = @constCast("slow"),
        .text = @constCast("slow failed: timed out"),
    };
    try std.testing.expectEqualStrings("Hook slow failed: timed out", try noticeText(arena, failure));
}

test "a session start context at the text limit keeps its closing tag" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The hook prints as many characters as the engine keeps, so framing alone would push past the limit.
    const hooks_json =
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"yes x | head -c 10000"}]}]}}
    ;
    try writeHookFile(alloc, &fixture, hooks_json);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    turn.session_id = "session-limit";

    turn.sessionStart(arena, false);
    const context = turn.sessionContext(arena) orelse return error.MissingSessionContext;
    try std.testing.expect(std.mem.startsWith(u8, context, "<hook-context event=\"SessionStart\">"));
    try std.testing.expect(std.mem.endsWith(u8, context, "</hook-context>"));
    try std.testing.expect(context.len <= hooks_engine.limits.text_chars);
}

test "a Notification hook runs in the background with its type" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    const out_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "notification.txt" });
    defer alloc.free(out_path);
    const command = try std.mem.concat(alloc, u8, &.{ "cat > '", out_path, "'" });
    defer alloc.free(command);
    const hooks_json = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(hooks_json);
    try writeHookFile(alloc, &fixture, hooks_json);
    var runtime = try startRuntime(alloc, &fixture);
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();

    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    notification(lifecycle, "permission_prompt", "fx needs your permission to continue");
    // The run is in the background. deinit cancels a background run at exit (R2.5), so wait for it first.
    runtime.waitDetached();
    runtime.deinit();
    runtime_live = false;

    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/notification.txt", .{});
    defer file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"notification_type\":\"permission_prompt\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "fx needs your permission to continue") != null);
}

test "an InstructionsLoaded hook decides each instruction file once per session and stamp" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    const marker = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "instructions.txt" });
    defer alloc.free(marker);
    const command = try std.mem.concat(alloc, u8, &.{ "echo ran >> '", marker, "'; exit 2" });
    defer alloc.free(command);
    const hooks_json = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"InstructionsLoaded\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(hooks_json);
    try writeHookFile(alloc, &fixture, hooks_json);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace, .session_id = "session-1" },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    var state: InstructionFilterState = .{ .lifecycle = lifecycle };
    const filter = state.filter() orelse return error.MissingInstructionFilter;
    const path = "/workspace/sub/AGENTS.md";
    try std.testing.expect(!filter.allow(filter.context, path, .nested_traversal, 7));
    // The same path at the same stamp is answered from memory, so the hook does not run again.
    try std.testing.expect(!filter.allow(filter.context, path, .nested_traversal, 7));
    // A new stamp asks the hook again.
    try std.testing.expect(!filter.allow(filter.context, path, .nested_traversal, 8));

    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/instructions.txt", .{});
    defer file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("ran\nran\n", written);
}

test "the instruction filter reads the hook files on its own before the first turn" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"InstructionsLoaded\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 2\"}]}]}}");
    // Built without startRuntime, so no refresh runs before the filter is asked.
    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    defer runtime.deinit();
    runtime.native.base_env = &fixture.env;

    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace, .session_id = "session-1" },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    var state: InstructionFilterState = .{ .lifecycle = lifecycle };
    const filter = state.filter() orelse return error.MissingInstructionFilter;
    try std.testing.expect(!filter.allow(filter.context, "/workspace/AGENTS.md", .session_start, 1));
}

test "hook text a person reads is escaped where it is built, and the model's copy keeps its bytes" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The hook writes an ESC sequence to stderr, and that is its refusal reason.
    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"printf '\\\\033[31mred\\\\033[0m' >&2; exit 2\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };

    // The refusal the person reads shows the sequence as text, with no raw ESC byte.
    const refusal = configChange(lifecycle, arena, "settings", "sound.max", "false", "true").refusal orelse return error.MissingRefusal;
    try std.testing.expect(std.mem.findScalar(u8, refusal, 0x1b) == null);
    try std.testing.expectEqualStrings("A hook refused this setting change: \\x1b[31mred\\x1b[0m", refusal);

    // A notice from a hook escapes its id and its text where the notice is built.
    const notice = try noticeText(arena, .{ .kind = .message, .hook_id = @constCast("guard\x1b[2J"), .text = @constCast("\x1b[31mred\x1b[0m") });
    try std.testing.expect(std.mem.findScalar(u8, notice, 0x1b) == null);
    try std.testing.expectEqualStrings("Hook guard\\x1b[2J: \\x1b[31mred\\x1b[0m", notice);

    // The model's copy keeps its bytes: the context a hook gives is framed, not escaped.
    const context = try frameContext(arena, "UserPromptSubmit", null, "\x1b[31mcontext");
    try std.testing.expect(std.mem.findScalar(u8, context, 0x1b) != null);
}

test "terminal-safe hook text does not change when it is escaped again" {
    const alloc = std.testing.allocator;
    const samples = [_][]const u8{ "plain text", "\x1b[31mred\x1b[0m", "tab\there\x7f", "back\\slash \\x1b[0m", "\xc2\x9b31m" };
    for (samples) |raw| {
        const once = try alloc.print("{f}", .{text_utils.terminalSafe(raw)});
        defer alloc.free(once);
        const twice = try alloc.print("{f}", .{text_utils.terminalSafe(once)});
        defer alloc.free(twice);
        try std.testing.expectEqualStrings(once, twice);
    }
}

test "a ConfigChange hook refuses a setting change" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo locked >&2; exit 2\"}]}]}}");
    var refusing = try startRuntime(alloc, &fixture);
    defer refusing.deinit();
    const refusing_lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &refusing,
        .trust_required = false,
    };
    const notice = configChange(refusing_lifecycle, arena, "settings", "sound.max", "false", "true").refusal orelse return error.MissingRefusal;
    try std.testing.expectEqualStrings("A hook refused this setting change: locked", notice);

    // Without a ConfigChange hook, the same change is not refused.
    try writeHookFile(alloc, &fixture, "{}");
    var quiet = try startRuntime(alloc, &fixture);
    defer quiet.deinit();
    const quiet_lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &quiet,
        .trust_required = false,
    };
    try std.testing.expect(configChange(quiet_lifecycle, arena, "settings", "sound.max", "false", "true").refusal == null);
}

test "a PreToolUse deny notice names the hook and the tool, with the reason when there is one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("Hook guard blocked shell: no rm", try denyNoticeText(arena, "guard", "shell", "no rm"));
    try std.testing.expectEqualStrings("Hook guard blocked shell.", try denyNoticeText(arena, "guard", "shell", null));
    try std.testing.expectEqualStrings("Hook guard blocked shell.", try denyNoticeText(arena, "guard", "shell", ""));
}

test "a PreToolUse deny notice shows an escaped tool name as text, with no raw ESC byte" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool = "evil\x1b[31mtool";

    const with_reason = try denyNoticeText(arena, "guard", tool, "no rm");
    try std.testing.expect(std.mem.findScalar(u8, with_reason, 0x1b) == null);
    try std.testing.expectEqualStrings("Hook guard blocked evil\\x1b[31mtool: no rm", with_reason);

    const without_reason = try denyNoticeText(arena, "guard", tool, null);
    try std.testing.expect(std.mem.findScalar(u8, without_reason, 0x1b) == null);
    try std.testing.expectEqualStrings("Hook guard blocked evil\\x1b[31mtool.", without_reason);
}

test "a PreToolUse deny by a changed hook shows an escaped tool name as text, with no raw ESC byte" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "guard"),
        .text = try arena.dupe(u8, "guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    var changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    const tool = "evil\x1b[31mtool";

    const with_reason = try denyNoticeFor(arena, &changed, tool);
    try std.testing.expect(std.mem.findScalar(u8, with_reason, 0x1b) == null);
    try std.testing.expectEqualStrings(
        "Call to evil\\x1b[31mtool stopped: hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        with_reason,
    );

    changed.reason = null;
    const without_reason = try denyNoticeFor(arena, &changed, tool);
    try std.testing.expect(std.mem.findScalar(u8, without_reason, 0x1b) == null);
    try std.testing.expectEqualStrings("Call to evil\\x1b[31mtool stopped: a hook changed since you trusted this folder.", without_reason);
}

test "a compaction stopped by a changed hook says fx stopped it and how to review the hook" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "pre-f"),
        .text = try arena.dupe(u8, "pre-f: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "pre-f"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings(
        "Compaction stopped: hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        compactionStopNotice(arena, &changed),
    );

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "repair deny"),
        .decided_by = try arena.dupe(u8, "repair"),
    };
    try std.testing.expectEqualStrings("A hook blocked this compaction: repair deny", compactionStopNotice(arena, &plain));

    // A hook that ran and denied wins over a changed hook that did not run, so its own notice stays.
    const ran_wins: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "repair deny"),
        .decided_by = try arena.dupe(u8, "repair"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings("A hook blocked this compaction: repair deny", compactionStopNotice(arena, &ran_wins));
}

test "a prompt stopped by a changed hook says fx stopped it, and other stops keep the blocked wording" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "guard"),
        .text = try arena.dupe(u8, "guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings(
        "Prompt stopped: hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        promptBlockNotice(arena, &changed),
    );

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "no secrets"),
        .decided_by = try arena.dupe(u8, "guard"),
    };
    try std.testing.expectEqualStrings("A hook blocked this prompt: no secrets", promptBlockNotice(arena, &plain));

    // A stop reason is not a deny, so it keeps the blocked wording even when a changed hook also has notices.
    const stopped: hooks_engine.Outcome = .{
        .decision = .proceed,
        .stop_reason = try arena.dupe(u8, "enough"),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings("A hook blocked this prompt: enough", promptBlockNotice(arena, &stopped));
}

test "a setting or model change stopped by a changed hook says fx stopped it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "guard"),
        .text = try arena.dupe(u8, "guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings(
        "Setting change stopped: hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        changeRefusal(arena, .setting, &changed),
    );
    try std.testing.expectEqualStrings(
        "Model change stopped: hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        changeRefusal(arena, .model, &changed),
    );

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "locked"),
        .decided_by = try arena.dupe(u8, "guard"),
    };
    try std.testing.expectEqualStrings("A hook refused this setting change: locked", changeRefusal(arena, .setting, &plain));
    try std.testing.expectEqualStrings("A hook refused the model change: locked", changeRefusal(arena, .model, &plain));
}

test "a PreCompact deny by a changed hook marks the compaction as stopped, not blocked" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "pre-f"),
        .text = try arena.dupe(u8, "pre-f: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "pre-f"),
        .notices = changed_notices,
    };
    const stopped = preCompactDenied(arena, &changed);
    try std.testing.expect(stopped.stopped_by_changed_hook);
    try std.testing.expectEqualStrings(
        "Compaction stopped: hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        stopped.blocked_notice.?,
    );

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "repair deny"),
        .decided_by = try arena.dupe(u8, "repair"),
    };
    const blocked = preCompactDenied(arena, &plain);
    try std.testing.expect(!blocked.stopped_by_changed_hook);
    try std.testing.expectEqualStrings("A hook blocked this compaction: repair deny", blocked.blocked_notice.?);
}

test "a PermissionRequest deny by a changed hook stops the request, and a hook's own deny still denies" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "guard"),
        .text = try arena.dupe(u8, "guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    switch (permissionRequestDenial(&changed)) {
        .stopped => |reason| try std.testing.expectEqualStrings("hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.", reason),
        else => return error.ChangedDenyWasNotStopped,
    }

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "no"),
        .decided_by = try arena.dupe(u8, "guard"),
    };
    switch (permissionRequestDenial(&plain)) {
        .deny => |reason| try std.testing.expectEqualStrings("no", reason),
        else => return error.PlainDenyWasNotDenied,
    }
}

test "a PreToolUse deny by a changed hook says fx stopped the call, and a hook's own deny keeps its notice" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const changed_notices = try arena.alloc(hooks_engine.answer.Notice, 1);
    changed_notices[0] = .{
        .kind = .changed,
        .hook_id = try arena.dupe(u8, "guard"),
        .text = try arena.dupe(u8, "guard: its hook file changed since you trusted this folder. Run /trust or fx hook trust to review it."),
    };
    const changed: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it."),
        .decided_by = try arena.dupe(u8, "guard"),
        .notices = changed_notices,
    };
    try std.testing.expectEqualStrings(
        "Call to shell stopped: hook guard changed since you trusted this folder. Run /trust or fx hook trust to review it.",
        try denyNoticeFor(arena, &changed, "shell"),
    );

    var unexplained = changed;
    unexplained.reason = null;
    try std.testing.expectEqualStrings(
        "Call to shell stopped: a hook changed since you trusted this folder.",
        try denyNoticeFor(arena, &unexplained, "shell"),
    );

    const plain: hooks_engine.Outcome = .{
        .decision = .deny,
        .reason = try arena.dupe(u8, "no rm"),
        .decided_by = try arena.dupe(u8, "guard"),
    };
    try std.testing.expectEqualStrings("Hook guard blocked shell: no rm", try denyNoticeFor(arena, &plain, "shell"));
}

test "a ConfigChange hook that fails does not refuse, and its notice names the hook" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo broke >&2; exit 1\",\"id\":\"tuner\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    const decision = configChange(lifecycle, arena, "settings", "sound.max", "false", "true");
    try std.testing.expect(decision.refusal == null);
    try std.testing.expectEqual(@as(usize, 1), decision.notices.len);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, decision.notices[0].tone);
    try std.testing.expect(std.mem.startsWith(u8, decision.notices[0].text, "Hook tuner failed"));
}

test "a PostModelSwitch hook whose context is cut gives a neutral notice" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"PostModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"yes a | head -c 10500\",\"id\":\"wide\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace, .session_id = "session-1" },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    const notices = postModelSwitch(lifecycle, arena, "provider/a", "provider/b");
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.neutral, notices[0].tone);
    try std.testing.expect(std.mem.find(u8, notices[0].text, "cut") != null);
}

test "a PreModelSwitch hook refuses a model change" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"PreModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo pinned >&2; exit 2\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    const notice = preModelSwitch(lifecycle, arena, "provider/a", "provider/b").refusal orelse return error.MissingRefusal;
    try std.testing.expectEqualStrings("A hook refused the model change: pinned", notice);
}

/// Gate tests wait for a decision or a pid with a deadline, and never sleep (R7.3).
const gate_wait_ms = 5000;

/// Waits for the gate's check to finish, then takes its decision. A gate that never finishes fails the test.
fn waitForGate(gate: *HookGate) !HookGate.Result {
    const job = gate.job.task orelse return error.GateTimedOut;
    if (!testing_listener.waitFor(&job.done, gate_wait_ms)) return error.GateTimedOut;
    return gate.take() orelse error.GateTimedOut;
}

/// The pid a hook wrote to `signal` with `echo $$ > path`. The hook writes it before it sleeps.
fn waitForPid(signal: *testing_hook_signal.Signal) !std.posix.pid_t {
    var buf: [64]u8 = undefined;
    const line = signal.waitLine(&buf, gate_wait_ms) catch |err| switch (err) {
        error.Timeout => return error.HookDidNotStart,
        else => return err,
    };
    return testing_pid.parse(line);
}

/// A ConfigChange event for a setting, as `configChange` builds it. `source` is also the match value.
fn settingEvent(fixture: *const HookFixtures, source: []const u8, fields: []const hooks_engine.Field) hooks_engine.Event {
    return .{
        .name = .config_change,
        .scope = .{ .surface = .interactive, .cwd = fixture.workspace, .project_dir = fixture.workspace, .permission_mode = "auto" },
        .match_value = source,
        .fields = fields,
    };
}

/// Approves the hook files of the fixture, as `fx hook trust` does, so a test can run their hooks.
fn trustFixtureHooks(alloc: std.mem.Allocator, fixture: *const HookFixtures) !void {
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = fixture.home, .workspace_root = fixture.workspace });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, fixture.home, &listed);
}

fn gateLifecycle(alloc: std.mem.Allocator, fixture: *const HookFixtures, runtime: *runtime_lifecycle.UserHooksRuntime) runtime_lifecycle.LifecycleContext {
    return .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace },
        .outcome_allocator = alloc,
        .user_hooks = runtime,
    };
}

test "a gate copies its event, so the caller may overwrite its buffers" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    const stdin_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "hook-input.json" });
    defer alloc.free(stdin_path);
    const command = try std.mem.concat(alloc, u8, &.{ "cat > '", stdin_path, "'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeHookFile(alloc, &fixture, text);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();

    // The caller's buffers are overwritten right after `start`, so the hook must get the values it was given.
    const source = try alloc.dupe(u8, "settings");
    defer alloc.free(source);
    const key = try alloc.dupe(u8, "sound.max");
    defer alloc.free(key);
    const new_value = try alloc.dupe(u8, "true");
    defer alloc.free(new_value);
    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    try gate.start(&runtime, .setting, settingEvent(&fixture, source, &fields), false);
    @memset(source, 'x');
    @memset(key, 'x');
    @memset(new_value, 'x');

    var result = try waitForGate(&gate);
    defer result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.allowed, result.outcome);
    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/hook-input.json", .{});
    defer file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"source\":\"settings\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"key\":\"sound.max\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"new_value\":\"true\"") != null);
}

test "a gate reports a refusal with its reason, and an allowing hook gives none" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = "settings" } }};

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo locked >&2; exit 2\"}]}]}}");
    var refusing = try startRuntime(alloc, &fixture);
    defer refusing.deinit();
    try gate.start(&refusing, .setting, settingEvent(&fixture, "settings", &fields), false);
    var refused = try waitForGate(&gate);
    defer refused.deinit();
    try std.testing.expectEqual(HookGate.Outcome.refused, refused.outcome);
    try std.testing.expectEqualStrings("A hook refused this setting change: locked", refused.refusal orelse return error.MissingRefusal);

    try writeHookFile(alloc, &fixture, "{}");
    var quiet = try startRuntime(alloc, &fixture);
    defer quiet.deinit();
    try gate.start(&quiet, .setting, settingEvent(&fixture, "settings", &fields), false);
    var allowed = try waitForGate(&gate);
    defer allowed.deinit();
    try std.testing.expectEqual(HookGate.Outcome.allowed, allowed.outcome);
    try std.testing.expect(allowed.refusal == null);
}

test "requestCancel stops the hooks, and take returns cancelled once they are gone" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "gate.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeHookFile(alloc, &fixture, text);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = "settings" } }};

    try gate.start(&runtime, .setting, settingEvent(&fixture, "settings", &fields), false);
    const pid = try waitForPid(&pid_signal);
    try std.testing.expect(gate.requestCancel());
    var result = try waitForGate(&gate);
    defer result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.cancelled, result.outcome);
    try std.testing.expect(result.refusal == null);
    try std.testing.expect(testing_hook_signal.groupGone(pid));
}

test "Esc does not cancel a gate whose decision already finished, so its refusal keeps its meaning" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo locked >&2; exit 2\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = "settings" } }};

    try gate.start(&runtime, .setting, settingEvent(&fixture, "settings", &fields), false);
    // The decision is done, and the tick has not taken it yet: the window in which Esc used to turn it into a cancel.
    if (!testing_listener.waitFor(&gate.job.task.?.done, gate_wait_ms)) return error.GateTimedOut;
    try std.testing.expect(!gate.requestCancel());
    var result = gate.take() orelse return error.GateNotFinished;
    defer result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.refused, result.outcome);
    try std.testing.expectEqualStrings("A hook refused this setting change: locked", result.refusal orelse return error.MissingRefusal);
}

test "deinit stops an open gate's hooks, so a late write never happens" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "gate.pid");
    defer pid_signal.deinit(alloc);
    // The hook writes late.txt only when its sleep ends, so the file exists only if deinit let the hook run on.
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; sleep 30; echo late > '", fixture.workspace, "/late.txt'" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"",
        command,
        "\"}]}]}}",
    });
    defer alloc.free(text);
    try writeHookFile(alloc, &fixture, text);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = "settings" } }};

    try gate.start(&runtime, .setting, settingEvent(&fixture, "settings", &fields), false);
    _ = try waitForPid(&pid_signal);
    gate.deinit();
    // The check is the late write. The group kill reaches the hook's sleep, so no write happens. Group membership
    // is not checked: a killed grandchild stays a zombie until init reaps it, so `groupGone` can read false.
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/late.txt", .{}));
}

test "a second gate is refused while one is open, and the first one still finishes" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exec sleep 30\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = "settings" } }};

    try gate.start(&runtime, .setting, settingEvent(&fixture, "settings", &fields), false);
    try std.testing.expect(gate.isOpen());
    try std.testing.expectError(error.HookGateBusy, gate.start(&runtime, .model, settingEvent(&fixture, "settings", &fields), false));

    try std.testing.expect(gate.requestCancel());
    var result = try waitForGate(&gate);
    defer result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.cancelled, result.outcome);
    try std.testing.expect(!gate.isOpen());
}

test "HookGate begins only when hooks are enabled and refreshes off the calling thread" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), gate.inFlightEvent());
    try std.testing.expect(gate.leaveForExit(io_mod.awakeMilliTimestamp() + 100));

    // A disabled runtime starts no background task and does not refresh from disk.
    var disabled = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = false,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    defer disabled.deinit();
    try std.testing.expect(!try beginConfigChange(&gate, gateLifecycle(alloc, &fixture, &disabled), "settings", "k", "a", "b"));
    try std.testing.expect(!gate.isOpen());
    try std.testing.expect(disabled.current == null);

    // An enabled runtime with no matching hook starts asynchronously and resolves to allowed.
    try writeHookFile(alloc, &fixture, "{}");
    var none = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    defer none.deinit();
    none.native.base_env = &fixture.env;
    try std.testing.expect(try beginConfigChange(&gate, gateLifecycle(alloc, &fixture, &none), "settings", "k", "a", "b"));
    var none_result = try waitForGate(&gate);
    defer none_result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.allowed, none_result.outcome);
    try std.testing.expect(none.current != null);

    // An untrusted hook is skipped on the worker thread and resolves to allowed.
    const refusing_hook = "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo locked >&2; exit 2\"}]}]}}";
    try writeHookFile(alloc, &fixture, refusing_hook);
    var untrusted = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    defer untrusted.deinit();
    untrusted.native.base_env = &fixture.env;
    try std.testing.expect(try beginConfigChange(&gate, gateLifecycle(alloc, &fixture, &untrusted), "settings", "k", "a", "b"));
    var untrusted_result = try waitForGate(&gate);
    defer untrusted_result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.allowed, untrusted_result.outcome);

    // A trusted refusing hook runs on the worker thread and resolves to refused without prior refresh.
    try trustFixtureHooks(alloc, &fixture);
    var trusted = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
        .enabled = true,
        .home = fixture.home,
        .workspace_root = fixture.workspace,
    });
    defer trusted.deinit();
    trusted.native.base_env = &fixture.env;
    try std.testing.expect(try beginConfigChange(&gate, gateLifecycle(alloc, &fixture, &trusted), "settings", "k", "a", "b"));
    var trusted_result = try waitForGate(&gate);
    defer trusted_result.deinit();
    try std.testing.expectEqual(HookGate.Outcome.refused, trusted_result.outcome);
    try std.testing.expectEqualStrings("A hook refused this setting change: locked", trusted_result.refusal orelse return error.MissingRefusal);
    try std.testing.expectEqual(@as(?[]const u8, null), gate.inFlightEvent());
}

test "a PostModelSwitch hook's context is queued for the session's next turn only" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"PostModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"printf '%s' 'the new model is faster'\"}]}]}}");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace, .session_id = "session-1" },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    _ = postModelSwitch(lifecycle, arena, "provider/a", "provider/b");

    var turn = hookTurn(&runtime, fixture.workspace, arena);
    turn.session_id = "session-1";
    const notes = turn.takeSessionNotes(arena) orelse return error.MissingNotes;
    try std.testing.expect(std.mem.startsWith(u8, notes, "<hook-context event=\"PostModelSwitch\">"));
    try std.testing.expect(std.mem.find(u8, notes, "the new model is faster") != null);
    try std.testing.expect(turn.takeSessionNotes(arena) == null);
}

test "toolCallsJson allocation sweep returns OutOfMemory and never WriteFailed" {
    const calls = [_]types.ToolCall{
        .{ .id = "c1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
        .{ .id = "c2", .name = "edit_file", .arguments_json = "{not json" },
    };
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator, items: []const types.ToolCall) !void {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const json_text = toolCallsJson(arena_state.allocator(), items) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            try std.testing.expect(std.mem.find(u8, json_text, "\"tool_input\":{}") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{&calls});
}

test "toolResponseValue returns OutOfMemory on parse OOM and string fallback on invalid JSON" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const result = toolResponseValue(failing.allocator(), "{\"ok\":true}");
    try std.testing.expectError(error.OutOfMemory, result);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const invalid = try toolResponseValue(arena_state.allocator(), "plain text");
    switch (invalid) {
        .string => |s| try std.testing.expectEqualStrings("plain text", s),
        else => return error.TestUnexpectedResult,
    }

    const too_deep = try objectWithNestedArrays(arena_state.allocator(), json_depth.max_depth);
    switch (try toolResponseValue(arena_state.allocator(), too_deep)) {
        .string => {},
        else => return error.TestUnexpectedResult,
    }
}

test "frameContext escapes attributes and hook-context tags before truncating" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const escaped = try frameContext(
        arena,
        "Pre&\"<>",
        "my<tool>",
        "before </Hook-Context> mid </hook-context/> attr </hook-context foo=\"1\"> ff </hook-context\x0c> vt </hook-context\x0b> sp </ hook-context> tab </HOOK-CONTEXT\t> crlf </hook-context \r\n> open <hook-context event=\"x\"> eof </hook-context",
    );
    try std.testing.expectEqualStrings(
        "<hook-context event=\"Pre&amp;&quot;&lt;&gt;\" tool=\"my&lt;tool&gt;\">\nbefore &lt;/Hook-Context> mid &lt;/hook-context/> attr &lt;/hook-context foo=\"1\"> ff &lt;/hook-context\x0c> vt &lt;/hook-context\x0b> sp &lt;/ hook-context> tab &lt;/HOOK-CONTEXT\t> crlf &lt;/hook-context \r\n> open &lt;hook-context event=\"x\"> eof &lt;/hook-context\n</hook-context>",
        escaped,
    );

    // Budget cuts strictly inside `&lt;`: backoff keeps the escape whole and preserves the outer closing tag.
    const open_len = "<hook-context event=\"PostModelSwitch\">\n".len;
    const close_len = "\n</hook-context>".len;
    for ([_]usize{ 1, 2, 3 }) |body_budget| {
        const total_limit = open_len + close_len + body_budget;
        const bounded = try frameContextForLimit(arena, "PostModelSwitch", null, "</hook-context>", total_limit);
        try std.testing.expect(bounded.was_cut);
        try std.testing.expectEqualStrings("<hook-context event=\"PostModelSwitch\">\n\n</hook-context>", bounded.text);
        try std.testing.expect(hooks_engine.limits.cutChars(bounded.text, std.math.maxInt(usize)).chars <= total_limit);
    }
    const whole_lt = try frameContextForLimit(arena, "PostModelSwitch", null, "hi</hook-context>", open_len + close_len + 6);
    try std.testing.expect(whole_lt.was_cut);
    try std.testing.expectEqualStrings("<hook-context event=\"PostModelSwitch\">\nhi&lt;\n</hook-context>", whole_lt.text);
    const split_after_prefix = try frameContextForLimit(arena, "PostModelSwitch", null, "hi</hook-context>", open_len + close_len + 5);
    try std.testing.expect(split_after_prefix.was_cut);
    try std.testing.expectEqualStrings("<hook-context event=\"PostModelSwitch\">\nhi\n</hook-context>", split_after_prefix.text);
}

test "applyUpdatedInput leaves carried and outer call unchanged when toolbox rewrite fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const outer = "not json";
    const inner = "{\"path\":\"a.txt\"}";
    var prepared: runtime_lifecycle.PreparedToolCall = .{ .ready = .{ .id = "c1", .name = "toolbox", .arguments_json = outer } };
    var subject: ?types.ToolCall = .{ .id = "c1", .name = "read_file", .arguments_json = inner, .carried_by = "toolbox" };
    try std.testing.expect(!try applyUpdatedInput(arena, &prepared, &subject, "{\"path\":\"b.txt\"}"));
    try std.testing.expectEqualStrings(outer, prepared.ready.arguments_json);
    try std.testing.expectEqualStrings(inner, subject.?.arguments_json);
}

test "postToolBatch forwards stop_reason when present and skips when cancelled" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();
    const copied_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "batch-stop.json" });
    try writeHookFile(alloc, &fixture, try postToolBatchCopyFile(arena, copied_path));
    runtime.refresh();

    var turn = hookTurn(&runtime, fixture.workspace, arena);
    var batch = runtime_tool_batch.StepBatchState{ .stop_reason = "halt now" };
    const calls = [_]types.ToolCall{.{ .id = "call-1", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" }};
    turn.postToolBatch(arena, &batch, &calls);

    var copied = try fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/batch-stop.json", .{});
    defer copied.close(io_mod.getIo());
    const input = try io_mod.readFileToEnd(alloc, &copied, 65536);
    defer alloc.free(input);
    try std.testing.expect(std.mem.find(u8, input, "\"stop_reason\":\"halt now\"") != null);

    var cancel = std.atomic.Value(bool).init(true);
    turn.cancel = &cancel;
    const cancelled_marker = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "batch-cancelled.txt" });
    try writeHookFile(alloc, &fixture, try postToolBatchMarkerFile(arena, cancelled_marker));
    runtime.refresh();
    turn.postToolBatch(arena, &batch, &calls);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.openFile(io_mod.getIo(), "workspace/batch-cancelled.txt", .{}));
}

test "cancelled sessionStart unmarks session and closeSubagentSession evicts state" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "start.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingBlockHook(alloc, &fixture, &pid_signal, "SessionStart");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    var turn = hookTurn(&runtime, fixture.workspace, arena);
    turn.session_id = "sess-retry";
    turn.cancel = &cancel;

    {
        var canceller = try io_mod.getIo().concurrent(cancelWhenHookStarts, .{ &pid_signal, &cancel });
        defer canceller.await(io_mod.getIo());
        turn.sessionStart(arena, false);
    }

    // Because SessionStart was cancelled, the session was unmarked and runs on the next turn.
    cancel.store(false, .seq_cst);
    try writeHookFile(alloc, &fixture, "{\"hooks\":{\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"printf '%s' 'hello start'\"}]}]}}");
    runtime.refresh();
    turn.sessionStart(arena, false);
    const ctx = turn.sessionContext(arena) orelse return error.MissingSessionContext;
    try std.testing.expect(std.mem.find(u8, ctx, "hello start") != null);

    try runtime.queueSessionNote("sub-1", "note");
    closeSubagentSession(&runtime, "sub-1");
    try std.testing.expectEqual(@as(?[]u8, null), try runtime.takeSessionNotes(arena, "sub-1"));
}

test "allowInstruction does not cache when cancelled" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var pid_signal = try testing_hook_signal.Signal.create(alloc, fixture.workspace, "inst.pid");
    defer pid_signal.deinit(alloc);
    try writeSleepingBlockHook(alloc, &fixture, &pid_signal, "InstructionsLoaded");
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    const lifecycle: runtime_lifecycle.LifecycleContext = .{
        .view = runtime_lifecycle.RuntimeView.empty(),
        .scope = .{ .kind = .interactive, .workspace_root = fixture.workspace, .session_id = "inst-sess" },
        .outcome_allocator = alloc,
        .user_hooks = &runtime,
        .trust_required = false,
    };
    var state: InstructionFilterState = .{ .lifecycle = lifecycle, .cancel = &cancel };
    const filter = state.filter() orelse return error.MissingInstructionFilter;
    var canceller = try io_mod.getIo().concurrent(cancelWhenHookStarts, .{ &pid_signal, &cancel });
    defer canceller.await(io_mod.getIo());
    try std.testing.expect(!filter.allow(filter.context, "/workspace/AGENTS.md", .session_start, 1));
    try std.testing.expectEqual(@as(?bool, null), runtime.instructionDecision("inst-sess", "/workspace/AGENTS.md", 1));
}

test "v1MigrationNotice escapes folder paths and reminds to re-apply disable rules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const slash = try v1MigrationNotice(arena, .slash_command, "/Users/example/repo");
    try std.testing.expect(std.mem.find(u8, slash, "/trust") != null);
    try std.testing.expect(std.mem.find(u8, slash, "fx hook disable") != null);

    const cli = try v1MigrationNotice(arena, .command_in_folder, "/Users/example/r\x1b[31mepo");
    try std.testing.expect(std.mem.findScalar(u8, cli, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, cli, "fx hook trust") != null);
    try std.testing.expect(std.mem.find(u8, cli, "fx hook disable") != null);
}

test "noModeScope forwards lifecycle permission_mode" {
    var lifecycle = testLifecycle(.interactive);
    try std.testing.expectEqualStrings("", noModeScope(lifecycle).permission_mode);
    lifecycle.permission_mode = "ask";
    try std.testing.expectEqualStrings("ask", noModeScope(lifecycle).permission_mode);
}

test "userPromptSubmit ignores empty updatedPrompt and caps oversized updatedPrompt" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try writeHookFile(
        alloc,
        &fixture,
        "{\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"printf '%s' '{\\\"hookSpecificOutput\\\":{\\\"hookEventName\\\":\\\"UserPromptSubmit\\\",\\\"updatedPrompt\\\":\\\"\\\"}}'\"}]}]}}",
    );
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var turn = hookTurnWithDeps(&runtime, fixture.workspace, arena, &deps);

    const empty_applied = turn.userPromptSubmit(arena, "original");
    try std.testing.expect(empty_applied.prompt == null);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[0]);
    try std.testing.expectEqualStrings("ignored empty updatedPrompt", capture.hook_texts[0]);

    const prefix = "{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"updatedPrompt\":\"";
    const suffix = "\"}}";
    const over_len = hooks_engine.limits.max_merged_context_chars + 17;
    const payload = try alloc.alloc(u8, prefix.len + over_len + suffix.len);
    defer alloc.free(payload);
    @memcpy(payload[0..prefix.len], prefix);
    @memset(payload[prefix.len..][0..over_len], 'x');
    @memcpy(payload[prefix.len + over_len ..], suffix);
    const payload_path = try std.Io.Dir.path.join(arena, &.{ fixture.workspace, "big-prompt.json" });
    try io_mod.writeFileAtomic(alloc, payload_path, payload);

    const big_hooks = try arena.print(
        "{{\"hooks\":{{\"UserPromptSubmit\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat '{s}'\"}}]}}]}}}}",
        .{payload_path},
    );
    try writeHookFile(alloc, &fixture, big_hooks);
    runtime.refresh();
    capture = .{};

    const big_applied = turn.userPromptSubmit(arena, "original");
    try std.testing.expectEqual(@as(usize, hooks_engine.limits.max_merged_context_chars), big_applied.prompt.?.len);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[0]);
}

test "preCompact suppresses duplicate changed-hook notice for the deciding hook" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const hooks_path = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx", "hooks.json" });
    defer alloc.free(hooks_path);

    try io_mod.writeFileAtomic(alloc, hooks_path, "{\"hooks\":{\"PreCompact\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"pc1\",\"command\":\"true\"}]}]}}");
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = workspace });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
    try io_mod.writeFileAtomic(alloc, hooks_path, "{\"hooks\":{\"PreCompact\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"pc1\",\"command\":\"echo changed\"}]}]}}");

    var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{ .enabled = true, .home = home, .workspace_root = workspace });
    defer runtime.deinit();
    runtime.refresh();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var lifecycle = testLifecycle(.interactive);
    lifecycle.user_hooks = &runtime;
    lifecycle.trust_required = true;
    lifecycle.scope.workspace_root = workspace;
    var turn = TurnHooks.init(lifecycle, &deps, 1, null, .auto);

    const applied = turn.preCompact(arena, "manual");
    try std.testing.expect(applied.stopped_by_changed_hook);
    try std.testing.expect(applied.blocked_notice != null);
    try std.testing.expect(std.mem.startsWith(u8, applied.blocked_notice.?, "Compaction stopped: "));
    try std.testing.expectEqual(@as(usize, 0), capture.hook_count);
}

test "decideChange reports cancelled when cancel flag is already set and HookGate tracks wake_fd" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    var cancel = std.atomic.Value(bool).init(true);
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(gateLifecycle(alloc, &fixture, &runtime)),
        .fields = &.{},
    };
    try std.testing.expect(decideChange(&runtime, alloc, event, true, &cancel, .setting).cancelled);
    try std.testing.expect(decideChange(&runtime, alloc, event, true, &cancel, .observed).cancelled);

    var gate: HookGate = .{ .alloc = alloc };
    defer gate.deinit();
    gate.setWakeFd(loop_job.no_wake_fd);
    try std.testing.expect(!gate.isOpen());
    try std.testing.expect(!gate.isDone());
}

test "sessionStart on a newer trust file warns to upgrade without showing the held-hooks notice" {
    const alloc = std.testing.allocator;
    var fixture = try HookFixtures.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const hooks_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx", "hooks.json" });
    defer alloc.free(hooks_path);
    try io_mod.writeFileAtomic(alloc, hooks_path, guard_hooks_text);

    const trust_path = try hooks_host.trust.path(alloc, fixture.home);
    defer alloc.free(trust_path);
    try io_mod.writeFileAtomic(alloc, trust_path, "{\"version\":3}");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), trust_path, std.Io.File.Permissions.fromMode(0o600), .{});

    var runtime = try startRuntime(alloc, &fixture);
    defer runtime.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var capture = NoticeCapture{};
    var deps = testDeps();
    deps.ctx = &capture;
    deps.push_system_notice = NoticeCapture.pushSystem;
    deps.push_hook_notice = NoticeCapture.pushHook;
    var lifecycle = testLifecycle(.interactive);
    lifecycle.user_hooks = &runtime;
    lifecycle.trust_required = true;
    lifecycle.scope.workspace_root = fixture.workspace;
    lifecycle.scope.session_id = "session-v3";
    var turn = TurnHooks.init(lifecycle, &deps, 1, null, .auto);

    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
    try std.testing.expectEqual(deps_mod.HookNoticeTone.warning, capture.tones[0]);
    try std.testing.expect(std.mem.find(u8, capture.hook_texts[0], "newer version of fx") != null);

    // Subsequent turns still suppress the contradictory held-hooks notice.
    turn.sessionStart(arena, false);
    try std.testing.expectEqual(@as(usize, 1), capture.hook_count);
}
