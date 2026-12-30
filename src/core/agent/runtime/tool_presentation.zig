const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const mem_utils = @import("../../shared/mem_utils.zig");
const collections = @import("../../shared/collections.zig");
const toolbox = @import("../../tooling/toolbox.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const managed_execution = @import("../../execution/managed_execution.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const types = @import("../../shared/types.zig");
const shared_theme = @import("../../shared/theme.zig");
const text_utils = @import("../../shared/text_utils.zig");
const url_reader = @import("../../shared/url_reader.zig");
const execution_memory = @import("../execution_memory.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_args = @import("../../tooling/tool_args.zig");
const tooling_presentation = @import("../../tooling/tool_presentation.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const mcp_tool_result = @import("../../mcp/tool_result.zig");
const mcp_tool_words = @import("../../mcp/tool_words.zig");
const result_store = @import("../../session/result_store.zig");
const activity_status = @import("../../output/activity_status.zig");
const diff = @import("../../output/diff.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_result_notice = @import("../../tooling/shell_result_notice.zig");
const tool_result_display = @import("../../tooling/tool_result_display.zig");
const read_result_presentation = @import("../../tooling/read_tool_result_presentation.zig");
const command_result_mapping = if (@import("builtin").is_test)
    @import("../../tooling/command_result_mapping.zig")
else
    struct {};
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const live_line_interval_ms: i64 = @divExact(activity_status.activity_blink_half_period_ms, 2);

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
fn wholeArguments(scratch: Allocator, arguments_json: ?[]const u8) Allocator.Error!?[]const u8 {
    const json = arguments_json orelse return null;
    const trimmed = std.mem.trim(u8, json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return null;
    return if (try std.json.validate(scratch, json)) json else null;
}

/// What a row names a call by when nothing better is known: a name the model
/// sent that reads as an MCP tool, in words (`tool_words.guess`), else the
/// name as typed, since it may be no tool fx has. Lives in `arena` or is
/// static.
fn fallbackToolDisplay(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    tool_name: []const u8,
) Allocator.Error![]const u8 {
    // Provider-executed search backends are never registered locally; their
    // stream names (exa_search, ...) are internal identifiers, not display copy.
    if (tooling_presentation.isProviderSearchAlias(tool_name)) return "web search";
    if (types.isMcpToolName(tool_name)) if (try mcp_tool_words.guess(arena, tool_name, "")) |words| return words;
    const lookup_name = if (std.mem.eql(u8, tool_name, "run_command"))
        "shell"
    else
        tool_name;
    return if (registry.lookup(lookup_name) != null) "tool call" else tool_name;
}

pub const ProvisionalToolStatuses = struct {
    const TrackedStatus = struct {
        id: []u8,
        tool_name: []u8,
        label_value: ?[]u8,
        /// The last progress label published for this call, so repeated
        /// argument chunks before the next milestone do not republish an
        /// identical row.
        last_progress_label: ?[]u8 = null,
        /// Whether the call runs an MCP tool, whose `label_value` is the
        /// tool's words, so its cancelled row says it in an MCP call's words.
        runs_mcp: bool = false,
        /// Reserved step ordinal so later known provisional rows keep model
        /// order beside earlier non-provisional calls.
        step_order: ?types.ToolStepOrder = null,
        /// Whether the call's row was published.
        shown: bool = true,
        /// Whether whole redacted arguments have already been published on the provisional detail.
        arguments_sent: bool = false,
        /// Preserved fail-closed steering flag so argument-progress updates do not drop or weaken it.
        blocks_steering: bool = true,
        line_scanner: tooling_presentation.StreamedLineScanner = .{},
        sent_lines: types.LiveLineCounts = .{},
        last_lines_ms: ?i64 = null,

        fn deinit(self: *TrackedStatus, alloc: Allocator) void {
            alloc.free(self.id);
            alloc.free(self.tool_name);
            if (self.label_value) |value| alloc.free(value);
            if (self.last_progress_label) |label| alloc.free(label);
            self.line_scanner.deinit();
            self.* = undefined;
        }
    };

    tracked: std.ArrayList(TrackedStatus) = .empty,
    terminal_ids: std.ArrayList([]u8) = .empty,
    step_id: u64 = 0,
    presentation_group_id: ?types.ToolPresentationGroupId = null,
    skill_locations: ?*const skill_contract.Locations = null,

    fn lifecycleId(self: *const ProvisionalToolStatuses, turn_id: u64, call_id: []const u8) types.ToolLifecycleId {
        return .{ .turn_id = turn_id, .step_id = self.step_id, .call_id = call_id };
    }

    fn withStepId(self: *const ProvisionalToolStatuses, call: ToolCall) ToolCall {
        if (call.step_order != null or self.step_id == 0) return call;
        var scoped = call;
        scoped.step_order = .{ .step_id = self.step_id, .ordinal = 0 };
        return scoped;
    }

    const StartPreflight = struct {
        action_label: []const u8,
        activity_kind: types.ToolActivityKind,
        provider_executed: bool = false,
        emit_provisional: bool = true,
    };

    pub fn deinit(self: *ProvisionalToolStatuses, alloc: Allocator) void {
        for (self.tracked.items) |*status| status.deinit(alloc);
        self.tracked.deinit(alloc);
        for (self.terminal_ids.items) |id| alloc.free(id);
        self.terminal_ids.deinit(alloc);
    }

    pub fn preflight(registry: tool_dispatch.Registry, tool_name: []const u8, pending_tool_headers: bool) ?StartPreflight {
        if (tooling_presentation.isProviderSearchAlias(tool_name)) {
            return .{
                .action_label = "Searching",
                .activity_kind = .read,
                .provider_executed = true,
                .emit_provisional = true,
            };
        }
        const lookup_name = if (std.mem.eql(u8, tool_name, "run_command"))
            "shell"
        else
            tool_name;
        const spec = registry.lookup(lookup_name) orelse return null;
        if (!pending_tool_headers) {
            const emit = spec.executor_kind != .terminal and
                spec.activity_kind != .ask and
                spec.activity_kind != .write and
                spec.activity_kind != .edit;
            return .{
                .action_label = spec.action_label,
                .activity_kind = spec.activity_kind,
                .provider_executed = spec.provider_executed,
                .emit_provisional = emit,
            };
        }
        return .{
            .action_label = tooling_presentation.pendingActionLabel(
                spec.name,
                spec.activity_kind,
                spec.provider_executed,
                spec.action_label,
            ),
            .activity_kind = spec.activity_kind,
            .provider_executed = spec.provider_executed,
            .emit_provisional = true,
        };
    }

    pub fn publishWithOrder(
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
        step_order: ?types.ToolStepOrder,
        blocks_steering: bool,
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
        var scratch = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
        defer scratch.deinit();
        const whole_args = try wholeArguments(scratch.allocator(), arguments_json);
        const parsed_args: ?std.json.ObjectMap = if (whole_args) |json|
            tool_args.parseToolArgsObject(scratch.allocator(), json) catch null
        else
            null;
        const is_toolbox = toolbox.isCall(tool_name);
        const is_subagent = std.mem.eql(u8, tool_name, "subagent");
        var observed_label: ?[]const u8 = null;
        var observed_kind = activity_kind;
        var shown_tool_name = tool_name;
        var shown_arguments_json = arguments_json;
        var suppress_non_tui_toolbox = false;
        // The facts the transcript places the call's row by, sent with the
        // call before the label that names it: the target its arguments name,
        // whole and masked, and whether a toolbox open names a skill.
        var fact_target: ?[]const u8 = null;
        var fact_entry: ?types.ToolboxEntryKind = null;
        const argument_label: ?[]const u8 = if (is_toolbox) resource: {
            const json = arguments_json orelse break :resource null;
            if (try toolboxBuiltinRunRow(scratch.allocator(), hooks.tool_registry, json, hooks.pending_tool_headers, &buf)) |row| {
                observed_label = row.label_value;
                fact_target = row.target;
                observed_kind = row.activity_kind;
                shown_tool_name = row.tool_name;
                shown_arguments_json = row.arguments_json;
                if (row.label == null and !hooks.pending_tool_headers) suppress_non_tui_toolbox = true;
                break :resource row.label;
            }
            const args = parsed_args orelse streamed: {
                const action = tooling_presentation.toolboxStreamedAction(scratch.allocator(), json) catch break :resource null;
                break :streamed tool_args.parseToolArgsObject(scratch.allocator(), action orelse break :resource null) catch break :resource null;
            };
            const spec = hooks.tool_registry.lookup(tool_name) orelse break :resource null;
            var call = ToolCall{ .id = "", .name = tool_name, .arguments_json = json };
            // A plain name can refer to a tool or a skill. Use the same catalog
            // as execution, without opening the file before the call starts.
            if (hooks.pending_tool_headers) {
                if (tool_args.optionalStringArg(args, "open")) |target| {
                    if (try toolbox.skillNamed(scratch.allocator(), self.skill_locations, target) != null) call.toolbox_entry = .skill;
                }
            }
            const shown = try tooling_presentation.shownAction(scratch.allocator(), hooks.tool_registry, spec, args, call);
            const presentation = shown.presentation;
            // The skill or tool it opens or the tool it runs, as its arguments
            // name it, not the words its label shows.
            if (tool_dispatch.presentationLabelValue(presentation, args)) |raw| if (raw.len > 0) {
                fact_target = try text_utils.maskSecrets(scratch.allocator(), raw);
            };
            if (presentation.label_arg_kind == .open) fact_entry = toolbox.openKind(args, call.toolbox_entry, hooks.tool_registry);
            const raw_value = shown.value orelse break :resource null;
            const masked_value = try text_utils.maskSecrets(scratch.allocator(), raw_value);
            const bounded_value = text_utils.utf8PrefixByBytes(masked_value, provisional_target_max_bytes);
            if (bounded_value.len == 0) break :resource null;
            const encoded = text_utils.encodeTerminalSafe(scratch.allocator(), masked_value, provisional_target_max_bytes) catch break :resource null;
            const shown_verb = if (!hooks.pending_tool_headers)
                presentation.action_label
            else if (presentation.label_arg_kind == .open and toolbox.openKind(args, call.toolbox_entry, hooks.tool_registry) == .skill)
                "Reading"
            else
                pendingToolboxVerb(presentation);
            const formatted = formatProvisionalProgressLabel(&buf, shown_verb, encoded.bytes) catch break :resource null;
            observed_label = bounded_value;
            observed_kind = presentation.activity_kind;
            break :resource formatted;
        } else null;
        if (!hooks.pending_tool_headers and is_toolbox and (suppress_non_tui_toolbox or argument_label == null)) {
            _ = try self.recordTracked(alloc, tool_id, tool_name, observed_label);
            if (self.findTracked(tool_id)) |index| self.tracked.items[index].shown = false;
            return;
        }

        // Resolve only a known target field by tool kind. Never use an
        // arbitrary first-string `label_value` when `arguments_json` is
        // supplied (e.g., AI Gateway passes `extractFirstJsonStringValue`,
        // which can be `"run"`, write `content`, or edit `old_string`).
        var is_url_target = false;
        const raw_target: ?[]const u8 = if (is_toolbox)
            observed_label
        else if (is_subagent)
            if (parsed_args) |args|
                tooling_presentation.parsedSubagentAgent(args) orelse self.trackedLabel(tool_id)
            else if (arguments_json) |json|
                tooling_presentation.subagentStreamedAgent(json) orelse self.trackedLabel(tool_id)
            else
                self.trackedLabel(tool_id)
        else resolve: {
            const lookup_name = if (std.mem.eql(u8, tool_name, "run_command")) "shell" else tool_name;
            if (hooks.tool_registry.lookup(lookup_name)) |spec| {
                const hides_target = spec.executor_kind == .ask_user_question or std.mem.eql(u8, spec.name, "monitor");
                if (hides_target) break :resolve null;
                is_url_target = spec.label_arg_kind == .url;
                const is_shell = spec.executor_kind == .terminal or spec.executor_kind == .run_command;
                // Pending shell/run_command rows never embed raw command text in
                // provisional progress; compact UI summarizes completed redacted
                // `arguments_json` via `shortCommandSteps`/`collectShortSteps`.
                if (is_shell) break :resolve null;
                if (arguments_json) |json| {
                    if (parsed_args == null) if (self.trackedLabel(tool_id)) |tracked| {
                        if (tracked.len < provisional_target_max_bytes) break :resolve tracked;
                    };
                    const value = if (parsed_args) |args| blk: {
                        const presentation = tool_dispatch.presentationForArgs(spec.*, args);
                        is_url_target = presentation.label_arg_kind == .url;
                        break :blk try tooling_presentation.statusLabelValue(scratch.allocator(), presentation, args);
                    } else if (tooling_presentation.streamedLabelValue(spec.label_arg_kind, json)) |streamed|
                        try tooling_presentation.shownLabelValue(scratch.allocator(), spec.label_arg_kind, streamed)
                    else
                        null;
                    break :resolve value orelse self.trackedLabel(tool_id);
                }
                if (label_value) |hint| {
                    break :resolve try tooling_presentation.shownLabelValue(scratch.allocator(), spec.label_arg_kind, hint);
                }
                break :resolve self.trackedLabel(tool_id);
            }
            if (tooling_presentation.isProviderSearchAlias(tool_name)) {
                if (arguments_json) |json| {
                    const query = if (parsed_args) |args|
                        tool_args.optionalStringArg(args, "query")
                    else
                        tooling_presentation.streamedLabelValue(.query, json);
                    break :resolve query orelse self.trackedLabel(tool_id);
                }
                break :resolve label_value orelse self.trackedLabel(tool_id);
            }
            if (arguments_json != null) break :resolve self.trackedLabel(tool_id);
            break :resolve label_value orelse self.trackedLabel(tool_id);
        };

        const max_target_bytes: usize = if (is_subagent) 64 else provisional_target_max_bytes;
        const masked_target: ?[]const u8 = if (raw_target) |value| blk: {
            if (value.len == 0) break :blk null;
            // URL targets already passed through `url_reader.displayAlloc`,
            // which strips userinfo and replaces secret query values with
            // `<redacted>`.
            if (is_url_target) break :blk value;
            break :blk try text_utils.maskSecrets(scratch.allocator(), value);
        } else null;
        if (!is_toolbox) {
            observed_label = if (masked_target) |masked|
                text_utils.utf8PrefixByBytes(masked, max_target_bytes)
            else
                null;
            fact_target = if (masked_target) |masked| try scratch.allocator().dupe(u8, masked) else null;
        }
        const shown_label = if (masked_target) |masked|
            (try text_utils.encodeTerminalSafe(scratch.allocator(), masked, max_target_bytes)).bytes
        else
            null;
        const resolved_action_label = if (hooks.pending_tool_headers and !is_toolbox)
            tooling_presentation.pendingActionLabelForTarget(action_label, shown_label != null)
        else
            action_label;
        const label = argument_label orelse try formatProvisionalProgressLabel(&buf, resolved_action_label, shown_label);
        const recorded = try self.recordTracked(
            alloc,
            tool_id,
            tool_name,
            observed_label,
        );
        const index = self.findTracked(tool_id).?;
        if (observed_label != null) self.tracked.items[index].runs_mcp = observed_kind == .mcp;
        if (step_order) |order| self.tracked.items[index].step_order = order;
        self.tracked.items[index].blocks_steering = if (recorded) blocks_steering else self.tracked.items[index].blocks_steering or blocks_steering;
        const provisional_arguments: ?[]const u8 = if (try wholeArguments(scratch.allocator(), shown_arguments_json)) |whole|
            try execution_memory.redactToolArgumentsJson(scratch.allocator(), shown_tool_name, whole)
        else
            null;
        if (file_mutation_contract.isToolName(shown_tool_name)) if (shown_arguments_json) |args| {
            _ = self.tracked.items[index].line_scanner.feed(alloc, std.mem.eql(u8, shown_tool_name, "edit_file"), args);
        };
        const lines = self.tracked.items[index].line_scanner.counts;
        const lines_changed = !std.meta.eql(lines, self.tracked.items[index].sent_lines);
        if (!recorded and provisional_arguments == null and !lines_changed) {
            if (self.tracked.items[index].last_progress_label) |previous| {
                if (std.mem.eql(u8, previous, label)) return;
            }
        }
        const owned_progress_label = try alloc.dupe(u8, label);
        errdefer alloc.free(owned_progress_label);
        self.tracked.items[index].shown = true;
        if (provisional_arguments != null) self.tracked.items[index].arguments_sent = true;
        const tracked = self.tracked.items[index];
        const provider_executed = !is_toolbox and streamStartMayHaveExecutedAtProvider(hooks.tool_registry, shown_tool_name);
        const lifecycle_id: types.ToolLifecycleId = .{
            .turn_id = turn_id,
            .step_id = if (self.step_id != 0) self.step_id else if (tracked.step_order) |order| order.step_id else 0,
            .call_id = tool_id,
        };
        hooks.push_tool_lifecycle(hooks.ctx, .{
            .provisional = .{
                .id = lifecycle_id,
                .presentation_group_id = self.presentation_group_id,
                .tool_name = shown_tool_name,
                .activity_kind = observed_kind,
                .arguments_json = provisional_arguments,
                .provider_executed = provider_executed,
                .blocks_steering = tracked.blocks_steering,
                .step_order = tracked.step_order,
                .cancelled_summary = try trackedCancelledSummary(scratch.allocator(), hooks.tool_registry, tracked),
                .live_lines = lines,
                .target = fact_target,
                .toolbox_entry = fact_entry,
            },
        }) catch |err| {
            if (recorded) self.forget(alloc, tool_id);
            return err;
        };
        self.tracked.items[index].sent_lines = lines;
        hooks.push_tool_lifecycle(hooks.ctx, .{
            .progress = .{
                .id = lifecycle_id,
                .text = label,
            },
        }) catch |err| {
            alloc.free(owned_progress_label);
            debug_trace.logf("ui_activity", "dropped provisional tool progress publish: {t}", .{err});
            return;
        };
        if (self.tracked.items[index].last_progress_label) |previous| alloc.free(previous);
        self.tracked.items[index].last_progress_label = owned_progress_label;
    }

    /// Maps `shownAction`'s live toolbox verb to its preparing verb, falling
    /// back to `Preparing to use` for MCP action verbs until execution starts.
    fn pendingToolboxVerb(presentation: tool_dispatch.CallPresentation) []const u8 {
        const mapped = tooling_presentation.pendingToolboxActionLabel(presentation.action_label);
        if (presentation.activity_kind == .mcp and std.mem.eql(u8, mapped, tooling_presentation.pending_toolbox_label)) {
            return tooling_presentation.pending_mcp_label;
        }
        return mapped;
    }

    /// Updates a streaming call's pending row in place as soon as its
    /// arguments name a target: a subagent's name, a shell command, a
    /// toolbox call's inner action or builtin target, or a builtin's path,
    /// pattern, URL, or query. A row that already has its target stays as it
    /// is.
    pub fn observeArguments(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        turn_id: u64,
        tool_id: []const u8,
        arguments: []const u8,
        now_ms: i64,
    ) !void {
        const index = self.findTracked(tool_id) orelse return;
        const status = &self.tracked.items[index];
        const is_shell = std.mem.eql(u8, status.tool_name, "shell") or std.mem.eql(u8, status.tool_name, "run_command");
        var record_lines_ms = false;
        if (file_mutation_contract.isToolName(status.tool_name)) {
            const counts = status.line_scanner.feed(alloc, std.mem.eql(u8, status.tool_name, "edit_file"), arguments);
            record_lines_ms = !std.meta.eql(counts, status.sent_lines);
            if (status.label_value != null) {
                const due = if (status.last_lines_ms) |last| now_ms -| last >= live_line_interval_ms else true;
                if (!record_lines_ms or (!due and status.line_scanner.state != .done)) return;
                if (try self.publishObserved(hooks, alloc, turn_id, status, arguments)) {
                    if (self.findTracked(tool_id)) |i| self.tracked.items[i].last_lines_ms = now_ms;
                }
                return;
            }
        }
        if (status.label_value != null) return;
        if (std.mem.eql(u8, status.tool_name, "subagent")) {
            if (tooling_presentation.subagentStreamedAgent(arguments) == null) return;
        } else if (toolbox.isCall(status.tool_name)) {
            if (status.arguments_sent or !try toolboxArgumentsNameAction(alloc, arguments)) return;
        } else if (is_shell) {
            if (status.arguments_sent or !try argumentsObjectComplete(alloc, arguments)) return;
        } else {
            const spec = hooks.tool_registry.lookup(status.tool_name) orelse return;
            if (tooling_presentation.streamedLabelValue(spec.label_arg_kind, arguments) == null) return;
        }
        if (try self.publishObserved(hooks, alloc, turn_id, status, arguments) and record_lines_ms) {
            if (self.findTracked(tool_id)) |i| self.tracked.items[i].last_lines_ms = now_ms;
        }
    }

    fn publishObserved(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        turn_id: u64,
        status: *const TrackedStatus,
        arguments: []const u8,
    ) !bool {
        const metadata = preflight(hooks.tool_registry, status.tool_name, hooks.pending_tool_headers) orelse return false;
        if (!metadata.emit_provisional) return false;
        try self.publishWithOrder(hooks, alloc, turn_id, status.id, status.tool_name, metadata.activity_kind, metadata.action_label, null, arguments, null, status.blocks_steering);
        return true;
    }

    /// Whether a toolbox call's arguments so far say what it does: a run or
    /// an open whose whole value streamed in, or the whole call, which a
    /// search waits for.
    fn toolboxArgumentsNameAction(alloc: Allocator, arguments: []const u8) Allocator.Error!bool {
        if (try tooling_presentation.toolboxStreamedAction(alloc, arguments)) |action| {
            alloc.free(action);
            return true;
        }
        return argumentsObjectComplete(alloc, arguments);
    }

    /// True once `arguments` parses as a complete JSON object, checked only
    /// when the trimmed bytes start with `{` and end with `}`.
    fn argumentsObjectComplete(alloc: Allocator, arguments: []const u8) Allocator.Error!bool {
        const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return false;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        _ = tool_args.parseToolArgsObject(scratch.allocator(), arguments) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        return true;
    }

    fn trackedLabel(self: *const ProvisionalToolStatuses, id: []const u8) ?[]const u8 {
        const index = self.findTracked(id) orelse return null;
        return self.tracked.items[index].label_value;
    }

    fn finishMalformedToolArguments(
        self: *const ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
    ) !void {
        const call_id = self.visibleId(call) orelse return;
        const summary = try fmt_rt.allocPrint(
            arena,
            "{s} failed: {s}",
            .{ try fallbackToolDisplay(arena, hooks.tool_registry, call.name), tooling_presentation.malformed_arguments_reason },
        );
        try hooks.push_tool_lifecycle(hooks.ctx, .{
            .terminal = .{
                .id = self.lifecycleId(turn_id, call_id),
                .outcome = .{ .kind = .failed, .summary = summary },
            },
        });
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
                self.withStepId(call),
                true,
                null,
                "Failed",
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
        label: []const u8,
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
            label,
            advertised_dynamic_tool_names,
        );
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

    fn finishTerminalCall(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        call: ToolCall,
        authoritative_started: bool,
        display_target: ?[]const u8,
        payload: anytype,
        advertised_dynamic_tool_names: []const []const u8,
        comptime finishFn: anytype,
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
        try finishFn(
            hooks,
            arena,
            turn_id,
            target.call,
            true,
            display_target,
            payload,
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
        label: []const u8,
        advertised_dynamic_tool_names: []const []const u8,
    ) !bool {
        return self.finishTerminalCall(
            hooks,
            alloc,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            label,
            advertised_dynamic_tool_names,
            finishDeniedToolStatus,
        );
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
        return self.finishTerminalCall(
            hooks,
            alloc,
            arena,
            turn_id,
            call,
            authoritative_started,
            display_target,
            result,
            advertised_dynamic_tool_names,
            finishCancelledToolStatus,
        );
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
            const summary = try trackedCancelledSummary(arena, hooks.tool_registry, status.*);
            try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
                .id = self.lifecycleId(turn_id, status.id),
                .outcome = .{ .kind = .cancelled, .summary = summary },
            } });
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
        try self.finishUnmatchedStarts(hooks, alloc, arena, turn_id, recovered_calls, "Connection interrupted before {s} ran");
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
        try self.finishUnmatchedStarts(hooks, alloc, arena, turn_id, complete_calls, "Cut off at the output limit before {s} ran");
    }

    /// Settles the row of every streamed start: the reply went on past its end
    /// with a message nobody sent, so none of its calls runs.
    pub fn finishImitatedStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
    ) !void {
        try self.finishUnmatchedStarts(hooks, alloc, arena, turn_id, &.{}, "Dropped before {s} ran");
    }

    fn finishUnmatchedStarts(
        self: *ProvisionalToolStatuses,
        hooks: *const AgentRuntimeDeps,
        alloc: Allocator,
        arena: Allocator,
        turn_id: u64,
        recovered_calls: []const ToolCall,
        comptime summary_format: []const u8,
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
            const detail = status.label_value orelse
                try fallbackToolDisplay(arena, hooks.tool_registry, status.tool_name);
            const encoded = try text_utils.encodeTerminalSafe(
                arena,
                detail,
                diff.max_encoded_label_bytes,
            );
            const summary = try arena.print(summary_format, .{encoded.bytes});
            try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
                .id = self.lifecycleId(turn_id, status.id),
                .outcome = .{ .kind = .failed, .summary = summary },
            } });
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

    /// Whether any tracked call has a shown provisional row in this step.
    pub fn hasAnyShown(self: *const ProvisionalToolStatuses) bool {
        for (self.tracked.items) |status| {
            if (status.shown) return true;
        }
        return false;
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

    /// Whether the call with `id` already got its terminal row.
    pub fn hasTerminal(self: *const ProvisionalToolStatuses, id: []const u8) bool {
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
        const scoped_call = self.withStepId(call);
        const visible_id = self.visibleId(scoped_call);
        if (authoritative_started) {
            return .{ .call = scoped_call, .tracked_id = visible_id };
        }
        const provisional_id = visible_id orelse return null;
        var visible_call = scoped_call;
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
        const scoped_call = self.withStepId(call);
        if (self.terminalTarget(scoped_call, authoritative_started)) |target| return target;
        const started = try startToolVisibleLifecycle(
            hooks,
            arena,
            turn_id,
            self.presentation_group_id,
            scoped_call,
            display_target,
            advertised_dynamic_tool_names,
        );
        if (!started) return null;
        return .{ .call = scoped_call, .tracked_id = null };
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

const ToolPresentationGroupObservation = struct {
    has_visible_tool_calls: bool,
    has_visible_text: bool,
    saw_tool_start: bool,
    saw_visible_text_after_tool_start: bool,
    /// The step called `ask_user_question`. Its answered question draws
    /// below the open group, so calls after the answer start a new group.
    asked_question: bool,
};

const ToolPresentationGroupTransition = struct {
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

/// What a call does, as its rows show it. A toolbox run of a built-in tool
/// does what the call fx runs for it does (`toolbox.shownBuiltinRun`), so a
/// question asked through toolbox is a question, as a direct one is.
pub fn activityKindForCall(
    registry: tool_dispatch.Registry,
    call: ToolCall,
) types.ToolActivityKind {
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch_state.deinit();
    const shown = toolbox.shownBuiltinRun(scratch_state.allocator(), registry, call) catch |err| blk: {
        // Out of memory keeps the toolbox call's own kind, as a call whose
        // arguments don't parse keeps its tool's static kind.
        debug_trace.logf("tool", "toolbox run kind not resolved call={s} err={t}", .{ call.id, err });
        break :blk null;
    };
    return tool_dispatch.toolActivityKindForCall(registry, shown orelse call);
}

test "a call's kind is read from its arguments" {
    var arguments: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"path\":\"notes.txt\",\"note\":\"");
    for (0..32 * 1024 / "a line\\n".len) |_| try arguments.writer.writeAll("a line\\n");
    try arguments.writer.writeAll("\"}");
    const read: ToolCall = .{ .id = "r", .name = "read_file", .arguments_json = arguments.written() };
    try std.testing.expectEqual(types.ToolActivityKind.read, activityKindForCall(test_builtin_tools.advertisement_set.registry, read));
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
        try std.testing.expectEqual(case.kind, activityKindForCall(registry, call));
    }
    const carried: ToolCall = .{ .id = "t", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}", .carried_by = toolbox.tool_name };
    try std.testing.expectEqual(types.ToolActivityKind.ask, activityKindForCall(registry, carried));
}

test "a toolbox call's kind is read from its padded arguments, and the turn keeps only the row" {
    const arguments = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}}";
    const call: ToolCall = .{ .id = "t", .name = toolbox.tool_name, .arguments_json = arguments };
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        5,
        call,
        true,
        null,
        .{ .status = .success, .model_output = "{\"ok\":true}" },
        "{\"ok\":true}",
        .{ .output_bytes = 11, .stored_output_bytes = 11 },
        null,
        &.{},
    );
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, capture.events.items[0].terminal.outcome.kind);
    try std.testing.expect(turn.requested_bytes < 4096);
}

/// How a streaming toolbox call's row reads when it runs a built-in tool.
const BuiltinRunRow = struct {
    /// The tool it runs, which the row is for.
    tool_name: []const u8,
    activity_kind: types.ToolActivityKind,
    /// The row's text, or null while the row stays hidden.
    label: ?[]const u8,
    /// What the row names, so it is not named again as more arguments
    /// arrive. Null while the row waits for the tool's target.
    label_value: ?[]const u8,
    /// The tool's target whole and masked, which the transcript places the
    /// row by (`ToolLifecycleEvent.provisional.target`). Null while the row
    /// waits for it.
    target: ?[]const u8 = null,
    /// Unwrapped arguments for `tool_name` once the toolbox call is whole.
    arguments_json: ?[]const u8 = null,
};

/// The row of a streaming toolbox call whose arguments so far, whole or
/// still streaming in, run a built-in tool (`toolbox.shownBuiltinRun`). It
/// shows the built-in tool's pending header as soon as its name arrives, and
/// adds the sanitized target in place once that value arrives. Null for any
/// other toolbox call. The label is written into `buf`.
fn toolboxBuiltinRunRow(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    arguments_json: []const u8,
    pending_tool_headers: bool,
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
    const metadata = ProvisionalToolStatuses.preflight(registry, shown.name, pending_tool_headers) orelse return null;
    if (!metadata.emit_provisional) {
        return .{
            .tool_name = shown.name,
            .activity_kind = spec.activity_kind,
            .label = null,
            .label_value = shown.name,
            .arguments_json = if (whole) shown.arguments_json else null,
        };
    }
    // A toolbox run executes locally through toolbox (never at the provider),
    // so pending TUI mode always keeps a local preparing verb until execution starts.
    var activity_kind = metadata.activity_kind;
    const hides_target = spec.executor_kind == .ask_user_question or std.mem.eql(u8, spec.name, "monitor");
    const is_shell = spec.executor_kind == .terminal or spec.executor_kind == .run_command;
    const raw_target: ?[]const u8 = if (hides_target or is_shell)
        null
    else if (whole) parsed: {
        const args = tool_args.parseToolArgsObject(scratch, shown.arguments_json) catch break :parsed null;
        const presentation = tool_dispatch.presentationForArgs(spec.*, args);
        activity_kind = presentation.activity_kind;
        break :parsed try tooling_presentation.statusLabelValue(scratch, presentation, args);
    } else if (tooling_presentation.streamedRunLabelValue(spec.label_arg_kind, arguments_json)) |value|
        try tooling_presentation.shownLabelValue(scratch, spec.label_arg_kind, value)
    else
        null;
    const masked_value: ?[]const u8 = if (raw_target) |value| blk: {
        if (value.len == 0) break :blk null;
        if (spec.label_arg_kind == .url) break :blk value;
        break :blk try text_utils.maskSecrets(scratch, value);
    } else null;
    const action_label = if (pending_tool_headers)
        tooling_presentation.pendingActionLabelForTarget(
            tooling_presentation.pendingActionLabel(spec.name, activity_kind, false, spec.action_label),
            masked_value != null,
        )
    else
        metadata.action_label;
    const masked = masked_value orelse return .{
        .tool_name = shown.name,
        .activity_kind = activity_kind,
        .label = try formatProvisionalProgressLabel(buf, action_label, null),
        .label_value = null,
        .arguments_json = if (whole) shown.arguments_json else null,
    };
    const bounded = text_utils.utf8PrefixByBytes(masked, provisional_target_max_bytes);
    const encoded = try text_utils.encodeTerminalSafe(scratch, masked, provisional_target_max_bytes);
    return .{
        .tool_name = shown.name,
        .activity_kind = activity_kind,
        .label = try formatProvisionalProgressLabel(buf, action_label, encoded.bytes),
        .label_value = bounded,
        .target = masked,
        .arguments_json = if (whole) shown.arguments_json else null,
    };
}

/// The most bytes of a call's target that a provisional row's label shows, so
/// the label always fits the buffer `ProvisionalToolStatuses.publishWithOrder` prints
/// it into. A label that did not fit lost the call's arguments too.
const provisional_target_max_bytes = 240;

fn formatProvisionalProgressLabel(
    buf: []u8,
    action_label: []const u8,
    label_value: ?[]const u8,
) ![]const u8 {
    if (label_value) |value| {
        return std.mem.print(buf, "● {s}\x1b[0m {s}{s}\x1b[0m", .{ action_label, shared_theme.current().tool_stdout_style, value });
    }
    return std.mem.print(buf, "● {s}\x1b[0m", .{action_label});
}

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
    map: collections.StringArrayMap([]const u8) = .empty,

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
        .{ .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-0123\"}}", .expected = "more output from zig build test" },
        .{ .arguments_json = "{\"request\":{\"handle\":\"fx-command-replay-ffff.bin\"}}", .expected = null },
        .{ .arguments_json = "{\"request\":{\"handle\":\"T5\"}}", .expected = "earlier tool output" },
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

fn callLifecycleId(turn_id: u64, call: ToolCall) types.ToolLifecycleId {
    return .{
        .turn_id = turn_id,
        .step_id = if (call.step_order) |order| order.step_id else 0,
        .call_id = call.id,
    };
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
    const activity_kind = activityKindForCall(hooks.tool_registry, call);
    if (activity_kind == .ask) return false;
    // Masked by its JSON strings, so a host can still read it: masked as
    // text, a cut at the `\` of a `\"` closed the string early.
    const redacted_arguments = try execution_memory.redactToolArgumentsJson(arena, call.name, call.arguments_json);
    const activity_line = if (call.argument_integrity == .valid) try hooks.describe_tool_action(
        hooks.ctx,
        arena,
        call,
        display_target,
        advertised_dynamic_tool_names,
    ) else null;
    const cancelled_summary = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        display_target,
        try cancelledLabel(call),
        advertised_dynamic_tool_names,
    );
    const lifecycle_id = callLifecycleId(turn_id, call);
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .authoritative_started = .{
        .id = lifecycle_id,
        .presentation_group_id = presentation_group_id,
        .reconciles_provisional_call_id = call.provisional_id,
        .tool_name = call.name,
        .activity_kind = activity_kind,
        .arguments_json = redacted_arguments,
        .argument_integrity = call.argument_integrity,
        .own_arguments_json = if (std.mem.eql(u8, redacted_arguments, call.arguments_json)) null else call.arguments_json,
        .place_after_current_transcript = false,
        .resolved_display_target = call.resolved_display_target,
        .toolbox_entry = toolbox.entryKind(call),
        .mcp_server_hint = call.mcp_server_hint,
        .command_placement = call.command_placement,
        .step_order = call.step_order,
        .cancelled_summary = cancelled_summary,
    } });
    if (activity_line) |line| {
        try hooks.push_tool_lifecycle(hooks.ctx, .{ .progress = .{
            .id = lifecycle_id,
            .text = line,
        } });
    }
    return true;
}

fn finishDeniedToolStatus(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    label: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    return finishDeniedToolStatusInternal(
        hooks,
        arena,
        turn_id,
        call,
        status_started,
        display_target,
        label,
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
    const line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        null,
        types.context_deferred_tool_status_label,
        advertised_dynamic_tool_names,
    );
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
        .id = callLifecycleId(turn_id, call),
        .outcome = .{
            .kind = .deferred,
            .summary = line,
        },
    } });
}

fn finishDeniedToolStatusInternal(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    status_started: bool,
    display_target: ?[]const u8,
    label: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
    safe_result: ?[]const u8,
    result_memory: ?types.ToolResultMemory,
    command_result_json: ?[]const u8,
) !void {
    if (!status_started) return;
    const denied_line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        display_target,
        label,
        advertised_dynamic_tool_names,
    );
    const command_artifact_handle = if (activityKindForCall(hooks.tool_registry, call) == .command)
        try commandArtifactHandle(arena, command_result_json)
    else
        null;
    const presentation_memory: ?types.ToolResultMemory = if (result_memory != null or call.command_placement != null) blk: {
        var memory = result_memory orelse types.ToolResultMemory{};
        if (call.command_placement) |placement| memory.command_placement = placement;
        break :blk memory;
    } else null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = callLifecycleId(turn_id, call),
            .outcome = .{
                .kind = if (std.mem.eql(u8, label, "Cancelled"))
                    .cancelled
                else if (std.mem.eql(u8, label, "Failed"))
                    .failed
                else
                    .denied,
                .summary = denied_line,
            },
            .result = safe_result,
            .result_memory = presentation_memory,
            .command_artifact_handle = command_artifact_handle,
        },
    });
}

fn finishCancelledToolStatus(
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
    const line = try hooks.describe_tool_action_denied(
        hooks.ctx,
        arena,
        call,
        display_target,
        try cancelledLabel(call),
        advertised_dynamic_tool_names,
    );
    const command_activity = activityKindForCall(hooks.tool_registry, call) == .command;
    const shell_command = command_activity and std.mem.eql(u8, call.name, "shell");
    const command_artifact_handle = if (command_activity and !shell_command)
        commandArtifactHandle(arena, result.command_result_json) catch |err| blk: {
            debug_trace.logf("tool", "cancelled command artifact handle omitted err={t}", .{err});
            break :blk null;
        }
    else
        null;
    const cancelled_memory: ?types.ToolResultMemory = if (result.tool_result_memory != null or call.command_placement != null) blk: {
        var memory = result.tool_result_memory orelse types.ToolResultMemory{};
        if (call.command_placement) |placement| memory.command_placement = placement;
        break :blk memory;
    } else null;
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .terminal = .{
        .id = callLifecycleId(turn_id, call),
        .outcome = .{
            .kind = .cancelled,
            .summary = line,
        },
        .result_memory = cancelled_memory,
        .command_artifact_handle = command_artifact_handle,
    } });
}

/// What a streaming call's row reads once a cancel stops it before it
/// starts: the start sends these words and `finishTrackedCancelled` writes
/// them. Lives in `arena`.
fn trackedCancelledSummary(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    tracked: ProvisionalToolStatuses.TrackedStatus,
) Allocator.Error![]const u8 {
    const detail = tracked.label_value orelse try fallbackToolDisplay(arena, registry, tracked.tool_name);
    const encoded = try text_utils.encodeTerminalSafe(arena, detail, diff.max_encoded_label_bytes);
    if (tracked.runs_mcp) return tooling_presentation.formatMcpPlainAction(arena, .{ .ended = "Cancelled" }, encoded.bytes);
    return fmt_rt.allocPrint(arena, "Cancelled {s}", .{encoded.bytes});
}

/// The verb a cancelled call's row starts with: the start sends the words
/// and the cancelled end writes them, so both read the same.
fn cancelledLabel(call: ToolCall) Allocator.Error![]const u8 {
    return if (try isShellWaitCall(call)) "Stopped waiting for" else "Cancelled";
}

fn isShellWaitCall(call: ToolCall) Allocator.Error!bool {
    if (!std.mem.eql(u8, call.name, "shell")) return false;
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        tool_dispatch.presentation_scratch_allocator,
        call.arguments_json,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer mem_utils.deinitParsed(parsed);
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
    const base_line = if (try tooling_presentation.subagentStatusLine(
        arena,
        call,
        result.model_output,
    )) |line|
        try arena.print("● {s}", .{line})
    else switch (result.status) {
        .success => try hooks.describe_tool_action_completed(
            hooks.ctx,
            arena,
            call,
            null,
            advertised_dynamic_tool_names,
        ),
        .failure => try hooks.describe_tool_action_denied(
            hooks.ctx,
            arena,
            call,
            null,
            try tooling_presentation.subagentFailureLabel(call, result.model_output),
            advertised_dynamic_tool_names,
        ),
    };
    const line = if (result.subagent_completion) |status|
        renderedSubagentSummary(hooks, arena, base_line, status)
    else
        base_line;
    try hooks.push_tool_lifecycle(hooks.ctx, .{ .progress = .{
        .id = callLifecycleId(turn_id, call),
        .text = line,
    } });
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
    const activity_kind = activityKindForCall(hooks.tool_registry, call);
    const command_decision = if (activity_kind == .command)
        (try commandOutcomeDecision(arena, result_memory.command_process_presentation)) orelse
            try runningCommandDecision(call, result.model_output)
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
    const base_line = if (try tooling_presentation.subagentStatusLine(arena, call, result.model_output)) |line|
        line
    else if (outcome_decision) |decision| blk: {
        const base = try hooks.describe_tool_action_denied(
            hooks.ctx,
            arena,
            call,
            display_target,
            decision.label,
            advertised_dynamic_tool_names,
        );
        break :blk if (decision.detail) |detail|
            try arena.print("{s}: {s}", .{ base, detail })
        else
            base;
    } else switch (result.status) {
        .success => if (file_mutation_contract.resultIsNoop(call.name, result.model_output))
            result.model_output
        else
            try hooks.describe_tool_action_completed(
                hooks.ctx,
                arena,
                call,
                display_target,
                advertised_dynamic_tool_names,
            ),
        .failure => blk: {
            const base = try hooks.describe_tool_action_denied(
                hooks.ctx,
                arena,
                call,
                display_target,
                try tooling_presentation.subagentFailureLabel(call, display_result),
                advertised_dynamic_tool_names,
            );
            if (std.mem.eql(u8, call.name, "shell")) {
                if (try tool_result_errors.isTerminalEndedFailure(display_result)) {
                    break :blk try arena.print("{s} · ended when fx exited", .{base});
                }
                if (try tool_result_errors.inspectTerminalActionFieldCorrection(
                    display_result,
                )) |correction| {
                    break :blk try arena.print(
                        "{s} · {d} invalid field{s}",
                        .{
                            base,
                            correction.invalid_field_count,
                            if (correction.invalid_field_count == 1) "" else "s",
                        },
                    );
                }
            }
            const detail = (try failureStatusDetail(
                arena,
                call,
                result,
                display_result,
                advertised_dynamic_tool_names,
            )) orelse break :blk base;
            if (detail.len == 0) break :blk base;
            break :blk try arena.print("{s}: {s}", .{ base, detail });
        },
    };
    const summary_line = if (result.web_fetch_completion) |completion|
        try formatWebFetchCompletion(arena, base_line, completion)
    else if (result.web_search_completion) |completion|
        try formatWebSearchCompletion(arena, base_line, completion)
    else if (result.subagent_completion) |status|
        renderedSubagentSummary(hooks, arena, base_line, status)
    else
        base_line;
    const line = if (diff_entry) |payload| blk: {
        break :blk try formatToolStatusWithStats(arena, summary_line, payload.additions, payload.deletions, hooks.diff_marker_styles);
    } else summary_line;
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
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = callLifecycleId(turn_id, call),
            .outcome = .{
                .kind = if (outcome_decision) |decision|
                    decision.outcome
                else if (result.status == .success)
                    .completed
                else
                    .failed,
                .summary = line,
            },
            .result = presentation_result,
            .result_memory = presentation_memory,
            .command_artifact_handle = command_artifact_handle,
            .check_found_command_ended = shell_command and try checkFoundCommandEnded(call, result.model_output),
            .resolved_path = readFileResolvedPath(call, result.status == .success, safe_result),
        },
    });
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

test "a started call carries the words its cancelled end writes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    const calls = [_]ToolCall{
        .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"./hold.sh\"}" },
        .{ .id = "wait", .name = "shell", .arguments_json = "{\"action\":\"wait\",\"session_id\":\"shell-1\"}" },
        .{ .id = "search", .name = "grep_files", .arguments_json = "{\"pattern\":\"NEEDLE\"}" },
    };
    for (calls) |call| {
        const first = capture.events.items.len;
        try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, call, null, &.{}));
        const started = capture.events.items[first].authoritative_started;
        try finishCancelledToolStatus(&hooks, arena, 5, call, true, null, .{ .model_output = "" }, &.{});
        const ended = capture.events.items[capture.events.items.len - 1].terminal;
        try std.testing.expectEqualStrings(ended.outcome.summary, started.cancelled_summary.?);
    }
}

test "a started call's masked arguments stay JSON, and its own come along only when the mask changed them" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    // A message with escaped quotes after a key name that the mask reads as
    // a secret's. Masked as text, the arguments closed their string at the
    // escape and no longer read as JSON, so no host could name the command.
    const message =
        \\{"action":"run","command":"python3 ./rexboard/board.py send 925 \"Reviewer: fix it (for example API_KEY=\\\"...\\\") now\" | tail -1;"}
    ;
    const plain =
        \\{"action":"run","command":"python3 ./rexboard/board.py send 925 \"hi there\""}
    ;
    for ([_][]const u8{ message, plain }, [_][]const u8{ "masked", "plain" }) |arguments_json, id| {
        const call = ToolCall{ .id = id, .name = "shell", .arguments_json = arguments_json };
        try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 5, null, call, null, &.{}));
    }
    const masked = capture.events.items[0].authoritative_started;
    errdefer std.debug.print("masked arguments: {s}\n", .{masked.arguments_json.?});
    try std.testing.expect(try std.json.validate(arena, masked.arguments_json.?));
    try std.testing.expect(!std.mem.eql(u8, message, masked.arguments_json.?));
    try std.testing.expectEqualStrings(message, masked.own_arguments_json orelse return error.TestExpectedOwnArguments);
    const unmasked = capture.events.items[2].authoritative_started;
    try std.testing.expectEqualStrings(plain, unmasked.arguments_json.?);
    try std.testing.expect(unmasked.own_arguments_json == null);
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
    // The result parses in scratch, so the turn's arena, which frees nothing
    // until the turn ends, keeps only the delta.
    var scratch = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch.deinit();
    const delta = try managed_execution.modelOutputDelta(scratch.allocator(), safe_result) orelse
        return safe_result;
    return try arena.dupe(u8, delta);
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

test "a shell result's delta parses in scratch, so the turn keeps only the delta" {
    const shell_call = ToolCall{ .id = "shell-result", .name = "shell", .arguments_json = "{}" };
    // 64 KB of output in lines, each escaped in the result's JSON.
    const line = text_utils.repeat("y", 99) ++ "\\n";
    const result = "{\"state\":\"completed\",\"exit_code\":0,\"duration_ms\":6,\"output_delta\":\"" ++ text_utils.repeat(line, 640) ++ "\"}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const delta = try presentedToolResult(turn.allocator(), shell_call, .command, result);
    try std.testing.expectEqual(@as(usize, 64_000), delta.len);
    try std.testing.expectEqualStrings(text_utils.repeat("y", 99) ++ "\n", delta[0..100]);
    try std.testing.expectEqual(delta.len, turn.requested_bytes);
}

test "a shell call's finish keeps in the turn only its delta and its row" {
    const call = ToolCall{ .id = "shell-finish", .name = "shell", .arguments_json = "{\"command\":\"yes | head\"}" };
    const line = text_utils.repeat("y", 99) ++ "\\n";
    const result = "{\"state\":\"completed\",\"exit_code\":0,\"duration_ms\":6,\"output_delta\":\"" ++ text_utils.repeat(line, 640) ++ "\"}";
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        5,
        call,
        true,
        null,
        .{ .status = .success, .model_output = result },
        result,
        .{ .output_bytes = result.len, .stored_output_bytes = result.len },
        null,
        &.{},
    );
    // The 64,000-byte delta and a small row; main kept the parse tree too.
    try std.testing.expect(turn.requested_bytes < 64_000 + 4096);
}

const ToolOutcomeDecision = struct {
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
const still_running_label = "Still running";

/// The outcome of a shell `run` call whose result `output` reports
/// `"state":"running"`, or null for any other call or result.
pub fn runningCommandDecision(
    call: ToolCall,
    output: []const u8,
) !?ToolOutcomeDecision {
    return runningCommandDecisionIn(tool_dispatch.presentation_scratch_allocator, call, output);
}

/// `runningCommandDecision` with its parse in `scratch_backing`, so the
/// allocation-failure sweep can inject failures into that parse.
fn runningCommandDecisionIn(
    scratch_backing: Allocator,
    call: ToolCall,
    output: []const u8,
) !?ToolOutcomeDecision {
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    if (std.mem.find(u8, output, "\"running\"") == null) return null;
    var scratch_state = std.heap.ArenaAllocator.init(scratch_backing);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // Only text that is not JSON gives no decision; running out of memory is
    // reported, so the row does not read "Ran" for a command that still runs.
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!tool_args.shellActionIsRun(args)) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const state = parsed.object.get("state") orelse return null;
    if (state != .string or !std.mem.eql(u8, state.string, "running")) return null;
    return .{ .outcome = .completed, .label = still_running_label };
}

test "a shell run that returns its command running reads Still running" {
    const run = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}" };
    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"steering_notice\":\"New steering arrived\"}";
    const decision = (try runningCommandDecision(run, running)).?;
    try std.testing.expectEqualStrings(still_running_label, decision.label);
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, decision.outcome);

    const no_action = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"command\":\"sleep 30\"}" };
    try std.testing.expect((try runningCommandDecision(no_action, running)) != null);
    // The shell refuses an action that is not a string, so no command runs.
    const null_action = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"action\":null,\"command\":\"sleep 30\"}" };
    try std.testing.expect((try runningCommandDecision(null_action, running)) == null);

    const finished = "{\"session_id\":\"shell-1\",\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"running\"}";
    try std.testing.expect((try runningCommandDecision(run, finished)) == null);
    const interact = ToolCall{ .id = "i", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    try std.testing.expect((try runningCommandDecision(interact, running)) == null);
    const read = ToolCall{ .id = "r", .name = "read_file", .arguments_json = "{}" };
    try std.testing.expect((try runningCommandDecision(read, running)) == null);
    try std.testing.expect((try runningCommandDecision(run, "not json \"running\"")) == null);
}

/// Whether a shell check, an `interact` call that sends no input, found its
/// session's command ended, from the check's result `output`. A check that
/// found it passed reads `Observed`, as one does while the command runs on,
/// since the shell gives a check an exit status only when the command failed
/// (publishSnapshotMetadata in src/tools/shell/shell.zig).
pub fn checkFoundCommandEnded(call: ToolCall, output: []const u8) !bool {
    if (!std.mem.eql(u8, call.name, "shell")) return false;
    if (std.mem.find(u8, output, "\"completed\"") == null) return false;
    var scratch_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    if (!std.mem.eql(u8, action, "interact")) return false;
    if (tool_args.shellInteractChars(args) != null) return false;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    const state = parsed.object.get("state") orelse return false;
    return state == .string and std.mem.eql(u8, state.string, "completed");
}

test "publish parses its arguments in the scratch allocator and leaves only the row in the turn" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(turn.allocator());
    const arguments = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}}";
    try statuses.publishWithOrder(&hooks, turn.allocator(), 4, "call-1", toolbox.tool_name, .write, "Running", null, arguments, null, true);
    try std.testing.expect(capture.events.items.len > 0);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a cancelled shell wait reads Stopped waiting for, from its padded arguments in the turn" {
    const arguments = "{\"action\":\"wait\",\"session_id\":\"shell-1\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    const call: ToolCall = .{ .id = "wait", .name = "shell", .arguments_json = arguments };
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishCancelledToolStatus(&hooks, turn.allocator(), 6, call, true, null, .{ .model_output = "" }, &.{});
    try std.testing.expectEqualStrings("Stopped waiting for shell", capture.events.items[0].terminal.outcome.summary);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a shell run that returns its command running reads Still running, from its padded arguments in the turn" {
    const arguments = "{\"action\":\"run\",\"command\":\"sleep 30\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    const run: ToolCall = .{ .id = "run", .name = "shell", .arguments_json = arguments };
    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\"}";
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        7,
        run,
        true,
        null,
        .{ .status = .success, .model_output = running },
        running,
        .{ .output_bytes = running.len, .stored_output_bytes = running.len },
        null,
        &.{},
    );
    try std.testing.expectEqualStrings("Still running shell", capture.events.items[0].terminal.outcome.summary);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a shell check finds its command ended, from its padded arguments in the turn" {
    const arguments = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    const check: ToolCall = .{ .id = "check", .name = "shell", .arguments_json = arguments };
    const output = "{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"done\"}";
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        8,
        check,
        true,
        null,
        .{ .status = .success, .model_output = output },
        output,
        .{ .output_bytes = output.len, .stored_output_bytes = output.len },
        null,
        &.{},
    );
    try std.testing.expect(capture.events.items[0].terminal.check_found_command_ended);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "mcpFailureEnvelopeText parses its result in the scratch allocator and leaves only its text in the turn" {
    const envelope = "{\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"boom\"}],\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const text = (try mcpFailureEnvelopeText(turn.allocator(), envelope)).?;
    try std.testing.expectEqualStrings("boom", text);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "commandArtifactHandle parses its result in the scratch allocator and leaves only its handle in the turn" {
    const json = "{\"kind\":\"command\",\"output_file\":\"/tmp/work/fx-command-abc.log\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const handle = (try commandArtifactHandle(turn.allocator(), json)).?;
    try std.testing.expectEqualStrings("fx-command-abc.log", handle);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a shell check finds its command ended only from a completed result" {
    const check = ToolCall{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const passed = "{\"state\":\"completed\",\"exit_code\":0,\"duration_ms\":2004,\"output_delta\":\"CAPTURED_DONE\"}";
    try std.testing.expect(try checkFoundCommandEnded(check, passed));
    const empty_chars = ToolCall{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\"}" };
    try std.testing.expect(try checkFoundCommandEnded(empty_chars, passed));
    // The shell drops a null placeholder, so this check sends nothing either.
    const null_chars = ToolCall{ .id = "c", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"null\"}" };
    try std.testing.expect(try checkFoundCommandEnded(null_chars, passed));
    const failed = "{\"state\":\"completed\",\"exit_code\":1,\"output_delta\":\"\"}";
    try std.testing.expect(try checkFoundCommandEnded(check, failed));

    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"running_ms\":30008,\"output_delta\":\"completed\"}";
    try std.testing.expect(!try checkFoundCommandEnded(check, running));
    const stopped = "{\"state\":\"stopped\",\"signal\":15,\"output_delta\":\"completed\"}";
    try std.testing.expect(!try checkFoundCommandEnded(check, stopped));
    const send = ToolCall{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"y\\n\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(send, passed));
    const run = ToolCall{ .id = "r", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"true\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(run, passed));
    const read = ToolCall{ .id = "f", .name = "read_file", .arguments_json = "{\"action\":\"interact\"}" };
    try std.testing.expect(!try checkFoundCommandEnded(read, passed));
    try std.testing.expect(!try checkFoundCommandEnded(check, "not json \"completed\""));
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

test "a shell call that ended with its fx process reads ended when fx exited, from its padded output in the turn" {
    const output = "{\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0],\"error\":{\"tool\":\"shell\",\"code\":\"TerminalEnded\"}}";
    const call: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        9,
        call,
        true,
        null,
        .{ .status = .failure, .model_output = "{\"error\":{\"code\":\"TerminalEnded\"}}" },
        output,
        .{ .output_bytes = output.len, .stored_output_bytes = output.len },
        null,
        &.{},
    );
    try std.testing.expectEqualStrings("Failed shell · ended when fx exited", capture.events.items[0].terminal.outcome.summary);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "a shell call that sent invalid action fields reads how many, from its padded output in the turn" {
    const output = "{\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0],\"error\":{\"code\":\"invalid_action_fields\",\"action\":\"run\",\"invalid_fields\":[\"x\"],\"missing_fields\":[],\"allowed_fields\":[],\"conflicts\":[]}}";
    const call: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"true\"}" };
    var capture = ProvisionalStatusTestCapture{ .alloc = std.testing.allocator };
    defer capture.deinit();
    const hooks = capture.hooks();
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try finishExecutedToolStatus(
        &hooks,
        turn.allocator(),
        10,
        call,
        true,
        null,
        .{ .status = .failure, .model_output = "{\"error\":{\"code\":\"invalid_action_fields\"}}" },
        output,
        .{ .output_bytes = output.len, .stored_output_bytes = output.len },
        null,
        &.{},
    );
    try std.testing.expectEqualStrings("Failed shell · 1 invalid field", capture.events.items[0].terminal.outcome.summary);
    try std.testing.expect(turn.requested_bytes < 4096);
}

fn checkRunningCommandDecisionAllocationFailures(alloc: Allocator) !void {
    const run = ToolCall{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}" };
    const running = "{\"session_id\":\"shell-1\",\"state\":\"running\"}";
    const decision = (try runningCommandDecisionIn(alloc, run, running)).?;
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
            .exited => |code| .{
                .outcome = if (code == 0) .completed else .failed,
                .label = try arena.print("Exited {d}", .{code}),
            },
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

fn failureStatusDetail(
    arena: Allocator,
    call: ToolCall,
    result: ToolExecutionResult,
    safe_result: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
) !?[]const u8 {
    switch (call.argument_integrity) {
        .malformed_json => return tooling_presentation.malformed_arguments_reason,
        .non_object_json => return tooling_presentation.non_object_arguments_reason,
        .valid => {},
    }
    if (result.status_detail) |detail| {
        if (!std.mem.eql(u8, detail, "preflight failed")) return detail;

        if (file_mutation_contract.failureWithoutLabel(call.name, safe_result)) |reason| {
            // Lines after the first carry detail for the model, such as the
            // text a failed edit most likely meant.
            const actionable = reason[0 .. std.mem.findScalar(u8, reason, '\n') orelse reason.len];
            if (actionable.len > 0 and
                std.mem.findScalar(u8, actionable, '\r') == null)
            {
                const masked = try url_reader.maskForDisplay(arena, actionable);
                const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
                return if (encoded.bytes.len == 0) detail else encoded.bytes;
            }
        }

        if (safe_result.len == 0) return detail;
        const masked = try text_utils.maskSecretsCutShort(arena, safe_result);
        const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, 256);
        return if (encoded.bytes.len == 0) detail else encoded.bytes;
    }

    // An MCP call shows why it failed, made directly or through toolbox. The
    // carried call is only read here, so its parse stays out of the turn.
    const mcp_call = containsName(advertised_dynamic_tool_names, call.name) or carried_mcp: {
        var carried_state = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
        defer carried_state.deinit();
        const carried = (try toolbox.carriedCall(carried_state.allocator(), call.name, call.arguments_json)) orelse break :carried_mcp false;
        break :carried_mcp types.isMcpToolName(carried.name);
    };
    if (!mcp_call) return null;
    // Prefer an explicit human-facing display_output when set (such as a missing
    // toolbox target); otherwise read the cause from the full uncut server reply
    // before any model view cut it, falling back to `safe_result` only if empty.
    const cause_source = if (result.display_output != null and result_store.storedPreview(safe_result) == null)
        safe_result
    else if (result.model_output.len > 0)
        result.model_output
    else
        safe_result;
    return mcpFailureCause(arena, cause_source);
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
        try mcp_tool_result.protocolErrorWithoutData(server_text);
    const masked_detail = try url_reader.maskForDisplay(arena, detail);
    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked_detail, 256);
    return if (encoded.bytes.len == 0) null else encoded.bytes;
}

fn mcpFailureEnvelopeText(
    arena: Allocator,
    safe_result: []const u8,
) Allocator.Error!?[]const u8 {
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        tool_dispatch.presentation_scratch_allocator,
        safe_result,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer mem_utils.deinitParsed(parsed);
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
    const parsed = try std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, json, .{});
    defer mem_utils.deinitParsed(parsed);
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
    const base_line = try hooks.describe_tool_action_completed(
        hooks.ctx,
        arena,
        call,
        display_target,
        advertised_dynamic_tool_names,
    );
    const line = try formatToolStatusWithStats(
        arena,
        base_line,
        preview.additions,
        preview.deletions,
        hooks.diff_marker_styles,
    );
    try hooks.push_tool_lifecycle(hooks.ctx, .{
        .terminal = .{
            .id = callLifecycleId(turn_id, call),
            .outcome = .{
                .kind = .completed,
                .summary = line,
            },
            .resolved_path = resolved_path,
        },
    });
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
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    base: []const u8,
    status: types.SubagentStatus,
) []const u8 {
    const renderer = hooks.subagent_status_renderer orelse return base;
    var buf: [256]u8 = undefined;
    const status_line = renderer.render(&buf, status);
    if (status_line.len == 0) return base;
    return arena.print("{s}\n  {s}", .{ base, status_line }) catch base;
}

fn formatWebSearchCompletion(arena: Allocator, base: []const u8, completion: types.WebSearchCompletion) ![]const u8 {
    return arena.print(
        "{s} {s}| {d} search{s} | {d}ms\x1b[0m",
        .{ base, shared_theme.current().dim_style, completion.searches, if (completion.searches == 1) "" else "es", completion.duration_ms },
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
        "{s} {s}| {s} | {d} bytes | HTTP {d} | {d}ms | {s}{s}\x1b[0m",
        .{ base, shared_theme.current().dim_style, completion.url(), completion.bytes, completion.status, completion.duration_ms, cache, artifact },
    );
}

pub fn formatToolStatusWithStats(
    arena: Allocator,
    base: []const u8,
    additions: usize,
    deletions: usize,
    markers: runtime_deps.DiffMarkerStyles,
) ![]const u8 {
    const theme = shared_theme.current();
    const dim = theme.dim_style;
    const reset = "\x1b[0m";
    // Without a marker color the counts take the theme's diff line colors.
    const add_style = if (markers.added.len != 0) markers.added else theme.diff_added_style;
    const rem_style = if (markers.removed.len != 0) markers.removed else theme.diff_removed_style;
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
            .push_event = noopPushEvent,
            .push_text = noopPushText,
            .push_tool_lifecycle = captureToolLifecycle,
            .pending_tool_headers = true,
            .push_system_notice = noopPushSystemNotice,
            .push_command_output_complete = noopPushCommandOutputComplete,
            .push_http_error = noopPushHttpError,
            .format_tool_execution_error = noopFormatToolExecutionError,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(types.ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: types.PermissionMode, _: []const types.PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn describeToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.print("started {s}", .{call.name});
    }
    fn describeDeniedToolAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn noopExecuteToolCall(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPublishCommittedFileHandoff(_: *anyopaque, _: @import("../../tooling/file_mutation.zig").CommittedFileHandoff) runtime_tool_contracts.SecondaryPublicationReport {
        return .{ .diff = .skipped, .tracker = .skipped };
    }
    fn noopPropagateHistoryTurn(_: *anyopaque, _: types.HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
    fn noopPushEvent(_: *anyopaque, _: @import("../worker_runtime.zig").WorkerEvent) !void {}
    fn noopPushText(_: *anyopaque, _: runtime_deps.TextEmission) !void {}
    fn noopPushSystemNotice(_: *anyopaque, _: []const u8) !void {}
    fn noopPushCommandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn noopPushHttpError(_: *anyopaque, _: std.http.Status, _: []const u8, _: ?types.CredentialSource) !void {}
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
    return (ProvisionalToolStatuses.preflight(test_tool_registry, tool_name, true) orelse unreachable).action_label;
}

test "formatToolStatusWithStats accents the +/- counts and falls back to neutral" {
    const alloc = std.testing.allocator;

    const colored = try formatToolStatusWithStats(alloc, "Edited x", 3, 1, .{ .added = "[G]", .removed = "[R]" });
    defer alloc.free(colored);
    try std.testing.expect(std.mem.find(u8, colored, "[G]+3") != null);
    try std.testing.expect(std.mem.find(u8, colored, "[R]-1") != null);

    const neutral = try formatToolStatusWithStats(alloc, "Edited x", 3, 1, .{});
    defer alloc.free(neutral);
    try std.testing.expect(std.mem.find(u8, neutral, shared_theme.fx_dark.diff_added_style ++ "+3") != null);
    try std.testing.expect(std.mem.find(u8, neutral, shared_theme.fx_dark.diff_removed_style ++ "-1") != null);
}

test "tool summaries use the light theme's grays in a light terminal" {
    const alloc = std.testing.allocator;
    shared_theme.activate(shared_theme.fx_light);
    defer shared_theme.activate(shared_theme.fx_dark);

    // fx-dark's 252 and 245 used to show here, too faint on a light background.
    const neutral = try formatToolStatusWithStats(alloc, "Edited x", 3, 1, .{});
    defer alloc.free(neutral);
    try std.testing.expect(std.mem.find(u8, neutral, shared_theme.fx_light.diff_added_style ++ "+3") != null);
    try std.testing.expect(std.mem.find(u8, neutral, shared_theme.fx_light.dim_style ++ "/") != null);
    try std.testing.expect(std.mem.find(u8, neutral, "\x1b[38;5;252m") == null);
}

test "fallback tool display never exposes provider search backend names or MCP aliases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "exa_search", "perplexity_search", "parallel_search" }) |name| {
        try std.testing.expectEqualStrings("web search", try fallbackToolDisplay(arena, test_tool_registry, name));
    }
    try std.testing.expectEqualStrings("tool call", try fallbackToolDisplay(arena, test_tool_registry, "read_file"));
    try std.testing.expectEqualStrings("tool call", try fallbackToolDisplay(arena, test_tool_registry, "run_command"));
    try std.testing.expectEqualStrings("Fixture to echo", try fallbackToolDisplay(arena, test_tool_registry, "mcp_fixture_echo"));
    // A name the model sent that reads as no alias may be no tool fx has, so
    // it shows as typed.
    try std.testing.expectEqualStrings("mcp_custom", try fallbackToolDisplay(arena, test_tool_registry, "mcp_custom"));
    try std.testing.expectEqualStrings("mcp__filesystem__read_text_file", try fallbackToolDisplay(arena, test_tool_registry, "mcp__filesystem__read_text_file"));
    try std.testing.expectEqualStrings("other_tool", try fallbackToolDisplay(arena, test_tool_registry, "other_tool"));
}

test "provisional lifecycle preflight distinguishes unknown and registered tools with pending labels" {
    try std.testing.expect(ProvisionalToolStatuses.preflight(test_tool_registry, "unknown_tool", true) == null);
    try std.testing.expect(ProvisionalToolStatuses.preflight(test_tool_registry, "unknown_tool", false) == null);

    const expected = [_]struct { name: []const u8, label: []const u8, non_tui_emit: bool }{
        .{ .name = "ask_user_question", .label = "Writing a question", .non_tui_emit = false },
        .{ .name = "write_file", .label = "Writing a file", .non_tui_emit = false },
        .{ .name = "edit_file", .label = "Writing an edit", .non_tui_emit = false },
        .{ .name = "shell", .label = "Writing a command", .non_tui_emit = false },
        .{ .name = "run_command", .label = "Writing a command", .non_tui_emit = false },
        .{ .name = "read_file", .label = "Preparing to read", .non_tui_emit = true },
    };
    for (expected) |case| {
        const tui = ProvisionalToolStatuses.preflight(test_tool_registry, case.name, true) orelse return error.TestExpectedEqual;
        try std.testing.expect(tui.emit_provisional);
        try std.testing.expect(!tui.provider_executed);
        try std.testing.expectEqualStrings(case.label, tui.action_label);

        const non_tui = ProvisionalToolStatuses.preflight(test_tool_registry, case.name, false) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.non_tui_emit, non_tui.emit_provisional);
    }

    for ([_][]const u8{ "exa_search", "perplexity_search", "parallel_search" }) |name| {
        const provider_preflight = ProvisionalToolStatuses.preflight(test_tool_registry, name, true) orelse return error.TestExpectedEqual;
        try std.testing.expect(provider_preflight.emit_provisional);
        try std.testing.expect(provider_preflight.provider_executed);
        try std.testing.expectEqualStrings("Searching", provider_preflight.action_label);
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

    const preflight = ProvisionalToolStatuses.preflight(hooks.tool_registry, "custom_activity", true) orelse return error.TestExpectedEqual;
    try std.testing.expect(preflight.emit_provisional);
    try std.testing.expectEqualStrings("Preparing to open", preflight.action_label);
    try std.testing.expectEqual(types.ToolActivityKind.open, preflight.activity_kind);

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

    try statuses.publishWithOrder(&hooks, alloc, 7, "read_1", "read_file", ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind, eligibleActionLabel("read_file"), "src/main.zig", null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 7, "list_1", "glob_files", ProvisionalToolStatuses.preflight(hooks.tool_registry, "glob_files", true).?.activity_kind, eligibleActionLabel("glob_files"), null, null, null, true);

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
    switch (capture.events.items[1]) {
        .progress => |event| try std.testing.expectEqualStrings(
            "● Preparing to read\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "src/main.zig\x1b[0m",
            event.text,
        ),
        else => return error.TestExpectedEqual,
    }
    switch (capture.events.items[2]) {
        .provisional => |event| try std.testing.expectEqualStrings("list_1", event.id.call_id),
        else => return error.TestExpectedEqual,
    }
    switch (capture.events.items[3]) {
        .progress => |event| try std.testing.expectEqualStrings("● Preparing to match\x1b[0m", event.text),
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
    const kind = ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind;
    const whole = "{\"path\":\"a.md\",\"start_line\":3}";

    // While they stream in, the row has none.
    try statuses.publishWithOrder(&hooks, alloc, 7, "read_1", "read_file", kind, eligibleActionLabel("read_file"), null, "{\"path\":\"a.md\",\"start_li", null, true);
    // The provider's finished call has them all.
    try statuses.publishWithOrder(&hooks, alloc, 7, "read_1", "read_file", kind, eligibleActionLabel("read_file"), "a.md", whole, null, true);

    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expect(capture.events.items[0].provisional.arguments_json == null);
    try std.testing.expectEqualStrings(whole, capture.events.items[2].provisional.arguments_json.?);
}

test "a toolbox call's arguments that cannot be whole yet are not parsed on each chunk" {
    // An allocator that refuses every request: a parse of the arguments so
    // far would fail, so a false answer shows that none was tried.
    var refusing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    const alloc = refusing.allocator();
    for ([_][]const u8{ "{\"search\":\"rev", "{\"search\":\"review\"", "{\"server\":\"fixture\",\"search\":\"echo\"  " }) |partial| {
        try std.testing.expect(!try ProvisionalToolStatuses.toolboxArgumentsNameAction(alloc, partial));
    }
    // The whole call still names its action.
    try std.testing.expect(try ProvisionalToolStatuses.toolboxArgumentsNameAction(std.testing.allocator, "{\"search\":\"review\"}"));
}

test "provisional toolbox labels read as preparing a tool call and refine to what the call opens, runs, or searches" {
    // The stream's hint is the first string in the arguments, which may name
    // what a run runs or what a search looks for, so it never labels the row.
    // The row starts as Preparing a tool call immediately and refines in place as
    // the action and target stream in.
    const Case = struct {
        arguments_json: ?[]const u8,
        label: []const u8,
        value: ?[]const u8 = null,
        /// The tool the row is for, when it differs from toolbox.
        tool_name: []const u8 = toolbox.tool_name,
    };
    const cases = [_]Case{
        .{ .arguments_json = null, .label = "Preparing a tool call" },
        .{ .arguments_json = "{\"run\":\"glob", .label = "Preparing a tool call" },
        .{ .arguments_json = "{}", .label = "Preparing a tool call" },
        // A run of a built-in tool shows that tool's preparing header as soon as
        // its name arrives, then adds its target once that arrives.
        .{ .arguments_json = "{\"run\":\"glob_files\",\"argu", .label = "Preparing to match", .tool_name = "glob_files" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"no", .label = "Preparing to read", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"a\\\"b\"", .label = "Preparing to read", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\",\"off", .label = "Preparing to read", .value = "notes.txt", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":{}}", .label = "Preparing to read", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"te", .label = "Preparing to use", .value = "Fixture to echo" },
        // A name fx doesn't hold keeps toolbox's own row, which names it.
        .{ .arguments_json = "{\"run\":\"no_such_tool\",\"argu", .label = "Preparing to run", .value = "no_such_tool" },
        // A server may follow a search's words, so a search stays Preparing a tool call
        // until its whole call is in.
        .{ .arguments_json = "{\"search\":\"list files\"", .label = "Preparing a tool call" },
        .{ .arguments_json = "{\"server\":\"fixture\",\"search\":\"echo\"", .label = "Preparing a tool call" },
        .{ .arguments_json = "{\"search\":\"\",\"server\":\"fixture\"}", .label = "Preparing to list", .value = "Fixture tools" },
        .{ .arguments_json = "{\"open\":\"fixture\",\"res", .label = "Preparing to open", .value = "fixture" },
        // A streamed skill location reads as the skill's name, never the
        // opaque location.
        .{ .arguments_json = "{\"open\":\"skill:0123456789abcdef:6/ste-english\",\"res", .label = "Reading", .value = "skill ste-english" },
        .{ .arguments_json = "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}", .label = "Preparing to match", .value = "*.md", .tool_name = "glob_files" },
        .{ .arguments_json = "{\"run\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"notes.txt\\\"}\"}", .label = "Preparing to read", .value = "notes.txt", .tool_name = "read_file" },
        .{ .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .label = "Preparing to use", .value = "Fixture to echo" },
        .{ .arguments_json = "{\"search\":\"list files\"}", .label = "Preparing to search", .value = "skills and tools for list files" },
        .{ .arguments_json = "{\"search\":\"echo\",\"server\":\"fixture\"}", .label = "Preparing to search", .value = "fixture's tools for echo" },
        .{ .arguments_json = "{\"open\":\"fixture\"}", .label = "Preparing to open", .value = "fixture" },
        // A skill's file reads as that file.
        .{ .arguments_json = "{\"open\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .label = "Preparing to read skill resource", .value = "references/types.md" },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "glob_files", case.arguments_json, null, true);
        errdefer std.debug.print("arguments: {?s}\n", .{case.arguments_json});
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
        // A run of an MCP tool that a cancel stops says so in its words.
        if (std.mem.eql(u8, case.label, "Preparing to use")) {
            try std.testing.expectEqualStrings("Cancelled using Fixture to echo", capture.events.items[0].provisional.cancelled_summary.?);
        }
    }
}

test "a streaming toolbox run or open of a unicode server's tool never shows its alias" {
    // A toolbox run or open names a tool fx gave the model, so its row reads
    // in words even when the alias spells no server, as a unicode server's
    // "mcp___n___echo" does, and no host has named it yet.
    const alloc = std.testing.allocator;
    const cases = [_]struct { arguments_json: []const u8, label: []const u8 }{
        .{ .arguments_json = "{\"run\":\"mcp___n___echo\",\"arguments\":{\"te", .label = "Preparing to use" },
        .{ .arguments_json = "{\"run\":\"mcp___n___echo\",\"arguments\":{}}", .label = "Preparing to use" },
        .{ .arguments_json = "{\"open\":\"mcp___n___echo\"}", .label = "Preparing to open" },
    };
    for (cases) |case| {
        errdefer std.debug.print("arguments: {s}\n", .{case.arguments_json});
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), null, case.arguments_json, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        var expected_buf: [512]u8 = undefined;
        const expected = try formatProvisionalProgressLabel(&expected_buf, case.label, mcp_tool_words.unnamed);
        try std.testing.expectEqualStrings(expected, capture.events.items[1].progress.text);
        try std.testing.expect(std.mem.find(u8, capture.events.items[1].progress.text, "mcp___n___echo") == null);
    }
}

test "a streaming toolbox run of a built-in tool shows a pending row and settles on interrupt or cancel" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        arguments_json: []const u8,
        tool: []const u8,
        expected_label: []const u8,
        expected_value: ?[]const u8,
    }{
        .{ .arguments_json = "{\"run\":\"write_file\",\"argu", .tool = "write_file", .expected_label = "Writing a file", .expected_value = null },
        .{ .arguments_json = "{\"run\":\"edit_file\",\"arguments\":{\"path\":\"a.txt\"}}", .tool = "edit_file", .expected_label = "Writing an edit for", .expected_value = "a.txt" },
        .{ .arguments_json = "{\"run\":\"ask_user_question\",\"argu", .tool = "ask_user_question", .expected_label = "Writing a question", .expected_value = null },
        .{ .arguments_json = "{\"run\":\"shell\",\"arguments\":{\"action\":\"run\",\"command\":\"ls\"}}", .tool = "shell", .expected_label = "Writing a command", .expected_value = null },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const kind = ProvisionalToolStatuses.preflight(hooks.tool_registry, toolbox.tool_name, true).?.activity_kind;
        const action = eligibleActionLabel(toolbox.tool_name);
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, kind, action, null, case.arguments_json, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        try std.testing.expectEqualStrings(case.tool, capture.events.items[0].provisional.tool_name.?);
        var buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(
            try formatProvisionalProgressLabel(&buf, case.expected_label, case.expected_value),
            capture.events.items[1].progress.text,
        );
        try std.testing.expect(statuses.has("toolbox_1"));
        // A stream that ends early settles the shown pending row.
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        if (std.mem.eql(u8, case.tool, "write_file")) {
            try statuses.finishUnmatchedRecoveryStarts(&hooks, alloc, arena_state.allocator(), 7, &.{});
            try std.testing.expectEqual(types.ToolOutcomeKind.failed, capture.events.items[2].terminal.outcome.kind);
        } else {
            try statuses.finishTrackedCancelled(&hooks, alloc, arena_state.allocator(), 7);
            try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, capture.events.items[2].terminal.outcome.kind);
        }
        try std.testing.expectEqual(@as(usize, 3), capture.events.items.len);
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
        try statuses.publishWithOrder(&hooks, alloc, 7, "call_1", case.tool, ProvisionalToolStatuses.preflight(hooks.tool_registry, case.tool, true).?.activity_kind, action, null, null, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        var bare_buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&bare_buf, action, null), capture.events.items[1].progress.text);
        // Part of the value is not yet a value.
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", case.partial, 0);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        const named = case.named orelse continue;
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", named, 0);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
        try std.testing.expectEqualStrings("call_1", capture.events.items[2].provisional.id.call_id);
        var named_buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&named_buf, action, case.value), capture.events.items[3].progress.text);
        // The rest of the arguments stream in without another publication.
        const more = try std.mem.concat(alloc, u8, &.{ named, "\"" });
        defer alloc.free(more);
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", more, 0);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    }
}

test "a streaming fetch's row names its URL as url_reader.writeDisplay shows it, never a credential" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { arguments: []const u8, shown: []const u8 }{
        .{ .arguments = "{\"url\":\"https://user:tok_test_S1@example.com/p?token=tok_test_S2&q=zig\"", .shown = "https://[redacted]@example.com/p?token=[redacted]" },
        .{ .arguments = "{\"url\":\"https://user:pw@host:tok_test_S3/x\"", .shown = "[redacted URL]" },
        // The whole call, once its arguments parse.
        .{ .arguments = "{\"url\":\"https://example.com/p#access_token=tok_test_S4\"}", .shown = "https://example.com/p#access_token=[redacted]" },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        var hooks = capture.hooks();
        const fetch_tools = [_]tool_dispatch.Tool{test_builtin_tools.web_fetch};
        hooks.tool_registry = .{ .tools = fetch_tools[0..] };
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const action = (ProvisionalToolStatuses.preflight(hooks.tool_registry, "web_fetch", true) orelse return error.TestExpectedEligible).action_label;
        try statuses.publishWithOrder(&hooks, alloc, 7, "call_1", "web_fetch", ProvisionalToolStatuses.preflight(hooks.tool_registry, "web_fetch", true).?.activity_kind, action, null, null, null, true);
        try statuses.observeArguments(&hooks, alloc, 7, "call_1", case.arguments, 0);
        var named_buf: [512]u8 = undefined;
        const expected = try formatProvisionalProgressLabel(&named_buf, action, case.shown);
        var found = false;
        for (capture.events.items) |event| switch (event) {
            .progress => |progress| {
                try std.testing.expect(std.mem.find(u8, progress.text, "tok_test_") == null);
                if (std.mem.eql(u8, progress.text, expected)) found = true;
            },
            else => {},
        };
        errdefer std.debug.print("arguments: {s}\n", .{case.arguments});
        try std.testing.expect(found);
    }
}

test "a provider's search with a long query still gives its row the call's whole arguments" {
    const alloc = std.testing.allocator;
    // One long word, and words with spaces, as a model writes a query.
    for ([_][]const u8{ "x", "zig " }) |word| {
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(alloc);
        while (query.items.len < 600) try query.appendSlice(alloc, word);
        const arguments = try alloc.print("{{\"query\":\"{s}\",\"include_domains\":[\"github.com\"]}}", .{query.items});
        defer alloc.free(arguments);
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const action = eligibleActionLabel("exa_search");
        // The stream names the call when its input starts, then sends the
        // whole call, with its first string as the row's label.
        try statuses.publishWithOrder(&hooks, alloc, 7, "call_1", "exa_search", .read, action, null, null, null, true);
        try statuses.publishWithOrder(&hooks, alloc, 7, "call_1", "exa_search", .read, action, query.items, arguments, null, true);
        var last_arguments: ?[]const u8 = null;
        for (capture.events.items) |event| switch (event) {
            .provisional => |provisional| last_arguments = provisional.arguments_json,
            else => {},
        };
        errdefer std.debug.print("word: \"{s}\"\n", .{word});
        try std.testing.expectEqualStrings(arguments, last_arguments orelse "(none)");
    }
}

test "a streaming toolbox run's row shows immediately and refines to its tool and target in place" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);
    const kind = ProvisionalToolStatuses.preflight(hooks.tool_registry, toolbox.tool_name, true).?.activity_kind;
    const action = eligibleActionLabel(toolbox.tool_name);
    var pending_buf: [512]u8 = undefined;
    var tool_buf: [512]u8 = undefined;
    var named_buf: [512]u8 = undefined;
    const pending_toolbox = try formatProvisionalProgressLabel(&pending_buf, "Preparing a tool call", null);
    const pending_match = try formatProvisionalProgressLabel(&tool_buf, "Preparing to match", null);
    const named = try formatProvisionalProgressLabel(&named_buf, "Preparing to match", "*.md");

    // The call shows a pending toolbox row immediately before arguments arrive.
    try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, kind, action, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings(pending_toolbox, capture.events.items[1].progress.text);
    try std.testing.expect(statuses.has("toolbox_1"));

    // Part of the name is not yet a name, so nothing republishes.
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob", 0);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);

    // Once the inner tool name arrives, the row refines in place once.
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",", 0);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("glob_files", capture.events.items[2].provisional.tool_name.?);
    try std.testing.expectEqualStrings(pending_match, capture.events.items[3].progress.text);

    // Partial target bytes do not republish the same label.
    for ([_][]const u8{
        "{\"run\":\"glob_files\",\"arguments\":{\"pat",
        "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.m",
    }) |arguments| {
        try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", arguments, 0);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    }

    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"", 0);
    try std.testing.expectEqual(@as(usize, 6), capture.events.items.len);
    try std.testing.expectEqualStrings("toolbox_1", capture.events.items[4].provisional.id.call_id);
    try std.testing.expectEqualStrings("glob_files", capture.events.items[4].provisional.tool_name.?);
    try std.testing.expectEqual(types.ToolActivityKind.list, capture.events.items[4].provisional.activity_kind);
    try std.testing.expectEqualStrings(named, capture.events.items[5].progress.text);
    // The rest of the call streams in without another publication.
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\",\"pa", 0);
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", "{\"run\":\"glob_files\",\"arguments\":{\"pattern\":\"*.md\"}}", 0);
    try std.testing.expectEqual(@as(usize, 6), capture.events.items.len);

    // A search with no words yet keeps its initial pending row until whole.
    try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_2", toolbox.tool_name, kind, action, null, null, null, true);
    const before = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 7, "toolbox_2", "{\"search\":\"\",\"server\":\"sl", 0);
    try std.testing.expectEqual(before, capture.events.items.len);
}

test "a toolbox run streamed byte by byte transitions through pending milestones without duplicate events" {
    const alloc = std.testing.allocator;
    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.toolbox, test_builtin_tools.web_fetch, test_builtin_tools.web_search, test_builtin_tools.read_file };
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const cases = [_]struct { call: []const u8, tool: []const u8, bare_label: []const u8, target_label: []const u8, value: []const u8 }{
        .{ .call = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/page\"}}", .tool = "web_fetch", .bare_label = "Preparing to fetch", .target_label = "Preparing to fetch", .value = "http://127.0.0.1/page" },
        .{ .call = "{\"run\":\"web_search\",\"arguments\":{\"query\":\"zig release notes\"}}", .tool = "web_search", .bare_label = "Preparing a web search", .target_label = "Preparing a web search for", .value = "zig release notes" },
        .{ .call = "{\"arguments\":{\"path\":\"notes.txt\"},\"run\":\"read_file\"}", .tool = "read_file", .bare_label = "Preparing to read", .target_label = "Preparing to read", .value = "notes.txt" },
    };
    for (cases) |case| {
        errdefer std.debug.print("call: {s}\n", .{case.call});
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const metadata = ProvisionalToolStatuses.preflight(registry, toolbox.tool_name, true) orelse return error.TestExpectedEqual;
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, metadata.activity_kind, metadata.action_label, null, null, null, true);
        var pending_buf: [512]u8 = undefined;
        var tool_buf: [512]u8 = undefined;
        var named_buf: [512]u8 = undefined;
        const pending_toolbox = try formatProvisionalProgressLabel(&pending_buf, "Preparing a tool call", null);
        const pending_tool = try formatProvisionalProgressLabel(&tool_buf, case.bare_label, null);
        const named = try formatProvisionalProgressLabel(&named_buf, case.target_label, case.value);
        // Every prefix emits only valid pending milestones, never duplicates.
        for (1..case.call.len + 1) |end| {
            try statuses.observeArguments(&hooks, alloc, 7, "toolbox_1", case.call[0..end], 0);
            for (capture.events.items) |event| switch (event) {
                .progress => |progress| try std.testing.expect(
                    std.mem.eql(u8, progress.text, pending_toolbox) or
                        std.mem.eql(u8, progress.text, pending_tool) or
                        std.mem.eql(u8, progress.text, named),
                ),
                else => {},
            };
        }
        var named_count: usize = 0;
        for (capture.events.items) |event| {
            if (event == .progress and std.mem.eql(u8, event.progress.text, named)) named_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), named_count);
        const last_provisional = capture.events.items[capture.events.items.len - 2].provisional;
        const last_progress = capture.events.items[capture.events.items.len - 1].progress;
        try std.testing.expect(!last_provisional.provider_executed);
        try std.testing.expectEqualStrings(case.tool, last_provisional.tool_name.?);
        try std.testing.expectEqualStrings(named, last_progress.text);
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
    const kind = ProvisionalToolStatuses.preflight(hooks.tool_registry, "subagent", true).?.activity_kind;
    const action = eligibleActionLabel("subagent");
    var named_buf: [512]u8 = undefined;
    const named = try formatProvisionalProgressLabel(&named_buf, "Preparing a request for", "reviewer");

    try statuses.publishWithOrder(&hooks, alloc, 7, "sub_1", "subagent", kind, action, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings("● Preparing a subagent request\x1b[0m", capture.events.items[1].progress.text);
    // Part of the name is not yet a name.
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"revi", 0);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\"", 0);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("sub_1", capture.events.items[2].provisional.id.call_id);
    try std.testing.expectEqualStrings(named, capture.events.items[3].progress.text);
    // The rest of the call streams in without another publication.
    try statuses.observeArguments(&hooks, alloc, 7, "sub_1", "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Review", 0);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    // The stream's final start keeps the name.
    try statuses.publishWithOrder(&hooks, alloc, 7, "sub_1", "subagent", kind, action, null, "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Review it\"}}", null, true);
    try std.testing.expectEqualStrings(named, capture.events.items[5].progress.text);

    // A call without `request` starts with its action, which the stream's
    // hint would name; the row names its subagent instead.
    try statuses.publishWithOrder(&hooks, alloc, 7, "sub_2", "subagent", kind, action, "message", "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"Run it\"}", null, true);
    var tester_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(try formatProvisionalProgressLabel(&tester_buf, "Preparing a request for", "tester"), capture.events.items[7].progress.text);

    // Other tools and unknown calls are left alone.
    try statuses.publishWithOrder(&hooks, alloc, 7, "read_1", "read_file", ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind, eligibleActionLabel("read_file"), null, null, null, true);
    const before = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 7, "read_1", "{\"agent\":\"reviewer\"", 0);
    try statuses.observeArguments(&hooks, alloc, 7, "missing", "{\"agent\":\"reviewer\"", 0);
    try std.testing.expectEqual(before, capture.events.items.len);
}

test "a streaming call's target and toolbox entry come with the call, before the label that names it" {
    // The transcript places a call's row by these facts alone, never by the
    // label's words, so each comes in the provisional event ahead of the
    // progress event (`tests/tla/tool_rows/ToolRows.tla` design b).
    const Case = struct {
        tool_name: []const u8,
        arguments_json: []const u8,
        target: ?[]const u8,
        entry: ?types.ToolboxEntryKind = null,
        /// The tool the row is for, when it differs from `tool_name`.
        row_tool: ?[]const u8 = null,
    };
    const cases = [_]Case{
        // A skill opened by its location is named as the skill.
        .{ .tool_name = toolbox.tool_name, .arguments_json = "{\"open\":\"skill:0123456789abcdef:6/ste-english\",\"res", .target = "ste-english", .entry = .skill },
        .{ .tool_name = toolbox.tool_name, .arguments_json = "{\"open\":\"glob_files\"}", .target = "glob_files", .entry = .tool },
        // A run of an MCP tool names its alias, not the words its row shows.
        .{ .tool_name = toolbox.tool_name, .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"te", .target = "mcp_fixture_echo" },
        .{ .tool_name = toolbox.tool_name, .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\",\"off", .target = "notes.txt", .row_tool = "read_file" },
        .{ .tool_name = toolbox.tool_name, .arguments_json = "{\"search\":\"list files\"", .target = null },
        .{ .tool_name = "edit_file", .arguments_json = "{\"path\":\"src/a.zig\",\"old_str", .target = "src/a.zig" },
        .{ .tool_name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"mess", .target = "reviewer" },
        // A command is never named before it runs.
        .{ .tool_name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}", .target = null },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        errdefer std.debug.print("{s} {s}\n", .{ case.tool_name, case.arguments_json });
        try statuses.publishWithOrder(&hooks, alloc, 7, "call_1", case.tool_name, ProvisionalToolStatuses.preflight(hooks.tool_registry, case.tool_name, true).?.activity_kind, eligibleActionLabel(case.tool_name), null, case.arguments_json, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        const started = capture.events.items[0].provisional;
        try std.testing.expectEqualStrings(case.row_tool orelse case.tool_name, started.tool_name.?);
        if (case.target) |target| {
            try std.testing.expectEqualStrings(target, started.target.?);
        } else {
            try std.testing.expect(started.target == null);
        }
        try std.testing.expectEqual(case.entry, started.toolbox_entry);
        try std.testing.expect(capture.events.items[1] == .progress);
    }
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
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "skill:opaque/location", json, null, true);
    }
    try std.testing.expectEqualStrings(
        "● Preparing to read skill resource\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "r/é中\"\\x1b[31m\\x0a\\x0d\\x09\\x00\\u{0080}.md\x1b[0m",
        capture.events.items[1].progress.text,
    );
    try std.testing.expectEqualStrings("r/é中\"\x1b[31m\n\r\t\x00\u{0080}.md", statuses.tracked.items[0].label_value.?);
}

test "provisional toolbox labels bound long encoded resources without hiding the pending row" {
    const alloc = std.testing.allocator;
    for ([_]usize{ provisional_target_max_bytes, provisional_target_max_bytes + 1, 512, 4096 }) |len| {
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
        try statuses.publishWithOrder(&hooks, alloc, 7, "toolbox_1", toolbox.tool_name, .read, eligibleActionLabel(toolbox.tool_name), "skill:opaque/location", json, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        const text = capture.events.items[1].progress.text;
        try std.testing.expect(text.len <= 512);
        const expected_target = try text_utils.encodeTerminalSafe(alloc, resource, provisional_target_max_bytes);
        defer alloc.free(expected_target.bytes);
        var expected_buf: [512]u8 = undefined;
        const expected_line = try formatProvisionalProgressLabel(&expected_buf, "Preparing to read skill resource", expected_target.bytes);
        try std.testing.expectEqualStrings(expected_line, text);
        try std.testing.expect(statuses.has("toolbox_1"));
        const tracked_value = statuses.trackedLabel("toolbox_1") orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(provisional_target_max_bytes, tracked_value.len);
        try std.testing.expectEqualStrings(resource[0..provisional_target_max_bytes], tracked_value);
    }
}

test "provisional non-skill labels use hints only when arguments JSON is absent and prefer known fields from supplied JSON" {
    const alloc = std.testing.allocator;
    {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, 7, "read_1", "read_file", .read, eligibleActionLabel("read_file"), "original.txt", null, null, true);
        try std.testing.expectEqualStrings("● Preparing to read\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "original.txt\x1b[0m", capture.events.items[1].progress.text);
        try std.testing.expectEqualStrings("original.txt", statuses.tracked.items[0].label_value.?);
    }
    {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, 7, "read_2", "read_file", .read, eligibleActionLabel("read_file"), "original.txt", "not JSON", null, true);
        try std.testing.expectEqualStrings("● Preparing to read\x1b[0m", capture.events.items[1].progress.text);
        try std.testing.expect(statuses.tracked.items[0].label_value == null);
    }
    {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, 7, "read_3", "read_file", .read, eligibleActionLabel("read_file"), "original.txt", "{\"path\":\"different.txt\",\"resource\":\"references/types.md\"}", null, true);
        try std.testing.expectEqualStrings("● Preparing to read\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "different.txt\x1b[0m", capture.events.items[1].progress.text);
        try std.testing.expectEqualStrings("different.txt", statuses.tracked.items[0].label_value.?);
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

    try statuses.publishWithOrder(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "read_1", "read_file", .read, "Reading", "src/main.zig", null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "command_1", "run_command", .command, "Running", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "mcp_1", "mcp_custom", .read, "Running", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "search_1", "exa_search", .read, "Searching", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "search_2", "perplexity_search", .read, "Searching", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "search_3", "exa_search", .read, "Searching", "cmux theme docs", null, null, true);
    try statuses.finishTrackedCancelled(&hooks, alloc, arena, 9);

    var terminal_count: usize = 0;
    for (capture.events.items) |event| {
        if (event != .terminal) continue;
        terminal_count += 1;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, event.terminal.outcome.kind);
        // The last start of the call sent the words its cancelled end writes.
        var started_summary: ?[]const u8 = null;
        for (capture.events.items) |start| {
            if (start == .provisional and std.mem.eql(u8, start.provisional.id.call_id, event.terminal.id.call_id)) started_summary = start.provisional.cancelled_summary;
        }
        try std.testing.expectEqualStrings(event.terminal.outcome.summary, started_summary.?);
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

    try statuses.publishWithOrder(&hooks, alloc, 9, "command_1", "run_command", .command, "Running", null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 9, "mcp_1", "mcp_custom", .read, "Running", null, null, null, true);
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
    try statuses.publishWithOrder(&hooks, alloc, 1, call.id, call.name, ProvisionalToolStatuses.preflight(hooks.tool_registry, call.name, true).?.activity_kind, eligibleActionLabel(call.name), null, null, null, true);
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
        statuses.publishWithOrder(&hooks, alloc, 1, "read_1", "read_file", ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind, eligibleActionLabel("read_file"), null, null, null, true),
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

    const kind = ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind;
    const label = eligibleActionLabel("read_file");
    try statuses.publishWithOrder(&hooks, alloc, 1, "read_1", "read_file", kind, label, null, null, null, true);
    try std.testing.expect(statuses.has("read_1"));
    try std.testing.expectEqual(@as(usize, 1), capture.events.items.len);
    try std.testing.expect(capture.events.items[0] == .provisional);

    // Once progress publication recovers, resubmitting the identical update emits
    // progress instead of being suppressed by a failed cached label.
    capture.fail_progress = false;
    try statuses.publishWithOrder(&hooks, alloc, 1, "read_1", "read_file", kind, label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 3), capture.events.items.len);
    try std.testing.expect(capture.events.items[1] == .provisional);
    try std.testing.expectEqualStrings("● Preparing to read\x1b[0m", capture.events.items[2].progress.text);

    // A subsequent identical update after success is deduplicated.
    try statuses.publishWithOrder(&hooks, alloc, 1, "read_1", "read_file", kind, label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 3), capture.events.items.len);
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

    _ = try statuses.recordTracked(alloc, "provisional_read", "", null);
    const calls = [_]ToolCall{.{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    }};
    try statuses.finishRejectedCompletions(&hooks, arena, 1, &calls, &.{});

    try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);

    _ = try statuses.recordTracked(alloc, "final_read", "", null);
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

    _ = try statuses.recordTracked(alloc, "provisional_read", "", null);
    const fallback_call = ToolCall{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expectEqualStrings("provisional_read", statuses.visibleId(fallback_call).?);
    try statuses.finishMalformedToolArguments(&hooks, arena, 1, fallback_call);

    _ = try statuses.recordTracked(alloc, "final_read", "", null);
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

    _ = try statuses.recordTracked(alloc, "mcp_invalid", "", null);
    try statuses.finishMalformedToolArguments(&hooks, arena, 1, .{
        .id = "mcp_invalid",
        .name = "mcp_lookup",
        .arguments_json = "{",
    });

    _ = try statuses.recordTracked(alloc, "provider_search_invalid", "", null);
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

    _ = try statuses.recordTracked(alloc, "provisional_read", "", null);
    const call = ToolCall{
        .id = "final_read",
        .provisional_id = "provisional_read",
        .name = "read_file",
        .arguments_json = "{}",
    };
    try std.testing.expect(try statuses.settleAdmittedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        "Not executed",
        &.{},
    ));
    try std.testing.expect(!try statuses.settleAdmittedCall(
        &hooks,
        alloc,
        arena,
        7,
        call,
        "Not executed",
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
        if (streamed) _ = try statuses.recordTracked(alloc, "streamed_id", "", null);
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

test "ProvisionalToolStatuses scopes repeated call lifecycle ids by step_id" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    var step1 = ProvisionalToolStatuses{ .step_id = 11 };
    defer step1.deinit(alloc);
    try step1.publishWithOrder(&hooks, alloc, 1, "same", "read_file", .read, "Reading", "p0", null, null, true);
    const call1 = ToolCall{
        .id = "same",
        .name = "read_file",
        .arguments_json = "{\"path\":\"p0\"}",
        .step_order = .{ .step_id = 11, .ordinal = 0 },
    };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 1, null, call1, null, &.{}));
    try std.testing.expect(try step1.finishExecutedCall(&hooks, alloc, arena, 1, call1, true, null, .{ .status = .success, .model_output = "ok" }, "ok", .{}, null, &.{}));

    var step2 = ProvisionalToolStatuses{ .step_id = 12 };
    defer step2.deinit(alloc);
    try step2.publishWithOrder(&hooks, alloc, 1, "fx_stream_1", "read_file", .read, "Reading", "p0", null, null, true);
    const call2 = ToolCall{
        .id = "same",
        .provisional_id = "fx_stream_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"p0\"}",
        .step_order = .{ .step_id = 12, .ordinal = 0 },
    };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 1, null, call2, null, &.{}));
    try std.testing.expect(try step2.finishExecutedCall(&hooks, alloc, arena, 1, call2, true, null, .{ .status = .success, .model_output = "ok" }, "ok", .{}, null, &.{}));

    var saw_step1_auth = false;
    var saw_step2_prov = false;
    var saw_step2_auth = false;
    var saw_step2_term = false;
    for (capture.events.items) |event| switch (event) {
        .provisional => |started| if (started.id.step_id == 12 and std.mem.eql(u8, started.id.call_id, "fx_stream_1")) {
            saw_step2_prov = true;
        },
        .authoritative_started => |started| {
            if (started.id.step_id == 11 and std.mem.eql(u8, started.id.call_id, "same")) saw_step1_auth = true;
            if (started.id.step_id == 12 and std.mem.eql(u8, started.id.call_id, "same") and
                started.reconciles_provisional_call_id != null and
                std.mem.eql(u8, started.reconciles_provisional_call_id.?, "fx_stream_1")) saw_step2_auth = true;
        },
        .terminal => |terminal| if (terminal.id.step_id == 12 and std.mem.eql(u8, terminal.id.call_id, "same")) {
            saw_step2_term = true;
        },
        else => {},
    };
    try std.testing.expect(saw_step1_auth);
    try std.testing.expect(saw_step2_prov);
    try std.testing.expect(saw_step2_auth);
    try std.testing.expect(saw_step2_term);
}

test "finishCommittedFileStatus scopes lifecycle ids by step_order across repeated steps" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();

    const step1_call = ToolCall{
        .id = "same",
        .name = "write_file",
        .arguments_json = "{\"path\":\"hello.txt\",\"content\":\"v1\\n\"}",
        .step_order = .{ .step_id = 21, .ordinal = 0 },
    };
    const step2_call = ToolCall{
        .id = "same",
        .provisional_id = "fx_stream_1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"hello.txt\",\"content\":\"v2\\n\"}",
        .step_order = .{ .step_id = 22, .ordinal = 0 },
    };
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 1, null, step1_call, null, &.{}));
    try finishCommittedFileStatus(&hooks, arena, 1, step1_call, true, null, .{
        .path = "hello.txt",
        .lines = &.{},
        .additions = 1,
        .deletions = 0,
        .truncated = false,
    }, "/Users/example/hello.txt", &.{});
    try std.testing.expect(try startToolVisibleLifecycle(&hooks, arena, 1, null, step2_call, null, &.{}));
    try finishCommittedFileStatus(&hooks, arena, 1, step2_call, true, null, .{
        .path = "hello.txt",
        .lines = &.{},
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    }, "/Users/example/hello.txt", &.{});

    var step1_auth = false;
    var step1_term = false;
    var step2_auth = false;
    var step2_term = false;
    for (capture.events.items) |event| switch (event) {
        .authoritative_started => |started| {
            if (started.id.step_id == 21 and std.mem.eql(u8, started.id.call_id, "same")) step1_auth = true;
            if (started.id.step_id == 22 and std.mem.eql(u8, started.id.call_id, "same") and
                started.reconciles_provisional_call_id != null and
                std.mem.eql(u8, started.reconciles_provisional_call_id.?, "fx_stream_1")) step2_auth = true;
        },
        .terminal => |terminal| {
            if (terminal.id.step_id == 21 and std.mem.eql(u8, terminal.id.call_id, "same")) step1_term = true;
            if (terminal.id.step_id == 22 and std.mem.eql(u8, terminal.id.call_id, "same")) step2_term = true;
        },
        else => {},
    };
    try std.testing.expect(step1_auth);
    try std.testing.expect(step1_term);
    try std.testing.expect(step2_auth);
    try std.testing.expect(step2_term);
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

    _ = try statuses.recordTracked(alloc, "read_1", "", null);
    const call = testToolCall("read_1", "read_file");
    try std.testing.expectError(
        error.TestTerminalPublicationFailure,
        statuses.settleAdmittedCall(&hooks, alloc, arena, 1, call, "Failed", &.{}),
    );
    try std.testing.expect(statuses.has("read_1"));
}

fn checkProvisionalLifecycleAllocationFailures(alloc: Allocator) !void {
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .retain_events = false };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    try statuses.publishWithOrder(&hooks, alloc, 1, "read_1", "read_file", ProvisionalToolStatuses.preflight(hooks.tool_registry, "read_file", true).?.activity_kind, eligibleActionLabel("read_file"), null, null, null, true);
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

test "MCP failure text with an escaped tab before a password shows the cause masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_login","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"bad config:\\n\\tpassword: hunter2"}]}}
    ;
    const cause = (try mcpFailureCause(arena_state.allocator(), failure)) orelse return error.TestExpectedCause;
    try std.testing.expect(std.mem.find(u8, cause, "hunter2") == null);
}

test "MCP failure text masks a key the server cut short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_login","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"Key ghp_SplitSecret123456... was rejected."}]}}
    ;
    const cause = (try mcpFailureCause(arena_state.allocator(), failure)) orelse return error.TestExpectedCause;
    try std.testing.expect(std.mem.find(u8, cause, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, cause, "[redacted]") != null);
}

test "MCP failure text shows a URL whose host holds a key as a redacted URL" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_login","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"upstream refused https://api.sk-proj-abc.../v1 and https://ya29.a0AfBfakeAccessToken0123456789.example.com/v1 here"}]}}
    ;
    const cause = (try mcpFailureCause(arena_state.allocator(), failure)) orelse return error.TestExpectedCause;
    try std.testing.expectEqualStrings("upstream refused [redacted] and [redacted] here", cause);
}

test "MCP failure text masks a JSON password whole when a key-host URL comes before an escaped quote in it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const failure =
        \\{"server":"plain","tool":"mcp_plain_login","result":{"resultType":"complete","isError":true,"content":[{"type":"text","text":"bad config: {\"password\":\"https://AKIAIOSFODNN7EXAMPLE.example.com/x\\\"opaqueSuffix9876\"}"}]}}
    ;
    const cause = (try mcpFailureCause(arena_state.allocator(), failure)) orelse return error.TestExpectedCause;
    try std.testing.expect(std.mem.find(u8, cause, "opaqueSuffix") == null);
    try std.testing.expect(std.mem.find(u8, cause, "IOSFODNN7") == null);
    try std.testing.expect(std.mem.startsWith(u8, cause, "bad config: "));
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
            _: []const []const u8,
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
    const cases = [_]struct { arguments_json: []const u8, wait: bool }{
        .{ .arguments_json = "{\"action\":\"wait\",\"session_id\":\"shell-1\"}", .wait = true },
        .{ .arguments_json = "{\"request\":{\"action\":\"wait\",\"session_id\":\"shell-1\"}}", .wait = true },
        .{ .arguments_json = "{\"request\":\"{\\\"action\\\":\\\"wait\\\",\\\"session_id\\\":\\\"shell-1\\\"}\"}", .wait = true },
        .{ .arguments_json = "{\"request\":\"{\\\"action\\\":\\\"run\\\"}\"}", .wait = false },
        .{ .arguments_json = "{\"request\":\"[\\\"wait\\\"]\"}", .wait = false },
        .{ .arguments_json = "not json", .wait = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.wait, try isShellWaitCall(.{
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

/// The text a refused MCP call gives the model when only a legacy 4 KiB head
/// preview is available (for example, an old session with no full copy).
fn storedFailureText(arena: Allocator, text: []const u8) ![]const u8 {
    const head = try result_store.previewText(arena, text, result_store.summary_preview_bytes);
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
    try std.testing.expect(text.len > 2000 and text.len < result_store.summary_preview_bytes);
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
    try std.testing.expect(cut.len > result_store.summary_preview_bytes);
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

test "a 20 KiB zod invalid-params reply gives exact cause when model view is cut to 16 KiB (saved and --no-save)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build a valid >20 KiB zod invalid-params JSON-RPC error (> 16 KiB MCP view).
    const filler = try arena.alloc(u8, 20 * 1024);
    @memset(filler, 'y');
    const zod_message = try arena.print(
        "Invalid arguments: [{{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"message\":\"{s}\"}}]",
        .{filler},
    );
    const full_reply = try arena.print("MCP protocol error -32602: {s}", .{zod_message});
    const call: ToolCall = .{ .id = "call_mcp_20k", .name = "mcp__fixture__echo", .arguments_json = "{}" };

    // Saved path: result_store cuts the model view to 16 KiB head+tail while
    // `result.model_output` still holds the full uncut server reply.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, ".");
    const prepared = try result_store.prepare(arena, dir, call.id, call.name, full_reply.len, full_reply, 16 * 1024);
    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(prepared.model_output.len <= 16 * 1024);
    const saved_exec: ToolExecutionResult = .{ .model_output = full_reply, .status = .failure };
    const saved_detail = (try failureStatusDetail(
        arena,
        call,
        saved_exec,
        prepared.model_output,
        &.{"mcp__fixture__echo"},
    )).?;
    try std.testing.expectEqualStrings(limit_cause, saved_detail);

    // --no-save path: `mcp_tool_result.extract` cuts `model_output` at 16 KiB
    // while computing `status_detail` from the full uncut reply first.
    var rpc: std.Io.Writer.Allocating = .init(arena);
    try rpc.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":");
    try text_utils.writeJsonCompact(zod_message, &rpc.writer);
    try rpc.writer.writeAll("}}");
    const extracted = try mcp_tool_result.extract(arena, .{
        .server_name = "fixture",
        .tool_name = "echo",
        .response = rpc.writer.buffered(),
        .max_tool_result_bytes = 16 * 1024,
    });
    try std.testing.expect(extracted.model_output.len <= 16 * 1024);
    const nosave_exec: ToolExecutionResult = .{
        .model_output = extracted.model_output,
        .status = .failure,
        .status_detail = extracted.status_detail,
    };
    const nosave_detail = (try failureStatusDetail(
        arena,
        call,
        nosave_exec,
        extracted.model_output,
        &.{"mcp__fixture__echo"},
    )).?;
    try std.testing.expectEqualStrings(limit_cause, nosave_detail);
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
test "a failed toolbox run of an MCP tool reads its carried call outside the turn" {
    const arguments = "{\"run\":\"mcp__fixture__echo\",\"arguments\":{\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}}";
    const call: ToolCall = .{ .id = "call_fail", .name = toolbox.tool_name, .arguments_json = arguments };
    const result: ToolExecutionResult = .{ .model_output = "", .status = .failure };
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const detail = (try failureStatusDetail(turn.allocator(), call, result, "fixture refused the call", &.{})).?;
    try std.testing.expect(std.mem.find(u8, detail, "fixture refused the call") != null);
    try std.testing.expect(turn.requested_bytes < 4096);
}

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

test "failure status detail names a fetch's URL as url_reader.writeDisplay shows it, tail included, and masks the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "call_fetch", .name = "web_fetch", .arguments_json = "{}" };
    const result: ToolExecutionResult = .{ .model_output = "", .status = .failure, .status_detail = "preflight failed" };
    for ([_][]const u8{
        "https://example.com/p?a&token=tok_test_123&b=1#x&y",
        "https://user:tok_test_123@example.com/p?q=zig",
    }) |url| {
        const shown = try url_reader.displayAlloc(arena, url);
        const failure_output = try arena.print("{{\"url\":\"{s}\",\"note\":\"MY_NOTE_" ++ "TOKEN=abcdefgh\"}}", .{shown});
        const detail = (try failureStatusDetail(arena, call, result, failure_output, &.{})).?;
        errdefer std.debug.print("detail: {s}\n", .{detail});
        try std.testing.expect(std.mem.find(u8, detail, shown) != null);
        try std.testing.expect(std.mem.find(u8, detail, "tok_test_") == null);
        try std.testing.expect(std.mem.find(u8, detail, "abcdefgh") == null);
    }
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

test "failure status detail masks a key the tool output cut short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const call: ToolCall = .{ .id = "call_edit_fail", .name = "edit_file", .arguments_json = "{}" };
    const result: ToolExecutionResult = .{ .model_output = "", .status = .failure, .status_detail = "preflight failed" };
    const failure_output = "edit_file failed: key ghp_SplitSecret123456... was rejected";
    const detail = (try failureStatusDetail(arena_state.allocator(), call, result, failure_output, &.{})).?;
    try std.testing.expect(std.mem.find(u8, detail, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, detail, "[redacted]") != null);
}

test "failure status detail masks a key a non-edit tool's output cut short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const call: ToolCall = .{ .id = "call_fetch_fail", .name = "web_fetch", .arguments_json = "{}" };
    const result: ToolExecutionResult = .{ .model_output = "", .status = .failure, .status_detail = "preflight failed" };
    const failure_output = "web_fetch failed: key ghp_SplitSecret123456... was rejected";
    const detail = (try failureStatusDetail(arena_state.allocator(), call, result, failure_output, &.{})).?;
    try std.testing.expect(std.mem.find(u8, detail, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, detail, "[redacted]") != null);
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

test "provisional publish extracts safe query for provider search and ignores content before path" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{
        .alloc = alloc,
        .tool_registry = test_builtin_tools.advertisement_set.registry,
    };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);

    try statuses.publishWithOrder(&hooks, alloc, 1, "ws_1", "exa_search", .read, "Searching", null, "{\"query\":\"zig 0.17\"}", null, true);
    try statuses.publishWithOrder(&hooks, alloc, 1, "r_1", "read_file", .read, "Reading", null, "{\"content\":\"SECRET_FILE_BODY\",\"path\":\"safe.txt\"}", null, true);

    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expect(std.mem.find(u8, capture.events.items[1].progress.text, "zig 0.17") != null);
    try std.testing.expect(std.mem.find(u8, capture.events.items[3].progress.text, "safe.txt") != null);
    try std.testing.expect(std.mem.find(u8, capture.events.items[3].progress.text, "SECRET_FILE_BODY") == null);
}

test "provisional preflight and publish emit pending headers for writes, edits, commands, questions, reads, and toolbox before arguments arrive" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        tool: []const u8,
        expected_label: []const u8,
        expected_kind: types.ToolActivityKind,
    }{
        .{ .tool = "read_file", .expected_label = "Preparing to read", .expected_kind = .read },
        .{ .tool = "write_file", .expected_label = "Writing a file", .expected_kind = .write },
        .{ .tool = "edit_file", .expected_label = "Writing an edit", .expected_kind = .edit },
        .{ .tool = "shell", .expected_label = "Writing a command", .expected_kind = .command },
        .{ .tool = "run_command", .expected_label = "Writing a command", .expected_kind = .command },
        .{ .tool = "ask_user_question", .expected_label = "Writing a question", .expected_kind = .ask },
        .{ .tool = toolbox.tool_name, .expected_label = "Preparing a tool call", .expected_kind = .read },
    };

    for (cases) |case| {
        errdefer std.debug.print("tool: {s}\n", .{case.tool});
        const metadata = ProvisionalToolStatuses.preflight(test_tool_registry, case.tool, true) orelse return error.TestExpectedEqual;
        try std.testing.expect(metadata.emit_provisional);
        try std.testing.expectEqualStrings(case.expected_label, metadata.action_label);
        try std.testing.expectEqual(case.expected_kind, metadata.activity_kind);

        var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);

        try statuses.publishWithOrder(&hooks, alloc, 11, "call_pending", case.tool, metadata.activity_kind, metadata.action_label, null, null, null, true);
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
        try std.testing.expectEqualStrings("call_pending", capture.events.items[0].provisional.id.call_id);
        try std.testing.expectEqual(case.expected_kind, capture.events.items[0].provisional.activity_kind);
        try std.testing.expect(!capture.events.items[0].provisional.provider_executed);
        var buf: [512]u8 = undefined;
        try std.testing.expectEqualStrings(
            try formatProvisionalProgressLabel(&buf, case.expected_label, null),
            capture.events.items[1].progress.text,
        );
    }
}

test "provisional publish updates write, edit, command, and toolbox rows in place with sanitized targets and keeps distinct ids separate" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    const write_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "write_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 12, "w1", "write_file", write_meta.activity_kind, write_meta.action_label, null, null, null, true);
    try statuses.publishWithOrder(&hooks, alloc, 12, "w2", "write_file", write_meta.activity_kind, write_meta.action_label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("w1", capture.events.items[0].provisional.id.call_id);
    try std.testing.expectEqualStrings("w2", capture.events.items[2].provisional.id.call_id);

    // Duplicate update with no new label or complete arguments does not add another row.
    try statuses.publishWithOrder(&hooks, alloc, 12, "w1", "write_file", write_meta.activity_kind, write_meta.action_label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);

    // Streamed target with terminal controls is sanitized in place.
    try statuses.observeArguments(&hooks, alloc, 12, "w1", "{\"path\":\"out\\x1b[31m.txt\"", 0);
    // Escaped strings wait for complete arguments; plain target updates immediately.
    try statuses.observeArguments(&hooks, alloc, 12, "w1", "{\"path\":\"notes/safe\x1b[31m.txt\"", 0);
    try std.testing.expectEqual(@as(usize, 6), capture.events.items.len);
    try std.testing.expectEqualStrings("w1", capture.events.items[4].provisional.id.call_id);
    try std.testing.expect(std.mem.find(u8, capture.events.items[5].progress.text, "● Writing\x1b[0m ") != null);
    try std.testing.expect(std.mem.find(u8, capture.events.items[5].progress.text, "notes/safe\\x1b[31m.txt") != null);
    try std.testing.expect(std.mem.find(u8, capture.events.items[5].progress.text, "\x1b[31m") == null);

    // Shell pending progress stays bare `Writing a command` without exposing raw arguments or secrets.
    const shell_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "shell", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 12, "s1", "shell", shell_meta.activity_kind, shell_meta.action_label, null, null, null, true);
    try statuses.observeArguments(&hooks, alloc, 12, "s1", "{\"action\":\"run\",\"command\":\"API_KEY=sk-test-1234567890abcdef123456 echo ok\"", 0);
    try statuses.observeArguments(&hooks, alloc, 12, "s1", "{\"action\":\"run\",\"command\":\"API_KEY=sk-test-1234567890abcdef123456 echo ok\"}", 0);
    const last_prov = capture.events.items[capture.events.items.len - 2].provisional;
    const last_progress = capture.events.items[capture.events.items.len - 1].progress;
    try std.testing.expectEqualStrings("s1", last_progress.id.call_id);
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", last_progress.text);
    try std.testing.expect(std.mem.find(u8, last_progress.text, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, last_progress.text, "echo ok") == null);
    try std.testing.expect(last_prov.arguments_json != null);
    try std.testing.expect(std.mem.find(u8, last_prov.arguments_json.?, "sk-test-1234567890abcdef123456") == null);
}

test "provisional publish ignores arbitrary first-string hints when arguments JSON is supplied and resolves reordered or escaped targets safely" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    // 1. Shell final call with action before command and escaped quotes: bare pending label, redacted whole args for UI summary, never "run" or raw arguments.
    const shell_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "shell", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        21,
        "cmd_escaped",
        "shell",
        shell_meta.activity_kind,
        shell_meta.action_label,
        "run",
        "{\"action\":\"run\",\"command\":\"echo \\\"hello world\\\"\"}",
        null,
        true,
    );
    const cmd_prov = capture.events.items[0].provisional;
    const cmd_progress = capture.events.items[1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", cmd_progress);
    try std.testing.expect(cmd_prov.arguments_json != null);
    try std.testing.expect(std.mem.find(u8, cmd_progress, "hello world") == null);
    try std.testing.expect(std.mem.find(u8, cmd_progress, "Writing a command\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "run") == null);

    // 2. Shell complete command with secret: secret and raw arguments absent from progress, tracked label, and cancelled summary; masked in provisional arguments (RULES S3).
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        21,
        "cmd_secret",
        "shell",
        shell_meta.activity_kind,
        shell_meta.action_label,
        "run",
        "{\"action\":\"run\",\"command\":\"TOKEN=sk-test-1234567890abcdef123456 echo \\\"ok\\\"\"}",
        null,
        true,
    );
    const secret_prov = capture.events.items[2].provisional;
    const secret_prog = capture.events.items[3].progress.text;
    try std.testing.expect(std.mem.find(u8, secret_prog, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, secret_prov.arguments_json.?, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, secret_prov.cancelled_summary.?, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(statuses.trackedLabel("cmd_secret") == null);
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", secret_prog);

    // 3. write_file with content first: must show path, never content.
    const write_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "write_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        21,
        "write_reordered",
        "write_file",
        write_meta.activity_kind,
        write_meta.action_label,
        "PLACEHOLDER_WRITE_BODY",
        "{\"content\":\"PLACEHOLDER_WRITE_BODY\",\"path\":\"notes/out.txt\"}",
        null,
        true,
    );
    const write_prov = capture.events.items[4].provisional;
    const write_prog = capture.events.items[5].progress.text;
    try std.testing.expectEqualStrings("● Writing\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "notes/out.txt\x1b[0m", write_prog);
    try std.testing.expect(std.mem.find(u8, write_prog, "PLACEHOLDER_WRITE_BODY") == null);
    try std.testing.expect(std.mem.find(u8, write_prov.cancelled_summary.?, "PLACEHOLDER_WRITE_BODY") == null);
    try std.testing.expectEqualStrings("notes/out.txt", statuses.trackedLabel("write_reordered").?);

    // 4. write_file with content only (no path): must stay bare "Writing a file", never leak content.
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        21,
        "write_content_only",
        "write_file",
        write_meta.activity_kind,
        write_meta.action_label,
        "PLACEHOLDER_ONLY_CONTENT",
        "{\"content\":\"PLACEHOLDER_ONLY_CONTENT\"}",
        null,
        true,
    );
    const write_bare_prog = capture.events.items[7].progress.text;
    try std.testing.expectEqualStrings("● Writing a file\x1b[0m", write_bare_prog);
    try std.testing.expect(std.mem.find(u8, write_bare_prog, "PLACEHOLDER_ONLY_CONTENT") == null);
    try std.testing.expect(statuses.trackedLabel("write_content_only") == null);

    // 5. edit_file with old_string/new_string before path: must show path, never edit text.
    const edit_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "edit_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        21,
        "edit_reordered",
        "edit_file",
        edit_meta.activity_kind,
        edit_meta.action_label,
        "PLACEHOLDER_OLD_TEXT",
        "{\"old_string\":\"PLACEHOLDER_OLD_TEXT\",\"new_string\":\"PLACEHOLDER_NEW_TEXT\",\"path\":\"src/a.zig\"}",
        null,
        true,
    );
    const edit_prog = capture.events.items[9].progress.text;
    try std.testing.expectEqualStrings("● Writing an edit for\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "src/a.zig\x1b[0m", edit_prog);
    try std.testing.expect(std.mem.find(u8, edit_prog, "PLACEHOLDER_OLD_TEXT") == null);
    try std.testing.expect(std.mem.find(u8, edit_prog, "PLACEHOLDER_NEW_TEXT") == null);
    try std.testing.expectEqualStrings("src/a.zig", statuses.trackedLabel("edit_reordered").?);

    // 6. web_fetch (direct and unwrapped toolbox run) with raw credentialed URL:
    //    must redact progress, tracked label, and provisional arguments_json (RULES S3).
    var fetch_capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer fetch_capture.deinit();
    var fetch_hooks = fetch_capture.hooks();
    const fetch_tools = [_]tool_dispatch.Tool{ test_builtin_tools.toolbox, test_builtin_tools.web_fetch };
    fetch_hooks.tool_registry = .{ .tools = &fetch_tools };
    const fetch_meta = ProvisionalToolStatuses.preflight(fetch_hooks.tool_registry, "web_fetch", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(
        &fetch_hooks,
        alloc,
        21,
        "fetch_creds",
        "web_fetch",
        fetch_meta.activity_kind,
        fetch_meta.action_label,
        "https://user:tok_test_RAW@example.com/p?token=tok_test_Q",
        "{\"url\":\"https://user:tok_test_RAW@example.com/p?token=tok_test_Q\"}",
        null,
        true,
    );
    const fetch_prov = fetch_capture.events.items[0].provisional;
    const fetch_prog = fetch_capture.events.items[1].progress.text;
    try std.testing.expect(std.mem.find(u8, fetch_prog, "tok_test_") == null);
    try std.testing.expect(std.mem.find(u8, fetch_prov.arguments_json.?, "tok_test_") == null);
    try std.testing.expect(std.mem.find(u8, statuses.trackedLabel("fetch_creds").?, "tok_test_") == null);

    const tb_meta = ProvisionalToolStatuses.preflight(fetch_hooks.tool_registry, toolbox.tool_name, true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(
        &fetch_hooks,
        alloc,
        21,
        "tb_fetch_creds",
        toolbox.tool_name,
        tb_meta.activity_kind,
        tb_meta.action_label,
        null,
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://user:tok_test_TB@example.com/p?token=tok_test_TBQ\"}}",
        null,
        true,
    );
    const tb_fetch_prov = fetch_capture.events.items[2].provisional;
    const tb_fetch_prog = fetch_capture.events.items[3].progress.text;
    try std.testing.expectEqualStrings("web_fetch", tb_fetch_prov.tool_name.?);
    try std.testing.expect(std.mem.find(u8, tb_fetch_prog, "tok_test_") == null);
    try std.testing.expect(std.mem.find(u8, tb_fetch_prov.arguments_json.?, "tok_test_") == null);

    // 7. Non-TUI host (pending_tool_headers = false, e.g. fx ask / ACP) keeps existing contracts:
    //    bare toolbox stays suppressed, write/edit/shell/ask do not emit provisional headers.
    var non_tui_capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer non_tui_capture.deinit();
    var non_tui_hooks = non_tui_capture.hooks();
    non_tui_hooks.pending_tool_headers = false;
    var non_tui_statuses = ProvisionalToolStatuses{};
    defer non_tui_statuses.deinit(alloc);
    const non_tui_toolbox = ProvisionalToolStatuses.preflight(non_tui_hooks.tool_registry, toolbox.tool_name, false) orelse return error.TestExpectedEqual;
    try non_tui_statuses.publishWithOrder(&non_tui_hooks, alloc, 21, "tb_ask", toolbox.tool_name, non_tui_toolbox.activity_kind, non_tui_toolbox.action_label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 0), non_tui_capture.events.items.len);
    const non_tui_read = ProvisionalToolStatuses.preflight(non_tui_hooks.tool_registry, "read_file", false) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("Reading", non_tui_read.action_label);
}

test "pending command labels never leak raw arguments or secrets across shell, run_command, toolbox, partial JSON, and hints" {
    const alloc = std.testing.allocator;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses = ProvisionalToolStatuses{};
    defer statuses.deinit(alloc);

    const shell_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "shell", true) orelse return error.TestExpectedEqual;
    const run_cmd_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, "run_command", true) orelse return error.TestExpectedEqual;
    const tb_meta = ProvisionalToolStatuses.preflight(hooks.tool_registry, toolbox.tool_name, true) orelse return error.TestExpectedEqual;

    // 1. Complete shell call with cd, quotes, and search phrase: bare provisional progress, whole arguments handed to UI.
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        30,
        "sh_spaced",
        "shell",
        shell_meta.activity_kind,
        shell_meta.action_label,
        null,
        "{\"action\":\"run\",\"command\":\"cd ~/.fx/sessions/v2; grep -l -i \\\"Chief Of Staff\\\" */log.jsonl 2>/dev/null | head; \"}",
        null,
        true,
    );
    const spaced_prov = capture.events.items[capture.events.items.len - 2].provisional;
    const spaced_prog = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", spaced_prog);
    try std.testing.expect(spaced_prov.arguments_json != null);
    try std.testing.expect(std.mem.find(u8, spaced_prog, "Chief Of Staff") == null);
    try std.testing.expect(std.mem.find(u8, spaced_prog, ".fx/sessions") == null);
    try std.testing.expect(std.mem.find(u8, spaced_prov.cancelled_summary.?, "Chief Of Staff") == null);

    // 2. Streaming partial JSON stays bare until whole JSON completes, then publishes redacted arguments_json once.
    try statuses.publishWithOrder(&hooks, alloc, 30, "sh_partial", "shell", shell_meta.activity_kind, shell_meta.action_label, null, null, null, true);
    const events_after_start = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 30, "sh_partial", "{\"action\":\"run\",\"command\":\"API_KEY=sk-test-1234567890abcdef123456 sleep 2; cd ~/.fx/sessions/v2; grep -l -i \\\"Chief", 0);
    try std.testing.expectEqual(events_after_start, capture.events.items.len);
    try statuses.observeArguments(&hooks, alloc, 30, "sh_partial", "{\"action\":\"run\",\"command\":\"API_KEY=sk-test-1234567890abcdef123456 sleep 2; cd ~/.fx/sessions/v2; grep -l -i \\\"Chief Of Staff\\\" */log.jsonl 2>/dev/null | head; \",\"yield_time_ms\":500}", 0);
    try std.testing.expectEqual(events_after_start + 2, capture.events.items.len);
    const partial_prov = capture.events.items[capture.events.items.len - 2].provisional;
    const partial_prog = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", partial_prog);
    try std.testing.expect(partial_prov.arguments_json != null);
    try std.testing.expect(std.mem.find(u8, partial_prov.arguments_json.?, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, partial_prog, "Chief") == null);

    // 3. run_command with inline script and arguments: bare progress, no raw body.
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        30,
        "rc_1",
        "run_command",
        run_cmd_meta.activity_kind,
        run_cmd_meta.action_label,
        null,
        "{\"command\":\"python3 -c 'print(\\\"RAW_SECRET_BODY\\\")'\"}",
        null,
        true,
    );
    const rc_prog = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", rc_prog);
    try std.testing.expect(std.mem.find(u8, rc_prog, "RAW_SECRET_BODY") == null);

    // 4. Toolbox-wrapped shell and run_command (partial and whole JSON): bare progress, inner whole args handed to UI.
    try statuses.publishWithOrder(&hooks, alloc, 30, "tb_sh", toolbox.tool_name, tb_meta.activity_kind, tb_meta.action_label, null, null, null, true);
    try statuses.observeArguments(
        &hooks,
        alloc,
        30,
        "tb_sh",
        "{\"run\":\"shell\",\"arguments\":{\"action\":\"run\",\"command\":\"cd /tmp/secret; grep -i \\\"PRIVATE_NEEDLE\\\"",
        0,
    );
    const tb_partial = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", tb_partial);
    try std.testing.expect(std.mem.find(u8, tb_partial, "PRIVATE_NEEDLE") == null);
    try std.testing.expect(std.mem.find(u8, tb_partial, "/tmp/secret") == null);

    try statuses.publishWithOrder(
        &hooks,
        alloc,
        30,
        "tb_sh_whole",
        toolbox.tool_name,
        tb_meta.activity_kind,
        tb_meta.action_label,
        null,
        "{\"run\":\"shell\",\"arguments\":{\"action\":\"run\",\"command\":\"TOKEN=sk-test-1234567890abcdef123456 curl -H 'Authorization: Bearer SECRET' https://example.com\"}}",
        null,
        true,
    );
    const tb_whole_prov = capture.events.items[capture.events.items.len - 2].provisional;
    const tb_whole = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", tb_whole);
    try std.testing.expect(tb_whole_prov.arguments_json != null);
    try std.testing.expect(std.mem.find(u8, tb_whole_prov.arguments_json.?, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, tb_whole, "SECRET") == null);

    try statuses.publishWithOrder(
        &hooks,
        alloc,
        30,
        "tb_rc_whole",
        toolbox.tool_name,
        tb_meta.activity_kind,
        tb_meta.action_label,
        null,
        "{\"run\":\"run_command\",\"arguments\":{\"command\":\"TOKEN=sk-test-1234567890abcdef123456 curl -H 'Authorization: Bearer SECRET' https://example.com\"}}",
        null,
        true,
    );
    const tb_rc = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expect(std.mem.find(u8, tb_rc, "SECRET") == null);
    try std.testing.expect(std.mem.find(u8, tb_rc, "sk-test-1234567890abcdef123456") == null);
    try std.testing.expect(std.mem.find(u8, tb_rc, "example.com") == null);

    // 5. Fallback label_value hint with null arguments_json never leaks raw command text.
    try statuses.publishWithOrder(
        &hooks,
        alloc,
        30,
        "sh_hint",
        "shell",
        shell_meta.activity_kind,
        shell_meta.action_label,
        "cd ~/.fx/sessions/v2; grep \"HINT_SECRET\" log.jsonl",
        null,
        null,
        true,
    );
    const hint_prog = capture.events.items[capture.events.items.len - 1].progress.text;
    try std.testing.expectEqualStrings("● Writing a command\x1b[0m", hint_prog);
    try std.testing.expect(std.mem.find(u8, hint_prog, "HINT_SECRET") == null);
}

test "provisional streaming transitions bare to named preparing labels for edit, write, search, match, fetch, and subagent" {
    const alloc = std.testing.allocator;
    const tools = [_]tool_dispatch.Tool{
        test_builtin_tools.edit_file,
        test_builtin_tools.write_file,
        test_builtin_tools.grep_files,
        test_builtin_tools.glob_files,
        test_builtin_tools.web_fetch,
        test_builtin_tools.read_file,
        test_builtin_tools.subagent,
        test_builtin_tools.shell,
        test_builtin_tools.ask_user_question,
        test_builtin_tools.toolbox,
    };
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const cases = [_]struct {
        id: []const u8,
        tool: []const u8,
        bare: []const u8,
        args: []const u8,
        named: []const u8,
    }{
        .{
            .id = "e1",
            .tool = "edit_file",
            .bare = "● Writing an edit\x1b[0m",
            .args = "{\"path\":\"main.ts\",\"old_string\":\"a",
            .named = "● Writing an edit for\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "main.ts\x1b[0m",
        },
        .{
            .id = "w1",
            .tool = "write_file",
            .bare = "● Writing a file\x1b[0m",
            .args = "{\"path\":\"main.ts\",\"content\":\"a",
            .named = "● Writing\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "main.ts\x1b[0m",
        },
        .{
            .id = "g1",
            .tool = "grep_files",
            .bare = "● Preparing to search\x1b[0m",
            .args = "{\"pattern\":\"needle\"",
            .named = "● Preparing to search\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "needle\x1b[0m",
        },
        .{
            .id = "m1",
            .tool = "glob_files",
            .bare = "● Preparing to match\x1b[0m",
            .args = "{\"pattern\":\"*.zig\"",
            .named = "● Preparing to match\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "*.zig\x1b[0m",
        },
        .{
            .id = "f1",
            .tool = "web_fetch",
            .bare = "● Preparing to fetch\x1b[0m",
            .args = "{\"url\":\"https://example.com/docs\"",
            .named = "● Preparing to fetch\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "https://example.com/docs\x1b[0m",
        },
        .{
            .id = "r1",
            .tool = "read_file",
            .bare = "● Preparing to read\x1b[0m",
            .args = "{\"path\":\"main.ts\"",
            .named = "● Preparing to read\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "main.ts\x1b[0m",
        },
        .{
            .id = "sa1",
            .tool = "subagent",
            .bare = "● Preparing a subagent request\x1b[0m",
            .args = "{\"action\":\"message\",\"agent\":\"reviewer\"",
            .named = "● Preparing a request for\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "reviewer\x1b[0m",
        },
    };
    for (cases) |case| {
        var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses = ProvisionalToolStatuses{};
        defer statuses.deinit(alloc);
        const meta = ProvisionalToolStatuses.preflight(registry, case.tool, true) orelse return error.TestExpectedEqual;
        try statuses.publishWithOrder(&hooks, alloc, 1, case.id, case.tool, meta.activity_kind, meta.action_label, null, null, null, true);
        try std.testing.expectEqualStrings(case.bare, capture.events.items[1].progress.text);
        try statuses.observeArguments(&hooks, alloc, 1, case.id, case.args, 0);
        try std.testing.expectEqualStrings(case.named, capture.events.items[3].progress.text);
        try std.testing.expectEqualStrings(case.id, capture.events.items[2].provisional.id.call_id);
        try std.testing.expect(std.mem.find(u8, capture.events.items[1].progress.text, "Pending") == null);
        try std.testing.expect(std.mem.find(u8, capture.events.items[3].progress.text, "Pending") == null);
    }
}

test "observeArguments throttles live line counts to 250 ms and flushes on done" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);

    const meta = ProvisionalToolStatuses.preflight(registry, "write_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 1, "w1", "write_file", meta.activity_kind, meta.action_label, null, null, null, true);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);

    // 0 ms: path + first line emits immediately.
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\n", 0);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("out.txt", capture.events.items[2].provisional.target.?);
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 1, .removed = 0 }, capture.events.items[2].provisional.live_lines);

    // 100 ms and 249 ms: suppressed within the 250 ms window.
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\nb\\n", 100);
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\nb\\nc\\n", 249);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);

    // 250 ms: due -> emits accumulated 4 lines.
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\nb\\nc\\nd\\n", 250);
    try std.testing.expectEqual(@as(usize, 6), capture.events.items.len);
    try std.testing.expectEqualStrings("out.txt", capture.events.items[4].provisional.target.?);
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 4, .removed = 0 }, capture.events.items[4].provisional.live_lines);

    // 260 ms: state == .done flushes immediately bypassing throttle.
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\nb\\nc\\nd\\ne\"}", 260);
    try std.testing.expectEqual(@as(usize, 8), capture.events.items.len);
    try std.testing.expectEqualStrings("out.txt", capture.events.items[6].provisional.target.?);
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 5, .removed = 0 }, capture.events.items[6].provisional.live_lines);

    // Repeated identical complete payload does not re-emit.
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"out.txt\",\"content\":\"a\\nb\\nc\\nd\\ne\"}", 600);
    try std.testing.expectEqual(@as(usize, 8), capture.events.items.len);
}

test "observeArguments hides live counts until path arrives and ships them on reverse key order" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);

    const meta = ProvisionalToolStatuses.preflight(registry, "write_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 2, "w_rev", "write_file", meta.activity_kind, meta.action_label, null, null, null, true);

    try statuses.observeArguments(&hooks, alloc, 2, "w_rev", "{\"content\":\"one\\ntwo\\nthree\\n\"", 0);
    try statuses.observeArguments(&hooks, alloc, 2, "w_rev", "{\"content\":\"one\\ntwo\\nthree\\n\",\"pa", 300);
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);

    try statuses.observeArguments(&hooks, alloc, 2, "w_rev", "{\"content\":\"one\\ntwo\\nthree\\n\",\"path\":\"rev.txt\"", 350);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("rev.txt", capture.events.items[2].provisional.target.?);
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 3, .removed = 0 }, capture.events.items[2].provisional.live_lines);
}

test "publishWithOrder flushes final live line counts bypassing throttle and wholeArguments skips partial JSON" {
    const alloc = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectEqual(@as(?[]const u8, null), try wholeArguments(failing.allocator(), "{\"path\":\"out.txt\",\"content\":\"a\\n"));
    try std.testing.expectEqual(@as(?[]const u8, null), try wholeArguments(failing.allocator(), "{"));

    const registry = test_builtin_tools.advertisement_set.registry;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);

    const meta = ProvisionalToolStatuses.preflight(registry, "edit_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 3, "e1", "edit_file", meta.activity_kind, meta.action_label, null, null, null, true);
    try statuses.observeArguments(&hooks, alloc, 3, "e1", "{\"path\":\"main.zig\",\"old_string\":\"a\\nb\\n\"", 100);
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 0, .removed = 2 }, capture.events.items[2].provisional.live_lines);

    // Within throttle window (120 ms), final tool-call via publishWithOrder flushes immediately.
    const full = "{\"path\":\"main.zig\",\"old_string\":\"a\\nb\\n\",\"new_string\":\"x\\ny\\nz\\n\"}";
    try statuses.publishWithOrder(&hooks, alloc, 3, "e1", "edit_file", meta.activity_kind, meta.action_label, null, full, null, true);
    const last = capture.events.items[capture.events.items.len - 2].provisional;
    try std.testing.expectEqual(types.LiveLineCounts{ .added = 3, .removed = 2 }, last.live_lines);
}

test "fuzz observeArguments live line throttle and final flush across 200 seeded schedules" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    var prng = std.Random.DefaultPrng.init(0x524f5733);
    const rand = prng.random();

    for (0..200) |seed_i| {
        const is_edit = rand.boolean();
        const tool_name = if (is_edit) "edit_file" else "write_file";
        const meta = ProvisionalToolStatuses.preflight(registry, tool_name, true) orelse return error.TestExpectedEqual;

        var old_buf: std.ArrayList(u8) = .empty;
        defer old_buf.deinit(alloc);
        var new_buf: std.ArrayList(u8) = .empty;
        defer new_buf.deinit(alloc);
        const old_len = if (is_edit) rand.uintLessThan(usize, 24) else 0;
        const new_len = rand.uintLessThan(usize, 32);
        const alphabet = "abc\n\r\t\\\"xyz";
        for (0..old_len) |_| try old_buf.append(alloc, alphabet[rand.uintLessThan(usize, alphabet.len)]);
        for (0..new_len) |_| try new_buf.append(alloc, alphabet[rand.uintLessThan(usize, alphabet.len)]);

        var json_buf: std.Io.Writer.Allocating = .init(alloc);
        defer json_buf.deinit();
        const w = &json_buf.writer;
        const path_first = rand.boolean();
        try w.writeAll("{");
        if (path_first) try w.writeAll("\"path\":\"f.txt\",");
        if (is_edit) {
            try w.writeAll("\"old_string\":");
            try std.json.Stringify.encodeJsonString(old_buf.items, .{}, w);
            try w.writeAll(",\"new_string\":");
            try std.json.Stringify.encodeJsonString(new_buf.items, .{}, w);
        } else {
            try w.writeAll("\"content\":");
            try std.json.Stringify.encodeJsonString(new_buf.items, .{}, w);
        }
        if (!path_first) try w.writeAll(",\"path\":\"f.txt\"");
        try w.writeAll("}");
        const full = json_buf.written();

        var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
        defer capture.deinit();
        const hooks = capture.hooks();
        var statuses: ProvisionalToolStatuses = .{};
        defer statuses.deinit(alloc);
        try statuses.publishWithOrder(&hooks, alloc, seed_i + 1, "c", tool_name, meta.activity_kind, meta.action_label, null, null, null, true);

        var pos: usize = 0;
        var now_ms: i64 = 0;
        var last_non_done_ms: ?i64 = null;
        var last_counts: types.LiveLineCounts = .{};
        var saw_target = false;
        while (pos < full.len) {
            const step = 1 + rand.uintLessThan(usize, @min(full.len - pos, 16));
            pos += step;
            now_ms += @intCast(rand.uintLessThan(u32, 401));
            const before = capture.events.items.len;
            try statuses.observeArguments(&hooks, alloc, seed_i + 1, "c", full[0..pos], now_ms);
            if (capture.events.items.len > before) {
                const prov = capture.events.items[before].provisional;
                const done = pos == full.len;
                const counts_changed = !std.meta.eql(prov.live_lines, last_counts);
                const first_target = !saw_target and prov.target != null;
                if (prov.target != null) saw_target = true;
                try std.testing.expect(saw_target);
                try std.testing.expectEqualStrings("f.txt", prov.target.?);
                if (!done and counts_changed and !first_target) {
                    if (last_non_done_ms) |prev| {
                        try std.testing.expect(now_ms - prev >= live_line_interval_ms);
                    }
                }
                if (!done and counts_changed) last_non_done_ms = now_ms;
                last_counts = prov.live_lines;
            }
        }
        const expected: types.LiveLineCounts = .{
            .added = @intCast(diff.countTextLines(new_buf.items)),
            .removed = @intCast(diff.countTextLines(old_buf.items)),
        };
        try std.testing.expectEqual(expected, last_counts);
    }
}

test "provisional target stays valid after tracked label replacement on updates" {
    const alloc = std.testing.allocator;
    const registry = test_builtin_tools.advertisement_set.registry;
    var capture = ProvisionalStatusTestCapture{ .alloc = alloc, .tool_registry = registry };
    defer capture.deinit();
    const hooks = capture.hooks();
    var statuses: ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);

    const write_meta = ProvisionalToolStatuses.preflight(registry, "write_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 1, "w1", "write_file", write_meta.activity_kind, write_meta.action_label, null, null, null, true);
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"src/notes.txt\",\"content\":\"a\\n", 0);
    try statuses.observeArguments(&hooks, alloc, 1, "w1", "{\"path\":\"src/notes.txt\",\"content\":\"a\\nb\\nc\\n", 300);
    try std.testing.expectEqualStrings("src/notes.txt", capture.events.items[4].provisional.target.?);

    const edit_meta = ProvisionalToolStatuses.preflight(registry, "edit_file", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 1, "e1", "edit_file", edit_meta.activity_kind, edit_meta.action_label, null, null, null, true);
    try statuses.observeArguments(&hooks, alloc, 1, "e1", "{\"path\":\"src/main.zig\",\"old_string\":\"x\\n", 0);
    const before_edit = capture.events.items.len;
    try statuses.observeArguments(&hooks, alloc, 1, "e1", "{\"path\":\"src/main.zig\",\"old_string\":\"x\\ny\\n\",\"new_string\":\"z\\n", 300);
    try std.testing.expectEqualStrings("src/main.zig", capture.events.items[before_edit].provisional.target.?);

    // Also cover the fallback trackedLabel path when a later call omits the target field.
    const sub_meta = ProvisionalToolStatuses.preflight(registry, "subagent", true) orelse return error.TestExpectedEqual;
    try statuses.publishWithOrder(&hooks, alloc, 1, "s1", "subagent", sub_meta.activity_kind, sub_meta.action_label, null, "{\"agent\":\"scout\"}", null, true);
    const before_sub = capture.events.items.len;
    try statuses.publishWithOrder(&hooks, alloc, 1, "s1", "subagent", sub_meta.activity_kind, sub_meta.action_label, null, "{}", null, true);
    try std.testing.expectEqualStrings("scout", capture.events.items[before_sub].provisional.target.?);
}
