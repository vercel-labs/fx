const std = @import("std");
const toolbox = @import("../../tools/tools.zig").toolbox;
const testing_allocator = @import("shared").testing_allocator;
const command_admission = @import("../../permissions/permissions.zig").command_admission;
const call_permission = @import("../../permissions/permissions.zig").call_permission;
const managed_execution = @import("../../../core/execution/managed_execution.zig");
const review_contract = @import("review_contract.zig");
const types = @import("shared").types;
const text_utils = @import("shared").text_utils;
const tool_dispatch = @import("../../tools/tools.zig").tool_dispatch;
const tool_args = @import("../../tools/tools.zig").tool_args;
const tool_specs = @import("../../tools/tools.zig").tool_specs;
const tooling_presentation = @import("../../tools/tools.zig").tool_presentation;
const debug_trace = @import("shared").debug_trace;
const mcp_tool_result = @import("../../mcp/mcp.zig").tool_result;
const result_store = @import("../../session/session.zig").result_store;
const diff = @import("shared").diff;
const file_mutation_contract = @import("../../tools/tools.zig").file_mutation_contract;
const tool_result_errors = @import("../../tools/tools.zig").tool_result_errors;
const tool_result_notice = @import("../../tools/tools.zig").shell_result_notice;
const tool_result_display = @import("../../tools/tools.zig").tool_result_display;
const read_result_presentation = @import("../../tools/tools.zig").read_tool_result_presentation;
const command_result_mapping = if (@import("builtin").is_test)
    @import("../../tools/tools.zig").command_result_mapping
else
    struct {};
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_admission = @import("tool_admission.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub fn isProviderSearchAlias(tool_name: []const u8) bool {
    return tooling_presentation.isProviderSearchAlias(tool_name);
}

pub fn streamStartMayHaveExecutedAtProvider(
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) bool {
    if (isProviderSearchAlias(tool_name)) return true;
    const spec = registry.lookup(tool_name) orelse return false;
    return spec.provider_executed;
}

/// Whether a tool that may run at the provider only reads, as a search does,
/// so running it again after a failed attempt is safe.
pub fn providerToolOnlyReads(
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) bool {
    if (isProviderSearchAlias(tool_name)) return true;
    const spec = registry.lookup(tool_name) orelse return false;
    return spec.provider_executed and spec.activity_kind == .read;
}

/// `arguments_json` when it is one complete JSON object. A streaming call's
/// arguments are that only once the provider has sent all of them, since no
/// valid text can follow a complete object. Null otherwise.
/// The arguments a streamed card shows: all of them once they are one JSON
/// object, else none yet.
pub fn wholeArguments(scratch: Allocator, arguments_json: ?[]const u8) Allocator.Error!?[]const u8 {
    const json = arguments_json orelse return null;
    const start = std.mem.trimStart(u8, json, " \t\r\n");
    if (start.len == 0 or start[0] != '{') return null;
    return if (try std.json.validate(scratch, json)) json else null;
}

fn fallbackToolDisplay(
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) []const u8 {
    // Provider-executed search backends are never registered locally; their
    // stream names (exa_search, ...) are internal identifiers, not display copy.
    if (tooling_presentation.isProviderSearchAlias(tool_name)) return "web search";
    const lookup_name = if (std.mem.eql(u8, tool_name, "run_command"))
        "shell"
    else
        tool_name;
    return if (registry.lookup(lookup_name) != null) "tool call" else tool_name;
}

/// What a streamed call's row is worded from: the tool the model invoked,
/// with the activity and action label its streamed row starts with
/// (`ProvisionalToolStatuses.preflight`), the label the model's provider gave
/// the call when its arguments ended, the arguments so far, and the label the
/// call's previous streamed row named.
pub const StreamedCall = struct {
    tool_name: []const u8,
    activity_kind: types.ToolActivityKind,
    action_label: []const u8,
    label_value: ?[]const u8 = null,
    arguments_json: ?[]const u8 = null,
    previous_label: ?[]const u8 = null,
};

/// A streamed call's row: its text with no style and the words a front end
/// styles, the tool and activity it shows, and the label it names, which the
/// call's next streamed row keeps. The text and the words are null while a
/// toolbox call names nothing yet, and its row stays hidden.
pub const StreamedRow = struct {
    text: ?[]const u8,
    words: ?types.ToolRowWords,
    tool_name: []const u8,
    activity_kind: types.ToolActivityKind,
    label: ?[]const u8,
};

/// The row of a call whose arguments still stream, written in `buf`, as
/// core words it and a front end words it from the call's streamed card.
pub fn provisionalRow(arena: Allocator, registry: tool_dispatch.Registry, call: StreamedCall, buf: *[512]u8) !StreamedRow {
    // A toolbox call's row, once its arguments arrive, reads as what it
    // opens, runs, or searches, since the first string in them may be
    // any of those.
    const is_toolbox = std.mem.eql(u8, call.tool_name, toolbox.tool_name);
    var observed_label = if (is_toolbox) null else call.label_value;
    var observed_kind = call.activity_kind;
    var shown_tool_name = call.tool_name;
    var argument_words: ?types.ToolRowWords = null;
    const argument_label: ?[]const u8 = if (is_toolbox) resource: {
        const json = call.arguments_json orelse break :resource null;
        if (try toolboxBuiltinRunRow(arena, registry, json, buf)) |row| {
            observed_label = row.label_value;
            observed_kind = row.activity_kind;
            shown_tool_name = row.tool_name;
            argument_words = row.words;
            break :resource row.label;
        }
        // While the arguments stream in they do not parse yet, but the
        // action and the whole name after it already say what the call
        // does, so its row does not read as a bare "Using" until they end.
        const args = tool_args.parseToolArgsObject(arena, json) catch streamed: {
            const action = tooling_presentation.toolboxStreamedAction(arena, json) catch break :resource null;
            break :streamed tool_args.parseToolArgsObject(arena, action orelse break :resource null) catch break :resource null;
        };
        const spec = registry.lookup(call.tool_name) orelse break :resource null;
        const presentation = tool_dispatch.presentationForArgs(spec.*, args);
        const value = tool_dispatch.presentationLabelValue(presentation, args) orelse break :resource null;
        const encoded = text_utils.encodeTerminalSafe(arena, value, buf.len) catch break :resource null;
        if (encoded.truncated) break :resource null;
        const formatted = formatProvisionalProgressLabel(buf, presentation.action_label, encoded.bytes) catch break :resource null;
        observed_label = value;
        observed_kind = presentation.activity_kind;
        argument_words = .{ .label = presentation.action_label, .value = encoded.bytes };
        break :resource formatted;
    } else null;
    // A subagent call's row names its subagent once its arguments hold
    // the name, while they stream in or once complete, and keeps a name
    // it already shows; the first string in them is its action.
    const is_subagent = std.mem.eql(u8, call.tool_name, "subagent");
    if (is_subagent) {
        observed_label = tooling_presentation.subagentStreamedAgent(call.arguments_json orelse "") orelse call.previous_label;
    }
    // Any other builtin call's row names its target, such as the file a
    // read opens, once that value streams in.
    const builtin = registry.lookup(call.tool_name);
    const streamed_value = if (builtin) |spec| if (!is_toolbox and !is_subagent and observed_label == null)
        tooling_presentation.streamedLabelValue(spec.label_arg_kind, call.arguments_json orelse "")
    else
        null else null;
    if (streamed_value) |value| observed_label = value;
    const shown_label = if (is_subagent and observed_label != null)
        (try text_utils.encodeTerminalSafe(arena, observed_label.?, 64)).bytes
    else if (streamed_value) |value|
        (try text_utils.encodeTerminalSafe(arena, value, 240)).bytes
    else
        observed_label;
    const label = argument_label orelse try formatProvisionalProgressLabel(buf, call.action_label, shown_label);
    const words: types.ToolRowWords = if (argument_label != null) argument_words.? else .{ .label = call.action_label, .value = shown_label };
    const hidden = is_toolbox and argument_label == null;
    return .{
        .text = if (hidden) null else label,
        .words = if (hidden) null else words,
        .tool_name = shown_tool_name,
        .activity_kind = observed_kind,
        .label = observed_label,
    };
}

pub const ProvisionalToolStatuses = struct {
    const TrackedStatus = struct {
        id: []u8,
        tool_name: []u8,
        label_value: ?[]u8,
        /// Whether the call's row was published. A toolbox call's row waits,
        /// hidden, until its arguments name what it does.
        shown: bool = true,

        fn deinit(self: *TrackedStatus, alloc: Allocator) void {
            alloc.free(self.id);
            alloc.free(self.tool_name);
            if (self.label_value) |value| alloc.free(value);
            self.* = undefined;
        }
    };

    tracked: std.ArrayList(TrackedStatus) = .empty,
    terminal_ids: std.ArrayList([]u8) = .empty,
    presentation_group_id: ?types.ToolPresentationGroupId = null,

    pub const StartPreflight = union(enum) {
        ineligible,
        eligible: struct {
            action_label: []const u8,
            activity_kind: types.ToolActivityKind,
        },
    };

    pub fn deinit(self: *ProvisionalToolStatuses, alloc: Allocator) void {
        for (self.tracked.items) |*status| status.deinit(alloc);
        self.tracked.deinit(alloc);
        for (self.terminal_ids.items) |id| alloc.free(id);
        self.terminal_ids.deinit(alloc);
    }

    pub fn preflight(registry: tool_dispatch.Registry, tool_name: []const u8) ?StartPreflight {
        if (tooling_presentation.isProviderSearchAlias(tool_name)) {
            return .{ .eligible = .{
                .action_label = "Searching",
                .activity_kind = .read,
            } };
        }
        const lookup_name = if (std.mem.eql(u8, tool_name, "run_command"))
            "shell"
        else
            tool_name;
        const spec = registry.lookup(lookup_name) orelse return null;
        if (spec.executor_kind == .terminal) return .ineligible;
        return switch (spec.activity_kind) {
            .ask, .write, .edit => .ineligible,
            else => .{ .eligible = .{
                .action_label = spec.action_label,
                .activity_kind = spec.activity_kind,
            } },
        };
    }

    pub fn publish(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        turn_id: u64,
        tool_id: []const u8,
        tool_name: []const u8,
        activity_kind: types.ToolActivityKind,
        action_label: []const u8,
        label_value: ?[]const u8,
        arguments_json: ?[]const u8,
    ) !void {
        if (tool_id.len == 0) {
            debug_trace.logf(
                "ui_activity",
                "suppressed provisional lifecycle with missing identity turn_id={d}",
                .{turn_id},
            );
            return;
        }

        var buf: [512]u8 = undefined;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const row = try provisionalRow(scratch.allocator(), hooks.tool_registry, .{
            .tool_name = tool_name,
            .activity_kind = activity_kind,
            .action_label = action_label,
            .label_value = label_value,
            .arguments_json = arguments_json,
            // The kept name is the tracked call's own, which `recordTracked`
            // replaces below, so the row reads a copy.
            .previous_label = if (self.trackedLabel(tool_id)) |kept| try scratch.allocator().dupe(u8, kept) else null,
        }, &buf);
        const observed_label = row.label;
        const shown_tool_name = row.tool_name;
        const recorded = try self.recordTracked(
            alloc,
            tool_id,
            tool_name,
            observed_label,
        );
        const index = self.findTracked(tool_id).?;
        // A toolbox call says nothing about itself until its arguments name
        // what it opens, runs, or searches, so its row never reads a bare
        // "Using": it stays hidden until that name streams in, or until the
        // call itself starts.
        const label = row.text orelse {
            if (recorded) self.tracked.items[index].shown = false;
            return;
        };
        self.tracked.items[index].shown = true;
        // A target is a fact for every client, so its secrets are masked, as the card's arguments are.
        const target = if (observed_label) |value| (try text_utils.encodeTerminalSafe(scratch.allocator(), try text_utils.maskSecrets(scratch.allocator(), value), 240)).bytes else null;
        // The leader TUI's own row keeps the label as the call has it, and
        // encodes it at each use; no message writes it.
        const local_target = if (observed_label) |value| text_utils.terminalSafeSourcePrefix(value, diff.max_encoded_label_bytes) else null;
        // The provider's label is argument text, so every client gets it masked.
        const masked_label = if (label_value) |value| try text_utils.maskSecrets(scratch.allocator(), value) else null;
        hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
            .provisional = .{
                .id = .{ .turn_id = turn_id, .call_id = tool_id },
                .presentation_group_id = self.presentation_group_id,
                .tool_name = shown_tool_name,
                .activity_kind = row.activity_kind,
                .arguments_json = try wholeArguments(scratch.allocator(), arguments_json),
                .target = target,
                .local_target = local_target,
                .local_arguments_json = arguments_json,
                .invoked_tool = if (std.mem.eql(u8, shown_tool_name, tool_name)) null else tool_name,
                .label_value = masked_label,
                .local_label_value = label_value,
            },
        } } }) catch |err| {
            if (recorded) self.forget(alloc, tool_id);
            return err;
        };
        hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
            .progress = .{
                .id = .{ .turn_id = turn_id, .call_id = tool_id },
                .text = label,
                .words = row.words,
            },
        } } }) catch {};
    }

    /// Names a streaming call's row as soon as its arguments so far say what
    /// it is for, while the rest of the call streams in: the subagent a
    /// `subagent` call is for once its whole name is in, so the row reads
    /// `Managing reviewer`, and what a `toolbox` call searches or opens
    /// once that whole value is in, so the row reads `Opening fixture`. A
    /// toolbox run of a builtin tool waits, hidden, until that tool's own
    /// target is in too, so the row reads `Matching *.md` as a direct
    /// glob_files call does. A row already named stays as it is.
    pub fn observeArguments(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        turn_id: u64,
        tool_id: []const u8,
        arguments: []const u8,
    ) !void {
        const index = self.findTracked(tool_id) orelse return;
        const status = self.tracked.items[index];
        if (status.label_value != null) return;
        if (std.mem.eql(u8, status.tool_name, "subagent")) {
            if (tooling_presentation.subagentStreamedAgent(arguments) == null) return;
        } else if (std.mem.eql(u8, status.tool_name, toolbox.tool_name)) {
            const action = try tooling_presentation.toolboxStreamedAction(alloc, arguments) orelse return;
            alloc.free(action);
        } else {
            const spec = hooks.tool_registry.lookup(status.tool_name) orelse return;
            if (tooling_presentation.streamedLabelValue(spec.label_arg_kind, arguments) == null) return;
        }
        const metadata = switch (preflight(hooks.tool_registry, status.tool_name) orelse return) {
            .ineligible => return,
            .eligible => |metadata| metadata,
        };
        try self.publish(hooks, alloc, turn_id, status.id, status.tool_name, metadata.activity_kind, metadata.action_label, null, arguments);
    }

    fn trackedLabel(self: *const ProvisionalToolStatuses, id: []const u8) ?[]const u8 {
        const index = self.findTracked(id) orelse return null;
        return self.tracked.items[index].label_value;
    }

    pub fn finishMalformedToolArguments(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
    ) !void {
        const call_id = self.visibleId(call) orelse return;
        const summary = (try streamedEndRow(arena, hooks.tool_registry, call.name, null, .failed, argumentsReason(call.argument_integrity) orelse .invalid_json)).?;
        try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
            .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = call_id },
                .outcome = .{ .kind = .failed, .summary = summary },
                .facts = .{ .reason = argumentsReason(call.argument_integrity) },
            },
        } } });
    }

    pub fn finishMalformedProviderToolArguments(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        calls: []const ToolCall,
    ) !void {
        for (calls) |call| {
            if (call.provenance != .provider_executed or call.argument_integrity != .malformed_json) continue;
            try self.finishMalformedToolArguments(hooks, arena, turn_id, call);
        }
    }

    pub fn finishRejectedCompletions(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        calls: []const ToolCall,
        advertised_dynamic_tool_names: []const []const u8,
    ) !void {
        for (calls) |call| {
            if (!self.has(call.id)) continue;
            try finishDeniedToolStatus(
                hooks,
                arena,
                turn_id,
                call,
                true,
                null,
                .failed,
                advertised_dynamic_tool_names,
            );
        }
    }

    /// Settles one admitted call against its tracked final or provisional id.
    /// The tracked id is consumed only after terminal publication succeeds.
    pub fn settleAdmittedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        end: UnrunEnd,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishDeniedCall(
            hooks,
            alloc,
            arena,
            turn_id,
            call,
            false,
            null,
            end,
            advertised_dynamic_tool_names,
        );
    }

    /// Ends a call that a check stopped just before it ran: its row reads
    /// "Not executed", and its outcome carries the reason `not_executed`
    /// with the check's `cause`.
    pub fn settleNotExecutedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        cause: types.NotExecutedCause,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishDeniedCallFor(hooks, alloc, arena, turn_id, call, false, null, types.deferred_tool_result_output, .not_executed, cause, advertised_dynamic_tool_names);
    }

    pub fn settleDeferredCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            false,
            null,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishDeferredToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishDeniedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        end: UnrunEnd,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishDeniedCallFor(hooks, alloc, arena, turn_id, call, authoritative_started, display_target, end.label(), null, null, advertised_dynamic_tool_names);
    }

    /// Ends a call that a permission check denied for `reason`, as
    /// `finishDeniedCall` does, with the reason's label and its fact.
    pub fn finishPermissionDeniedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        reason: types.ToolPermissionDenialReason,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishDeniedCallFor(
            hooks,
            alloc,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            runtime_tool_admission.permissionDeniedStatusLabel(reason),
            runtime_tool_admission.deniedOutcomeReason(reason),
            null,
            advertised_dynamic_tool_names,
        );
    }

    fn finishDeniedCallFor(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        label: []const u8,
        reason: ?types.ToolOutcomeReason,
        not_executed_cause: ?types.NotExecutedCause,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishDeniedToolStatusInternal(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            label,
            reason,
            not_executed_cause,
            advertised_dynamic_tool_names,
            null,
            null,
            null,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishExecutedCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        result: ToolExecutionResult,
        safe_result: []const u8,
        result_memory: types.ToolResultMemory,
        diff_entry: ?DiffEntryPayload,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishExecutedToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            result,
            safe_result,
            result_memory,
            diff_entry,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishCancelledCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        result: ToolExecutionResult,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        const recorded_terminal = try self.recordTerminal(alloc, call.id);
        if (!recorded_terminal) return false;
        errdefer self.forgetTerminal(alloc, call.id);
        const target = try self.ensureTerminalTarget(
            hooks,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            advertised_dynamic_tool_names,
        ) orelse {
            self.forgetTerminal(alloc, call.id);
            return false;
        };
        try finishCancelledToolStatus(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            result,
            advertised_dynamic_tool_names,
        );
        if (target.tracked_id) |tracked_id| self.forget(alloc, tracked_id);
        return true;
    }

    pub fn finishTrackedCancelled(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
    ) !void {
        while (self.tracked.items.len > 0) {
            const status = &self.tracked.items[self.tracked.items.len - 1];
            // A hidden call has no row to settle.
            if (self.hasTerminal(status.id) or !status.shown) {
                self.forget(alloc, status.id);
                continue;
            }
            const recorded_terminal = try self.recordTerminal(alloc, status.id);
            if (!recorded_terminal) {
                self.forget(alloc, status.id);
                continue;
            }
            errdefer self.forgetTerminal(alloc, status.id);
            const summary = (try streamedEndRow(arena, hooks.tool_registry, status.tool_name, status.label_value, .cancelled, null)).?;
            try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = status.id },
                .outcome = .{ .kind = .cancelled, .summary = summary },
            } } } });
            self.forget(alloc, status.id);
        }
    }

    /// Settles provisional starts from an interrupted, proven-unexecuted
    /// stream unless the recovered completion retained their identity.
    pub fn finishUnmatchedRecoveryStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        recovered_calls: []const ToolCall,
    ) !void {
        try self.finishUnmatchedStarts(hooks, alloc, arena, turn_id, recovered_calls, .connection_interrupted);
    }

    /// Settles the row of each streamed start that none of `calls` finished:
    /// the reply was cut off at its output limit, so the call never runs.
    pub fn finishCutStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        complete_calls: []const ToolCall,
    ) !void {
        try self.finishUnmatchedStarts(hooks, alloc, arena, turn_id, complete_calls, .cut_off);
    }

    fn finishUnmatchedStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        recovered_calls: []const ToolCall,
        reason: types.ToolOutcomeReason,
    ) !void {
        var index = self.tracked.items.len;
        while (index > 0) {
            index -= 1;
            const status = &self.tracked.items[index];
            if (trackedStatusMatchesCalls(status.*, recovered_calls)) continue;
            if (streamStartMayHaveExecutedAtProvider(
                hooks.tool_registry,
                status.tool_name,
            )) continue;
            // A hidden call has no row to settle.
            if (self.hasTerminal(status.id) or !status.shown) {
                self.forget(alloc, status.id);
                continue;
            }
            const recorded_terminal = try self.recordTerminal(alloc, status.id);
            if (!recorded_terminal) {
                self.forget(alloc, status.id);
                continue;
            }
            errdefer self.forgetTerminal(alloc, status.id);
            const summary = (try streamedEndRow(arena, hooks.tool_registry, status.tool_name, status.label_value, .failed, reason)).?;
            try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
                .id = .{ .turn_id = turn_id, .call_id = status.id },
                .outcome = .{ .kind = .failed, .summary = summary },
                .facts = .{ .reason = reason },
            } } } });
            self.forget(alloc, status.id);
        }
    }

    pub fn visibleId(self: *const ProvisionalToolStatuses, call: ToolCall) ?[]const u8 {
        if (self.has(call.id)) return call.id;
        if (call.provisional_id) |provisional_id| {
            if (self.has(provisional_id)) return provisional_id;
        }
        return null;
    }

    fn record(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) !bool {
        return self.recordTracked(alloc, id, "", null);
    }

    fn recordTracked(
        self: *ProvisionalToolStatuses,
        alloc: Allocator,
        id: []const u8,
        tool_name: []const u8,
        label_value: ?[]const u8,
    ) !bool {
        if (id.len == 0) return false;
        if (self.findTracked(id)) |index| {
            const status = &self.tracked.items[index];
            if (label_value) |value| {
                const owned_value = try alloc.dupe(u8, value);
                if (status.label_value) |prior| alloc.free(prior);
                status.label_value = owned_value;
            }
            return false;
        }
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const owned_tool_name = try alloc.dupe(u8, tool_name);
        errdefer alloc.free(owned_tool_name);
        const owned_label_value = if (label_value) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_label_value) |value| alloc.free(value);
        try self.tracked.append(alloc, .{
            .id = owned_id,
            .tool_name = owned_tool_name,
            .label_value = owned_label_value,
        });
        return true;
    }

    /// Whether the call's row was published. A hidden call has no row to
    /// settle, so the call's own start shows it.
    fn has(self: *const ProvisionalToolStatuses, id: []const u8) bool {
        const index = self.findTracked(id) orelse return false;
        return self.tracked.items[index].shown;
    }

    fn findTracked(self: *const ProvisionalToolStatuses, id: []const u8) ?usize {
        for (self.tracked.items, 0..) |status, i| {
            if (std.mem.eql(u8, status.id, id)) return i;
        }
        return null;
    }

    fn trackedStatusMatchesCalls(
        status: TrackedStatus,
        calls: []const ToolCall,
    ) bool {
        for (calls) |call| {
            if (std.mem.eql(u8, status.id, call.id)) return true;
            if (call.provisional_id) |provisional_id| {
                if (std.mem.eql(u8, status.id, provisional_id)) return true;
            }
        }
        return false;
    }

    fn recordTerminal(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) !bool {
        if (id.len == 0 or self.hasTerminal(id)) return false;
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        try self.terminal_ids.append(alloc, owned_id);
        return true;
    }

    fn hasTerminal(self: *const ProvisionalToolStatuses, id: []const u8) bool {
        for (self.terminal_ids.items) |existing| {
            if (std.mem.eql(u8, existing, id)) return true;
        }
        return false;
    }

    const TerminalTarget = struct {
        call: ToolCall,
        tracked_id: ?[]const u8,
    };

    fn terminalTarget(
        self: *const ProvisionalToolStatuses,
        call: ToolCall,
        authoritative_started: bool,
    ) ?TerminalTarget {
        const visible_id = self.visibleId(call);
        if (authoritative_started) {
            return .{ .call = call, .tracked_id = visible_id };
        }
        const provisional_id = visible_id orelse return null;
        var visible_call = call;
        visible_call.id = provisional_id;
        return .{ .call = visible_call, .tracked_id = provisional_id };
    }

    fn ensureTerminalTarget(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        advertised_dynamic_tool_names: []const []const u8,
    ) !?TerminalTarget {
        if (self.terminalTarget(call, authoritative_started)) |target| return target;
        const started = try startToolVisibleLifecycle(
            hooks,
            arena,
            turn_id,
            self.presentation_group_id,
            call,
            display_target,
            advertised_dynamic_tool_names,
        );
        if (!started) return null;
        return .{ .call = call, .tracked_id = null };
    }

    fn forget(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) void {
        const index = self.findTracked(id) orelse return;
        self.tracked.items[index].deinit(alloc);
        _ = self.tracked.swapRemove(index);
    }

    fn forgetTerminal(self: *ProvisionalToolStatuses, alloc: Allocator, id: []const u8) void {
        for (self.terminal_ids.items, 0..) |existing, i| {
            if (!std.mem.eql(u8, existing, id)) continue;
            alloc.free(existing);
            _ = self.terminal_ids.swapRemove(i);
            return;
        }
    }
};

pub const ToolPresentationGroupObservation = struct {
    has_visible_tool_calls: bool,
    has_visible_text: bool,
    saw_tool_start: bool,
    saw_visible_text_after_tool_start: bool,
    /// The step called `ask_user_question`. Its answered question draws
    /// below the open group, so calls after the answer start a new group.
    asked_question: bool,
};

pub const ToolPresentationGroupTransition = struct {
    tool_group_id: ?types.ToolPresentationGroupId,
    active_group_id: ?types.ToolPresentationGroupId,
};

pub fn presentationGroupForStep(
    active_group_id: ?types.ToolPresentationGroupId,
    turn_id: u64,
    step_id: u64,
) types.ToolPresentationGroupId {
    if (active_group_id) |group_id| {
        if (group_id.turn_id == turn_id) return group_id;
    }
    return .{ .turn_id = turn_id, .anchor_step_id = step_id };
}

pub fn transitionPresentationGroup(
    active_group_id: ?types.ToolPresentationGroupId,
    tool_group_id: ?types.ToolPresentationGroupId,
    turn_id: u64,
    step_id: u64,
    observation: ToolPresentationGroupObservation,
) ToolPresentationGroupTransition {
    var resolved_tool_group_id = tool_group_id;
    if (observation.has_visible_tool_calls and
        (resolved_tool_group_id == null or
            (!observation.saw_tool_start and observation.has_visible_text)))
    {
        resolved_tool_group_id = .{
            .turn_id = turn_id,
            .anchor_step_id = step_id,
        };
    }

    var next_active_group_id = active_group_id;
    if (observation.has_visible_tool_calls) {
        next_active_group_id = resolved_tool_group_id;
    }
    if (observation.asked_question or
        observation.saw_visible_text_after_tool_start or
        (observation.has_visible_text and !observation.has_visible_tool_calls))
    {
        next_active_group_id = null;
    }
    return .{
        .tool_group_id = resolved_tool_group_id,
        .active_group_id = next_active_group_id,
    };
}

pub fn activityKind(registry: tool_dispatch.Registry, tool_name: []const u8) types.ToolActivityKind {
    if (tooling_presentation.isProviderSearchAlias(tool_name)) return .read;
    return tool_dispatch.toolActivityKind(registry, tool_name);
}

/// What a call does, as its rows show it. A toolbox run of a built-in tool
/// does what the call fx runs for it does (`toolbox.shownBuiltinRun`), so a
/// question asked through toolbox is a question, as a direct one is.
pub fn activityKindForCall(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) types.ToolActivityKind {
    if (tooling_presentation.isProviderSearchAlias(call.name)) return .read;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const shown = toolbox.shownBuiltinRun(scratch_state.allocator(), registry, call) catch |err| blk: {
        // Out of memory keeps the toolbox call's own kind, as a call whose
        // arguments don't parse keeps its tool's static kind.
        debug_trace.logf("tool", "toolbox run kind not resolved call={s} err={s}", .{ call.id, @errorName(err) });
        break :blk null;
    };
    return tool_dispatch.toolActivityKindForCall(registry, shown orelse call);
}

test "a call's kind is read without keeping a parse of its arguments in the turn" {
    var arguments: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"path\":\"notes.txt\",\"note\":\"");
    for (0..32 * 1024 / "a line\\n".len) |_| try arguments.writer.writeAll("a line\\n");
    try arguments.writer.writeAll("\"}");
    const read: ToolCall = .{ .id = "r", .name = "read_file", .arguments_json = arguments.written() };
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    // The agent loop asks this with its turn's arena several times a call.
    try std.testing.expectEqual(types.ToolActivityKind.read, activityKindForCall(turn.allocator(), test_builtin_tools.advertisement_set.registry, read));
    try std.testing.expectEqual(@as(usize, 0), turn.requested_bytes);
}

test "a toolbox run of a built-in tool does what that tool does" {
    const registry = test_builtin_tools.advertisement_set.registry;
    const cases = [_]struct { arguments: []const u8, kind: types.ToolActivityKind }{
        .{ .arguments = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}", .kind = .ask },
        .{ .arguments = "{\"run\":\"ask_user_question\",\"arguments\":\"{\\\"questions\\\":[]}\"}", .kind = .ask },
        .{ .arguments = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"a\"}}", .kind = .read },
        // Toolbox's own kinds: a run of an MCP tool, a search, and a run that
        // also opens, which toolbox refuses.
        .{ .arguments = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .kind = .mcp },
        .{ .arguments = "{\"search\":\"files\"}", .kind = .read },
        .{ .arguments = "{\"run\":\"ask_user_question\",\"open\":\"skill\"}", .kind = .write },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "t", .name = toolbox.tool_name, .arguments_json = case.arguments };
        try std.testing.expectEqual(case.kind, activityKindForCall(std.testing.allocator, registry, call));
    }
    const carried: ToolCall = .{ .id = "t", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}", .carried_by = toolbox.tool_name };
    try std.testing.expectEqual(types.ToolActivityKind.ask, activityKindForCall(std.testing.allocator, registry, carried));
}

/// How a streaming toolbox call's row reads when it runs a built-in tool.
const BuiltinRunRow = struct {
    /// The tool it runs, which the row is for.
    tool_name: []const u8,
    activity_kind: types.ToolActivityKind,
    /// The row's text with no style, or null while the row stays hidden.
    label: ?[]const u8,
    /// The row's words a front end styles, null with `label`.
    words: ?types.ToolRowWords = null,
    /// What the row names, so it is not named again as more arguments
    /// arrive. Null while the row waits for the tool's target.
    label_value: ?[]const u8,
};

/// The row of a streaming toolbox call whose arguments so far, whole or
/// still streaming in, run a built-in tool (`toolbox.shownBuiltinRun`). It
/// reads as a direct call of that tool does once that call names its
/// target: the tool's verb and the target in the run's `arguments`, as in
/// `Fetching https://example.com/page`. Until both the tool and its target
/// are in, and for a tool whose direct call shows no row while it streams,
/// the row stays hidden, so it never reads as a bare verb, and the call's
/// own start shows it. Null for any other toolbox call. The label is
/// written into `buf`.
fn toolboxBuiltinRunRow(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    arguments_json: []const u8,
    buf: []u8,
) !?BuiltinRunRow {
    // While the arguments stream in, only the run's tool may be whole.
    const whole = if (tool_args.parseToolArgsObject(scratch, arguments_json)) |_| true else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    const source = if (whole)
        arguments_json
    else
        (try tooling_presentation.toolboxStreamedAction(scratch, arguments_json)) orelse return null;
    const shown = (try toolbox.shownBuiltinRun(scratch, registry, .{ .id = "", .name = toolbox.tool_name, .arguments_json = source })) orelse return null;
    const spec = registry.lookup(shown.name) orelse return null;
    switch (ProvisionalToolStatuses.preflight(registry, shown.name) orelse return null) {
        .ineligible => return .{ .tool_name = shown.name, .activity_kind = spec.activity_kind, .label = null, .label_value = shown.name },
        .eligible => {},
    }
    // The target comes from the whole arguments once they parse, as the
    // call's start names it, and from the run's arguments while they stream
    // in, as a direct call's row reads its own.
    var action_label = spec.action_label;
    var activity_kind = spec.activity_kind;
    const target: ?[]const u8 = if (whole) parsed: {
        const args = tool_args.parseToolArgsObject(scratch, shown.arguments_json) catch break :parsed null;
        const presentation = tool_dispatch.presentationForArgs(spec.*, args);
        action_label = presentation.action_label;
        activity_kind = presentation.activity_kind;
        break :parsed tool_dispatch.presentationLabelValue(presentation, args);
    } else tooling_presentation.streamedRunLabelValue(spec.label_arg_kind, arguments_json);
    const value = target orelse "";
    if (value.len == 0) return .{ .tool_name = shown.name, .activity_kind = activity_kind, .label = null, .label_value = null };
    const encoded = try text_utils.encodeTerminalSafe(scratch, value, 240);
    return .{
        .tool_name = shown.name,
        .activity_kind = activity_kind,
        .label = try formatProvisionalProgressLabel(buf, action_label, encoded.bytes),
        .words = .{ .label = action_label, .value = encoded.bytes },
        .label_value = value,
    };
}

/// A streaming row's text with no style: the bullet, the action label and,
/// once the call names one, its value. A front end styles the same words,
/// which the row's event carries (`types.ToolRowWords`); the engine reads
/// no theme (plan row L18g-7).
fn formatProvisionalProgressLabel(
    buf: []u8,
    action_label: []const u8,
    label_value: ?[]const u8,
) ![]const u8 {
    if (label_value) |value| {
        if (buf.len < row_style_bytes) return error.NoSpaceLeft;
        return std.mem.print(buf[0 .. buf.len - row_style_bytes], "● {s} {s}", .{ action_label, value });
    }
    return std.mem.print(buf, "● {s}", .{action_label});
}

/// The bytes fx's terminals add when they style a streaming row that names a
/// value: a reset after the label, the value's color, and a reset after the
/// value (19 with fx's themes). A row's words leave room for them, so the row
/// a terminal draws fits the same 512 bytes as the words do.
const row_style_bytes = 19;

pub fn fileMutationDisplayPath(
    arena: Allocator,
    authority: command_admission.ToolExecutionAuthority,
) !?[]const u8 {
    return switch (authority) {
        .file_mutation => |file_authority| if (file_authority.prepared) |prepared|
            prepared.display_path
        else blk: {
            const encoded = try text_utils.encodeTerminalSafe(
                arena,
                file_authority.input.path(),
                diff.max_encoded_label_bytes,
            );
            break :blk encoded.bytes;
        },
        else => null,
    };
}

/// The handles under which a tool result keeps its full output or images.
fn savedOutputHandles(
    output_handle: ?[]const u8,
    tool_image_handle: ?[]const u8,
    command_output_replay: ?types.CommandOutputReplay,
) [3]?[]const u8 {
    return .{
        output_handle,
        tool_image_handle,
        if (command_output_replay) |replay| switch (replay) {
            .available => |descriptor| descriptor.handle,
            .unavailable => null,
        } else null,
    };
}

/// Finds which call saved an output among a running prompt's messages: the
/// newest tool result that keeps the handle, and the call that produced it.
pub const TurnSavedOutputSources = struct {
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    /// Message lists in conversation order, searched newest first.
    turns: []const []const types.ChatMessage,

    /// Returns the terminal-safe name of the call that saved `handle`, or null
    /// when no message still holds it. The arena owns the returned text.
    pub fn find(self: TurnSavedOutputSources, arena: Allocator, handle: []const u8) !?[]const u8 {
        var turn_index = self.turns.len;
        while (turn_index > 0) {
            turn_index -= 1;
            const messages = self.turns[turn_index];
            var message_index = messages.len;
            while (message_index > 0) {
                message_index -= 1;
                const message = messages[message_index];
                if (message.role != .tool) continue;
                const memory = message.tool_result_memory orelse continue;
                if (!holdsHandle(savedOutputHandles(memory.output_handle, memory.tool_image_handle, memory.command_output_replay), handle)) continue;
                const source = self.findCall(message.tool_call_id orelse return null) orelse return null;
                return tooling_presentation.savedOutputSourceLabel(arena, self.registry, self.workspace_root, source);
            }
        }
        return null;
    }

    fn findCall(self: TurnSavedOutputSources, call_id: []const u8) ?ToolCall {
        var turn_index = self.turns.len;
        while (turn_index > 0) {
            turn_index -= 1;
            const messages = self.turns[turn_index];
            var message_index = messages.len;
            while (message_index > 0) {
                message_index -= 1;
                const message = messages[message_index];
                if (message.role != .assistant) continue;
                for (message.tool_calls) |call| {
                    if (std.mem.eql(u8, call.id, call_id)) return call;
                }
            }
        }
        return null;
    }
};

/// Names of the calls whose saved output later `read_tool_result` calls read,
/// recorded while a saved conversation replays in order and keyed by output
/// handle. Owns its keys and names; free them with `deinit`.
pub const ReplayedSavedOutputSources = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *ReplayedSavedOutputSources, alloc: Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        self.map.deinit(alloc);
    }

    /// Records `call` under each handle that keeps `result`'s output. A later
    /// call saving the same handle wins.
    pub fn record(
        self: *ReplayedSavedOutputSources,
        alloc: Allocator,
        registry: tool_dispatch.Registry,
        workspace_root: []const u8,
        call: ToolCall,
        result: types.PersistedToolResult,
    ) Allocator.Error!void {
        const handles = savedOutputHandles(result.output_handle, result.tool_image_handle, result.command_output_replay);
        for (handles) |maybe_handle| {
            if (maybe_handle != null) break;
        } else return;
        const label = (try tooling_presentation.savedOutputSourceLabel(alloc, registry, workspace_root, call)) orelse return;
        defer alloc.free(label);
        for (handles) |maybe_handle| {
            const handle = maybe_handle orelse continue;
            const owned_handle = try alloc.dupe(u8, handle);
            errdefer alloc.free(owned_handle);
            const owned_label = try alloc.dupe(u8, label);
            errdefer alloc.free(owned_label);
            const gop = try self.map.getOrPut(alloc, owned_handle);
            if (gop.found_existing) {
                alloc.free(owned_handle);
                alloc.free(gop.value_ptr.*);
            }
            gop.value_ptr.* = owned_label;
        }
    }

    /// The name of the call that saved `handle`, borrowed from the map, for
    /// `readToolResultDisplayTarget`.
    pub fn find(self: *const ReplayedSavedOutputSources, _: Allocator, handle: []const u8) error{}!?[]const u8 {
        return self.map.get(handle);
    }
};

fn holdsHandle(handles: [3]?[]const u8, handle: []const u8) bool {
    for (handles) |candidate| {
        if (std.mem.eql(u8, candidate orelse continue, handle)) return true;
    }
    return false;
}

/// Row text for a `read_tool_result` call: what it reads, and the earlier
/// call whose output that is when `sources.find(arena, handle)` still knows
/// it. Returns null for other tools. The arena owns the returned text.
pub fn readToolResultDisplayTarget(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
    sources: anytype,
) !?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .read_tool_result) return null;
    const source = if (try read_result_presentation.requestedHandle(arena, call.arguments_json)) |handle|
        try sources.find(arena, handle)
    else
        null;
    return try read_result_presentation.displayTarget(arena, call.arguments_json, source);
}

test "read_tool_result rows name the earlier call whose output they read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = test_builtin_tools.advertisement_set.registry;
    const replay = "fx-command-replay-0123.bin";
    const earlier_turn = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{.{
            .id = "read-1",
            .name = "read_file",
            .arguments_json = "{\"path\":\"src/main.zig\"}",
        }} },
        .{ .role = .tool, .tool_call_id = "read-1", .tool_result_memory = .{ .output_handle = "result-read_file-1.txt" } },
    };
    const current_turn = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{.{
            .id = "run-1",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}",
        }} },
        .{ .role = .tool, .tool_call_id = "run-1", .tool_result_memory = .{
            .command_output_replay = .{ .available = .{ .handle = replay, .framed_bytes = 64 } },
        } },
    };
    const sources: TurnSavedOutputSources = .{
        .registry = registry,
        .workspace_root = "/workspace",
        .turns = &.{ earlier_turn[0..], current_turn[0..] },
    };
    const cases = [_]struct { arguments_json: []const u8, expected: ?[]const u8 }{
        .{ .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"start_byte\":9}}", .expected = "more output from zig build test" },
        .{ .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}", .expected = "zig build test output for \"error:\"" },
        // The model may drop the `.txt` that `validate` restores.
        .{ .arguments_json = "{\"request\":{\"handle\":\"result-read_file-1\"}}", .expected = "more output from src/main.zig" },
        .{ .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-ffff.bin\"}}", .expected = null },
        .{ .arguments_json = "{\"request\":{\"handle\":\"T5\"}}", .expected = "earlier tool call T5" },
    };
    for (cases) |case| {
        const call: ToolCall = .{ .id = "page", .name = "read_tool_result", .arguments_json = case.arguments_json };
        const target = try readToolResultDisplayTarget(arena, registry, call, sources);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, target orelse return error.TestExpectedDisplayTarget);
        } else {
            try std.testing.expect(target == null);
        }
    }
    const other: ToolCall = .{ .id = "grep", .name = "grep_files", .arguments_json = "{\"pattern\":\"x\"}" };
    try std.testing.expect(try readToolResultDisplayTarget(arena, registry, other, sources) == null);
}

/// The command placement that admission approved for `authority`, or null when
/// `authority` is not a command authority.
pub fn commandPlacementFromAuthority(
    authority: ?command_admission.ToolExecutionAuthority,
) ?types.CommandPlacement {
    const value = authority orelse return null;
    return switch (value) {
        .run_command => |command_auth| switch (command_auth) {
            .direct_only => |fingerprint| fingerprint.placement,
            .shell_allowed => |allowed| allowed.fingerprint.placement,
        },
        .ordinary, .file_mutation, .vision_paths => null,
    };
}

/// Whether `name` is a dynamic tool the step offered that the host's MCP host
/// has now, by the host's own test (`dynamic_tool_available`), which its
/// describe hooks word the row by. A name the tool registry knows is no
/// dynamic tool, so the host is not asked.
fn dynamicToolAvailable(hooks: *const AgentRuntimeDeps, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    if (hooks.tool_registry.lookup(name) != null) return false;
    const available = hooks.dynamic_tool_available orelse return false;
    return available(hooks.ctx, name, advertised_dynamic_tool_names);
}

pub noinline fn startToolVisibleLifecycle(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    presentation_group_id: ?types.ToolPresentationGroupId,
    call: ToolCall,
    display_target: ?[]const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !bool {
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    if (activity_kind == .ask) return false;
    const redacted_arguments = try text_utils.maskSecrets(arena, call.arguments_json);
    const mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names);
    const activity_line = try startRow(.ofHooks(hooks), arena, call, display_target, mcp_tool_available);
    // A target is a fact for every client, so it is named from the masked arguments, as the
    // card's `rawInput` is, and a display target has its secrets masked too.
    var masked_call = call;
    masked_call.arguments_json = redacted_arguments;
    if (call.resolved_display_target) |value| masked_call.resolved_display_target = try text_utils.maskSecrets(arena, value);
    const masked_display_target = if (display_target) |value| try text_utils.maskSecrets(arena, value) else null;
    const target = if (call.argument_integrity == .valid) try tooling_presentation.plainActionTarget(arena, .{
        .tool_registry = hooks.tool_registry,
        .call = masked_call,
        .display_target = masked_display_target,
        .command_placement = call.command_placement,
    }) else null;
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .presentation_group_id = presentation_group_id,
        .reconciles_provisional_call_id = call.provisional_id,
        .tool_name = call.name,
        .activity_kind = activity_kind,
        .arguments_json = redacted_arguments,
        .place_after_current_transcript = false,
        .resolved_display_target = call.resolved_display_target,
        .command_placement = call.command_placement,
        .target = target,
        .local_arguments_json = call.arguments_json,
        .mcp_tool_available = mcp_tool_available,
        .display_target = masked_display_target,
        .local_display_target = display_target,
        .argument_integrity = call.argument_integrity,
    } } } });
    if (activity_line) |line| {
        try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .progress = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .text = line,
        } } } });
    }
    return true;
}

/// Ends a call that a permission check denied for `reason`, with the
/// reason's own label.
pub fn finishPermissionDeniedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    reason: types.ToolPermissionDenialReason,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    return finishDeniedToolStatusInternal(
        hooks,
        arena,
        turn_id,
        call,
        status_started,
        display_target,
        runtime_tool_admission.permissionDeniedStatusLabel(reason),
        runtime_tool_admission.deniedOutcomeReason(reason),
        null,
        advertised_dynamic_tool_names,
        null,
        null,
        null,
    );
}

/// How core ends a call that no permission check denied and no check
/// stopped: cancelled, or failed. A denial always carries its reason
/// (`finishPermissionDeniedToolStatus`, `finishPermissionDeniedCall`,
/// `settleNotExecutedCall`), so no other way ends a call as denied.
pub const UnrunEnd = enum {
    cancelled,
    failed,

    fn label(self: UnrunEnd) []const u8 {
        return switch (self) {
            .cancelled => "Cancelled",
            .failed => "Failed",
        };
    }
};

pub fn finishDeniedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    end: UnrunEnd,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    return finishDeniedToolStatusInternal(
        hooks,
        arena,
        turn_id,
        call,
        status_started,
        display_target,
        end.label(),
        null,
        null,
        advertised_dynamic_tool_names,
        null,
        null,
        null,
    );
}

fn finishDeferredToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    const facts: types.ToolOutcomeFacts = .{ .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names) };
    const line = try outcomeRow(.ofHooks(hooks), arena, .{
        .call = call,
        .activity_kind = activityKindForCall(arena, hooks.tool_registry, call),
        .kind = .deferred,
        .facts = facts,
    });
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .outcome = .{
            .kind = .deferred,
            .summary = line,
        },
        .facts = facts,
    } } } });
}

fn finishDeniedToolStatusInternal(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    label: []const u8,
    reason: ?types.ToolOutcomeReason,
    not_executed_cause: ?types.NotExecutedCause,
    advertised_dynamic_tool_names: []const []const u8,
    safe_result: ?[]const u8,
    result_memory: ?types.ToolResultMemory,
    command_result_json: ?[]const u8,
) !void {
    if (!status_started) return;
    const kind: types.ToolOutcomeKind = if (std.mem.eql(u8, label, "Cancelled"))
        .cancelled
    else if (std.mem.eql(u8, label, "Failed"))
        .failed
    else
        .denied;
    const facts: types.ToolOutcomeFacts = .{
        .reason = reason,
        .not_executed_cause = not_executed_cause,
        .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names),
    };
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    const denied_line = try outcomeRow(.ofHooks(hooks), arena, .{
        .call = call,
        .display_target = display_target,
        .activity_kind = activity_kind,
        .kind = kind,
        .facts = facts,
    });
    const command_artifact_handle = if (activity_kind == .command)
        try commandArtifactHandle(arena, command_result_json)
    else
        null;
    const presentation_memory: ?types.ToolResultMemory = if (result_memory != null or call.command_placement != null) blk: {
        var memory = result_memory orelse types.ToolResultMemory{};
        if (call.command_placement) |placement| memory.command_placement = placement;
        break :blk memory;
    } else null;
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = kind,
                .summary = denied_line,
            },
            .facts = facts,
            .result = safe_result,
            .result_memory = presentation_memory,
            .command_artifact_handle = command_artifact_handle,
        },
    } } });
}

pub fn finishCancelledToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    result: ToolExecutionResult,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    const stopped_waiting = try isShellWaitCall(arena, call);
    const facts: types.ToolOutcomeFacts = .{
        .reason = if (stopped_waiting) .stopped_waiting else null,
        .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names),
    };
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    const line = try outcomeRow(.ofHooks(hooks), arena, .{
        .call = call,
        .display_target = display_target,
        .activity_kind = activity_kind,
        .kind = .cancelled,
        .facts = facts,
    });
    const command_activity = activity_kind == .command;
    const shell_command = command_activity and std.mem.eql(u8, call.name, "shell");
    const command_artifact_handle = if (command_activity and !shell_command)
        commandArtifactHandle(arena, result.command_result_json) catch |err| blk: {
            debug_trace.logf("tool", "cancelled command artifact handle omitted err={s}", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    const cancelled_memory: ?types.ToolResultMemory = if (result.tool_result_memory != null or call.command_placement != null) blk: {
        var memory = result.tool_result_memory orelse types.ToolResultMemory{};
        if (call.command_placement) |placement| memory.command_placement = placement;
        break :blk memory;
    } else null;
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .outcome = .{
            .kind = .cancelled,
            .summary = line,
        },
        .facts = facts,
        .result_memory = cancelled_memory,
        .command_artifact_handle = command_artifact_handle,
    } } } });
}

fn isShellWaitCall(arena: Allocator, call: ToolCall) Allocator.Error!bool {
    if (!std.mem.eql(u8, call.name, "shell")) return false;
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        call.arguments_json,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();
    const outer = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    const object = (try tool_args.unwrapRequest(parsed.arena.allocator(), outer)) orelse return false;
    const action = switch (object.get("action") orelse return false) {
        .string => |value| value,
        else => return false,
    };
    return std.mem.eql(u8, action, "wait");
}

pub fn publishSubagentCompletionPreview(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    result: ToolExecutionResult,
    advertised_dynamic_tool_names: []const []const u8,
) !bool {
    if (!std.mem.eql(u8, call.name, "subagent")) return false;
    const subagent = try subagentOutcomeFacts(arena, call, result);
    const line = try subagentPreviewRow(.ofHooks(hooks), arena, .{
        .call = call,
        .activity_kind = activityKindForCall(arena, hooks.tool_registry, call),
        .kind = if (result.status == .success) .completed else .failed,
        .facts = .{
            .subagent = subagent,
            .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names),
        },
        .result_text = result.model_output,
    });
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{ .progress = .{
        .id = .{ .turn_id = turn_id, .call_id = call.id },
        .text = line,
        .subagent_preview = .{
            .kind = if (result.status == .success) .completed else .failed,
            .error_code = try tooling_presentation.subagentErrorCode(arena, result.model_output),
            .subagent = subagent,
        },
    } } } });
    return true;
}

pub fn finishExecutedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    result: ToolExecutionResult,
    safe_result: []const u8,
    result_memory: types.ToolResultMemory,
    diff_entry: ?DiffEntryPayload,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    const activity_kind = activityKindForCall(arena, hooks.tool_registry, call);
    const command_decision = if (activity_kind == .command)
        (try commandOutcomeDecision(arena, result_memory.command_process_presentation)) orelse
            try runningCommandDecision(arena, call, result.model_output)
    else
        null;
    const terminal_action_decision = if (std.mem.eql(u8, call.name, "shell"))
        try terminalActionOutcomeDecision(arena, result_memory.terminal_action_presentation)
    else
        null;
    const outcome_decision = command_decision orelse terminal_action_decision;
    // Only the prepared display text is shown: `prepareToolExecutionOutput`
    // sanitizes it and leaves it out when the result was truncated, so the
    // row and Ctrl+O stay within `max_tool_result_bytes`.
    const display_result = if (result.status == .failure)
        result_memory.display_output orelse safe_result
    else
        safe_result;
    var facts: types.ToolOutcomeFacts = .{
        .web_fetch = result.web_fetch_completion,
        .web_search = result.web_search_completion,
        .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names),
    };
    if (command_decision != null) {
        commandFacts(&facts, result_memory.command_process_presentation);
    } else if (terminal_action_decision != null) {
        terminalActionFacts(&facts, result_memory.terminal_action_presentation.?);
    }
    facts.subagent = try subagentOutcomeFacts(arena, call, result);
    const kind: types.ToolOutcomeKind = if (outcome_decision) |decision|
        decision.outcome
    else if (result.status == .success)
        .completed
    else
        .failed;
    const subagent_line = if (facts.subagent) |subagent|
        try tooling_presentation.subagentStatusLineFromFacts(arena, call, subagent)
    else
        null;
    if (subagent_line == null and outcome_decision == null) switch (result.status) {
        .success => if (file_mutation_contract.resultIsNoop(call.name, result.model_output)) {
            facts.reason = .unchanged;
            facts.message = (try text_utils.encodeTerminalSafeInline(arena, result.model_output, 256)).bytes;
        },
        .failure => try failureFacts(arena, &facts, call, result, display_result, advertised_dynamic_tool_names),
    };
    const line = try outcomeRow(.ofHooks(hooks), arena, .{
        .call = call,
        .display_target = display_target,
        .activity_kind = activity_kind,
        .kind = kind,
        .facts = facts,
        .noop_text = result.model_output,
        .result_text = display_result,
        .diff_stats = if (diff_entry) |payload| .{ .additions = payload.additions, .deletions = payload.deletions } else null,
    });
    const shell_command = activity_kind == .command and
        std.mem.eql(u8, call.name, "shell");
    const presentation_result = try presentedToolResult(
        arena,
        call,
        activity_kind,
        if (shell_command) (result_memory.display_output orelse result.model_output) else display_result,
    );
    var presentation_memory = result_memory;
    if (shell_command or (result.status == .failure and result_memory.display_output != null)) {
        presentation_memory.output_handle = null;
        presentation_memory.preview = presentation_result;
    }
    if (shell_command) {
        presentation_memory.notice = try tool_result_notice.visibleNotice(arena, result.model_output);
    }
    if (call.command_placement) |placement| {
        presentation_memory.command_placement = placement;
    }
    const command_artifact_handle = if (activity_kind == .command and
        !shell_command)
        try commandArtifactHandle(arena, result.command_result_json)
    else
        null;
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = kind,
                .summary = line,
            },
            .result = presentation_result,
            .result_memory = presentation_memory,
            .command_artifact_handle = command_artifact_handle,
            .check_found_command_ended = shell_command and try checkFoundCommandEnded(arena, call, result.model_output),
            .resolved_path = readFileResolvedPath(call, result.status == .success, safe_result),
            .facts = facts,
        },
    } } });
}

/// The facts of a failed call's end that its row words after its label: a
/// `shell` session that ended with fx, how many fields of a `shell` request
/// were invalid, or why it failed (`failureStatusDetail`).
fn failureFacts(
    arena: Allocator,
    facts: *types.ToolOutcomeFacts,
    call: ToolCall,
    result: ToolExecutionResult,
    display_result: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (std.mem.eql(u8, call.name, "shell")) {
        if (try tool_result_errors.isTerminalEndedFailure(arena, display_result)) {
            facts.reason = .ended_with_fx;
            return;
        }
        if (try tool_result_errors.inspectTerminalActionFieldCorrection(arena, display_result)) |correction| {
            facts.invalid_fields = correction.invalid_field_count;
            return;
        }
    }
    const detail = (try failureStatusDetail(arena, call, result, display_result, advertised_dynamic_tool_names)) orelse return;
    if (detail.len == 0) return;
    if (argumentsReason(call.argument_integrity)) |reason| {
        facts.reason = reason;
    } else {
        facts.message = detail;
    }
}

/// What words a row beyond its call's facts: the host's describe hooks,
/// which word a call's start, its success or a labelled end from the call
/// alone, the
/// renderer of a subagent's status line, and the colors of a change's
/// line counts.
pub const RowWords = struct {
    ctx: *anyopaque,
    describe_active: @FieldType(AgentRuntimeDeps, "describe_tool_action"),
    describe_completed: @FieldType(AgentRuntimeDeps, "describe_tool_action_completed"),
    describe_denied: @FieldType(AgentRuntimeDeps, "describe_tool_action_denied"),
    subagent_status_renderer: ?types.SubagentStatusRenderer = null,
    diff_marker_styles: runtime_deps.DiffMarkerStyles = .{},

    pub fn ofHooks(hooks: *const AgentRuntimeDeps) RowWords {
        return .{
            .ctx = hooks.ctx,
            .describe_active = hooks.describe_tool_action,
            .describe_completed = hooks.describe_tool_action_completed,
            .describe_denied = hooks.describe_tool_action_denied,
            .subagent_status_renderer = hooks.subagent_status_renderer,
            .diff_marker_styles = hooks.diff_marker_styles,
        };
    }
};

/// The subagent's status when its turn ended, which its row shows on a line
/// of its own. Only the subagent tool reports one, and its call reaches core
/// as a `subagent` call, a toolbox run of it too (`toolboxRunSubject`).
fn subagentStatus(facts: types.ToolOutcomeFacts) ?types.SubagentStatus {
    const subagent = facts.subagent orelse return null;
    return subagent.status;
}

/// The lines a call's change added and removed.
pub const DiffStats = struct {
    additions: usize,
    deletions: usize,
};

/// A call that ended, as a front end has it from the call's card and
/// outcome, which its row is worded from (`outcomeRow`).
pub const EndedCall = struct {
    call: ToolCall,
    display_target: ?[]const u8 = null,
    activity_kind: types.ToolActivityKind,
    kind: types.ToolOutcomeKind,
    facts: types.ToolOutcomeFacts,
    /// What the row of a file change that changed nothing reads, when
    /// `facts.reason` is `unchanged`: the tool's result.
    noop_text: []const u8 = "",
    /// The result a failed `subagent` call's label reads its error code from.
    result_text: []const u8 = "",
    diff_stats: ?DiffStats = null,
};

/// The row of a call that starts, from its card: what the host's describe
/// hook words for it, or null for a call whose arguments are no JSON object,
/// which has no start row.
pub fn startRow(words: RowWords, arena: Allocator, call: ToolCall, display_target: ?[]const u8, mcp_tool_available: bool) !?[]const u8 {
    if (call.argument_integrity != .valid) return null;
    return try words.describe_active(words.ctx, arena, call, display_target, mcp_tool_available);
}

/// The row of a call that only streamed, whose card never started, when it
/// ends: cancelled, or cut off at the output limit or by a broken connection
/// before it ran, naming what its streamed row named (`label`) or else its
/// tool; or failed on arguments that are no JSON object, naming its tool.
/// Null for any other end.
pub fn streamedEndRow(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
    label: ?[]const u8,
    kind: types.ToolOutcomeKind,
    reason: ?types.ToolOutcomeReason,
) !?[]const u8 {
    const tool = fallbackToolDisplay(registry, tool_name);
    if (kind == .failed) if (reason) |value| switch (value) {
        .invalid_json => return try arena.print("{s} failed: invalid JSON arguments", .{tool}),
        .non_object_arguments => return try arena.print("{s} failed: non-object arguments", .{tool}),
        else => {},
    };
    const named = (try text_utils.encodeTerminalSafe(arena, label orelse tool, diff.max_encoded_label_bytes)).bytes;
    return switch (kind) {
        .cancelled => try arena.print("Cancelled {s}", .{named}),
        .failed => if (reason) |value| switch (value) {
            .cut_off => try arena.print("Cut off at the output limit before {s} ran", .{named}),
            .connection_interrupted => try arena.print("Connection interrupted before {s} ran", .{named}),
            else => null,
        } else null,
        .completed, .denied, .deferred => null,
    };
}

/// The row of a call that ended, from its kind and facts: a deferred, denied
/// or cancelled call's label (`unrunLabel`), or the row of a call that ran
/// and completed or failed (`executedRow`). A deferred call's row names no
/// display target.
pub fn outcomeRow(words: RowWords, arena: Allocator, ended: EndedCall) ![]const u8 {
    const label = unrunLabel(ended.kind, ended.facts.reason) orelse return executedRow(words, arena, ended);
    const display_target = if (ended.kind == .deferred) null else ended.display_target;
    return words.describe_denied(words.ctx, arena, ended.call, display_target, label, ended.facts.mcp_tool_available);
}

/// The row a finished subagent call shows before core settles its end
/// (`publishSubagentCompletionPreview`): its end's row, with the glyph a
/// progress row puts before the subagent's own line.
pub fn subagentPreviewRow(words: RowWords, arena: Allocator, ended: EndedCall) ![]const u8 {
    const subagent = ended.facts.subagent orelse return executedRow(words, arena, ended);
    const line = (try tooling_presentation.subagentStatusLineFromFacts(arena, ended.call, subagent)) orelse
        return executedRow(words, arena, ended);
    const base = try arena.print("● {s}", .{line});
    const status = subagent.status orelse return base;
    return renderedSubagentSummary(words, arena, base, status);
}

/// The label of a deferred, denied or cancelled call's row, from its kind
/// and reason, or null for a call that completed or failed. A cancelled
/// `shell` action reads "Cancelled" too, as `terminalActionOutcomeDecision`
/// words it.
fn unrunLabel(kind: types.ToolOutcomeKind, reason: ?types.ToolOutcomeReason) ?[]const u8 {
    return switch (kind) {
        .deferred => types.context_deferred_tool_status_label,
        .denied => deniedLabel(reason),
        .cancelled => if (reason == .stopped_waiting) "Stopped waiting for" else "Cancelled",
        .completed, .failed => null,
    };
}

/// A denial's label, from its reason: "Not executed" for a call a check
/// stopped, or the permission denial's own label. Core ends a call as
/// denied only with one of these reasons (`UnrunEnd`); "Denied" stands for
/// any other.
fn deniedLabel(reason: ?types.ToolOutcomeReason) []const u8 {
    const value = reason orelse return "Denied";
    if (value == .not_executed) return types.deferred_tool_result_output;
    const denial = runtime_tool_admission.permissionDenialOfReason(value) orelse return "Denied";
    return runtime_tool_admission.permissionDeniedStatusLabel(denial);
}

/// The row of a call that ran and ended, from its facts: a subagent's own
/// line, a command's or a `shell` action's end (`outcomeDecisionFromFacts`),
/// or a plain success or failure, then a web fetch's, a web search's or a
/// subagent's details and a change's line counts.
fn executedRow(words: RowWords, arena: Allocator, ended: EndedCall) ![]const u8 {
    const call = ended.call;
    const facts = ended.facts;
    const subagent_line = if (facts.subagent) |subagent|
        try tooling_presentation.subagentStatusLineFromFacts(arena, call, subagent)
    else
        null;
    const base_line = if (subagent_line) |line|
        line
    else if (try outcomeDecisionFromFacts(arena, call, ended.activity_kind, ended.kind, facts)) |decision| blk: {
        const base = try words.describe_denied(words.ctx, arena, call, ended.display_target, decision.label, facts.mcp_tool_available);
        break :blk if (decision.detail) |detail|
            try arena.print("{s}: {s}", .{ base, detail })
        else
            base;
    } else if (ended.kind == .completed) blk: {
        if (facts.reason == .unchanged) break :blk ended.noop_text;
        break :blk try words.describe_completed(words.ctx, arena, call, ended.display_target, facts.mcp_tool_available);
    } else blk: {
        const base = try words.describe_denied(
            words.ctx,
            arena,
            call,
            ended.display_target,
            try tooling_presentation.subagentFailureLabel(call, ended.result_text),
            facts.mcp_tool_available,
        );
        if (std.mem.eql(u8, call.name, "shell")) {
            if (facts.reason == .ended_with_fx) break :blk try arena.print("{s} · ended when fx exited", .{base});
            if (facts.invalid_fields) |count| {
                break :blk try arena.print("{s} · {d} invalid field{s}", .{ base, count, if (count == 1) "" else "s" });
            }
        }
        const reason_detail: ?[]const u8 = if (facts.reason) |reason| switch (reason) {
            .invalid_json => "invalid JSON arguments",
            .non_object_arguments => "non-object arguments",
            else => null,
        } else null;
        const detail = reason_detail orelse facts.message orelse break :blk base;
        break :blk try arena.print("{s}: {s}", .{ base, detail });
    };
    const summary_line = if (facts.web_fetch) |completion|
        try formatWebFetchCompletion(arena, base_line, completion)
    else if (facts.web_search) |completion|
        try formatWebSearchCompletion(arena, base_line, completion)
    else if (subagentStatus(facts)) |status|
        renderedSubagentSummary(words, arena, base_line, status)
    else
        base_line;
    const stats = ended.diff_stats orelse return summary_line;
    return formatToolStatusWithStats(arena, summary_line, stats.additions, stats.deletions, words.diff_marker_styles);
}

/// What a `subagent` call's result says, with the subagent's status when its
/// turn ended, or null for any other call or a result that says nothing.
fn subagentOutcomeFacts(arena: Allocator, call: ToolCall, result: ToolExecutionResult) !?types.SubagentOutcomeFacts {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var subagent = try tooling_presentation.subagentResultFacts(arena, result.model_output);
    subagent.status = result.subagent_completion;
    if (subagent.ok == null and subagent.roster == null and subagent.delivery == null and !subagent.pending and subagent.status == null) return null;
    return subagent;
}

/// Why a call's arguments failed, or null for valid arguments.
fn argumentsReason(integrity: types.ToolArgumentIntegrity) ?types.ToolOutcomeReason {
    return switch (integrity) {
        .valid => null,
        .malformed_json => .invalid_json,
        .non_object_json => .non_object_arguments,
    };
}

/// The facts of a command's end that `commandOutcomeDecision` and
/// `runningCommandDecision` word: no process result means it still runs.
fn commandFacts(facts: *types.ToolOutcomeFacts, process: ?types.CommandProcessPresentation) void {
    const value = process orelse {
        facts.reason = .still_running;
        return;
    };
    switch (value) {
        .exit_code => |code| facts.exit_code = code,
        .signal => |signal| facts.signal = signal,
        .timed_out => facts.reason = .timed_out,
        .output_capture_failed => facts.reason = .output_capture_failed,
    }
}

/// The facts of a `shell` action's end that `terminalActionOutcomeDecision` words.
fn terminalActionFacts(facts: *types.ToolOutcomeFacts, action: types.TerminalActionPresentation) void {
    switch (action) {
        .returned => |returned| switch (returned) {
            .started => facts.reason = .started,
            .condition_met => facts.reason = .condition_met,
            .safety_ceiling => facts.reason = .wait_limit_reached,
            .cancelled => {},
            .exited => |code| facts.exit_code = code,
            .signal => |signal| facts.signal = signal,
        },
        .failed => |failed| if (failed != .cancelled) {
            facts.terminal_failure = failed;
        },
    }
}

/// The file a completed read_file call read, as core resolved it with
/// symlinks followed: the path its result names (`readPathOfResult`), in
/// the text the session saves, so a resumed row finds the same path. Null
/// for any other call, and for one that failed, whose path core never
/// resolved to a file.
fn readFileResolvedPath(call: ToolCall, succeeded: bool, saved_result: []const u8) ?[]const u8 {
    if (!succeeded or !std.mem.eql(u8, call.name, "read_file")) return null;
    return tool_result_display.readPathOfResult(saved_result);
}

test "a finished read tells the transcript the file core read" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    // The call named a symlink; core read the file it points to.
    const call = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    const output = "<path>real/real.md</path>\n<content>\n1\tok\n</content>";
    try finishExecutedToolStatus(&hooks, arena_state.allocator(), 4, call, true, null, .{ .status = .success, .model_output = output }, output, .{}, null, &.{});
    try std.testing.expectEqualStrings("real/real.md", capture.events.items[0].terminal.resolved_path.?);
    // A failed read, and a call of another tool, resolved no file.
    try finishExecutedToolStatus(&hooks, arena_state.allocator(), 4, call, true, null, .{ .status = .failure, .model_output = output }, output, .{}, null, &.{});
    try std.testing.expect(capture.events.items[1].terminal.resolved_path == null);
    const search = ToolCall{ .id = "search", .name = "grep_files", .arguments_json = "{\"pattern\":\"a\"}" };
    try finishExecutedToolStatus(&hooks, arena_state.allocator(), 4, search, true, null, .{ .status = .success, .model_output = output }, output, .{}, null, &.{});
    try std.testing.expect(capture.events.items[2].terminal.resolved_path == null);
}

test "shell lifecycle start and end carry command placement" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const call = ToolCall{
        .id = "shell-remote",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"uname -a\"}",
        .command_placement = .remote,
    };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, call, null, &.{}));
    try std.testing.expectEqual(@as(?types.CommandPlacement, .remote), capture.events.items[0].authoritative_started.command_placement);

    const out = "{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"Linux\\n\"}";
    try finishExecutedToolStatus(
        &hooks,
        arena,
        5,
        call,
        true,
        null,
        .{ .status = .success, .model_output = out },
        out,
        .{ .command_process_presentation = .{ .exit_code = 0 } },
        null,
        &.{},
    );
    try std.testing.expectEqual(@as(?types.CommandPlacement, .remote), capture.events.items[2].terminal.result_memory.?.command_placement);
}

// The wire carries a masked target; the leader TUI's own row and Ctrl+O
// keep the full command, so core hands them what the call has, in fields
// that no message writes: a streamed row's label, and a start's arguments
// and display target, from which the leader names the target as core does.
test "a call's start and a streamed row keep their unmasked target for the leader's own screen only" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    const shell = ToolCall{ .id = "shell", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo " ++ secret ++ "\"}" };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena_state.allocator(), 5, null, shell, null, &.{}));
    const started = capture.events.items[0].authoritative_started;
    try std.testing.expectEqualStrings("echo [redacted]", started.target orelse "");
    try std.testing.expectEqualStrings("echo " ++ secret, (try leaderStartTarget(arena_state.allocator(), started)) orelse "");
    const session = ToolCall{ .id = "session", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const before = capture.events.items.len;
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena_state.allocator(), 5, null, session, "deploy --token " ++ secret, &.{}));
    const resumed = capture.events.items[before].authoritative_started;
    try std.testing.expectEqualStrings("deploy --token [redacted]", resumed.display_target orelse "");
    try std.testing.expectEqualStrings("deploy --token " ++ secret, resumed.local_display_target orelse "");

    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const streamed_at = capture.events.items.len;
    try statuses.publish(&hooks, alloc, 5, "read_1", "read_file", .read, "Reading", "keys/" ++ secret ++ ".txt", null);
    const provisional = capture.events.items[streamed_at].provisional;
    try std.testing.expectEqualStrings("keys/[redacted]", provisional.target orelse "");
    try std.testing.expectEqualStrings("keys/" ++ secret ++ ".txt", provisional.local_target orelse "");
}

// A subagent call's streamed row keeps the name it already shows when the
// arguments so far do not hold it. That name is the tracked call's own, and
// recording the row replaces it, so the row's facts must not read it after.
test "a streamed subagent row that keeps its name names it after the call's record changes" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const metadata = ProvisionalToolStatuses.preflight(hooks.tool_registry, "subagent").?.eligible;
    try statuses.publish(&hooks, alloc, 5, "agent", "subagent", metadata.activity_kind, metadata.action_label, null, "{\"action\":\"message\",\"agent\":\"reviewer\",");
    try statuses.publish(&hooks, alloc, 5, "agent", "subagent", metadata.activity_kind, metadata.action_label, null, "{\"action\":\"message\",\"message\":\"go\"}");
    var named: usize = 0;
    for (capture.events.items) |event| switch (event) {
        .provisional => |provisional| {
            try std.testing.expectEqualStrings("reviewer", provisional.target orelse "");
            try std.testing.expectEqualStrings("reviewer", provisional.local_target orelse "");
            named += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), named);
}

// A streamed row can name the provider's label, which is argument text, so
// every client gets it masked and the leader gets it as the call has it. A
// toolbox run that the row shows as the tool it runs names the tool the model
// invoked. A client words the row from these facts as core does.
test "a streamed row names the provider's label and the tool the model invoked" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    const Find = struct {
        fn provisional(events: []const types.ToolLifecycleEvent, id: []const u8) !@FieldType(types.ToolLifecycleEvent, "provisional") {
            var index = events.len;
            while (index > 0) {
                index -= 1;
                switch (events[index]) {
                    .provisional => |value| if (std.mem.eql(u8, value.id.call_id, id)) return value,
                    else => {},
                }
            }
            return error.TestExpectedProvisional;
        }
    };

    try statuses.publish(&hooks, alloc, 5, "read_1", "read_file", .read, "Reading", "keys/" ++ secret ++ ".txt", null);
    const labelled = try Find.provisional(capture.events.items, "read_1");
    try std.testing.expectEqualStrings("keys/[redacted]", labelled.label_value orelse "");
    try std.testing.expectEqualStrings("keys/" ++ secret ++ ".txt", labelled.local_label_value orelse "");
    try std.testing.expect(labelled.invoked_tool == null);

    try statuses.publish(&hooks, alloc, 5, "read_2", "read_file", .read, "Reading", null, "{\"path\":\"notes.md\"}");
    const streamed = try Find.provisional(capture.events.items, "read_2");
    try std.testing.expect(streamed.label_value == null);
    try std.testing.expect(streamed.local_label_value == null);

    try statuses.publish(&hooks, alloc, 5, "box_1", "toolbox", activityKind(hooks.tool_registry, "toolbox"), eligibleActionLabel("toolbox"), null, "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}");
    const run = try Find.provisional(capture.events.items, "box_1");
    try std.testing.expectEqualStrings("glob_files", run.tool_name orelse "");
    try std.testing.expectEqualStrings("toolbox", run.invoked_tool orelse "");
}

// The leader TUI builds a card's row text from its facts with its own describe
// hooks, as core does, and those hooks read the call's arguments as the call
// has them; every message's arguments are masked, so core hands the leader the
// unmasked arguments in a field that no message writes.
test "a call's start and a streamed row keep their unmasked arguments for the leader's own screen only" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    const arguments = "{\"action\":\"run\",\"command\":\"echo " ++ secret ++ "\"}";
    const shell = ToolCall{ .id = "shell", .name = "shell", .arguments_json = arguments };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena_state.allocator(), 5, null, shell, null, &.{}));
    const started = capture.events.items[0].authoritative_started;
    try std.testing.expect(std.mem.find(u8, started.arguments_json orelse "", secret) == null);
    try std.testing.expectEqualStrings(arguments, started.local_arguments_json orelse "");

    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const streamed = "{\"path\":\"keys/" ++ secret ++ ".txt\",\"start_li";
    try statuses.publish(&hooks, alloc, 5, "read_1", "read_file", .read, "Reading", "keys/" ++ secret ++ ".txt", streamed);
    const provisional = capture.events.items[2].provisional;
    try std.testing.expect(provisional.arguments_json == null);
    try std.testing.expectEqualStrings(streamed, provisional.local_arguments_json orelse "");
}

// The leader TUI shows a call's start target where every other client shows
// the card's `target`. Core names both with the same function and encoding,
// from the call as it is and from its masked copy, so they differ only where a
// secret is masked. The display target comes from engine state no fact carries
// (a terminal session's command, the subagents the host runs now, a prepared
// change's path), so the leader cannot name it from its arguments alone.
const StartTargetCase = struct {
    name: []const u8,
    arguments: []const u8,
    display_target: ?[]const u8 = null,
    resolved_display_target: ?[]const u8 = null,
    malformed: bool = false,
};

fn startTargets(capture: *ProvisionalStatusTestCapture, arena: Allocator, case: StartTargetCase) !struct { target: ?[]const u8, local_target: ?[]const u8 } {
    const hooks = capture.hooks();
    var call = ToolCall{ .id = "call", .name = case.name, .arguments_json = case.arguments, .resolved_display_target = case.resolved_display_target };
    if (case.malformed) call.argument_integrity = .malformed_json;
    const before = capture.events.items.len;
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, call, case.display_target, &.{}));
    const started = capture.events.items[before].authoritative_started;
    return .{ .target = started.target, .local_target = try leaderStartTarget(arena, started) };
}

/// The start target the leader TUI names from its own fields, as core names
/// the card's masked `target`: `plainActionTarget` on the call's unmasked
/// arguments and display target. Null where the card names no target, as for
/// a subagent call or arguments that are no JSON object.
fn leaderStartTarget(arena: Allocator, started: @FieldType(types.ToolLifecycleEvent, "authoritative_started")) !?[]const u8 {
    if (started.target == null) return null;
    return tooling_presentation.plainActionTarget(arena, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = started.id.call_id,
            .name = started.tool_name,
            .arguments_json = started.local_arguments_json orelse "{}",
            .resolved_display_target = started.resolved_display_target,
            .command_placement = started.command_placement,
        },
        .display_target = started.local_display_target,
        .command_placement = started.command_placement,
    });
}

test "the leader's start target equals the card's target for a call with no secret" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const tail: [200]u8 = @splat('x');
    const cases = [_]StartTargetCase{
        // A saved output a later call reads names the call that made it.
        .{ .name = "read_file", .arguments = "{\"path\":\"a.md\"}", .resolved_display_target = "zig build test output" },
        .{ .name = "read_file", .arguments = "{\"path\":\"notes.md\"}" },
        .{ .name = "glob_files", .arguments = "{\"pattern\":\"*\\u001b[31m.md\"}" },
        .{ .name = "shell", .arguments = "{\"action\":\"run\",\"command\":\"printf '\\u001b[31m' && echo " ++ tail ++ "\"}" },
        .{ .name = "shell", .arguments = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .display_target = "npm run dev" },
        .{ .name = "write_file", .arguments = "{\"path\":\"a.txt\",\"content\":\"x\"}", .display_target = "src/a.txt" },
        .{ .name = "toolbox", .arguments = "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}" },
        .{ .name = "mcp_custom", .arguments = "{}" },
        .{ .name = "subagent", .arguments = "{\"action\":\"wait\"}", .display_target = "reviewer, builder" },
        .{ .name = "read_file", .arguments = "{\"path\":", .malformed = true },
    };
    for (cases) |case| {
        const targets = try startTargets(&capture, arena_state.allocator(), case);
        try std.testing.expectEqual(targets.target == null, targets.local_target == null);
        try std.testing.expectEqualStrings(targets.target orelse "", targets.local_target orelse "");
    }
}

test "the leader's start target differs from the card's target only where a secret is masked" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    const cases = [_]StartTargetCase{
        .{ .name = "read_file", .arguments = "{\"path\":\"keys/" ++ secret ++ ".txt\"}" },
        .{ .name = "shell", .arguments = "{\"action\":\"run\",\"command\":\"curl -H 'Authorization: Bearer " ++ secret ++ "' x\"}" },
        .{ .name = "shell", .arguments = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .display_target = "deploy --token " ++ secret },
        .{ .name = "write_file", .arguments = "{\"path\":\"a.txt\",\"content\":\"x\"}", .display_target = "keys/" ++ secret ++ ".txt" },
    };
    for (cases) |case| {
        const targets = try startTargets(&capture, arena, case);
        const local_target = targets.local_target orelse return error.TestExpectedLocalTarget;
        try std.testing.expect(std.mem.find(u8, local_target, secret) != null);
        try std.testing.expect(std.mem.find(u8, targets.target orelse "", secret) == null);
        try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, local_target), targets.target orelse "");
    }

    // A command past the row's 120-byte cut: the mask is shorter than the
    // secret, so the card's cut keeps that many more bytes of the command.
    const tail: [200]u8 = @splat('a');
    const long = try startTargets(&capture, arena, .{ .name = "shell", .arguments = "{\"action\":\"run\",\"command\":\"echo " ++ secret ++ " " ++ tail ++ "\"}" });
    const masked_local = try text_utils.maskSecrets(arena, long.local_target orelse "");
    const target = long.target orelse "";
    try std.testing.expect(std.mem.endsWith(u8, masked_local, "...") and std.mem.endsWith(u8, target, "..."));
    try std.testing.expect(std.mem.startsWith(u8, target, masked_local[0 .. masked_local.len - 3]));
    try std.testing.expectEqual(secret.len - "[redacted]".len, target.len - masked_local.len);
}

// Where a call has a display target, the card's `target` is that display
// target with its secrets masked for every tool but one: a file change's
// display path and a terminal session's command are terminal-safe already,
// so `target` holds them as they are. A subagent call that concerns every
// subagent names no target, while its display target is the roster the host
// lists, so only there does a masked display target differ from `target`.
test "a masked display target differs from the card's target only for a call that names the roster" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const secret = "sk-abcdefghijklmnopqrstuvwxyz123456";
    const same = [_]StartTargetCase{
        .{ .name = "write_file", .arguments = "{\"path\":\"a.txt\",\"content\":\"x\"}", .display_target = "src/a.txt" },
        .{ .name = "edit_file", .arguments = "{\"path\":\"a.txt\",\"old_string\":\"x\",\"new_string\":\"y\"}", .display_target = "src/\\x1b[31ma.txt" },
        .{ .name = "write_file", .arguments = "{\"path\":\"a.txt\",\"content\":\"x\"}", .display_target = "keys/" ++ secret ++ ".txt" },
        .{ .name = "shell", .arguments = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .display_target = "npm run dev" },
        .{ .name = "shell", .arguments = "{\"action\":\"stop\",\"session_id\":\"shell-1\"}", .display_target = "deploy --token " ++ secret },
    };
    for (same) |case| {
        const targets = try startTargets(&capture, arena, case);
        try std.testing.expectEqualStrings(try text_utils.maskSecrets(arena, case.display_target.?), targets.target orelse "");
    }
    const roster = try startTargets(&capture, arena, .{ .name = "subagent", .arguments = "{\"action\":\"wait\"}", .display_target = "reviewer, builder" });
    try std.testing.expect(roster.target == null);
}

// The leader TUI encodes a streamed row's label itself, at each use: the
// 240-byte cut of the row, and the 4 KiB cut of a row a cancel or a cut ends.
// Core hands it the label as the call has it, cut only where neither use can
// tell, so a label far past 4 KiB costs the push no more than its first bytes.
test "a streamed row's unmasked target keeps the label raw, cut where no use can tell" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    // A C1 control first, so the encoded label is longer than the raw one,
    // and a euro sign across the last byte core keeps.
    const middle: [4093]u8 = @splat('a');
    const tail: [1000]u8 = @splat('b');
    const label = "\xc2\x9b" ++ middle ++ "\xe2\x82\xac" ++ tail;
    const keep = diff.max_encoded_label_bytes + 1;
    const arguments = "{\"path\":\"" ++ label ++ "\",\"start_li";
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    try statuses.publish(&hooks, alloc, 5, "read_1", "read_file", .read, "Reading", null, arguments);
    const provisional = capture.events.items[0].provisional;
    const local_target = provisional.local_target orelse "";
    try std.testing.expectEqualStrings(label[0..keep], local_target);

    const row = (try text_utils.encodeTerminalSafe(arena, local_target, 240)).bytes;
    try std.testing.expectEqualStrings((try text_utils.encodeTerminalSafe(arena, label, 240)).bytes, row);
    try std.testing.expectEqualStrings(row, provisional.target orelse "");
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&buf, "Reading", row), capture.events.items[1].progress.text);

    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 5);
    const cut_row = (try text_utils.encodeTerminalSafe(arena, local_target, diff.max_encoded_label_bytes)).bytes;
    try std.testing.expectEqualStrings((try text_utils.encodeTerminalSafe(arena, label, diff.max_encoded_label_bytes)).bytes, cut_row);
    try std.testing.expectEqualStrings(try arena.print("Cancelled {s}", .{cut_row}), capture.events.items[2].terminal.outcome.summary);
}

// A front end words a card's row itself, from facts: what the call works on
// at its start, and how it ended at its end. Both hosts send the same facts,
// since core makes them, while each host words the summary its own way.
test "a call's start carries its target and its end the facts of how it ended" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, read, null, &.{}));
    try std.testing.expectEqualStrings("notes.md", capture.events.items[0].authoritative_started.target orelse "");
    const shell = ToolCall{ .id = "shell", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sh build.sh\"}" };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, shell, null, &.{}));
    try std.testing.expectEqualStrings("sh build.sh", capture.events.items[2].authoritative_started.target orelse "");

    const out = "{\"state\":\"completed\",\"exit_code\":2,\"output_delta\":\"\"}";
    try finishExecutedToolStatus(&hooks, arena, 5, shell, true, null, .{ .status = .success, .model_output = out }, out, .{ .command_process_presentation = .{ .exit_code = 2 } }, null, &.{});
    const exited = capture.events.items[4].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, exited.outcome.kind);
    try std.testing.expectEqual(@as(?i64, 2), exited.facts.exit_code);
    try std.testing.expect(exited.facts.reason == null and exited.facts.message == null);

    try finishExecutedToolStatus(&hooks, arena, 5, read, true, null, .{ .status = .failure, .model_output = "", .status_detail = "Expected 1 arguments, but got 3." }, "", .{}, null, &.{});
    try std.testing.expectEqualStrings("Expected 1 arguments, but got 3.", capture.events.items[5].terminal.facts.message orelse "");

    var malformed = read;
    malformed.argument_integrity = .malformed_json;
    try finishExecutedToolStatus(&hooks, arena, 5, malformed, true, null, .{ .status = .failure, .model_output = "" }, "", .{}, null, &.{});
    const invalid = capture.events.items[6].terminal.facts;
    try std.testing.expectEqual(@as(?types.ToolOutcomeReason, .invalid_json), invalid.reason);
    try std.testing.expect(invalid.message == null);

    try finishExecutedToolStatus(&hooks, arena, 5, shell, true, null, .{ .status = .failure, .model_output = "" }, "", .{ .terminal_action_presentation = .{ .failed = .session_not_found } }, null, &.{});
    try std.testing.expectEqual(@as(?types.TerminalFailurePresentation, .session_not_found), capture.events.items[7].terminal.facts.terminal_failure);

    try finishPermissionDeniedToolStatus(&hooks, arena, 5, read, true, null, .auto_denied, &.{});
    try std.testing.expectEqual(@as(?types.ToolOutcomeReason, .auto_denied), capture.events.items[8].terminal.facts.reason);
    // A cancelled or failed end is no denial, and names no reason.
    try finishDeniedToolStatus(&hooks, arena, 5, read, true, null, .failed, &.{});
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, capture.events.items[9].terminal.outcome.kind);
    try std.testing.expect(capture.events.items[9].terminal.facts.reason == null);
}

// The terminal words a user's and a policy's denial the same, but they are
// different facts, so each names its own reason. A row that streams names
// its target as soon as fx knows it.
test "a permission denial names its reason, and a streamed row its target" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), "src/main.zig", null);
    try std.testing.expectEqualStrings("src/main.zig", capture.events.items[0].provisional.target orelse "");
    try statuses.publish(&hooks, alloc, 7, "list_1", "glob_files", activityKind(hooks.tool_registry, "glob_files"), eligibleActionLabel("glob_files"), null, null);
    try std.testing.expect(capture.events.items[2].provisional.target == null);

    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    const reasons = [_]types.ToolPermissionDenialReason{ .user_denied, .policy_denied, .auto_denied, .review_caution, .review_evidence_incomplete, .review_unavailable, .permission_required };
    for (reasons, 0..) |reason, index| {
        try finishPermissionDeniedToolStatus(&hooks, arena, 5, read, true, null, reason, &.{});
        const terminal = capture.events.items[4 + index].terminal;
        try std.testing.expectEqual(types.ToolOutcomeKind.denied, terminal.outcome.kind);
        try std.testing.expectEqualStrings(@tagName(reason), if (terminal.facts.reason) |fact| @tagName(fact) else "");
    }
}

fn presentedToolResult(
    arena: Allocator,
    call: ToolCall,
    activity_kind: types.ToolActivityKind,
    safe_result: []const u8,
) Allocator.Error![]const u8 {
    if (activity_kind != .command or !std.mem.eql(u8, call.name, "shell")) {
        return safe_result;
    }
    return try managed_execution.modelOutputDelta(arena, safe_result) orelse
        safe_result;
}

test "shell command presentation projects output delta without changing other results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shell_call = ToolCall{
        .id = "shell-result",
        .name = "shell",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings(
        "visible output\n",
        try presentedToolResult(
            arena,
            shell_call,
            .command,
            "{\"output_delta\":\"visible output\\n\",\"exit_code\":0}",
        ),
    );
    const malformed = "not-json";
    try std.testing.expectEqualStrings(
        malformed,
        try presentedToolResult(arena, shell_call, .command, malformed),
    );
    const read_call = ToolCall{
        .id = "read-result",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings(
        "unchanged",
        try presentedToolResult(arena, read_call, .read, "unchanged"),
    );
}

pub const ToolOutcomeDecision = struct {
    outcome: types.ToolOutcomeKind,
    label: []const u8,
    detail: ?[]const u8 = null,
};

pub fn commandOutcomeDecision(
    arena: Allocator,
    presentation: ?types.CommandProcessPresentation,
) !?ToolOutcomeDecision {
    const value = presentation orelse return null;
    return switch (value) {
        .exit_code => |code| if (code == 0)
            .{ .outcome = .completed, .label = "Ran" }
        else
            .{
                .outcome = .failed,
                .label = try arena.print("Exited {d}", .{code}),
            },
        .signal => |signal| .{
            .outcome = .failed,
            .label = try arena.print("Signaled {d}", .{signal}),
        },
        .timed_out => .{ .outcome = .failed, .label = "Timed out" },
        .output_capture_failed => .{
            .outcome = .failed,
            .label = "Output capture failed",
        },
    };
}

/// The label of a shell `run` whose command was still running when the call
/// returned, such as when steering moved it to the background or its
/// `yield_time_ms` ran out. It has no exit status, so it must not read "Ran".
pub const still_running_label = "Still running";

/// The outcome of a shell `run` call whose result `output` reports
/// `"state":"running"`, or null for any other call or result.
pub fn runningCommandDecision(
    arena: Allocator,
    call: ToolCall,
    output: []const u8,
) !?ToolOutcomeDecision {
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    if (std.mem.find(u8, output, "\"running\"") == null) return null;
    // Only text that is not JSON gives no decision; running out of memory is
    // reported, so the row does not read "Ran" for a command that still runs.
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const action = tool_args.optionalStringArg(args, "action") orelse "run";
    if (!std.mem.eql(u8, action, "run")) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const state = parsed.object.get("state") orelse return null;
    if (state != .string or !std.mem.eql(u8, state.string, "running")) return null;
    return .{ .outcome = .completed, .label = still_running_label };
}

test "a shell run that returns its command running reads Still running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}" };
    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"steering_notice\":\"New steering arrived\"}";
    const decision = (try runningCommandDecision(arena, run, running)).?;
    try std.testing.expectEqualStrings(still_running_label, decision.label);
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, decision.outcome);

    const no_action = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"command\":\"sleep 30\"}" };
    try std.testing.expect((try runningCommandDecision(arena, no_action, running)) != null);

    const finished = "{\"session_id\":\"shell-1\",\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"running\"}";
    try std.testing.expect((try runningCommandDecision(arena, run, finished)) == null);
    const interact = ToolCall{ .id = "i", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    try std.testing.expect((try runningCommandDecision(arena, interact, running)) == null);
    const read = ToolCall{ .id = "r", .name = "read_file", .arguments_json = "{}" };
    try std.testing.expect((try runningCommandDecision(arena, read, running)) == null);
    try std.testing.expect((try runningCommandDecision(arena, run, "not json \"running\"")) == null);
}

/// Whether a shell check, an `interact` call that sends no input, found its
/// session's command ended, from the check's result `output`. A check that
/// found it passed reads `Observed`, as one does while the command runs on,
/// since the shell gives a check an exit status only when the command failed
/// (publishSnapshotMetadata in src/tools/shell/shell.zig).
pub fn checkFoundCommandEnded(arena: Allocator, call: ToolCall, output: []const u8) !bool {
    if (!std.mem.eql(u8, call.name, "shell")) return false;
    if (std.mem.find(u8, output, "\"completed\"") == null) return false;
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    if (!std.mem.eql(u8, action, "interact")) return false;
    if (tool_args.optionalStringArg(args, "chars")) |chars| if (chars.len > 0) return false;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    const state = parsed.object.get("state") orelse return false;
    return state == .string and std.mem.eql(u8, state.string, "completed");
}

test "a shell check finds its command ended only from a completed result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = ToolCall{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const passed = "{\"state\":\"completed\",\"exit_code\":0,\"duration_ms\":2004,\"output_delta\":\"CAPTURED_DONE\"}";
    try std.testing.expect(try checkFoundCommandEnded(arena, check, passed));
    const empty_chars = ToolCall{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\"}" };
    try std.testing.expect(try checkFoundCommandEnded(arena, empty_chars, passed));
    const failed = "{\"state\":\"completed\",\"exit_code\":1,\"output_delta\":\"\"}";
    try std.testing.expect(try checkFoundCommandEnded(arena, check, failed));

    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"running_ms\":30008,\"output_delta\":\"completed\"}";
    try std.testing.expect(!try checkFoundCommandEnded(arena, check, running));
    const stopped = "{\"state\":\"stopped\",\"signal\":15,\"output_delta\":\"completed\"}";
    try std.testing.expect(!try checkFoundCommandEnded(arena, check, stopped));
    const send = ToolCall{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"y\\n\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(arena, send, passed));
    const run = ToolCall{ .id = "r", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"true\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(arena, run, passed));
    const read = ToolCall{ .id = "f", .name = "read_file", .arguments_json = "{\"action\":\"interact\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(arena, read, passed));
    try std.testing.expect(!try checkFoundCommandEnded(arena, check, "not json \"completed\""));
}

test "a check tells the transcript it found its command ended and keeps its own status" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = ToolCall{ .id = "check", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const cases = [_]struct { output: []const u8, ended: bool }{
        .{ .output = "{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"done\"}", .ended = true },
        .{ .output = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"output_delta\":\"\"}", .ended = false },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        try finishExecutedToolStatus(
            &hooks,
            arena,
            3,
            check,
            true,
            null,
            .{ .status = .success, .model_output = case.output },
            case.output,
            .{ .output_bytes = case.output.len, .stored_output_bytes = case.output.len },
            null,
            &.{},
        );
        const terminal = capture.events.items[0].terminal;
        try std.testing.expectEqual(case.ended, terminal.check_found_command_ended);
        // The status line Ctrl+O, ACP, and `fx ask` show is the same either way.
        try std.testing.expectEqual(types.ToolOutcomeKind.completed, terminal.outcome.kind);
        try std.testing.expectEqualStrings("started shell", terminal.outcome.summary);
    }
}

fn checkRunningCommandDecisionAllocationFailures(alloc: Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const run = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}" };
    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\"}";
    const decision = (try runningCommandDecision(arena_state.allocator(), run, running)).?;
    try std.testing.expectEqualStrings(still_running_label, decision.label);
}

test "a running shell result reports out of memory instead of reading Ran" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkRunningCommandDecisionAllocationFailures,
        .{},
    );
}

pub fn terminalActionOutcomeDecision(
    arena: Allocator,
    presentation: ?types.TerminalActionPresentation,
) !?ToolOutcomeDecision {
    const value = presentation orelse return null;
    return switch (value) {
        .returned => |returned| switch (returned) {
            .started => .{ .outcome = .completed, .label = "Started" },
            .condition_met => .{ .outcome = .completed, .label = "Condition met for" },
            .safety_ceiling => .{ .outcome = .completed, .label = "Wait limit reached for" },
            .cancelled => .{ .outcome = .cancelled, .label = "Cancelled" },
            .exited => |code| try exitedDecision(arena, code),
            .signal => |signal| .{
                .outcome = .failed,
                .label = try arena.print("Terminated by signal {d}", .{signal}),
            },
        },
        .failed => |failed| if (failed == .cancelled)
            .{ .outcome = .cancelled, .label = "Cancelled" }
        else
            .{
                .outcome = .failed,
                .label = "Failed",
                .detail = failed.detail(),
            },
    };
}

fn exitedDecision(arena: Allocator, code: i64) !ToolOutcomeDecision {
    return .{
        .outcome = if (code == 0) .completed else .failed,
        .label = try arena.print("Exited {d}", .{code}),
    };
}

/// The label and kind a command's or a `shell` action's end gives its row,
/// from the facts core sends for it (`commandFacts`, `terminalActionFacts`),
/// as `commandOutcomeDecision`, `runningCommandDecision` and
/// `terminalActionOutcomeDecision` word them. A command's facts come first,
/// as core decides a command's end before a `shell` action's. A cancelled
/// `shell` action has no fact but its `kind`. Null when the facts name no
/// such end, and the row reads as a plain success or failure.
pub fn outcomeDecisionFromFacts(
    arena: Allocator,
    call: ToolCall,
    activity_kind: types.ToolActivityKind,
    kind: types.ToolOutcomeKind,
    facts: types.ToolOutcomeFacts,
) !?ToolOutcomeDecision {
    if (activity_kind == .command) {
        if (facts.exit_code) |code| return try commandOutcomeDecision(arena, .{ .exit_code = code });
        if (facts.signal) |signal| return try commandOutcomeDecision(arena, .{ .signal = signal });
        if (facts.reason) |reason| switch (reason) {
            .timed_out => return try commandOutcomeDecision(arena, .timed_out),
            .output_capture_failed => return try commandOutcomeDecision(arena, .output_capture_failed),
            .still_running => return .{ .outcome = .completed, .label = still_running_label },
            else => {},
        };
    }
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    if (facts.terminal_failure) |failure| return try terminalActionOutcomeDecision(arena, .{ .failed = failure });
    if (facts.reason) |reason| switch (reason) {
        .started => return try terminalActionOutcomeDecision(arena, .{ .returned = .started }),
        .condition_met => return try terminalActionOutcomeDecision(arena, .{ .returned = .condition_met }),
        .wait_limit_reached => return try terminalActionOutcomeDecision(arena, .{ .returned = .safety_ceiling }),
        else => {},
    };
    if (facts.exit_code) |code| return try exitedDecision(arena, code);
    if (facts.signal) |signal| return try terminalActionOutcomeDecision(arena, .{ .returned = .{ .signal = signal } });
    if (kind == .cancelled) return try terminalActionOutcomeDecision(arena, .{ .returned = .cancelled });
    return null;
}

fn failureStatusDetail(
    arena: Allocator,
    call: ToolCall,
    result: ToolExecutionResult,
    safe_result: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !?[]const u8 {
    switch (call.argument_integrity) {
        .malformed_json => return "invalid JSON arguments",
        .non_object_json => return "non-object arguments",
        .valid => {},
    }
    if (result.status_detail) |detail| {
        if (!std.mem.eql(u8, detail, "preflight failed")) return detail;

        if (file_mutation_contract.isToolName(call.name) and
            std.mem.startsWith(u8, safe_result, call.name))
        {
            const failure_prefix = " failed: ";
            const remainder = safe_result[call.name.len..];
            if (std.mem.startsWith(u8, remainder, failure_prefix)) {
                // Lines after the first carry detail for the model, such as
                // the text a failed edit most likely meant.
                const reason = remainder[failure_prefix.len..];
                const actionable = reason[0 .. std.mem.findScalar(u8, reason, '\n') orelse reason.len];
                if (actionable.len > 0 and
                    std.mem.findScalar(u8, actionable, '\r') == null)
                {
                    const masked = try text_utils.maskSecrets(arena, actionable);
                    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
                    return if (encoded.bytes.len == 0) detail else encoded.bytes;
                }
            }
        }

        if (safe_result.len == 0) return detail;
        const masked = try text_utils.maskSecrets(arena, safe_result);
        const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
        return if (encoded.bytes.len == 0) detail else encoded.bytes;
    }

    // An MCP call shows why it failed, made directly or through toolbox.
    const mcp_call = containsName(advertised_dynamic_tool_names, call.name) or
        if (try toolbox.carriedCall(arena, call.name, call.arguments_json)) |run| types.isMcpToolName(run.name) else false;
    if (!mcp_call) return null;
    return mcpFailureCause(arena, safe_result);
}

/// Why an MCP call failed, from the result the model got, for its status
/// line: terminal-safe, and null when the result says nothing. A resume
/// writes a saved call's line with it too, so the line reads as it did live.
pub fn mcpFailureCause(arena: Allocator, safe_result: []const u8) !?[]const u8 {
    if (safe_result.len == 0) return null;
    // A result over the cap is stored, and the model's copy is the head of the text in a preview block.
    // The cause comes from that head, as it does in the trace.
    const model_text = result_store.storedPreview(safe_result) orelse safe_result;
    const server_text = try mcpFailureEnvelopeText(arena, model_text) orelse model_text;
    // A refused call's parameters read as which fields and types, not as the
    // start of a protocol dump; the model still gets the server's own words.
    // The line shows what the server said, and no error's data, which only the model gets.
    const detail = try mcp_tool_result.invalidParamsCause(arena, server_text) orelse
        try mcp_tool_result.protocolErrorWithoutData(arena, server_text);
    const masked_detail = try text_utils.maskSecrets(arena, detail);
    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked_detail, 256);
    return if (encoded.bytes.len == 0) null else encoded.bytes;
}

fn mcpFailureEnvelopeText(
    arena: Allocator,
    safe_result: []const u8,
) Allocator.Error!?[]const u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        safe_result,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const envelope = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const payload = envelope.get("result") orelse envelope.get("error") orelse
        return null;
    const payload_object = switch (payload) {
        .object => |object| object,
        else => return null,
    };
    if (payload_object.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |item| {
                if (item != .object) continue;
                const text = item.object.get("text") orelse continue;
                if (text == .string and text.string.len > 0) {
                    const owned: []const u8 = try arena.dupe(u8, text.string);
                    return owned;
                }
            }
        }
    }
    const message = payload_object.get("message") orelse return null;
    if (message != .string or message.string.len == 0) return null;
    const owned: []const u8 = try arena.dupe(u8, message.string);
    return owned;
}

fn containsName(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, needle)) return true;
    }
    return false;
}

fn commandArtifactHandle(
    arena: Allocator,
    command_result_json: ?[]const u8,
) !?[]const u8 {
    const json = command_result_json orelse return null;
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, json, .{});
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const kind = switch (object.get("kind") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    if (!std.mem.eql(u8, kind, "command") and
        !std.mem.eql(u8, kind, "foreground")) return null;
    const output_file = switch (object.get("output_file") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const handle = std.Io.Dir.path.basename(output_file);
    if (!std.mem.startsWith(u8, handle, "fx-command-") or
        !std.mem.endsWith(u8, handle, ".log") or
        std.mem.endsWith(u8, handle, ".stdout.log") or
        std.mem.endsWith(u8, handle, ".stderr.log")) return null;
    const owned: []const u8 = try arena.dupe(u8, handle);
    return owned;
}

pub fn finishCommittedFileStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    preview: diff.FileChangePreview,
    /// The file the change wrote, resolved: `CommittedFileHandoff`'s
    /// tracker path.
    resolved_path: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    if (!status_started) return;
    const line = try outcomeRow(.ofHooks(hooks), arena, .{
        .call = call,
        .display_target = display_target,
        .activity_kind = activityKindForCall(arena, hooks.tool_registry, call),
        .kind = .completed,
        .facts = .{ .mcp_tool_available = dynamicToolAvailable(hooks, call.name, advertised_dynamic_tool_names) },
        .diff_stats = .{ .additions = preview.additions, .deletions = preview.deletions },
    });
    try hooks.emit(.{ .worker = .{ .tool_lifecycle = .{
        .terminal = .{
            .id = .{ .turn_id = turn_id, .call_id = call.id },
            .outcome = .{
                .kind = .completed,
                .summary = line,
            },
            .resolved_path = resolved_path,
        },
    } } });
}

test "a committed file change tells the transcript the file core resolved" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const call = ToolCall{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"./tsec/x.tse\"}" };
    try finishCommittedFileStatus(&hooks, arena_state.allocator(), 4, call, true, null, .{
        .path = "./tsec/x.tse",
        .lines = &.{},
        .additions = 1,
        .deletions = 2,
        .truncated = false,
    }, "/w/tsec/x.tse", &.{});
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqualStrings("/w/tsec/x.tse", terminal.resolved_path.?);
    // What Ctrl+O, ACP, and `fx ask` show of the call does not change.
    try std.testing.expect(terminal.result == null);
    try std.testing.expect(std.mem.startsWith(u8, terminal.outcome.summary, "started edit_file"));
}

fn renderedSubagentSummary(
    words: RowWords,
    arena: Allocator,
    base: []const u8,
    status: types.SubagentStatus,
) []const u8 {
    const renderer = words.subagent_status_renderer orelse return base;
    var buf: [256]u8 = undefined;
    const status_line = renderer.render(&buf, status);
    if (status_line.len == 0) return base;
    return arena.print("{s}\n  {s}", .{ base, status_line }) catch base;
}

fn formatWebSearchCompletion(arena: Allocator, base: []const u8, completion: types.WebSearchCompletion) ![]const u8 {
    return arena.print(
        "{s} \x1b[38;5;245m| {d} search{s} | {d}ms\x1b[0m",
        .{ base, completion.searches, if (completion.searches == 1) "" else "es", completion.duration_ms },
    );
}

fn formatWebFetchCompletion(arena: Allocator, base: []const u8, completion: types.WebFetchCompletion) ![]const u8 {
    const cache = if (completion.cache_hit) "cache hit" else "fetched";
    const artifact = switch (completion.artifact_state) {
        .none => "",
        .stored => " | artifact stored",
        .unavailable => " | artifact unavailable",
    };
    return arena.print(
        "{s} \x1b[38;5;245m| {s} | {d} bytes | HTTP {d} | {d}ms | {s}{s}\x1b[0m",
        .{ base, completion.url(), completion.bytes, completion.status, completion.duration_ms, cache, artifact },
    );
}

pub fn formatToolStatusWithStats(
    arena: Allocator,
    base: []const u8,
    additions: usize,
    deletions: usize,
    markers: runtime_deps.DiffMarkerStyles,
) ![]const u8 {
    const accent = "\x1b[38;5;252m";
    const dim = "\x1b[38;5;245m";
    const reset = "\x1b[0m";
    // Fall back to the neutral accent when no marker color is supplied.
    const add_style = if (markers.added.len != 0) markers.added else accent;
    const rem_style = if (markers.removed.len != 0) markers.removed else accent;
    if (additions > 0 and deletions > 0) {
        return arena.print("{s} {s}+{d}{s} {s}/{s} {s}-{d}{s}", .{ base, add_style, additions, reset, dim, reset, rem_style, deletions, reset });
    } else if (additions > 0) {
        return arena.print("{s} {s}+{d}{s}", .{ base, add_style, additions, reset });
    } else if (deletions > 0) {
        return arena.print("{s} {s}-{d}{s}", .{ base, rem_style, deletions, reset });
    }
    return base;
}

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.glob_files,
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.shell,
    test_builtin_tools.ask_user_question,
    test_builtin_tools.toolbox,
    test_builtin_tools.subagent,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };
const custom_activity_tool = blk: {
    var tool = test_builtin_tools.read_file;
    tool.name = "custom_activity";
    tool.action_label = "Custom activity";
    tool.activity_kind = .open;
    break :blk tool;
};
const custom_activity_registry = tool_dispatch.Registry{ .tools = &.{custom_activity_tool} };

const ProvisionalStatusTestCapture = struct {
    alloc: Allocator,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    fail_provisional: bool = false,
    fail_progress: bool = false,
    fail_terminal: bool = false,
    retain_events: bool = true,

    fn deinit(self: *ProvisionalStatusTestCapture) void {
        const worker_runtime = @import("../worker_runtime.zig");
        for (self.events.items) |event| worker_runtime.freeToolLifecycleEvent(self.alloc, event);
        self.events.deinit(self.alloc);
    }

    fn hooks(self: *ProvisionalStatusTestCapture) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = self.tool_registry,
            .append_runtime_context = noopAppendRuntimeContext,
            .request_tool_permission = noopRequestPermission,
            .describe_tool_action = describeToolAction,
            .describe_tool_action_completed = describeToolAction,
            .describe_tool_action_denied = describeDeniedToolAction,
            .permission_target_for_call = noopPermissionTarget,
            .execute_tool_call = noopExecuteToolCall,
            .publish_committed_file_handoff = noopPublishCommittedFileHandoff,
            .propagate_history_turn = noopPropagateHistoryTurn,
            .propagate_grant = noopPropagateGrant,
            .emit_event = captureTurnEvent,
            .format_tool_execution_error = noopFormatToolExecutionError,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(types.ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: review_contract.ReviewTurnContext, _: types.PermissionMode, _: []const types.PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn describeToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: bool) ![]const u8 {
        return arena.print("started {s}", .{call.name});
    }
    fn describeDeniedToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: bool) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) !call_permission.PermissionTarget {
        return .{ .path = try arena.dupe(u8, "") };
    }
    fn noopExecuteToolCall(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPublishCommittedFileHandoff(_: *anyopaque, _: @import("../../../host/tools/file_mutation.zig").CommittedFileHandoff) runtime_tool_contracts.SecondaryPublicationReport {
        return .{ .diff = .skipped, .tracker = .skipped };
    }
    fn noopPropagateHistoryTurn(_: *anyopaque, _: types.HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
    /// Keeps the tool lifecycle it is shown, and nothing else.
    fn captureTurnEvent(raw: *anyopaque, event: runtime_deps.TurnEvent) !void {
        switch (event) {
            .worker => |worker| if (worker == .tool_lifecycle) try captureToolLifecycle(raw, worker.tool_lifecycle),
            else => {},
        }
    }
    fn noopFormatToolExecutionError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return arena.print("{s}", .{@errorName(err)});
    }

    fn captureToolLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *ProvisionalStatusTestCapture = @ptrCast(@alignCast(raw));
        switch (event) {
            .provisional => if (self.fail_provisional) return error.TestProvisionalPublicationFailure,
            .progress => if (self.fail_progress) return error.TestProgressPublicationFailure,
            .terminal => if (self.fail_terminal) return error.TestTerminalPublicationFailure,
            else => {},
        }
        if (!self.retain_events) return;

        const worker_runtime = @import("../worker_runtime.zig");
        const owned = try worker_runtime.dupeToolLifecycleEvent(self.alloc, event);
        errdefer worker_runtime.freeToolLifecycleEvent(self.alloc, owned);
        try self.events.append(self.alloc, owned);
    }
};

fn testToolCall(id: []const u8, name: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = "{}" };
}

fn eligibleActionLabel(tool_name: []const u8) []const u8 {
    return switch (ProvisionalToolStatuses.preflight(test_tool_registry, tool_name) orelse unreachable) {
        .eligible => |metadata| metadata.action_label,
        .ineligible => unreachable,
    };
}

test "formatToolStatusWithStats accents the +/- counts and falls back to neutral" {
    const alloc = std.testing.allocator;

    const colored = try formatToolStatusWithStats(alloc, "Edited x", 3, 1, .{ .added = "[G]", .removed = "[R]" });
    defer alloc.free(colored);
    try std.testing.expect(std.mem.find(u8, colored, "[G]+3") != null);
    try std.testing.expect(std.mem.find(u8, colored, "[R]-1") != null);

    const neutral = try formatToolStatusWithStats(alloc, "Edited x", 3, 1, .{});
    defer alloc.free(neutral);
    try std.testing.expect(std.mem.find(u8, neutral, "\x1b[38;5;252m+3") != null);
    try std.testing.expect(std.mem.find(u8, neutral, "\x1b[38;5;252m-1") != null);
}

test "fallback tool display never exposes provider search backend names" {
    for ([_][]const u8{ "exa_search", "perplexity_search", "parallel_search" }) |name| {
        try std.testing.expectEqualStrings("web search", fallbackToolDisplay(test_tool_registry, name));
    }
    try std.testing.expectEqualStrings("tool call", fallbackToolDisplay(test_tool_registry, "read_file"));
    try std.testing.expectEqualStrings("tool call", fallbackToolDisplay(test_tool_registry, "run_command"));
    try std.testing.expectEqualStrings("mcp_custom", fallbackToolDisplay(test_tool_registry, "mcp_custom"));
}

test "provisional lifecycle preflight distinguishes unknown eligible and ineligible tools" {
    try std.testing.expect(ProvisionalToolStatuses.preflight(test_tool_registry, "unknown_tool") == null);

    for ([_][]const u8{ "ask_user_question", "write_file", "edit_file", "shell", "run_command" }) |name| {
        const preflight = ProvisionalToolStatuses.preflight(test_tool_registry, name) orelse return error.TestExpectedEqual;
        switch (preflight) {
            .ineligible => {},
            .eligible => return error.TestExpectedEqual,
        }
    }

    const preflight = ProvisionalToolStatuses.preflight(test_tool_registry, "read_file") orelse return error.TestExpectedEqual;
    switch (preflight) {
        .eligible => |metadata| try std.testing.expectEqualStrings("Reading", metadata.action_label),
        .ineligible => return error.TestExpectedEqual,
    }

    for ([_][]const u8{ "exa_search", "perplexity_search", "parallel_search" }) |name| {
        const provider_preflight = ProvisionalToolStatuses.preflight(test_tool_registry, name) orelse return error.TestExpectedEqual;
        switch (provider_preflight) {
            .eligible => |metadata| try std.testing.expectEqualStrings("Searching", metadata.action_label),
            .ineligible => return error.TestExpectedEqual,
        }
    }
}

test "stream start execution certainty follows provider ownership" {
    const provider_registry = tool_dispatch.Registry{
        .tools = &.{test_builtin_tools.web_search},
    };

    try std.testing.expect(!streamStartMayHaveExecutedAtProvider(
        test_tool_registry,
        "read_file",
    ));
    try std.testing.expect(streamStartMayHaveExecutedAtProvider(
        provider_registry,
        "web_search",
    ));
    try std.testing.expect(streamStartMayHaveExecutedAtProvider(
        test_tool_registry,
        "exa_search",
    ));
    try std.testing.expect(streamStartMayHaveExecutedAtProvider(
        test_tool_registry,
        "perplexity_search",
    ));
    try std.testing.expect(streamStartMayHaveExecutedAtProvider(
        test_tool_registry,
        "parallel_search",
    ));
}

test "only a provider-run tool that reads is safe to run again" {
    const writing_provider_tool = blk: {
        var spec = test_builtin_tools.web_search;
        spec.name = "provider_publish";
        spec.activity_kind = .write;
        break :blk spec;
    };
    const provider_registry = tool_dispatch.Registry{
        .tools = &.{ test_builtin_tools.web_search, writing_provider_tool, test_builtin_tools.read_file },
    };

    try std.testing.expect(providerToolOnlyReads(provider_registry, "web_search"));
    try std.testing.expect(providerToolOnlyReads(provider_registry, "exa_search"));
    try std.testing.expect(!providerToolOnlyReads(provider_registry, "provider_publish"));
    // A local tool is not a provider-run tool, and an unknown name is not
    // known to read.
    try std.testing.expect(!providerToolOnlyReads(provider_registry, "read_file"));
    try std.testing.expect(!providerToolOnlyReads(provider_registry, "unknown_tool"));
}

test "tool lifecycle uses activity metadata from the supplied registry" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{
        .alloc = alloc,
        .tool_registry = custom_activity_registry,
    };
    defer capture.deinit();
    const hooks = capture.hooks();

    const preflight = ProvisionalToolStatuses.preflight(hooks.tool_registry, "custom_activity") orelse return error.TestExpectedEqual;
    switch (preflight) {
        .eligible => |metadata| {
            try std.testing.expectEqualStrings("Custom activity", metadata.action_label);
            try std.testing.expectEqual(types.ToolActivityKind.open, metadata.activity_kind);
        },
        .ineligible => return error.TestExpectedEqual,
    }

    try std.testing.expect(try startToolVisibleLifecycle(
        &hooks,
        arena,
        1,
        null,
        testToolCall("custom_1", "custom_activity"),
        null,
        &.{},
    ));
    try std.testing.expectEqual(types.ToolActivityKind.open, capture.events.items[0].authoritative_started.activity_kind);
}

test "presentation grouping spans silent tool steps and splits on visible prose" {
    const first = presentationGroupForStep(null, 7, 11);
    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 11 },
        first,
    );
    const first_transition = transitionPresentationGroup(
        null,
        first,
        7,
        11,
        .{
            .has_visible_tool_calls = true,
            .has_visible_text = false,
            .saw_tool_start = false,
            .saw_visible_text_after_tool_start = false,
            .asked_question = false,
        },
    );
    const inherited = presentationGroupForStep(first_transition.active_group_id, 7, 12);
    try std.testing.expectEqual(first, inherited);

    const visible_transition = transitionPresentationGroup(
        first_transition.active_group_id,
        inherited,
        7,
        12,
        .{
            .has_visible_tool_calls = true,
            .has_visible_text = true,
            .saw_tool_start = false,
            .saw_visible_text_after_tool_start = false,
            .asked_question = false,
        },
    );
    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 12 },
        visible_transition.tool_group_id.?,
    );
    try std.testing.expectEqual(
        visible_transition.tool_group_id,
        visible_transition.active_group_id,
    );
}

test "visible prose after streamed tools closes the group for the next step" {
    const current = types.ToolPresentationGroupId{
        .turn_id = 7,
        .anchor_step_id = 11,
    };
    const transition = transitionPresentationGroup(
        current,
        current,
        7,
        11,
        .{
            .has_visible_tool_calls = true,
            .has_visible_text = true,
            .saw_tool_start = true,
            .saw_visible_text_after_tool_start = true,
            .asked_question = false,
        },
    );

    try std.testing.expectEqual(current, transition.tool_group_id.?);
    try std.testing.expect(transition.active_group_id == null);
}

test "a step that only asks a question closes the group for the calls after the answer" {
    const open = types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 11 };
    const asked = transitionPresentationGroup(
        open,
        open,
        7,
        12,
        .{
            .has_visible_tool_calls = false,
            .has_visible_text = false,
            .saw_tool_start = true,
            .saw_visible_text_after_tool_start = false,
            .asked_question = true,
        },
    );
    try std.testing.expect(asked.active_group_id == null);

    const after_answer = presentationGroupForStep(asked.active_group_id, 7, 13);
    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 13 },
        after_answer,
    );
}

test "calls in the step that asks keep the open group, and the group closes after it" {
    const open = types.ToolPresentationGroupId{ .turn_id = 7, .anchor_step_id = 11 };
    const transition = transitionPresentationGroup(
        open,
        open,
        7,
        12,
        .{
            .has_visible_tool_calls = true,
            .has_visible_text = false,
            .saw_tool_start = false,
            .saw_visible_text_after_tool_start = false,
            .asked_question = true,
        },
    );
    try std.testing.expectEqual(open, transition.tool_group_id.?);
    try std.testing.expect(transition.active_group_id == null);
}

test "provisional lifecycle formats labeled and unlabeled eligible tools" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), "src/main.zig", null);
    try statuses.publish(&hooks, alloc, 7, "list_1", "glob_files", activityKind(hooks.tool_registry, "glob_files"), eligibleActionLabel("glob_files"), null, null);

    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    switch (capture.events.items[0]) {
        .provisional => |event| {
            try std.testing.expectEqual(@as(u64, 7), event.id.turn_id);
            try std.testing.expectEqualStrings("read_1", event.id.call_id);
            try std.testing.expectEqualStrings("read_file", event.tool_name.?);
            try std.testing.expectEqual(types.ToolActivityKind.read, event.activity_kind);
        },
        else => return error.TestExpectedEqual,
    }
    // The row's text has no style; a front end styles its words.
    switch (capture.events.items[1]) {
        .progress => |event| {
            try std.testing.expectEqualStrings("● Reading src/main.zig", event.text);
            try std.testing.expectEqualStrings("Reading", event.words.?.label);
            try std.testing.expectEqualStrings("src/main.zig", event.words.?.value.?);
        },
        else => return error.TestExpectedEqual,
    }
    switch (capture.events.items[2]) {
        .provisional => |event| try std.testing.expectEqualStrings("list_1", event.id.call_id),
        else => return error.TestExpectedEqual,
    }
    switch (capture.events.items[3]) {
        .progress => |event| {
            try std.testing.expectEqualStrings("● Matching", event.text);
            try std.testing.expectEqualStrings("Matching", event.words.?.label);
            try std.testing.expect(event.words.?.value == null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "a provisional row carries its call's arguments once all of them have arrived" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const kind = activityKind(hooks.tool_registry, "read_file");
    const whole = "{\"path\":\"a.md\",\"start_line\":3}";

    // While they stream in, the row has none.
    try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", kind, eligibleActionLabel("read_file"), null, "{\"path\":\"a.md\",\"start_li");
    // The provider's finished call has them all.
    try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", kind, eligibleActionLabel("read_file"), "a.md", whole);

    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expect(capture.events.items[0].provisional.arguments_json == null);
    try std.testing.expectEqualStrings(whole, capture.events.items[2].provisional.arguments_json.?);
}

test "provisional toolbox labels read as what the call opens, runs, or searches" {
    // The stream's hint is the first string in the arguments, which may name
    // what a run runs or what a search looks for, so it never labels the row.
    // The action and its whole value label it as soon as they stream in.
    const Case = struct {
        arguments_json: ?[]const u8,
        label: []const u8,
        value: ?[]const u8 = null,
        /// The tool the row is for, when it differs from toolbox.
        tool_name: []const u8 = toolbox.tool_name,
        /// The call shows no row yet.
        hidden: bool = false,
    };
    const cases = [_]Case{
        .{ .arguments_json = null, .label = "Using", .hidden = true },
        .{ .arguments_json = "{\"run\":\"glob", .label = "Using", .hidden = true },
        .{ .arguments_json = "{}", .label = "Using", .hidden = true },
        // A run of a built-in tool reads as a direct call of it once that
        // call would name its target, and shows no row before then, so it
        // never reads as a bare verb.
        .{ .arguments_json = "{\"run\":\"glob_files\",\"argu", .label = "Matching", .hidden = true },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"no", .label = "Reading", .hidden = true },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"a\\\"b\"", .label = "Reading", .hidden = true },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\",\"off", .label = "Reading", .value = "notes.txt", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{}}", .label = "Reading", .hidden = true },
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"te", .label = tooling_presentation.mcp_running_label, .value = "mcp_fixture_echo" },
        // A name fx doesn't hold keeps toolbox's own row, which names it.
        .{ .arguments_json = "{\"run\":\"no_such_tool\",\"argu", .label = "Running", .value = "no_such_tool" },
        .{ .arguments_json = "{\"search\":\"list files\"", .label = "Searching toolbox", .value = "list files" },
        .{ .arguments_json = "{\"open\":\"fixture\",\"res", .label = "Opening", .value = "fixture" },
        // A streamed skill location reads as the skill's name, never the
        // opaque location.
        .{ .arguments_json = "{\"open\":\"skill:0123456789abcdef:6/ste-english\",\"res", .label = "Opening", .value = "ste-english" },
        .{ .arguments_json = "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}", .label = "Matching", .value = "*.md", .tool_name = "glob_files" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"notes.txt\\\"}\"}", .label = "Reading", .value = "notes.txt", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .label = tooling_presentation.mcp_running_label, .value = "mcp_fixture_echo" },
        .{ .arguments_json = "{\"search\":\"list files\"}", .label = "Searching toolbox", .value = "list files" },
        .{ .arguments_json = "{\"open\":\"fixture\"}", .label = "Opening", .value = "fixture" },
        // A skill's file reads as that file.
        .{ .arguments_json = "{\"open\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .label = "Reading skill resource", .value = "references/types.md" },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "glob_files", case.arguments_json);
        errdefer std.debug.print("arguments: {?s}\n", .{case.arguments_json});
        // A call that names nothing yet shows no row, so no bare "Using",
        // and it stays unnamed, so more arguments can name it.
        if (case.hidden) {
            try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
            try std.testing.expect(!statuses.has("toolbox_1"));
            try std.testing.expect(statuses.tracked.items[0].label_value == null);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        try std.testing.expectEqualStrings(case.tool_name, capture.events.items[0].provisional.tool_name.?);
        var expected_buf: [512]u8 = undefined;
        const expected = try formatProvisionalProgressLabel(&expected_buf, case.label, case.value);
        try std.testing.expectEqualStrings(expected, capture.events.items[1].progress.text);
        if (case.value) |value| {
            try std.testing.expectEqualStrings(value, statuses.tracked.items[0].label_value.?);
        } else {
            try std.testing.expect(statuses.tracked.items[0].label_value == null);
        }
    }
}

test "a streaming toolbox run of a built-in tool shows a row only when a direct call of it would" {
    const alloc = std.testing.allocator;
    // A direct write, edit, question, or shell call shows no row while its
    // arguments stream in, so a toolbox run of one shows none either, and
    // the call's own start shows it.
    for ([_][]const u8{
        "{\"run\":\"write_file\",\"argu",
        "{\"run\":\"edit_file\",\"arguments\":{\"path\":\"a.txt\"}}",
        "{\"run\":\"ask_user_question\",\"argu",
        "{\"run\":\"shell\",\"arguments\":{\"action\":\"run\",\"command\":\"ls\"}}",
    }) |arguments_json| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const kind = activityKind(hooks.tool_registry, toolbox.tool_name);
        const action = eligibleActionLabel(toolbox.tool_name);
        try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, kind, action, null, arguments_json);
        try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
        try std.testing.expect(!statuses.has("toolbox_1"));
        // More arguments name nothing new, so the row stays hidden.
        try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", arguments_json);
        try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
        // A stream that ends early settles no row it never showed.
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        if (std.mem.find(u8, arguments_json, "write_file") != null) {
            try statuses.finishUnmatchedRecoveryStarts(&hooks, alloc, arena_state.allocator(), 7, &.{});
        } else {
            try statuses.finishTrackedCancelled(&hooks, alloc, arena_state.allocator(), 7);
        }
        try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
        try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);
    }
}

test "a streaming builtin call's row names its target once that value arrives, and keeps it" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        tool: []const u8,
        partial: []const u8,
        named: ?[]const u8,
        value: []const u8 = "",
    }{
        .{ .tool = "read_file", .partial = "{\"pa", .named = "{\"path\":\"src/main.zig\",\"off", .value = "src/main.zig" },
        .{ .tool = "glob_files", .partial = "{\"pattern\":\"*.m", .named = "{\"pattern\":\"*.md\"", .value = "*.md" },
        // A value with an escape in it would read wrongly, so the row waits
        // for the call.
        .{ .tool = "read_file", .partial = "{\"path\":\"a\\\"b", .named = null },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        errdefer std.debug.print("tool: {s}\n", .{case.tool});
        const action = eligibleActionLabel(case.tool);
        try statuses.publish(&hooks, alloc, 7, "call_1", case.tool, activityKind(hooks.tool_registry, case.tool), action, null, null);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        var bare_buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&bare_buf, action, null), capture.events.items[1].progress.text);
        // Part of the value is not yet a value.
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", case.partial);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        const named = case.named orelse continue;
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", named);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
        try std.testing.expectEqualStrings("call_1", capture.events.items[2].provisional.id.call_id);
        var named_buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&named_buf, action, case.value), capture.events.items[3].progress.text);
        // The rest of the arguments stream in without another publication.
        const more = try std.mem.concat(alloc, u8, &.{ named, "\"" });
        defer alloc.free(more);
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", more);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    }
}

test "a streaming toolbox run's row shows once its tool and that tool's target arrive, and keeps it" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const kind = activityKind(hooks.tool_registry, toolbox.tool_name);
    const action = eligibleActionLabel(toolbox.tool_name);
    var named_buf: [512]u8 = undefined;
    // It reads as a direct glob_files call does once that call names its
    // pattern.
    const named = try formatProvisionalProgressLabel(&named_buf, "Matching", "*.md");

    // The call shows no row until its arguments name the tool it runs and
    // that tool's target.
    try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, kind, action, null, null);
    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
    try std.testing.expect(!statuses.has("toolbox_1"));
    for ([_][]const u8{
        // Part of the name is not yet a name.
        "{\"run\":\"glob",
        // The tool alone would read as a bare verb.
        "{\"run\":\"glob_files\",",
        "{\"run\":\"glob_files\",\"arguments\":{\"pat",
        "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.m",
    }) |arguments| {
        try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", arguments);
        try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
    }
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"");
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings("toolbox_1", capture.events.items[0].provisional.id.call_id);
    try std.testing.expectEqualStrings("glob_files", capture.events.items[0].provisional.tool_name.?);
    try std.testing.expectEqual(types.ToolActivityKind.list, capture.events.items[0].provisional.activity_kind);
    try std.testing.expectEqualStrings(named, capture.events.items[1].progress.text);
    try std.testing.expect(statuses.has("toolbox_1"));
    // The rest of the call streams in without another publication.
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\",\"pa");
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}");
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);

    // A search with no words yet may list one server's tools, so it waits.
    try statuses.publish(&hooks, alloc, 7, "toolbox_2", toolbox.tool_name, kind, action, null, null);
    const before = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_2", "{\"search\":\"\",\"server\":\"sl");
    try std.testing.expectEqual(before, capture.events.items.len);
}

test "a toolbox run streamed byte by byte never reads as a bare verb and names its tool's target once" {
    const alloc = std.testing.allocator;
    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.toolbox, test_builtin_tools.web_fetch, test_builtin_tools.web_search, test_builtin_tools.read_file };
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const cases = [_]struct { call: []const u8, tool: []const u8, label: []const u8, value: []const u8 }{
        .{ .call = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/page\"}}", .tool = "web_fetch", .label = "Fetching", .value = "http://127.0.0.1/page" },
        .{ .call = "{\"run\":\"web_search\",\"arguments\":{\"query\":\"zig release notes\"}}", .tool = "web_search", .label = "Searching", .value = "zig release notes" },
        .{ .call = "{\"arguments\":{\"path\":\"notes.txt\"},\"run\":\"read_file\"}", .tool = "read_file", .label = "Reading", .value = "notes.txt" },
    };
    for (cases) |case| {
        errdefer std.debug.print("call: {s}\n", .{case.call});
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const metadata = (ProvisionalToolStatuses.preflight(registry, toolbox.tool_name).?).eligible;
        try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, metadata.activity_kind, metadata.action_label, null, null);
        var named_buf: [512]u8 = undefined;
        const named = try formatProvisionalProgressLabel(&named_buf, case.label, case.value);
        // Every prefix the stream may stop at shows no row or the named one.
        for (1..case.call.len + 1) |end| {
            try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", case.call[0..end]);
            for (capture.events.items) |event| switch (event) {
                .progress => |progress| try std.testing.expectEqualStrings(named, progress.text),
                else => {},
            };
        }
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        try std.testing.expectEqualStrings(case.tool, capture.events.items[0].provisional.tool_name.?);
        try std.testing.expectEqualStrings(case.value, statuses.tracked.items[0].label_value.?);
    }
}

test "a streaming subagent call's row names its subagent once the name arrives, and keeps it" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const kind = activityKind(hooks.tool_registry, "subagent");
    const action = eligibleActionLabel("subagent");
    var named_buf: [512]u8 = undefined;
    const named = try formatProvisionalProgressLabel(&named_buf, action, "reviewer");

    try statuses.publish(&hooks, alloc, 7, "sub_1", "subagent", kind, action, null, null);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings("● Managing", capture.events.items[1].progress.text);
    // Part of the name is not yet a name.
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"revi");
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\"");
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("sub_1", capture.events.items[2].provisional.id.call_id);
    try std.testing.expectEqualStrings(named, capture.events.items[3].progress.text);
    // The rest of the call streams in without another publication.
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Review");
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    // The stream's final start keeps the name.
    try statuses.publish(&hooks, alloc, 7, "sub_1", "subagent", kind, action, null, "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Review it\"}}");
    try std.testing.expectEqualStrings(named, capture.events.items[5].progress.text);

    // A call without `request` starts with its action, which the stream's
    // hint would name; the row names its subagent instead.
    try statuses.publish(&hooks, alloc, 7, "sub_2", "subagent", kind, action, "message", "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"Run it\"}");
    var tester_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&tester_buf, action, "tester"), capture.events.items[7].progress.text);

    // Other tools and unknown calls are left alone.
    try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null);
    const before = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 7, "read_1", "{\"agent\":\"reviewer\"");
    try statuses.observeArguments(&hooks, alloc, 7, "missing", "{\"agent\":\"reviewer\"");
    try std.testing.expectEqual(before, capture.events.items.len);
}

test "provisional toolbox labels decode escaped UTF-8 and encode terminal controls before copying" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    {
        const json = try alloc.dupe(u8, "{\"open\":\"skill:opaque/location\",\"resource\":\"r/\\u00e9\\u4e2d\\\"\\u001b[31m\\n\\r\\t\\u0000\\u0080.md\"}");
        defer alloc.free(json);
        try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "skill:opaque/location", json);
    }
    try std.testing.expectEqualStrings(
        "● Reading skill resource r/é中\"\\x1b[31m\\x0a\\x0d\\x09\\x00\\u{0080}.md",
        capture.events.items[1].progress.text,
    );
    try std.testing.expectEqualStrings("r/é中\"\x1b[31m\n\r\t\x00\u{0080}.md", statuses.tracked.items[0].label_value.?);
}

test "provisional toolbox labels wait for the call when an encoded resource exceeds the progress buffer" {
    const alloc = std.testing.allocator;
    // The words leave room for the styles a terminal adds, so its row fits 512 bytes.
    const max_detail = 512 - row_style_bytes - "● Reading skill resource ".len;
    for ([_]usize{ max_detail, max_detail + 1, 512, 513, 4096 }) |len| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const resource = try alloc.alloc(u8, len);
        defer alloc.free(resource);
        @memset(resource, 'a');
        const json = try alloc.print("{{\"open\":\"skill:opaque/location\",\"resource\":\"{s}\"}}", .{resource});
        defer alloc.free(json);
        try statuses.publish(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "skill:opaque/location", json);
        if (len == max_detail) {
            const text = capture.events.items[1].progress.text;
            try std.testing.expectEqual(@as(usize, 512 - row_style_bytes), text.len);
            try std.testing.expectEqualStrings(resource, statuses.tracked.items[0].label_value.?);
        } else {
            // A label too long for the row names nothing, so the call shows
            // no row until it starts, rather than a bare "Using".
            try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
            try std.testing.expect(statuses.tracked.items[0].label_value == null);
            try std.testing.expect(!statuses.has("toolbox_1"));
        }
    }
}

test "provisional non-skill labels retain hints regardless of completed arguments" {
    const alloc = std.testing.allocator;
    for ([_]?[]const u8{ null, "not JSON", "{\"path\":\"different.txt\",\"resource\":\"references/types.md\"}" }) |json| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publish(&hooks, alloc, 7, "read_1", "read_file", .read, eligibleActionLabel("read_file"), "original.txt", json);
        try std.testing.expectEqualStrings("● Reading original.txt", capture.events.items[1].progress.text);
        try std.testing.expectEqualStrings("original.txt", statuses.tracked.items[0].label_value.?);
    }
}

test "tracked provisional cancellation retains labels without exposing registered names" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", null, null);
    try statuses.publish(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", "src/main.zig", null);
    try statuses.publish(&hooks, alloc, 9, "command_1", "run_command", .command, "Running", null, null);
    try statuses.publish(&hooks, alloc, 9, "mcp_1", "mcp_custom", .read, "Running", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_1", "exa_search", .read, "Searching", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_2", "perplexity_search", .read, "Searching", null, null);
    try statuses.publish(&hooks, alloc, 9, "search_3", "exa_search", .read, "Searching", "cmux theme docs", null);
    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 9);

    var terminal_count: usize = 0;
    for (capture.events.items) |event| {
        if (event != .terminal) continue;
        terminal_count += 1;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, event.terminal.outcome.kind);
        if (std.mem.eql(u8, event.terminal.id.call_id, "read_1")) {
            try std.testing.expectEqualStrings("Cancelled src/main.zig", event.terminal.outcome.summary);
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "command_1")) {
            try std.testing.expectEqualStrings("Cancelled tool call", event.terminal.outcome.summary);
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "mcp_1")) {
            try std.testing.expectEqualStrings("Cancelled mcp_custom", event.terminal.outcome.summary);
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "search_1")) {
            try std.testing.expectEqualStrings("Cancelled web search", event.terminal.outcome.summary);
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "search_2")) {
            try std.testing.expectEqualStrings("Cancelled web search", event.terminal.outcome.summary);
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "search_3")) {
            try std.testing.expectEqualStrings("Cancelled cmux theme docs", event.terminal.outcome.summary);
        } else {
            return error.TestUnexpectedToolCallId;
        }
    }
    try std.testing.expectEqual(@as(usize, 6), terminal_count);
    try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);

    const event_count = capture.events.items.len;
    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 9);
    try std.testing.expectEqual(event_count, capture.events.items.len);
}

test "unmatched recovery starts hide registered names but retain unknown identities" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 9, "command_1", "run_command", .command, "Running", null, null);
    try statuses.publish(&hooks, alloc, 9, "mcp_1", "mcp_custom", .read, "Running", null, null);
    try statuses.finishUnmatchedRecoveryStarts(&hooks, alloc, arena, 9, &.{});

    var terminal_count: usize = 0;
    for (capture.events.items) |event| {
        if (event != .terminal) continue;
        terminal_count += 1;
        if (std.mem.eql(u8, event.terminal.id.call_id, "command_1")) {
            try std.testing.expectEqualStrings(
                "Connection interrupted before tool call ran",
                event.terminal.outcome.summary,
            );
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "mcp_1")) {
            try std.testing.expectEqualStrings(
                "Connection interrupted before mcp_custom ran",
                event.terminal.outcome.summary,
            );
        } else {
            return error.TestUnexpectedToolCallId;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), terminal_count);
}

test "provisional lifecycle remains distinct from authoritative lifecycle" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 9 },
    };
    defer statuses.deinit(alloc);

    const call = testToolCall("read_1", "read_file");
    try statuses.publish(&hooks, alloc, 1, call.id, call.name, activityKind(hooks.tool_registry, call.name), eligibleActionLabel(call.name), null, null);
    try std.testing.expect(try startToolVisibleLifecycle(
        &hooks,
        arena,
        1,
        statuses.presentation_group_id,
        call,
        null,
        &.{},
    ));

    switch (capture.events.items[0]) {
        .provisional => |event| try std.testing.expectEqual(
            types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 9 },
            event.presentation_group_id.?,
        ),
        else => return error.TestExpectedEqual,
    }
    switch (capture.events.items[2]) {
        .authoritative_started => |event| {
            try std.testing.expectEqualStrings("read_1", event.id.call_id);
            try std.testing.expect(event.reconciles_provisional_call_id == null);
            try std.testing.expectEqual(
                types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 9 },
                event.presentation_group_id.?,
            );
        },
        else => return error.TestExpectedEqual,
    }
}

test "provisional lifecycle rolls back a newly tracked id when provisional publication fails" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_provisional = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try std.testing.expectError(
        error.TestProvisionalPublicationFailure,
        statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null),
    );
    try std.testing.expect(!statuses.has("read_1"));
    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
}

test "provisional lifecycle keeps a tracked id when progress publication fails" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_progress = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null);
    try std.testing.expect(statuses.has("read_1"));
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    try std.testing.expect(capture.events.items[0] == .provisional);
}

test "rejected completion ignores a tracked provisional id when final id is untracked" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "provisional_read");
    const calls = [_]ToolCall{.{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    }};
    try statuses.finishRejectedCompletions(&hooks, arena, 1, &calls, &.{});

    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);

    _ = try statuses.record(alloc, "final_read");
    try statuses.finishRejectedCompletions(&hooks, arena, 1, &calls, &.{});
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| try std.testing.expectEqualStrings("final_read", terminal.id.call_id),
        else => return error.TestExpectedEqual,
    }
}

test "provisional lifecycle terminal matching prefers final id then provisional id" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "provisional_read");
    const fallback_call = ToolCall{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings("provisional_read", statuses.visibleId(fallback_call).?);
    try statuses.finishMalformedToolArguments(&hooks, arena, 1, fallback_call);

    _ = try statuses.record(alloc, "final_read");
    try std.testing.expectEqualStrings("final_read", statuses.visibleId(fallback_call).?);

    const provider_calls = [_]ToolCall{.{
        .id = "provider_final",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .provenance = .provider_executed,
    }};
    try statuses.finishMalformedProviderToolArguments(&hooks, arena, 1, &provider_calls);

    _ = try statuses.record(alloc, "mcp_invalid");
    try statuses.finishMalformedToolArguments(&hooks, arena, 1, .{
        .id = "mcp_invalid",
        .name = "mcp_lookup",
        .arguments_json = "{",
    });

    _ = try statuses.record(alloc, "provider_search_invalid");
    try statuses.finishMalformedProviderToolArguments(&hooks, arena, 1, &.{.{
        .id = "provider_search_invalid",
        .name = "exa_search",
        .arguments_json = "{",
        .argument_integrity = .malformed_json,
        .provenance = .provider_executed,
    }});

    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    for (capture.events.items) |event| {
        switch (event) {
            .terminal => |terminal| {
                if (std.mem.eql(u8, terminal.id.call_id, "mcp_invalid")) {
                    try std.testing.expectEqualStrings("mcp_lookup failed: invalid JSON arguments", terminal.outcome.summary);
                } else if (std.mem.eql(u8, terminal.id.call_id, "provider_search_invalid")) {
                    try std.testing.expectEqualStrings("web search failed: invalid JSON arguments", terminal.outcome.summary);
                } else {
                    try std.testing.expectEqualStrings("provisional_read", terminal.id.call_id);
                    try std.testing.expectEqualStrings("tool call failed: invalid JSON arguments", terminal.outcome.summary);
                }
            },
            else => return error.TestExpectedEqual,
        }
    }
}

test "admitted provisional settlement consumes visible identity exactly once" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "provisional_read");
    const call = ToolCall{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expect(try statuses.settleNotExecutedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        .target_changed,
        &.{},
    ));
    try std.testing.expect(!try statuses.settleNotExecutedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        .target_changed,
        &.{},
    ));
    try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| {
            try std.testing.expectEqualStrings("provisional_read", terminal.id.call_id);
            try std.testing.expectEqual(types.ToolOutcomeKind.denied, terminal.outcome.kind);
            try std.testing.expect(std.mem.find(u8, terminal.outcome.summary, "Not executed") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

// Every way core ends a call it did not run, or cut short, says why when it
// ends it as denied: a permission check's reason, or the reason
// `not_executed` with its cause. A cancelled or failed end is no denial.
test "core ends a call as denied only with its reason" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    const tracked = struct {
        fn call(arena_alloc: Allocator, list: *std.ArrayList([]const u8), list_alloc: Allocator, owner: *ProvisionalToolStatuses, owner_alloc: Allocator) !ToolCall {
            const id = try arena_alloc.print("tracked_{d}", .{list.items.len});
            try list.append(list_alloc, id);
            _ = try owner.record(owner_alloc, id);
            return .{ .id = id, .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
        }
    };

    for (std.enums.values(UnrunEnd)) |end| {
        try finishDeniedToolStatus(&hooks, arena, 5, read, true, null, end, &.{});
        _ = try statuses.finishDeniedCall(&hooks, alloc, arena, 5, try tracked.call(arena, &ids, alloc, &statuses, alloc), false, null, end, &.{});
        _ = try statuses.settleAdmittedCall(&hooks, alloc, arena, 5, try tracked.call(arena, &ids, alloc, &statuses, alloc), end, &.{});
    }
    for (std.enums.values(types.ToolPermissionDenialReason)) |reason| {
        try finishPermissionDeniedToolStatus(&hooks, arena, 5, read, true, null, reason, &.{});
        _ = try statuses.finishPermissionDeniedCall(&hooks, alloc, arena, 5, try tracked.call(arena, &ids, alloc, &statuses, alloc), false, null, reason, &.{});
    }
    for (std.enums.values(types.NotExecutedCause)) |cause| {
        _ = try statuses.settleNotExecutedCall(&hooks, alloc, arena, 5, try tracked.call(arena, &ids, alloc, &statuses, alloc), cause, &.{});
    }

    const ends = std.enums.values(UnrunEnd).len * 3 + std.enums.values(types.ToolPermissionDenialReason).len * 2 + std.enums.values(types.NotExecutedCause).len;
    var terminals: usize = 0;
    var denials: usize = 0;
    for (capture.events.items) |event| switch (event) {
        .terminal => |terminal| {
            terminals += 1;
            if (terminal.outcome.kind == .denied) {
                denials += 1;
                const reason = terminal.facts.reason orelse return error.TestDenialWithoutReason;
                try std.testing.expectEqual(reason == .not_executed, terminal.facts.not_executed_cause != null);
            } else {
                try std.testing.expect(terminal.facts.reason == null);
            }
        },
        else => {},
    };
    try std.testing.expectEqual(ends, terminals);
    try std.testing.expectEqual(ends - std.enums.values(UnrunEnd).len * 3, denials);
}

test "malformed final settlement retains diagnostics and consumes identity once" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |streamed| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        if (streamed) _ = try statuses.record(alloc, "streamed_id");
        const call: ToolCall = .{
            .id = "final_id",
            .name = "shell",
            .arguments_json = "{}",
            .argument_integrity = .malformed_json,
            .provisional_id = if (streamed) "streamed_id" else null,
        };
        const result: ToolExecutionResult = .{ .status = .failure, .model_output = "safe diagnostic" };
        const memory: types.ToolResultMemory = .{ .output_bytes = 15, .stored_output_bytes = 15 };
        capture.fail_terminal = true;
        try std.testing.expectError(error.TestTerminalPublicationFailure, statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expect(!statuses.hasTerminal(call.id));
        if (streamed) try std.testing.expect(statuses.has("streamed_id"));
        capture.fail_terminal = false;
        try std.testing.expect(try statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expect(!try statuses.finishExecutedCall(
            &hooks,
            alloc,
            arena,
            1,
            call,
            false,
            null,
            result,
            result.model_output,
            memory,
            null,
            &.{},
        ));
        try std.testing.expectEqual(@as(usize, 0), statuses.tracked.items.len);
        var terminal_count: usize = 0;
        for (capture.events.items) |event| switch (event) {
            .terminal => |terminal| {
                terminal_count += 1;
                try std.testing.expectEqualStrings(if (streamed) "streamed_id" else "final_id", terminal.id.call_id);
                try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
                try std.testing.expectEqualStrings("Failed shell: invalid JSON arguments", terminal.outcome.summary);
                try std.testing.expectEqualStrings(result.model_output, terminal.result.?);
                try std.testing.expectEqual(@as(usize, 15), terminal.result_memory.?.output_bytes);
            },
            .progress => return error.TestUnexpectedResult,
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
    }
}

test "failed admitted settlement keeps identity when terminal publication fails" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .fail_terminal = true };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    _ = try statuses.record(alloc, "read_1");
    const call = testToolCall("read_1", "read_file");
    try std.testing.expectError(
        error.TestTerminalPublicationFailure,
        statuses.settleAdmittedCall(&hooks, alloc, arena, 1, call, .failed, &.{}),
    );
    try std.testing.expect(statuses.has("read_1"));
}

fn checkProvisionalLifecycleAllocationFailures(alloc: Allocator) !void {
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .retain_events = false };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publish(&hooks, alloc, 1, "read_1", "read_file", activityKind(hooks.tool_registry, "read_file"), eligibleActionLabel("read_file"), null, null);
    try std.testing.expect(statuses.has("read_1"));
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expect(try statuses.finishExecutedCall(
        &hooks,
        alloc,
        arena_state.allocator(),
        1,
        .{ .id = "read_1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json },
        false,
        null,
        .{ .status = .failure, .model_output = "diagnostic" },
        "diagnostic",
        .{},
        null,
        &.{},
    ));
}

test "provisional lifecycle cleans up every copied-id allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkProvisionalLifecycleAllocationFailures,
        .{},
    );
}

test "native web_search completion status includes searches and duration" {
    const line = try formatWebSearchCompletion(std.testing.allocator, "Searched current news", .{
        .searches = 2,
        .duration_ms = 17,
    });
    defer std.testing.allocator.free(line);

    try std.testing.expect(std.mem.find(u8, line, "2 searches") != null);
    try std.testing.expect(std.mem.find(u8, line, "17ms") != null);
}

test "provider search completion keeps terminal result detail" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const safe_result = "{\"results\":[{\"url\":\"https://example.test/source\"}]}";
    try finishExecutedToolStatus(
        &hooks,
        arena,
        3,
        .{
            .id = "provider_search",
            .name = "perplexity_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        },
        true,
        null,
        .{ .status = .success, .model_output = safe_result },
        safe_result,
        .{ .output_bytes = safe_result.len, .stored_output_bytes = safe_result.len },
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| {
            try std.testing.expect(terminal.result != null);
            try std.testing.expect(std.mem.find(u8, terminal.result.?, "https://example.test/source") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

test "subagent completion preview updates progress without publishing a terminal" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const call = ToolCall{
        .id = "child",
        .name = "subagent",
        .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"inspect auth\"}",
    };

    try std.testing.expect(try publishSubagentCompletionPreview(
        &hooks,
        arena,
        3,
        call,
        .{ .model_output = "{\"ok\":true,\"pending\":true}" },
        &.{},
    ));

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .progress => |progress| {
            try std.testing.expectEqual(@as(u64, 3), progress.id.turn_id);
            try std.testing.expectEqualStrings("child", progress.id.call_id);
            try std.testing.expectEqualStrings("● reviewer still running · inspect auth", progress.text);
        },
        else => return error.TestExpectedEqual,
    }
}

// A front end words a subagent call's preview row from what its result says,
// as core does: the result's kind, its error code as the result writes it,
// and what it says of the subagent, with the subagent's status.
test "a subagent call's preview carries what its result says for front ends" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const call = ToolCall{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"inspect auth\"}" };
    const status: types.SubagentStatus = .{ .model = "openai/gpt-5.5", .effort = types.ReasoningEffort.literal("high"), .input_tokens = 12_000, .context_window = 100_000 };
    const cases = [_]struct { result: ToolExecutionResult, kind: types.ToolOutcomeKind, error_code: ?[]const u8 = null, ok: ?bool, delivery: ?types.SteeringDelivery = null, status: bool = false }{
        .{ .result = .{ .model_output = "{\"ok\":true,\"delivery\":\"queued\"}" }, .kind = .completed, .ok = true, .delivery = .queued },
        .{ .result = .{ .status = .failure, .model_output = "{\"ok\":false,\"error_code\":\"child_busy\"}" }, .kind = .failed, .error_code = "child_busy", .ok = false },
        .{ .result = .{ .model_output = "{\"ok\":true,\"result\":\"done\",\"error_code\":null}", .subagent_completion = status }, .kind = .completed, .ok = true, .status = true },
    };
    for (cases) |case| {
        const before = capture.events.items.len;
        try std.testing.expectEqual(true, try publishSubagentCompletionPreview(&hooks, arena, 3, call, case.result, &.{}));
        const preview = capture.events.items[before].progress.subagent_preview orelse return error.TestExpectedPreview;
        try std.testing.expectEqual(case.kind, preview.kind);
        try std.testing.expectEqualStrings(case.error_code orelse "", preview.error_code orelse "");
        try std.testing.expectEqual(case.error_code == null, preview.error_code == null);
        const subagent = preview.subagent orelse return error.TestExpectedSubagentFacts;
        try std.testing.expectEqual(case.ok, subagent.ok);
        try std.testing.expectEqual(case.delivery, subagent.delivery);
        try std.testing.expectEqual(case.status, subagent.status != null);
    }
}

test "a subagent row reads its result without keeping a parse of it in the turn" {
    const note = text_utils.repeat("a line\\n", 4096);
    const call = ToolCall{
        .id = "child",
        .name = "subagent",
        .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"inspect auth\"}",
    };
    const cases = [_]struct { result: ToolExecutionResult, line: []const u8 }{
        // The status line reads the result.
        .{ .result = .{ .model_output = "{\"ok\":true,\"pending\":true,\"note\":\"" ++ note ++ "\"}" }, .line = "● reviewer still running · inspect auth" },
        // The status line reads it and finds nothing; the failure label reads it again.
        .{ .result = .{ .status = .failure, .model_output = "{\"ok\":false,\"error_code\":\"child_busy\",\"note\":\"" ++ note ++ "\"}" }, .line = "Busy subagent" },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
        defer capture.deinit();
        const hooks = capture.hooks();
        var turn: testing_allocator.TurnArena = .init();
        defer turn.deinit();
        // The agent loop passes its turn's arena.
        try std.testing.expect(try publishSubagentCompletionPreview(&hooks, turn.allocator(), 3, call, case.result, &.{}));
        try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
        switch (capture.events.items[0]) {
            .progress => |progress| try std.testing.expectEqualStrings(case.line, progress.text),
            else => return error.TestExpectedEqual,
        }
        // The turn keeps the row. Each parse of the 28 KiB result went back
        // when its helper returned.
        try std.testing.expect(turn.requested_bytes < 1024);
    }
}

// A front end words a dynamic tool's row by whether the step offered it and
// the host's MCP host had it when core described the call, which only the
// host knows: core asks the host at the call's start and at each end that
// words its row, and the card and the outcome carry the answer. The tool can
// go away between the two.
test "a dynamic tool's start and end carry whether it was there when core described each" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const Availability = struct {
        var there = true;
        var asks: usize = 0;
        fn check(_: *anyopaque, name: []const u8, advertised: []const []const u8) bool {
            asks += 1;
            return there and advertised.len == 1 and std.mem.eql(u8, advertised[0], name);
        }
    };
    var hooks = capture.hooks();
    hooks.dynamic_tool_available = Availability.check;
    const advertised = [_][]const u8{"mcp_lookup"};
    const call = ToolCall{ .id = "mcp", .name = "mcp_lookup", .arguments_json = "{}" };
    const out = "{\"ok\":true}";

    Availability.there = true;
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, call, null, &advertised));
    try std.testing.expect(capture.events.items[0].authoritative_started.mcp_tool_available);
    // Gone by the end.
    Availability.there = false;
    try finishExecutedToolStatus(&hooks, arena, 5, call, true, null, .{ .model_output = out }, out, .{}, null, &advertised);
    try std.testing.expect(!capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);

    // Each other end that words its row with the host's hooks asks too.
    Availability.there = true;
    try finishExecutedToolStatus(&hooks, arena, 5, call, true, null, .{ .model_output = out }, out, .{}, null, &advertised);
    try std.testing.expect(capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);
    try finishDeferredToolStatus(&hooks, arena, 5, call, &advertised);
    try std.testing.expect(capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);
    try finishPermissionDeniedToolStatus(&hooks, arena, 5, call, true, null, .user_denied, &advertised);
    try std.testing.expect(capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);
    try finishCancelledToolStatus(&hooks, arena, 5, call, true, null, .{ .model_output = "" }, &advertised);
    try std.testing.expect(capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);

    // A name the tool registry knows is no dynamic tool, and core does not ask.
    Availability.asks = 0;
    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
    const read_advertised = [_][]const u8{"read_file"};
    const before = capture.events.items.len;
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, read, null, &read_advertised));
    try std.testing.expect(!capture.events.items[before].authoritative_started.mcp_tool_available);
    try finishExecutedToolStatus(&hooks, arena, 5, read, true, null, .{ .model_output = "a" }, "a", .{}, null, &read_advertised);
    try std.testing.expect(!capture.events.items[capture.events.items.len - 1].terminal.facts.mcp_tool_available);
    try std.testing.expectEqual(@as(usize, 0), Availability.asks);
}

// A front end words a subagent call's row from facts, as core words it from
// the call's result (`subagentStatusLine`): what the result says, read with
// the same rules, and the subagent's status when its turn ended.
test "a subagent call's end carries what its result says and the subagent's status" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const wait = ToolCall{ .id = "wait", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" };
    const message = ToolCall{ .id = "message", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Look again\"}" };
    const status: types.SubagentStatus = .{ .session_title = "reviewer", .model = "openai/gpt-5.5", .effort = types.ReasoningEffort.literal("high"), .input_tokens = 12_000, .context_window = 100_000 };

    const listed = "{\"ok\":true,\"subagents\":[\"reviewer\",\"builder\"]}";
    try finishExecutedToolStatus(&hooks, arena, 3, wait, true, null, .{ .model_output = listed, .subagent_completion = status }, listed, .{}, null, &.{});
    const waited = capture.events.items[0].terminal.facts.subagent orelse return error.TestExpectedSubagentFacts;
    try std.testing.expectEqual(@as(?bool, true), waited.ok);
    try std.testing.expectEqual(@as(usize, 2), waited.roster.?.len);
    try std.testing.expectEqualStrings("reviewer", waited.roster.?[0]);
    try std.testing.expectEqualStrings("builder", waited.roster.?[1]);
    try std.testing.expect(waited.delivery == null and !waited.pending);
    try std.testing.expectEqualStrings("reviewer", waited.status.?.session_title.?);
    try std.testing.expectEqualStrings("openai/gpt-5.5", waited.status.?.model);
    try std.testing.expectEqualStrings("high", waited.status.?.effort.label());
    try std.testing.expectEqual(@as(u64, 12_000), waited.status.?.input_tokens);
    try std.testing.expectEqual(@as(?u32, 100_000), waited.status.?.context_window);

    const refused = "{\"ok\":false,\"delivery\":\"not_applied\"}";
    try finishExecutedToolStatus(&hooks, arena, 3, message, true, null, .{ .status = .failure, .model_output = refused }, refused, .{}, null, &.{});
    const not_sent = capture.events.items[1].terminal.facts.subagent orelse return error.TestExpectedSubagentFacts;
    try std.testing.expectEqual(@as(?bool, false), not_sent.ok);
    try std.testing.expectEqual(@as(?types.SteeringDelivery, .not_applied), not_sent.delivery);
    try std.testing.expect(not_sent.roster == null and not_sent.status == null and !not_sent.pending);

    // A delivery fx does not know makes core word no row from the result,
    // so the facts say no pending either.
    const unknown = "{\"ok\":true,\"pending\":true,\"delivery\":\"sideways\",\"subagents\":[\"reviewer\",7]}";
    try finishExecutedToolStatus(&hooks, arena, 3, message, true, null, .{ .model_output = unknown }, unknown, .{}, null, &.{});
    const odd = capture.events.items[2].terminal.facts.subagent orelse return error.TestExpectedSubagentFacts;
    try std.testing.expectEqual(@as(?bool, true), odd.ok);
    try std.testing.expect(odd.delivery == null and !odd.pending and odd.roster == null);

    const pending = "{\"ok\":true,\"pending\":true}";
    try finishExecutedToolStatus(&hooks, arena, 3, message, true, null, .{ .model_output = pending }, pending, .{}, null, &.{});
    try std.testing.expect(capture.events.items[3].terminal.facts.subagent.?.pending);

    // Neither a result that is no JSON object with no status, nor another tool's call, says anything.
    try finishExecutedToolStatus(&hooks, arena, 3, message, true, null, .{ .model_output = "done" }, "done", .{}, null, &.{});
    try std.testing.expect(capture.events.items[4].terminal.facts.subagent == null);
    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
    try finishExecutedToolStatus(&hooks, arena, 3, read, true, null, .{ .model_output = listed }, listed, .{}, null, &.{});
    try std.testing.expect(capture.events.items[5].terminal.facts.subagent == null);
}

test "subagent terminal summary preserves request row before child status" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    var hooks = capture.hooks();
    var renderer_context: u8 = 0;
    hooks.subagent_status_renderer = .{
        .ctx = &renderer_context,
        .render_fn = struct {
            fn render(_: *anyopaque, buf: []u8, status: types.SubagentStatus) []const u8 {
                return std.mem.print(buf, "{s} · {s} · {d}k", .{ status.model, status.effort.displayLabel(), status.input_tokens / 1000 }) catch "";
            }
        }.render,
    };

    try finishExecutedToolStatus(
        &hooks,
        arena,
        3,
        .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"run\",\"task\":\"inspect auth\"}" },
        true,
        null,
        .{
            .model_output = "{\"ok\":true,\"result\":\"done\"}",
            .subagent_completion = .{
                .model = "openai/gpt-5.5",
                .effort = types.ReasoningEffort.literal("high"),
                .input_tokens = 12_000,
                .context_window = 100_000,
            },
        },
        "{\"ok\":true,\"result\":\"done\"}",
        .{},
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| try std.testing.expectEqualStrings("started subagent\n  openai/gpt-5.5 · high · 12k", terminal.outcome.summary),
        else => return error.TestExpectedEqual,
    }

    try finishExecutedToolStatus(
        &hooks,
        arena,
        3,
        .{ .id = "child-fallback", .name = "subagent", .arguments_json = "{\"action\":\"run\",\"task\":\"inspect auth\"}" },
        true,
        null,
        .{ .model_output = "{\"ok\":true,\"result\":\"done\"}" },
        "{\"ok\":true,\"result\":\"done\"}",
        .{},
        null,
        &.{},
    );
    switch (capture.events.items[1]) {
        .terminal => |terminal| try std.testing.expectEqualStrings("started subagent", terminal.outcome.summary),
        else => return error.TestExpectedEqual,
    }
}

test "file edit preflight failure reports the exact mismatch" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const failure = "edit_file failed: old_string not found in file";

    try finishExecutedToolStatus(
        &hooks,
        arena,
        4,
        .{ .id = "edit_preflight", .name = "edit_file", .arguments_json = "{}" },
        true,
        null,
        .{
            .status = .failure,
            .model_output = failure,
            .status_detail = "preflight failed",
        },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed edit_file: old_string not found in file",
        terminal.outcome.summary,
    );
}

test "permission target preflight failure reports the actionable reason" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const failure = "Path not found: /tmp/missing";

    try finishExecutedToolStatus(
        &hooks,
        arena,
        5,
        .{
            .id = "grep_preflight",
            .name = "grep_files",
            .arguments_json = "{\"pattern\":\"upgrade\",\"path\":\"/tmp/missing\"}",
        },
        true,
        null,
        .{
            .status = .failure,
            .model_output = failure,
            .status_detail = "preflight failed",
        },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed grep_files: Path not found: /tmp/missing",
        terminal.outcome.summary,
    );
}

test "dynamic MCP failure flattens a multi-line detail into a terminal-safe summary" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_getThreads","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"Invalid input:\u001b[31m labels require at least one item\nretry rejected\n"}]}}
    ;
    const advertised = [_][]const u8{"mcp_plain_getThreads"};

    try finishExecutedToolStatus(
        &hooks,
        arena,
        7,
        .{
            .id = "plain_failure",
            .name = "mcp_plain_getThreads",
            .arguments_json = "{}",
        },
        true,
        null,
        .{ .status = .failure, .model_output = failure },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &advertised,
    );

    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed mcp_plain_getThreads: Invalid input:\\x1b[31m labels require at least one item retry rejected",
        terminal.outcome.summary,
    );
    try std.testing.expect(std.mem.findScalar(u8, terminal.outcome.summary, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, terminal.outcome.summary, '\n') == null);
}

test "dynamic MCP failure flattens a pretty-printed JSON error body" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const failure =
        \\{"server":"vercel","tool":"mcp_vercel_web_fetch_vercel_url","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"{\n  \"success\": false,\n  \"info\": \"Unable to create share\"\n}"}]}}
    ;
    const advertised = [_][]const u8{"mcp_vercel_web_fetch_vercel_url"};

    try finishExecutedToolStatus(
        &hooks,
        arena,
        7,
        .{
            .id = "vercel_failure",
            .name = "mcp_vercel_web_fetch_vercel_url",
            .arguments_json = "{}",
        },
        true,
        null,
        .{ .status = .failure, .model_output = failure },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &advertised,
    );

    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed mcp_vercel_web_fetch_vercel_url: { \"success\": false, \"info\": \"Unable to create share\" }",
        terminal.outcome.summary,
    );
}

test "terminal path scope failure appends the exact status detail" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    var hooks = capture.hooks();
    hooks.describe_tool_action_denied = struct {
        fn describe(
            _: *anyopaque,
            target: Allocator,
            _: ToolCall,
            _: ?[]const u8,
            label: []const u8,
            _: bool,
        ) ![]const u8 {
            return target.print("{s} start", .{label});
        }
    }.describe;
    const failure = "{\"failure\":{\"action\":\"start\",\"code\":\"path_outside_workspace\"}}";

    try finishExecutedToolStatus(
        &hooks,
        arena,
        5,
        .{
            .id = "terminal_path_scope",
            .name = "shell",
            .arguments_json = "{\"action\":\"start\"}",
        },
        true,
        null,
        .{
            .status = .failure,
            .model_output = failure,
            .status_detail = "path is outside the workspace",
        },
        failure,
        .{ .output_bytes = failure.len, .stored_output_bytes = failure.len },
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        "Failed start: path is outside the workspace",
        terminal.outcome.summary,
    );
}

test "command completion publishes its combined artifact handle" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    try finishExecutedToolStatus(
        &hooks,
        arena,
        4,
        .{ .id = "command", .name = "run_command", .arguments_json = "{}" },
        true,
        null,
        .{
            .model_output = "truncated command preview",
            .command_result_json =
            \\{"kind":"command","output_file":"/tmp/fx-command-combined.log"}
            ,
        },
        "truncated command preview",
        .{
            .output_bytes = 1_000_000,
            .stored_output_bytes = 128_000,
            .truncated = true,
            .command_output_replay = .{ .available = .{
                .handle = "fx-command-replay-terminal.bin",
                .framed_bytes = 123,
            } },
        },
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    switch (capture.events.items[0]) {
        .terminal => |terminal| {
            try std.testing.expectEqualStrings(
                "truncated command preview",
                terminal.result.?,
            );
            try std.testing.expectEqualStrings(
                "fx-command-combined.log",
                terminal.command_artifact_handle.?,
            );
            const replay = terminal.result_memory.?.command_output_replay.?;
            const descriptor = switch (replay) {
                .available => |value| value,
                .unavailable => return error.TestExpectedReplay,
            };
            try std.testing.expectEqualStrings(
                "fx-command-replay-terminal.bin",
                descriptor.handle,
            );
            try std.testing.expectEqual(@as(usize, 123), descriptor.framed_bytes);
        },
        else => return error.TestExpectedEqual,
    }
}

test "command process failures name the typed cause without changing model failure" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const cases = [_]struct {
        id: []const u8,
        presentation: types.CommandProcessPresentation,
        expected_summary: []const u8,
    }{
        .{
            .id = "command_nonzero",
            .presentation = .{ .exit_code = 7 },
            .expected_summary = "Exited 7 run_command",
        },
        .{
            .id = "command_signal",
            .presentation = .{ .signal = 9 },
            .expected_summary = "Signaled 9 run_command",
        },
    };
    for (cases) |case| {
        try finishExecutedToolStatus(
            &hooks,
            arena_state.allocator(),
            6,
            .{ .id = case.id, .name = "run_command", .arguments_json = "{}" },
            true,
            null,
            .{ .status = .failure, .model_output = "tool_execution_failed" },
            "tool_execution_failed",
            .{
                .output_bytes = 21,
                .stored_output_bytes = 21,
                .command_process_presentation = case.presentation,
            },
            null,
            &.{},
        );
    }

    try std.testing.expectEqual(@as(usize, cases.len), capture.events.items.len);
    for (capture.events.items, cases) |event, case| {
        const terminal = event.terminal;
        try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
        try std.testing.expectEqualStrings(case.expected_summary, terminal.outcome.summary);
        try std.testing.expectEqualStrings("tool_execution_failed", terminal.result.?);
        try std.testing.expectEqual(
            case.presentation,
            terminal.result_memory.?.command_process_presentation.?,
        );
    }
}

test "command timeout and output capture failure name their actual cause" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const timeout = try command_result_mapping.Command.timeoutFailure(
        arena,
        "sleep 5",
        "/tmp",
        25,
        null,
    );
    try finishExecutedToolStatus(
        &hooks,
        arena,
        7,
        .{ .id = "command_timeout", .name = "run_command", .arguments_json = "{}" },
        true,
        null,
        timeout,
        timeout.model_output,
        timeout.tool_result_memory orelse .{},
        null,
        &.{},
    );

    const capture_failure = try command_result_mapping.Command.outputCaptureFailure(arena);
    try finishExecutedToolStatus(
        &hooks,
        arena,
        7,
        .{ .id = "command_capture", .name = "run_command", .arguments_json = "{}" },
        true,
        null,
        capture_failure,
        capture_failure.model_output,
        capture_failure.tool_result_memory orelse .{},
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings(
        "Timed out run_command",
        capture.events.items[0].terminal.outcome.summary,
    );
    try std.testing.expectEqualStrings(
        "Output capture failed run_command",
        capture.events.items[1].terminal.outcome.summary,
    );
    for (capture.events.items) |event| {
        try std.testing.expectEqual(types.ToolOutcomeKind.failed, event.terminal.outcome.kind);
    }
}

test "terminal action outcomes map to one typed visible decision" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct {
        presentation: types.TerminalActionPresentation,
        outcome: types.ToolOutcomeKind,
        label: []const u8,
        detail: ?[]const u8 = null,
    }{
        .{
            .presentation = .{ .returned = .started },
            .outcome = .completed,
            .label = "Started",
        },
        .{
            .presentation = .{ .returned = .condition_met },
            .outcome = .completed,
            .label = "Condition met for",
        },
        .{
            .presentation = .{ .returned = .safety_ceiling },
            .outcome = .completed,
            .label = "Wait limit reached for",
        },
        .{
            .presentation = .{ .returned = .cancelled },
            .outcome = .cancelled,
            .label = "Cancelled",
        },
        .{
            .presentation = .{ .returned = .{ .exited = 0 } },
            .outcome = .completed,
            .label = "Exited 0",
        },
        .{
            .presentation = .{ .returned = .{ .exited = 7 } },
            .outcome = .failed,
            .label = "Exited 7",
        },
        .{
            .presentation = .{ .returned = .{ .signal = 9 } },
            .outcome = .failed,
            .label = "Terminated by signal 9",
        },
        .{
            .presentation = .{ .failed = .session_not_found },
            .outcome = .failed,
            .label = "Failed",
            .detail = "terminal session not found",
        },
        .{
            .presentation = .{ .failed = .cancelled },
            .outcome = .cancelled,
            .label = "Cancelled",
        },
    };

    for (cases) |case| {
        const decision = (try terminalActionOutcomeDecision(
            arena,
            case.presentation,
        )).?;
        try std.testing.expectEqual(case.outcome, decision.outcome);
        try std.testing.expectEqualStrings(case.label, decision.label);
        if (case.detail) |expected| {
            try std.testing.expectEqualStrings(expected, decision.detail.?);
        } else {
            try std.testing.expect(decision.detail == null);
        }
    }
}

test "a front end words a command's or a shell action's end from the outcome's facts as core does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run: ToolCall = .{ .id = "r", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build\"}" };
    const Expect = struct {
        fn same(want: ToolOutcomeDecision, got: ?ToolOutcomeDecision) !void {
            const decision = got orelse return error.TestExpectedDecision;
            try std.testing.expectEqual(want.outcome, decision.outcome);
            try std.testing.expectEqualStrings(want.label, decision.label);
            if (want.detail) |detail| {
                try std.testing.expectEqualStrings(detail, decision.detail orelse return error.TestExpectedDetail);
            } else {
                try std.testing.expect(decision.detail == null);
            }
        }
    };
    const processes = [_]types.CommandProcessPresentation{ .{ .exit_code = 0 }, .{ .exit_code = 2 }, .{ .signal = 9 }, .timed_out, .output_capture_failed };
    for (processes) |process| {
        var facts: types.ToolOutcomeFacts = .{};
        commandFacts(&facts, process);
        const want = (try commandOutcomeDecision(arena, process)).?;
        try Expect.same(want, try outcomeDecisionFromFacts(arena, run, .command, want.outcome, facts));
    }
    var running: types.ToolOutcomeFacts = .{};
    commandFacts(&running, null);
    try Expect.same(.{ .outcome = .completed, .label = still_running_label }, try outcomeDecisionFromFacts(arena, run, .command, .completed, running));

    const actions = [_]types.TerminalActionPresentation{
        .{ .returned = .started },
        .{ .returned = .condition_met },
        .{ .returned = .safety_ceiling },
        .{ .returned = .cancelled },
        .{ .failed = .session_not_found },
        .{ .failed = .cancelled },
    };
    for (actions) |action| {
        var facts: types.ToolOutcomeFacts = .{};
        terminalActionFacts(&facts, action);
        const want = (try terminalActionOutcomeDecision(arena, action)).?;
        try Expect.same(want, try outcomeDecisionFromFacts(arena, run, .command, action.outcomeKind(), facts));
    }
    // A command's exit and signal come first; a shell action that is no
    // command words them as a shell action does.
    for ([_]types.TerminalActionPresentation{ .{ .returned = .{ .exited = 0 } }, .{ .returned = .{ .exited = 7 } }, .{ .returned = .{ .signal = 9 } } }) |action| {
        var facts: types.ToolOutcomeFacts = .{};
        terminalActionFacts(&facts, action);
        const want = (try terminalActionOutcomeDecision(arena, action)).?;
        try Expect.same(want, try outcomeDecisionFromFacts(arena, run, .open, action.outcomeKind(), facts));
    }
    var exited: types.ToolOutcomeFacts = .{};
    terminalActionFacts(&exited, .{ .returned = .{ .exited = 0 } });
    try Expect.same(.{ .outcome = .completed, .label = "Ran" }, try outcomeDecisionFromFacts(arena, run, .command, .completed, exited));

    const read: ToolCall = .{ .id = "f", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" };
    try std.testing.expect((try outcomeDecisionFromFacts(arena, read, .read, .completed, .{})) == null);
    try std.testing.expect((try outcomeDecisionFromFacts(arena, run, .command, .completed, .{})) == null);
    try std.testing.expect((try outcomeDecisionFromFacts(arena, run, .command, .failed, .{ .reason = .ended_with_fx })) == null);
}

// The row a front end words from a finished call's outcome, its facts and
// kind, with the host's describe hooks, is the summary core sent with them.
test "the row worded from a finished call's outcome facts is the summary core sent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run: ToolCall = .{ .id = "r", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build\"}" };
    const check: ToolCall = .{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const read: ToolCall = .{ .id = "f", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" };
    const malformed: ToolCall = .{ .id = "m", .name = "read_file", .arguments_json = "{", .argument_integrity = .malformed_json };
    const write: ToolCall = .{ .id = "w", .name = "write_file", .arguments_json = "{\"path\":\"a.txt\",\"content\":\"x\"}" };
    const wait: ToolCall = .{ .id = "s", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" };
    const message: ToolCall = .{ .id = "g", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"go\"}" };
    const cases = [_]struct { call: ToolCall, result: ToolExecutionResult, memory: types.ToolResultMemory = .{}, row: []const u8 }{
        .{ .call = run, .result = .{ .model_output = "{\"exit_code\":0}" }, .memory = .{ .command_process_presentation = .{ .exit_code = 0 } }, .row = "Ran shell" },
        .{ .call = run, .result = .{ .model_output = "{\"exit_code\":2}" }, .memory = .{ .command_process_presentation = .{ .exit_code = 2 } }, .row = "Exited 2 shell" },
        .{ .call = run, .result = .{ .model_output = "{}" }, .memory = .{ .command_process_presentation = .{ .signal = 9 } }, .row = "Signaled 9 shell" },
        .{ .call = run, .result = .{ .model_output = "{\"session_id\":\"shell-1\",\"state\":\"running\"}" }, .row = "Still running shell" },
        .{ .call = check, .result = .{ .status = .failure, .model_output = "" }, .memory = .{ .terminal_action_presentation = .{ .failed = .session_not_found } }, .row = "Failed shell: terminal session not found" },
        .{ .call = read, .result = .{ .model_output = "a" }, .row = "started read_file" },
        .{ .call = read, .result = .{ .status = .failure, .model_output = "", .status_detail = "Expected 1 arguments, but got 3." }, .row = "Failed read_file: Expected 1 arguments, but got 3." },
        .{ .call = malformed, .result = .{ .status = .failure, .model_output = "" }, .row = "Failed read_file: invalid JSON arguments" },
        .{ .call = write, .result = .{ .model_output = "No changes to a.txt" }, .row = "No changes to a.txt" },
        .{ .call = wait, .result = .{ .model_output = "{\"ok\":true,\"subagents\":[\"reviewer\",\"builder\"]}" }, .row = "waited for reviewer, builder" },
        .{ .call = message, .result = .{ .status = .failure, .model_output = "{\"ok\":false,\"error_code\":\"child_busy\"}" }, .row = "Busy subagent" },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        try finishExecutedToolStatus(&hooks, arena, 5, case.call, true, null, case.result, case.result.model_output, case.memory, null, &.{});
        const terminal = capture.events.items[capture.events.items.len - 1].terminal;
        try std.testing.expectEqualStrings(case.row, terminal.outcome.summary);
        const row = try outcomeRow(.ofHooks(&hooks), arena, .{
            .call = case.call,
            .activity_kind = activityKindForCall(arena, test_tool_registry, case.call),
            .kind = terminal.outcome.kind,
            .facts = terminal.facts,
            .noop_text = case.result.model_output,
            .result_text = case.result.model_output,
        });
        try std.testing.expectEqualStrings(terminal.outcome.summary, row);
    }
}

// The row a front end words from the outcome of a call that did not run to
// its end, of a committed file change, and of a subagent call's preview, is
// the text core sent with it. The describe hooks here name the display
// target, so a deferred row that names none is checked too.
test "the row worded from an unrun, committed or previewed call's facts is the text core sent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    var hooks = capture.hooks();
    const Words = struct {
        fn completed(_: *anyopaque, a: Allocator, call: ToolCall, target: ?[]const u8, _: bool) ![]const u8 {
            return a.print("done {s} @{s}", .{ call.name, target orelse "-" });
        }
        fn denied(_: *anyopaque, a: Allocator, call: ToolCall, target: ?[]const u8, label: []const u8, _: bool) ![]const u8 {
            return a.print("{s} {s} @{s}", .{ label, call.name, target orelse "-" });
        }
        fn expectEnd(h: *const AgentRuntimeDeps, a: Allocator, events: []const types.ToolLifecycleEvent, call: ToolCall, target: ?[]const u8, stats: ?DiffStats) !void {
            const terminal = events[events.len - 1].terminal;
            const row = try outcomeRow(.ofHooks(h), a, .{
                .call = call,
                .display_target = target,
                .activity_kind = activityKindForCall(a, h.tool_registry, call),
                .kind = terminal.outcome.kind,
                .facts = terminal.facts,
                .diff_stats = stats,
            });
            try std.testing.expectEqualStrings(terminal.outcome.summary, row);
        }
    };
    hooks.describe_tool_action_completed = Words.completed;
    hooks.describe_tool_action_denied = Words.denied;
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const read = ToolCall{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
    const wait = ToolCall{ .id = "wait", .name = "shell", .arguments_json = "{\"action\":\"wait\"}" };
    const edit = ToolCall{ .id = "edit", .name = "edit_file", .arguments_json = "{\"path\":\"a.md\",\"old_string\":\"a\",\"new_string\":\"b\"}" };

    for (std.enums.values(UnrunEnd)) |end| {
        try finishDeniedToolStatus(&hooks, arena, 5, read, true, "a.md", end, &.{});
        try Words.expectEnd(&hooks, arena, capture.events.items, read, "a.md", null);
    }
    for (std.enums.values(types.ToolPermissionDenialReason)) |reason| {
        try finishPermissionDeniedToolStatus(&hooks, arena, 5, read, true, "a.md", reason, &.{});
        try Words.expectEnd(&hooks, arena, capture.events.items, read, "a.md", null);
    }
    for (std.enums.values(types.NotExecutedCause), 0..) |cause, index| {
        const id = try arena.print("skipped_{d}", .{index});
        _ = try statuses.record(alloc, id);
        const call = ToolCall{ .id = id, .name = "read_file", .arguments_json = "{\"path\":\"a.md\"}" };
        try std.testing.expect(try statuses.settleNotExecutedCall(&hooks, alloc, arena, 5, call, cause, &.{}));
        try Words.expectEnd(&hooks, arena, capture.events.items, call, null, null);
    }
    try finishCancelledToolStatus(&hooks, arena, 5, read, true, "a.md", .{ .model_output = "" }, &.{});
    try Words.expectEnd(&hooks, arena, capture.events.items, read, "a.md", null);
    try finishCancelledToolStatus(&hooks, arena, 5, wait, true, "shell-1", .{ .model_output = "" }, &.{});
    try std.testing.expectEqualStrings("Stopped waiting for shell @shell-1", capture.events.items[capture.events.items.len - 1].terminal.outcome.summary);
    try Words.expectEnd(&hooks, arena, capture.events.items, wait, "shell-1", null);
    // A deferred row names no display target, though the card has one.
    try finishDeferredToolStatus(&hooks, arena, 5, read, &.{});
    try Words.expectEnd(&hooks, arena, capture.events.items, read, "a.md", null);
    try finishCommittedFileStatus(&hooks, arena, 5, edit, true, "a.md", .{ .path = "a.md", .lines = &.{}, .additions = 3, .deletions = 1, .truncated = false }, "/w/a.md", &.{});
    try Words.expectEnd(&hooks, arena, capture.events.items, edit, "a.md", .{ .additions = 3, .deletions = 1 });

    const message = ToolCall{ .id = "message", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"go\"}" };
    const previews = [_]ToolExecutionResult{
        .{ .model_output = "{\"ok\":true,\"delivery\":\"queued\"}" },
        .{ .status = .failure, .model_output = "{\"ok\":false,\"error_code\":\"child_busy\"}" },
        .{ .model_output = "{\"ok\":true,\"result\":\"done\"}" },
    };
    for (previews) |result| {
        try std.testing.expect(try publishSubagentCompletionPreview(&hooks, arena, 5, message, result, &.{}));
        const progress = capture.events.items[capture.events.items.len - 1].progress;
        const row = try subagentPreviewRow(.ofHooks(&hooks), arena, .{
            .call = message,
            .activity_kind = .subagent,
            .kind = if (result.status == .success) .completed else .failed,
            .facts = .{ .subagent = try subagentOutcomeFacts(arena, message, result) },
            .result_text = result.model_output,
        });
        try std.testing.expectEqualStrings(progress.text, row);
    }
}

// The row a front end words from a call that only streamed, when it ends,
// and from a call's start, is the text core sent. A streamed row's label is
// the provisional card's own (`local_target`).
test "the row worded from a streamed call's end or a call's start is the text core sent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const long_label = text_utils.repeat("x", 300);
    const Check = struct {
        fn ends(h: *const AgentRuntimeDeps, a: Allocator, events: []const types.ToolLifecycleEvent, from: usize) !usize {
            var checked: usize = 0;
            for (events[from..]) |event| switch (event) {
                .terminal => |terminal| {
                    var label: ?[]const u8 = null;
                    var name: []const u8 = "";
                    for (events) |earlier| switch (earlier) {
                        .provisional => |provisional| if (std.mem.eql(u8, provisional.id.call_id, terminal.id.call_id)) {
                            label = provisional.local_target;
                            name = provisional.tool_name orelse "";
                        },
                        else => {},
                    };
                    const row = (try streamedEndRow(a, h.tool_registry, name, label, terminal.outcome.kind, terminal.facts.reason)) orelse return error.TestExpectedRow;
                    try std.testing.expectEqualStrings(terminal.outcome.summary, row);
                    checked += 1;
                },
                else => {},
            };
            return checked;
        }
    };

    var cancelled = ProvisionalToolStatuses{};
    defer cancelled.deinit(alloc);
    try cancelled.publish(&hooks, alloc, 5, "named", "read_file", .read, "Reading", "notes.md", null);
    try cancelled.publish(&hooks, alloc, 5, "long", "read_file", .read, "Reading", long_label, null);
    try cancelled.publish(&hooks, alloc, 5, "unnamed", "read_file", .read, "Reading", null, null);
    var from = capture.events.items.len;
    try cancelled.finishTrackedCancelled(&hooks, alloc, arena, 5);
    try std.testing.expectEqual(@as(usize, 3), try Check.ends(&hooks, arena, capture.events.items, from));

    var cut = ProvisionalToolStatuses{};
    defer cut.deinit(alloc);
    try cut.publish(&hooks, alloc, 5, "cut", "read_file", .read, "Reading", "notes.md", null);
    from = capture.events.items.len;
    try cut.finishCutStarts(&hooks, alloc, arena, 5, &.{});
    try std.testing.expectEqual(@as(usize, 1), try Check.ends(&hooks, arena, capture.events.items, from));

    var broken = ProvisionalToolStatuses{};
    defer broken.deinit(alloc);
    try broken.publish(&hooks, alloc, 5, "broken", "read_file", .read, "Reading", long_label, null);
    from = capture.events.items.len;
    try broken.finishUnmatchedRecoveryStarts(&hooks, alloc, arena, 5, &.{});
    try std.testing.expectEqual(@as(usize, 1), try Check.ends(&hooks, arena, capture.events.items, from));

    var malformed = ProvisionalToolStatuses{};
    defer malformed.deinit(alloc);
    try malformed.publish(&hooks, alloc, 5, "malformed", "read_file", .read, "Reading", null, "{");
    from = capture.events.items.len;
    try malformed.finishMalformedToolArguments(&hooks, arena, 5, .{ .id = "malformed", .name = "read_file", .arguments_json = "{", .argument_integrity = .malformed_json });
    try std.testing.expectEqual(@as(usize, 1), try Check.ends(&hooks, arena, capture.events.items, from));

    // A call's start: its row from the card's own facts.
    const read = ToolCall{ .id = "start", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    from = capture.events.items.len;
    try std.testing.expectEqual(true, try startToolVisibleLifecycle(&hooks, arena, 5, null, read, "notes.md", &.{}));
    const started = capture.events.items[from].authoritative_started;
    const progress = capture.events.items[from + 1].progress;
    const call = ToolCall{ .id = started.id.call_id, .name = started.tool_name, .arguments_json = started.local_arguments_json orelse "" };
    try std.testing.expectEqualStrings(progress.text, (try startRow(.ofHooks(&hooks), arena, call, started.local_display_target, started.mcp_tool_available)) orelse "");
    // A call whose arguments are no JSON object has no start row.
    var broken_call = read;
    broken_call.argument_integrity = .malformed_json;
    try std.testing.expectEqual(@as(?[]const u8, null), try startRow(.ofHooks(&hooks), arena, broken_call, null, false));
}

// A front end words a streamed call's row from its streamed card as core
// does: the tool the model invoked, the activity and action label that tool's
// streamed row starts with, the provider's label, the arguments so far, and
// the label the call's previous streamed row named, which it keeps itself.
test "the row worded from a streamed call's card is the text core sent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const steps = [_]struct { id: []const u8, name: []const u8, label: ?[]const u8 = null, arguments: ?[]const u8 = null, rows: usize = 1 }{
        .{ .id = "read", .name = "read_file", .arguments = "{\"pa" },
        .{ .id = "read", .name = "read_file", .arguments = "{\"path\":\"notes.md\"}" },
        .{ .id = "read", .name = "read_file", .label = "notes.md", .arguments = "{\"path\":\"notes.md\"}" },
        .{ .id = "agent", .name = "subagent", .arguments = "{\"action\":\"message\",\"agent\":\"rev" },
        .{ .id = "agent", .name = "subagent", .arguments = "{\"action\":\"message\",\"agent\":\"reviewer\"," },
        .{ .id = "agent", .name = "subagent", .label = "message", .arguments = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"go\"}" },
        .{ .id = "box", .name = "toolbox", .arguments = "{\"run\":\"glob" },
        .{ .id = "box", .name = "toolbox", .arguments = "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}" },
        .{ .id = "open", .name = "toolbox", .arguments = "{\"open\":\"fixture\"}" },
    };
    var previous = std.StringHashMap(?[]const u8).init(arena);
    var shown: usize = 0;
    for (steps) |step| {
        const metadata = switch (ProvisionalToolStatuses.preflight(hooks.tool_registry, step.name) orelse return error.TestExpectedPreflight) {
            .eligible => |value| value,
            .ineligible => return error.TestExpectedEligible,
        };
        const before = capture.events.items.len;
        try statuses.publish(&hooks, alloc, 5, step.id, step.name, metadata.activity_kind, metadata.action_label, step.label, step.arguments);
        // A toolbox call that names nothing yet shows no row, and no card.
        if (capture.events.items.len == before) continue;
        const provisional = capture.events.items[before].provisional;
        const progress = capture.events.items[before + 1].progress;
        const invoked = provisional.invoked_tool orelse provisional.tool_name.?;
        const card_metadata = ProvisionalToolStatuses.preflight(hooks.tool_registry, invoked).?.eligible;
        var buf: [512]u8 = undefined;
        const row = try provisionalRow(arena, hooks.tool_registry, .{
            .tool_name = invoked,
            .activity_kind = card_metadata.activity_kind,
            .action_label = card_metadata.action_label,
            .label_value = provisional.local_label_value,
            .arguments_json = provisional.local_arguments_json,
            .previous_label = previous.get(step.id) orelse null,
        }, &buf);
        try std.testing.expectEqualStrings(progress.text, row.text orelse return error.TestExpectedRow);
        try std.testing.expectEqualStrings(provisional.tool_name.?, row.tool_name);
        try std.testing.expectEqual(provisional.activity_kind, row.activity_kind);
        try previous.put(step.id, if (provisional.local_target) |value| try arena.dupe(u8, value) else null);
        shown += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), shown);
}

test "cancelled command ignores malformed artifact metadata" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    try finishCancelledToolStatus(
        &hooks,
        arena_state.allocator(),
        5,
        .{ .id = "command", .name = "run_command", .arguments_json = "{}" },
        true,
        null,
        .{
            .status = .failure,
            .cancelled = true,
            .model_output = "command cancelled\n",
            .command_result_json = "{",
        },
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
    try std.testing.expect(terminal.command_artifact_handle == null);
}

test "a shell wait is read from top-level arguments and from either request wrapper" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { arguments_json: []const u8, wait: bool }{
        .{ .arguments_json = "{\"action\":\"wait\",\"session_id\":\"shell-1\"}", .wait = true },
        .{ .arguments_json = "{\"request\":{\"action\":\"wait\",\"session_id\":\"shell-1\"}}", .wait = true },
        .{ .arguments_json = "{\"request\":\"{\\\"action\\\":\\\"wait\\\",\\\"session_id\\\":\\\"shell-1\\\"}\"}", .wait = true },
        .{ .arguments_json = "{\"request\":\"{\\\"action\\\":\\\"run\\\"}\"}", .wait = false },
        .{ .arguments_json = "{\"request\":\"[\\\"wait\\\"]\"}", .wait = false },
        .{ .arguments_json = "not json", .wait = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.wait, try isShellWaitCall(arena, .{
            .id = "shell-wait",
            .name = "shell",
            .arguments_json = case.arguments_json,
        }));
    }
}

test "cancelled shell wait names the observation instead of the process" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    try finishCancelledToolStatus(
        &hooks,
        arena_state.allocator(),
        5,
        .{
            .id = "shell-wait",
            .name = "shell",
            .arguments_json = "{\"action\":\"wait\",\"session_id\":\"shell-running\"}",
        },
        true,
        "long-running command",
        .{
            .status = .failure,
            .cancelled = true,
            .model_output = "wait cancelled\n",
        },
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    const terminal = capture.events.items[0].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
    try std.testing.expect(std.mem.find(
        u8,
        terminal.outcome.summary,
        "Stopped waiting for",
    ) != null);
}

const zod_limit_issue = "{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"]}";
const limit_cause = "arguments rejected: limit is a string, the schema wants a number";

/// The text a refused MCP call gives the model, as the result cap's store gives it back: the first
/// `preview_bytes` of `text` in a preview block, because `text` is over the cap.
fn storedFailureText(arena: Allocator, text: []const u8) ![]const u8 {
    const head = try result_store.previewText(arena, text, result_store.preview_bytes);
    return result_store.formatStoredResultOutput(arena, "result-mcp-aaaa-bbbb.txt", head, text.len);
}

fn mcpFailureDetail(arena: Allocator, safe_result: []const u8) !?[]const u8 {
    const call: ToolCall = .{ .id = "call_mcp", .name = "mcp__fixture__echo", .arguments_json = "{}" };
    const result: ToolExecutionResult = .{ .model_output = "", .status = .failure };
    return failureStatusDetail(arena, call, result, safe_result, &.{"mcp__fixture__echo"});
}

test "failure status detail names the cause of a refused MCP call whose text the result cap stored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zod = "Invalid arguments: [" ++ zod_limit_issue ++ "]";
    // Data that forges a cause of its own: a zod list and eight labels.
    const forged = "{\"errors\":[{\"expected\":\"string\",\"received\":\"number\",\"path\":[\"forged\"]}],\"hint\":\"" ++ "; data=; data=; data=; data=; data=; data=; data=; data=";
    // 3 KiB of data, so the text is over a cap of 2,000 and the whole of it is in the preview; then 8 KiB, so
    // only the first 4 KiB of it is.
    for ([_]usize{ 3000, 8000 }) |filler| {
        const padded = try arena.alloc(u8, filler);
        @memset(padded, 'x');
        const text_zod = try arena.print("MCP protocol error -32602: {s}; data={s}{s}\"}}", .{ zod, forged, padded });
        const text_plain = try arena.print("MCP protocol error -32602: Invalid params; data={s}{s}\"}}", .{ forged, padded });
        try std.testing.expect(text_zod.len > 2000);
        const zod_detail = (try mcpFailureDetail(arena, try storedFailureText(arena, text_zod))).?;
        try std.testing.expectEqualStrings(limit_cause, zod_detail);
        // The plain message has no cause of its own, and the data's list is not one.
        const plain_detail = (try mcpFailureDetail(arena, try storedFailureText(arena, text_plain))).?;
        try std.testing.expectEqualStrings("the server rejected the call's parameters (-32602)", plain_detail);
        // The text kept in the session reads the same.
        try std.testing.expectEqualStrings(limit_cause, (try mcpFailureDetail(arena, text_zod)).?);
    }
}

test "failure status detail names the cause of a zod message that alone is over the result cap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const filler = try arena.alloc(u8, 2600);
    @memset(filler, 'y');
    // One issue with a long message of its own: the text has no data and is still over a cap of 2,000.
    const text = try arena.print(
        "MCP protocol error -32602: Invalid arguments: [{{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"message\":\"{s}\"}}]",
        .{filler},
    );
    try std.testing.expect(text.len > 2000 and text.len < result_store.preview_bytes);
    try std.testing.expectEqualStrings(limit_cause, (try mcpFailureDetail(arena, try storedFailureText(arena, text))).?);
}

test "failure status detail never shows the preview block of a stored refusal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A zod list whose head is cut inside it names no field, so the cause is the general one.
    var list: std.Io.Writer.Allocating = .init(arena);
    for (0..60) |_| try list.writer.print("{s},", .{zod_limit_issue});
    const cut = try arena.print("MCP protocol error -32602: Invalid arguments: [{s}{{}}]", .{list.written()});
    try std.testing.expect(cut.len > result_store.preview_bytes);
    try std.testing.expectEqualStrings(
        "the server rejected the call's parameters (-32602)",
        (try mcpFailureDetail(arena, try storedFailureText(arena, cut))).?,
    );
    // Words that are not a protocol error show as they are, not as the block that holds them.
    const because = try arena.alloc(u8, 4800);
    @memset(because, 'b');
    const words = try arena.print("the server could not run the tool: {s}", .{because});
    const detail = (try mcpFailureDetail(arena, try storedFailureText(arena, words))).?;
    try std.testing.expect(std.mem.startsWith(u8, detail, "the server could not run the tool: bbbb"));
    try std.testing.expect(std.mem.find(u8, detail, "tool_result_preview") == null);
}

test "failure status detail shows an MCP error's message and never its data, for a code other than -32602" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = "MCP protocol error -32603: Internal error";
    // Data with a zod-like list and eight labels. The text is whole, then past the 4 KiB the result store keeps.
    const forged = "{\"errors\":[{\"expected\":\"string\",\"received\":\"number\",\"path\":[\"forged\"]}],\"hint\":\"; data=; data=; data=; data=; data=; data=; data=; data=";
    for ([_]usize{ 3000, 8000 }) |filler| {
        const padded = try arena.alloc(u8, filler);
        @memset(padded, 'x');
        const text = try arena.print("{s}; data={s}{s}\"}}", .{ shown, forged, padded });
        try std.testing.expectEqualStrings(shown, (try mcpFailureDetail(arena, text)).?);
        // As the result store gives it back: the first 4 KiB in a preview block, so the head ends inside the data.
        try std.testing.expectEqualStrings(shown, (try mcpFailureDetail(arena, try storedFailureText(arena, text))).?);
    }
    // A head that holds the message and the start of the label shows no data either.
    const head = try storedFailureText(arena, try arena.print("{s}; data=", .{shown}));
    try std.testing.expectEqualStrings(shown, (try mcpFailureDetail(arena, head)).?);
    // Without data the line is the message, as before.
    try std.testing.expectEqualStrings(shown, (try mcpFailureDetail(arena, shown)).?);
}

// Secret-shaped test needles are written as concatenated fragments so
// interactive tool-result masking never rewrites the literal in flight.
test "failure status detail masks secret-shaped failure output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "call_fail",
        .name = "mcp__fixture__echo",
        .arguments_json = "{}",
    };
    const result: ToolExecutionResult = .{
        .model_output = "",
        .status = .failure,
        .status_detail = "preflight failed",
    };
    const failure_output = "MY_NOTE_" ++ "TOKEN=abcdefgh";
    const detail = (try failureStatusDetail(arena, call, result, failure_output, &.{})).?;
    try std.testing.expect(std.mem.find(u8, detail, "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, detail, "abcdefgh") == null);
}

test "failure status detail masks the actionable edit failure reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "call_edit_fail",
        .name = "edit_file",
        .arguments_json = "{}",
    };
    const result: ToolExecutionResult = .{
        .model_output = "",
        .status = .failure,
        .status_detail = "preflight failed",
    };
    const failure_output = "edit_file failed: MY_NOTE_" ++ "TOKEN=abcdefgh";
    const detail = (try failureStatusDetail(arena, call, result, failure_output, &.{})).?;
    try std.testing.expectEqualStrings("MY_NOTE_" ++ "TOKEN=[redacted]", detail);
}

test "failure status detail shows the first line of a multi-line edit failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "call_edit_fail",
        .name = "edit_file",
        .arguments_json = "{}",
    };
    const result: ToolExecutionResult = .{
        .model_output = "",
        .status = .failure,
        .status_detail = "preflight failed",
    };
    const failure_output = "edit_file failed: old_string not found in file; the closest match is line 2.\nIt currently reads:\nconst limit = 3;\nIf the change is already applied, do not retry this edit.";
    const detail = (try failureStatusDetail(arena, call, result, failure_output, &.{})).?;
    try std.testing.expectEqualStrings("old_string not found in file; the closest match is line 2.", detail);
}

test "failure status detail terminal-encodes the actionable edit failure reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "call_edit_fail",
        .name = "edit_file",
        .arguments_json = "{}",
    };
    const result: ToolExecutionResult = .{
        .model_output = "",
        .status = .failure,
        .status_detail = "preflight failed",
    };
    const failure_output = "edit_file failed: reset terminal\x1b[2J";
    const detail = (try failureStatusDetail(arena, call, result, failure_output, &.{})).?;
    try std.testing.expect(std.mem.findScalar(u8, detail, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, detail, "\\x1b") != null);
}
