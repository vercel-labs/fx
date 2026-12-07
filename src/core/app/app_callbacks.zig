const std = @import("std");
const image_snapshots = @import("../../builtins/image_snapshots.zig");
const agents = @import("../agents/agents.zig");
const agent_prompts = @import("agent_prompts.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_commands = @import("app_commands.zig");
const testing_allocator = @import("shared").testing_allocator;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const libfx = @import("../../libfx/lib.zig");
const tool_mcp_runtime = @import("../../libfx/lib.zig").tool_mcp_runtime;
const agent_stream_provider = @import("../../libfx/lib.zig").stream_provider;
const command_admission = @import("../../libfx/lib.zig").command_admission;
const permission_auto_classifier = @import("../../host/permissions/auto_classifier.zig");
const permission_targets = @import("../../host/permissions/permission_targets.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../../libfx/model/model.zig").model_capabilities;
const model_catalog = @import("../gateway/model_catalog.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const composer_stash = @import("../input/composer_stash.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const core_input_runtime = @import("../input/runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const tui_messages = @import("tui_messages.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const change_tracker_mod = @import("../workspace/change_tracker.zig");
const debug_trace = @import("shared").debug_trace;
const diagnostics = @import("../workspace/diagnostics.zig");
const diff_mod = @import("shared").diff;
const file_mutation = @import("../../host/tools/file_mutation.zig");
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const tool_admission = @import("../../host/tools/tool_admission.zig");
const profile_loader = @import("../../host/profiles/profile_loader.zig");
const tool_presentation = @import("../../libfx/lib.zig").tool_presentation;
const gateway_error_format = @import("shared").gateway_error_format;
const execution_memory = @import("../../libfx/lib.zig").execution_memory;
const io_mod = @import("shared").io;
const session_runtime = @import("../../libfx/lib.zig").session;
const subagent_tool_host = @import("../../libfx/lib.zig").subagent_tool_host;
const subagent_model_contract = @import("../../libfx/lib.zig").subagent_model_contract;
const types = @import("shared").types;
const route_recovery_status = @import("../../libfx/lib.zig").route_recovery_status;
const worker_runtime = @import("../../libfx/lib.zig").worker_runtime;
const assistant_presentation = @import("../../host/agent/assistant_presentation.zig");
const activity_runtime = @import("../../libfx/activity/activity.zig").activity_runtime;
const compaction_activity = @import("../../libfx/activity/activity.zig").compaction_activity;
const activity_status = @import("../../libfx/activity/activity.zig").activity_status;
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const ui_render = @import("../../ui/render.zig");
const render_request = @import("../../ui/render_request.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const WorkerEvent = worker_runtime.WorkerEvent;

const reset_style = ui_render.reset_style;

fn preparedDiffPayload(
    alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return preparedDiffPayloadWithFullAllocator(alloc, alloc, handoff);
}

fn preparedDiffPayloadWithFullAllocator(
    alloc: Allocator,
    full_alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return diff_mod.formatFileChangePayload(
        alloc,
        full_alloc,
        handoff.preview,
        handoff.tracker.previous_content,
        if (handoff.full_view) |snapshot| .{
            .after_content = snapshot.after_content,
            .lifecycle_id = snapshot.lifecycle_id,
        } else null,
        .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .reset = ui_render.reset_style,
        },
    );
}

const out_of_credits_options = [_]types.QuestionOption{
    .{ .label = "I added credits, retry", .description = "Send the request again." },
    .{ .label = "Switch to another model", .description = "Open the model picker with your message back in the composer." },
    .{ .label = "Cancel this turn", .description = "Stop this request." },
};

/// The out-of-credits picker's choice for `label`, the option picked. Only a
/// retry goes on with the turn, so only it marks `worker`'s work for Herdr.
fn outOfCreditsChoice(worker: anytype, label: []const u8) agent_runtime.OutOfCreditsChoice {
    if (std.mem.eql(u8, label, out_of_credits_options[0].label)) {
        worker.markBeganWork();
        return .retry;
    }
    if (std.mem.eql(u8, label, out_of_credits_options[1].label)) return .switch_model;
    return .cancel;
}

test "only the out-of-credits retry marks the turn as working" {
    const alloc = std.testing.allocator;
    // The user's answer to the picker marks nothing by itself (the worker's
    // test "a turn's start, an accepted answer or approval, and a continued
    // request mark began work until it is taken"); the choice does.
    const expected = [_]agent_runtime.OutOfCreditsChoice{ .retry, .switch_model, .cancel };
    for (out_of_credits_options, expected) |option, choice| {
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try std.testing.expectEqual(choice, outOfCreditsChoice(&worker, option.label));
        try std.testing.expectEqual(choice == .retry, worker.takeBeganWork());
    }
    // Esc on the picker answers nothing, which cancels.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expectEqual(agent_runtime.OutOfCreditsChoice.cancel, outOfCreditsChoice(&worker, ""));
    try std.testing.expect(!worker.takeBeganWork());
}

test "prepared preview formatter preserves context and informative elision" {
    const preview: diff_mod.FileChangePreview = .{
        .path = "note.txt",
        .lines = &.{
            .{
                .op = .context,
                .old_line = 1,
                .new_line = 1,
                .text = "alpha",
            },
            .{
                .op = .deletion,
                .old_line = 2,
                .text = "before",
            },
            .{
                .op = .addition,
                .new_line = 2,
                .text = "after",
            },
            .{
                .op = .elision,
                .text = "⋯ +2 -1 omitted",
            },
        },
        .additions = 3,
        .deletions = 2,
        .truncated = true,
    };
    const formatted = try diff_mod.formatFileChangePreview(
        std.testing.allocator,
        preview,
        .{
            .added_fg = "",
            .removed_fg = "",
            .context_fg = "",
            .reset = "",
        },
    );
    defer std.testing.allocator.free(formatted);

    try std.testing.expect(std.mem.find(u8, formatted, "alpha") != null);
    try std.testing.expect(
        std.mem.find(u8, formatted, "⋯ +2 -1 omitted") != null,
    );
}

test "prepared diff payload keeps compact elision and retains the complete approved review" {
    const alloc = std.testing.allocator;
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);
    for (1..121) |line_number| {
        var line: [32]u8 = undefined;
        try after.appendSlice(
            alloc,
            try std.mem.print(&line, "full-review-{d:0>3}\n", .{line_number}),
        );
    }

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "full-review-001" },
        .{ .op = .elision, .text = "⋯ +118 omitted" },
        .{ .op = .addition, .new_line = 120, .text = "full-review-120" },
    };
    const handoff = file_mutation.CommittedFileHandoff.init(
        .{
            .path = "full-review.txt",
            .lines = &preview_lines,
            .additions = 120,
            .deletions = 0,
            .truncated = true,
        },
        .{
            .kind = .write,
            .raw_path = "/tmp/full-review.txt",
            .previous_content = null,
            .committed_at_ms = 0,
        },
    );
    var enriched_handoff = handoff;
    enriched_handoff.full_view = .{
        .after_content = after.items,
        .lifecycle_id = .{ .turn_id = 39, .call_id = "full-review" },
    };

    const payload = try preparedDiffPayload(alloc, enriched_handoff);
    defer diff_mod.freeDiffEntryPayload(alloc, payload);

    try std.testing.expect(std.mem.find(u8, payload.preview, "⋯ +118 omitted") != null);
    const full = payload.full orelse return error.TestExpectedFullDiff;
    try std.testing.expect(std.mem.find(u8, full.content, "full-review-001") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "full-review-120") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "⋯ +118 omitted") == null);
}

test "prepared diff payload keeps compact output when full formatting is unavailable" {
    const handoff = testCommittedFileHandoff();
    var enriched_handoff = handoff;
    enriched_handoff.full_view = .{
        .after_content = "after\n",
        .lifecycle_id = .{ .turn_id = 40, .call_id = "full-format-fallback" },
    };
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );

    const payload = try preparedDiffPayloadWithFullAllocator(
        std.testing.allocator,
        failing.allocator(),
        enriched_handoff,
    );
    defer diff_mod.freeDiffEntryPayload(std.testing.allocator, payload);

    try std.testing.expect(payload.full == null);
    try std.testing.expect(std.mem.find(u8, payload.preview, "after") != null);
}

test "full diff formatter renders unchanged review elisions" {
    const before =
        "same-01\n" ++
        "same-02\n" ++
        "same-03\n" ++
        "same-04\n" ++
        "same-05\n" ++
        "same-06\n" ++
        "same-07\n" ++
        "same-08\n" ++
        "same-09\n" ++
        "same-10\n" ++
        "old\n";
    const after =
        "same-01\n" ++
        "same-02\n" ++
        "same-03\n" ++
        "same-04\n" ++
        "same-05\n" ++
        "same-06\n" ++
        "same-07\n" ++
        "same-08\n" ++
        "same-09\n" ++
        "same-10\n" ++
        "new\n";
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 11, .text = "old" },
        .{ .op = .addition, .new_line = 11, .text = "new" },
    };
    var handoff = file_mutation.CommittedFileHandoff.init(
        .{
            .path = "elision.txt",
            .lines = &preview_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
        },
        .{
            .kind = .edit,
            .raw_path = "/tmp/elision.txt",
            .previous_content = before,
            .committed_at_ms = 0,
        },
    );
    handoff.full_view = .{
        .after_content = after,
        .lifecycle_id = .{ .turn_id = 41, .call_id = "context-elision" },
    };

    const snapshot = handoff.full_view orelse return error.TestExpectedFullDiff;
    const full = (try diff_mod.formatFileChangeFullDiff(
        std.testing.allocator,
        handoff.tracker.previous_content,
        .{
            .after_content = snapshot.after_content,
            .lifecycle_id = snapshot.lifecycle_id,
        },
        .{},
    )) orelse
        return error.TestExpectedFullDiff;
    defer full.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, full.content, "5 unchanged lines ⋯") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "old") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "new") != null);
}

pub fn Bindings(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn appOf(agent: *AppAgent) *App {
            return app_agents_runtime.appOf(App, agent);
        }

        pub fn finishPromptPresentation(app: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
            if (presentation.save_failure) |failure| {
                app_session_runtime.Runtime(App).writeFinishedSaveFailureNotice(app, failure) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            if (presentation.summary) |summary| {
                _ = app.shell.appendTurnSummaryEntry(app.alloc, summary) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            return .committed;
        }

        /// What one turn sets on its agent's socket: the stream of the
        /// provider the turn uses, its cache warmer, where its compaction
        /// failure goes, and a child run's live authority. Null keeps the
        /// agent's own.
        pub const TurnSocket = struct {
            agent_stream_provider: ?agent_stream_provider.Provider = null,
            cache_warmer: @FieldType(agent_runtime.AgentRuntimeDeps, "cache_warmer") = null,
            compaction_failure: @FieldType(agent_runtime.AgentRuntimeDeps, "compaction_failure") = null,
            live_tool_authority: @FieldType(agent_runtime.AgentRuntimeDeps, "live_tool_authority") = null,
        };

        pub fn agentRuntimeDeps(app: *App, agent: *AppAgent) agent_runtime.AgentRuntimeDeps {
            return agentTurnRuntimeDeps(app, agent, .{});
        }

        pub fn agentTurnRuntimeDeps(app: *App, agent: *AppAgent, turn: TurnSocket) agent_runtime.AgentRuntimeDeps {
            return libfx.socket.build(socketCore(agent), socketConfig(app, agent, turn), socketOptions(agent, turn));
        }

        fn socketCore(agent: *AppAgent) libfx.socket.Core {
            return .{
                .ctx = @ptrCast(agent),
                .finalize_turn = agentFinalizeTurn,
                .take_steering_boundary = if (comptime @hasDecl(@TypeOf(agent.worker), "takeSteeringBoundary")) agentTakeSteeringBoundary else null,
                .append_runtime_context = agentAppendRuntimeContext,
                .append_static_context = agentAppendStaticContext,
                .validate_tool_call = agentValidateToolCall,
                .validate_tool_call_texts = if (comptime @hasDecl(App, "validateToolCallTexts")) agentValidateToolCallTexts else null,
                .snapshot_mcp_definition = agentSnapshotMcpDefinition,
                .resolve_unselected_mcp_tool = if (comptime @hasDecl(App, "resolveUnselectedMcpTool")) agentResolveUnselectedMcpTool else null,
                .check_tool_availability = agentCheckToolAvailability,
                .request_tool_permission = agentRequestToolPermission,
                .request_prepared_file_mutation_permission = agentRequestPreparedFileMutationPermission,
                .permission_target_for_call = agentPermissionTargetForCall,
                .resolve_call_targets = permission_targets.resolveCallTargets,
                .describe_target_failure = tool_admission.describeTargetFailure,
                .load_profile = profile_loader.loadForSocket,
                .snapshots = image_snapshots.host,
                .prepare_file_mutation = tool_admission.prepareFileMutation,
                .execute_tool_call = agentExecuteToolCall,
                .publish_committed_file_handoff = agentPublishCommittedFileHandoff,
                .propagate_history_turn = agentPropagateHistoryTurn,
                .commit_context_compaction = .{ .commit = agentCommitContextCompaction },
                .emit_event = agentEmit,
                .refresh_gateway_credential = if (comptime @hasField(App, "auth")) refreshGatewayCredential else null,
                .format_tool_execution_error = agentFormatToolExecutionError,
                .propagate_grant = agentPropagateGrant,
                .start_workspace_capture = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentStartWorkspaceCapture else null
                else
                    null,
                .reach_workspace = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentReachWorkspace else null
                else
                    null,
                .available_model_capabilities = agentAvailableModelCapabilities,
                .resolve_model_capabilities = agentResolveModelCapabilities,
            };
        }

        fn socketConfig(app: *App, agent: *AppAgent, turn: TurnSocket) libfx.socket.SocketConfig {
            const own_stream = if (comptime @hasDecl(App, "agentStreamProvider"))
                app.agentStreamProvider()
            else
                agent_stream_provider.unavailable_provider;
            return .{
                .agent_stream_provider = turn.agent_stream_provider orelse own_stream,
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .context_registry = if (comptime @hasDecl(App, "contextRegistry")) app.contextRegistry() else null,
                .context_enabled = if (comptime @hasField(App, "context_enabled")) app.context_enabled else false,
                .cache_warmer = turn.cache_warmer,
            };
        }

        fn socketStore(agent: *AppAgent) libfx.socket.Store {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return .none;
            if (agent.session_persistence.v2 != null) return .{ .session_log = .{
                .append_turn_piece = agentAppendTurnPiece,
                .save_recovery_record = agentSaveRecoveryRecord,
                .record_usage = agentRecordUsage,
                .save_prompt_images = agentSavePromptImages,
            } };
            if (comptime runtime_profile.allows(App, .js_host_sessions)) return .{ .host_pieces = agentSaveJsHostTurnPiece };
            return .none;
        }

        fn socketOptions(agent: *AppAgent, turn: TurnSocket) libfx.socket.HostOptions {
            const v2 = if (comptime agents.hasAgentField(App, "session_persistence")) agent.session_persistence.v2 != null else false;
            const Worker = @TypeOf(agent.worker);
            return .{
                .store = socketStore(agent),
                .images_by_path = comptime agents.hasAgentField(App, "pending_images"),
                .live_root_mode = if (comptime @hasField(App, "permission_engine")) agentSnapshotRootPermissionMode else null,
                .catalog_failure = agentModelCatalogFailure,
                .route_recovery_status = agentSaveRouteRecoveryStatus,
                .person = .{
                    .ask_out_of_credits = if (comptime @hasDecl(Worker, "requestRouteRecoveryAnswerBlocking")) agentAskOutOfCredits else null,
                    .ask_daily_limit = if (comptime @hasDecl(Worker, "requestRouteRecoveryAnswerBlocking")) agentAskDailyLimit else null,
                    .continue_selection = if (comptime provider_runtime.supported(App)) agentContinueSelection else null,
                    .stored_sign_in_resumed = if (comptime @hasDecl(Worker, "markBeganWork")) agentStoredSignInResumed else null,
                    .restore_failed_prompt = agentRestoreFailedPrompt,
                    .withdraw_accepted_input = if (comptime runtime_profile.allows(App, .durable_sessions) and agents.hasAgentField(App, "session_persistence"))
                        if (v2) agentWithdrawAcceptedInput else null
                    else
                        null,
                },
                .steering = .{
                    .wait_for_handoff_mail = if (comptime @hasField(App, "child_handoffs") and @hasDecl(Worker, "waitForJoinedMail")) agentWaitForHandoffMail else null,
                    .turn_ends_by_explicit_cancel = if (comptime @hasDecl(App, "stopSteeringDetachedCommands")) agentTurnEndsByExplicitCancel else null,
                    .stop_steering_detached_commands = if (comptime @hasDecl(App, "stopSteeringDetachedCommands")) agentStopSteeringDetachedCommands else null,
                    .cooperative_transport_pulse = if (comptime @hasDecl(App, "cooperativeTransportPulse")) .{
                        .ctx = @ptrCast(agent),
                        .run = cooperativeTransportPulse,
                    } else null,
                },
                .child = .{ .live_tool_authority = turn.live_tool_authority },
                .restart = .{
                    .mark_turn_yielded = if (v2) agentMarkTurnYielded else null,
                    // Only a host that upgrades itself restarts, so only it holds a turn.
                    .hold_for_restart = if (comptime agents.hasAgentField(App, "session_persistence") and runtime_profile.allows(App, .auto_upgrade))
                        if (v2) agentHoldForRestart else null
                    else
                        null,
                },
                .host_tools = if (comptime shows_messages) agentPublishDeferredToolCompletion else null,
                .terminals = if (comptime @hasDecl(App, "releaseAgentTerminalLease")) agentReleaseTerminalLease else null,
                .reports = .{
                    .record_tool_call_rejected = agentRecordToolCallRejected,
                    .record_tool_call_failed = agentRecordToolCallFailed,
                },
                .presentation = .{
                    // The main agent's reply is drawn from its turn's messages (`tui_reply_reader.zig`).
                    .render_assistant_text = !readsReplyFromMessages(agent),
                    .resolve_tool_action_display_target = if (comptime @hasDecl(App, "resolveToolActionDisplayTarget")) agentResolveToolActionDisplayTarget else null,
                    .resolve_command_placement = if (comptime @hasDecl(App, "resolveCommandPlacement")) agentResolveCommandPlacement else null,
                    .describe_tool_action = agentDescribeToolAction,
                    .describe_tool_action_completed = agentDescribeToolActionCompleted,
                    .describe_tool_action_denied = agentDescribeToolActionDenied,
                    .dynamic_tool_available = if (comptime @hasDecl(App, "dynamicToolAvailable")) agentDynamicToolAvailable else null,
                    .subagent_status_renderer = subagentStatusRenderer(agent),
                    .compaction_activity = if (comptime @hasDecl(Worker, "beginCompactionActivity")) .{
                        .begin = beginCompactionActivity,
                        .running = runCompactionActivity,
                        .settle = settleCompactionActivity,
                        .written = if (comptime @hasDecl(Worker, "writtenCompactionActivity")) writtenCompactionActivity else null,
                        .asked = if (comptime @hasDecl(Worker, "askedCompactionActivity")) askedCompactionActivity else null,
                    } else null,
                    .compaction_failure = turn.compaction_failure,
                    .report_usage = agentReportUsage,
                    .report_inner_tool_usage = agentReportInnerToolUsage,
                    .diff_marker_styles = .{
                        .added = ui_render.diff_added_marker_style,
                        .removed = ui_render.diff_removed_marker_style,
                    },
                },
            };
        }

        fn agentReleaseTerminalLease(ctx: *anyopaque, session_id: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.releaseAgentTerminalLease(agent, session_id);
        }

        /// Main's and each subagent's turns end here. Only an explicit
        /// cancel stops what steering detached; a turn steering ended keeps
        /// its commands.
        fn agentTurnEndsByExplicitCancel(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.turnEndsByExplicitCancel(turn_id);
        }

        fn agentStopSteeringDetachedCommands(ctx: *anyopaque, turn_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return appOf(agent).stopSteeringDetachedCommands(agent, turn_id);
        }

        fn refreshGatewayCredential(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            source: credentials.Source,
            mode: auth_runtime.CredentialRefreshMode,
            expected_account_id: ?[]const u8,
            rejected_token: ?[]const u8,
        ) !?agent_runtime.RefreshedGatewayCredential {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
                debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
                return null;
            }
            var refreshed = (try auth_runtime.refreshCredentialForAccount(
                app.auth.oauthTransport(),
                std.heap.c_allocator,
                source,
                mode,
                expected_account_id,
                rejected_token,
            )) orelse return null;
            var owns_refreshed = true;
            defer if (owns_refreshed) refreshed.deinit(std.heap.c_allocator);
            // This session's own sign-in saved this login before its team is
            // chosen; that sign-in continues the request with the team.
            if (comptime @hasField(@TypeOf(app.auth), "sign_in_flow")) {
                if (mode == .stored and app.auth.sign_in_flow.savedToken(refreshed.token)) {
                    debug_trace.logf("auth", "stored login skipped source={t} reason=saved_by_this_session", .{source});
                    return null;
                }
            }
            if (app.auth.preparedCredentialChange(refreshed) == .authority) {
                return error.CredentialAuthorityChanged;
            }

            const worker_token = try alloc.dupe(u8, refreshed.token);
            errdefer secret.zeroAndFree(alloc, worker_token);
            // The login matches the app's current choice, which can be a team
            // the user picked after the request started, so the request sends
            // this team from now on.
            const worker_team = if (refreshed.gatewayTeam()) |team| try alloc.dupe(u8, team) else null;
            errdefer if (worker_team) |team| alloc.free(team);
            const worker_team_label = if (refreshed.team_slug) |slug| try alloc.dupe(u8, slug) else null;
            errdefer if (worker_team_label) |label| alloc.free(label);
            try app_worker_runtime.Runtime(App).pushOwnedEvent(app, agent, .{
                .credential_refreshed = refreshed,
            });
            owns_refreshed = false;
            return .{
                .token = worker_token,
                .gateway_team = worker_team,
                .gateway_team_label = worker_team_label,
            };
        }

        /// Resolves models for `agent`, under its own turn settings.
        pub fn modelCapabilityResolver(agent: *AppAgent) model_capabilities.Resolver {
            return .{
                .ctx = @ptrCast(agent),
                .resolve_fn = agentResolveModelCapabilities,
                .catalog_failure_fn = agentModelCatalogFailure,
            };
        }

        /// Resolves a subagent's model override for the agent starting it.
        pub fn modelOverrideResolver(agent: *AppAgent) subagent_tool_host.ModelOverrideResolver {
            return .{
                .context = @ptrCast(agent),
                .resolve_fn = resolveSubagentModelOverride,
            };
        }

        pub fn semanticPresentationSink(agent: *AppAgent) agent_runtime.SemanticPresentationSink {
            return .{
                .ctx = @ptrCast(agent),
                .table = agentPushTable,
                .code_block = agentPushCodeBlock,
                .thematic_rule = agentPushThematicRule,
                .assistant_tail = agentPushAssistantTail,
                .paced_steps = true,
            };
        }

        pub fn pacerPausedByPrompt(app: *const App, agent: *const AppAgent) bool {
            const approval = if (comptime agent_prompts.has(App, "approval"))
                agent_prompts.of(app, agent).approval.isActive()
            else
                false;
            const question = if (comptime agent_prompts.has(App, "question"))
                agent_prompts.of(app, agent).question.isActive()
            else
                false;
            const api_key = if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
                app.auth.apiKeyEntryActive()
            else
                false;
            return approval or question or api_key;
        }

        pub fn workerEventHandlers(agent: *AppAgent) app_worker_runtime.WorkerEventHandlers {
            return .{
                .ctx = @ptrCast(agent),
                .tool_lifecycle = worker_tool_lifecycle_presenter(agent),
                .write_user_prompt = workerBridgeWriteUserPrompt,
                .write_user_prompt_with_skill_bindings = workerBridgeWriteUserPromptWithSkillBindings,
                .append_text = workerBridgeAppendText,
                .append_table = workerBridgeAppendTable,
                .append_code_block = workerBridgeAppendCodeBlock,
                .append_thematic_rule = workerBridgeAppendThematicRule,
                .append_assistant_tail = workerBridgeAppendAssistantTail,
                .drain_assistant_text = workerBridgeDrainAssistantText,
                .hold_model_call = workerBridgeHoldModelCall,
                .open_model_picker = workerBridgeOpenModelPicker,
                .open_google_api_key_picker = workerBridgeOpenGoogleApiKeyPicker,
                .semantic_notice = workerBridgeSemanticNotice,
                .credential_refreshed = workerBridgeCredentialRefreshed,
                .command_output = workerBridgeCommandOutput,
                .command_output_complete = workerBridgeCommandOutputComplete,
                .diff_block = workerBridgeDiffBlock,
                .context_compaction = workerBridgeContextCompaction,
                .append_history_turn = workerBridgeAppendHistoryTurn,
                .session_grant = workerBridgeSessionGrant,
                .error_text = workerBridgeErrorText,
            };
        }

        pub fn worker_tool_lifecycle_presenter(
            agent: *AppAgent,
        ) activity_runtime.LifecyclePresenter {
            return .{
                .ctx = @ptrCast(agent),
                .snapshot_fn = worker_tool_lifecycle_snapshot,
                .record_fn = worker_tool_lifecycle_record,
                .apply_fn = worker_apply_tool_lifecycle,
                .finish_batch_fn = worker_finish_tool_lifecycle_batch,
            };
        }

        fn worker_tool_lifecycle_snapshot(
            raw_ctx: *anyopaque,
        ) activity_runtime.LifecycleSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return .{
                .finalized_turn_watermark = app.shell.finalizedToolTurnWatermark(),
                .active_tool_count = app.shell.activeToolActivityCount(),
                .focused_entry_id = app.shell.focusedToolEntryId(),
                .focused_activity_kind = app.shell.focusedToolActivityKind(),
                .activity = app.shell.activityProjection(),
            };
        }

        fn worker_tool_lifecycle_record(
            raw_ctx: *anyopaque,
            id: types.ToolLifecycleId,
        ) ?activity_runtime.ToolPresentationRecord {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return app.shell.toolActivityRecord(id);
        }

        /// `event`, with the MCP tool a starting call runs
        /// (`app_session_runtime.Runtime.liveMcpToolName`), so its rows name
        /// the server and tool; any other event as it is. The name lives in
        /// `arena`, and the transcript copies what it keeps.
        fn withMcpToolName(app: *App, agent: *AppAgent, arena: std.mem.Allocator, event: types.ToolLifecycleEvent) !types.ToolLifecycleEvent {
            if (comptime !@hasField(App, "main_agent")) return event;
            const Session = app_session_runtime.Runtime(App);
            var named = event;
            switch (named) {
                .provisional => |*started| if (started.mcp_tool == null) if (started.tool_name) |name| {
                    started.mcp_tool = try Session.liveMcpToolName(app, agent, arena, name, started.arguments_json);
                },
                .authoritative_started => |*started| if (started.mcp_tool == null) {
                    started.mcp_tool = try Session.liveMcpToolName(app, agent, arena, started.tool_name, started.arguments_json);
                },
                else => {},
            }
            return named;
        }

        fn worker_apply_tool_lifecycle(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            unnamed_event: types.ToolLifecycleEvent,
        ) !activity_runtime.LifecycleTransition {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer scratch.deinit();
            const event = try withMcpToolName(app, agent, scratch.allocator(), unnamed_event);
            const previous_focused_entry_id = app.shell.focusedToolEntryId();
            const preserve_normal_buffer_anchor = if (comptime @hasField(App, "terminal"))
                app.terminal.alternate_screen_owner != .none
            else
                false;
            const applied_activity_kind = if (preserve_normal_buffer_anchor)
                try app.shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event)
            else
                try app.shell.applyToolLifecycle(alloc, event);
            if (comptime @hasField(App, "workspace_root")) switch (event) {
                .authoritative_started => |started| if (started.arguments_json) |arguments_json| {
                    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| {
                        debug_trace.logf(
                            "ui_activity",
                            "command metadata parse failed turn_id={d} err={s}",
                            .{ started.id.turn_id, @errorName(err) },
                        );
                        return .{
                            .previous_focused_entry_id = previous_focused_entry_id,
                            .snapshot = worker_tool_lifecycle_snapshot(raw_ctx),
                            .applied_activity_kind = applied_activity_kind,
                            .terminal_record = null,
                        };
                    };
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("command")) |command_value| {
                            if (command_value == .string) {
                                const workspace_root = if (comptime @hasDecl(App, "workspaceHostInfo"))
                                    if (app.workspaceHostInfo()) |info| info.root() else app.workspace_root
                                else
                                    app.workspace_root;
                                const display = tool_presentation.formatRunCommandDetailBounded(
                                    alloc,
                                    command_value.string,
                                    workspace_root,
                                    tool_presentation.max_run_command_reflow_bytes,
                                ) catch |err| blk: {
                                    debug_trace.logf(
                                        "ui_activity",
                                        "command display unavailable turn_id={d} err={s}",
                                        .{ started.id.turn_id, @errorName(err) },
                                    );
                                    break :blk null;
                                };
                                defer if (display) |bytes| alloc.free(bytes);
                                if (display == null) debug_trace.logf(
                                    "ui_activity",
                                    "command display withheld turn_id={d}",
                                    .{started.id.turn_id},
                                );
                                const action_label = tool_presentation.runCommandCompletedActionLabel(
                                    alloc,
                                    app.toolRegistry(agent),
                                    .{
                                        .id = started.id.call_id,
                                        .name = started.tool_name,
                                        .arguments_json = arguments_json,
                                    },
                                ) catch |err| blk: {
                                    debug_trace.logf(
                                        "ui_activity",
                                        "command action label unavailable turn_id={d} err={s}",
                                        .{ started.id.turn_id, @errorName(err) },
                                    );
                                    break :blk null;
                                };
                                if (action_label == null) debug_trace.logf(
                                    "ui_activity",
                                    "command action label withheld turn_id={d}",
                                    .{started.id.turn_id},
                                );
                                if (display != null and action_label != null) {
                                    app.shell.setToolCommandMetadata(
                                        alloc,
                                        started.id,
                                        display.?,
                                        action_label.?,
                                    ) catch |err| debug_trace.logf(
                                        "ui_activity",
                                        "command metadata unavailable turn_id={d} err={s}",
                                        .{ started.id.turn_id, @errorName(err) },
                                    );
                                }
                            }
                        } else if (comptime @hasField(App, "terminal_client") and agents.hasAgentField(App, "managed_executions")) {
                            // Terminal-session actions (interact, stop) carry no
                            // command argument; their status line shows the launch
                            // command resolved from the session registry, truncated
                            // to the compact activity bound. Store the reflow-bound
                            // display so group projection can reclip the phrase to
                            // the live terminal width like any other command.
                            if (app.toolRegistry(agent).lookup(started.tool_name)) |spec| {
                                if (spec.executor_kind == .terminal) {
                                    const workspace_root = if (comptime @hasDecl(App, "workspaceHostInfo"))
                                        if (app.workspaceHostInfo()) |info| info.root() else app.workspace_root
                                    else
                                        app.workspace_root;
                                    const session_call: ToolCall = .{
                                        .id = started.id.call_id,
                                        .name = started.tool_name,
                                        .arguments_json = arguments_json,
                                    };
                                    const session_display = tool_presentation.resolveTerminalDisplayTargetBounded(
                                        alloc,
                                        app.toolRegistry(agent),
                                        workspace_root,
                                        &app.terminal_client,
                                        &agent.managed_executions,
                                        session_call,
                                        tool_presentation.max_run_command_reflow_bytes,
                                    ) catch |err| blk: {
                                        debug_trace.logf(
                                            "ui_activity",
                                            "session command display unavailable turn_id={d} err={s}",
                                            .{ started.id.turn_id, @errorName(err) },
                                        );
                                        break :blk null;
                                    };
                                    defer if (session_display) |bytes| alloc.free(bytes);
                                    const session_label = tool_presentation.terminalSessionCompletedActionLabel(
                                        app.toolRegistry(agent),
                                        session_call,
                                    ) catch |err| blk: {
                                        debug_trace.logf(
                                            "ui_activity",
                                            "session command action label unavailable turn_id={d} err={s}",
                                            .{ started.id.turn_id, @errorName(err) },
                                        );
                                        break :blk null;
                                    };
                                    if (session_display != null and session_label != null) {
                                        app.shell.setToolCommandMetadata(
                                            alloc,
                                            started.id,
                                            session_display.?,
                                            session_label.?,
                                        ) catch |err| debug_trace.logf(
                                            "ui_activity",
                                            "command metadata unavailable turn_id={d} err={s}",
                                            .{ started.id.turn_id, @errorName(err) },
                                        );
                                    }
                                }
                            }
                        }
                    }
                },
                else => {},
            };
            return .{
                .previous_focused_entry_id = previous_focused_entry_id,
                .snapshot = worker_tool_lifecycle_snapshot(raw_ctx),
                .applied_activity_kind = applied_activity_kind,
                .terminal_record = switch (event) {
                    .terminal => |terminal| app.shell.toolActivityRecord(terminal.id),
                    .provisional, .authoritative_started, .progress, .turn_finished => null,
                },
            };
        }

        fn worker_finish_tool_lifecycle_batch(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            try app.shell.finishLifecycleBatch(alloc);
        }

        pub fn onCommandOutputChunk(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // The main agent's output is drawn from its turn's messages.
            if (messageReads(agent) != null) return tui_messages.commandOutput(lifecycle_id, stream, chunk);
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            try app_worker_runtime.Runtime(App).pushCommandOutput(app, agent, lifecycle_id, stream, chunk);
        }

        pub fn onMcpProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // The main agent's progress is drawn from its turn's messages.
            if (messageReads(agent) != null) return tui_messages.mcpProgress(lifecycle_id, text);
            if (messageReads(agent) != null) tui_messages.testSource(.{ .progress = .{ .id = lifecycle_id, .text = text } }, "engine");
            var label_buf: [512]u8 = undefined;
            const label = std.mem.print(
                &label_buf,
                "{s}● {s}{s}",
                .{ ui_render.bold_style, text, reset_style },
            ) catch ui_render.bold_style ++ "● MCP progress" ++ reset_style;
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = label,
            } }) catch |err| {
                debug_trace.logf("mcp", "failed to publish MCP tool progress err={s}", .{@errorName(err)});
                return;
            };
            debug_trace.logf("mcp", "queued MCP tool progress turn_id={d}", .{lifecycle_id.turn_id});
        }

        pub fn onToolProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = text,
            } }) catch |err| {
                debug_trace.logf("subagent", "failed to publish subagent progress err={s}", .{@errorName(err)});
            };
        }

        /// Shows a row a running tool call adds for a call of its own
        /// (`tool_runtime` `nested_tool_lifecycle`).
        pub fn pushNestedToolLifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_worker_runtime.Runtime(App).pushToolLifecycle(appOf(agent), agent, event);
        }

        /// Keeps the row of a call made through `fx mcp call` in the
        /// agent's session, so a resume shows it again
        /// (`tool_runtime.ToolLifecyclePublisher`).
        pub fn saveNestedBridgeCall(ctx: *anyopaque, record: types.BridgeCallRecord) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).saveBridgeCall(agent, record);
        }

        fn renderSubagentStatusLine(ctx: *anyopaque, buf: []u8, status: types.SubagentStatus) []const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const show_context = if (comptime @hasField(App, "statusline_context")) app.statusline_context else false;
            const show_session = if (comptime @hasField(App, "statusline_session")) app.statusline_session else false;
            var items: ui_render.StatuslineItems = .{
                .context_used = if (show_context) status.input_tokens else 0,
                .context_total = if (show_context) status.context_window else null,
                .session_title = if (show_session) status.session_title else null,
            };
            if (comptime @hasField(App, "workspace_identity")) {
                if (app.workspace_identity.enabled) {
                    const identity = app.workspace_identity.snapshot();
                    items.workspace_label = identity.workspace_label;
                    items.git_branch = identity.git_branch;
                }
            }
            // Under the provider of the agent whose subagent this is.
            const caps = if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf"))
                app.resolvedModelCapabilitiesOf(agent, status.model)
            else
                model_capabilities.resolveForApp(App, app, status.model);
            return ui_render.buildSessionStatusLine(
                status.model,
                status.effort,
                caps.supports_reasoning,
                items,
                ui_render.subagent_status_width,
                buf,
            );
        }

        /// Renders a subagent's status line for the agent whose subagent it is.
        pub fn subagentStatusRenderer(agent: *AppAgent) types.SubagentStatusRenderer {
            return .{ .ctx = agent, .render_fn = renderSubagentStatusLine };
        }

        pub fn onWebSearchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (messageReads(agent) != null) return tui_messages.webSearchProgress(call_id, progress);
            if (messageReads(agent) != null) tui_messages.testSourceProgress(call_id, "engine");
            app_worker_runtime.Runtime(App).pushWebSearchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onWebFetchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebFetchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (messageReads(agent) != null) return tui_messages.webFetchProgress(call_id, progress);
            if (messageReads(agent) != null) tui_messages.testSourceProgress(call_id, "engine");
            app_worker_runtime.Runtime(App).pushWebFetchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            agentReportInnerToolUsage(ctx, tool_name, usage);
        }

        fn agentAppendRuntimeContext(ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.appendRuntimeContextMessage(agent, arena, model, messages);
        }

        fn cooperativeTransportPulse(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.cooperativeTransportPulse(agent);
        }

        fn agentFinalizeTurn(ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (comptime shows_messages) if (messageReads(agent) != null) {
                tui_messages.endTurn(outcome, disposition, agent.worker.turn_cancel_requested.load(.seq_cst));
            };
            try agent.worker.pushTurnFinished(std.heap.c_allocator, .{
                .turn_id = turn_id,
                .outcome = outcome,
                .disposition = disposition,
            });
        }

        /// While the hand-off holds a report or message for this agent, waits on
        /// the worker's condition until the main loop has given it to the
        /// worker, at most `bound_ms` in all. Holds no lock between the peek
        /// and the wait.
        fn agentWaitForHandoffMail(ctx: *anyopaque, turn_id: u64, bound_ms: i64) agent_runtime.AgentRuntimeDeps.HandoffMailWait {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const io = io_mod.getIo();
            const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(bound_ms) });
            var waited = false;
            while (app_agents_runtime.Runtime(App).handoffMailWaiting(app, agent)) {
                if (!std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, until)) return .timed_out;
                waited = true;
                switch (agent.worker.waitForJoinedMail(turn_id, .{ .deadline = until })) {
                    .joined => return .joined,
                    .behind => return .delivered,
                    .closed => return .closed,
                    .interrupted => return .interrupted,
                    .timed_out => return .timed_out,
                    .woken => {},
                }
            }
            return if (waited) .delivered else .none;
        }

        fn agentTakeSteeringBoundary(
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            turn_id: u64,
            kind: worker_runtime.SteeringBoundaryKind,
        ) !worker_runtime.SteeringBoundaryResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const result = try agent.worker.takeSteeringBoundary(
                std.heap.c_allocator,
                turn_id,
                kind,
            );
            return switch (result) {
                .continue_turn => |owned| .{
                    .continue_turn = try copyOwnedSteering(arena, owned),
                },
                .none => .none,
                .handoff => .handoff,
                .interrupt => .interrupt,
            };
        }

        fn copyOwnedSteering(arena: std.mem.Allocator, owned: []worker_runtime.SteeringMessage) ![]worker_runtime.SteeringMessage {
            if (owned.len == 0) return &.{};
            defer worker_runtime.freeSteeringMessages(std.heap.c_allocator, owned);
            const result = try arena.alloc(worker_runtime.SteeringMessage, owned.len);
            for (owned, result) |message, *dest| dest.* = .{ .text = try arena.dupe(u8, message.text), .author = message.author, .input_id = message.input_id };
            return result;
        }

        fn agentAppendStaticContext(ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "appendStaticContextMessage")) {
                try app.appendStaticContextMessage(agent, arena, messages);
            }
        }

        fn agentModelCatalogFailure(ctx: *anyopaque) ?model_catalog.FailureCategory {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "modelCacheFailure")) {
                return app.modelCacheFailure();
            }
            return null;
        }

        fn resolveSubagentModelOverride(ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx.?));
            const app = appOf(agent);
            // Checked before any cached list is read, so a provider whose catalog
            // is not authoritative never rejects an override.
            if (comptime !@hasDecl(App, "providerSet")) return .no_catalog;
            if (!app.providerSet().select(provider_runtime.providerOf(app, agent)).capabilities.authoritative_model_catalog) return .no_catalog;
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                // Wait a moment for a still-loading catalog so early delegation
                // does not skip matching. Cancellation, and a catalog still
                // loading after the wait, pass the override through unchecked,
                // as a failed catalog does.
                _ = app.resolveModelCapabilitiesForRequest(agent, raw_model) catch return .no_catalog;
            }
            if (comptime @hasDecl(App, "snapshotCachedModelIds")) {
                var ids = (try app.snapshotCachedModelIds(alloc)) orelse return .no_catalog;
                defer {
                    for (ids.items) |id| alloc.free(id);
                    ids.deinit(alloc);
                }
                return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
            }
            return .no_catalog;
        }

        fn agentResolveModelCapabilities(ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                const settings = agent.worker.effectiveAgentTurnSettings();
                if (settings.fast_mode or settings.ultrafast_mode) {
                    if (agent.worker.isCancelRequested()) return error.Cancelled;
                    app.ensureModelCache();
                    // A host abort can settle the fetch before queued input reaches the worker.
                    app.cooperativeTransportPulse(agent) catch |err| {
                        debug_trace.logf("gateway", "model catalog transport pulse failed err={s}", .{@errorName(err)});
                        return error.Cancelled;
                    };
                    if (agent.worker.isCancelRequested()) return error.Cancelled;
                }
            }
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                return app.resolveModelCapabilitiesForRequest(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        /// The provider and model a continuing request uses, taken from the
        /// worker's own copy once (`ViewWaits.tla` PickForItsWaitOnly).
        fn agentContinueSelection(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?agent_runtime.CurrentSelection {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            // A test fake may keep no worker copy: it has none to take.
            if (comptime !@hasDecl(@TypeOf(agent.worker), "takeContinueSelection")) return null;
            const selection = agent.worker.takeContinueSelection() orelse return null;
            return .{ .provider = selection.provider, .model = try alloc.dupe(u8, selection.modelText()) };
        }

        fn agentAvailableModelCapabilities(ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        fn agentRequestToolPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestToolPermissionSyncWithAdvertised(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
        }

        fn agentSnapshotRootPermissionMode(ctx: *anyopaque) PermissionMode {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
        }

        fn agentRequestPreparedFileMutationPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestPreparedFileMutationPermissionSyncWithAdvertised(agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names);
        }

        fn agentSnapshotMcpDefinition(ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "snapshotMcpDefinition")) {
                return app.snapshotMcpDefinition(agent, arena, name, known);
            }
            return .unavailable;
        }

        fn agentResolveUnselectedMcpTool(ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveUnselectedMcpTool(agent, arena, name);
        }

        fn agentValidateToolCall(ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.validateToolCall(agent, arena, call);
        }

        fn agentValidateToolCallTexts(ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.validateToolCallTexts(agent, arena, call);
        }

        fn agentCheckToolAvailability(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.checkToolAvailability(agent, arena, call);
        }

        fn agentResolveToolActionDisplayTarget(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveToolActionDisplayTarget(agent, arena, call);
        }

        fn agentResolveCommandPlacement(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveCommandPlacement(agent, arena, call);
        }

        fn agentDescribeToolAction(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, mcp_tool_available: bool) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionWithFacts(agent, arena, call, display_target, mcp_tool_available);
        }

        fn agentDescribeToolActionCompleted(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, mcp_tool_available: bool) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionCompletedWithFacts(agent, arena, call, display_target, mcp_tool_available);
        }

        fn agentDescribeToolActionDenied(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, mcp_tool_available: bool) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionDeniedWithFacts(agent, arena, call, display_target, label, mcp_tool_available);
        }

        fn agentDynamicToolAvailable(ctx: *anyopaque, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.dynamicToolAvailable(agent, name, advertised_dynamic_tool_names);
        }

        fn agentPermissionTargetForCall(ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) !tool_admission.PermissionTarget {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return tool_admission.permissionTargetAnswer(try app.permissionTargetForCallWithAdvertised(agent, arena, call, advertised_dynamic_tool_names));
        }

        fn agentExecuteToolCall(
            ctx: *anyopaque,
            request: agent_runtime.ToolExecutionRequest,
        ) !ToolExecutionResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const reads = messageReads(agent) orelse return app.executeToolCallWithAdvertised(agent, request);
            const message_id = tui_messages.startCall(reads, request.call);
            const result = app.executeToolCallWithAdvertised(agent, request) catch |err| {
                tui_messages.failCall(request.call.name, message_id, err);
                return err;
            };
            var completed = result;
            if (tui_messages.completeCall(request.call, message_id, result)) |deferred| completed.deferred_tool_completion = deferred;
            return completed;
        }

        /// A file edit's completed update for the message shadow, after the
        /// file's hand-off: only a call that `tui_messages.completeCall`
        /// marked reaches it.
        fn agentPublishDeferredToolCompletion(_: *anyopaque, completion: agent_runtime.DeferredToolCompletion) agent_runtime.TransportPublicationOutcome {
            return tui_messages.publishDeferredCompletion(completion);
        }

        fn agentRecordToolCallRejected(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            display_output: ?[]const u8,
            command_result_json: ?[]const u8,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (messageReads(agent)) |reads| tui_messages.finishUnrunCall(reads, .rejected, call, model_output, display_output, command_result_json);
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .rejected,
                .started_at_ms = io_mod.milliTimestamp(),
                .call_id = call.id,
            });
        }

        fn agentRecordToolCallFailed(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            display_output: ?[]const u8,
            command_result_json: ?[]const u8,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (messageReads(agent)) |reads| tui_messages.finishUnrunCall(reads, .failed, call, model_output, display_output, command_result_json);
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .tool_failed,
                .started_at_ms = io_mod.milliTimestamp(),
                .call_id = call.id,
            });
        }

        fn agentPublishCommittedFileHandoff(
            ctx: *anyopaque,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondaryPublicationReport {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (messageReads(agent) != null) if (handoff.full_view) |view| {
                tui_messages.keepCommittedDiff(view.lifecycle_id, handoff.tracker.raw_path, handoff.display_source_path, handoff.tracker.previous_content, view.after_content);
            };
            return .{
                // The main agent's diff block is drawn from its turn's messages (`tui_tool_reader.zig`).
                .diff = if (messageReads(agent) != null and handoff.full_view != null) .published else publishCommittedDiff(app, agent, handoff),
                .tracker = publishCommittedTracker(app, agent, handoff),
            };
        }

        fn publishCommittedDiff(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            const payload = preparedDiffPayload(
                std.heap.c_allocator,
                handoff,
            ) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file diff projection failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            app_worker_runtime.Runtime(App).pushDiffBlock(app, agent, payload) catch |err| {
                diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
                debug_trace.logf(
                    "tool",
                    "committed file diff publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn publishCommittedTracker(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            if (comptime !agents.hasAgentField(App, "change_tracker")) return .skipped;

            const path = app.alloc.dupe(u8, handoff.tracker.raw_path) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file tracker path clone failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            const previous_content = if (handoff.tracker.previous_content) |content|
                app.alloc.dupe(u8, content) catch |err| {
                    app.alloc.free(path);
                    debug_trace.logf(
                        "tool",
                        "committed file tracker preimage clone failed err={s}",
                        .{@errorName(err)},
                    );
                    return .failed;
                }
            else
                null;
            agent.change_tracker.pushOperation(app.alloc, .{
                .kind = switch (handoff.tracker.kind) {
                    .write => change_tracker_mod.OperationKind.write,
                    .edit => change_tracker_mod.OperationKind.edit,
                },
                .path = path,
                .previous_content = previous_content,
                .timestamp_ms = handoff.tracker.committed_at_ms,
            }) catch |err| {
                app.alloc.free(path);
                if (previous_content) |content| app.alloc.free(content);
                debug_trace.logf(
                    "tool",
                    "committed file tracker publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn agentPropagateHistoryTurn(ctx: *anyopaque, turn: HistoryTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateHistoryTurn(app, agent, turn, agent.session.max_history_turns);
        }

        fn beginCompactionActivity(ctx: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (messageReads(agent)) |reads| tui_messages.beginCompaction(reads);
            return agent.worker.beginCompactionActivity(origin, turn_id);
        }

        fn runCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (messageReads(agent) != null) tui_messages.runCompaction(stage);
            agent.worker.runCompactionActivity(id, stage);
        }

        fn askedCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.askedCompactionActivity(id);
        }

        fn writtenCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, percent: u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.writtenCompactionActivity(id, percent);
        }

        fn settleCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (messageReads(agent) != null) tui_messages.settleCompaction(feedback);
            agent.worker.settleCompactionActivity(id, feedback);
            if (feedback.outcome == .succeeded) pushCompactionDoneNotice(agent, id);
        }

        /// Leaves `Context compacted (2m10s)` in the transcript once the
        /// compaction `id` has succeeded, with the time its row showed last.
        fn pushCompactionDoneNotice(agent: *AppAgent, id: compaction_activity.OperationId) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) return;
            const op = agent.worker.compactionActivitySnapshot().operation orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_operation", .{});
                return;
            };
            if (op.id != id) {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=superseded", .{});
                return;
            }
            var buf: [64]u8 = undefined;
            const body = activity_status.compactionDoneNotice(&buf, op) orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_line", .{});
                return;
            };
            // No topic, so the line reads `✓ Context compacted (2m10s)`.
            app_worker_runtime.Runtime(App).pushSemanticNotice(appOf(agent), agent, .{
                .topic = "",
                .tone = .success,
                .body = body,
            }) catch |err| debug_trace.logf("compaction", "event=compaction_notice_dropped reason={t}", .{err});
        }

        fn agentCommitContextCompaction(
            ctx: *anyopaque,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                // The bridge's context is the agent, as for every other
                // worker bridge callback.
                try agent.worker.publishContextCompaction(std.heap.c_allocator, .{
                    .summary = summary,
                    .active_prefix = active_prefix,
                    .retained_from = retained_from,
                    .max_history_turns = agent.session.max_history_turns,
                }, @ptrCast(agent), workerBridgeContextCompaction);
                return;
            }
            try app_worker_runtime.Runtime(App).commitContextCompaction(
                agent,
                summary,
                active_prefix,
                retained_from,
                agent.session.max_history_turns,
            );
        }

        fn agentAppendTurnPiece(ctx: *anyopaque, progress: agent_runtime.TurnProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).appendTurnPiece(agent, progress);
        }

        fn agentSaveJsHostTurnPiece(ctx: *anyopaque, progress: agent_runtime.TurnProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).saveJsHostTurnPiece(appOf(agent), agent, progress);
        }

        fn agentSaveRecoveryRecord(ctx: *anyopaque, record: types.RecoveryRecordWrite) anyerror!bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return app_session_runtime.Runtime(App).saveRecoveryRecord(agent, record);
        }

        fn agentMarkTurnYielded(ctx: *anyopaque) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).markTurnYielded(agent);
        }

        fn agentHoldForRestart(ctx: *anyopaque) agent_runtime.AgentRuntimeDeps.RestartHoldEnd {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.holdForRestart();
        }

        fn agentRecordUsage(ctx: *anyopaque, usage: types.Usage) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).recordUsage(agent, usage);
        }

        fn agentSavePromptImages(ctx: *anyopaque, alloc: std.mem.Allocator, images: []types.ImageAttachment) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).savePromptImages(agent, alloc, images);
        }

        fn agentStartWorkspaceCapture(ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).startWorkspaceCapture(appOf(agent), agent, fresh, step);
        }

        fn agentReachWorkspace(ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).reachWorkspace(appOf(agent), agent, dir, tool_name);
        }

        fn agentPropagateGrant(ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateGrant(app, agent, tool_name, target_path, shell_epoch);
        }

        /// Whether this app can show its turns as protocol messages
        /// (`tui_messages.zig`): the TUI's own app.
        const shows_messages = blk: {
            if (!@hasField(App, "main_agent") or !@hasDecl(App, "toolRegistry")) break :blk false;
            if (!@hasField(AppAgent, "session")) break :blk false;
            break :blk @hasField(@FieldType(AppAgent, "session"), "agent");
        };

        /// The reads for the main agent's turn messages, or null when the
        /// build makes none (libfx, unit tests) or `agent` is another agent.
        fn messageReads(agent: *AppAgent) ?tui_messages.Reads {
            if (comptime !shows_messages) return null;
            if (!tui_messages.enabled()) return null;
            if (agent != &appOf(agent).main_agent) return null;
            return .{
                .context = agent,
                .tool_registry = messageToolRegistry,
                .mcp_tool = messageMcpTool,
                .history = messageHistory,
                .draw = .{ .ctx = agent, .text = messagePushReplyText, .semantic = semanticPresentationSink(agent) },
                .served = if (comptime @hasField(App, "session_leader")) appOf(agent).session_leader.servedSession() else null,
                .session_id = messageSessionId,
                .command_running = messageCommandRunning,
                .cards = .{
                    .ctx = agent,
                    .lifecycle = messageCardLifecycle,
                    .command_output = messageCardOutput,
                    .command_output_complete = messageCardOutputComplete,
                    .mcp_progress = messageCardMcpProgress,
                    .web_fetch_progress = messageCardWebFetchProgress,
                    .web_search_progress = messageCardWebSearchProgress,
                    .diff_block = messageCardDiff,
                    .words = .{
                        .ctx = agent,
                        .describe_active = agentDescribeToolAction,
                        .describe_completed = agentDescribeToolActionCompleted,
                        .describe_denied = agentDescribeToolActionDenied,
                        .subagent_status_renderer = subagentStatusRenderer(agent),
                        .diff_marker_styles = .{
                            .added = ui_render.diff_added_marker_style,
                            .removed = ui_render.diff_removed_marker_style,
                        },
                    },
                    .registry = appOf(agent).toolRegistry(agent),
                },
            };
        }

        // The main agent's tool cards, which the message reader draws in
        // place of the engine's own pushes (`tui_tool_reader.zig`).
        fn messageCardLifecycle(context: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            tui_messages.testSource(event, "messages");
            try app_worker_runtime.Runtime(App).pushToolLifecycle(appOf(agent), agent, event);
        }

        /// A chunk of a command's output; dropped once the worker is cancelled, as the engine's own push drops it.
        fn messageCardOutput(context: *anyopaque, id: types.ToolLifecycleId, stream: command_output_content.Stream, bytes: []const u8) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            try app_worker_runtime.Runtime(App).pushCommandOutput(appOf(agent), agent, id, stream, bytes);
        }

        fn messageCardOutputComplete(context: *anyopaque, id: types.ToolLifecycleId) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            try app_worker_runtime.Runtime(App).pushEvent(appOf(agent), agent, .{ .command_output_complete = id });
        }

        fn messageCardMcpProgress(context: *anyopaque, id: types.ToolLifecycleId, text: []const u8) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            var label_buf: [512]u8 = undefined;
            const label = std.mem.print(
                &label_buf,
                "{s}● {s}{s}",
                .{ ui_render.bold_style, text, reset_style },
            ) catch ui_render.bold_style ++ "● MCP progress" ++ reset_style;
            const event: types.ToolLifecycleEvent = .{ .progress = .{ .id = id, .text = label } };
            tui_messages.testSource(event, "messages");
            try app_worker_runtime.Runtime(App).pushToolLifecycle(appOf(agent), agent, event);
        }

        /// An edit's file change, formatted as the TUI's diff block with the TUI's own
        /// styles: its preview, and the review rows Ctrl+O shows.
        fn messageCardDiff(context: *anyopaque, id: types.ToolLifecycleId, change: @import("tui_tool_reader.zig").FileChangeView) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            const c_alloc = std.heap.c_allocator;
            const styles: diff_mod.FormatStyles = .{
                .added_fg = ui_render.diff_added_style,
                .removed_fg = ui_render.diff_removed_style,
                .context_fg = ui_render.dim_style,
                .added_marker_fg = ui_render.diff_added_marker_style,
                .removed_marker_fg = ui_render.diff_removed_marker_style,
                .reset = ui_render.reset_style,
            };
            var arena_state = std.heap.ArenaAllocator.init(c_alloc);
            defer arena_state.deinit();
            const preview = try diff_mod.formatFileChangePreview(c_alloc, try @import("tui_tool_reader.zig").fileChangePreview(arena_state.allocator(), change), styles);
            errdefer c_alloc.free(preview);
            const content = try diff_mod.formatFileChangeReviewLines(c_alloc, change.review, styles);
            errdefer c_alloc.free(content);
            const call_id = try c_alloc.dupe(u8, id.call_id);
            errdefer c_alloc.free(call_id);
            tui_messages.testSourceDiff(id.call_id, "messages");
            try app_worker_runtime.Runtime(App).pushDiffBlock(appOf(agent), agent, .{
                .preview = preview,
                .additions = std.math.cast(u32, change.additions) orelse return error.DiffStatOverflow,
                .deletions = std.math.cast(u32, change.deletions) orelse return error.DiffStatOverflow,
                .full = .{ .content = content, .lifecycle_id = .{ .turn_id = id.turn_id, .call_id = call_id } },
            });
        }

        fn messageCardWebFetchProgress(context: *anyopaque, id: types.ToolLifecycleId, progress: types.WebFetchProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            tui_messages.testSource(.{ .progress = .{ .id = id, .text = "" } }, "messages");
            try app_worker_runtime.Runtime(App).pushWebFetchProgress(appOf(agent), agent, id.call_id, progress);
        }

        fn messageCardWebSearchProgress(context: *anyopaque, id: types.ToolLifecycleId, progress: types.WebSearchProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            tui_messages.testSource(.{ .progress = .{ .id = id, .text = "" } }, "messages");
            try app_worker_runtime.Runtime(App).pushWebSearchProgress(appOf(agent), agent, id.call_id, progress);
        }

        /// Whether the main agent's managed executions still run `call_id`'s command, for its
        /// commands' output, which goes to the agent (`onCommandOutputChunk`).
        fn messageCommandRunning(context: *anyopaque, call_id: []const u8) bool {
            if (comptime !agents.hasAgentField(App, "managed_executions")) return false;
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            return agent.managed_executions.commandRunningForOutputContext(@ptrCast(agent), call_id);
        }

        /// The id of the main agent's saved session, lent for the call.
        fn messageSessionId(context: *anyopaque) ?[]const u8 {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            const v2 = agent.session_persistence.v2 orelse return null;
            return v2.id();
        }

        /// The main agent's prompt from the person, which starts its turn, for the joiners of its
        /// served session (`tui_messages.announcePrompt`). Another agent's mail is not announced,
        /// as fx acp announces only a client's prompt.
        pub fn announcePrompt(agent: *AppAgent, author: types.MessageAuthor, text: []const u8, images: []const types.ImageAttachment) void {
            if (author != .user) return;
            const reads = messageReads(agent) orelse return;
            tui_messages.announcePrompt(reads, text, images);
        }

        /// Whether `agent`'s reply is drawn from its turn's messages, not by
        /// its engine's render path: the main agent's is. A subagent's reply
        /// stays on its own worker path.
        pub fn readsReplyFromMessages(agent: *AppAgent) bool {
            return messageReads(agent) != null;
        }

        /// The reply's rendered text, which the reader sends where the engine's render path did.
        fn messagePushReplyText(context: *anyopaque, text: []const u8) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            try app_worker_runtime.Runtime(App).pushText(appOf(agent), agent, text);
        }

        fn messageToolRegistry(context: *anyopaque) @import("../../libfx/lib.zig").tool_dispatch.Registry {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            return appOf(agent).toolRegistry(agent);
        }

        fn messageMcpTool(context: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8) ?types.McpToolName {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            return app_session_runtime.Runtime(App).liveMcpToolName(appOf(agent), agent, arena, name, arguments_json) catch null;
        }

        fn messageHistory(context: *anyopaque) []const types.HistoryTurn {
            const agent: *AppAgent = @ptrCast(@alignCast(context));
            return agent.session.agent.history.items;
        }

        /// The TUI's one sink for the agent loop's events. Each event is lent
        /// for the call, so the worker queue takes a copy, and the screen
        /// thread shows the queue in the loop's order
        /// (`tests/tla/agent_runtime/TurnEvents.tla` InOrder, MemorySafe).
        fn agentEmit(ctx: *anyopaque, event: agent_runtime.TurnEvent) !void {
            if (messageReads(@ptrCast(@alignCast(ctx)))) |reads| tui_messages.emit(reads, event);
            switch (event) {
                .worker => |worker| try agentPushEvent(ctx, worker),
                .text => |emission| try agentPushText(ctx, emission),
                // The TUI doesn't show the model's reasoning as it streams.
                .reasoning_delta => {},
                // The TUI shows a turn's failure text as it shows any notice.
                .notice, .turn_failure_notice => |notice| if (notice.semantic) |semantic| {
                    try agentPushInteractiveNotice(ctx, semantic);
                } else if (notice.plain) |text| {
                    try agentPushSystemNotice(ctx, text);
                },
                .hook_notice => |notice| try agentPushHookNotice(ctx, notice.tone, notice.text),
                .context_notice => |text| try agentPushContextNotice(ctx, text),
                .session_notice => |notice| try agentPushSessionNotice(ctx, notice.topic, notice.text),
                .http_error => |failure| try agentPushHttpError(ctx, failure.status, failure.detail, failure.credential_source),
            }
        }

        /// Copies a lent worker event into the queue. A finished prompt's copy
        /// also takes the prompt's active snapshots, so the screen thread
        /// can still read them.
        fn agentPushEvent(ctx: *anyopaque, event: WorkerEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // The main agent's cards and its commands' output ends come from its turn's
            // messages (`tui_tool_reader.zig`); a turn's end is no message, so it stays.
            if (messageReads(agent) != null) switch (event) {
                .tool_lifecycle => |lifecycle| if (lifecycle != .turn_finished) return,
                .command_output_complete => return,
                else => {},
            };
            // A main-agent card event past this point is the engine's own; the test file says so.
            if (event == .tool_lifecycle and messageReads(agent) != null) tui_messages.testSource(event.tool_lifecycle, "engine");
            if (event == .finish_prompt) {
                var finished = event.finish_prompt;
                // The turn's end capture runs here, on the agent's worker,
                // before the finished prompt reaches the UI that commits it,
                // and the prompt carries the turn's token so that commit
                // writes only this turn's captures, however late (D98).
                if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported) {
                    if (app_session_runtime.Runtime(App).endWorkspaceCapture(app, agent)) |token| finished.capture_turn = @backingInt(token);
                }
                if (comptime @hasDecl(@TypeOf(agent.worker), "handoffActivePromptSnapshots")) {
                    finished.snapshot_file_ownership =
                        try agent.worker.handoffActivePromptSnapshots(std.heap.c_allocator);
                    // The queue's copy retains the snapshots; release the handoff's own.
                    defer if (finished.snapshot_file_ownership) |ownership| ownership.release();
                    return app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .finish_prompt = finished });
                }
                return app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .finish_prompt = finished });
            }
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, event);
        }

        fn agentPushText(ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            switch (emission) {
                .assistant_started => try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .attempt_start,
                }),
                .assistant_source => {},
                // The main agent's reply comes from its messages; the engine renders only a subagent's.
                .assistant_rendered => |text| if (!readsReplyFromMessages(agent)) {
                    try app_worker_runtime.Runtime(App).pushText(app, agent, text);
                },
                .staged_source => |text| if (messageReads(agent)) |reads| tui_messages.stagedSource(reads, text),
                .staged_dropped => if (messageReads(agent)) |reads| tui_messages.stagedDropped(reads),
                // pushEvent copies the payload into the queue's ownership.
                .assistant_restarted => |text| try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .{ .attempt_restart = @constCast(text) },
                }),
                // The same text, marked once it shows, so the main screen
                // draws the turn's later calls below it.
                .operational, .turn_failure, .saved_reply => |text| {
                    try app_worker_runtime.Runtime(App).pushText(app, agent, text);
                    try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                        .assistant_presentation = .operational_text_shown,
                    });
                },
            }
        }

        fn agentPushTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushTable(app, agent, table);
            var owned = table;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushCodeBlock(app, agent, block);
            var owned = block;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushThematicRule(app, agent);
        }

        fn agentPushAssistantTail(ctx: *anyopaque, alloc: std.mem.Allocator, events: []assistant_presentation.Event) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushAssistantTail(app, agent, events);
            assistant_presentation.freeEventSlice(alloc, events);
        }

        fn agentPushSystemNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "",
                .tone = .neutral,
                .body = text,
            });
        }

        fn agentPushHookNotice(ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // The hook's text is escaped where the notice is built (user_hooks.zig), so it is safe to draw here (R4.6).
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "hooks",
                .tone = switch (tone) {
                    .neutral => .neutral,
                    .warning => .warning,
                },
                .body = text,
            });
        }

        fn agentPushInteractiveNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, notice);
        }

        fn agentPushContextNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            const body = try types.renderContextNoticeBody(std.heap.c_allocator, text);
            defer std.heap.c_allocator.free(body);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "context",
                .tone = .warning,
                .body = body,
                .visibility = .full_only,
            });
        }

        fn agentPushSessionNotice(ctx: *anyopaque, topic: []const u8, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = topic,
                .tone = .neutral,
                .body = text,
            });
        }

        fn agentSaveRouteRecoveryStatus(ctx: *anyopaque, status: route_recovery_status.RouteRecoveryStatus) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).saveModelRecovery(agent, status);
        }

        fn agentRestoreFailedPrompt(ctx: *anyopaque, prompt: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // pushEvent copies the payload into the queue's ownership.
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .restore_failed_prompt = @constCast(prompt) });
        }

        fn agentWithdrawAcceptedInput(ctx: *anyopaque, input_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).withdrawAcceptedInput(agent, input_id);
        }

        fn agentPushHttpError(ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
            const message = if (auth_failure) |failure|
                try failure.renderText(std.heap.c_allocator)
            else
                try gateway_error_format.formatHttpErrorMessage(std.heap.c_allocator, status, detail);
            defer std.heap.c_allocator.free(message);
            // A subagent's parent is told why its turn failed. This runs on
            // the subagent's worker before its turn finishes, and the slot
            // thread reads it only after the main loop ends the run.
            if (comptime agents.hasAgentField(App, "child_run")) {
                if (agent.child_run) |*run| if (run.turn) |turn| {
                    const masked = try execution_memory.maskTextForDisplay(std.heap.c_allocator, message);
                    defer std.heap.c_allocator.free(masked);
                    turn.setFailureDiagnostic("provider_http_error", masked);
                };
            }
            const label = if (auth_failure) |failure|
                try std.heap.c_allocator.print(
                    "⚠ {s} · {s}",
                    .{
                        message,
                        switch (failure.source) {
                            .fx_login => "Run /login to repair this source.",
                            .chatgpt_subscription => "Reconnect Codex through /login to repair this source.",
                            .grok_subscription => "Reconnect Grok through /login to repair this source.",
                            .google_subscription => "Reconnect Google through /login to repair this source.",
                            .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key => "Run /provider to repair this source.",
                            .host_managed => credentials.host_managed_auth_message,
                            .configured => "Check the connection's auth in ~/.fx/settings.json.",
                        },
                    },
                )
            else
                try std.heap.c_allocator.print("⚠ {s}", .{message});
            defer std.heap.c_allocator.free(label);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .api_status_text = label });
        }

        /// Asks what to do when the account is out of credits. Esc on the
        /// picker cancels.
        fn agentAskOutOfCredits(ctx: *anyopaque) !agent_runtime.OutOfCreditsChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const entry = types.QuestionBatchEntry{
                .question = "Out of credits. What should fx do?",
                .options = &out_of_credits_options,
            };
            const answers = try agent.worker.requestRouteRecoveryAnswerBlocking(std.heap.c_allocator, &.{entry});
            defer if (answers) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (answers) |owned| (if (owned.len > 0) owned[0] else "") else "";
            return outOfCreditsChoice(&agent.worker, label);
        }

        fn agentStoredSignInResumed(ctx: *anyopaque) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.markBeganWork();
        }

        /// Asks what to do when a provider's daily limit is reached. Esc on
        /// the picker cancels.
        fn agentAskDailyLimit(
            ctx: *anyopaque,
            model: []const u8,
            offer_api_key: bool,
        ) !agent_runtime.DailyLimitChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const switch_label = "Switch to another model";
            const api_key_label = "Use a Gemini API key";
            const cancel_label = "Cancel this turn";
            var options_buf: [3]types.QuestionOption = undefined;
            var option_count: usize = 0;
            options_buf[option_count] = .{
                .label = switch_label,
                .description = "Open the model picker with your message back in the composer.",
            };
            option_count += 1;
            if (offer_api_key) {
                options_buf[option_count] = .{
                    .label = api_key_label,
                    .description = "Enter a Gemini API key in /provider google api-key with your message kept in the composer.",
                };
                option_count += 1;
            }
            options_buf[option_count] = .{
                .label = cancel_label,
                .description = "Stop this request.",
            };
            option_count += 1;
            const question = if (model.len > 0)
                try std.heap.c_allocator.print("Daily limit reached for {s}. What should fx do?", .{model})
            else
                try std.heap.c_allocator.dupe(u8, "Daily limit reached. What should fx do?");
            defer std.heap.c_allocator.free(question);
            const entry = types.QuestionBatchEntry{
                .question = question,
                .options = options_buf[0..option_count],
            };
            const answers = try agent.worker.requestRouteRecoveryAnswerBlocking(std.heap.c_allocator, &.{entry});
            defer if (answers) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (answers) |owned| (if (owned.len > 0) owned[0] else "") else "";
            if (std.mem.eql(u8, label, switch_label)) return .switch_model;
            if (offer_api_key and std.mem.eql(u8, label, api_key_label)) return .use_api_key;
            return .cancel;
        }

        fn agentFormatToolExecutionError(ctx: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.formatToolExecutionErrorForAgent(arena, tool_name, err);
        }

        fn agentReportUsage(ctx: *anyopaque, usage: types.Usage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (usage.input_tokens) |input| agents.storeTotal(&agent.total_input_tokens, input);
            if (usage.output_tokens) |output| agents.storeTotal(&agent.total_output_tokens, output);
        }

        fn agentReportInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            if (!std.mem.eql(u8, tool_name, "web_search") and
                !tool_presentation.isProviderSearchAlias(tool_name)) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agents.addTotal(&agent.total_web_search_requests, @as(u64, usage.web_search_requests));
        }

        fn workerBridgeWriteUserPrompt(ctx: *anyopaque, prompt: types.UserTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeUserPromptCard(agent, prompt);
        }

        fn workerBridgeWriteUserPromptWithSkillBindings(
            ctx: *anyopaque,
            prompt: types.UserTurn,
            skill_bindings: []const worker_runtime.SkillBinding,
            skill_display_spans: []const worker_runtime.SkillDisplaySpan,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeUserPromptCardWithSkillBindings")) {
                try app.writeUserPromptCardWithSkillBindings(agent, prompt, skill_bindings, skill_display_spans);
            } else {
                try app.writeUserPromptCard(agent, prompt);
            }
        }

        fn workerBridgeAppendText(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.pacer.enqueue(app.alloc, text);
        }

        fn workerBridgeAppendTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = table;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantTable")) {
                try app.appendAssistantTable(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = block;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantCodeBlock")) {
                try app.appendAssistantCodeBlock(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            if (comptime @hasDecl(App, "appendAssistantThematicRule")) {
                try app.appendAssistantThematicRule();
            }
        }

        /// The tail goes to the screen's transcript; its id is the pacer's tail.
        fn workerBridgeAppendAssistantTail(ctx: *anyopaque, events: []assistant_presentation.Event) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (events.len == 0 and !app.pacer.hasPendingText() and !app.pacer.hasTail()) {
                assistant_presentation.freeEventSlice(std.heap.c_allocator, events);
                app.shell.clearAssistantTail(app.alloc);
                return;
            }
            const id = app.shell.stageAssistantTail(std.heap.c_allocator, events);
            try app.pacer.setTailAt(app.alloc, id, io_mod.nanoTimestamp());
        }

        fn workerBridgeDrainAssistantText(ctx: *anyopaque) !app_worker_runtime.AssistantTextDrainResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (!pacerPausedByPrompt(app, agent) and app.pacer.hasPending()) {
                return .blocked;
            }
            try app.pacer.flushPresentationAtBoundary(
                app.alloc,
                io_mod.nanoTimestamp(),
                app.pacerCallbacks(),
            );
            return .drained;
        }

        fn workerBridgeHoldModelCall(ctx: *anyopaque, record: types.ModelCallRecord) !bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(app.pacer), "holdModelCall")) {
                return app.pacer.holdModelCall(app.alloc, record);
            }
            return false;
        }

        fn workerBridgeOpenModelPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                provider_runtime.supported(App) and
                @hasDecl(App, "modelCompletions"))
            {
                // A card's picker owns the borrowed composer while a draft is
                // stashed; seeding the inline "/model " flow there would
                // overwrite its query or the effort and fast stages. A Ctrl+P
                // picker already picks main's model for main's own worker.
                const InputRuntime = @TypeOf(app.input_runtime);
                if (comptime @hasField(InputRuntime, "model_picker_draft")) {
                    if (app.input_runtime.card_model_picker_draft != null) return;
                    if (app.input_runtime.model_picker_draft != null and agent.role != .subagent) return;
                }
                // A picker this agent's own worker opened changes that agent's
                // model, so the choice reaches the subagent that waits, not
                // the one on screen (`tests/tla/subagent/ViewWaits.tla`
                // ActionReachesOwner). A Ctrl+P picker gives its draft back
                // first, as it does for a card's "Change model".
                if (comptime @hasField(App, "model_choice_target")) {
                    if (agent.role == .subagent) {
                        return input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(app, agent, "worker_model_picker");
                    }
                }
                // The picker borrows the composer as its query box; the
                // person's draft goes back when the pick or the close is done.
                input_completion_runtime.CompletionRuntime(App).closeComposerMenusForPicker(app, "worker_model_picker");
                app.input_runtime.stashModelPickerDraft();
                try input_completion_runtime.CompletionRuntime(App).openCurrentModelPicker(app);
            }
        }

        fn workerBridgeOpenGoogleApiKeyPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                @hasField(App, "auth") and
                provider_picker_runtime.supported(App))
            {
                const reason = "worker_google_api_key_prompt";
                const InputRuntime = @TypeOf(app.input_runtime);
                if (comptime @hasField(InputRuntime, "model_picker_draft")) {
                    if (app.input_runtime.card_model_picker_draft != null) return;
                    // Main's own Ctrl+P picker already serves main's worker.
                    if (app.input_runtime.model_picker_draft != null and agent.role != .subagent) return;
                }
                input_completion_runtime.CompletionRuntime(App).closeComposerMenusForPicker(app, reason);
                // A hidden subagent's prompt takes the composer, so a Ctrl+P
                // flow gives its draft back once its query is cleared above,
                // as `openModelPickerForAgent` does.
                _ = app_commands.Handlers(App).giveBackShortcutModelPickerDraft(app, reason);
                try provider_picker_runtime.Runtime(App).openGoogleApiKeyPrompt(app);
            }
        }

        fn workerBridgeSemanticNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        fn workerBridgeCredentialRefreshed(
            ctx: *anyopaque,
            credential: credentials.Credential,
        ) !void {
            if (comptime !@hasField(App, "auth")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var owned = try credential.clone(app.alloc);
            defer owned.deinit(app.alloc);
            if (app.auth.preparedCredentialChange(owned) == .authority) {
                return error.CredentialAuthorityChanged;
            }
            _ = app.auth.adoptPreparedCredential(app.alloc, &owned);
        }

        fn workerBridgeCommandOutput(
            ctx: *anyopaque,
            lifecycle_id: ?types.ToolLifecycleId,
            stream: command_output_content.Stream,
            text: []const u8,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeCommandOutputChunkForLifecycle")) {
                try app.writeCommandOutputChunkForLifecycle(lifecycle_id, stream, text, true);
                return;
            }
            try app.writeCommandOutputChunk(stream, text, true);
        }

        fn workerBridgeCommandOutputComplete(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "flushCommandOutputSummaryForLifecycle")) {
                try app.flushCommandOutputSummaryForLifecycle(lifecycle_id, true);
                return;
            }
            try app.flushCommandOutputSummary(true);
        }

        fn workerBridgeDiffBlock(ctx: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.registerAndEmitDiffBlock(agent, payload);
        }

        fn workerBridgeContextCompaction(ctx: *anyopaque, value: worker_runtime.ContextCompaction) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_session_runtime.Runtime(App).commitContextCompaction(app, agent, value.summary, value.active_prefix, value.retained_from);
        }

        fn workerBridgeAppendHistoryTurn(ctx: *anyopaque, finished: types.FinishedPrompt) !app_worker_runtime.HistoryDelivery {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var presentation = assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished);
            presentation.save_failure = commitFinishedPrompt(app, agent, finished) catch |err| {
                return .{ .commit_failed = err };
            };
            if (app.pacer.hasPendingText() or app.pacer.hasTail()) {
                if (app.pacer.takeDeferredSaveFailure()) |dropped_failure| {
                    app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, dropped_failure, "superseded");
                }
            }
            if (app.pacer.deferFinish(presentation)) return .retained;
            if (comptime @hasDecl(App, "finishPromptPresentation")) {
                switch (app.finishPromptPresentation(presentation)) {
                    .committed => {},
                    .presentation_failed => |err| debug_trace.logf(
                        "worker",
                        "immediate finish presentation failed kind=turn_summary size=1 reason={s}",
                        .{@errorName(err)},
                    ),
                }
            }
            return .{ .settled = .committed };
        }

        fn workerBridgeSessionGrant(ctx: *anyopaque, grant: types.PermissionGrant) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.allowToolForSession(agent, grant.tool_name, grant.target_path, grant.shell_epoch);
        }

        fn workerBridgeErrorText(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        fn commitFinishedPrompt(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) !?anyerror {
            if (comptime @hasDecl(App, "appendFinishedPromptDeferringNotice")) {
                return try app.appendFinishedPromptDeferringNotice(finished);
            }
            if (comptime @hasDecl(App, "appendFinishedPrompt")) {
                try app.appendFinishedPrompt(finished);
                return null;
            }
            return try app_session_runtime.Runtime(App).appendFinishedPromptDeferringNotice(app, agent, finished);
        }
    };
}

const FakeWorker = struct {
    worker_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    events: std.ArrayList(WorkerEvent) = .empty,
    propagated_history_turns: usize = 0,
    propagated_grants: usize = 0,
    active_snapshot_transfers: usize = 0,
    active_turn_id: u64 = 1,
    fail_diff_push: bool = false,
    fail_semantic_push: bool = false,
    fail_command_output_push: bool = false,
    recovery_question: std.ArrayList(u8) = .empty,
    recovery_options: std.ArrayList([]u8) = .empty,
    recovery_reply: []const u8 = "",

    fn deinit(self: *FakeWorker) void {
        for (self.events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        self.events.deinit(std.heap.c_allocator);
        self.recovery_question.deinit(std.heap.c_allocator);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.deinit(std.heap.c_allocator);
    }

    pub fn requestRouteRecoveryAnswerBlocking(
        self: *FakeWorker,
        a: std.mem.Allocator,
        entries: []const types.QuestionBatchEntry,
    ) !?[][]u8 {
        self.recovery_question.clearRetainingCapacity();
        try self.recovery_question.appendSlice(std.heap.c_allocator, entries[0].question);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.clearRetainingCapacity();
        for (entries[0].options) |option| {
            try self.recovery_options.append(std.heap.c_allocator, try std.heap.c_allocator.dupe(u8, option.label));
        }
        const out = try a.alloc([]u8, 1);
        out[0] = try a.dupe(u8, self.recovery_reply);
        return out;
    }

    pub fn markBeganWork(_: *FakeWorker) void {}

    pub fn pushEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        const owned = try worker_runtime.dupeWorkerEvent(alloc, event);
        errdefer worker_runtime.freeWorkerEvent(alloc, owned);
        try self.pushOwnedEvent(alloc, owned);
    }

    pub fn pushOwnedEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        if (self.fail_diff_push) {
            switch (event) {
                .diff_block => return error.TestDiffPublicationFailure,
                else => {},
            }
        }
        if (self.fail_semantic_push) {
            switch (event) {
                .assistant_presentation => |presentation| switch (presentation) {
                    .table, .code_block => return error.TestSemanticPresentationPublicationFailure,
                    .text, .thematic_rule, .attempt_start, .operational_text_shown, .attempt_restart, .assistant_tail => {},
                },
                else => {},
            }
        }
        if (self.fail_command_output_push) {
            switch (event) {
                .command_output => return error.OutOfMemory,
                else => {},
            }
        }
        try self.events.append(alloc, event);
    }

    pub fn pushTurnFinished(self: *FakeWorker, alloc: std.mem.Allocator, event: types.TurnFinished) !void {
        try self.events.append(alloc, .{ .tool_lifecycle = .{
            .turn_finished = event,
        } });
    }

    pub fn propagateHistoryTurn(self: *FakeWorker, alloc: std.mem.Allocator, turn: HistoryTurn, max_history_turns: usize) !void {
        _ = alloc;
        _ = turn;
        _ = max_history_turns;
        self.propagated_history_turns += 1;
    }

    pub fn propagateGrant(self: *FakeWorker, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = alloc;
        _ = tool_name;
        _ = target_path;
        self.propagated_grants += 1;
    }

    pub fn transferActivePromptSnapshots(self: *FakeWorker) void {
        self.active_snapshot_transfers += 1;
    }

    pub fn activeTurnId(self: *FakeWorker) u64 {
        return self.active_turn_id;
    }
};

const FakeSession = struct {
    max_history_turns: usize = 8,
    history_appends: usize = 0,
    agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{},

    pub fn commitCompactedHistory(self: *FakeSession, alloc: std.mem.Allocator, history: []types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurnSlice(alloc, history);
    }

    pub fn unversionedHistoryEnd(_: *FakeSession) usize {
        return 0;
    }

    pub fn prepareHistoryEntry(_: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
        return types.dupeHistoryTurn(alloc, turn);
    }

    pub fn commitPreparedHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurn(alloc, turn);
    }

    fn languageSnapshot(self: *FakeSession) types.ConversationLanguage {
        _ = self;
        return types.ConversationLanguage.default();
    }

    pub fn appendHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !void {
        _ = alloc;
        _ = turn;
        self.history_appends += 1;
    }
};

const FakePacer = struct {
    text: std.ArrayList(u8) = .empty,
    defer_history: bool = false,
    block_drain: bool = false,
    enqueue_count: usize = 0,
    flush_count: usize = 0,
    tail_id: ?u64 = null,

    pub fn hasPending(self: *const FakePacer) bool {
        return self.block_drain;
    }

    pub fn hasPendingText(self: *const FakePacer) bool {
        return self.text.items.len > 0;
    }

    pub fn hasTail(self: *const FakePacer) bool {
        return self.tail_id != null;
    }

    fn deinit(self: *FakePacer, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
    }

    fn enqueue(self: *FakePacer, alloc: std.mem.Allocator, text: []const u8) !void {
        self.enqueue_count += 1;
        try self.text.appendSlice(alloc, text);
    }

    fn dropTail(self: *FakePacer) void {
        self.tail_id = null;
    }

    pub fn setTailAt(self: *FakePacer, alloc: std.mem.Allocator, id: u64, _: i128) !void {
        _ = alloc;
        self.tail_id = id;
    }

    pub fn deferFinish(self: *FakePacer, presentation: assistant_pacer.DeferredPresentation) bool {
        _ = presentation;
        return self.defer_history;
    }

    pub fn takeDeferredSaveFailure(_: *FakePacer) ?anyerror {
        return null;
    }

    pub fn flushPresentationAtBoundary(
        self: *FakePacer,
        alloc: std.mem.Allocator,
        now_ns: i128,
        callbacks: anytype,
    ) !void {
        _ = alloc;
        _ = now_ns;
        _ = callbacks;
        self.flush_count += 1;
        self.text.clearRetainingCapacity();
    }
};

const FakeShell = struct {
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    render_requests: render_request.RenderRequestState = .{},
    lifecycle: transcript_runtime.TranscriptRuntime = .{},
    preserved_anchor_apply_count: usize = 0,

    fn stageAssistantTail(_: *FakeShell, alloc: std.mem.Allocator, events: []assistant_presentation.Event) u64 {
        assistant_presentation.freeEventSlice(alloc, events);
        return 0;
    }

    pub fn clearAssistantTail(_: *FakeShell, _: std.mem.Allocator) void {}

    pub fn replaceableEntryId(self: *FakeShell) ?u32 {
        _ = self;
        return null;
    }

    pub fn setRawEntryClass(self: *FakeShell, entry_id: u32, class: transcript_runtime.RawEntryClass) bool {
        _ = entry_id;
        self.last_class = class;
        return true;
    }

    pub fn applyToolLifecycle(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        return self.lifecycle.applyToolLifecycle(alloc, event);
    }

    pub fn applyToolLifecyclePreservingNormalBufferAnchor(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        self.preserved_anchor_apply_count += 1;
        return self.lifecycle.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
    }

    pub fn finishLifecycleBatch(
        self: *FakeShell,
        alloc: std.mem.Allocator,
    ) !void {
        return self.lifecycle.finishLifecycleBatch(alloc);
    }

    pub fn activityProjection(
        self: *const FakeShell,
    ) activity_runtime.ActivityProjection {
        return self.lifecycle.activityProjection();
    }

    pub fn focusedToolEntryId(self: *const FakeShell) ?u32 {
        return self.lifecycle.focusedToolEntryId();
    }

    pub fn focusedToolActivityKind(
        self: *const FakeShell,
    ) ?types.ToolActivityKind {
        return self.lifecycle.focusedToolActivityKind();
    }

    pub fn activeToolActivityCount(self: *const FakeShell) usize {
        return self.lifecycle.activeToolActivityCount();
    }

    pub fn toolActivityRecord(
        self: *const FakeShell,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        return self.lifecycle.toolActivityRecord(id);
    }

    pub fn finalizedToolTurnWatermark(self: *const FakeShell) u64 {
        return self.lifecycle.finalizedToolTurnWatermark();
    }
};

const FakeAgent = struct {
    role: agents.Role = .instance,
    change_tracker: change_tracker_mod.ChangeTracker = .{},
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_web_search_requests: u64 = 0,
    session: FakeSession = .{},
    worker: FakeWorker = .{},
};

const FakeApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    selected_model: std.ArrayList(u8) = .empty,
    model_completion_values: []const []const u8 = &.{},
    main_agent: FakeAgent = .{},
    model_choice_target: ?*FakeAgent = null,
    shell: FakeShell = .{},
    terminal: struct {
        alternate_screen_owner: enum { none, active } = .none,
    } = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    user_prompt_count: usize = 0,
    command_output_count: usize = 0,
    command_output_complete_count: usize = 0,
    last_command_output_lifecycle_turn_id: ?u64 = null,
    last_command_output_lifecycle_call_id: []const u8 = "",
    last_command_output_complete_lifecycle_turn_id: ?u64 = null,
    last_command_output_complete_lifecycle_call_id: []const u8 = "",
    history_append_count: usize = 0,
    summary_append_count: usize = 0,
    last_summary: ?types.TurnSummary = null,
    grant_count: usize = 0,
    diff_register_count: usize = 0,
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    last_notice_topic: std.ArrayList(u8) = .empty,
    last_notice_tone: types.NoticeTone = .information,
    last_notice_visibility: types.NoticeVisibility = .compact_and_full,
    last_notice_record: bool = false,
    capability_request_count: usize = 0,

    fn init(alloc: std.mem.Allocator) FakeApp {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FakeApp) void {
        self.agent().worker.deinit();
        self.input_runtime.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.last_notice_topic.deinit(self.alloc);
    }

    pub fn modelCompletions(self: *FakeApp, _: []const u8, out: *[32][]const u8) usize {
        const count = @min(self.model_completion_values.len, out.len);
        for (self.model_completion_values[0..count], 0..) |value, index| {
            out[index] = value;
        }
        return count;
    }

    pub fn resolveModelCapabilitiesForRequest(
        self: *FakeApp,
        _: anytype,
        model: []const u8,
    ) !model_capabilities.Capabilities {
        self.capability_request_count += 1;
        const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
        return model_capabilities.resolveCapabilities(
            model,
            .{ .reasoning_efforts = .fromSlice(&efforts) },
        );
    }

    fn storeLifecycleId(
        turn_id: *?u64,
        call_id: *[]const u8,
        lifecycle_id: ?types.ToolLifecycleId,
    ) void {
        if (lifecycle_id) |id| {
            turn_id.* = id.turn_id;
            call_id.* = id.call_id;
        } else {
            turn_id.* = null;
            call_id.* = "";
        }
    }

    fn appendRuntimeContextMessage(self: *FakeApp, _: anytype, arena: Allocator, _: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        _ = self;
        try messages.append(arena, .{ .role = .system, .content = "runtime" });
    }

    fn requestToolPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = arena;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        prepared.deinit(arena);
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    fn validateToolCall(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
        _ = self;
        return .{ .failure = try arena.print("invalid {s}", .{call.name}) };
    }

    fn checkToolAvailability(self: *FakeApp, _: anytype, _: Allocator, _: ToolCall) !?[]const u8 {
        _ = self;
        return null;
    }

    fn describeToolActionWithFacts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: bool) ![]const u8 {
        _ = self;
        return arena.print("run {s}", .{call.name});
    }

    fn describeToolActionCompletedWithFacts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: bool) ![]const u8 {
        _ = self;
        return arena.print("done {s}", .{call.name});
    }

    fn describeToolActionDeniedWithFacts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: bool) ![]const u8 {
        _ = self;
        return arena.print("denied {s} {s}", .{ call.name, label });
    }

    fn permissionTargetForCallWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("target:{s}", .{call.id});
    }

    fn executeToolCallWithAdvertised(
        self: *FakeApp,
        _: anytype,
        request: agent_runtime.ToolExecutionRequest,
    ) !ToolExecutionResult {
        _ = self;
        _ = request;
        return .{ .model_output = "tool output" };
    }

    fn registerAndEmitDiffBlock(self: *FakeApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.diff_register_count += 1;
        try self.transcript.appendSlice(self.alloc, payload.preview);
    }

    fn formatToolExecutionErrorForAgent(self: *FakeApp, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return arena.print("{s}:{s}", .{ tool_name, @errorName(err) });
    }

    fn writeUserPromptCard(self: *FakeApp, _: anytype, prompt: types.UserTurn) !void {
        _ = prompt;
        self.user_prompt_count += 1;
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, record: bool) !void {
        self.last_notice_topic.clearRetainingCapacity();
        try self.last_notice_topic.appendSlice(self.alloc, notice.topic);
        self.last_notice_tone = notice.tone;
        self.last_notice_visibility = notice.visibility;
        self.last_notice_record = record;
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    fn pacerCallbacks(self: *FakeApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *FakeApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = stream;
        _ = text;
        _ = record;
        self.command_output_count += 1;
    }

    pub fn writeCommandOutputChunkForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        storeLifecycleId(
            &self.last_command_output_lifecycle_turn_id,
            &self.last_command_output_lifecycle_call_id,
            lifecycle_id,
        );
        try self.writeCommandOutputChunk(stream, text, record);
    }

    fn flushCommandOutputSummary(self: *FakeApp, record: bool) !void {
        try self.flushCommandOutputSummaryForLifecycle(null, record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        _ = record;
        storeLifecycleId(
            &self.last_command_output_complete_lifecycle_turn_id,
            &self.last_command_output_complete_lifecycle_call_id,
            lifecycle_id,
        );
        self.command_output_complete_count += 1;
    }

    pub fn appendHistoryTurn(self: *FakeApp, turn: types.HistoryTurn) !void {
        _ = turn;
        self.history_append_count += 1;
    }

    pub fn appendFinishedPrompt(self: *FakeApp, finished: types.FinishedPrompt) !void {
        _ = finished.turn;
        self.history_append_count += 1;
        if (finished.snapshot_file_ownership) |ownership| ownership.transfer();
        if (finished.summary) |summary| {
            self.summary_append_count += 1;
            self.last_summary = summary;
        }
    }

    fn allowToolForSession(self: *FakeApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = tool_name;
        _ = target_path;
        self.grant_count += 1;
    }

    pub fn writeTranscript(self: *FakeApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    pub fn writeTranscriptClassified(self: *FakeApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        self.last_class = class;
        try self.writeTranscript(text, record);
    }

    pub fn appendReplaceableTranscriptLine(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLine(text);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLineSilent(text);
    }

    pub fn replaceTrailingTranscriptLine(self: *FakeApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *FakeApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const NoOverridePersistentApp = struct {
    alloc: Allocator,
    shell: FakeShell = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    } = .{},
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    fn deinit(self: *NoOverridePersistentApp) void {
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.* = undefined;
    }

    fn writeUserPromptCard(self: *NoOverridePersistentApp, _: anytype, prompt: types.UserTurn) !void {
        _ = self;
        _ = prompt;
    }

    fn writeDomainNotice(self: *NoOverridePersistentApp, notice: types.SemanticNotice, record: bool) !void {
        _ = self;
        _ = notice;
        _ = record;
    }

    fn pacerCallbacks(self: *NoOverridePersistentApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *NoOverridePersistentApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = self;
        _ = stream;
        _ = text;
        _ = record;
    }

    fn flushCommandOutputSummary(self: *NoOverridePersistentApp, record: bool) !void {
        _ = self;
        _ = record;
    }

    fn allowToolForSession(self: *NoOverridePersistentApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = self;
        _ = tool_name;
        _ = target_path;
    }

    fn writeTranscript(self: *NoOverridePersistentApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    fn writeTranscriptClassified(self: *NoOverridePersistentApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        _ = class;
        try self.writeTranscript(text, record);
    }

    fn registerAndEmitDiffBlock(self: *NoOverridePersistentApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        _ = self;
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn appendReplaceableTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    fn appendReplaceableTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    fn replaceTrailingTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    fn replaceTrailingTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const CredentialRefreshApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    auth: auth_runtime.Runtime = .{},
    main_agent: struct {} = .{},

    fn deinit(self: *CredentialRefreshApp) void {
        self.auth.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "worker credential publication adopts secret rotation on the app owner" {
    const alloc = std.testing.allocator;
    var app: CredentialRefreshApp = .{};
    defer app.deinit();
    var initial = credentials.Credential{
        .token = try alloc.dupe(u8, "stale-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .refresh_after_ms = 10,
    };
    defer initial.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &initial);

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .refresh_after_ms = std.math.maxInt(i64),
    };
    defer refreshed.deinit(alloc);
    try Bindings(CredentialRefreshApp).workerBridgeCredentialRefreshed((&app).agent(), refreshed);

    try std.testing.expectEqualStrings("fresh-token", app.auth.apiKey().?);
    try std.testing.expectEqualStrings("team_123", app.auth.gatewayTeam().?);
}

test "agent deps forward app callbacks through core types" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.emit(.{ .text = .{ .assistant_rendered = "hello" } });
    try deps.finalize_turn(deps.ctx, 9, .completed, .length_limited);
    try deps.propagate_history_turn(deps.ctx, .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } });
    try deps.propagate_grant(deps.ctx, "read_file", "/tmp/a", 0);
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{ .turn = .{
        .compacted_summary = .{
            .summary = @constCast("finished"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        },
    } });
    defer types.freeFinishedPrompt(std.heap.c_allocator, finished);
    try deps.emit(.{ .worker = .{ .finish_prompt = finished } });

    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.events.items.len);
    try std.testing.expectEqualStrings("hello", app.agent().worker.events.items[0].assistant_presentation.text);
    try std.testing.expect(app.agent().worker.events.items[1] == .tool_lifecycle);
    try std.testing.expectEqual(
        @as(u64, 9),
        app.agent().worker.events.items[1].tool_lifecycle.turn_finished.turn_id,
    );
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.completed,
        app.agent().worker.events.items[1].tool_lifecycle.turn_finished.outcome,
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.propagated_history_turns);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.propagated_grants);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.active_snapshot_transfers);

    const validation = try (deps.validate_tool_call orelse return error.TestExpectedEqual)(deps.ctx, std.testing.allocator, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    });
    defer std.testing.allocator.free(validation.failure);
    try std.testing.expectEqualStrings("invalid web_fetch", validation.failure);

    const formatted = try deps.format_tool_execution_error(deps.ctx, std.testing.allocator, "tool", error.Boom);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("tool:Boom", formatted);
}

test "agent deps use request-time model capability resolution when available" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const capabilities = try deps.resolve_model_capabilities(
        deps.ctx,
        std.testing.allocator,
        "provider/new-reasoning-model",
    );

    try std.testing.expectEqual(@as(usize, 1), app.capability_request_count);
    try std.testing.expect(model_capabilities.reasoningEffortSupported(capabilities, types.ReasoningEffort.literal("future-tier")));
}

test "cooperative speed capability resolution uses active request settings and honors cancellation" {
    const App = struct {
        pub const host_profile = runtime_profile.wasm;
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        warmups: usize = 0,
        pulses: usize = 0,
        resolutions: usize = 0,
        eligible: bool = true,
        cancel_on_pulse: bool = false,
        fail_pulse: bool = false,

        pub fn ensureModelCache(self: *@This()) void {
            self.warmups += 1;
        }

        pub fn cooperativeTransportPulse(self: *@This(), _: anytype) error{PulseFailed}!void {
            self.pulses += 1;
            if (self.cancel_on_pulse) self.agent().worker.requestCancel();
            if (self.fail_pulse) return error.PulseFailed;
        }

        pub fn resolveModelCapabilitiesForRequest(self: *@This(), _: anytype, _: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            self.resolutions += 1;
            return .{
                .supports_fast_mode = self.eligible and self.warmups > 0,
                .supports_ultrafast_mode = self.eligible and self.warmups > 0,
            };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const Case = struct {
        fast: bool = false,
        configured: bool = false,
        active: ?bool = null,
        eligible: bool = true,
        cancel_before: bool = false,
        cancel_on_pulse: bool = false,
        fail_pulse: bool = false,
        warmups: usize = 0,
        cancelled: bool = false,
    };
    for ([_]Case{
        .{},
        .{ .configured = true, .active = false },
        .{ .active = true, .warmups = 1 },
        .{ .configured = true, .warmups = 1, .eligible = false },
        .{ .active = true, .cancel_before = true, .cancelled = true },
        .{ .active = true, .cancel_on_pulse = true, .warmups = 1, .cancelled = true },
        .{ .active = true, .fail_pulse = true, .warmups = 1, .cancelled = true },
        .{ .fast = true },
        .{ .fast = true, .configured = true, .active = false },
        .{ .fast = true, .active = true, .warmups = 1 },
        .{ .fast = true, .configured = true, .warmups = 1, .eligible = false },
        .{ .fast = true, .active = true, .cancel_before = true, .cancelled = true },
        .{ .fast = true, .active = true, .cancel_on_pulse = true, .warmups = 1, .cancelled = true },
        .{ .fast = true, .active = true, .fail_pulse = true, .warmups = 1, .cancelled = true },
    }) |case| {
        var app: App = .{ .eligible = case.eligible, .cancel_on_pulse = case.cancel_on_pulse, .fail_pulse = case.fail_pulse };
        defer app.agent().worker.deinit(std.testing.allocator);
        app.agent().worker.agent_turn_settings.fast_mode = case.fast and case.configured;
        app.agent().worker.agent_turn_settings.ultrafast_mode = !case.fast and case.configured;
        if (case.active) |active| app.agent().worker.setActiveAgentTurnSettings(.{
            .fast_mode = case.fast and active,
            .ultrafast_mode = !case.fast and active,
        });
        if (case.cancel_before) app.agent().worker.requestCancel();
        const resolver = Bindings(App).modelCapabilityResolver((&app).agent());
        if (case.cancelled) {
            try std.testing.expectError(error.Cancelled, resolver.resolve(std.testing.allocator, "openai/test"));
            try std.testing.expectEqual(@as(usize, 0), app.resolutions);
        } else {
            const capabilities = try resolver.resolve(std.testing.allocator, "openai/test");
            try std.testing.expectEqual(@as(usize, 1), app.resolutions);
            try std.testing.expectEqual(case.eligible and case.warmups > 0, capabilities.supports_fast_mode);
            if (!case.fast and case.configured and !case.eligible) {
                try std.testing.expectError(error.UltrafastUnavailable, model_capabilities.resolveUltrafastProviderOptions(capabilities, .gateway, "openai/test", .auto, false, true));
            }
        }
        try std.testing.expectEqual(case.warmups, app.warmups);
        try std.testing.expectEqual(case.warmups, app.pulses);
    }
}

test "agent deps record rejected tool calls in feedback diagnostics" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const record = deps.record_tool_call_rejected orelse return error.TestExpectedEqual;
    try record(deps.ctx, std.testing.allocator, .{
        .id = "denied",
        .name = "run_command",
        .arguments_json = "{\"command\":\"touch /tmp/denied\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"auto_denied\"}}", null, null);

    var buf: [1]diagnostics.ToolCallMetric = undefined;
    const n = diagnostics.snapshotToolCalls(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.rejected, buf[0].outcome);
    try std.testing.expectEqualStrings("run_command", buf[0].name());
    try std.testing.expect(std.mem.find(u8, buf[0].args(), "touch /tmp/denied") != null);
    try std.testing.expect(std.mem.find(u8, buf[0].result(), "tool_permission_denied") != null);
    try std.testing.expectEqual(@as(u64, 0), buf[0].subagent_id);
}

test "app semantic presentation sink retains payload ownership only after successful queueing" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const sink = Bindings(FakeApp).semanticPresentationSink((&app).agent());

    const table = try assistant_presentation.parseTablePayload(
        std.heap.c_allocator,
        "| Name | Count |\n|------|------:|\n| api | 7 |\n",
    );
    const table_source_cell = table.rows[1].cells[0].ptr;
    try sink.table(sink.ctx, table);

    const code = try std.heap.c_allocator.dupe(u8, "const ready = true;\n");
    const code_source_ptr = code.ptr;
    try sink.code_block(sink.ctx, .{
        .language = try std.heap.c_allocator.dupe(u8, "zig"),
        .code = code,
    });

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .assistant_presentation);
    try std.testing.expect(app.agent().worker.events.items[0].assistant_presentation == .table);
    try std.testing.expectEqualStrings("api", app.agent().worker.events.items[0].assistant_presentation.table.rows[1].cells[0]);
    try std.testing.expect(app.agent().worker.events.items[0].assistant_presentation.table.rows[1].cells[0].ptr != table_source_cell);
    try std.testing.expect(app.agent().worker.events.items[1] == .assistant_presentation);
    try std.testing.expect(app.agent().worker.events.items[1].assistant_presentation == .code_block);
    try std.testing.expectEqualStrings("const ready = true;\n", app.agent().worker.events.items[1].assistant_presentation.code_block.code);
    try std.testing.expect(app.agent().worker.events.items[1].assistant_presentation.code_block.code.ptr != code_source_ptr);

    app.agent().worker.fail_semantic_push = true;
    const failed_table = try assistant_presentation.parseTablePayload(
        std.heap.c_allocator,
        "| Name | Count |\n|------|------:|\n| api | 7 |\n",
    );
    try std.testing.expectError(
        error.TestSemanticPresentationPublicationFailure,
        sink.table(sink.ctx, failed_table),
    );
    var retained = failed_table;
    retained.deinit(std.heap.c_allocator);
}

test "app semantic presentation sink enables paced word steps on TUI tail sink" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const sink = Bindings(FakeApp).semanticPresentationSink((&app).agent());
    try std.testing.expect(sink.assistant_tail != null);
    try std.testing.expect(sink.paced_steps);
}

test "interactive stream adapter queues byte-identical rendered spans" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    const spans = [_][]const u8{
        "\x1b[1mbold\x1b[22m and \x1b[3mitalic\x1b[23m\n",
        "\x1b]8;id=fx-1;https://example.com\x1b\\docs\x1b]8;;\x1b\\\n",
        "\x1b[2m\xe2\x94\x82 \x1b[22mconst x = **literal**;\n",
    };
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    for (spans) |span| try deps.emit(.{ .text = .{ .assistant_rendered = span } });

    try std.testing.expectEqual(spans.len, app.agent().worker.events.items.len);
    for (spans, app.agent().worker.events.items) |expected, event| {
        try std.testing.expect(event == .assistant_presentation);
        try std.testing.expect(event.assistant_presentation == .text);
        try std.testing.expectEqualStrings(expected, event.assistant_presentation.text);
    }
    try std.testing.expectEqual(@as(usize, 0), app.pacer.enqueue_count);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.text.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.flush_count);
}

test "inner search tokens do not replace outer context counters" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    (deps.report_usage orelse return error.TestExpectedEqual)(deps.ctx, .{
        .input_tokens = 100,
        .output_tokens = 20,
    });
    const report = deps.report_inner_tool_usage orelse return error.TestExpectedEqual;
    const search_names = [_][]const u8{
        "web_search",
        "exa_search",
        "parallel_search",
        "perplexity_search",
    };
    for (search_names) |name| {
        report(deps.ctx, name, .{
            .input_tokens = 999,
            .output_tokens = 888,
            .web_search_requests = 1,
        });
    }
    report(deps.ctx, "provider_tool", .{ .web_search_requests = 7 });

    try std.testing.expectEqual(@as(u64, 100), app.agent().total_input_tokens);
    try std.testing.expectEqual(@as(u64, 20), app.agent().total_output_tokens);
    try std.testing.expectEqual(@as(u64, 4), app.agent().total_web_search_requests);
}

test "agent diff block callback enqueues worker event without direct transcript mutation" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const preview = try c_alloc.dupe(u8, "diff preview");
    defer c_alloc.free(preview);
    try deps.emit(.{ .worker = .{ .diff_block = .{ .preview = preview } } });

    try std.testing.expectEqual(@as(usize, 0), app.diff_register_count);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .diff_block);
    try std.testing.expectEqualStrings("diff preview", app.agent().worker.events.items[0].diff_block.preview);
}

const committed_preview_lines = [_]diff_mod.PreviewLine{
    .{
        .op = .deletion,
        .old_line = 1,
        .text = "before",
    },
    .{
        .op = .addition,
        .new_line = 1,
        .text = "after",
    },
};

fn testCommittedFileHandoff() file_mutation.CommittedFileHandoff {
    return file_mutation.CommittedFileHandoff.init(
        .{
            .path = "tracked.txt",
            .lines = &committed_preview_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
        },
        .{
            .kind = .edit,
            .raw_path = "/tmp/workspace/tracked.txt",
            .previous_content = "before\n",
            .committed_at_ms = 42,
        },
    );
}

test "committed file handoff publishes prepared diff and cloned tracker state" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const handoff = testCommittedFileHandoff();
    const report = deps.publish_committed_file_handoff(deps.ctx, handoff);

    try std.testing.expectEqual(
        agent_runtime.SecondarySinkOutcome.published,
        report.diff,
    );
    try std.testing.expectEqual(
        agent_runtime.SecondarySinkOutcome.published,
        report.tracker,
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .diff_block);
    try std.testing.expect(std.mem.find(
        u8,
        app.agent().worker.events.items[0].diff_block.preview,
        "after",
    ) != null);
    try std.testing.expectEqual(@as(u32, 1), app.agent().worker.events.items[0].diff_block.additions);
    try std.testing.expectEqual(@as(u32, 1), app.agent().worker.events.items[0].diff_block.deletions);
    try std.testing.expectEqual(@as(usize, 1), app.agent().change_tracker.stack.items.len);
    const tracked = app.agent().change_tracker.stack.items[0];
    try std.testing.expectEqualStrings(handoff.tracker.raw_path, tracked.path);
    try std.testing.expect(tracked.path.ptr != handoff.tracker.raw_path.ptr);
    try std.testing.expectEqualStrings(
        handoff.tracker.previous_content.?,
        tracked.previous_content.?,
    );
    try std.testing.expect(
        tracked.previous_content.?.ptr != handoff.tracker.previous_content.?.ptr,
    );
}

test "command output callback drops cancelled late chunks without mutating queued output" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 11, .call_id = "command-output-callback" };
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stdout, "visible-one");
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stderr, "visible-two");
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expectEqual(@as(u64, 11), app.agent().worker.events.items[0].command_output.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings(
        "command-output-callback",
        app.agent().worker.events.items[0].command_output.lifecycle_id.?.call_id,
    );
    try std.testing.expectEqual(command_output_content.Stream.stdout, app.agent().worker.events.items[0].command_output.stream);
    try std.testing.expectEqualStrings("visible-one", app.agent().worker.events.items[0].command_output.text);
    try std.testing.expectEqual(command_output_content.Stream.stderr, app.agent().worker.events.items[1].command_output.stream);
    try std.testing.expectEqualStrings("visible-two", app.agent().worker.events.items[1].command_output.text);

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stdout, "late-one");
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stderr, "late-two");

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expectEqualStrings("visible-one", app.agent().worker.events.items[0].command_output.text);
    try std.testing.expectEqualStrings("visible-two", app.agent().worker.events.items[1].command_output.text);
}

test "command output callback returns queue handoff failure" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.fail_command_output_push = true;

    try std.testing.expectError(
        error.OutOfMemory,
        Bindings(FakeApp).onCommandOutputChunk((&app).agent(), null, .stdout, "not-queued"),
    );
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.items.len);
}

test "web progress callback keeps typed lifecycle facts during cancellation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.active_turn_id = 41;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    Bindings(FakeApp).onWebSearchProgress((&app).agent(), "search_call", .{
        .results_received = .{
            .query = "current news",
            .result_count = 3,
        },
    });

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    const lifecycle = app.agent().worker.events.items[0].tool_lifecycle;
    try std.testing.expect(lifecycle == .progress);
    try std.testing.expectEqual(@as(u64, 41), lifecycle.progress.id.turn_id);
    try std.testing.expectEqualStrings("search_call", lifecycle.progress.id.call_id);
    try std.testing.expect(std.mem.find(
        u8,
        lifecycle.progress.text,
        "Found 3 results",
    ) != null);

    app.agent().worker.active_turn_id = 0;
    Bindings(FakeApp).onWebSearchProgress((&app).agent(), "unowned", .{
        .query_started = "ignored",
    });
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
}

test "MCP progress callback publishes the owning tool lifecycle" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 42,
        .call_id = "mcp-progress",
    };

    Bindings(FakeApp).onMcpProgress((&app).agent(), lifecycle_id, "MCP fixture halfway");

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    const lifecycle = app.agent().worker.events.items[0].tool_lifecycle;
    try std.testing.expect(lifecycle == .progress);
    try std.testing.expectEqual(@as(u64, 42), lifecycle.progress.id.turn_id);
    try std.testing.expectEqualStrings("mcp-progress", lifecycle.progress.id.call_id);
    try std.testing.expect(std.mem.find(
        u8,
        lifecycle.progress.text,
        "● MCP fixture halfway",
    ) != null);
}

test "subagent status renderer honors session and parent workspace toggles" {
    const StatusApp = struct {
        main_agent: struct {} = .{},
        statusline_context: bool = true,
        statusline_session: bool = true,
        workspace_identity: @import("../workspace/statusline_identity.zig").Runtime = .{
            .enabled = true,
            .workspace_label = @constCast("~/fx"),
            .branch_label = @constCast("feature/status"),
        },

        pub fn resolvedModelCapabilities(_: *@This(), _: []const u8) model_capabilities.Capabilities {
            return .{ .supports_reasoning = true };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app = StatusApp{};
    const renderer = Bindings(StatusApp).subagentStatusRenderer((&app).agent());
    var buf: [256]u8 = undefined;
    const status = types.SubagentStatus{
        .model = "openai/gpt-5.5",
        .effort = types.ReasoningEffort.literal("high"),
        .input_tokens = 12_000,
        .context_window = 100_000,
        .session_title = "reviewer",
    };

    try std.testing.expectEqualStrings(
        "gpt-5.5 · high · reviewer · 12k/100k 12% · ~/fx (feature/status)",
        renderer.render(&buf, status),
    );

    app.statusline_context = false;
    app.statusline_session = false;
    app.workspace_identity.enabled = false;
    try std.testing.expectEqualStrings("gpt-5.5 · high", renderer.render(&buf, status));
}

test "a session notice keeps the topic its caller gives" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.emit(.{ .session_notice = .{ .topic = "served model", .text = "requested model \"gpt-4o\", but the server answered with \"llama3\"" } });
    try deps.emit(.{ .session_notice = .{ .topic = "effort", .text = "Effort is not sent." } });

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    const served = app.agent().worker.events.items[0].semantic_notice;
    try std.testing.expectEqualStrings("served model", served.topic);
    try std.testing.expectEqual(types.NoticeTone.neutral, served.tone);
    const effort = app.agent().worker.events.items[1].semantic_notice;
    try std.testing.expectEqualStrings("effort", effort.topic);
}

test "agent context and system notices share semantic transport with distinct fields" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.emit(.{ .context_notice = "[context] first warning\n[context] second warning" });
    try deps.emit(.{ .notice = .{ .plain = "ordinary-system" } });
    try deps.emit(.{ .notice = .{ .semantic = .{
        .topic = "background",
        .tone = .information,
        .body = "Command #1 started. Log: /tmp/run.log",
    } } });

    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .semantic_notice);
    const context = app.agent().worker.events.items[0].semantic_notice;
    try std.testing.expectEqualStrings("context", context.topic);
    try std.testing.expectEqual(types.NoticeTone.warning, context.tone);
    try std.testing.expectEqualStrings("first warning\nsecond warning", context.body);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, context.visibility);
    try std.testing.expect(app.agent().worker.events.items[1] == .semantic_notice);
    const ordinary = app.agent().worker.events.items[1].semantic_notice;
    try std.testing.expectEqualStrings("", ordinary.topic);
    try std.testing.expectEqual(types.NoticeTone.neutral, ordinary.tone);
    try std.testing.expectEqualStrings("ordinary-system", ordinary.body);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, ordinary.visibility);
    const interactive = app.agent().worker.events.items[2].semantic_notice;
    try std.testing.expectEqualStrings("background", interactive.topic);
    try std.testing.expectEqual(types.NoticeTone.information, interactive.tone);
    try std.testing.expectEqualStrings("Command #1 started. Log: /tmp/run.log", interactive.body);
}

test "worker bridge deps forward UI operations" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    const prompt = types.UserTurn{ .text = @constCast("prompt"), .images = &.{} };
    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "command-7" };
    app.terminal.alternate_screen_owner = .active;
    const lifecycle_transition = try deps.tool_lifecycle.apply(
        app.alloc,
        .{ .authoritative_started = .{
            .id = .{ .turn_id = 8, .call_id = "read-8" },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } },
    );
    try std.testing.expectEqual(
        types.ToolActivityKind.read,
        lifecycle_transition.applied_activity_kind.?,
    );
    try std.testing.expect(lifecycle_transition.focus_changed());
    try std.testing.expectEqual(@as(usize, 1), app.shell.preserved_anchor_apply_count);
    try std.testing.expectEqual(@as(usize, 1), deps.tool_lifecycle.snapshot().active_tool_count);
    const terminal_transition = try deps.tool_lifecycle.apply(
        app.alloc,
        .{ .terminal = .{
            .id = .{ .turn_id = 8, .call_id = "read-8" },
            .outcome = .{ .kind = .completed, .summary = "Read file" },
        } },
    );
    try std.testing.expectEqualStrings(
        "read_file",
        terminal_transition.terminal_record.?.tool_name.?,
    );
    try std.testing.expectEqual(@as(usize, 0), terminal_transition.snapshot.active_tool_count);
    try deps.tool_lifecycle.finish_batch(app.alloc);
    try deps.write_user_prompt(deps.ctx, prompt);
    try deps.append_text(deps.ctx, "assistant");
    try deps.semantic_notice(deps.ctx, .{
        .topic = "context",
        .tone = .warning,
        .body = "context-warning",
        .visibility = .full_only,
    });
    try std.testing.expectEqualStrings("context", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.warning, app.last_notice_tone);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.last_notice_visibility);
    try std.testing.expect(app.last_notice_record);
    try deps.command_output(deps.ctx, lifecycle_id, .stdout, "cmd");
    try deps.command_output_complete(deps.ctx, lifecycle_id);
    try deps.diff_block(deps.ctx, .{
        .preview = try std.heap.c_allocator.dupe(u8, "diff preview"),
    });
    _ = try deps.append_history_turn(deps.ctx, .{ .turn = .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } }, .summary = .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    } });
    try deps.session_grant(deps.ctx, .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 0 });
    try deps.error_text(deps.ctx, .{
        .topic = "system",
        .tone = .@"error",
        .body = "err",
    });
    try std.testing.expectEqualStrings("system", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_notice_tone);

    try std.testing.expectEqual(@as(usize, 1), app.user_prompt_count);
    try std.testing.expectEqualStrings("assistant", app.pacer.text.items);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_count);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_complete_count);
    try std.testing.expectEqual(@as(u64, 7), app.last_command_output_lifecycle_turn_id.?);
    try std.testing.expectEqualStrings("command-7", app.last_command_output_lifecycle_call_id);
    try std.testing.expectEqual(@as(u64, 7), app.last_command_output_complete_lifecycle_turn_id.?);
    try std.testing.expectEqualStrings("command-7", app.last_command_output_complete_lifecycle_call_id);
    try std.testing.expectEqual(@as(usize, 1), app.diff_register_count);
    try std.testing.expectEqual(@as(usize, 1), app.history_append_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_append_count);
    try std.testing.expectEqual(@as(u64, 5_000), app.last_summary.?.token_progress.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), app.grant_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "err") != null);
    try std.testing.expectEqualStrings("system", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_notice_tone);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.last_notice_visibility);
}

test "worker bridge binds model picker callback to current completion selection" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    var projected: [32][]const u8 = undefined;
    const projected_count = input_completion_runtime.CompletionRuntime(FakeApp).modelPickerCompletions(&app, "", &projected);
    try std.testing.expectEqual(
        @as(usize, 1),
        input_completion_runtime.CompletionRuntime(FakeApp).modelPickerIndex(&app, projected[0..projected_count]),
    );
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "worker bridge model picker callback stays out of the borrowed composer" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.model_picker_draft = composer_stash.State.capture(
        app.input_runtime.composerStashView(),
    );
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    // The borrowed composer stays empty for the catalog menu's query box.
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
    try std.testing.expect(app.model_choice_target == null);
}

test "worker bridge model picker callback over a Ctrl+P picker serves a subagent and gives the draft back first" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    app.agent().role = .subagent;
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.model_picker_draft = composer_stash.State.capture(
        app.input_runtime.composerStashView(),
    );
    try app.input_runtime.textReplacementState().replace(app.alloc, "pro");
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    try std.testing.expect(app.model_choice_target == app.agent());
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("typed draft", app.input_runtime.card_model_picker_draft.?.edit.input.items);
}

test "worker bridge model picker callback stays out of a card's model picker" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.stashModelPickerDraft();
    try app.input_runtime.textReplacementState().replace(app.alloc, "/model pro");
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    // The open picker keeps its query, and the draft it set aside stays.
    try std.testing.expectEqualStrings("/model pro", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("typed draft", app.input_runtime.card_model_picker_draft.?.edit.input.items);
}

test "B1829 T5: workerBridgeOpenModelPicker closes /usage, clears query, and restores usage_draft into model_picker_draft" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);

    try app.input_runtime.textReplacementState().replace(app.alloc, "keep my draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try app.input_runtime.textReplacementState().replace(app.alloc, "op");
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(app.input_runtime.usage_draft == null);
    try std.testing.expect(app.input_runtime.card_model_picker_draft != null);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.card_model_picker_draft.?.edit.input.items);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
}

test "workerBridgeAppendText enqueues text without producer-owned gap mutation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try deps.append_text(deps.ctx, "hello");

    try std.testing.expectEqualStrings("hello", app.pacer.text.items);
}

test "worker bridge exposes assistant text drain separately from semantic notice" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try deps.append_text(deps.ctx, "partial output");
    try std.testing.expectEqual(
        app_worker_runtime.AssistantTextDrainResult.drained,
        try deps.drain_assistant_text(deps.ctx),
    );
    try deps.semantic_notice(deps.ctx, .{
        .topic = "system",
        .tone = .neutral,
        .body = "notice",
    });

    try std.testing.expectEqual(@as(usize, 1), app.pacer.flush_count);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.text.items.len);
}

test "worker bridge history append fallback updates runtime history" {
    const alloc = std.testing.allocator;
    var app = NoOverridePersistentApp{ .alloc = alloc };
    defer app.deinit();

    const deps = Bindings(NoOverridePersistentApp).workerEventHandlers((&app).agent());
    const turn = try session_runtime.makeAssistantTurn(alloc, "persist me", "saved");
    defer session_runtime.freeHistoryTurn(alloc, turn);

    _ = try deps.append_history_turn(deps.ctx, .{ .turn = turn });

    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqualStrings(
        "persist me",
        app.agent().session.agent.history.items[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "saved",
        app.agent().session.agent.history.items[0].assistant.assistant,
    );
}

test "agentAskDailyLimit formats question and options per route with no retry" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const ask = deps.ask_daily_limit.?;

    // Plan route: Switch to another model, Use a Gemini API key, Cancel this turn.
    app.agent().worker.recovery_reply = "Use a Gemini API key";
    const plan_choice = try ask(deps.ctx, "gemini-4-hydrogen", true);
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.use_api_key, plan_choice);
    try std.testing.expectEqualStrings(
        "Daily limit reached for gemini-4-hydrogen. What should fx do?",
        app.agent().worker.recovery_question.items,
    );
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.recovery_options.items.len);
    try std.testing.expectEqualStrings("Switch to another model", app.agent().worker.recovery_options.items[0]);
    try std.testing.expectEqualStrings("Use a Gemini API key", app.agent().worker.recovery_options.items[1]);
    try std.testing.expectEqualStrings("Cancel this turn", app.agent().worker.recovery_options.items[2]);

    // API key route: omits Use a Gemini API key.
    app.agent().worker.recovery_reply = "Switch to another model";
    const key_choice = try ask(deps.ctx, "gemini-4-hydrogen", false);
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.switch_model, key_choice);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.recovery_options.items.len);
    try std.testing.expectEqualStrings("Switch to another model", app.agent().worker.recovery_options.items[0]);
    try std.testing.expectEqualStrings("Cancel this turn", app.agent().worker.recovery_options.items[1]);
}

test "eb03: copyOwnedSteering preserves input_id across arena copy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const owned = try std.heap.c_allocator.alloc(worker_runtime.SteeringMessage, 2);
    owned[0] = .{
        .text = try std.heap.c_allocator.dupe(u8, "first"),
        .author = .user,
        .input_id = 77,
    };
    owned[1] = .{
        .text = try std.heap.c_allocator.dupe(u8, "second"),
        .author = .child,
        .input_id = null,
    };

    const copied = try Bindings(FakeApp).copyOwnedSteering(arena, owned);
    try std.testing.expectEqual(@as(usize, 2), copied.len);
    try std.testing.expectEqualStrings("first", copied[0].text);
    try std.testing.expectEqual(@as(?u64, 77), copied[0].input_id);
    try std.testing.expectEqualStrings("second", copied[1].text);
    try std.testing.expectEqual(@as(?u64, null), copied[1].input_id);
}

/// A test app whose agent is a real `agents.Agent`, so its socket's session
/// log hooks follow whether the agent has a v2 session.
const CallbackSessionApp = struct {
    alloc: Allocator,
    main_agent: agents.Agent = .{},
    main_prompts: agent_prompts.AgentPrompts = .{},
    shell: FakeShell = .{},
    pacer: FakePacer = .{},
    selected_model: std.ArrayList(u8) = .empty,

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
    fn appendRuntimeContextMessage(_: *@This(), _: anytype, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) !void {}
    fn validateToolCall(_: *@This(), _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
        return .{ .failure = try arena.print("invalid {s}", .{call.name}) };
    }
    fn checkToolAvailability(_: *@This(), _: anytype, _: Allocator, _: ToolCall) !?[]const u8 {
        return null;
    }
    fn requestToolPermissionSyncWithAdvertised(_: *@This(), _: anytype, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn requestPreparedFileMutationPermissionSyncWithAdvertised(_: *@This(), _: anytype, _: Allocator, _: ToolCall, _: *tool_admission.PreparedFileMutationCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn resolveUnselectedMcpTool(_: *@This(), _: anytype, _: Allocator, _: []const u8) !?tool_mcp_runtime.SelectedTool {
        return null;
    }
    fn describeToolActionWithFacts(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: bool) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn describeToolActionCompletedWithFacts(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: bool) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn describeToolActionDeniedWithFacts(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: []const u8, _: bool) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn permissionTargetForCallWithAdvertised(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn executeToolCallWithAdvertised(_: *@This(), _: anytype, _: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn publishCommittedFileHandoff(_: *@This(), _: anytype, _: types.CommittedFilePresentation) !void {}
    fn propagateHistoryTurn(_: *@This(), _: anytype, _: types.HistoryTurn) !void {}
    fn recordHistoryOutcome(_: *@This(), _: anytype, _: agent_runtime.HistoryOutcome) void {}
    fn writeUserPromptCard(_: *@This(), _: anytype, _: types.UserTurn) !void {}
    fn writeTranscript(_: *@This(), _: []const u8, _: bool) !void {}
    fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
    fn pacerCallbacks(_: *@This()) void {}
    fn writeCommandOutputChunk(_: *@This(), _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    fn flushCommandOutputSummary(_: *@This(), _: bool) !void {}
    fn formatToolExecutionErrorForAgent(_: *@This(), arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return arena.dupe(u8, @errorName(err));
    }
};

test "eb03: buildWorkerDeps wires withdraw_accepted_input only when v2 session is active" {
    const alloc = std.testing.allocator;
    const session_adapter = @import("../../libfx/lib.zig").session_adapter;
    const session_codec = @import("../../libfx/lib.zig").session_codec;
    const model_provider = @import("../../libfx/model/model.zig").model_provider;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const store_ptr = try alloc.create(session_adapter.Store);
    store_ptr.* = try session_adapter.Store.open(alloc, root, image_snapshots.host);

    var app = CallbackSessionApp{ .alloc = alloc };
    app.agent().session_persistence.v2_store = store_ptr;
    defer {
        app_session_runtime.Runtime(CallbackSessionApp).deinitPersistence(&app, app.agent());
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().managed_executions.deinit();
        app.shell.lifecycle.deinit(alloc);
        app.pacer.deinit(alloc);
        app.selected_model.deinit(alloc);
    }

    const without_session = Bindings(CallbackSessionApp).agentRuntimeDeps(&app, app.agent());
    try std.testing.expect(without_session.withdraw_accepted_input == null);

    const prefs = session_codec.DurableSessionPreferences{
        .provider = model_provider.ProviderId.gateway,
        .model = @constCast("m"),
        .effort = .auto,
        .fast_mode = false,
    };
    const v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
        .preferences = prefs,
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    app.agent().session_persistence.v2 = v2;

    const with_session = Bindings(CallbackSessionApp).agentRuntimeDeps(&app, app.agent());
    try std.testing.expect(with_session.withdraw_accepted_input != null);
    const input_id = try v2.recordInputAccepted("restored prompt");
    try with_session.withdraw_accepted_input.?(with_session.ctx, input_id);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);
}

/// The TUI's socket as `agentRuntimeDeps` built it by hand before the shared
/// builder, with the parts a turn then set on it in `app_agent_runtime.zig`:
/// the provider's stream, the cache warmer, the compaction failure, and a
/// child run's live authority. L15 changes no field of it.
fn handBuiltTuiSocket(comptime App: type, app: *App, agent: anytype, turn: Bindings(App).TurnSocket) agent_runtime.AgentRuntimeDeps {
    const B = Bindings(App);
    var deps: agent_runtime.AgentRuntimeDeps = .{
        .ctx = @ptrCast(agent),
        .agent_stream_provider = if (comptime @hasDecl(App, "agentStreamProvider"))
            app.agentStreamProvider()
        else
            agent_stream_provider.unavailable_provider,
        .cooperative_transport_pulse = if (comptime @hasDecl(App, "cooperativeTransportPulse")) .{
            .ctx = @ptrCast(agent),
            .run = B.cooperativeTransportPulse,
        } else null,
        .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
        .context_registry = if (comptime @hasDecl(App, "contextRegistry")) app.contextRegistry() else null,
        .context_enabled = if (comptime @hasField(App, "context_enabled")) app.context_enabled else false,
        .image_folder_rules = comptime agents.hasAgentField(App, "pending_images"),
        .snapshot_root_permission_mode = if (comptime @hasField(App, "permission_engine"))
            B.agentSnapshotRootPermissionMode
        else
            null,
        .finalize_turn = B.agentFinalizeTurn,
        .take_steering_boundary = if (comptime @hasDecl(@TypeOf(agent.worker), "takeSteeringBoundary")) B.agentTakeSteeringBoundary else null,
        .wait_for_handoff_mail = if (comptime @hasField(App, "child_handoffs") and @hasDecl(@TypeOf(agent.worker), "waitForJoinedMail")) B.agentWaitForHandoffMail else null,
        .append_runtime_context = B.agentAppendRuntimeContext,
        .append_static_context = B.agentAppendStaticContext,
        .validate_tool_call = B.agentValidateToolCall,
        .snapshot_mcp_definition = B.agentSnapshotMcpDefinition,
        .resolve_unselected_mcp_tool = if (comptime @hasDecl(App, "resolveUnselectedMcpTool")) B.agentResolveUnselectedMcpTool else null,
        .check_tool_availability = B.agentCheckToolAvailability,
        .request_tool_permission = B.agentRequestToolPermission,
        .request_prepared_file_mutation_permission = B.agentRequestPreparedFileMutationPermission,
        .resolve_tool_action_display_target = if (comptime @hasDecl(App, "resolveToolActionDisplayTarget"))
            B.agentResolveToolActionDisplayTarget
        else
            null,
        .resolve_command_placement = if (comptime @hasDecl(App, "resolveCommandPlacement"))
            B.agentResolveCommandPlacement
        else
            null,
        .describe_tool_action = B.agentDescribeToolAction,
        .describe_tool_action_completed = B.agentDescribeToolActionCompleted,
        .describe_tool_action_denied = B.agentDescribeToolActionDenied,
        .dynamic_tool_available = if (comptime @hasDecl(App, "dynamicToolAvailable")) B.agentDynamicToolAvailable else null,
        .subagent_status_renderer = B.subagentStatusRenderer(agent),
        .permission_target_for_call = B.agentPermissionTargetForCall,
        .resolve_call_targets = permission_targets.resolveCallTargets,
        .describe_target_failure = tool_admission.describeTargetFailure,
        .load_profile = profile_loader.loadForSocket,
        .snapshots = image_snapshots.host,
        .prepare_file_mutation = tool_admission.prepareFileMutation,
        .execute_tool_call = B.agentExecuteToolCall,
        .publish_committed_file_handoff = B.agentPublishCommittedFileHandoff,
        .propagate_history_turn = B.agentPropagateHistoryTurn,
        .commit_context_compaction = .{ .commit = B.agentCommitContextCompaction },
        .compaction_activity = if (comptime @hasDecl(@TypeOf(agent.worker), "beginCompactionActivity")) .{
            .begin = B.beginCompactionActivity,
            .running = B.runCompactionActivity,
            .settle = B.settleCompactionActivity,
            .written = if (comptime @hasDecl(@TypeOf(agent.worker), "writtenCompactionActivity")) B.writtenCompactionActivity else null,
            .asked = if (comptime @hasDecl(@TypeOf(agent.worker), "askedCompactionActivity")) B.askedCompactionActivity else null,
        } else null,
        .append_turn_piece = if (comptime agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null)
                B.agentAppendTurnPiece
            else if (comptime runtime_profile.allows(App, .js_host_sessions))
                B.agentSaveJsHostTurnPiece
            else
                null
        else
            null,
        .record_usage = if (comptime agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null) B.agentRecordUsage else null
        else
            null,
        .save_prompt_images = if (comptime agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null) B.agentSavePromptImages else null
        else
            null,
        .start_workspace_capture = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
            if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) B.agentStartWorkspaceCapture else null
        else
            null,
        .reach_workspace = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
            if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) B.agentReachWorkspace else null
        else
            null,
        .save_recovery_record = if (comptime agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null) B.agentSaveRecoveryRecord else null
        else
            null,
        .session_log_turns = if (comptime agents.hasAgentField(App, "session_persistence"))
            agent.session_persistence.v2 != null
        else
            false,
        .mark_turn_yielded = if (comptime agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null) B.agentMarkTurnYielded else null
        else
            null,
        // Only a host that upgrades itself restarts, so only it holds a turn.
        .hold_for_restart = if (comptime agents.hasAgentField(App, "session_persistence") and runtime_profile.allows(App, .auto_upgrade))
            if (agent.session_persistence.v2 != null) B.agentHoldForRestart else null
        else
            null,
        .propagate_grant = B.agentPropagateGrant,
        .emit_event = B.agentEmit,
        .save_route_recovery_status = B.agentSaveRouteRecoveryStatus,
        .restore_failed_prompt = B.agentRestoreFailedPrompt,
        .withdraw_accepted_input = if (comptime runtime_profile.allows(App, .durable_sessions) and agents.hasAgentField(App, "session_persistence"))
            if (agent.session_persistence.v2 != null) B.agentWithdrawAcceptedInput else null
        else
            null,
        .refresh_gateway_credential = if (comptime @hasField(App, "auth"))
            B.refreshGatewayCredential
        else
            null,
        .ask_out_of_credits = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerBlocking"))
            B.agentAskOutOfCredits
        else
            null,
        .ask_daily_limit = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerBlocking"))
            B.agentAskDailyLimit
        else
            null,
        .continue_selection = if (comptime provider_runtime.supported(App)) B.agentContinueSelection else null,
        .stored_sign_in_resumed = if (comptime @hasDecl(@TypeOf(agent.worker), "markBeganWork"))
            B.agentStoredSignInResumed
        else
            null,
        .available_model_capabilities = B.agentAvailableModelCapabilities,
        .resolve_model_capabilities = B.agentResolveModelCapabilities,
        .model_catalog_failure = B.agentModelCatalogFailure,
        .format_tool_execution_error = B.agentFormatToolExecutionError,
        .record_tool_call_rejected = B.agentRecordToolCallRejected,
        .record_tool_call_failed = B.agentRecordToolCallFailed,
        .report_usage = B.agentReportUsage,
        .report_inner_tool_usage = B.agentReportInnerToolUsage,
        .diff_marker_styles = .{
            .added = ui_render.diff_added_marker_style,
            .removed = ui_render.diff_removed_marker_style,
        },
    };
    if (comptime @hasDecl(App, "validateToolCallTexts")) {
        deps.validate_tool_call_texts = B.agentValidateToolCallTexts;
    }
    if (comptime @hasDecl(App, "releaseAgentTerminalLease")) {
        deps.release_agent_terminal_lease = B.agentReleaseTerminalLease;
    }
    if (comptime @hasDecl(App, "stopSteeringDetachedCommands")) {
        deps.turn_ends_by_explicit_cancel = B.agentTurnEndsByExplicitCancel;
        deps.stop_steering_detached_commands = B.agentStopSteeringDetachedCommands;
    }
    if (turn.agent_stream_provider) |provider| deps.agent_stream_provider = provider;
    if (turn.cache_warmer) |warmer| deps.cache_warmer = warmer;
    if (turn.compaction_failure) |out| deps.compaction_failure = out;
    if (turn.live_tool_authority) |authority| deps.live_tool_authority = authority;
    return deps;
}

const TestChildAuthority = struct {
    fn resolve(
        _: *anyopaque,
        _: Allocator,
        _: ToolCall,
        _: []const u8,
        _: []const u8,
        _: @import("../../libfx/lib.zig").tool_dispatch.PermissionTargetKind,
    ) anyerror!@import("../../libfx/lib.zig").agent_deps.ResolvedLiveToolAuthority {
        return error.TestUnexpectedResult;
    }
};

test "the TUI's socket is the shared builder's, field for field" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const agent = (&app).agent();
    const B = Bindings(FakeApp);

    try libfx.socket.expectSameSocket(handBuiltTuiSocket(FakeApp, &app, agent, .{}), B.agentRuntimeDeps(&app, agent));
    // fx's own binary hands the engine every snapshot function (R-L18g-6).
    try std.testing.expect(B.agentRuntimeDeps(&app, agent).snapshots.filled());
    try libfx.socket.expectSameSocket(
        handBuiltTuiSocket(FakeApp, &app, agent, .{}),
        libfx.socket.build(B.socketCore(agent), B.socketConfig(&app, agent, .{}), B.socketOptions(agent, .{})),
    );

    // A child run's turn: its provider's stream, its compaction failure, and its live authority.
    var provenance: ?compaction_activity.ErrorProvenance = null;
    var stream_context: u8 = 0;
    var child_context: u8 = 0;
    const turn: B.TurnSocket = .{
        .agent_stream_provider = .{ .context = &stream_context, .stream_fn = agent_stream_provider.unavailable_provider.stream_fn },
        .compaction_failure = &provenance,
        .live_tool_authority = .{ .context = &child_context, .resolve_fn = TestChildAuthority.resolve },
    };
    const child = B.agentTurnRuntimeDeps(&app, agent, turn);
    try libfx.socket.expectSameSocket(handBuiltTuiSocket(FakeApp, &app, agent, turn), child);
    // The comparison sees each of a turn's parts.
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(handBuiltTuiSocket(FakeApp, &app, agent, .{}), child));
    var other = child;
    other.finalize_turn = Bindings(CallbackSessionApp).agentFinalizeTurn;
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(child, other));
}

test "the TUI's socket with and without a v2 session is the shared builder's" {
    const alloc = std.testing.allocator;
    const session_adapter = @import("../../libfx/lib.zig").session_adapter;
    const model_provider = @import("../../libfx/model/model.zig").model_provider;
    const B = Bindings(CallbackSessionApp);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const store_ptr = try alloc.create(session_adapter.Store);
    store_ptr.* = try session_adapter.Store.open(alloc, root, image_snapshots.host);

    var app = CallbackSessionApp{ .alloc = alloc };
    app.agent().session_persistence.v2_store = store_ptr;
    defer {
        app_session_runtime.Runtime(CallbackSessionApp).deinitPersistence(&app, app.agent());
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().managed_executions.deinit();
        app.shell.lifecycle.deinit(alloc);
        app.pacer.deinit(alloc);
        app.selected_model.deinit(alloc);
    }

    const without_session = B.agentRuntimeDeps(&app, app.agent());
    try libfx.socket.expectSameSocket(handBuiltTuiSocket(CallbackSessionApp, &app, app.agent(), .{}), without_session);

    app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
        .preferences = .{
            .provider = model_provider.ProviderId.gateway,
            .model = @constCast("m"),
            .effort = .auto,
            .fast_mode = false,
        },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    const with_session = B.agentRuntimeDeps(&app, app.agent());
    try libfx.socket.expectSameSocket(handBuiltTuiSocket(CallbackSessionApp, &app, app.agent(), .{}), with_session);
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(without_session, with_session));
}

test "workerBridgeDrainAssistantText blocks while pacer has pending output" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.pacer.block_drain = true;

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try std.testing.expectEqual(
        app_worker_runtime.AssistantTextDrainResult.blocked,
        try deps.drain_assistant_text(deps.ctx),
    );
    try std.testing.expectEqual(@as(usize, 0), app.pacer.flush_count);

    app.pacer.block_drain = false;
    try std.testing.expectEqual(
        app_worker_runtime.AssistantTextDrainResult.drained,
        try deps.drain_assistant_text(deps.ctx),
    );
    try std.testing.expectEqual(@as(usize, 1), app.pacer.flush_count);
}

const CommitSplitTestApp = struct {
    const session_adapter = @import("../../libfx/lib.zig").session_adapter;
    const session_codec = @import("../../libfx/lib.zig").session_codec;
    const model_provider = @import("../../libfx/model/model.zig").model_provider;
    const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
    const tool_set_contract = @import("../../libfx/lib.zig").tool_set;
    const builtin_tools = @import("../../builtins/tools.zig");

    alloc: Allocator,
    workspace_root: []const u8,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        stream: types.StreamState = .{},
        change_tracker: change_tracker_mod.ChangeTracker = .{},
    } = .{},
    main_prompts: struct {
        approval: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncRequest(_: *@This(), _: Allocator, _: anytype) !bool {
                return false;
            }
            pub fn syncReview(_: *@This(), _: anytype) bool {
                return false;
            }
        } = .{},
        question: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncFrom(_: *@This(), _: Allocator, _: anytype) !void {}
            pub fn discard(_: *@This(), _: Allocator, _: []const u8) void {}
        } = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    metrics: types.Metrics = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    summary_presentations: usize = 0,
    notifications_finished: usize = 0,
    notice_count: usize = 0,
    fail_presentation: bool = false,
    commit_attempts: usize = 0,
    second_turn: ?types.HistoryTurn = null,

    pub fn appendFinishedPromptDeferringNotice(self: *@This(), finished: types.FinishedPrompt) !?anyerror {
        self.commit_attempts += 1;
        if (self.commit_attempts == 1) {
            if (self.second_turn) |turn| {
                try self.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{ .turn = turn } });
            }
        }
        return app_session_runtime.Runtime(@This()).appendFinishedPromptDeferringNotice(self, self.agent(), finished);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn toolRegistry(_: *@This(), _: anytype) tool_dispatch.Registry {
        return .{};
    }

    pub fn toolAdvertisementSet(_: *const @This(), _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn notificationPresentationFinished(self: *CommitSplitTestApp) void {
        self.notifications_finished += 1;
    }

    pub fn finishPromptPresentation(self: *CommitSplitTestApp, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        if (presentation.summary != null) self.summary_presentations += 1;
        if (self.fail_presentation) return .{ .presentation_failed = error.OutOfMemory };
        return Bindings(CommitSplitTestApp).finishPromptPresentation(self, presentation);
    }

    fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        return self.finishPromptPresentation(presentation);
    }

    pub fn pacerCallbacks(self: *CommitSplitTestApp) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = pacerEmit,
            .finish_ctx = self,
            .finish_fn = pacerFinish,
        };
    }

    pub fn writeUserPromptCard(_: *@This(), _: anytype, _: types.UserTurn) !void {}
    pub fn writeTranscript(_: *@This(), _: []const u8, _: bool) !void {}
    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, record: bool) !void {
        self.notice_count += 1;
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }
    pub fn writeCommandOutputChunk(_: *@This(), _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    pub fn flushCommandOutputSummary(_: *@This(), _: bool) !void {}
    pub fn allowToolForSession(_: *@This(), _: anytype, _: []const u8, _: []const u8, _: u64) !void {}
    pub fn registerAndEmitDiffBlock(_: *@This(), _: anytype, payload: diff_mod.DiffEntryPayload) !void {
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn initWithV2Session(alloc: Allocator, root: []const u8) !CommitSplitTestApp {
        const store_ptr = try alloc.create(session_adapter.Store);
        errdefer alloc.destroy(store_ptr);
        store_ptr.* = try session_adapter.Store.open(alloc, root, image_snapshots.host);

        var app = CommitSplitTestApp{ .alloc = alloc, .workspace_root = root };
        app.agent().session_persistence.v2_store = store_ptr;
        const prefs = session_codec.DurableSessionPreferences{
            .provider = model_provider.ProviderId.gateway,
            .model = @constCast("test-model"),
            .effort = .auto,
            .fast_mode = false,
        };
        app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
            .preferences = prefs,
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        return app;
    }

    fn deinitAll(self: *CommitSplitTestApp) void {
        app_session_runtime.Runtime(CommitSplitTestApp).deinitPersistence(self, self.agent());
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().change_tracker.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
    }

    fn countTurnSummaries(self: *const CommitSplitTestApp) usize {
        var count: usize = 0;
        for (self.shell.notebook.entries.items) |entry| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .turn_summary) {
                    count += 1;
                },
                else => {},
            }
        }
        return count;
    }
};

test "finish drained while text is pending commits to session and clears gate immediately, showing summary only after reveal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 500,
        .turn_duration_ms = 1_200,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("save now") },
        .assistant = @constCast("one two three"),
    } };

    agent.stream = .{
        .active = true,
        .phase = .generating,
        .turn_started_ms = 42_000,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("one two three") } });
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = turn,
        .summary = summary,
        .terminal_outcome = .completed,
    } });
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    // Committed to memory, written to v2 session, and commit gate cleared immediately,
    // while presentation remains deferred behind pending pacer text with captured turn timing.
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(?i64, 42_000), app.pacer.completedAssistantPresentationStartedMs());
    try std.testing.expectEqual(summary.token_progress, app.pacer.completedAssistantPresentationTokenProgress().?);
    try std.testing.expectEqual(@as(usize, 0), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.countTurnSummaries());

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    {
        agent.session_persistence.v2.?.close();
        agent.session_persistence.v2 = null;
        const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
        defer reopened.close();
        var loaded = try reopened.restore(alloc);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
        try std.testing.expectEqualStrings("one two three", loaded.history[0].assistant.assistant);
    }

    // Draining the pacer reveals the text and then appends the summary row.
    var now_ns: i128 = 0;
    while (app.pacer.hasPending()) : (now_ns += assistant_pacer.reveal_frame_ns) {
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 1), app.countTurnSummaries());
    try std.testing.expect(app.pacer.deferred_presentation == null);
}

test "clearPacer after a committed deferred finish drops only presentation and the turn stays committed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("keep committed") },
        .assistant = @constCast("pending answer"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("pending answer") } });
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = turn,
        .summary = .{ .token_progress = .{ .output_tokens = 9 } },
        .terminal_outcome = .completed,
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());

    app_worker_runtime.Runtime(CommitSplitTestApp).clearPacer(&app, agent, "cancel");

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expectEqual(@as(usize, 0), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.countTurnSummaries());
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    agent.session_persistence.v2.?.close();
    agent.session_persistence.v2 = null;
    const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
    defer reopened.close();
    var loaded = try reopened.restore(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    try std.testing.expectEqualStrings("pending answer", loaded.history[0].assistant.assistant);
}

test "drain commit failure is attempted once, acknowledges gate once, and preserves second finish gate count" {
    const alloc = testing_allocator.no_resize;
    var app: CommitSplitTestApp = .{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
        .second_turn = .{ .assistant = .{
            .user = .{ .text = @constCast("second") },
            .assistant = @constCast("queued second"),
        } },
    };
    defer app.deinitAll();

    const agent = app.agent();
    agent.worker.enableCommitGate();
    const first_turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("first") },
        .assistant = @constCast("failing first"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{ .turn = first_turn } });
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent)),
    );

    try std.testing.expectEqual(@as(usize, 1), app.commit_attempts);
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);
}

test "immediate presentation failure after drain commit traces, keeps turn committed, and does not fail drain" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "immediate-pres-fail.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "worker");

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    app.fail_presentation = true;
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("immediate") },
        .assistant = @constCast("saved reply"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = turn,
        .summary = .{ .token_progress = .{ .output_tokens = 7 } },
        .terminal_outcome = .completed,
    } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.notifications_finished);
    try std.testing.expect(!app.pacer.hasPending());

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "immediate finish presentation failed"));

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    agent.session_persistence.v2.?.close();
    agent.session_persistence.v2 = null;
    const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
    defer reopened.close();
    var loaded = try reopened.restore(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    try std.testing.expectEqualStrings("saved reply", loaded.history[0].assistant.assistant);
}

test "empty assistant tail clear with idle pacer does not block provisional tool lifecycle drain" {
    const alloc = std.testing.allocator;
    var app = CommitSplitTestApp{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
    };
    defer {
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().change_tracker.deinit(alloc);
        app.input_runtime.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
    }

    const agent = app.agent();
    const empty_events = try std.heap.c_allocator.alloc(assistant_presentation.Event, 0);
    try agent.worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .assistant_tail = empty_events },
    });
    const call_id = try std.heap.c_allocator.dupe(u8, "approval-cancel-resize");
    const tool_name = try std.heap.c_allocator.dupe(u8, "shell");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .tool_lifecycle = .{ .provisional = .{
        .id = .{ .turn_id = 2, .call_id = call_id },
        .tool_name = tool_name,
        .activity_kind = .command,
    } } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), agent.worker.worker_events.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
}

test "save failure during pending paced reply defers save-failure notice until reply finishes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    try app.pacer.enqueue(alloc, "LONG_UNSAVED_START unsaved LONG_UNSAVED_END\n");
    var evidence = [_]types.FileEvidence{.{
        .path = @constCast(""),
        .tool_call_id = @constCast("call_poison"),
        .tool_name = @constCast("grep_files"),
        .action = .search,
        .status = .success,
    }};
    const poisoned: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("disk full") },
        .assistant = @constCast("LONG_UNSAVED_START unsaved LONG_UNSAVED_END\n"),
        .execution = .{ .files = evidence[0..] },
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 500 },
    } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );

    try std.testing.expectEqual(
        @as(?anyerror, error.InvalidConversationEvent),
        agent.session_persistence.shutdown_failure,
    );
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.pacer.hasPending());

    var now_ns: i128 = 10 * std.time.ns_per_ms;
    while (app.pacer.hasPending()) {
        now_ns += 20 * std.time.ns_per_ms;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }

    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 3), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .semantic_notice);
    try std.testing.expect(app.shell.notebook.entries.items[2] == .raw_bytes);
}

test "clearing or superseding a deferred save failure emits its notice exactly once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    var evidence = [_]types.FileEvidence{.{
        .path = @constCast(""),
        .tool_call_id = @constCast("call_poison"),
        .tool_name = @constCast("grep_files"),
        .action = .search,
        .status = .success,
    }};
    const poisoned: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("disk full") },
        .assistant = @constCast("pending text\n"),
        .execution = .{ .files = evidence[0..] },
    } };
    const clean: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("second") },
        .assistant = @constCast("clean reply\n"),
    } };

    // 1. clearPacer emits the dropped save-failure notice once.
    try app.pacer.enqueue(alloc, "pending text\n");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 200 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);

    app_worker_runtime.Runtime(CommitSplitTestApp).clearPacer(&app, agent, "cancel");
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try app.pacer.tick(alloc, 30 * std.time.ns_per_ms, app.pacerCallbacks());
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);

    // 2. Superseding an older deferred finish emits its save-failure notice once.
    try app.pacer.enqueue(alloc, "more pending text\n");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 200 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);

    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{
        .turn = clean,
        .summary = .{ .turn_duration_ms = 100 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 2), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expect(app.pacer.deferred_presentation.?.save_failure == null);

    var now_ns: i128 = 30 * std.time.ns_per_ms;
    while (app.pacer.hasPending()) {
        now_ns += 20 * std.time.ns_per_ms;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expectEqual(@as(usize, 2), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
}
