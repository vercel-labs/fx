const std = @import("std");
const collections = @import("../shared/collections.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const agents = @import("../agents/agents.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const question_answer = @import("../agent/question_answer.zig");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const tool_admission = @import("../agent/runtime/tool_admission.zig");
const tool_presentation = @import("../agent/runtime/tool_presentation.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host_capability = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const diff = @import("../output/diff.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const image_attachments = @import("../images/image_attachments.zig");
const core_input_runtime = @import("../input/runtime.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const paste_blocks = @import("../input/pasted_blocks.zig");
const self_exe = @import("../shared/self_exe.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const session_runtime = @import("../session/session.zig");
const session_catalog = @import("../session/session_catalog.zig");
const session_codec = @import("../session/session_codec.zig");
const continuation = @import("../continuation/continuation.zig");
const doctor_areas = @import("../cli/doctor_areas.zig");

/// What `/fork` says when a damaged line in the session's log hides the
/// prompts its menu would offer (D39).
const fork_unreadable_notice = "/fork can't read this session's prompts because a line of its log is damaged. Run `" ++ doctor_areas.Area.command(.sessions) ++ "`; if it is recoverable, use `fx session recover <id>`.";
const js_host_session_store = @import("../session/js_host_session_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const result_store = @import("../session/result_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tooling_presentation = @import("../tooling/tool_presentation.zig");
const tool_args = @import("../tooling/tool_args.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const toolbox = @import("../tooling/toolbox.zig");
const mcp_tool_words = @import("../mcp/tool_words.zig");
const captured_command = @import("../tooling/captured_command.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const session_adapter = @import("../session/session_adapter.zig");
const resume_folder = @import("../session/resume_folder.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_store = @import("../session/session_store.zig");
const session_catalog_cache = @import("../session/session_catalog_cache.zig");
const session_summary_codec = @import("../session/session_summary_codec.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const subagent_reports = @import("../subagent/reports.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const recovery_prompt = @import("../shared/recovery_prompt.zig");
const subagent_authority = @import("../subagent/authority.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const types = @import("../shared/types.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const full_transcript_metadata = @import("../output/full_transcript_metadata.zig");
const history_range = @import("../shared/history_range.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const operation_control = @import("../mcp/operation_control.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const resume_projection = @import("../../ui/transcript/resume_projection.zig");
const tool_group_projection = @import("../../ui/transcript/tool_group_projection.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const ui_input = @import("../../ui/input/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const update_notes = @import("../upgrade/update_notes.zig");
const update_target = @import("../upgrade/update_target.zig");
const session_persistence = @import("../session/session_persistence.zig");
const status_note = @import("../output/status_note.zig");
const BackgroundSessionPolicy = session_persistence.BackgroundSessionPolicy;
const LiveSessionWait = session_persistence.LiveSessionWait;
pub const SessionPickerScope = session_persistence.SessionPickerScope;
pub const ResumeHandoffIntent = session_persistence.ResumeHandoffIntent;
pub const SessionPicker = session_persistence.SessionPicker;
const SessionPickerCatalogCache = session_persistence.SessionPickerCatalogCache;
const SessionPickerLoad = session_persistence.SessionPickerLoad;
const TitleGenerationLoad = session_persistence.TitleGenerationLoad;
const JsHostSessionStore = session_persistence.JsHostSessionStore;
const PendingCancelledCommand = session_persistence.PendingCancelledCommand;
pub const Persistence = session_persistence.Persistence;
pub const FolderRelaunch = session_persistence.FolderRelaunch;

/// Starts an agent's `storage`, with fx-term.wasm's host snapshot store.
/// Only the terminal app gives the host's store: a `JsHostSessionStore`
/// made anywhere else reaches none.
pub fn initPersistence(storage: *Persistence) void {
    Persistence.initInto(storage);
    if (comptime host_target.is_wasm) storage.js_host_store = host_js_store;
}

/// The wasm host's snapshot store, for the terminal app's sessions.
const host_js_store: JsHostSessionStore = .{ .load_fn = hostLoad, .commit_fn = hostCommit, .list_fn = hostList };

fn hostLoad(_: ?*anyopaque, alloc: Allocator, id: []const u8) anyerror!?js_host_session_store.Loaded {
    return js_host_session_store.load(alloc, id);
}

fn hostCommit(_: ?*anyopaque, alloc: Allocator, state: session_codec.DurableSessionState, expected_revision: ?[]const u8) anyerror![]u8 {
    return js_host_session_store.commit(alloc, state, expected_revision);
}

fn hostList(_: ?*anyopaque, alloc: Allocator) anyerror![]js_host_session_store.Metadata {
    return js_host_session_store.list(alloc);
}
pub const TranscriptArchiveBoundaries = session_persistence.TranscriptArchiveBoundaries;
const optionalStringEql = session_persistence.optionalStringEql;
const applySessionPickerCatalogPage = session_persistence.applySessionPickerCatalogPage;
const selectionAfterLoadedPage = session_persistence.selectionAfterLoadedPage;
const resumePageLimitForRows = session_persistence.resumePageLimitForRows;

/// What the footer draws of `menu`.
pub fn forkMenuProjection(menu: *const session_persistence.ForkMenu) render_input.ForkMenuProjection {
    return .{
        .points = menu.points,
        .selected = menu.selected,
        .window_start = menu.window_start,
        .question = if (menu.question) |children| copyableCount(children) else null,
    };
}

/// How many of `children` a fork can take a copy of (D97).
fn copyableCount(children: []const session_adapter.Child) usize {
    var count: usize = 0;
    for (children) |child| {
        if (subagent_child_state.copyableAtFork(child)) count += 1;
    }
    return count;
}

const Allocator = std.mem.Allocator;
const live_session_handoff_timeout_ms: u64 = 2_000;
const live_session_worker_cancel_timeout_ms: u64 = 5_000;

const LiveSessionTransitionEvent = union(enum) {
    request: BackgroundSessionPolicy,
    settle,
};

const LiveSessionTransitionAction = union(enum) {
    apply_now: BackgroundSessionPolicy,
    cancel_and_defer,
    apply_pending: BackgroundSessionPolicy,
    none,
};

const LiveSessionTransitionDecision = struct {
    pending_policy: ?BackgroundSessionPolicy,
    action: LiveSessionTransitionAction,
};

const LiveSessionTimeout = enum { worker, geometry };

fn liveSessionWaitTimeout(wait: LiveSessionWait, processing: bool, now_ms: u64) ?LiveSessionTimeout {
    return switch (wait) {
        .worker => |started| if (processing and now_ms -| started >= live_session_worker_cancel_timeout_ms) .worker else null,
        .geometry => |started| if (!processing and now_ms -| started >= live_session_handoff_timeout_ms) .geometry else null,
    };
}

/// Whether a frame painted the transcript entry `entry_id`. Entries paint in
/// order, so a painted row of it or of any later entry means it was painted.
/// The open reply's rows carry `tail_entry_id`, the largest id, wherever the
/// reply stands, so they say nothing about order and are skipped.
fn savedNoticePainted(rows: anytype, entry_id: u32) bool {
    const tail_entry_id = @import("../../ui/transcript/store.zig").tail_entry_id;
    for (rows) |row| {
        const painted_id: ?u32 = switch (row.source) {
            .entry => |entry| entry.entry_id,
            .folded_command_output => |folded| folded.entry_id,
            else => null,
        };
        if (painted_id) |id| {
            if (id != tail_entry_id and id >= entry_id) return true;
        }
    }
    return false;
}

test "a save-failure notice counts as painted only when its row or a later one was painted" {
    const transcript_blocks = @import("../../ui/render_engine/transcript_blocks.zig");
    const RowProvenance = transcript_blocks.RowProvenance;
    const earlier = [_]RowProvenance{
        .{ .row = 1, .source = .{ .entry = .{ .entry_id = 6, .entry_class = .system_notice } } },
        .{ .row = 2, .source = .boundary_blank },
    };
    try std.testing.expect(!savedNoticePainted(&earlier, 7));
    try std.testing.expect(!savedNoticePainted(&[_]RowProvenance{}, 7));
    const with_notice = earlier ++ [_]RowProvenance{
        .{ .row = 3, .source = .{ .entry = .{ .entry_id = 7, .entry_class = .system_notice } } },
    };
    try std.testing.expect(savedNoticePainted(&with_notice, 7));
    const later_only = [_]RowProvenance{
        .{ .row = 1, .source = .{ .folded_command_output = .{ .entry_id = 9, .stream = .stdout } } },
    };
    try std.testing.expect(savedNoticePainted(&later_only, 7));
    // While a reply still reveals, the painted rows are its open rows, which
    // carry the tail id. They do not show that the notice was painted.
    const open_reply = earlier ++ [_]RowProvenance{
        .{ .row = 3, .source = .{ .entry = .{
            .entry_id = @import("../../ui/transcript/store.zig").tail_entry_id,
            .entry_class = .assistant_turn,
        } } },
    };
    try std.testing.expect(!savedNoticePainted(&open_reply, 7));
}

fn decideLiveSessionTransition(
    cooperative: bool,
    processing: bool,
    pending_policy: ?BackgroundSessionPolicy,
    event: LiveSessionTransitionEvent,
) LiveSessionTransitionDecision {
    return switch (event) {
        .request => |policy| if (!cooperative or !processing)
            .{
                .pending_policy = null,
                .action = .{ .apply_now = policy },
            }
        else if (pending_policy == null)
            .{
                .pending_policy = policy,
                .action = .cancel_and_defer,
            }
        else
            .{
                .pending_policy = policy,
                .action = .none,
            },
        .settle => if (processing)
            .{
                .pending_policy = pending_policy,
                .action = .none,
            }
        else if (pending_policy) |policy|
            .{
                .pending_policy = null,
                .action = .{ .apply_pending = policy },
            }
        else
            .{
                .pending_policy = null,
                .action = .none,
            },
    };
}

test "session wait deadlines distinguish worker cancellation from stalled geometry" {
    try std.testing.expectEqual(@as(?LiveSessionTimeout, null), liveSessionWaitTimeout(.{ .worker = 1_000 }, true, 5_999));
    try std.testing.expectEqual(@as(?LiveSessionTimeout, .worker), liveSessionWaitTimeout(.{ .worker = 1_000 }, true, 6_000));
    try std.testing.expectEqual(@as(?LiveSessionTimeout, null), liveSessionWaitTimeout(.{ .worker = 1_000 }, false, 10_000));
    try std.testing.expectEqual(@as(?LiveSessionTimeout, null), liveSessionWaitTimeout(.{ .geometry = 1_000 }, true, 10_000));
    try std.testing.expectEqual(@as(?LiveSessionTimeout, null), liveSessionWaitTimeout(.{ .geometry = 1_000 }, false, 2_999));
    try std.testing.expectEqual(@as(?LiveSessionTimeout, .geometry), liveSessionWaitTimeout(.{ .geometry = 1_000 }, false, 3_000));
}

test "live session transition decision defers only active cooperative requests" {
    const cases = [_]struct {
        cooperative: bool,
        processing: bool,
        pending: ?BackgroundSessionPolicy,
        event: LiveSessionTransitionEvent,
        expected: LiveSessionTransitionDecision,
    }{
        .{
            .cooperative = false,
            .processing = true,
            .pending = null,
            .event = .{ .request = .carry_forward },
            .expected = .{
                .pending_policy = null,
                .action = .{ .apply_now = .carry_forward },
            },
        },
        .{
            .cooperative = true,
            .processing = false,
            .pending = null,
            .event = .{ .request = .stop_forget },
            .expected = .{
                .pending_policy = null,
                .action = .{ .apply_now = .stop_forget },
            },
        },
        .{
            .cooperative = true,
            .processing = true,
            .pending = null,
            .event = .{ .request = .carry_forward },
            .expected = .{
                .pending_policy = .carry_forward,
                .action = .cancel_and_defer,
            },
        },
        .{
            .cooperative = true,
            .processing = true,
            .pending = .carry_forward,
            .event = .{ .request = .stop_forget },
            .expected = .{
                .pending_policy = .stop_forget,
                .action = .none,
            },
        },
        .{
            .cooperative = true,
            .processing = true,
            .pending = .stop_forget,
            .event = .settle,
            .expected = .{
                .pending_policy = .stop_forget,
                .action = .none,
            },
        },
        .{
            .cooperative = true,
            .processing = false,
            .pending = .stop_forget,
            .event = .settle,
            .expected = .{
                .pending_policy = null,
                .action = .{ .apply_pending = .stop_forget },
            },
        },
        .{
            .cooperative = true,
            .processing = false,
            .pending = null,
            .event = .settle,
            .expected = .{
                .pending_policy = null,
                .action = .none,
            },
        },
    };

    for (cases) |case| {
        try std.testing.expectEqualDeep(
            case.expected,
            decideLiveSessionTransition(
                case.cooperative,
                case.processing,
                case.pending,
                case.event,
            ),
        );
    }
}

fn nextImageIdForResume(alloc: Allocator, history: []const types.HistoryTurn) !usize {
    const restored_catalog = try session_runtime.collect_image_catalog(
        alloc,
        history,
        &.{},
    );
    defer types.freeImageAttachmentSlice(alloc, restored_catalog);
    return (try image_attachments.calculate_next_image_id(restored_catalog)).next_id;
}

const UpgradeNotice = struct {
    version: []const u8,
    channel: update_target.Channel,
    previous_revision: []const u8,
    revision: []const u8,
};

const ResumeNotice = union(enum) {
    session,
    upgrade: UpgradeNotice,
    /// The id of the session this one was forked from.
    fork: []const u8,
};

fn writeUpgradeNoticeBody(writer: *std.Io.Writer, upgrade: UpgradeNotice) !void {
    try writer.writeAll("fx has been updated to ");
    if (upgrade.channel == .dev and update_target.isValidRevision(upgrade.revision)) {
        try writer.print("dev {s} (v{s})", .{
            upgrade.revision[0..@min(upgrade.revision.len, 12)],
            update_target.normalizeVersion(upgrade.version),
        });
    } else {
        try writer.print("v{s}", .{update_target.normalizeVersion(upgrade.version)});
    }
    if (update_notes.destination(
        upgrade.channel,
        upgrade.version,
        upgrade.previous_revision,
        upgrade.revision,
    )) |notes| {
        try writer.writeByte(' ');
        try notes.writeHyperlinkLabel(writer);
    }
}

pub const ResumeHandoffState = struct {
    intent: ResumeHandoffIntent,
    has_writable_session: bool,
    is_pristine: bool,
};

pub fn shouldCreateResumeHandoff(state: ResumeHandoffState) bool {
    return state.intent != .none and
        state.has_writable_session and
        (!state.is_pristine or state.intent == .upgrade_requested);
}

/// How a replayed interrupted turn ends on screen.
/// Whether a continued turn's prompt joins the composer's ↑ recall, which
/// sends what it recalls as the person's own words. Only a prompt the person
/// sent on the main conversation does: a parent's task and a turn a
/// subagent's report opened are model text, and recalling them would let
/// that text speak as the person (R4.4).
fn recallsContinuedPrompt(on_main_conversation: bool, author: types.MessageAuthor) bool {
    return on_main_conversation and author == .user;
}

const InterruptedTurnEnd = enum { none, cancellation, notice };

/// The line that ends `entry` in a replay: a cancel shows as cancelled, unless
/// the cancelled call's row already says the turn stopped (`wrote_cancelled_call`),
/// as it did live; a failure or a crash shows as its notice. A turn that yielded
/// for an upgrade's restart shows none, since the turn that continues it says so
/// (`session.continued_turn_notice`).
fn interruptedTurnEnd(entry: types.InterruptedHistoryTurn, wrote_cancelled_call: bool) InterruptedTurnEnd {
    if (entry.yielded) return .none;
    // fx stopped it, by a close or a quit while its request waited, and the
    // next launch goes on with it: the person cancelled nothing (D108).
    if (entry.stopped_by_exit and !wrote_cancelled_call and entry.cancelled_command == null) return .notice;
    return switch (entry.terminal_reason) {
        .cancelled => if (entry.cancelled_command == null and !wrote_cancelled_call and entry.cancellation_origin == .turn) .cancellation else .none,
        .failed => .notice,
    };
}

/// What a JavaScript host snapshot does with the recovery checkpoint it saves.
const CheckpointAction = union(enum) {
    /// Keeps the stored checkpoint: preferences and compaction.
    keep,
    /// Drops it: a whole turn was added, so nothing is left to resume.
    clear,
    /// Stores a copy of this checkpoint: the turn so far, before a model request.
    /// `turn` is what the copy holds, recorded once the save succeeds.
    set: struct {
        checkpoint: *const session_codec.RecoveryCheckpoint,
        turn: session_persistence.SavedTurnKey,
    },
};

/// The checkpoint for a turn whose prompt and finished steps are `user` and
/// `execution`, as the agent loop saves them before a model request. Owned by
/// `alloc`; the caller calls `deinit`.
fn turnCheckpoint(
    alloc: Allocator,
    user: types.UserTurn,
    execution: types.ExecutionMemory,
    provider: model_provider.ProviderId,
    model: []const u8,
) !session_codec.RecoveryCheckpoint {
    return session_codec.unsentTurnCheckpoint(user, execution, provider, model).dupe(alloc);
}

test "resume handoff policy requires requested durable non-pristine state" {
    const cases = [_]struct {
        state: ResumeHandoffState,
        expected: bool,
    }{
        .{
            .state = .{
                .intent = .requested,
                .has_writable_session = true,
                .is_pristine = false,
            },
            .expected = true,
        },
        .{
            .state = .{
                .intent = .none,
                .has_writable_session = true,
                .is_pristine = false,
            },
            .expected = false,
        },
        .{
            .state = .{
                .intent = .requested,
                .has_writable_session = false,
                .is_pristine = false,
            },
            .expected = false,
        },
        .{
            .state = .{
                .intent = .upgrade_requested,
                .has_writable_session = true,
                .is_pristine = true,
            },
            .expected = true,
        },
        .{
            .state = .{
                .intent = .requested,
                .has_writable_session = true,
                .is_pristine = true,
            },
            .expected = false,
        },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.expected, shouldCreateResumeHandoff(case.state));
    }
}

test "a yielded turn's checkpoint holds its prompt and steps and nothing sent" {
    const alloc = std.testing.allocator;
    const entry: types.InterruptedHistoryTurn = .{
        .user = .{ .text = @constCast("work") },
        .terminal_reason = .cancelled,
    };
    var checkpoint = try session_codec.stoppedTurnCheckpoint(alloc, entry, .gateway, "test/model", .yielded);
    defer checkpoint.deinit(alloc);
    try std.testing.expectEqualStrings("work", checkpoint.user.text);
    try std.testing.expectEqualStrings("", checkpoint.assistant_source);
    try std.testing.expectEqualStrings("test/model", checkpoint.authority.model);
    try std.testing.expectEqual(session_codec.RecoveryToolState.none, checkpoint.tool_state);
    try std.testing.expect(!checkpoint.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 0), checkpoint.consumed_provider_attempts);
}

test "a replayed turn that fx stopped says so, and only a cancelled one says Cancelled" {
    const yielded: types.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .stopped_by_exit = true, .yielded = true };
    try std.testing.expectEqual(InterruptedTurnEnd.none, interruptedTurnEnd(yielded, false));
    // A turn fx closed, as a quit while its request waited closes it, says
    // fx stopped it, not that the person cancelled it.
    const closed: types.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .stopped_by_exit = true };
    try std.testing.expectEqual(InterruptedTurnEnd.notice, interruptedTurnEnd(closed, false));
    try std.testing.expectEqualStrings("fx stopped before this turn finished", session_runtime.interruptedTurnNotice(closed).body);
    const cancelled: types.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") } };
    try std.testing.expectEqual(InterruptedTurnEnd.cancellation, interruptedTurnEnd(cancelled, false));
    // The cancelled call's row already says the turn stopped.
    try std.testing.expectEqual(InterruptedTurnEnd.none, interruptedTurnEnd(closed, true));
    const crashed: types.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .terminal_reason = .failed, .stopped_by_exit = true };
    try std.testing.expectEqual(InterruptedTurnEnd.notice, interruptedTurnEnd(crashed, false));
    const compaction: types.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .cancellation_origin = .compaction };
    try std.testing.expectEqual(InterruptedTurnEnd.none, interruptedTurnEnd(compaction, false));
}

/// Owns `session_id`; callers must release it with `deinit`.
pub const ResumeHandoff = struct {
    session_id: []u8,

    pub fn deinit(self: *ResumeHandoff, alloc: Allocator) void {
        alloc.free(self.session_id);
        self.* = undefined;
    }
};

pub const ShutdownOutcome = struct {
    handoff: ?ResumeHandoff = null,
    failure: ?anyerror = null,
    /// The prompts the exit dropped that no session keeps, which the exit says
    /// were not sent (R3.8).
    dropped_prompts: app_lifecycle.ExitPrompts = .{},

    pub fn deinit(self: *ShutdownOutcome, alloc: Allocator) void {
        if (self.handoff) |*handoff| handoff.deinit(alloc);
        self.* = undefined;
    }
};

pub const SessionPreferencePatch = struct {
    provider: ?model_provider.ProviderId = null,
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    fast_mode: ?bool = null,
    ultrafast_mode: ?bool = null,

    pub fn userSettingsPatch(self: SessionPreferencePatch) config_runtime.UserSettingsPatch {
        var patch = config_runtime.UserSettingsPatch{
            .provider = self.provider,
            .effort = self.effort,
            .fast_mode = self.fast_mode,
            .ultrafast_mode = self.ultrafast_mode,
        };
        if (self.model) |model| patch.model_preference = .{
            .provider = self.provider orelse .gateway,
            .model = model,
        };
        return patch;
    }
};

pub const PreferenceCommitResult = struct {
    settings_outcome: ?config_runtime.CommitOutcome = null,
    settings_error: ?anyerror = null,
    settings_failure_cleanup: config_runtime.LegacyCleanup = .{},
    session_error: ?anyerror = null,

    pub fn deinit(self: *PreferenceCommitResult, alloc: Allocator) void {
        if (self.settings_outcome) |*outcome| outcome.deinit(alloc);
        self.settings_failure_cleanup.deinit(alloc);
        self.* = undefined;
    }
};

/// Whether a saved result's file change shows after a resume as it did live,
/// with its counts and its diff: a change that `call`, the call fx ran, made
/// with edit_file or write_file. A toolbox run of one saves its result under
/// toolbox's name, so the result's own tool name does not say.
fn showsCommittedFilePresentation(call: types.ToolCall, result: types.PersistedToolResult) bool {
    return result.status == .success and
        file_mutation_contract.isToolName(call.name);
}

test "a resumed file change shows its diff for the call fx ran, also through toolbox" {
    const edit: types.ToolCall = .{ .id = "c", .name = "edit_file", .arguments_json = "{}" };
    const read: types.ToolCall = .{ .id = "c", .name = "read_file", .arguments_json = "{}" };
    const saved: types.PersistedToolResult = .{
        .tool_call_id = @constCast("c"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited a.txt (2 bytes)"),
        .output_bytes = 22,
        .stored_output_bytes = 22,
    };
    var under_toolbox = saved;
    under_toolbox.tool_name = @constCast("toolbox");
    var failed = saved;
    failed.status = .failure;
    try std.testing.expect(showsCommittedFilePresentation(edit, saved));
    try std.testing.expect(showsCommittedFilePresentation(edit, under_toolbox));
    try std.testing.expect(!showsCommittedFilePresentation(read, saved));
    try std.testing.expect(!showsCommittedFilePresentation(edit, failed));
}

/// The notice for a prompt that a session switch dropped before it started.
const dropped_unstarted_prompt_notice = "Your last prompt had not started, so it was not sent.";

/// The prompts a close or a switch dropped, for its one notice: the ones an agent waited to send, which its worker
/// never had, the ones its worker had queued behind its turn or its turn took as steering that no request carried,
/// and the steering a request carried with no response byte back, counted as the exit counts it
/// (`AgentsRuntime.closeQueuesForExit`).
pub const DroppedPrompts = struct {
    unsent: usize = 0,
    queued: usize = 0,
    /// An instance's, which its session log does not keep.
    unconfirmed: usize = 0,
    /// A subagent's, all of them.
    subagent_unconfirmed: usize = 0,

    pub fn add(self: *DroppedPrompts, other: DroppedPrompts) void {
        self.unsent += other.unsent;
        self.queued += other.queued;
        self.unconfirmed += other.unconfirmed;
        self.subagent_unconfirmed += other.subagent_unconfirmed;
    }
};

/// What one operation's notice says: a close's, or a session switch's. Each group of prompts has its own sentence,
/// which says what happened to them and what that means for the person. Only `back` promises anything, and only
/// for prompts that do come back.
const PromptsNotice = struct {
    /// Prompts that had not started, which no worker had.
    unsent: usize = 0,
    /// The root agent's queued prompts that the session log keeps: a switch leaves them in the session it left,
    /// which gives them back when it is reopened.
    back: usize = 0,
    /// The root agent's queued prompts that the session the person is still in keeps pending, after a
    /// switch that failed before it left that session and could not withdraw them: they come back when
    /// this session is reopened.
    here: usize = 0,
    /// The root agent's queued prompts that will not come back: after a switch that failed, the ones it withdrew
    /// from the session log and the ones the log never kept.
    gone: usize = 0,
    /// The root agent's queued prompts that the session log does not keep, from an unsaved session or a failed
    /// write, which a switch drops.
    unsaved: usize = 0,
    /// A closed agent's queued prompts.
    dropped: usize = 0,
    /// The queued prompts of the subagents a switch stopped.
    subagent: usize = 0,
    /// The root agent's prompts a request carried with no response byte back, which the session log does not
    /// keep, from the session a switch left: the provider may not have them.
    unconfirmed: usize = 0,
    /// The prompts a request of a subagent that a switch or a close stopped carried with no response byte back.
    subagent_unconfirmed: usize = 0,
};

/// Names, in a switch's notice, the steering the session it left owes and its log does not keep: what no
/// request carried with the queued prompts the log does not keep, and what a request carried with no response
/// byte back as prompts that may not have reached the model. What the log keeps stays in the left session's
/// turn and comes back with it, so it is not named, as at the exit.
fn nameStrandedSteering(notice: *PromptsNotice, stranded: worker_runtime.StrandedSteering) void {
    notice.unsaved += stranded.unsent.unrecorded;
    notice.unconfirmed += stranded.unconfirmed.unrecorded;
}

/// Whether an `input_accepted` write failed because the log cannot hold this prompt, not because of the disk:
/// text above a log line's limit before the session has a folder for blobs, or bytes the log refuses, such as
/// invalid UTF-8. The same write would fail again, so the prompt goes on unrecorded (FXC-4089).
fn logCannotHold(err: anyerror) bool {
    return err == error.TooLarge or err == error.InvalidArgument;
}

/// Writes one group's sentence: `count` prompts, as "1 queued prompt was" or "2 queued prompts were", with "more"
/// when another group of queued prompts came before, then `one` or `many` for what follows.
fn writeQueuedSentence(w: *std.Io.Writer, count: usize, more: bool, kind: []const u8, one: []const u8, many: []const u8) std.Io.Writer.Error!void {
    if (w.end > 0) try w.writeAll(" ");
    const another = if (more) "more " else "";
    if (count == 1) {
        try w.print("1 {s}queued {s}prompt was not sent{s}", .{ another, kind, one });
    } else {
        try w.print("{d} {s}queued {s}prompts were not sent{s}", .{ count, another, kind, many });
    }
}

/// The one notice for `notice`, written into `buf`, in this order: the prompts that had not started, then the root
/// agent's queued prompts that come back with the session the person left, that come back with this session, that
/// will not, that were not saved, then its prompts that may not have reached the model, a closed agent's queued
/// prompts, the subagents' queued prompts, and the subagents' prompts that may not have reached the model.
/// Each group of queued prompts after the first says "more", so it reads as another group. Empty when nothing was
/// dropped. Fails only when `buf` is too small.
fn droppedPromptsNotice(buf: []u8, notice: PromptsNotice) std.Io.Writer.Error![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (notice.unsent == 1) {
        try w.writeAll(dropped_unstarted_prompt_notice);
    } else if (notice.unsent > 1) {
        try w.print("Your last {d} prompts had not started, so they were not sent.", .{notice.unsent});
    }
    var groups: usize = 0;
    if (notice.back > 0) {
        try writeQueuedSentence(&w, notice.back, groups > 0, "", ". It comes back when you reopen the session you left.", ". They come back when you reopen the session you left.");
        groups += 1;
    }
    if (notice.here > 0) {
        try writeQueuedSentence(&w, notice.here, groups > 0, "", ". It comes back when you reopen this session.", ". They come back when you reopen this session.");
        groups += 1;
    }
    if (notice.gone > 0) {
        try writeQueuedSentence(&w, notice.gone, groups > 0, "", ", and it will not come back.", ", and they will not come back.");
        groups += 1;
    }
    if (notice.unsaved > 0) {
        try writeQueuedSentence(&w, notice.unsaved, groups > 0, "", ". It was not saved, so it cannot come back.", ". They were not saved, so they cannot come back.");
        groups += 1;
    }
    try app_lifecycle.writeUnconfirmedSentence(&w, notice.unconfirmed);
    if (notice.dropped > 0) {
        try writeQueuedSentence(&w, notice.dropped, groups > 0, "", ".", ".");
        groups += 1;
    }
    if (notice.subagent > 0) try writeQueuedSentence(&w, notice.subagent, false, "subagent ", ".", ".");
    try app_lifecycle.writeSubagentUnconfirmedSentence(&w, notice.subagent_unconfirmed);
    return w.buffered();
}

/// Room for the longest notice, with the largest count in each sentence.
const prompts_notice_max_bytes = 768;

test "the dropped prompts notice says each group once, in order, with the second root group as more" {
    var buf: [prompts_notice_max_bytes]u8 = undefined;
    const cases = [_]struct { notice: PromptsNotice, text: []const u8 }{
        .{ .notice = .{}, .text = "" },
        // Each group alone, one prompt and several.
        .{ .notice = .{ .unsent = 1 }, .text = "Your last prompt had not started, so it was not sent." },
        .{ .notice = .{ .unsent = 3 }, .text = "Your last 3 prompts had not started, so they were not sent." },
        .{ .notice = .{ .back = 1 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left." },
        .{ .notice = .{ .back = 2 }, .text = "2 queued prompts were not sent. They come back when you reopen the session you left." },
        .{ .notice = .{ .here = 1 }, .text = "1 queued prompt was not sent. It comes back when you reopen this session." },
        .{ .notice = .{ .here = 2 }, .text = "2 queued prompts were not sent. They come back when you reopen this session." },
        .{ .notice = .{ .gone = 1 }, .text = "1 queued prompt was not sent, and it will not come back." },
        .{ .notice = .{ .gone = 2 }, .text = "2 queued prompts were not sent, and they will not come back." },
        .{ .notice = .{ .unsaved = 1 }, .text = "1 queued prompt was not sent. It was not saved, so it cannot come back." },
        .{ .notice = .{ .unsaved = 2 }, .text = "2 queued prompts were not sent. They were not saved, so they cannot come back." },
        .{ .notice = .{ .dropped = 1 }, .text = "1 queued prompt was not sent." },
        .{ .notice = .{ .dropped = 2 }, .text = "2 queued prompts were not sent." },
        .{ .notice = .{ .subagent = 1 }, .text = "1 queued subagent prompt was not sent." },
        .{ .notice = .{ .subagent = 2 }, .text = "2 queued subagent prompts were not sent." },
        .{ .notice = .{ .unconfirmed = 1 }, .text = "1 prompt may not have reached the model. It was not saved, so it cannot come back." },
        .{ .notice = .{ .unconfirmed = 2 }, .text = "2 prompts may not have reached the model. They were not saved, so they cannot come back." },
        .{ .notice = .{ .unsaved = 1, .unconfirmed = 1, .subagent = 1 }, .text = "1 queued prompt was not sent. It was not saved, so it cannot come back. 1 prompt may not have reached the model. It was not saved, so it cannot come back. 1 queued subagent prompt was not sent." },
        .{ .notice = .{ .subagent_unconfirmed = 1 }, .text = "1 subagent prompt may not have reached the model." },
        .{ .notice = .{ .subagent_unconfirmed = 2 }, .text = "2 subagent prompts may not have reached the model." },
        .{ .notice = .{ .dropped = 1, .subagent = 1, .subagent_unconfirmed = 1 }, .text = "1 queued prompt was not sent. 1 queued subagent prompt was not sent. 1 subagent prompt may not have reached the model." },
        // Each pair.
        .{ .notice = .{ .unsent = 1, .back = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent. They come back when you reopen the session you left." },
        .{ .notice = .{ .unsent = 1, .here = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent. They come back when you reopen this session." },
        .{ .notice = .{ .unsent = 1, .gone = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent, and they will not come back." },
        .{ .notice = .{ .unsent = 1, .unsaved = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent. They were not saved, so they cannot come back." },
        .{ .notice = .{ .unsent = 1, .dropped = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent." },
        .{ .notice = .{ .unsent = 1, .subagent = 2 }, .text = "Your last prompt had not started, so it was not sent. 2 queued subagent prompts were not sent." },
        .{ .notice = .{ .back = 1, .here = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left. 2 more queued prompts were not sent. They come back when you reopen this session." },
        .{ .notice = .{ .here = 1, .gone = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen this session. 2 more queued prompts were not sent, and they will not come back." },
        .{ .notice = .{ .here = 1, .unsaved = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen this session. 2 more queued prompts were not sent. They were not saved, so they cannot come back." },
        .{ .notice = .{ .here = 1, .dropped = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen this session. 2 more queued prompts were not sent." },
        .{ .notice = .{ .here = 1, .subagent = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen this session. 2 queued subagent prompts were not sent." },
        .{ .notice = .{ .back = 1, .gone = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left. 2 more queued prompts were not sent, and they will not come back." },
        .{ .notice = .{ .back = 1, .unsaved = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left. 2 more queued prompts were not sent. They were not saved, so they cannot come back." },
        .{ .notice = .{ .back = 1, .dropped = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left. 2 more queued prompts were not sent." },
        .{ .notice = .{ .back = 1, .subagent = 2 }, .text = "1 queued prompt was not sent. It comes back when you reopen the session you left. 2 queued subagent prompts were not sent." },
        .{ .notice = .{ .gone = 1, .unsaved = 2 }, .text = "1 queued prompt was not sent, and it will not come back. 2 more queued prompts were not sent. They were not saved, so they cannot come back." },
        .{ .notice = .{ .gone = 1, .dropped = 2 }, .text = "1 queued prompt was not sent, and it will not come back. 2 more queued prompts were not sent." },
        .{ .notice = .{ .gone = 1, .subagent = 2 }, .text = "1 queued prompt was not sent, and it will not come back. 2 queued subagent prompts were not sent." },
        .{ .notice = .{ .unsaved = 1, .dropped = 2 }, .text = "1 queued prompt was not sent. It was not saved, so it cannot come back. 2 more queued prompts were not sent." },
        .{ .notice = .{ .unsaved = 1, .subagent = 2 }, .text = "1 queued prompt was not sent. It was not saved, so it cannot come back. 2 queued subagent prompts were not sent." },
        .{ .notice = .{ .dropped = 1, .subagent = 2 }, .text = "1 queued prompt was not sent. 2 queued subagent prompts were not sent." },
        // All of them.
        .{
            .notice = .{ .unsent = 2, .back = 1, .here = 2, .gone = 1, .unsaved = 3, .dropped = 1, .subagent = 1 },
            .text = "Your last 2 prompts had not started, so they were not sent. 1 queued prompt was not sent. It comes back when you reopen the session you left. 2 more queued prompts were not sent. They come back when you reopen this session. 1 more queued prompt was not sent, and it will not come back. 3 more queued prompts were not sent. They were not saved, so they cannot come back. 1 more queued prompt was not sent. 1 queued subagent prompt was not sent.",
        },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.text, try droppedPromptsNotice(&buf, case.notice));
    const max = std.math.maxInt(usize);
    _ = try droppedPromptsNotice(&buf, .{ .unsent = max, .back = max, .here = max, .gone = max, .unsaved = max, .unconfirmed = max, .dropped = max, .subagent = max, .subagent_unconfirmed = max });
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn captureImageAttachment(
            app: *App,
            agent: *AppAgent,
            attachment: *types.ImageAttachment,
        ) !void {
            const snapshot_dir = try imageSnapshotStorageDir(app, agent);
            defer app.alloc.free(snapshot_dir);
            try image_attachments.captureImageSnapshot(
                app.alloc,
                attachment,
                snapshot_dir,
            );
            // A v2 session keeps the image inside the turn (D44).
            if (agent.session_persistence.v2 != null) try image_attachments.inlineCapturedSnapshot(app.alloc, attachment);
        }

        fn imageSnapshotStorageDir(app: *App, agent: *AppAgent) ![]u8 {
            // Captured into the process's temporary folder; the turn keeps
            // the bytes (D44).
            return session_store.imageSnapshotTempDir(app.alloc, &agent.session_persistence.image_snapshot_temp_dir);
        }

        pub fn configureStartupPreferences(
            app: *App,
            agent: *AppAgent,
            provider: model_provider.ProviderId,
            configured_model: []const u8,
            model_source: config_runtime.ModelSource,
            selected_model: []const u8,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            fast_mode_model_bound: bool,
            configured_ultrafast_mode: bool,
            ultrafast_process_override: ?bool,
            effort_process_override: ?types.ReasoningEffort,
            fast_process_override: ?bool,
            provider_process_override: ?model_provider.ProviderId,
        ) !void {
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.workspace_preferences,
                .{
                    .provider = provider,
                    .model = @constCast(configured_model),
                    .effort = effort,
                    .fast_mode = fast_mode,
                    .ultrafast_mode = configured_ultrafast_mode,
                },
            );
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                agent.session_persistence.workspace_preferences.?,
            );
            agent.session_persistence.fast_mode_model_bound = fast_mode_model_bound;
            if (agent.session_persistence.process_model_override) |model| {
                app.alloc.free(model);
                agent.session_persistence.process_model_override = null;
            }
            if (model_source == .process_override) {
                agent.session_persistence.process_model_override =
                    try app.alloc.dupe(u8, selected_model);
            }
            agent.session_persistence.process_effort_override = effort_process_override;
            agent.session_persistence.process_fast_override = fast_process_override;
            agent.session_persistence.process_ultrafast_override = ultrafast_process_override;
            agent.session_persistence.process_provider_override = provider_process_override;
            // A provider override must pin the resolved model too, or a resume
            // would restore the session's model from a different provider.
            if (provider_process_override != null and
                agent.session_persistence.process_model_override == null)
            {
                agent.session_persistence.process_model_override =
                    try app.alloc.dupe(u8, selected_model);
            }
        }

        /// What `source`'s run, apart from its session, holds of the provider,
        /// model, effort, and fast modes: the launch's flags and process
        /// overrides, the person's pair choice, and the workspace defaults. An
        /// in-place fork keeps them, since its agent stays, and
        /// `restoreResumedAgentState` lays them over the fork's saved
        /// preferences. A fork that opens in an instance of its own takes them
        /// here first, in place of the launch's, so both forks run the same
        /// provider, model, effort, and fast modes (`forkAtSelection`).
        pub fn carryForkRunChoices(app: *App, source: *AppAgent, fork: *AppAgent) !void {
            const from = &source.session_persistence;
            const to = &fork.session_persistence;
            if (from.workspace_preferences) |preferences| try replacePreferences(app.alloc, &to.workspace_preferences, preferences);
            const model = if (from.process_model_override) |value| try app.alloc.dupe(u8, value) else null;
            errdefer if (model) |value| app.alloc.free(value);
            const launch_pair = try dupeProviderModel(app.alloc, from.launch_choices.pair);
            errdefer if (launch_pair) |pair| app.alloc.free(pair.model);
            const pending_pair = try dupeProviderModel(app.alloc, from.launch_pair_choice);

            if (to.process_model_override) |old| app.alloc.free(old);
            to.process_model_override = model;
            to.process_provider_override = from.process_provider_override;
            to.process_effort_override = from.process_effort_override;
            to.process_fast_override = from.process_fast_override;
            to.process_ultrafast_override = from.process_ultrafast_override;
            to.fast_mode_model_bound = from.fast_mode_model_bound;
            if (to.launch_choices.pair) |old| app.alloc.free(old.model);
            to.launch_choices = from.launch_choices;
            to.launch_choices.pair = launch_pair;
            // The startup notes borrow the flags' text and are shown once, as
            // in `adoptLaunchChoices`.
            to.launch_choices.provider_not_kept = null;
            to.launch_choices.model_not_kept = null;
            if (to.launch_pair_choice) |old| app.alloc.free(old.model);
            to.launch_pair_choice = pending_pair;
            to.launch_effort_choice = from.launch_effort_choice;
            to.chose_pair = from.chose_pair;
        }

        fn dupeProviderModel(alloc: Allocator, value: ?session_codec.ProviderModel) !?session_codec.ProviderModel {
            const pair = value orelse return null;
            return .{ .provider = pair.provider, .model = try alloc.dupe(u8, pair.model) };
        }

        /// Gives an instance launched after the first, at launch and after each
        /// `/new`, the model the launch chose with `--model`, `--provider`, or
        /// `FX_MODEL`, which the first instance takes through the app's
        /// selection at startup. An instance's
        /// model is its own session preference. Its fresh session saves the
        /// model the launch's `--model` or `--provider` chose
        /// (`launch_choices`), else the one it started with, its profile's or
        /// the configured one, as the first instance's does; `FX_MODEL` is
        /// never saved.
        /// Keeps a copy of what the launch's flags chose for `agent`'s
        /// sessions (`session_codec.runChoices`), in place of the one before.
        /// Its `--effort` waits in `launch_effort_choice` until a turn's check
        /// accepts it (`saveLaunchEffort`), and a flagged `--model` waits with
        /// its provider in `launch_pair_choice` until the model's catalog
        /// answers (`settleLaunchPair`). A `--provider` alone pairs with that
        /// provider's own model, which the session keeps at once, as fx ask's
        /// does (`cli_ask` `flaggedModel`).
        pub fn adoptLaunchChoices(app: *App, agent: *AppAgent, choices: session_codec.RunChoices) !void {
            const persistence = &agent.session_persistence;
            const pair: ?session_codec.ProviderModel = if (choices.pair) |value| .{ .provider = value.provider, .model = try app.alloc.dupe(u8, value.model) } else null;
            if (persistence.launch_choices.pair) |old| app.alloc.free(old.model);
            if (persistence.launch_pair_choice) |old| app.alloc.free(old.model);
            persistence.launch_choices = choices;
            persistence.launch_choices.pair = if (choices.pair_model_flagged) null else pair;
            persistence.launch_pair_choice = if (choices.pair_model_flagged) pair else null;
            // The startup notes borrow the flags' text and are shown once.
            persistence.launch_choices.provider_not_kept = null;
            persistence.launch_choices.model_not_kept = null;
            persistence.launch_choices.effort = null;
            persistence.launch_effort_choice = choices.effort;
        }

        /// A turn's check accepted the launch `--effort` (#4479): the session
        /// keeps it as the person's choice, and so does every session this
        /// launch starts or resumes later. Only the effort changes.
        pub fn saveLaunchEffort(app: *App, agent: *AppAgent, effort: types.ReasoningEffort) void {
            agent.session_persistence.launch_choices.effort = effort;
            const preferences = if (agent.session_persistence.session_preferences) |*value| value else return;
            preferences.effort = effort;
            commitJsHostSnapshot(app, agent, "preferences", .keep);
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            var saved = v2.currentPreferences(app.alloc) catch |err| return warnPreferenceSaveFailed(app, agent, err);
            defer saved.deinit(app.alloc);
            saved.effort = effort;
            v2.setPreferences(saved) catch |err| warnPreferenceSaveFailed(app, agent, err);
        }

        /// Settles the provider and model the launch's flags chose for
        /// `agent` once the catalog of the provider its open session runs on
        /// answers: the session keeps them when the catalog lists the model
        /// or cannot say, and saves them; otherwise fx says that they are not
        /// kept, as fx ask does (`cli_ask.catalogListsModel`). The run uses
        /// them either way (`process_model_override`). An agent that no longer
        /// runs on the pair's provider drops it, so no session moves back to
        /// it (R4.7). Returns whether it settled.
        pub fn settleLaunchPair(app: *App, agent: *AppAgent) !bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            const persistence = &agent.session_persistence;
            const pair = persistence.launch_pair_choice orelse return false;
            const has_catalog = comptime @hasDecl(App, "providerSet") and @hasDecl(App, "snapshotCachedModelIds") and
                @hasDecl(App, "isModelCacheFailed") and @hasField(App, "model_cache");
            // An app with no model catalog has nothing that can refuse it.
            if (comptime !has_catalog) {
                keepLaunchPair(app, agent, pair);
                return true;
            }
            var ids: ?std.ArrayList([]u8) = null;
            defer if (ids) |*list| {
                for (list.items) |id| app.alloc.free(id);
                list.deinit(app.alloc);
            };
            const catalog: LaunchCatalog = catalog: {
                if (launchCatalogBeforeRead(pair.provider, .{
                    .session_open = activeSessionId(agent) != null,
                    .agent_provider = provider_runtime.providerOf(app, agent),
                    .screen_provider = provider_runtime.provider(app),
                    .catalog_provider = app.model_cache.catalog_provider,
                    .authoritative = app.providerSet().select(pair.provider).capabilities.authoritative_model_catalog,
                })) |known| break :catalog known;
                if (app.isModelCacheFailed()) break :catalog .failed;
                if (!app.model_cache.isReady()) break :catalog .loading;
                ids = try app.snapshotCachedModelIds(app.alloc);
                break :catalog if (ids) |list| .{ .ready = list.items } else .none;
            };
            switch (launchPairVerdict(catalog, pair.model)) {
                .wait => return false,
                .keep => keepLaunchPair(app, agent, pair),
                .cancel => {
                    persistence.launch_pair_choice = null;
                    app.alloc.free(pair.model);
                },
                .drop => {
                    persistence.launch_pair_choice = null;
                    defer app.alloc.free(pair.model);
                    const body = try (session_codec.ModelNotKept{ .model = pair.model, .provider = pair.provider, .why = .not_served }).text(app.alloc);
                    defer app.alloc.free(body);
                    // Into this agent's own transcript: an instance that is
                    // not on screen settles too.
                    try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{ .topic = "session", .tone = .warning, .body = body });
                },
            }
            return true;
        }

        /// Makes the launch's waiting provider and model the session's
        /// choice, and saves them into `agent`'s open session.
        fn keepLaunchPair(app: *App, agent: *AppAgent, pair: session_codec.ProviderModel) void {
            agent.session_persistence.launch_pair_choice = null;
            agent.session_persistence.launch_choices.pair = pair;
            saveLaunchPair(app, agent, pair);
        }

        /// Saves the launch's provider and model into `agent`'s open session,
        /// once its catalog let the session keep them (`settleLaunchPair`).
        fn saveLaunchPair(app: *App, agent: *AppAgent, pair: session_codec.ProviderModel) void {
            const preferences = if (agent.session_persistence.session_preferences) |*value| value else return;
            // A later instance runs its preferences' model, which the launch's
            // `--model`, `--provider`, or `FX_MODEL` set already
            // (`applyProcessModelOverride`), so only its saved session takes
            // the pair.
            if (!isLaterInstance(app, agent)) {
                const model = app.alloc.dupe(u8, pair.model) catch |err| return warnPreferenceSaveFailed(app, agent, err);
                app.alloc.free(preferences.model);
                preferences.provider = pair.provider;
                preferences.model = model;
            }
            commitJsHostSnapshot(app, agent, "preferences", .keep);
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            var saved = v2.currentPreferences(app.alloc) catch |err| return warnPreferenceSaveFailed(app, agent, err);
            defer saved.deinit(app.alloc);
            v2.setPreferences(saved.withRunChoices(.{ .pair = pair })) catch |err| warnPreferenceSaveFailed(app, agent, err);
        }

        /// Saves `preferences` into `agent`'s open session.
        fn savePreferences(app: *App, agent: *AppAgent, preferences: session_codec.DurableSessionPreferences) void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            v2.setPreferences(preferences) catch |err| warnPreferenceSaveFailed(app, agent, err);
        }

        /// A preference save failed, so the session keeps what it saved
        /// before, and the person is told.
        fn warnPreferenceSaveFailed(app: *App, agent: *AppAgent, err: anyerror) void {
            // The warning is best effort: the failed save has nothing to
            // undo, and the session goes on with what it saved.
            warnDegraded(app, agent, err) catch {};
        }

        pub fn applyProcessModelOverride(app: *App, agent: *AppAgent) !void {
            const model = agent.session_persistence.process_model_override orelse return;
            const preferences = if (agent.session_persistence.session_preferences) |*value| value else return;
            const owned = try app.alloc.dupe(u8, model);
            app.alloc.free(preferences.model);
            preferences.model = owned;
            if (agent.session_persistence.process_provider_override) |provider| preferences.provider = provider;
        }

        /// The v2 store's notice that converting a v1 session is slow, as a
        /// dim line (D61), or what it left out. It names files of the v1
        /// folder, which is outside text (R4.6).
        fn conversionNotice(context: ?*anyopaque, text: []const u8) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const app: *App = @ptrCast(@alignCast(context.?));
            const safe = text_utils.dupeTerminalSafeText(app.alloc, text) catch |err| {
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(err)});
                return;
            };
            defer app.alloc.free(safe);
            app.writeDomainNotice(.{ .topic = "session", .tone = .information, .body = safe }, true) catch |err|
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(err)});
        }

        /// The reason a v1 session the startup resume refused with `err`
        /// can't be converted (D61), for the launch's exit message, or null.
        /// It names a file of the v1 folder, so it is terminal-safe (R4.6).
        /// Caller owns it.
        pub fn conversionRefusal(agent: *AppAgent, alloc: Allocator, err: anyerror) ?[]u8 {
            if (err != error.InvalidSessionFormat) return null;
            const store = agent.session_persistence.v2_store orelse return null;
            const problem = store.conversionProblem() orelse return null;
            return text_utils.dupeTerminalSafeText(alloc, problem) catch null;
        }

        /// Says in a notice why a session v1 holds can't be converted (D61),
        /// on an in-app resume that `err` refused.
        fn noteConversionProblem(app: *App, store: *const session_adapter.Store, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            if (err != error.InvalidSessionFormat) return;
            const problem = store.conversionProblem() orelse return;
            var buffer: [640]u8 = undefined;
            // It names a file of the v1 folder, which is outside text (R4.6).
            const body = std.mem.print(&buffer, "This session can't be converted (InvalidSessionFormat): {f}", .{text_utils.terminalSafeText(problem)}) catch "This session can't be converted (InvalidSessionFormat).";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(write_err)});
        }

        /// Says once at start, in a notice, that this chat will not be saved
        /// because the sessions store did not open (D67), so a chat that can't
        /// be resumed is never a surprise later. The folder name is
        /// `profile_paths.displayRoot()` and the error name is fixed text.
        pub fn writeSessionsUnsavedNotice(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const err = agent.session_persistence.open_failure orelse return;
            // With no HOME and no FX_HOME there is no folder to name, so the
            // notice says why in words.
            const body = if (err == error.HomeNotSet)
                try app.alloc.dupe(u8, "Sessions are not saved: HOME is not set, so fx has no folder to keep them in. This chat cannot be resumed.")
            else
                try app.alloc.print(
                    "Sessions are not saved: fx could not open {s}/sessions ({s}). This chat cannot be resumed.",
                    .{ profile_paths.displayRoot(), @errorName(err) },
                );
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = body }, true);
        }

        pub fn initializePersistence(
            app: *App,
            agent: *AppAgent,
            required: bool,
        ) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const opened = session_adapter.Store.openFromEnv(app.alloc) catch |err| {
                if (required) return err;
                debug_trace.logf("session", "event=sessions_v2_unavailable err={s}", .{@errorName(err)});
                agent.session_persistence.open_failure = err;
                return;
            };
            const store = try agent.session_persistence.adoptStore(app.alloc, opened);
            store.notice = .{ .context = app, .emit = conversionNotice };
        }

        pub fn enableSessionStores(app: *App, agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                clearAcceptedInputHooks(agent);
                return;
            }
            const v2 = agent.session_persistence.v2 orelse {
                clearAcceptedInputHooks(agent);
                return;
            };
            if (comptime @hasDecl(@TypeOf(agent.session), "configureWebFetchArtifactBlobs")) {
                // A v2 session's downloads are its blobs (D44, D49).
                if (v2.childCapability()) |capability| {
                    agent.session.configureWebFetchArtifactBlobs(app.alloc, capability, v2.id());
                } else |err| {
                    debug_trace.logf("session", "event=sessions_v2_web_fetch_store_unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    agent.session.clearWebFetchArtifacts();
                }
            }
            enableSubagentHostV2(app, agent, v2);
            syncAcceptedInputHooks(agent);
        }

        fn syncAcceptedInputHooks(agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "worker") or
                !@hasField(@FieldType(AppAgent, "worker"), "accepted_input_hooks") or
                !@hasDecl(@FieldType(AppAgent, "worker"), "setAcceptedInputHooks"))
            {
                return;
            }
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                agent.worker.setAcceptedInputHooks(null);
                return;
            }
            if (agent.session_persistence.v2 != null) {
                agent.worker.setAcceptedInputHooks(.{
                    .ctx = &agent.session_persistence,
                    .record_accepted = recordAcceptedInputHook,
                    .record_withdrawn = recordWithdrawnInputHook,
                });
            } else {
                agent.worker.setAcceptedInputHooks(null);
            }
        }

        fn clearAcceptedInputHooks(agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (comptime !agents.hasAgentField(App, "worker") or
                !@hasField(@FieldType(AppAgent, "worker"), "accepted_input_hooks") or
                !@hasDecl(@FieldType(AppAgent, "worker"), "setAcceptedInputHooks"))
            {
                return;
            }
            agent.worker.setAcceptedInputHooks(null);
        }

        fn recordAcceptedInputHook(ctx: *anyopaque, text: []const u8, images: []const types.ImageAttachment) worker_runtime.AcceptRecord {
            const persistence: *Persistence = @ptrCast(@alignCast(ctx));
            persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = persistence.v2 orelse {
                debug_trace.logf("session", "event=input_accepted_write_skipped kind=user bytes={d} reason=no_session", .{text.len});
                return .unrecorded;
            };
            const input_id = v2.recordInputAcceptedWithImages(text, images) catch |err| {
                if (logCannotHold(err)) {
                    debug_trace.logf("session", "event=input_accepted_write_skipped kind=user bytes={d} reason=cannot_hold err={s}", .{ text.len, @errorName(err) });
                    return .unrecorded;
                }
                debug_trace.logf("session", "event=input_accepted_write_failed kind=user bytes={d} err={s}", .{ text.len, @errorName(err) });
                return .{ .failed = err };
            };
            return .{ .recorded = input_id };
        }

        fn recordWithdrawnInputHook(ctx: *anyopaque, input_id: u64) void {
            const persistence: *Persistence = @ptrCast(@alignCast(ctx));
            persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = persistence.v2 orelse return;
            v2.recordInputWithdrawn(input_id) catch |err| {
                debug_trace.logf("session", "event=input_withdrawn_write_failed id={d} err={s}", .{ input_id, @errorName(err) });
            };
        }

        pub fn withdrawAcceptedInput(agent: *AppAgent, input_id: u64) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.recordInputWithdrawn(input_id);
        }

        /// Starts the session an instance opens with. In a profile, it starts
        /// with and saves the profile's model and effort, so resuming it
        /// brings them back; `--model`, `--effort`, and `FX_MODEL` shape only
        /// the run that passed them. A session `/new` starts later begins
        /// with what the one it replaces had saved (`installFreshLiveSession`).
        pub fn beginInstanceSession(app: *App, agent: *AppAgent) !void {
            return beginFresh(app, agent, .instance_start, null);
        }

        const FreshStart = enum { instance_start, later };

        /// `carried`, when given, is what the new session starts with in
        /// place of the workspace's preferences. The caller keeps it.
        fn beginFresh(app: *App, agent: *AppAgent, start: FreshStart, carried: ?session_codec.DurableSessionPreferences) !void {
            closeWritableSession(app, agent);
            agent.session_persistence.conversation +%= 1;
            // A fresh session starts with no usage, whether or not it persists.
            agent.total_input_tokens = 0;
            agent.total_output_tokens = 0;
            agent.total_web_search_requests = 0;
            forgetRoutedModel(agent);
            if (comptime runtime_profile.allows(App, .js_host_sessions)) {
                try beginFreshJsHostSession(app, agent, carried);
            }
            defer syncTranscriptWindowSaveMode(app, agent);
            defer syncTranscriptArchiveAvailable(app, agent);
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (agent.session_persistence.v2_store) |v2_store| try beginFreshV2Session(app, agent, v2_store, start, carried);
        }

        /// The preferences `agent`'s open session has saved, or null when it
        /// has no session or they can't be read. Caller owns.
        fn savedPreferences(app: *App, agent: *AppAgent) ?session_codec.DurableSessionPreferences {
            if (comptime runtime_profile.allows(App, .js_host_sessions)) {
                if (jsHostSavedPreferences(app, agent)) |preferences| return preferences;
            }
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return null;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return null;
            return v2.currentPreferences(app.alloc) catch |err| {
                debug_trace.logf("session", "saved preferences unavailable session={s} err={s}; the new session starts from the workspace's", .{ v2.id(), @errorName(err) });
                return null;
            };
        }

        /// The transcript window drops entries only once the session log holds
        /// them, so it follows whether `agent`'s session writes one; only the
        /// transcript in context is set.
        pub fn syncTranscriptWindowSaveMode(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasDecl(@TypeOf(app.shell), "setTranscriptWindowSaved")) return;
            if (!transcriptInContext(app, agent)) return;
            const saved = if (comptime @hasField(@TypeOf(agent.session_persistence), "v2")) agent.session_persistence.v2 != null else false;
            app.shell.setTranscriptWindowSaved(app.alloc, saved) catch |err| {
                debug_trace.logf("transcript_window", "save mode not set saved={} err={s}", .{ saved, @errorName(err) });
            };
        }

        /// Starts the window of `agent`'s transcript, in context, when it is
        /// not running: an agent's session can start while another's
        /// transcript is on screen.
        pub fn ensureTranscriptWindow(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "transcript_window")) return;
            if (app.shell.transcript_window != null) return;
            syncTranscriptWindowSaveMode(app, agent);
        }

        /// A v2 session starts in memory; its folder appears with the first
        /// turn (D2), so a launch that never prompts leaves nothing behind.
        fn beginFreshV2Session(
            app: *App,
            agent: *AppAgent,
            v2_store: *session_adapter.Store,
            start: FreshStart,
            carried: ?session_codec.DurableSessionPreferences,
        ) !void {
            const seed = carried orelse agent.session_persistence.workspace_preferences orelse
                return error.SessionPreferencesUnavailable;
            var preferences = try seed.dupe(app.alloc);
            defer preferences.deinit(app.alloc);
            // A later instance starts in its own profile's model and effort,
            // which its run takes from its session. The launch profile is a
            // settings source: it reaches the first agent's run through the
            // launch's process overrides while it is active, and its session
            // keeps only what it keeps without one (ruling A of FXC-3190).
            const later_instance = if (comptime @hasField(App, "main_agent")) agent != &app.main_agent else true;
            if (comptime agents.hasAgentField(App, "profile")) {
                if (start == .instance_start and later_instance) {
                    const profile = &agent.profile.profile;
                    if (profile.model) |model| {
                        const owned = try app.alloc.dupe(u8, model);
                        app.alloc.free(preferences.model);
                        preferences.model = owned;
                    }
                    if (profile.effort) |effort| preferences.effort = effort;
                }
            }
            // A session that carries the preferences of the one before has
            // the launch's flags in them already, with any change made since.
            if (carried == null) try takeLaunchChoices(app.alloc, &preferences, agent.session_persistence.launch_choices);
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                preferences,
            );
            var permission_state = try agent.session.snapshotPermissionState(app.alloc);
            defer permission_state.deinit(app.alloc);
            agent.session_persistence.v2 = session_adapter.Session.create(app.alloc, v2_store, app.workspace_root, .app, .{
                .preferences = preferences,
                .language = agent.session.languageSnapshot(),
                .permission_state = permission_state,
            }) catch |err| {
                try warnNonDurable(app, "session creation failed", err);
                return;
            };
        }

        /// The preferences `agent`'s JS-host session has saved, or null when
        /// it has none or they can't be copied. Caller owns.
        fn jsHostSavedPreferences(app: *App, agent: *AppAgent) ?session_codec.DurableSessionPreferences {
            const owner = if (agent.session_persistence.js_host_session) |*value| value else return null;
            return owner.state.preferences.dupe(app.alloc) catch |err| {
                debug_trace.logf("session", "saved preferences unavailable session={s} err={s}; the new session starts from the workspace's", .{ owner.state.id, @errorName(err) });
                return null;
            };
        }

        /// `carried`, when given, is what the new session starts with in
        /// place of the workspace's preferences, as in `beginFresh`.
        fn beginFreshJsHostSession(app: *App, agent: *AppAgent, carried: ?session_codec.DurableSessionPreferences) !void {
            const seed = carried orelse agent.session_persistence.workspace_preferences orelse
                return error.SessionPreferencesUnavailable;
            // Borrows the launch's model; both copies below own theirs.
            const preferences = if (carried == null) seed.withRunChoices(agent.session_persistence.launch_choices) else seed;
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                preferences,
            );
            var state = try freshState(app, agent, preferences);
            errdefer state.deinit(app.alloc);
            if (agent.session_persistence.js_host_session) |*owner| owner.deinit(app.alloc);
            agent.session_persistence.js_host_session = .{
                .state = state,
                .revision = null,
            };
            state = undefined;
        }

        pub fn clearSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .carry_forward);
        }

        pub fn newSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .carry_forward);
        }

        pub fn resetSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .stop_forget);
        }

        /// Resuming or replacing a session is a choice of conversation: a key
        /// save started before it only stores its key, so it never moves the
        /// new conversation to another provider, even one on the same
        /// provider and credential (`vercel-labs/fx/100`).
        fn noteConversationChoice(app: *App) void {
            if (comptime @hasField(App, "provider_selection")) app.provider_selection.noteChoice();
        }

        fn resetSessionWithBackgroundPolicy(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
        ) !void {
            noteConversationChoice(app);
            // A busy agent's switch waits for its turn, blocked in `prepareLiveSessionTransition` or deferred, and
            // its subagents wait with it.
            _ = takeSwitchHolds(app, agent);
            errdefer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            const previous_policy = agent.session_persistence.pending_live_session_policy;
            const processing = agent.worker.isProcessing();
            const decision = decideLiveSessionTransition(
                runtime_profile.allows(App, .cooperative_agent),
                processing,
                previous_policy,
                .{ .request = background_policy },
            );
            if (previous_policy == null) {
                const now = operation_control.monotonicMillis(io_mod.getIo());
                agent.session_persistence.pending_live_session_wait = if (processing) .{ .worker = now } else .{ .geometry = now };
            }
            if (previous_policy) |previous| {
                if (decision.pending_policy) |next| {
                    if (previous != next) {
                        debug_trace.logf(
                            "session",
                            "event=live_session_transition_coalesced previous={s} next={s}",
                            .{ @tagName(previous), @tagName(next) },
                        );
                    }
                }
            }
            agent.session_persistence.pending_live_session_policy = decision.pending_policy;
            switch (decision.action) {
                .apply_now => |policy| {
                    if (!freshSessionResizeReady(app)) {
                        agent.session_persistence.pending_live_session_policy = policy;
                        if (processing) agent.worker.requestCancel();
                        debug_trace.logf("session", "event=live_session_transition_deferred reason=resize_pending", .{});
                        return;
                    }
                    applyLiveSessionTransition(app, agent, policy) catch |err| {
                        if (handleScrollbackHandoffError(app, agent, policy, err)) return;
                        return err;
                    };
                },
                .cancel_and_defer => agent.worker.requestCancel(),
                .none => if (decision.pending_policy == null) {
                    agent.session_persistence.pending_live_session_wait = null;
                    releaseLiveSessionTransitionHold(app, agent);
                },
                .apply_pending => unreachable,
            }
        }

        fn freshSessionResizeReady(app: *App) bool {
            if (comptime @hasField(@TypeOf(app.shell), "has_committed_frame")) {
                if (!app.shell.has_committed_frame) return true;
            }
            if (comptime @hasDecl(App, "admitPendingResizeSignal")) {
                _ = app.admitPendingResizeSignal("session_handoff");
            }
            if (!shell_runtime.resizeLifecycleIdle(&app.shell)) return false;
            if (comptime !host_target.is_wasm and @hasField(App, "terminal")) {
                const actual = app.terminal.queryLayout(app.shell.layout.rows -| app.shell.layout.content_bottom) catch return false;
                if (actual.cols != app.shell.layout.cols or actual.rows != app.shell.layout.rows) return false;
            }
            return true;
        }

        fn handleScrollbackHandoffError(app: *App, agent: *AppAgent, policy: BackgroundSessionPolicy, err: anyerror) bool {
            switch (err) {
                error.SessionScrollbackHandoffUnavailable,
                error.SessionScrollbackHandoffIncomplete,
                => {
                    agent.session_persistence.pending_live_session_policy = policy;
                    debug_trace.logf("session", "event=live_session_transition_deferred reason=scrollback_handoff err={s}", .{@errorName(err)});
                    return true;
                },
                error.SessionScrollbackHandoffGeometryChanged => {
                    agent.session_persistence.pending_live_session_policy = null;
                    agent.session_persistence.pending_live_session_wait = null;
                    app.shell.cancelSessionScrollbackHandoff("geometry_changed");
                    releaseLiveSessionTransitionHold(app, agent);
                    debug_trace.logf("session", "event=live_session_transition_cancelled reason=scrollback_handoff_geometry_changed", .{});
                    noteSwitchSaveFailure(app, agent);
                    if (comptime @hasDecl(App, "writeDomainNotice")) {
                        app.writeDomainNotice(.{
                            .topic = "session",
                            .tone = .warning,
                            .body = "Session change cancelled after a terminal resize. The old session was kept; an active turn may have been cancelled. Retry the command.",
                        }, true) catch |notice_err| {
                            debug_trace.logf("session", "event=transition_cancel_notice_dropped err={s}", .{@errorName(notice_err)});
                        };
                    }
                    return true;
                },
                else => return false,
            }
        }

        pub fn cancelPendingLiveSessionForInputLimit(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "deferred_input_limit", "Session change cancelled because input arrived faster than it could finish. Your input is still being delivered to the old session; retry the command.");
        }

        pub fn cancelPendingLiveSessionForTimeout(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "resize_timeout", "Session change cancelled because the terminal resize did not settle. Continuing in the old session; retry the command.");
        }

        fn cancelPendingLiveSessionForWorkerTimeout(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "worker_timeout", "Session change cancelled because the active turn did not stop. Continuing in the old session; retry the command.");
        }

        fn cancelPendingLiveSessionForInput(app: *App, agent: *AppAgent, reason: []const u8, notice: []const u8) !void {
            if (agent.session_persistence.pending_live_session_policy == null) return;
            agent.session_persistence.pending_live_session_policy = null;
            agent.session_persistence.pending_live_session_wait = null;
            try giveUpScrollbackHandoff(app, reason);
            releaseLiveSessionTransitionHold(app, agent);
            debug_trace.logf("session", "event=live_session_transition_cancelled reason={s}", .{reason});
            noteSwitchSaveFailure(app, agent);
            try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = notice }, true);
        }

        /// Gives up a scrollback handoff that still has rows to write. When
        /// its frame already pushed some rows into scrollback, the terminal
        /// is cleared and the transcript printed again, as after a resize, so
        /// the switch's next handoff does not push those rows a second time.
        fn giveUpScrollbackHandoff(app: *App, reason: []const u8) !void {
            if (comptime !@hasField(@TypeOf(app.shell), "pending_session_scrollback_handoff") or !@hasField(App, "metrics")) return;
            const pending = app.shell.pending_session_scrollback_handoff orelse return;
            app.shell.cancelSessionScrollbackHandoff(reason);
            if (pending.remaining_rows < pending.total_rows) {
                try app.shell.requestTerminalReset(&app.metrics);
                debug_trace.logf("session", "event=scrollback_handoff_reset reason={s} pushed_rows={d}", .{ reason, pending.total_rows - pending.remaining_rows });
            }
        }

        pub fn settlePendingLiveSessionTransition(app: *App, agent: *AppAgent) !void {
            if (agent.session_persistence.pending_live_session_policy == null) return;
            const processing = agent.worker.isProcessing();
            // The handoff goes on only while the agent is idle, and no agent's
            // transcript can be swapped in until it ends. A turn that starts
            // meanwhile, such as one a subagent's report starts, would hold
            // the handoff, and every hidden agent, until it ends, and that
            // turn may wait on a hidden agent. So the handoff yields; the
            // change hands the rows off again once the agent is idle.
            if (processing) try giveUpScrollbackHandoff(app, "agent_busy");
            const now = operation_control.monotonicMillis(io_mod.getIo());
            var wait = agent.session_persistence.pending_live_session_wait orelse if (processing) LiveSessionWait{ .worker = now } else LiveSessionWait{ .geometry = now };
            if (wait == .worker and !processing) wait = .{ .geometry = now };
            agent.session_persistence.pending_live_session_wait = wait;
            if (liveSessionWaitTimeout(wait, processing, now)) |timeout| {
                switch (timeout) {
                    .worker => try cancelPendingLiveSessionForWorkerTimeout(app, agent),
                    .geometry => try cancelPendingLiveSessionForTimeout(app, agent),
                }
                return;
            }
            errdefer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            const decision = decideLiveSessionTransition(
                runtime_profile.allows(App, .cooperative_agent),
                processing,
                agent.session_persistence.pending_live_session_policy,
                .settle,
            );
            agent.session_persistence.pending_live_session_policy = decision.pending_policy;
            switch (decision.action) {
                .apply_pending => |policy| {
                    if (comptime @hasDecl(@TypeOf(app.shell), "sessionScrollbackHandoffPending")) {
                        if (app.shell.sessionScrollbackHandoffPending()) {
                            if (comptime @hasDecl(App, "admitPendingResizeSignal")) {
                                _ = app.admitPendingResizeSignal("session_handoff");
                            }
                            if (!shell_runtime.resizeLifecycleIdle(&app.shell)) {
                                _ = handleScrollbackHandoffError(app, agent, policy, error.SessionScrollbackHandoffGeometryChanged);
                                return;
                            }
                        }
                    }
                    applyIdleLiveSessionTransition(app, agent, policy, true) catch |err| {
                        if (handleScrollbackHandoffError(app, agent, policy, err)) return;
                        return err;
                    };
                    try installFreshLiveSession(app, agent);
                },
                .none => {},
                .apply_now, .cancel_and_defer => unreachable,
            }
        }

        fn applyLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
        ) !void {
            try prepareLiveSessionTransition(app, agent, background_policy, true);
            try installFreshLiveSession(app, agent);
        }

        fn installFreshLiveSession(app: *App, agent: *AppAgent) !void {
            defer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            errdefer noteSwitchLosses(app, agent);
            // The new session keeps what the one it replaces had saved: its
            // profile's model and effort, or a /model or /effort choice, never
            // a run flag.
            var carried = agent.session_persistence.next_session_preferences;
            agent.session_persistence.next_session_preferences = null;
            defer if (carried) |*value| value.deinit(app.alloc);
            const run_pair = try laterInstanceRunPair(app, agent);
            defer if (run_pair) |pair| app.alloc.free(pair.model);
            try beginFresh(app, agent, .later, carried);
            // A /new before the launch's first prompt went replaced the
            // session it was for, so it waits in this one's composer, unsent,
            // as for a session the person picks (D112).
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.launch_prompt != null) agent.submission.launch_prompt_waits = true;
            }
            enableSessionStores(app, agent);
            if (run_pair) |pair| try keepRunPair(app, agent, pair);
            try finishLiveSessionTransition(app);
            try noteStoppedSubagentTasks(app, agent);
            noteSwitchDroppedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
        }

        fn noteSwitchSaveFailure(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_deferred_save_failure"))
            {
                return;
            }
            const failure = agent.session_persistence.switch_deferred_save_failure orelse return;
            agent.session_persistence.switch_deferred_save_failure = null;
            writeDroppedSaveFailureNotice(app, failure, "session_switch");
        }

        /// What a switch says on its way out, whether it opened a session or failed after it began: the save
        /// failure it held and the prompts it dropped before they started.
        fn noteSwitchLosses(app: *App, agent: *AppAgent) void {
            noteDroppedUnstartedPrompt(app, agent);
            noteSwitchSaveFailure(app, agent);
        }

        /// Says, in the session a switch opened, in one notice, what the switch did not send: the prompts that
        /// had not started, the root agent's queued prompts the session log keeps, which the session it left gives
        /// back when it is reopened, the ones the log does not keep, and its stopped subagents' queued prompts
        /// (R3.8).
        fn noteSwitchDroppedPrompts(app: *App, agent: *AppAgent) void {
            var notice = takeSwitchDropped(agent);
            const root = takeSwitchRootQueued(agent);
            forgetSwitchInputIds(app, agent);
            notice.back = root.recorded;
            notice.unsaved = root.unrecorded;
            nameStrandedSteering(&notice, takeSwitchStrandedSteering(agent));
            writePromptsNotice(app, notice);
        }

        /// Takes the steering the session a switch leaves still owes from the idle worker, so no request of the next
        /// session drops it and no exit names it there. Added, since a second leave finds none.
        fn keepSwitchStrandedSteering(agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_stranded_steering") or
                !@hasDecl(@TypeOf(agent.worker), "takeStrandedSteering"))
            {
                return;
            }
            agent.session_persistence.switch_stranded_steering.add(agent.worker.takeStrandedSteering());
        }

        /// The steering `keepSwitchStrandedSteering` took, which the switch then forgets.
        fn takeSwitchStrandedSteering(agent: *AppAgent) worker_runtime.StrandedSteering {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_stranded_steering"))
            {
                return .{};
            }
            const stranded = agent.session_persistence.switch_stranded_steering;
            agent.session_persistence.switch_stranded_steering = .{};
            return stranded;
        }

        /// Closes the session a switch began in, past the switch's last step that can fail before it clears that
        /// conversation, notes that it left, and takes the steering that session owes: from here, a failure leaves
        /// the person nowhere that holds what they typed, saved session or not, and before here the steering stays
        /// with the session's worker, whose next request carries it.
        fn closeSessionForSwitch(app: *App, agent: *AppAgent) void {
            agent.session_persistence.switch_left_session = true;
            keepSwitchStrandedSteering(agent);
            // Every app's `Persistence` has a writable session; only a test app's notice state has none to close.
            if (comptime !@hasField(@TypeOf(agent.session_persistence), "v2")) return;
            closeWritableSession(app, agent);
        }

        /// The input ids a switch kept for a withdrawal it did not need, and its note that it left, which it then
        /// forgets.
        fn forgetSwitchInputIds(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_left_session")) {
                agent.session_persistence.switch_left_session = false;
            }
            if (comptime !@hasField(@TypeOf(agent.session_persistence), "switch_recorded_input_ids")) return;
            agent.session_persistence.switch_recorded_input_ids.clearAndFree(app.alloc);
            agent.session_persistence.switch_recorded_session = .{};
        }

        /// Where a switch that failed left the person, relative to the saved session it began in, whose log holds the recorded
        /// prompts it cleared from the queue, and how many of them it withdrew there.
        const FailedSwitchInputs = struct {
            /// The person is still in that session. Otherwise the switch closed it, and its log keeps the
            /// prompts pending, so a reopen gives them back.
            stayed: bool,
            withdrawn: usize = 0,
        };

        /// Withdraws the root agent's queued prompts that a failed switch counted from the session log that
        /// holds their ids, so a later reopen does not give them back, but only while the person is still in
        /// that session: a switch that closed it, or opened another, leaves them pending there and writes
        /// nothing into another session's log. Forgets the ids either way.
        fn settleFailedSwitchInputs(app: *App, agent: *AppAgent) FailedSwitchInputs {
            if (comptime !runtime_profile.allows(App, .durable_sessions) or
                !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_recorded_input_ids") or
                !@hasField(@TypeOf(agent.session_persistence), "v2"))
            {
                // A host that keeps no session log, such as fx-term.wasm, withdraws nothing, but a switch there
                // that failed after it cleared the conversation has still left it.
                if (comptime agents.hasAgentField(App, "session_persistence") and
                    @hasField(@TypeOf(agent.session_persistence), "switch_left_session"))
                {
                    const left = agent.session_persistence.switch_left_session;
                    agent.session_persistence.switch_left_session = false;
                    return .{ .stayed = !left };
                }
                return .{ .stayed = true };
            }
            const persistence = &agent.session_persistence;
            defer forgetSwitchInputIds(app, agent);
            // The switch began in no saved session, so no log tells whether it went on: the person stays only
            // while the conversation it began in is still there.
            if (!persistence.switch_recorded_session.kept()) return .{ .stayed = !persistence.switch_left_session };
            persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = persistence.v2 orelse return .{ .stayed = false };
            if (!persistence.switch_recorded_session.is(v2.id())) return .{ .stayed = false };
            var withdrawn: usize = 0;
            for (persistence.switch_recorded_input_ids.items) |id| {
                v2.recordInputWithdrawn(id) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_write_failed id={d} err={s} reason=switch_failed", .{ id, @errorName(err) });
                    continue;
                };
                withdrawn += 1;
            }
            return .{ .stayed = true, .withdrawn = withdrawn };
        }

        /// The root agent's queued prompts that the switch counted before it cleared the queue, which it then
        /// forgets: the ones its session log keeps and the ones it does not.
        fn takeSwitchRootQueued(agent: *AppAgent) worker_runtime.PendingUserPrompts {
            var root: worker_runtime.PendingUserPrompts = .{};
            if (comptime !agents.hasAgentField(App, "session_persistence")) return root;
            if (comptime runtime_profile.allows(App, .durable_sessions) and
                @hasField(@TypeOf(agent.session_persistence), "switch_kept_queued_prompts"))
            {
                root.recorded = agent.session_persistence.switch_kept_queued_prompts;
                agent.session_persistence.switch_kept_queued_prompts = 0;
            }
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_unsaved_queued_prompts")) {
                root.unrecorded = agent.session_persistence.switch_unsaved_queued_prompts;
                agent.session_persistence.switch_unsaved_queued_prompts = 0;
            }
            return root;
        }

        /// Says how many prompts that had not started were not sent, how many queued prompts the switch's
        /// subagents had, and what became of the root agent's queued prompts, which the switch had cleared from
        /// the queue before it failed. The worker never had the first, and the switch withdrew their records. Each
        /// sentence follows from where the root's prompts are kept, relative to the session the person is in
        /// now: where the person stayed, the recorded ones are withdrawn and will not come back, and one whose
        /// withdrawal was not written comes back when this session is reopened; where the switch had closed
        /// the session, its log keeps them all, and they come back when it is reopened. The unrecorded ones
        /// never come back (R3.8).
        fn noteDroppedUnstartedPrompt(app: *App, agent: *AppAgent) void {
            var notice = takeSwitchDropped(agent);
            const root = takeSwitchRootQueued(agent);
            const settled = settleFailedSwitchInputs(app, agent);
            if (settled.stayed) {
                const withdrawn = @min(settled.withdrawn, root.recorded);
                notice.here = root.recorded - withdrawn;
                notice.gone = withdrawn + root.unrecorded;
            } else {
                notice.back = root.recorded;
                notice.unsaved = root.unrecorded;
            }
            // Only a switch that left the session took its steering (`closeSessionForSwitch`).
            nameStrandedSteering(&notice, takeSwitchStrandedSteering(agent));
            writePromptsNotice(app, notice);
        }

        /// The prompts a switch dropped before they started and its subagents' queued prompts, which it then
        /// forgets.
        fn takeSwitchDropped(agent: *AppAgent) PromptsNotice {
            var notice: PromptsNotice = .{};
            if (comptime !agents.hasAgentField(App, "session_persistence")) return notice;
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_unstarted_prompts")) {
                notice.unsent = agent.session_persistence.switch_dropped_unstarted_prompts;
                agent.session_persistence.switch_dropped_unstarted_prompts = 0;
            }
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_queued_prompts")) {
                notice.subagent = agent.session_persistence.switch_dropped_queued_prompts;
                agent.session_persistence.switch_dropped_queued_prompts = 0;
            }
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_unconfirmed_prompts")) {
                notice.subagent_unconfirmed = agent.session_persistence.switch_dropped_unconfirmed_prompts;
                agent.session_persistence.switch_dropped_unconfirmed_prompts = 0;
            }
            return notice;
        }

        /// Says on the screen, in one notice, what a close dropped: the prompts the closed agents waited to send,
        /// which no session keeps, the ones their stopped workers had queued or took as steering that no request
        /// carried, and the steering a request carried with no response byte back (R3.8).
        pub fn noteDroppedPrompts(app: *App, dropped: DroppedPrompts) void {
            writePromptsNotice(app, .{
                .unsent = dropped.unsent,
                .dropped = dropped.queued,
                .unconfirmed = dropped.unconfirmed,
                .subagent_unconfirmed = dropped.subagent_unconfirmed,
            });
        }

        fn writePromptsNotice(app: *App, notice: PromptsNotice) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var body_buf: [prompts_notice_max_bytes]u8 = undefined;
            const written = droppedPromptsNotice(&body_buf, notice) catch |err| return tracePromptsNoticeLost(notice, err);
            if (written.len == 0) return;
            app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = written }, true) catch |err| tracePromptsNoticeLost(notice, err);
        }

        fn tracePromptsNoticeLost(notice: PromptsNotice, err: anyerror) void {
            debug_trace.logf("session", "unstarted prompt notice dropped kind=semantic_notice size=1 prompts={d} back_queued={d} here_queued={d} gone_queued={d} unsaved_queued={d} unconfirmed={d} subagent_unconfirmed={d} subagent_queued={d} queued={d} err={s}", .{ notice.unsent, notice.back, notice.here, notice.gone, notice.unsaved, notice.unconfirmed, notice.subagent_unconfirmed, notice.subagent, notice.dropped, @errorName(err) });
        }

        fn stopSubagentsForSwitch(app: *App, agent: *AppAgent) !@import("app_agents_runtime.zig").SwitchStop {
            if (comptime !@hasField(App, "child_agents")) return .{};
            return @import("app_agents_runtime.zig").Runtime(App).stopSubagentsForSwitch(app, agent);
        }

        /// Holds the subagents of `agent`'s tree with `agent`'s own switch hold, so none sends a queued prompt
        /// while the switch waits for `agent`'s turn (R3.8).
        fn holdSubagentsForSwitch(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "child_agents")) return;
            @import("app_agents_runtime.zig").Runtime(App).holdSubagentsForSwitch(app, agent);
        }

        fn releaseSubagentsForSwitch(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "child_agents")) return;
            @import("app_agents_runtime.zig").Runtime(App).releaseSubagentsForSwitch(app, agent);
        }

        /// Says, in the session a switch opened, how many subagent tasks the
        /// switch stopped; the subagents stay in the session it left (D97).
        fn noteStoppedSubagentTasks(app: *App, agent: *AppAgent) !void {
            const stopped = agent.session_persistence.switch_stopped_tasks;
            agent.session_persistence.switch_stopped_tasks = 0;
            if (stopped == 0) return;
            var buf: [128]u8 = undefined;
            const body = if (stopped == 1)
                "stopped 1 running subagent task; the subagent stays in the previous session"
            else
                try std.mem.print(&buf, "stopped {d} running subagent tasks; the subagents stay in the previous session", .{stopped});
            try app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = body }, true);
        }

        /// Whether `agent` is an instance launched after the first, which runs
        /// its own session's preferences, not the app's selection, with this
        /// run's choices laid over them.
        fn isLaterInstance(app: *App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "role")) return false;
            if (agent == &app.main_agent or agent.role != .instance) return false;
            return agent.session_persistence.session_preferences != null;
        }

        /// The provider and model a later instance runs, its model copied,
        /// for the fresh session it starts next (`keepRunPair`); null for the
        /// first. Caller owns the model.
        fn laterInstanceRunPair(app: *App, agent: *AppAgent) !?session_codec.ProviderModel {
            if (!isLaterInstance(app, agent)) return null;
            return .{
                .provider = provider_runtime.providerOf(app, agent),
                .model = try app.alloc.dupe(u8, provider_runtime.modelOf(app, agent)),
            };
        }

        /// A later instance's fresh session runs `pair`, the provider and
        /// model the instance ran: the settings' model for a session that
        /// saved none, `--model`, `--provider`, FX_MODEL, FX_PROVIDER, or a
        /// pick, as the first instance keeps the app's selection across
        /// sessions. The session saves the pair it carried
        /// (`commitRuntimePreferences`).
        fn keepRunPair(app: *App, agent: *AppAgent, pair: session_codec.ProviderModel) !void {
            const preferences = if (agent.session_persistence.session_preferences) |*value| value else return;
            const owned = try app.alloc.dupe(u8, pair.model);
            app.alloc.free(preferences.model);
            preferences.model = owned;
            preferences.provider = pair.provider;
        }

        fn releaseLiveSessionTransitionHold(app: *App, agent: *AppAgent) void {
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (comptime @hasDecl(@TypeOf(app.terminal_input_runtime), "hasDeferredSessionInput") and
                    @hasDecl(@TypeOf(app.terminal_input_runtime), "allowCurrentDeferredSessionInputForReplay"))
                {
                    if (app.terminal_input_runtime.hasDeferredSessionInput()) {
                        app.terminal_input_runtime.allowCurrentDeferredSessionInputForReplay();
                        return;
                    }
                }
            }
            releaseSwitchHolds(app, agent);
        }

        /// Takes `agent`'s session switch hold and holds the subagents of its tree with it. Returns whether this
        /// call took `agent`'s hold, which was not held before. Every hold a switch takes goes through here and
        /// every release through `releaseSwitchHolds`, so no path lets go of `agent` and keeps its subagents
        /// held (R3.8).
        fn takeSwitchHolds(app: *App, agent: *AppAgent) bool {
            const took = if (comptime @hasDecl(@TypeOf(agent.worker), "takeSessionTransitionHold")) agent.worker.takeSessionTransitionHold() else false;
            holdSubagentsForSwitch(app, agent);
            return took;
        }

        /// Lets go of `agent`'s session switch hold and of its subagents' (`takeSwitchHolds`).
        fn releaseSwitchHolds(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "releaseSessionTransitionHold")) agent.worker.releaseSessionTransitionHold();
            releaseSubagentsForSwitch(app, agent);
        }

        pub fn finishDeferredSessionInputReplay(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.pending_live_session_policy != null) return;
            releaseLiveSessionTransitionHold(app, agent);
        }

        pub fn prepareLiveSessionResume(app: *App, agent: *AppAgent) !void {
            try prepareLiveSessionTransition(app, agent, .stop_forget, false);
        }

        pub fn finishLiveSessionResume(app: *App) !void {
            debug_trace.logf("session", "event=live_session_resume_redraw dropped=terminal_screen_and_scrollback reason=switched_session_redraws_conversation", .{});
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.footer);
        }

        fn prepareLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
            preserve_scrollback: bool,
        ) !void {
            // No queued prompt starts from the cancel below until the worker is idle, so the count, the ids, and
            // the cleared queue in `beginLiveSessionCancellation` are all of the same prompts. `/new` holds it
            // already; `/resume` and `/fork` take it here.
            // Nor does a subagent's while the wait below holds for this agent's turn; `stopSubagentsForSwitch`
            // stops them after it.
            const took_hold = takeSwitchHolds(app, agent);
            defer if (took_hold) releaseSwitchHolds(app, agent);
            if (preserve_scrollback) {
                agent.worker.requestCancel();
            } else {
                beginLiveSessionCancellation(app, agent);
            }
            errdefer noteSwitchLosses(app, agent);
            agent.worker.waitUntilIdle();
            try applyIdleLiveSessionTransition(app, agent, background_policy, preserve_scrollback);
        }

        fn beginLiveSessionCancellation(app: *App, agent: *AppAgent) void {
            agent.worker.requestCancel();
            countSwitchRootQueued(app, agent);
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@TypeOf(agent.session_persistence), "switch_deferred_save_failure"))
            {
                if (app.pacer.takeDeferredSaveFailure()) |failure| {
                    if (agent.session_persistence.switch_deferred_save_failure) |previous| {
                        debug_trace.logf(
                            "session",
                            "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                            .{@errorName(previous)},
                        );
                    }
                    agent.session_persistence.switch_deferred_save_failure = failure;
                }
            }
            app_worker_runtime.Runtime(App).clearPacer(app, agent, "session_switch");
            if (comptime @hasDecl(App, "clearPendingSubmissionForSessionTransition")) {
                // A switch can begin its cancellation twice, and only the first finds the prompt.
                const dropped = App.clearPendingSubmissionForSessionTransition(app, agent);
                if (comptime agents.hasAgentField(App, "session_persistence") and
                    @hasField(@TypeOf(agent.session_persistence), "switch_dropped_unstarted_prompts"))
                {
                    agent.session_persistence.switch_dropped_unstarted_prompts += dropped;
                }
            } else {
                if (comptime @hasDecl(App, "clearPendingSubmission")) {
                    App.clearPendingSubmission(app, "session_transition");
                }
                agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
            }
        }

        /// Counts the root agent's queued prompts before a switch clears the queue: the prompts the session log
        /// keeps come back with the session, and the rest are dropped for good. Added, since a second begin
        /// finds the queue empty. The caller holds the session transition, so no counted prompt starts.
        fn countSwitchRootQueued(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_unsaved_queued_prompts") or
                !@hasDecl(@TypeOf(agent.worker), "countPendingUserPrompts"))
            {
                return;
            }
            const persistence = &agent.session_persistence;
            const queued = agent.worker.countPendingUserPrompts();
            if (comptime !runtime_profile.allows(App, .durable_sessions) or
                !@hasField(@TypeOf(agent.session_persistence), "switch_kept_queued_prompts"))
            {
                persistence.switch_unsaved_queued_prompts += queued.total();
                return;
            }
            persistence.switch_kept_queued_prompts += queued.recorded;
            persistence.switch_unsaved_queued_prompts += queued.unrecorded;
            if (comptime !@hasField(@TypeOf(agent.session_persistence), "switch_recorded_input_ids")) return;
            // The saved session the switch began in, so a switch that fails after it closed that session says so
            // even when no prompt has a record there, and the recorded prompts' ids, for the withdrawal a switch
            // that fails while the person is still in it writes. Without the ids such a prompt stays in the log,
            // and the notice says it comes back.
            if (persistence.v2) |v2| persistence.switch_recorded_session.keep(v2.id());
            agent.worker.appendPendingRecordedInputIds(app.alloc, &persistence.switch_recorded_input_ids) catch |err| {
                debug_trace.logf("session", "event=switch_input_ids_unkept err={s}", .{@errorName(err)});
            };
        }

        fn retireLiveSessionCompaction(agent: *AppAgent) void {
            // Called after the worker is idle, before installing the next session.
            const observed = agent.worker.compactionActivitySnapshot();
            if (observed.operation) |op| {
                _ = agent.worker.dismissCompactionActivity(op.id, observed.revision);
            }
        }

        fn clearDiffEntries(agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "diff_entries")) return;
            for (agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
            agent.diff_entries.clearAndFree(std.heap.c_allocator);
        }

        fn applyIdleLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
            preserve_scrollback: bool,
        ) !void {
            // Read before the handoff moves the painted rows; applied only once
            // the switch goes ahead, since a deferred handoff paints again.
            const unpainted_save_failure = unpaintedSaveFailure(agent);
            if (preserve_scrollback) {
                if (comptime @hasField(App, "terminal")) {
                    if (comptime @hasField(@TypeOf(app.terminal), "alternate_screen_owner")) {
                        if (app.terminal.alternate_screen_owner != .none) return error.SessionScrollbackHandoffUnavailable;
                    }
                }
                if (!freshSessionResizeReady(app)) return error.SessionScrollbackHandoffUnavailable;
                // The handoff's frame keeps the terminal's background while a
                // read of it waits to ask, as every frame does
                // (`tests/tla/theme/ThemeReads.tla` FrameBg).
                const keep_terminal_background = if (comptime @hasDecl(App, "keepsTerminalBackground"))
                    app.keepsTerminalBackground()
                else
                    false;
                try app.shell.commitVisibleTranscriptBeforeFreshSession(app.alloc, &app.metrics, keep_terminal_background);
                beginLiveSessionCancellation(app, agent);
            }
            // The switch goes ahead now: a `/model <name>` still waiting for
            // the catalog was for the chat that closes, and the facts loop
            // drops it with a notice. A deferred or cancelled handoff above
            // keeps the chat, and the name with it.
            if (comptime @hasDecl(App, "markHeldModelQueryStale")) app.markHeldModelQueryStale();
            carryUnpaintedSaveFailure(agent, unpainted_save_failure);
            errdefer noteSwitchLosses(app, agent);
            retireLiveSessionCompaction(agent);
            clearCachedSessionTitle(app, agent);
            agent.worker.discardEvents(std.heap.c_allocator);

            if (comptime @hasField(App, "subagents") and
                @hasDecl(@TypeOf(app.subagents), "clearProjection"))
            {
                app.subagents.clearProjection(app.alloc);
            }

            // What the session saved, read before it closes, for a fresh
            // session `installFreshLiveSession` starts next; a resume leaves
            // it to the next transition, which reads it again.
            if (agent.session_persistence.next_session_preferences) |*previous| previous.deinit(app.alloc);
            agent.session_persistence.next_session_preferences = savedPreferences(app, agent);
            // The session's subagents stop before its host joins their slot
            // threads, as /close and quit stop them (D97;
            // `tests/tla/session_manager/Wiring.tla` SwitchEnds).
            const stopped = try stopSubagentsForSwitch(app, agent);
            agent.session_persistence.switch_stopped_tasks = stopped.working;
            // Said in the new session with the agent's own, after the transcript below is cleared (R3.8).
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_unstarted_prompts")) {
                agent.session_persistence.switch_dropped_unstarted_prompts += stopped.dropped.unsent;
            }
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_queued_prompts")) {
                agent.session_persistence.switch_dropped_queued_prompts += stopped.dropped.queued;
            }
            if (comptime @hasField(@TypeOf(agent.session_persistence), "switch_dropped_unconfirmed_prompts")) {
                agent.session_persistence.switch_dropped_unconfirmed_prompts += stopped.dropped.subagent_unconfirmed;
            }
            closeSessionForSwitch(app, agent);
            app.stopStream(agent);
            app.shell.clearTranscript(app.alloc);
            clearDiffEntries(agent);
            agent.session.reset(app.alloc);
            app.input_runtime.inputResetState().resetForSession(app.alloc);
            // A draft a menu set aside, such as the session picker's, goes
            // with the composer and the images it named.
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "dropQueryMenuDraft")) app.input_runtime.dropQueryMenuDraft(app.alloc);
            app.terminal_input_runtime.resetEscapeDecoder();
            app_permission_runtime.Runtime(App).clearSessionGrants(app, agent);
            app.clearPendingImages(agent);
            agent.change_tracker.clear(std.heap.c_allocator);
            diagnostics.resetSession();
            _ = background_policy;
            agent.context_snapshot.deinit(app.alloc);
            // The closed session's close keeps the cancel (`Session.close`),
            // and its "Cancelling…" line went with its transcript.
            if (comptime @hasField(AppAgent, "cancel_notice")) agent.cancel_notice = null;
            if (comptime @hasField(AppAgent, "closing_cancel_notices")) agent.closing_cancel_notices = .{};
            agent.approval_prompt.clear(app.alloc);
            if (comptime @hasField(App, "approval_screen")) {
                app.approval_screen.clear();
            }
            if (comptime @hasDecl(App, "returnLentQuestion")) app.returnLentQuestion();
            agent.question_prompt.discard(app.alloc, "session_reset");
            cancelSessionPicker(app, agent);
            agent.session_persistence.fork_menu.close(app.alloc);
            invalidateSessionPickerCaches(agent);
        }

        fn finishLiveSessionTransition(app: *App) !void {
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);
            try app.writeTranscriptClassified(welcome, true, .welcome);
            app.shell.render_requests.request(.footer);
            try shell_runtime.requestRedraw(&app.shell, &app.metrics, .replay_viewport);
        }

        /// When a launch's resume brings the session's host group back:
        /// with the startup instances, or once the picker opens the session
        /// the person chose.
        pub const GroupRestore = enum { at_startup, on_pick };

        pub fn resumeRequestedSession(app: *App, agent: *AppAgent) !GroupRestore {
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                if (app.requested_resume) |target| switch (target) {
                    .id => |session_id| return resumeLaunchSession(app, agent, session_id),
                    else => {},
                };
            }
            return resumeRequestedSessionWithNotice(app, agent, .session);
        }

        /// A launch that names a session, such as `fx --resume <id>`, first
        /// reads the folder the session works in, without its lock, as the
        /// picker's open does (D112). One lockless peek of one session, so
        /// the launch's cost does not grow with saved sessions (R2.2).
        fn resumeLaunchSession(app: *App, agent: *AppAgent, session_id: []const u8) !GroupRestore {
            const v2_store = agent.session_persistence.v2_store orelse return resumeRequestedSessionWithNotice(app, agent, .session);
            const saved = session_adapter.sessionFolder(v2_store, app.alloc, session_id) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    // The resume reports a session it cannot read.
                    debug_trace.logf("session", "event=launch_folder_unread err={s}", .{@errorName(err)});
                    return resumeRequestedSessionWithNotice(app, agent, .session);
                },
            };
            defer if (saved) |folder| app.alloc.free(folder);
            const saved_real = if (saved) |folder| try io_mod.realFolderAlloc(app.alloc, folder) else null;
            defer if (saved_real) |folder| app.alloc.free(folder);
            const choice = resume_folder.choose(saved, saved_real, app.workspace_root);
            const busy = choice == .elsewhere and v2_store.sessionBusy(session_id);
            switch (resume_folder.planLaunch(choice, busy)) {
                .resume_here => return resumeRequestedSessionWithNotice(app, agent, .session),
                .ask => {
                    var target = app.requested_resume.?;
                    app.requested_resume = null;
                    defer target.deinit(app.alloc);
                    debug_trace.logf("session", "event=launch_folder_question session={s}", .{session_id});
                    try pickLaunchSession(app, agent, session_id, .all_workspaces);
                    return .on_pick;
                },
                .resume_gone => |folder| {
                    const restore = try resumeRequestedSessionWithNotice(app, agent, .session);
                    // A session another fx holds did not open: the picker
                    // shows its busy row instead, and nothing moved.
                    if (restore == .at_startup) try writeLaunchFolderGone(app, folder);
                    return restore;
                },
            }
        }

        /// Opens the picker in `scope` for the launch's session: one that
        /// works in another folder, or one another fx has open. The listing
        /// that shows its row opens it there, as Enter does, so the picker's
        /// folder question or busy row shows on it (`openLaunchPick`). The
        /// launch's first prompt waits for the session the person opens.
        fn pickLaunchSession(app: *App, agent: *AppAgent, session_id: []const u8, scope: SessionPickerScope) !void {
            try openSessionPickerWithScope(app, agent, scope);
            // Set after the listing starts: a launch holds no listing yet, so
            // the first one lands in a later poll.
            agent.session_persistence.session_picker.launch_pick = try app.alloc.dupe(u8, session_id);
            if (comptime agents.hasAgentField(App, "submission")) {
                const waits = agent.submission.launch_prompt != null;
                agent.submission.launch_prompt_waits = waits;
                if (waits and !agent.submission.launch_prompt_session.set(session_id)) {
                    debug_trace.logf("input", "event=launch_prompt_session_unknown bytes={d}", .{session_id.len});
                }
            }
        }

        /// A bare `fx --resume` names no session, so its first prompt is
        /// for none (D112): it waits while the picker shows, and then goes to
        /// the composer of the session the person opens, unsent.
        fn launchPromptWaitsForPick(agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            agent.submission.launch_prompt_waits = agent.submission.launch_prompt != null;
            agent.submission.launch_prompt_session = .{};
        }

        fn writeLaunchFolderGone(app: *App, saved: []const u8) !void {
            var line: std.Io.Writer.Allocating = .init(app.alloc);
            defer line.deinit();
            try resume_folder.writeGone(&line.writer, saved, app.workspace_root);
            try app.writeDomainNotice(.{ .topic = "session", .tone = .information, .body = line.written() }, true);
        }

        /// The update's notice, in the fresh session an update relaunch
        /// opens when the session it handed over had no turn to resume (D81),
        /// drawn on a cleared terminal like a resumed one.
        pub fn writeUpgradeNotice(
            app: *App,
            version: []const u8,
            channel: update_target.Channel,
            previous_revision: []const u8,
            revision: []const u8,
        ) !void {
            try requestUpgradeRelaunchRedraw(app);
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            try writeUpgradeNoticeBody(&body.writer, .{
                .version = version,
                .channel = channel,
                .previous_revision = previous_revision,
                .revision = revision,
            });
            try app.writeDomainNotice(.{ .topic = "", .tone = .success, .body = body.written() }, true);
        }

        /// Plain `fx` points at a turn the session `fx -c` opens left
        /// unfinished, whether or not `fx -c` would send it again on its own.
        /// The check reads the session index, so it waits for the first frame
        /// (`collectInterruptedTurnHint`).
        pub fn queueInterruptedTurnHint(app: *App) void {
            app.main_agent.session_persistence.interrupted_turn_hint_pending = true;
        }

        pub fn collectInterruptedTurnHint(app: *App) void {
            const first = &app.main_agent;
            if (!first.session_persistence.interrupted_turn_hint_pending) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            first.session_persistence.interrupted_turn_hint_pending = false;
            if (!@import("app_agents_runtime.zig").Runtime(App).firstOpen(app)) {
                debug_trace.logf("session", "event=interrupted_turn_hint_dropped reason=first_instance_closed", .{});
                return;
            }
            const v2_store = first.session_persistence.v2_store orelse return;
            if (!session_adapter.hasInterruptedTurn(v2_store, app.alloc, app.workspace_root)) return;
            debug_trace.logf("session", "event=interrupted_turn_hint", .{});
            app_worker_runtime.Runtime(App).pushSemanticNotice(app, first, .{
                .topic = "session",
                .tone = .neutral,
                .body = "Interrupted turn · /resume to continue",
            }) catch |err| {
                debug_trace.logf("session", "event=interrupted_turn_hint_failed err={s}", .{@errorName(err)});
            };
        }

        pub fn resumeRequestedSessionAfterUpgrade(
            app: *App,
            agent: *AppAgent,
            version: []const u8,
            channel: update_target.Channel,
            previous_revision: []const u8,
            revision: []const u8,
        ) !GroupRestore {
            return resumeRequestedSessionWithNotice(app, agent, .{ .upgrade = .{
                .version = version,
                .channel = channel,
                .previous_revision = previous_revision,
                .revision = revision,
            } });
        }

        /// Loads saved session `session_id` into `agent`, as startup's resume
        /// does, for an instance that resuming a host brings back. Run
        /// it in `agent`'s screen context, so its conversation draws into
        /// its own transcript. The first instance's startup alone sets the
        /// terminal's replay anchor and the remembered session.
        pub fn resumeSessionById(app: *App, agent: *AppAgent, session_id: []const u8) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return error.SessionPersistenceUnavailable;
            const v2_store = agent.session_persistence.v2_store orelse return error.SessionPersistenceUnavailable;
            const v2 = try session_adapter.Session.resumeSession(app.alloc, v2_store, .{ .id = session_id }, app.workspace_root, .app);
            try installResumedV2Session(app, agent, v2, .session);
        }

        fn resumeRequestedSessionWithNotice(
            app: *App,
            agent: *AppAgent,
            notice: ResumeNotice,
        ) !GroupRestore {
            const picks = if (app.requested_resume) |target| target == .pick else false;
            if (comptime runtime_profile.allows(App, .js_host_sessions) and
                !runtime_profile.allows(App, .durable_sessions))
            {
                try resumeRequestedJsHostSessionWithNotice(app, agent, notice);
                return if (picks) .on_pick else .at_startup;
            }
            var target = app.requested_resume orelse return .at_startup;
            app.requested_resume = null;
            defer target.deinit(app.alloc);

            const v2_store = agent.session_persistence.v2_store orelse return error.SessionStoreUnavailable;
            const v2_target: session_adapter.Target = switch (target) {
                .pick => {
                    try openSessionPicker(app, agent);
                    launchPromptWaitsForPick(agent);
                    return .on_pick;
                },
                .last => .last,
                // The manager records the session each host last worked in
                // (D104).
                .remembered => .last_opened,
                .id => |session_id| .{ .id = session_id },
                // The launch turns a folder into its ID before the app starts.
                .folder => return error.ResumeFolderUnresolved,
            };
            // A refusal's reason is the launch's exit message
            // (`conversionRefusal`).
            const v2 = session_adapter.Session.resumeSession(app.alloc, v2_store, v2_target, app.workspace_root, .app) catch |err| switch (err) {
                error.SessionBusy => return pickBusyLaunchSession(app, agent, v2_store, v2_target),
                else => return err,
            };
            try installResumedV2Session(app, agent, v2, notice);
            errdefer closeWritableSession(app, agent);
            if (notice == .upgrade) try requestUpgradeRelaunchRedraw(app);
            try app.commitStartupResumeReplayAnchor();
            return .at_startup;
        }

        /// The session the launch names is open in another fx: the picker
        /// opens on its row, which shows the busy row `/resume` shows, with
        /// its retry and its fork. A launch by id lists every folder, since
        /// the session may work in another one; `-c` and `--resume last`
        /// name only sessions of this folder (D112).
        fn pickBusyLaunchSession(app: *App, agent: *AppAgent, v2_store: *session_adapter.Store, target: session_adapter.Target) !GroupRestore {
            const session_id = (try session_adapter.targetSessionId(v2_store, app.alloc, target, app.workspace_root, .app)) orelse return error.SessionBusy;
            defer app.alloc.free(session_id);
            debug_trace.logf("session", "event=launch_session_busy session={s}", .{session_id});
            const scope: SessionPickerScope = if (target == .id) .all_workspaces else .current_workspace;
            try pickLaunchSession(app, agent, session_id, scope);
            return .on_pick;
        }

        /// An update relaunch takes over the previous build's screen. Its
        /// first frame clears the terminal and its scrollback and draws the
        /// conversation from the top, as a resize does, instead of drawing a
        /// second copy below the old one.
        fn requestUpgradeRelaunchRedraw(app: *App) !void {
            debug_trace.logf("session", "event=upgrade_relaunch_redraw dropped=terminal_screen_and_scrollback reason=relaunched_build_redraws_conversation", .{});
            try app.shell.requestTerminalReset(&app.metrics);
        }

        fn resumeRequestedJsHostSession(app: *App, agent: *AppAgent) !void {
            return resumeRequestedJsHostSessionWithNotice(app, agent, .session);
        }

        fn resumeRequestedJsHostSessionWithNotice(
            app: *App,
            agent: *AppAgent,
            notice: ResumeNotice,
        ) !void {
            var target = app.requested_resume orelse return;
            app.requested_resume = null;
            defer target.deinit(app.alloc);

            if (target == .pick) {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped reason=picker_unsupported",
                    .{},
                );
                try continueWithFreshJsHostSessionForResume(app, agent);
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "session picker is unavailable in this host; use --resume last or a session ID",
                }, true);
                return;
            }

            var listed: ?[]js_host_session_store.Metadata = null;
            defer if (listed) |entries| {
                for (entries) |*entry| entry.deinit(app.alloc);
                app.alloc.free(entries);
            };
            const session_id = switch (target) {
                .pick => unreachable,
                .id => |id| id,
                .folder => return error.ResumeFolderUnresolved,
                .remembered, .last => latest: {
                    const entries = agent.session_persistence.js_host_store.list(app.alloc) catch |err| {
                        traceJsHostRestoreFailure("list", null, err);
                        try continueWithFreshJsHostSessionForResume(app, agent);
                        return;
                    };
                    listed = entries;
                    if (entries.len == 0) {
                        debug_trace.logf(
                            "session",
                            "event=js_host_session_restore outcome=dropped reason=missing_record target=last",
                            .{},
                        );
                        try continueWithFreshJsHostSessionForResume(app, agent);
                        return;
                    }
                    var latest_index: usize = 0;
                    for (entries[1..], 1..) |entry, index| {
                        if (entry.updated_at_ms > entries[latest_index].updated_at_ms) {
                            latest_index = index;
                        }
                    }
                    break :latest entries[latest_index].id;
                },
            };

            var loaded = (agent.session_persistence.js_host_store.load(app.alloc, session_id) catch |err| {
                traceJsHostRestoreFailure(jsHostLoadFailureStage(err), session_id, err);
                try continueWithFreshJsHostSessionForResume(app, agent);
                return;
            }) orelse {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped reason=missing_record id={s}",
                    .{session_id},
                );
                try continueWithFreshJsHostSessionForResume(app, agent);
                return;
            };
            var loaded_owned = true;
            defer if (loaded_owned) loaded.deinit(app.alloc);

            // A checkpoint is a turn the page reloaded during: it stopped, and
            // the resume sends its request again once the session is up.
            const resend = loaded.state.recovery_checkpoint != null;
            if (resend) {
                appendCheckpointInterruptedTurn(app, &loaded.state) catch |err| {
                    traceJsHostRestoreFailure("checkpoint", session_id, err);
                    try continueWithFreshJsHostSessionForResume(app, agent);
                    return;
                };
            }

            var display = session_display_metadata.deriveFromHistory(
                app.alloc,
                loaded.state.history,
            ) catch |err| {
                traceJsHostRestoreFailure("display", session_id, err);
                try continueWithFreshJsHostSessionForResume(app, agent);
                return;
            };
            defer display.deinit(app.alloc);
            const resume_model = resumeModel(app, agent, loaded.state.preferences) catch |err| {
                traceJsHostRestoreFailure("model", session_id, err);
                try continueWithFreshJsHostSessionForResume(app, agent);
                return;
            };
            defer if (resume_model) |model| app.alloc.free(model);
            hydrateResumedSession(app, agent, loaded.state, &display, notice, resume_model) catch |err| {
                traceJsHostRestoreFailure("hydrate", session_id, err);
                try continueWithFreshJsHostSessionForResume(app, agent);
                return;
            };

            if (agent.session_persistence.js_host_session) |*owner| owner.deinit(app.alloc);
            agent.session_persistence.js_host_session = .{
                .state = loaded.state,
                .revision = loaded.revision,
            };
            loaded_owned = false;
            loaded = undefined;
            if (agent.session_persistence.launch_choices.any()) commitJsHostSnapshot(app, agent, "preferences", .keep);
            try app.commitStartupResumeReplayAnchor();
            if (resend) {
                // A reload here reads as a close: this host keeps no session log to count crashes in.
                agent.session_persistence.pending_request_resume = .{
                    .record = null,
                    .continues = false,
                };
            }
        }

        /// Appends the turn a reload stopped, built from the checkpoint, and
        /// clears the checkpoint, so the turn is history and its request can
        /// be sent again. The turn copies the checkpoint; the checkpoint is freed.
        fn appendCheckpointInterruptedTurn(app: *App, state: *session_codec.DurableSessionState) !void {
            if (state.recovery_checkpoint == null) return;
            const checkpoint = &state.recovery_checkpoint.?;
            var turn: types.HistoryTurn = .{ .interrupted = .{
                .user = try types.dupeUserTurn(app.alloc, checkpoint.user),
                .terminal_reason = .failed,
                .stopped_by_exit = true,
            } };
            errdefer types.freeHistoryTurn(app.alloc, turn);
            turn.interrupted.execution = try types.dupeExecutionMemory(app.alloc, checkpoint.execution);
            const grown = try app.alloc.alloc(types.HistoryTurn, state.history.len + 1);
            @memcpy(grown[0..state.history.len], state.history);
            grown[state.history.len] = turn;
            app.alloc.free(state.history);
            state.history = grown;
            checkpoint.deinit(app.alloc);
            state.recovery_checkpoint = null;
        }

        /// A resume this host cannot open, or a bare --resume with no picker,
        /// falls back to a fresh session, which the launch did not name, so
        /// the launch's first prompt waits in its composer, unsent, as when a
        /// picker closes without opening one (D112).
        fn continueWithFreshJsHostSessionForResume(app: *App, agent: *AppAgent) !void {
            try continueWithFreshJsHostSession(app, agent);
            launchPromptWaitsForPick(agent);
        }

        fn continueWithFreshJsHostSession(app: *App, agent: *AppAgent) !void {
            agent.session.reset(app.alloc);
            app.shell.clearTranscript(app.alloc);
            clearDiffEntries(agent);
            clearCachedSessionTitle(app, agent);
            forgetRoutedModel(agent);
            try beginFreshJsHostSession(app, agent, null);
            try finishLiveSessionTransition(app);
        }

        fn jsHostLoadFailureStage(err: anyerror) []const u8 {
            return switch (err) {
                error.InvalidDurableField,
                error.InvalidDurableBytes,
                error.InvalidSessionFormat,
                error.InvalidSessionId,
                => "decode",
                else => "load",
            };
        }

        fn traceJsHostRestoreFailure(stage: []const u8, id: ?[]const u8, err: anyerror) void {
            if (id) |session_id| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped stage={s} id={s} err={s}",
                    .{ stage, session_id, @errorName(err) },
                );
            } else {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped stage={s} err={s}",
                    .{ stage, @errorName(err) },
                );
            }
        }

        pub fn startResumedSessionWarmup(app: *App) void {
            if (comptime @hasDecl(App, "startModelCacheWarmup")) app.startModelCacheWarmup();
            // The subagents the session started before count at once, so the
            // footer offers the list before it is first opened.
            if (comptime @hasField(App, "child_agents")) @import("app_agents_runtime.zig").Runtime(App).listRestoredSubagents(app);
        }

        /// Enter on the picker's selected session: starts opening it off the
        /// UI thread (`SessionPickerOpen`), and its row shows it opening
        /// until `pollSessionPickerOpen` installs it or says why it cannot.
        /// While an open runs, Enter does nothing. Returns false when no
        /// session row is selected.
        pub fn resumeSelectedSession(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            const selected_id = picker.selectedId(app.input_runtime.edit_state.input.items) orelse return false;
            const v2_store = agent.session_persistence.v2_store orelse return false;
            const open = &agent.session_persistence.session_picker_open;
            if (open.openingId() != null) {
                debug_trace.logf("session", "event=picker_open_ignored reason=open_in_flight session={s}", .{selected_id});
                return true;
            }
            picker.selection_failure = null;
            const request = try session_persistence.SessionPickerOpen.Request.init(selected_id, app.workspace_root);
            // The pick is the choice, also while the session opens or asks
            // where to work.
            noteConversationChoice(app);
            _ = try open.enter(v2_store, request);
            requestPickerFrame(app);
            return true;
        }

        /// Whether the picker shows the busy row, which `f` forks.
        pub fn sessionPickerOffersFork(agent: *const AppAgent) bool {
            return agent.session_persistence.session_picker.offersFork();
        }

        /// `f` on the busy row: the open forks the selected session, which
        /// another fx has open, and opens the fork, off the UI thread as
        /// Enter's open does. The fork works where the session does, so its
        /// open asks about that folder as any open does (D112).
        pub fn forkSelectedSession(app: *App, agent: *AppAgent) !void {
            if (!sessionPickerOffersFork(agent)) return;
            const picker = &agent.session_persistence.session_picker;
            const selected_id = picker.selectedId(app.input_runtime.edit_state.input.items) orelse return;
            const v2_store = agent.session_persistence.v2_store orelse return;
            const open = &agent.session_persistence.session_picker_open;
            if (open.openingId() != null) return;
            picker.selection_failure = null;
            var request = try session_persistence.SessionPickerOpen.Request.init(selected_id, app.workspace_root);
            request.fork = true;
            noteConversationChoice(app);
            _ = try open.enter(v2_store, request);
            requestPickerFrame(app);
        }

        /// The session the picker shows as opening, for its row.
        fn openingSessionId(agent: *const AppAgent) ?[]const u8 {
            return agent.session_persistence.session_picker_open.openingId();
        }

        /// Esc while a session opens: drops the open, and the picker stays.
        /// Returns whether one was opening.
        pub fn cancelSessionPickerOpen(app: *App, agent: *AppAgent) bool {
            const open = &agent.session_persistence.session_picker_open;
            if (open.openingId() == null) return false;
            open.cancel("escape");
            requestPickerFrame(app);
            return true;
        }

        fn requestPickerFrame(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        pub const FolderAnswer = enum { restart, here, back };

        /// Whether the picker asks where the session it opens works.
        pub fn sessionPickerAsks(agent: *AppAgent) bool {
            return agent.session_persistence.session_picker_open.question != null;
        }

        /// The person's answer to the picker's folder question (D112):
        /// restart fx in the session's folder, open the session here, or go
        /// back to the list. The restart is refused while it would stop
        /// other work here (I5), and the question then says what to do.
        pub fn answerFolderQuestion(app: *App, agent: *AppAgent, answer: FolderAnswer) void {
            const open = &agent.session_persistence.session_picker_open;
            const question = open.asking() orelse return;
            defer requestPickerFrame(app);
            switch (answer) {
                .back => open.dropQuestion("escape"),
                .here => {
                    const v2_store = agent.session_persistence.v2_store orelse return open.dropQuestion("no_store");
                    open.answerHere(v2_store) catch |err| {
                        debug_trace.logf("session", "event=picker_open_failed stage=start err={s}", .{@errorName(err)});
                        const picker = &agent.session_persistence.session_picker;
                        if (picker.active) picker.selection_failure = session_catalog.classifyResumeFailure(err);
                    };
                },
                .restart => {
                    if (folderRestartStopsWork(app)) {
                        debug_trace.logf("session", "event=picker_folder_restart_refused session={s}", .{question.request.session_id});
                        question.refused = true;
                        return;
                    }
                    var relaunch = session_persistence.FolderRelaunch.init(question.folder, question.request.session_id) catch |err| {
                        debug_trace.logf("session", "event=picker_folder_restart_failed err={s}", .{@errorName(err)});
                        question.refused = true;
                        return;
                    };
                    const launch_args: []const []const u8 = if (comptime @hasField(App, "launch_args")) app.launch_args else &.{};
                    relaunch.args = session_persistence.FolderRelaunch.restartArgs(app.alloc, launch_args, chosenPermissionMode(app, agent)) catch |err| {
                        debug_trace.logf("session", "event=picker_folder_restart_failed err={s}", .{@errorName(err)});
                        question.refused = true;
                        return;
                    };
                    debug_trace.logf("session", "event=picker_folder_restart session={s}", .{question.request.session_id});
                    if (comptime @hasField(App, "session_folder_relaunch")) {
                        if (takeWaitingLaunchPrompt(agent, question.request.session_id)) |prompt| {
                            if (prompt.sends) {
                                relaunch.launch_prompt = prompt.text;
                            } else {
                                relaunch.unsent_prompt = prompt.text;
                                relaunch.unsent_named_session = prompt.named_session;
                            }
                        }
                        if (app.session_folder_relaunch) |*old| old.deinit(app.alloc);
                        app.session_folder_relaunch = relaunch;
                    } else relaunch.deinit(app.alloc);
                    open.dropQuestion("restart");
                    if (comptime @hasField(App, "should_exit")) app.should_exit = true;
                },
            }
        }

        /// The mode the person chose for `agent` in this run, which the
        /// folder restart keeps; null when only startup or a profile set it.
        fn chosenPermissionMode(app: *App, agent: *AppAgent) ?types.PermissionMode {
            if (comptime !agents.hasAgentField(App, "permission_mode_chosen")) return null;
            const Permission = app_permission_runtime.Runtime(App);
            if (!Permission.chosenMode(app, agent)) return null;
            return Permission.modeOf(app, agent);
        }

        fn folderRestartStopsWork(app: *App) bool {
            const instances: usize = if (comptime @hasField(App, "child_agents"))
                @import("app_agents_runtime.zig").Runtime(App).openInstanceCount(app)
            else
                1;
            const turn_running = if (comptime @hasDecl(App, "anyTurnRunning")) app.anyTurnRunning() else false;
            return session_persistence.FolderRelaunch.stopsWork(instances, turn_running);
        }

        /// The launch's first prompt while it waits (D112), for the answer or
        /// behind a picker opened before it went, for the restart into
        /// `session_id`: the restart sends it only when it opens the launch's
        /// own session, and prints it otherwise so it is not lost. Null when
        /// no prompt waits. Caller owns the prompt.
        fn takeWaitingLaunchPrompt(agent: *AppAgent, session_id: []const u8) ?session_persistence.FolderRelaunch.Prompt {
            if (comptime !agents.hasAgentField(App, "submission")) return null;
            const prompt = agent.submission.launch_prompt orelse return null;
            // Set at launch, so a pick that moved the prompt to wait does not
            // turn a plain launch's prompt into one the launch named no
            // session for.
            const named_session = agent.submission.launch_prompt_has_session;
            agent.submission.launch_prompt = null;
            agent.submission.launch_prompt_waits = false;
            const sends = agent.submission.launch_prompt_session.is(session_id);
            debug_trace.logf("input", "event=launch_prompt_to_restart sends={} named_session={} prompt_bytes={d}", .{ sends, named_session, prompt.len });
            return .{ .text = prompt, .sends = sends, .named_session = named_session };
        }

        /// One loop turn of the picker's open: takes a finished worker
        /// stage, or replays a slice of the session's newest cycle, and
        /// installs the session once its transcript is finalized
        /// (`tests/tla/session_picker/SessionOpen.tla`).
        pub fn pollSessionPickerOpen(app: *App, agent: *AppAgent) !void {
            const open = &agent.session_persistence.session_picker_open;
            if (open.replaying()) |task| {
                advancePickerReplay(app, agent, task) catch |err| failPickerOpen(app, agent, task, err);
                return;
            }
            const task = open.completed() orelse return;
            switch (session_persistence.SessionPickerOpen.planDone(task.abandoned, task.stage, task.failure, task.other_folder != null)) {
                .drop => {
                    debug_trace.logf("session", "event=picker_open_dropped reason=cancelled stage={s} session={s}", .{ @tagName(task.stage), task.request.session_id });
                    finishPickerOpen(app, agent);
                },
                .fail => failPickerOpen(app, agent, task, task.failure.?),
                .ask => {
                    debug_trace.logf("session", "event=picker_folder_question session={s}", .{task.request.session_id});
                    open.ask() catch |err| return failPickerOpen(app, agent, task, err);
                    requestPickerFrame(app);
                },
                .replay => {
                    if (comptime !@hasDecl(App, "beginResumeProjection")) {
                        // A host without a detached transcript replays into
                        // its live one as it installs.
                        return installDetached(app, agent, null);
                    }
                    _ = open.beginReplay();
                    const replay = PickerReplay.create(app, agent, task) catch |err| return failPickerOpen(app, agent, task, err);
                    task.replay = .{ .state = replay, .finalize_fn = PickerReplay.finalize, .deinit_fn = PickerReplay.destroy };
                    advancePickerReplay(app, agent, task) catch |err| failPickerOpen(app, agent, task, err);
                },
                .install => installDetached(app, agent, @ptrCast(@alignCast(task.replay.?.state))),
            }
        }

        fn installDetached(app: *App, agent: *AppAgent, replay: ?*PickerReplay) void {
            const task = agent.session_persistence.session_picker_open.detach();
            defer task.destroy();
            installPickedSession(app, agent, task, replay) catch |err| reportPickerOpenFailure(app, agent, task, err);
            requestPickerFrame(app);
        }

        /// Frees the finished open and starts the one queued behind it.
        fn finishPickerOpen(app: *App, agent: *AppAgent) void {
            agent.session_persistence.session_picker_open.finish() catch |err| {
                debug_trace.logf("session", "event=picker_open_failed stage=start err={s}", .{@errorName(err)});
                const picker = &agent.session_persistence.session_picker;
                if (picker.active) picker.selection_failure = session_catalog.classifyResumeFailure(err);
            };
            requestPickerFrame(app);
        }

        /// The open failed before its install: its row says why, the picker
        /// stays, and the open session is as it was.
        fn failPickerOpen(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task, err: anyerror) void {
            reportPickerOpenFailure(app, agent, task, err);
            finishPickerOpen(app, agent);
        }

        /// The row says why the open failed while it is still the selected
        /// row. Once the selection moved, a notice that names the session
        /// says it; once the install closed the picker, a notice does too.
        fn reportPickerOpenFailure(app: *App, agent: *AppAgent, task: *const session_persistence.SessionPickerOpen.Task, err: anyerror) void {
            debug_trace.logf("session", "event=picker_open_failed stage={s} session={s} err={s}", .{ @tagName(task.stage), task.request.session_id, @errorName(err) });
            noteConversionProblem(app, task.store, err);
            const picker = &agent.session_persistence.session_picker;
            const failure = session_catalog.classifyResumeFailure(err);
            const still_selected = if (picker.selectedId(app.input_runtime.edit_state.input.items)) |selected| std.mem.eql(u8, selected, task.request.session_id) else false;
            if (still_selected) {
                picker.selection_failure = failure;
                return;
            }
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const moved: ?[]u8 = if (picker.active) movedSelectionFailureNotice(app.alloc, picker, task.request.session_id, failure) catch null else null;
            defer if (moved) |text| app.alloc.free(text);
            const body = if (picker.active)
                moved orelse session_catalog.resumeFailureText(failure)
            else
                config_runtime.sessionConnectionNotice(err) orelse config_runtime.modelNotSelectedMessage(err) orelse "Unable to resume selected session.";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("session", "event=picker_open_notice_dropped err={s}", .{@errorName(write_err)});
        }

        /// The failure of an open whose row is no longer selected, naming
        /// the session by its title while the picker lists it. Caller owns it.
        fn movedSelectionFailureNotice(alloc: Allocator, picker: *const session_persistence.SessionPicker, session_id: []const u8, failure: session_catalog.ResumeFailure) ![]u8 {
            const title = for (picker.summaries.items) |summary| {
                if (std.mem.eql(u8, summary.id, session_id)) break session_catalog.displayTitle(summary);
            } else session_id;
            // A saved title is outside text (R4.6).
            const safe_title = try text_utils.dupeTerminalSafeText(alloc, title);
            defer alloc.free(safe_title);
            return alloc.print("{s}: {s}", .{ safe_title, session_catalog.resumeFailureText(failure) });
        }

        /// The picker's replay of the opening session's newest cycle into a
        /// detached transcript, a few turns per loop turn, which the worker
        /// then finalizes. Nothing here touches the open session.
        const PickerReplay = struct {
            alloc: Allocator,
            projection: resume_projection.ResumeProjection,
            labels: HistoricalSessionLabels,
            display: session_display_metadata.DisplayMetadata,
            /// The agent's diff id when the replay began: the projection
            /// numbers its diffs from it.
            first_diff_id: u32,
            /// The edits the opening session made, which the agent's tracker
            /// takes when the session installs.
            resumed_edits: change_tracker.ChangeTracker = .{},
            notice_written: bool = false,
            has_prior_turns: bool = false,
            next: usize = 0,
            replay_ns: i128 = 0,
            longest_slice_ns: i128 = 0,

            fn create(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task) !*PickerReplay {
                const resumed = &task.resumed.?;
                const self = try app.alloc.create(PickerReplay);
                errdefer app.alloc.destroy(self);
                var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                    .{ .present = true, .title = try app.alloc.dupe(u8, title) }
                else
                    try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
                errdefer display.deinit(app.alloc);
                var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, io_mod.milliTimestamp(), agent.next_diff_id);
                errdefer projection.deinit();
                // As `syncTranscriptWindowSaveMode` sets it for a saved
                // session, before the replay copies the window's retention.
                try projection.runtime.setTranscriptWindowSaved(app.alloc, true);
                self.* = .{
                    .alloc = app.alloc,
                    .projection = projection,
                    .labels = .{ .workspace_root = app.workspace_root },
                    .display = display,
                    .first_diff_id = agent.next_diff_id,
                };
                return self;
            }

            fn finalize(state: *anyopaque) anyerror!void {
                const self: *PickerReplay = @ptrCast(@alignCast(state));
                try self.projection.finalize();
            }

            fn destroy(state: *anyopaque) void {
                const self: *PickerReplay = @ptrCast(@alignCast(state));
                self.projection.deinit();
                self.resumed_edits.deinit(std.heap.c_allocator);
                self.labels.deinit(self.alloc);
                self.display.deinit(self.alloc);
                self.alloc.destroy(self);
            }
        };

        /// What the opened session's first line says: that it resumed, or
        /// that it is a fork, with how to resume the session it copies.
        fn pickedNotice(task: *const session_persistence.SessionPickerOpen.Task) ResumeNotice {
            return if (task.forked_id != null) .{ .fork = task.request.session_id } else .session;
        }

        /// One loop turn of the picker's replay; after its last turn the
        /// worker finalizes the transcript.
        fn advancePickerReplay(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task) !void {
            if (comptime !@hasDecl(App, "beginResumeProjection")) return;
            const replay: *PickerReplay = @ptrCast(@alignCast(task.replay.?.state));
            var sink = DetachedHistorySink(resume_projection.ResumeProjection){
                .app = app,
                .projection = &replay.projection,
                .labels = &replay.labels,
                .agent = agent,
                .session = task.session,
                .resumed_edits = &replay.resumed_edits,
            };
            // A saved call's relative path names a file here only when the
            // session never ran elsewhere.
            setSavedCallsRoot(app, if (task.ran_only_here) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            const slice_started_ns = io_mod.nanoTimestamp();
            if (!replay.notice_written) {
                try writeResumeNotice(app, &sink, &replay.display, pickedNotice(task));
                // What the conversion said goes out with the install, in
                // the one history write: a notice appended after it would
                // write a large session's history again.
                for (task.notices.items) |text| try sink.appendNotice(.{ .topic = "session", .tone = .information, .body = text });
                task.clearNotices();
                replay.notice_written = true;
            }
            const turns = task.cycle.items;
            while (replay.next < turns.len) {
                try replayHistoryToSinkIncremental(app, agent, &sink, turns[replay.next..][0..1], &replay.has_prior_turns, &replay.labels);
                replay.next += 1;
                if (io_mod.nanoTimestamp() - slice_started_ns >= archive_replay_slice_ns) break;
            }
            const slice_ns = io_mod.nanoTimestamp() - slice_started_ns;
            replay.replay_ns += slice_ns;
            replay.longest_slice_ns = @max(replay.longest_slice_ns, slice_ns);
            if (replay.next < turns.len) return;
            try agent.session_persistence.session_picker_open.startFinalize();
        }

        /// Makes the opened session the open one, in one step on the UI
        /// thread: the session the picker replaced closes only here. A host
        /// without `replay` replays into its live transcript.
        fn installPickedSession(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task, replay: ?*PickerReplay) !void {
            if (comptime @hasDecl(App, "beginResumeProjection")) {
                // A turn of the open session numbered a diff meanwhile, so
                // the replay's diff ids would collide with it.
                if (replay.?.first_diff_id != agent.next_diff_id) return error.SessionPickerOpenStale;
            }
            // Every check that can refuse the open runs here, before the open
            // session closes, so a refusal keeps it as it was
            // (`tests/tla/session_picker/SessionOpen.tla` OldKeptUntilInstall).
            const resume_model = try resumeModel(app, agent, task.resumed.?.state.preferences);
            defer if (resume_model) |model| app.alloc.free(model);
            const startup_pick = if (comptime @hasDecl(App, "takeStartupPickerGroupRestore")) app.takeStartupPickerGroupRestore(agent) else false;
            try app.prepareLiveSessionResume(agent);
            errdefer noteSwitchLosses(app, agent);
            var resumed = task.resumed.?;
            task.resumed = null;
            defer resumed.deinit(std.heap.c_allocator);
            const v2 = task.takeSession();
            closeWritableSession(app, agent);
            agent.session_persistence.v2 = v2;
            errdefer closeWritableSession(app, agent);
            syncTranscriptWindowSaveMode(app, agent);
            setSavedCallsRoot(app, if (task.ran_only_here) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            const previous_provider = provider_runtime.providerOf(app, agent);
            try restoreResumedAgentState(app, agent, resumed.state, resume_model);
            if (comptime @hasDecl(App, "beginResumeProjection")) {
                const held = replay.?;
                if (held.display.present) try setCachedSessionTitle(app, agent, held.display.title);
                try app.installResumeProjection(agent, &held.projection, task.holds_previous_cycle);
                if (resumedEditsOf(agent)) |tracker| tracker.adoptResumedPaths(std.heap.c_allocator, &held.resumed_edits);
                setResumedArchiveBoundary(agent, .{ .holds_previous_cycle = task.holds_previous_cycle, .cut = task.cycle_cut });
                debug_trace.logf("session", "event=picker_open_installed session={s} turns={d} read_us={d} replay_us={d} longest_slice_us={d} finalize_us={d} total_us={d}", .{
                    v2.id(),
                    task.cycle.items.len,
                    @divTrunc(task.read_ns, std.time.ns_per_us),
                    @divTrunc(held.replay_ns, std.time.ns_per_us),
                    @divTrunc(held.longest_slice_ns, std.time.ns_per_us),
                    @divTrunc(task.finalize_ns, std.time.ns_per_us),
                    @divTrunc(io_mod.nanoTimestamp() - task.started_ns, std.time.ns_per_us),
                });
            } else {
                var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                    .{ .present = true, .title = try app.alloc.dupe(u8, title) }
                else
                    try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
                defer display.deinit(app.alloc);
                var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
                defer labels.deinit(app.alloc);
                var sink = LiveHistorySink(App){ .app = app, .agent = agent, .resumed_edits = resumedEditsOf(agent) };
                _ = try replayWithResumeNotice(app, agent, &sink, &display, pickedNotice(task), resumed.state.history, &labels);
            }
            if (comptime @hasDecl(App, "restoreSessionCredential")) {
                try app.restoreSessionCredential(previous_provider);
            }
            enableSessionStores(app, agent);
            syncTranscriptArchiveAvailable(app, agent);
            noteInterruptedRequest(agent, v2);
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                try schedulePendingAcceptedInputsRestore(agent, v2);
            }
            startResumedSessionWarmup(app);
            try app.finishLiveSessionResume();
            try noteStoppedSubagentTasks(app, agent);
            noteSwitchDroppedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
            // What the conversion said shows in the session it opened, never
            // the one open before (`SessionOpen.tla` OldKeptUntilInstall). A
            // replay into a detached transcript has written it already.
            task.showNotices(.{ .context = app, .emit = conversionNotice });
            // The launch's first prompt goes in the launch's own session; any
            // other session the person opened gets it in its composer, unsent
            // (D112), as a picker that opens none does. A plain launch's
            // prompt was for the new session it opened, which this replaces.
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.launch_prompt != null) {
                    agent.submission.launch_prompt_waits = !agent.submission.launch_prompt_session.is(v2.id());
                }
            }
            startPickedSessionWork(app, agent, startup_pick);
        }

        /// Starts the work of a session the picker installed. The startup
        /// picker's host group comes back first: it puts back the profile the
        /// session ran in, with its permission mode. Only then does the
        /// request the session left unfinished go to the running worker, so
        /// none of its tool calls runs under the mode fx started in, as a
        /// launch's own resume orders them (`launchStartupInstances`, then
        /// `startPendingResume`).
        fn startPickedSessionWork(app: *App, agent: *AppAgent, startup_pick: bool) void {
            if (startup_pick) {
                if (comptime @hasDecl(App, "restoreStartupPickerGroup")) app.restoreStartupPickerGroup();
            }
            startPendingResume(app, agent);
        }

        /// Opens `/fork`'s menu of the session's prompts with the row below
        /// the newest one selected, which forks the session as it stands
        /// (D119), or says why it cannot (D58).
        pub fn openForkMenu(app: *App, agent: *AppAgent) !void {
            const v2 = agent.session_persistence.v2 orelse return app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = "/fork needs a saved session",
            }, true);
            if (agent.stream.active) return showForkWaitsForTurn(app);
            const points = v2.forkPoints(app.alloc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A damaged line hides prompts the menu would offer; the
                // session itself stays open, and the person hears why.
                error.InvalidSessionFormat => return app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .warning,
                    .body = fork_unreadable_notice,
                }, true),
                else => |other| return other,
            };
            if (points.len == 0) {
                session_adapter.Session.freeForkPoints(app.alloc, points);
                return status_note.showOn(app, .{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "nothing to fork yet",
                });
            }
            const menu = &agent.session_persistence.fork_menu;
            menu.close(app.alloc);
            menu.* = .{ .points = points, .selected = points.len };
            app.shell.render_requests.request(.footer);
        }

        /// A turn's lines are whole only once it ends, so a fork of the
        /// session as it stands waits for it, as `/fork` itself does (D119).
        fn showForkWaitsForTurn(app: *App) !void {
            return status_note.showOn(app, .{
                .topic = "session",
                .tone = .neutral,
                .body = "/fork is available once the current turn finishes",
            });
        }

        pub const ForkMenuOutcome = union(enum) {
            /// The menu stays open: it asks its question, or the fork waits
            /// for the running turn to end.
            menu_open,
            /// Forked before a prompt: its text, for the composer; caller owns it.
            before_prompt: []u8,
            /// Forked as the session stands; the composer keeps what it holds.
            as_it_stands,
        };

        /// Enter on `/fork`'s menu, and the answer to its question (D97). On
        /// the rows, Enter (`bring` null) asks whether the fork takes copies
        /// of the subagents the session had at the chosen point, or forks at
        /// once when it had none to copy. The answer forks with a copy of
        /// each of them or of none. The row below the newest prompt forks
        /// only while no turn runs, and says so otherwise (D119).
        pub fn submitForkMenu(app: *App, agent: *AppAgent, bring: ?bool) !ForkMenuOutcome {
            // The fork is the choice, also while it asks about subagents.
            noteConversationChoice(app);
            const menu = &agent.session_persistence.fork_menu;
            if (menu.forksAsItStands() and agent.stream.active) {
                // A turn started while the menu was open. A question it asked
                // closes, so every key and a sign-in picker it covered work
                // again, and Enter asks again once the turn ends.
                menu.dropQuestion(app.alloc);
                app.shell.render_requests.request(.footer);
                try showForkWaitsForTurn(app);
                return .menu_open;
            }
            if (menu.question) |children| {
                const yes = bring orelse return .menu_open;
                if (!yes) return try forkAtSelection(app, agent, &.{});
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                var copies: std.ArrayList(session_adapter.Session.ChildCopy) = .empty;
                for (children) |child| {
                    if (!subagent_child_state.copyableAtFork(child)) continue;
                    try copies.append(arena.allocator(), try subagent_child_state.forkCopy(arena.allocator(), child));
                }
                return try forkAtSelection(app, agent, copies.items);
            }
            const source = agent.session_persistence.v2 orelse return error.SessionStoreUnavailable;
            // The question, the preferences, and the fork all read the point
            // pinned here, though the session grows while the question waits.
            if (menu.forksAsItStands()) menu.pinned = (try source.pinNow()).pinned;
            errdefer menu.pinned = null;
            const children = try source.forkChildren(app.alloc, menu.target());
            if (copyableCount(children) == 0) {
                session_adapter.freeChildren(app.alloc, children);
                return try forkAtSelection(app, agent, &.{});
            }
            menu.question = children;
            app.shell.render_requests.request(.footer);
            return .menu_open;
        }

        /// Forks the session at the fork menu's selected row, with `copies`
        /// of its subagents (D97), and switches to the fork, which opens
        /// before the source closes (D58), or, while the source's turn waits
        /// for a sign-in, shows it in an instance of its own and keeps the
        /// source and that turn (`opensForksInInstances`). A fork before a
        /// prompt gives back that prompt's text for the composer, which the
        /// caller owns.
        fn forkAtSelection(app: *App, agent: *AppAgent, copies: []const session_adapter.Session.ChildCopy) !ForkMenuOutcome {
            const menu = &agent.session_persistence.fork_menu;
            const points = menu.points;
            const at = menu.target();
            const outcome: ForkMenuOutcome = switch (at) {
                .before_turn => .{ .before_prompt = try app.alloc.dupe(u8, points[menu.selected].prompt) },
                .now, .pinned => .as_it_stands,
            };
            errdefer if (outcome == .before_prompt) app.alloc.free(outcome.before_prompt);
            // `copies` borrow the question's children until the fork is made.
            const question = menu.question;
            menu.* = .{};
            defer session_adapter.Session.freeForkPoints(app.alloc, points);
            defer if (question) |children| session_adapter.freeChildren(app.alloc, children);
            const source = agent.session_persistence.v2 orelse return error.SessionStoreUnavailable;
            const source_id = try app.alloc.dupe(u8, source.id());
            defer app.alloc.free(source_id);
            // A fork takes the preferences the source had at its fork point.
            // When they saved no model, it forks only while its provider has
            // one now, as a resume does (`resumeModel`); the refusal comes
            // before the fork exists and before the source closes
            // (`tests/tla/session_picker/SessionOpen.tla` OldKeptUntilInstall).
            {
                var fork_preferences = try source.forkPreferences(app.alloc, at);
                defer fork_preferences.deinit(app.alloc);
                if (try resumeModel(app, agent, fork_preferences)) |model| app.alloc.free(model);
            }
            const fork = try source.fork(app.alloc, .{
                .at = at,
                .workspace = app.workspace_root,
                .host = .app,
                .title = cachedSessionTitle(agent),
                .children = copies,
            });
            var fork_owned = true;
            errdefer if (fork_owned) fork.close();
            if (comptime opensForksInInstances()) {
                if (app.agentWaitsForSignIn(agent)) {
                    if (comptime turn_capture.supported) {
                        if (agent.session_persistence.workspace_capture) agent.session_persistence.startForkCaptureCopy(app.alloc, fork.store.home, source_id, fork, copies);
                    }
                    const fork_id = try app.alloc.dupe(u8, fork.id());
                    defer app.alloc.free(fork_id);
                    fork_owned = false;
                    fork.close();
                    try app.openForkInInstance(agent, fork_id, source_id);
                    return outcome;
                }
            }
            try app.prepareLiveSessionResume(agent);
            errdefer noteSwitchLosses(app, agent);
            fork_owned = false;
            // The fork is committed: it keeps the source's captures from
            // retention (D98), copied off the UI thread. `copies` and the fork
            // are read here, before the install takes the fork.
            if (comptime turn_capture.supported) {
                if (agent.session_persistence.workspace_capture) agent.session_persistence.startForkCaptureCopy(app.alloc, fork.store.home, source_id, fork, copies);
            }
            try installResumedV2Session(app, agent, fork, .{ .fork = source_id });
            startResumedSessionWarmup(app);
            try app.finishLiveSessionResume();
            try noteStoppedSubagentTasks(app, agent);
            noteSwitchDroppedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
            return outcome;
        }

        /// A `/fork` while `agent`'s turn waits for a sign-in leaves that turn
        /// to go on in its own session, which the sign-in continues
        /// (`continueRequestsWaitingForSignIn` in `app_auth_runtime.zig`):
        /// the fork opens in an instance of its own, on screen. Every other
        /// fork switches `agent` to it in place. An app that opens no
        /// instances, such as a test app, always forks in place.
        fn opensForksInInstances() bool {
            return @hasDecl(App, "openForkInInstance") and @hasDecl(App, "agentWaitsForSignIn");
        }

        /// Opens fork `fork_id` of `source_id` in `agent`, a new instance's,
        /// with the fork's notice, as an in-place fork shows it.
        pub fn resumeForkById(app: *App, agent: *AppAgent, fork_id: []const u8, source_id: []const u8) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return error.SessionPersistenceUnavailable;
            const v2_store = agent.session_persistence.v2_store orelse return error.SessionPersistenceUnavailable;
            const v2 = try session_adapter.Session.resumeSession(app.alloc, v2_store, .{ .id = fork_id }, app.workspace_root, .app);
            try installResumedV2Session(app, agent, v2, .{ .fork = source_id });
        }

        /// Makes `v2` the open session, taking ownership, and restores the app
        /// from it through v1's state.
        fn installResumedV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session, notice: ResumeNotice) !void {
            var v2_owned = true;
            errdefer if (v2_owned) v2.close();
            var resumed = try v2.durableState(app.alloc, app.workspace_root);
            defer resumed.deinit(app.alloc);
            var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                .{ .present = true, .title = try app.alloc.dupe(u8, title) }
            else
                try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
            defer display.deinit(app.alloc);
            // Before the open session closes, so a refusal keeps it.
            const resume_model = try resumeModel(app, agent, resumed.state.preferences);
            defer if (resume_model) |model| app.alloc.free(model);

            closeWritableSession(app, agent);
            agent.session_persistence.v2 = v2;
            v2_owned = false;
            errdefer closeWritableSession(app, agent);
            // Before the replay: the resume projection copies the window's
            // retention, so the whole newest cycle comes back.
            syncTranscriptWindowSaveMode(app, agent);
            // A saved call's path relative to its workspace names a file here
            // only when the session never ran elsewhere. A fork's turns can
            // come from another session's workspace.
            setSavedCallsRoot(app, if (notice != .fork and try v2.ranOnlyIn(app.workspace_root)) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            try hydrateResumedSession(app, agent, resumed.state, &display, notice, resume_model);
            enableSessionStores(app, agent);
            syncTranscriptArchiveAvailable(app, agent);
            // A fork is a new session: it continues nothing on its own.
            if (notice != .fork) {
                noteInterruptedRequest(agent, v2);
                if (comptime runtime_profile.allows(App, .durable_sessions)) {
                    try schedulePendingAcceptedInputsRestore(agent, v2);
                }
            }
        }

        fn schedulePendingAcceptedInputsRestore(agent: *AppAgent, v2: *session_adapter.Session) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const reader = v2.pendingInputsReader();
            try agent.session_persistence.pending_input_restore.queue(v2.id(), reader);
        }

        /// The resumed flow's first frame has not committed yet, or a frame
        /// is still being repaired.
        fn resumeHandoffPending(app: *const App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            const Shell = @TypeOf(app.shell);
            if (comptime @hasField(Shell, "flow_unwritten")) {
                if (app.shell.flow_unwritten) return true;
            }
            if (comptime @hasDecl(Shell, "transcriptCommitDiagnostic")) {
                if (app.shell.transcriptCommitDiagnostic().state == .recovering) return true;
            }
            return false;
        }

        /// Starts a queued pending-input restore once the first frame is on
        /// screen, holds a finished result until the resume handoff commits,
        /// and applies it on the main loop.
        pub fn pollPendingInputRestore(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const restore = &agent.session_persistence.pending_input_restore;
            restore.reapRetired();
            if (restore.state == .queued) {
                if (comptime @hasField(App, "shell")) {
                    if (app.shell.render_requests.hasReason(.first_frame)) return;
                }
                restore.startQueued() catch |err| {
                    debug_trace.logf("session", "event=pending_input_restore_start_failed err={s}", .{@errorName(err)});
                    return;
                };
            }
            const ready_session_id = restore.readySessionId() orelse return;
            const active_id = activeSessionId(agent);
            if (active_id == null or !std.mem.eql(u8, active_id.?, ready_session_id)) {
                const stale = restore.takeCompleted() orelse return;
                defer stale.deinit();
                try applyPendingInputRestore(app, agent, stale);
                return;
            }
            if (resumeHandoffPending(app)) return;
            // While a key entry holds the composer, as a key field's line
            // does until its key saves, prompts added to it would end the
            // field mid-key or leave with the line. They wait in the log
            // until the entry lets the composer go.
            if (provider_picker_runtime.Runtime(App).keyEntryHoldsComposer(app)) return;
            const task = restore.takeCompleted() orelse return;
            defer task.deinit();
            try applyPendingInputRestore(app, agent, task);
        }

        /// Keeps the main conversation's unsent box text in its session's
        /// draft file, off the input path (`draft_saver.zig`), and puts a
        /// kept draft back in an empty box once its session opens. Only the
        /// window that writes the session has `v2`, so only it writes or
        /// removes the draft. A box that a menu borrows or that shows a
        /// history entry is not the person's draft, so it is left alone.
        pub fn collectDraft(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "input_runtime") or !@hasField(App, "workspace_root") or !@hasDecl(App, "input_limits")) return;
            if (agent != &app.main_agent) return;
            const v2 = agent.session_persistence.v2 orelse return;
            const saver = &agent.session_persistence.draft;
            const key = v2.draftKey();
            const max_bytes = App.input_limits.composer_bytes;
            const now_ms = io_mod.milliTimestamp();
            if (saver.bindsAnother(key)) {
                const folder = v2.draftFolder(app.alloc, app.workspace_root) catch |err| {
                    debug_trace.logf("draft", "event=folder_unknown err={s}", .{@errorName(err)});
                    return;
                };
                defer app.alloc.free(folder);
                // A new session's folder is the workspace's, which another
                // window starting a new session there shares.
                saver.bind(key, folder, !v2.saved(), max_bytes, now_ms) catch |err| {
                    debug_trace.logf("draft", "event=bind_failed err={s}", .{@errorName(err)});
                    return;
                };
            }
            const input = &app.input_runtime;
            if (input.composer_history.activeIndex() != null or input.modelPickerHoldingDraft() != null) return;
            const folder = saver.folder.?;
            if (saver.takeOffered()) |text| {
                defer std.heap.c_allocator.free(text);
                restoreDraft(app, text) catch |err| {
                    debug_trace.logf("draft", "event=restore_failed bytes={d} err={s}", .{ text.len, @errorName(err) });
                };
            }
            const expanded = paste_blocks.expand(app.alloc, input.edit_state.input.items, input.entities.pasted_blocks.items) catch |err| {
                debug_trace.logf("draft", "event=expand_failed err={s}", .{@errorName(err)});
                return;
            };
            defer if (expanded.owned) app.alloc.free(expanded.text);
            saver.note(expanded.text, now_ms);
            saver.poll(folder, expanded.text, max_bytes, now_ms);
        }

        /// Puts a kept draft back in the box: in place of an empty box, or
        /// after what the person typed meanwhile, so neither is lost.
        fn restoreDraft(app: *App, text: []const u8) !void {
            const input = &app.input_runtime;
            const existing_len = input.edit_state.input.items.len;
            if (existing_len == 0 and input.entities.pasted_blocks.items.len == 0) {
                try input.textReplacementState().replace(app.alloc, text);
            } else {
                _ = input.edit_state.setCursor(existing_len);
                const suffix = try std.mem.concat(app.alloc, u8, &.{ "\n\n", text });
                defer app.alloc.free(suffix);
                try input.insertionState().insertSlice(app.alloc, suffix);
            }
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            debug_trace.logf("draft", "event=restored bytes={d} appended={}", .{ text.len, existing_len > 0 });
        }

        /// The exit keeps the box's last text itself, after any write that
        /// runs, so the words typed just before a quit survive it.
        pub fn flushDraftForExit(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "input_runtime") or !@hasDecl(App, "input_limits")) return;
            const saver = &agent.session_persistence.draft;
            const folder = saver.folder orelse return;
            if (agent.session_persistence.v2 == null) return;
            const input = &app.input_runtime;
            if (input.composer_history.activeIndex() != null or input.modelPickerHoldingDraft() != null) {
                saver.deinit();
                return;
            }
            const expanded = paste_blocks.expand(app.alloc, input.edit_state.input.items, input.entities.pasted_blocks.items) catch |err| {
                debug_trace.logf("draft", "event=exit_expand_failed err={s}", .{@errorName(err)});
                saver.deinit();
                return;
            };
            defer if (expanded.owned) app.alloc.free(expanded.text);
            saver.flushForExit(folder, expanded.text, App.input_limits.composer_bytes, io_mod.milliTimestamp());
            saver.deinit();
        }

        fn applyPendingInputRestore(
            app: *App,
            agent: *AppAgent,
            task: *session_persistence.PendingInputRestore.Task,
        ) !void {
            const active_id = activeSessionId(agent) orelse {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=no_active_session session={s}", .{task.session_id});
                return;
            };
            if (!std.mem.eql(u8, active_id, task.session_id)) {
                debug_trace.logf(
                    "session",
                    "event=pending_input_restore_dropped reason=session_changed session={s} active={s}",
                    .{ task.session_id, active_id },
                );
                return;
            }
            if (task.failure) |err| {
                debug_trace.logf("session", "event=pending_input_restore_failed session={s} err={s}", .{ task.session_id, @errorName(err) });
                if (err != error.PendingInputRestoreCancelled) {
                    if (comptime @hasDecl(App, "writeDomainNotice")) {
                        const body = try session_adapter.formatPendingRestoreFailedNotice(app.alloc, err);
                        defer app.alloc.free(body);
                        app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |notice_err| {
                            debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(notice_err)});
                        };
                    }
                }
                return;
            }
            const v2 = agent.session_persistence.v2 orelse {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=not_writable session={s}", .{task.session_id});
                return;
            };
            const pending = &(task.pending orelse return);
            if (pending.ids.len == 0 and pending.unreadable_ids.len == 0) return;

            var combined_text: std.ArrayList(u8) = .empty;
            defer combined_text.deinit(app.alloc);
            var staged_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
            defer staged_tokens.deinit(app.alloc);
            var staged_attachments: std.ArrayList(types.ImageAttachment) = .empty;
            defer {
                for (staged_attachments.items) |image| types.freeImageAttachment(app.alloc, image);
                staged_attachments.deinit(app.alloc);
            }

            const has_composer = comptime @hasField(App, "input_runtime");
            const has_images_owner = comptime agents.hasAgentField(App, "pending_images") and
                agents.hasAgentField(App, "next_image_id");
            var next_image_id: usize = if (has_images_owner) agent.next_image_id else 1;
            var failed_images: usize = 0;

            if (pending.ids.len > 0) {
                // The prompts are withdrawn from the log below, so they must
                // land in the person's own draft: a menu that borrows the
                // composer as its query would drop them when it closes, and
                // history browsing would swap them out on Up or Down.
                if (has_composer) {
                    if (app_worker_runtime.Runtime(App).giveBackBorrowedComposer(app, "pending_input_restored")) {
                        if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                    }
                    try returnToBrowsedDraft(app, agent, has_images_owner);
                }
                const existing_len = if (has_composer) app.input_runtime.edit_state.input.items.len else 0;
                const base_offset: usize = if (existing_len > 0) existing_len + 2 else 0;
                for (pending.texts, pending.images, 0..) |prompt_text, prompt_images, prompt_index| {
                    if (prompt_index > 0) try combined_text.appendSlice(app.alloc, "\n\n");
                    const prompt_verified: []const bool = if (prompt_index < task.image_verified.len)
                        task.image_verified[prompt_index]
                    else
                        &.{};
                    try stageAcceptedPromptRestore(
                        app.alloc,
                        prompt_text,
                        prompt_images,
                        prompt_verified,
                        base_offset,
                        has_composer and has_images_owner,
                        &next_image_id,
                        &failed_images,
                        &combined_text,
                        &staged_tokens,
                        &staged_attachments,
                    );
                }

                if (has_composer) {
                    if (has_images_owner) {
                        try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, staged_tokens.items.len);
                        try agent.pending_images.ensureUnusedCapacity(app.alloc, staged_attachments.items.len);
                    }
                    if (existing_len == 0) {
                        try app.input_runtime.textReplacementState().replace(app.alloc, combined_text.items);
                    } else {
                        _ = app.input_runtime.edit_state.setCursor(existing_len);
                        const suffix = try std.mem.concat(app.alloc, u8, &.{ "\n\n", combined_text.items });
                        defer app.alloc.free(suffix);
                        try app.input_runtime.insertionState().insertSlice(app.alloc, suffix);
                    }
                    if (has_images_owner) {
                        for (staged_tokens.items) |token| {
                            app.input_runtime.entities.registerImageTokenAssumeCapacity(token);
                        }
                        for (staged_attachments.items) |image| {
                            agent.pending_images.appendAssumeCapacity(image);
                            _ = image_attachments.allocateImageId(&agent.next_image_id);
                        }
                        staged_attachments.clearRetainingCapacity();
                    }
                    if (comptime @hasDecl(App, "syncSkillListToDraft")) app.syncSkillListToDraft();
                    if (comptime @hasField(App, "shell")) {
                        app.shell.render_requests.request(.footer);
                    }
                }
            }
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                var notice_buf: [288]u8 = undefined;
                if (formatRestoreNotice(&notice_buf, pending.texts.len, failed_images, pending.unreadable_ids.len)) |body| {
                    app.writeDomainNotice(.{ .topic = "session", .tone = .information, .body = body }, true) catch |err| {
                        debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(err)});
                    };
                } else |err| {
                    debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(err)});
                }
            }
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (pending.ids.len > 0) {
                v2.recordInputsWithdrawn(pending.ids) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_batch_failed count={d} err={s}", .{ pending.ids.len, @errorName(err) });
                };
            }
            if (pending.unreadable_ids.len > 0) {
                v2.recordInputsWithdrawn(pending.unreadable_ids) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_unreadable_failed count={d} err={s}", .{ pending.unreadable_ids.len, @errorName(err) });
                };
            }
        }

        /// History browsing swaps the composer on Up and Down, which would
        /// trade restored prompts for the draft it set aside. So browsing ends
        /// as Down past the newest entry ends it: the draft comes back, and
        /// the prompts follow it. The recalled entry stays in history; an
        /// edit made to it is dropped, as Down drops it, and traced.
        fn returnToBrowsedDraft(app: *App, agent: *AppAgent, comptime has_images_owner: bool) !void {
            const input = &app.input_runtime;
            const index = input.composer_history.activeIndex() orelse return;
            const shown = input.edit_state.input.items;
            const recalled = input.composer_history.entryText(index) orelse "";
            const dropped_edit_bytes: usize = if (std.mem.eql(u8, shown, recalled)) 0 else shown.len;
            const result = try input.composer_history.returnToDraft(app.alloc, .{
                .edit = &input.edit_state,
                .entities = &input.entities,
                .picker = &input.picker,
                .vertical_navigation = &input.vertical_navigation,
                .input_limit_rejection = &input.input_limit_rejection,
                .images = if (has_images_owner) &agent.pending_images else null,
            }, std.math.maxInt(usize));
            if (result == .unchanged) return;
            debug_trace.logf("session", "event=pending_input_restore_ended_history_browsing draft_bytes={d} dropped_recall_edit_bytes={d}", .{ input.edit_state.input.items.len, dropped_edit_bytes });
        }

        const MappedAcceptedImage = struct {
            old_id: usize,
            new_id: usize,
            used: bool = false,
        };

        fn stageAcceptedPromptRestore(
            alloc: Allocator,
            prompt_text: []const u8,
            prompt_images: []const session_adapter.Session.PendingAcceptedImage,
            prompt_verified: []const bool,
            base_offset: usize,
            attach_images: bool,
            next_image_id: *usize,
            failed_images: *usize,
            combined_text: *std.ArrayList(u8),
            staged_tokens: *std.ArrayList(entity_spans.ImageTokenSpan),
            staged_attachments: *std.ArrayList(types.ImageAttachment),
        ) !void {
            if (prompt_images.len == 0) {
                try combined_text.appendSlice(alloc, prompt_text);
                return;
            }
            var mapped: std.ArrayList(MappedAcceptedImage) = .empty;
            defer mapped.deinit(alloc);

            for (prompt_images, 0..) |img, img_idx| {
                const verified = img_idx < prompt_verified.len and prompt_verified[img_idx];
                if (!verified) {
                    failed_images.* += 1;
                    continue;
                }
                if (!attach_images) continue;
                const new_id = next_image_id.*;
                next_image_id.* = try std.math.add(usize, new_id, 1);
                try mapped.append(alloc, .{ .old_id = img.id, .new_id = new_id });
                const attachment = try cloneAcceptedImageAttachment(alloc, new_id, img);
                errdefer types.freeImageAttachment(alloc, attachment);
                try staged_attachments.append(alloc, attachment);
            }

            if (mapped.items.len == 0) {
                try combined_text.appendSlice(alloc, prompt_text);
                return;
            }

            var cursor: usize = 0;
            while (cursor < prompt_text.len) {
                if (image_attachments.matchImagePlaceholder(prompt_text, cursor)) |match| {
                    if (claimMappedImageId(mapped.items, match.id)) |new_id| {
                        var ph_buf: [32]u8 = undefined;
                        const ph = try image_attachments.formatImagePlaceholder(&ph_buf, new_id);
                        const rel_start = base_offset + combined_text.items.len;
                        try combined_text.appendSlice(alloc, ph);
                        try staged_tokens.append(alloc, .{
                            .id = new_id,
                            .span = .{ .raw_start = rel_start, .raw_end = rel_start + ph.len },
                        });
                        cursor += match.length;
                        continue;
                    }
                }
                try combined_text.append(alloc, prompt_text[cursor]);
                cursor += 1;
            }
            for (mapped.items) |*entry| {
                if (entry.used) continue;
                entry.used = true;
                if (combined_text.items.len > 0 and combined_text.items[combined_text.items.len - 1] != '\n') {
                    try combined_text.append(alloc, ' ');
                }
                var ph_buf: [32]u8 = undefined;
                const ph = try image_attachments.formatImagePlaceholder(&ph_buf, entry.new_id);
                const rel_start = base_offset + combined_text.items.len;
                try combined_text.appendSlice(alloc, ph);
                try staged_tokens.append(alloc, .{
                    .id = entry.new_id,
                    .span = .{ .raw_start = rel_start, .raw_end = rel_start + ph.len },
                });
            }
        }

        fn claimMappedImageId(mapped: []MappedAcceptedImage, old_id: usize) ?usize {
            for (mapped) |*entry| {
                if (!entry.used and entry.old_id == old_id) {
                    entry.used = true;
                    return entry.new_id;
                }
            }
            return null;
        }

        fn cloneAcceptedImageAttachment(
            alloc: Allocator,
            new_id: usize,
            img: session_adapter.Session.PendingAcceptedImage,
        ) !types.ImageAttachment {
            const path = try alloc.dupe(u8, img.path);
            errdefer alloc.free(path);
            const media_type = try alloc.dupe(u8, img.media_type);
            errdefer alloc.free(media_type);
            const snapshot_path = try alloc.dupe(u8, img.snapshot_path);
            errdefer alloc.free(snapshot_path);
            const snapshot_sha256 = try alloc.dupe(u8, img.snapshot_sha256);
            return .{
                .id = new_id,
                .path = path,
                .media_type = media_type,
                .snapshot_path = snapshot_path,
                .snapshot_sha256 = snapshot_sha256,
            };
        }

        fn formatRestoreNotice(
            buf: []u8,
            prompt_count: usize,
            failed_images: usize,
            unreadable_prompts: usize,
        ) ![]const u8 {
            var w = std.Io.Writer.fixed(buf);
            if (prompt_count > 0) {
                try session_adapter.writeUndeliveredPromptPrefix(&w, prompt_count);
                if (prompt_count == 1) {
                    try w.writeAll(". It is back in the composer.");
                } else {
                    try w.writeAll(". They are back in the composer.");
                }
            }
            if (unreadable_prompts > 0) {
                if (prompt_count > 0) try w.writeByte(' ');
                if (unreadable_prompts == 1) {
                    try w.writeAll("1 prompt could not be restored.");
                } else {
                    try w.print("{d} prompts could not be restored.", .{unreadable_prompts});
                }
            }
            if (failed_images > 0) {
                if (prompt_count > 0 or unreadable_prompts > 0) try w.writeByte(' ');
                if (failed_images == 1) {
                    try w.writeAll("1 image could not be restored.");
                } else {
                    try w.print("{d} images could not be restored.", .{failed_images});
                }
            }
            return w.buffered();
        }

        /// Tells the transcript the folder a replayed call's relative path is
        /// in (`TranscriptRuntime.saved_calls_root`), or that it is not known.
        fn setSavedCallsRoot(app: *App, root: ?[]const u8) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "saved_calls_root")) return;
            app.shell.saved_calls_root = root;
        }

        /// Notes the request the newest turn left unfinished, if a crash or a
        /// close ended it (`tests/tla/recovery/Resume.tla` AutoResumes).
        pub fn noteInterruptedRequest(agent: *AppAgent, v2: *session_adapter.Session) void {
            agent.session_persistence.pending_request_resume = null;
            agent.session_persistence.pending_resume_yielded = false;
            const found = (v2.interruptedRequest() catch |err| {
                debug_trace.logf("recovery", "event=resume_check_failed err={s}", .{@errorName(err)});
                return;
            }) orelse return;
            const now_ms = io_mod.milliTimestamp();
            agent.session_persistence.pending_request_resume = .{ .record = found.record, .crashes = found.crashes };
            agent.session_persistence.pending_resume_yielded = found.yielded;
            debug_trace.logf("recovery", "event=resume_pending record={} yielded={} saved_ms={d} now_ms={d}", .{ found.record != null, found.yielded, found.saved_ms, now_ms });
        }

        /// Sends the noted request again: the turn a previous process stopped
        /// goes on as the same turn (`continueStoppedTurn`). After a yield the
        /// model reads nothing new; after a crash or a closed window it reads
        /// fx's resume notice once. If the turn cannot go on, a notice says so
        /// and the turn's work stays in the session. The recovery module
        /// decides how the first request goes.
        pub fn startPendingResume(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(App, "queueContinuedTurn")) return;
            const resumed = agent.session_persistence.pending_request_resume orelse return;
            agent.session_persistence.pending_request_resume = null;
            const yielded = agent.session_persistence.pending_resume_yielded;
            agent.session_persistence.pending_resume_yielded = false;
            // The resume reads the project instructions and the session from
            // disk. It runs once the resumed session's first frame is on
            // screen (`commitStartupResumeReplayAnchor`), so nothing is read
            // before the first paint (RULES.md R2.2).
            debug_trace.logf("recovery", "event=resume_start yielded={}", .{yielded});
            const stop: continuation.Stop = if (yielded) .yielded else .interrupted;
            continueStoppedTurn(app, agent, resumed, stop) catch |err| {
                debug_trace.logf("recovery", "event=resume_dropped reason=continue_failed stop={s} err={s}", .{ @tagName(stop), @errorName(err) });
                noteResumeDropped(app, err);
            };
        }

        /// Says in a notice that the interrupted request was not sent again.
        /// Its turn's work stays in the session, so a message goes on from it.
        fn noteResumeDropped(app: *App, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buffer: [256]u8 = undefined;
            const body = std.mem.print(&buffer, "fx could not send the interrupted request again ({s}). The turn's work is saved; send a message to go on from it.", .{@errorName(err)}) catch "fx could not send the interrupted request again. The turn's work is saved; send a message to go on from it.";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("recovery", "event=resume_drop_notice_failed err={s}", .{@errorName(write_err)});
        }

        /// Continues the turn a previous process stopped, which the resume left
        /// as the history's newest turn: takes it out of the history and queues
        /// a turn that goes on from its pieces as the same turn. A yield's turn
        /// reads no new note; an interrupted turn reads fx's resume notice once,
        /// after its finished steps. A CLI session's log holds the turn's own
        /// pieces, so the continued turn's base is the turn as the log holds it,
        /// and the next turn says it continues the stopped one, so a later replay
        /// joins the two (`session_adapter.Session.setContinuesYielded`). A libfx
        /// terminal session saves whole snapshots and needs no base.
        pub fn continueStoppedTurn(app: *App, agent: *AppAgent, resumed: types.RecoveryResume, stop: continuation.Stop) !void {
            if (comptime !@hasDecl(App, "queueContinuedTurn")) return error.ContinuedTurnUnsupported;
            if (agent.session_persistence.v2 == null and agent.session_persistence.js_host_session == null) {
                return error.SessionPersistenceUnavailable;
            }
            const taken = agent.session.takeNewestTurn() orelse return error.StoppedTurnMissing;
            var taken_owned_elsewhere = false;
            errdefer if (!taken_owned_elsewhere) agent.session.returnNewestTurn(taken);
            const entry = switch (taken.turn) {
                .interrupted => |value| value,
                else => return error.StoppedTurnMissing,
            };
            var checkpoint = try session_codec.stoppedTurnCheckpoint(
                app.alloc,
                entry,
                provider_runtime.providerOf(app, agent),
                provider_runtime.modelOf(app, agent),
                stop,
            );
            defer checkpoint.deinit(app.alloc);
            const stopped_base = try session_codec.continuationBase(app.alloc, &entry.execution);
            // An answer that waited in the control dir answers the question the stop left open.
            const resumed_answer = if (comptime @hasDecl(App, "takeResumedAskAnswer")) app.takeResumedAskAnswer(agent, &checkpoint.execution) else null;
            const v2 = agent.session_persistence.v2;
            // The log's stopped turn answers that call as one that may have
            // partly run (D28), and a continuation that extends it would keep
            // that answer. An empty base writes the turn in full instead, the
            // copy format, which replaces the stopped turn on replay. So does
            // one whose open question the turn asks again (D118).
            const no_base: types.ExecutionMemory = .{};
            const base = if (resumed_answer != null) &no_base else stopped_base;
            if (v2) |v2_session| v2_session.setContinuesYielded(base, resumed.crashes);
            app.queueContinuedTurn(agent, &checkpoint, resumed, stop) catch |err| {
                if (v2) |v2_session| v2_session.setContinuesYielded(null, 0);
                if (resumed_answer) |answer| app.settleResumedAskAnswer(answer, false);
                return err;
            };
            if (resumed_answer) |answer| app.settleResumedAskAnswer(answer, true);
            taken_owned_elsewhere = true;
            recallContinuedPrompt(app, agent, entry.user);
            debug_trace.logf("recovery", "event=turn_continued stop={s} tool_steps={d}", .{ @tagName(stop), entry.execution.tool_steps.len });
            types.freeHistoryTurn(app.alloc, taken.turn);
        }

        /// Puts the continued turn's prompt last in this launch's ↑ recall,
        /// where it was when the person sent it, so a request that still
        /// waits, such as one fx could not send ("↑ to edit"), is one ↑ away
        /// rather than the /quit that ended the last launch. The saved
        /// history keeps what the person typed, in order. Only the person's
        /// own prompt on the main conversation joins (`recallsContinuedPrompt`).
        fn recallContinuedPrompt(app: *App, agent: *AppAgent, user: types.UserTurn) void {
            if (comptime !@hasField(App, "input_runtime")) return;
            const on_main = if (comptime @hasField(App, "main_agent")) agent == &app.main_agent else false;
            if (!recallsContinuedPrompt(on_main, user.author)) return;
            if (comptime @hasField(App, "prompt_history")) {
                if (!app.prompt_history.enabled) return;
            }
            const recall = &app.input_runtime.composer_history;
            // One entry past what the launch loaded, so none of those drops.
            recall.record(app.alloc, recall.entries.items.len + 1, user.text, &.{}, &.{}, &.{}, &.{}) catch |err| {
                debug_trace.logf("recovery", "event=continued_prompt_recall_skipped err={s}", .{@errorName(err)});
            };
        }

        /// Saves the row of a call a command made through `fx mcp call` in
        /// the open turn, so a resume shows it in its shell call's group
        /// (D99). A session that is not saved keeps nothing.
        pub fn saveBridgeCall(agent: *AppAgent, record: types.BridgeCallRecord) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.saveBridgeCall(record);
        }

        /// `AgentRuntimeDeps.mark_turn_yielded` on v2. A marker the session
        /// does not write, with no open turn, is an error, so the yield's
        /// trace says the turn was not marked.
        pub fn markTurnYielded(agent: *AppAgent) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return error.NoSession;
            if (!try v2.markYielded()) return error.NoOpenTurn;
        }

        /// Record whether restored history references shell execution handles
        /// this process does not own. Registry membership, not the resume
        /// itself, decides staleness (see session_runtime.detectStaleShellHandles).
        fn updateStaleShellHandles(app: *App, agent: *AppAgent, history: []const session_runtime.HistoryTurn) void {
            if (comptime !agents.hasAgentField(App, "managed_executions")) return;
            agent.session.has_stale_shell_handles = session_runtime.detectStaleShellHandles(
                app.alloc,
                history,
                &agent.managed_executions,
            ) catch |err| blk: {
                debug_trace.logf(
                    "session",
                    "event=stale_shell_handle_scan outcome=skipped err={s}",
                    .{@errorName(err)},
                );
                break :blk false;
            };
        }

        /// `attachChildSession` for a v2 subagent session.
        pub fn attachChildV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session) !void {
            var v2_owned = true;
            errdefer if (v2_owned) v2.close();
            var resumed = try v2.durableState(app.alloc, app.workspace_root);
            defer resumed.deinit(app.alloc);
            agent.session_persistence.v2 = v2;
            // A subagent captures its own turns as the first agent does (D98).
            agent.session_persistence.workspace_capture = app.main_agent.session_persistence.workspace_capture;
            v2_owned = false;
            errdefer {
                clearAcceptedInputHooks(agent);
                agent.session_persistence.v2 = null;
                v2.close();
            }
            try restoreChildState(app, agent, resumed.state);
            if (resumed.title) |title| if (cachedSessionTitle(agent) == null) try setCachedSessionTitle(app, agent, title);
            if (comptime @hasDecl(@TypeOf(agent.session), "configureWebFetchArtifactBlobs")) {
                if (v2.childCapability()) |capability| {
                    agent.session.configureWebFetchArtifactBlobs(app.alloc, capability, v2.id());
                } else |err| {
                    debug_trace.logf("session", "event=child_web_fetch_store_unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    agent.session.clearWebFetchArtifacts();
                }
            }
            // Its own subagents' state lives in its own log, as main's does.
            enableSubagentHostV2(app, agent, v2);
            syncAcceptedInputHooks(agent);
        }

        /// The session-state half of `hydrateResumedSession`, for a subagent.
        fn restoreChildState(app: *App, agent: *AppAgent, state: session_codec.DurableSessionState) !void {
            if (comptime agents.hasAgentField(App, "next_image_id")) {
                agent.next_image_id = try nextImageIdForResume(app.alloc, state.history);
            }
            try agent.session.restoreWithPermissionState(
                app.alloc,
                state.conversation_language,
                state.history,
                state.permission_state,
            );
            updateStaleShellHandles(app, agent, state.history);
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                state.preferences,
            );
            agent.effort = state.preferences.effort;
            // Its own fast mode from its saved preferences, which started from
            // main's. The child is in context, so this is its own slot.
            if (comptime @hasField(App, "fast_mode")) {
                app.fast_mode = state.preferences.fast_mode;
                agent.worker.syncQueuedPromptFastMode(state.preferences.fast_mode);
            }
            agents.storeTotal(&agent.total_input_tokens, state.total_input_tokens);
            agents.storeTotal(&agent.total_output_tokens, state.total_output_tokens);
            agents.storeTotal(&agent.total_web_search_requests, 0);
            forgetRoutedModel(agent);
        }

        /// The routed model belongs to the session that ran the turn, so a
        /// session the agent starts or resumes shows none until its own reply.
        fn forgetRoutedModel(agent: *AppAgent) void {
            if (comptime agents.hasAgentField(App, "routed_model")) agent.routed_model = .{};
        }

        /// The agent's conversation, preferences, and totals from a resumed
        /// session's state; the transcript comes from its replay.
        /// `resume_model` is the model a session that saved none runs with
        /// (`resumeModel`); the session keeps saving no model.
        fn restoreResumedAgentState(app: *App, agent: *AppAgent, state: session_codec.DurableSessionState, resume_model: ?[]const u8) !void {
            noteConversationChoice(app);
            if (comptime agents.hasAgentField(App, "next_image_id")) {
                agent.next_image_id = try nextImageIdForResume(app.alloc, state.history);
            }
            try agent.session.restoreWithPermissionState(
                app.alloc,
                state.conversation_language,
                state.history,
                state.permission_state,
            );
            updateStaleShellHandles(app, agent, state.history);
            // The launch's flags are the person's choices for the session it
            // resumes too, so they replace what the session saved, and the
            // session keeps them. Borrows the launch's model.
            const choices = resumedLaunchChoices(&agent.session_persistence, state.preferences);
            // A launch pair that still waits for its catalog goes with this
            // session's provider too (`settleLaunchPair`).
            if (agent.session_persistence.launch_pair_choice) |*pair| {
                if (agent.session_persistence.process_provider_override == null) pair.provider = state.preferences.provider;
            }
            const preferences = state.preferences.withRunChoices(choices);
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                preferences,
            );
            try restoreRuntimePreferences(app, agent, preferences, resume_model);
            // The session's pair with the launch's flags, never the run's
            // model `restoreRuntimePreferences` laid over a later instance's.
            if (choices.any()) savePreferences(app, agent, preferences);

            agents.storeTotal(&agent.total_input_tokens, state.total_input_tokens);
            agents.storeTotal(&agent.total_output_tokens, state.total_output_tokens);
            agents.storeTotal(&agent.total_web_search_requests, 0);
            forgetRoutedModel(agent);
        }

        fn hydrateResumedSession(
            app: *App,
            agent: *AppAgent,
            loaded_state: session_codec.DurableSessionState,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
            resume_model: ?[]const u8,
        ) !void {
            const state = loaded_state;
            const previous_provider = provider_runtime.providerOf(app, agent);
            try restoreResumedAgentState(app, agent, state, resume_model);

            var historical_labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer historical_labels.deinit(app.alloc);

            if (comptime @hasDecl(App, "beginResumeProjection")) {
                const projection_started_ns = io_mod.nanoTimestamp();
                var projection = try app.beginResumeProjection(agent);
                defer projection.deinit();
                var sink = DetachedHistorySink(@TypeOf(projection)){
                    .app = app,
                    .projection = &projection,
                    .labels = &historical_labels,
                    .agent = agent,
                    .resumed_edits = resumedEditsOf(agent),
                };
                const visit = try replayWithResumeNotice(app, agent, &sink, display, notice, state.history, &historical_labels);
                const projection_finished_ns = io_mod.nanoTimestamp();
                try projection.finalize();
                const finalization_finished_ns = io_mod.nanoTimestamp();
                try app.installResumeProjection(agent, &projection, visit.holds_previous_cycle);
                setResumedArchiveBoundary(agent, visit);
                const install_finished_ns = io_mod.nanoTimestamp();
                debug_trace.logf(
                    "session",
                    "event=resume_projection turns={d} project_us={d} finalize_us={d} install_us={d}",
                    .{
                        state.history.len,
                        @divTrunc(projection_finished_ns - projection_started_ns, std.time.ns_per_us),
                        @divTrunc(finalization_finished_ns - projection_finished_ns, std.time.ns_per_us),
                        @divTrunc(install_finished_ns - finalization_finished_ns, std.time.ns_per_us),
                    },
                );
            } else {
                var sink = LiveHistorySink(App){ .app = app, .agent = agent, .resumed_edits = resumedEditsOf(agent) };
                _ = try replayWithResumeNotice(app, agent, &sink, display, notice, state.history, &historical_labels);
            }
            if (comptime @hasDecl(App, "restoreSessionCredential")) {
                try app.restoreSessionCredential(previous_provider);
            }
        }

        /// The picker lists from the backend this process runs on.
        fn pickerSource(app: *App, agent: *AppAgent) ?SessionPickerLoad.Source {
            if (agent.session_persistence.v2_store) |store| {
                return .{ .store = store, .workspace_root = app.workspace_root };
            }
            return null;
        }

        /// The open session, which the picker leaves out.
        fn pickerActiveId(agent: *AppAgent) ?[]const u8 {
            return if (agent.session_persistence.v2) |v2| v2.id() else null;
        }

        pub fn openSessionPicker(app: *App, agent: *AppAgent) !void {
            return openSessionPickerWithScope(app, agent, .current_workspace);
        }

        pub fn openAllSessionPicker(app: *App, agent: *AppAgent) !void {
            return openSessionPickerWithScope(app, agent, .all_workspaces);
        }

        fn openSessionPickerWithScope(app: *App, agent: *AppAgent, scope: SessionPickerScope) !void {
            if (agent.stream.active) {
                try status_note.showOn(app, .{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "resume is unavailable until the response finishes",
                });
                return;
            }
            try listSessionPicker(app, agent, scope);
        }

        /// Re-lists the open picker for the composer's current text, so the
        /// search covers every saved session in scope, not only loaded pages.
        pub fn searchSessionPicker(app: *App, agent: *AppAgent) !void {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active) return;
            // A listing still in flight applies the query when it lands.
            if (picker.load_state != .ready) {
                picker.resetForQuery();
                return;
            }
            listSessionPicker(app, agent, picker.scope) catch |err| {
                picker.load_state = .failed;
                return err;
            };
        }

        /// Lists the first page for `scope` and the composer's text from the
        /// held catalog, refreshing a stale or missing catalog in the background.
        fn listSessionPicker(app: *App, agent: *AppAgent, scope: SessionPickerScope) !void {
            // The question is about a row of the list it asked on, so a new
            // list drops it, as a move off the row does.
            agent.session_persistence.session_picker_open.dropQuestion("list_reloaded");
            var picker = &agent.session_persistence.session_picker;
            const previous_generation = picker.generation;
            picker.deinit(app.alloc);
            picker.active = true;
            picker.load_state = .loading;
            picker.scope = scope;
            const source = pickerSource(app, agent) orelse {
                picker.load_state = .failed;
                try writeSessionPickerError(app, error.SessionStoreUnavailable);
                app.shell.render_requests.request(.footer);
                return;
            };
            const active_id = pickerActiveId(agent);
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;
            const loader = &agent.session_persistence.session_picker_load;
            const matching = loader.matchingInitialGeneration(active_id);
            if (matching != previous_generation) loader.cancelGeneration(previous_generation);
            const cache = &agent.session_persistence.session_picker_cache;
            var cache_visible = false;
            if (cache.matches(active_id)) {
                try applySessionPickerCatalogPage(
                    picker,
                    app.alloc,
                    cache,
                    source.workspace_root,
                    app.input_runtime.edit_state.input.items,
                    null,
                    limit,
                    false,
                );
                cache_visible = true;
                if (cache.isFresh()) {
                    picker.generation = agent.session_persistence.session_picker_load.allocateGeneration();
                    return;
                }
            }

            if (matching) |generation| {
                picker.generation = generation;
                return;
            }
            const request = SessionPickerLoad.PageRequest.init(
                loader.allocateGeneration(),
                active_id,
            ) catch |err| {
                if (!cache_visible) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
                return;
            };
            picker.generation = request.generation;
            loader.schedule(source, request) catch |err| {
                if (!cache_visible) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
                return;
            };
        }

        pub fn toggleSessionPickerScope(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active) return false;
            const next: SessionPickerScope = switch (picker.scope) {
                .current_workspace => .all_workspaces,
                .all_workspaces => .current_workspace,
            };
            agent.session_persistence.session_picker_open.dropQuestion("scope_changed");
            try openSessionPickerWithScope(app, agent, next);
            return true;
        }

        pub fn pollSessionPicker(app: *App, agent: *AppAgent) !void {
            try pollSessionPickerOpen(app, agent);
            // After whatever listing this poll shows, on every return below.
            defer openLaunchPick(app, agent);
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.takeFirstPart()) |running| showFirstListingPart(app, agent, running);
            const task = loader.takeCompleted() orelse return;
            var task_owned = true;
            defer if (task_owned) task.deinit();

            const active_id = pickerActiveId(agent);
            const valid = pickerSource(app, agent) != null and
                !task.abandoned and optionalStringEql(task.request.active_id, active_id);
            var cache_installed = false;
            if (valid and task.failure == null) {
                if (task.catalog) |*catalog| {
                    const cache = &agent.session_persistence.session_picker_cache;
                    cache.install(catalog, task.request.active_id) catch |err| {
                        task.failure = err;
                    };
                    cache_installed = task.failure == null;
                }
            }

            const picker = &agent.session_persistence.session_picker;
            const current = valid and picker.active and picker.generation == task.request.generation;
            if (!current) {
                debug_trace.logf(
                    "core",
                    "session picker completion {s} generation={d}",
                    .{
                        if (cache_installed) "cached" else "dropped",
                        task.request.generation,
                    },
                );
            } else if (task.failure) |err| {
                if (picker.load_state != .ready) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
            } else {
                const cache = &agent.session_persistence.session_picker_cache;
                const limit = if (comptime @hasField(App, "shell"))
                    resumePageLimitForRows(app.shell.layout.rows)
                else
                    session_store.default_resume_page_limit;
                applySessionPickerCatalogPage(
                    picker,
                    app.alloc,
                    cache,
                    pickerSource(app, agent).?.workspace_root,
                    app.input_runtime.edit_state.input.items,
                    null,
                    limit,
                    false,
                ) catch |err| {
                    picker.load_state = .failed;
                    try writeSessionPickerError(app, err);
                };
            }

            task.deinit();
            task_owned = false;

            const source = pickerSource(app, agent) orelse return;
            const pending_generation = loader.pendingGeneration();
            _ = loader.startPending(source) catch |err| {
                if (pending_generation) |generation| {
                    if (picker.active and picker.generation == generation) {
                        if (picker.loading_more) {
                            picker.loading_more = false;
                        } else {
                            picker.load_state = .failed;
                        }
                        try writeSessionPickerError(app, err);
                    }
                }
                return;
            };
            if (comptime @hasField(App, "shell")) {
                if (picker.active) app.shell.render_requests.request(.footer);
            }
        }

        /// The session the launch named (D112), once a listing shows its
        /// row, which the listing selected: opens it there, as Enter does,
        /// so its folder question shows on it. When no listing can show the
        /// row, opens it here, with the line that says it moved.
        fn openLaunchPick(app: *App, agent: *AppAgent) void {
            const picker = &agent.session_persistence.session_picker;
            const session_id = picker.launch_pick orelse return;
            const row_selected = if (picker.selectedId(app.input_runtime.edit_state.input.items)) |selected| std.mem.eql(u8, selected, session_id) else false;
            const step = session_persistence.planLaunchPick(.{
                .load_state = picker.load_state,
                .rest_loading = agent.session_persistence.pickerListingRest(),
                .row_selected = row_selected,
                .searching = app.input_runtime.edit_state.input.items.len > 0,
                .open_busy = agent.session_persistence.session_picker_open.busy(),
            });
            if (step == .wait) return;
            picker.launch_pick = null;
            defer app.alloc.free(session_id);
            debug_trace.logf("session", "event=launch_pick step={s} session={s}", .{ @tagName(step), session_id });
            const opened = switch (step) {
                .wait, .drop => return,
                .open_row => resumeSelectedSession(app, agent),
                .open_here => openLaunchSessionHere(app, agent, session_id),
            };
            _ = opened catch |err| {
                debug_trace.logf("session", "event=picker_open_failed stage=start err={s}", .{@errorName(err)});
                if (picker.active) picker.selection_failure = session_catalog.classifyResumeFailure(err);
            };
        }

        fn openLaunchSessionHere(app: *App, agent: *AppAgent, session_id: []const u8) !bool {
            const v2_store = agent.session_persistence.v2_store orelse return error.SessionStoreUnavailable;
            var request = try session_persistence.SessionPickerOpen.Request.init(session_id, app.workspace_root);
            request.stay_here = true;
            noteConversationChoice(app);
            const started = try agent.session_persistence.session_picker_open.enter(v2_store, request);
            requestPickerFrame(app);
            return started;
        }

        /// Shows a running listing's v2 sessions while it reads v1's
        /// folders; the whole listing replaces them, keeping the selected
        /// row (`applySessionPickerCatalogPage`).
        fn showFirstListingPart(app: *App, agent: *AppAgent, task: *SessionPickerLoad.Task) void {
            const alloc = std.heap.c_allocator;
            var part = task.first_part orelse return;
            task.first_part = null;
            defer part.deinit(alloc);
            const picker = &agent.session_persistence.session_picker;
            const source = pickerSource(app, agent) orelse return;
            const current = !task.abandoned and picker.active and
                picker.generation == task.request.generation and
                optionalStringEql(task.request.active_id, pickerActiveId(agent));
            // A held catalog already shows the rows, v1's too.
            if (!current or picker.load_state == .ready) return;
            const cache = &agent.session_persistence.session_picker_cache;
            cache.installFirstPart(&part, task.request.active_id) catch |err| {
                debug_trace.logf("core", "session picker first part not shown err={s}", .{@errorName(err)});
                return;
            };
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;
            applySessionPickerCatalogPage(picker, app.alloc, cache, source.workspace_root, app.input_runtime.edit_state.input.items, null, limit, false) catch |err| {
                debug_trace.logf("core", "session picker first part not shown err={s}", .{@errorName(err)});
                return;
            };
            requestPickerFrame(app);
        }

        fn writeSessionPickerError(app: *App, err: anyerror) !void {
            const notice = try app.alloc.print(
                "unable to list saved sessions: {s}",
                .{@errorName(err)},
            );
            defer app.alloc.free(notice);
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .@"error",
                .body = notice,
            }, true);
        }

        pub fn loadMoreSessionPicker(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.isLoadMoreSelected(app.input_runtime.edit_state.input.items)) return false;
            if (picker.loading_more) return true;
            try scheduleMoreSessions(app, agent);
            return true;
        }

        fn scheduleMoreSessions(app: *App, agent: *AppAgent) !void {
            const picker = &agent.session_persistence.session_picker;
            const picker_continuation = picker.continuation orelse
                return error.SessionStoreUnavailable;
            const source = pickerSource(app, agent) orelse return error.SessionStoreUnavailable;
            const active_id = pickerActiveId(agent);
            const cache = &agent.session_persistence.session_picker_cache;
            if (!cache.matches(active_id)) return error.SessionStoreUnavailable;
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;

            picker.loading_more = true;
            applySessionPickerCatalogPage(
                picker,
                app.alloc,
                cache,
                source.workspace_root,
                app.input_runtime.edit_state.input.items,
                picker_continuation.view(),
                limit,
                true,
            ) catch |err| {
                picker.loading_more = false;
                return err;
            };
            try input_completion_runtime.CompletionRuntime(App).syncSessionPickerWindowStart(app, agent);
            if (comptime @hasField(App, "shell")) {
                app.shell.render_requests.request(.footer);
            }
        }

        // Prefetch the next page as the selection reaches the last loaded
        // session (or the load-more slot), so scrolling down fills the list in
        // without stopping to activate "Load more".
        fn maybePrefetchMoreSessions(app: *App, agent: *AppAgent) void {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active or picker.load_state != .ready) return;
            if (!picker.has_more or picker.loading_more) return;
            if (picker.summaries.items.len == 0) return;
            if (picker.selected + 1 < picker.filteredItemCount(app.input_runtime.edit_state.input.items)) return;
            scheduleMoreSessions(app, agent) catch |err| {
                debug_trace.logf(
                    "core",
                    "session picker prefetch failed err={s}",
                    .{@errorName(err)},
                );
            };
        }

        pub fn cancelSessionPicker(app: *App, agent: *AppAgent) void {
            const picker = &agent.session_persistence.session_picker;
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.task) |task| loader.cancelGeneration(task.request.generation);
            if (loader.pending) |pending| loader.cancelGeneration(pending.generation);
            agent.session_persistence.session_picker_open.cancel("picker_closed");
            picker.deinit(app.alloc);
        }

        pub fn cancelSessionPickerToComposer(app: *App, agent: *AppAgent) void {
            cancelSessionPicker(app, agent);
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (agent.session_persistence.v2 != null) return;
            // A conversation that saves no session stays as it was: only a
            // startup picker, before any conversation began, opens the
            // instance's first one.
            if (agent.session_persistence.conversation != 0) return;
            // With no session yet, this is the one the instance opens with.
            beginInstanceSession(app, agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "fresh session after picker cancel unavailable err={s}",
                    .{@errorName(err)},
                );
                return;
            };
            enableSessionStores(app, agent);
        }

        fn invalidateSessionPickerCaches(agent: *AppAgent) void {
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.task) |task| loader.cancelGeneration(task.request.generation);
            if (loader.pending) |pending| loader.cancelGeneration(pending.generation);
            agent.session_persistence.session_picker_cache.deinit();
        }

        pub fn moveSessionPicker(app: *App, agent: *AppAgent, delta: i32, visible_items: u16) bool {
            const moved = agent.session_persistence.session_picker.moveVisibleItems(app.input_runtime.edit_state.input.items, delta, visible_items);
            // The question is about the row it asked on; moving off it goes back.
            if (moved) agent.session_persistence.session_picker_open.dropQuestion("selection_moved");
            maybePrefetchMoreSessions(app, agent);
            return moved;
        }

        pub fn recordToolTerminal(
            app: *App,
            agent: *AppAgent,
            event: types.ToolLifecycleEvent,
            captured_command_call: bool,
        ) void {
            const terminal = switch (event) {
                .terminal => |value| value,
                .provisional, .authoritative_started, .progress, .turn_finished => return,
            };
            if (!captured_command_call) {
                discardPendingCancelledCommand(app, agent, terminal.id, "non_command_terminal");
                return;
            }
            if (terminal.outcome.kind != .cancelled) {
                discardPendingCancelledCommand(app, agent, terminal.id, "ordinary_command_terminal");
                return;
            }
            const pending = ensurePendingCancelledCommand(app, agent, terminal.id) orelse return;
            if (pending.command_artifact_handle) |handle| {
                app.alloc.free(handle);
                pending.command_artifact_handle = null;
            }
            if (terminal.command_artifact_handle) |handle| {
                pending.command_artifact_handle = app.alloc.dupe(u8, handle) catch |err| {
                    debug_trace.logf(
                        "session",
                        "cancelled command artifact capture unavailable call_id={s} err={s}",
                        .{ terminal.id.call_id, @errorName(err) },
                    );
                    return;
                };
            }
        }

        pub fn appendHistoryTurn(app: *App, agent: *AppAgent, turn: types.HistoryTurn) !void {
            _ = try appendHistoryTurnWithPendingPresentation(app, agent, turn, .strict, null, .{}, false);
        }

        /// Tells the agent's worker that a finished turn is committed, or
        /// failed to commit, so mail held for it may start the next turn
        /// (`WorkerRuntime.acknowledgeFinishCommitted`). `committed` is the turn
        /// added to the agent's history, null when there was none: the worker
        /// adds it to mail that was posted after the turn finished and before
        /// this commit (`WorkerRuntime.acknowledgeFinishCommittedTurn`).
        fn acknowledgeFinishCommitted(
            agent: *AppAgent,
            committed: ?types.HistoryTurn,
            ownership: ?types.SnapshotFileOwnership,
        ) void {
            if (comptime agents.hasAgentField(App, "worker") and
                @hasDecl(@TypeOf(agent.worker), "acknowledgeFinishCommitted"))
            {
                if (comptime @hasDecl(@TypeOf(agent.worker), "acknowledgeFinishCommittedTurn")) {
                    if (committed) |turn| {
                        // The worker's queue is allocated with `c_allocator`, by
                        // `postAgentMessage` and by the worker threads, so the
                        // turn is added with the same allocator.
                        agent.worker.acknowledgeFinishCommittedTurn(std.heap.c_allocator, turn, ownership, agent.session.max_history_turns);
                        return;
                    }
                }
                agent.worker.acknowledgeFinishCommitted();
            }
        }

        pub fn appendFinishedPrompt(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
        ) !void {
            _ = try appendFinishedPromptWithNoticeMode(app, agent, finished, false);
        }

        pub fn appendFinishedPromptDeferringNotice(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
        ) !?anyerror {
            return appendFinishedPromptWithNoticeMode(app, agent, finished, true);
        }

        fn appendFinishedPromptWithNoticeMode(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
            defer_save_notice: bool,
        ) !?anyerror {
            var committed: ?types.HistoryTurn = null;
            defer acknowledgeFinishCommitted(agent, committed, finished.snapshot_file_ownership);
            var end_saved = false;
            defer app_worker_runtime.Runtime(App).noteTurnEnd(agent, finished.turn_id, end_saved);
            var turn = finished.turn;
            if (finished.summary) |summary| {
                types.setHistoryTurnSummary(&turn, summary);
            }
            const save_failure = try appendHistoryTurnWithPendingPresentation(
                app,
                agent,
                turn,
                .finished_prompt,
                finished.snapshot_file_ownership,
                .{ .capture = finished.capture_turn, .host = finished.turn_id },
                defer_save_notice,
            );
            // No failure is a saved end, or one a close held back, whose
            // close writes the cancel's mark itself (`Session.markClosing`).
            end_saved = save_failure == null;
            committed = turn;
            if (comptime agents.hasAgentField(App, "child_run")) {
                @import("app_agents_runtime.zig").Runtime(App).commitChildTurn(app, agent, finished);
            }
            return save_failure;
        }

        pub fn writeSaveFailureNotice(app: *App, failure: anyerror) !void {
            const entry_id_before = nextTranscriptEntryId(app);
            defer rememberWrittenSaveFailure(app, entry_id_before, failure);
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                var plain_buf: [96]u8 = undefined;
                const body = try app.alloc.print(
                    "Couldn't save this turn: {s}. It may be missing when you reopen this session.",
                    .{types.plainErrorText(@errorName(failure), &plain_buf)},
                );
                defer app.alloc.free(body);
                app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |err| {
                    debug_trace.logf(
                        "session",
                        "save failure notice dropped kind=semantic_notice size=1 reason=write_failed err={s} save_err={s}",
                        .{ @errorName(err), @errorName(failure) },
                    );
                };
            }
        }

        /// Writes the notice for a finished turn's save failure. While a
        /// session switch waits for the screen agent, the notice waits too:
        /// the switch hands off only rows already painted and then clears the
        /// transcript, so the new session shows it once instead, or the old
        /// one does if the switch is cancelled.
        pub fn writeFinishedSaveFailureNotice(app: *App, failure: anyerror) !void {
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "switch_deferred_save_failure"))
            {
                const persistence = &agents.screenAgentOf(app).session_persistence;
                if (persistence.pending_live_session_policy != null) {
                    if (persistence.switch_deferred_save_failure) |previous| {
                        debug_trace.logf(
                            "session",
                            "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                            .{@errorName(previous)},
                        );
                    }
                    persistence.switch_deferred_save_failure = failure;
                    debug_trace.logf("session", "save failure notice deferred reason=pending_session_switch save_err={s}", .{@errorName(failure)});
                    return;
                }
            }
            try writeSaveFailureNotice(app, failure);
        }

        fn nextTranscriptEntryId(app: *App) ?u32 {
            if (comptime !@hasField(App, "shell") or !@hasField(@TypeOf(app.shell), "notebook")) return null;
            return app.shell.notebook.next_entry_id;
        }

        /// Keeps the entry of a save-failure notice that was just written, so a
        /// switch can tell whether a frame painted it.
        fn rememberWrittenSaveFailure(app: *App, entry_id_before: ?u32, failure: anyerror) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "written_save_failure"))
            {
                return;
            }
            const entry_id = entry_id_before orelse return;
            if (nextTranscriptEntryId(app) == entry_id) return;
            agents.screenAgentOf(app).session_persistence.written_save_failure = .{ .entry_id = entry_id, .failure = failure };
        }

        /// Forgets the remembered save-failure notice once a committed frame
        /// painted it. Called after every committed frame: a later frame, a
        /// screen reset (Ctrl+L), or an invalid commit state can no longer
        /// show which rows were painted.
        pub fn notePaintedSaveFailure(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell") or !@hasDecl(@TypeOf(app.shell), "committedRowProvenance")) return;
            forgetPaintedSaveFailure(agent, app.shell.committedRowProvenance());
        }

        fn forgetPaintedSaveFailure(agent: *AppAgent, painted_rows: anytype) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return;
            }
            const written = agent.session_persistence.written_save_failure orelse return;
            if (savedNoticePainted(painted_rows, written.entry_id)) agent.session_persistence.written_save_failure = null;
        }

        /// The failure of a save-failure notice that no frame painted yet:
        /// `notePaintedSaveFailure` forgets a painted one. A switch hands off
        /// only painted rows and then clears the transcript, so such a notice
        /// must go to the next session.
        fn unpaintedSaveFailure(agent: *AppAgent) ?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return null;
            }
            const written = agent.session_persistence.written_save_failure orelse return null;
            return written.failure;
        }

        /// Takes the screen agent's unpainted save-failure notice. A screen
        /// reset hides every inline entry, so the caller writes it again.
        pub fn takeUnpaintedSaveFailure(app: *App) ?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "written_save_failure"))
            {
                return null;
            }
            const agent = agents.screenAgentOf(app);
            const failure = unpaintedSaveFailure(agent) orelse return null;
            agent.session_persistence.written_save_failure = null;
            return failure;
        }

        /// Moves an unpainted save-failure notice to the next session once the
        /// switch is committed. `noteSwitchSaveFailure` writes it there.
        fn carryUnpaintedSaveFailure(agent: *AppAgent, unpainted: ?anyerror) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return;
            }
            agent.session_persistence.written_save_failure = null;
            const failure = unpainted orelse return;
            if (agent.session_persistence.switch_deferred_save_failure != null) {
                // The pacer's held failure is newer; keep it and trace this one.
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                    .{@errorName(failure)},
                );
                return;
            }
            agent.session_persistence.switch_deferred_save_failure = failure;
            debug_trace.logf("session", "save failure notice carried reason=unpainted_at_switch save_err={s}", .{@errorName(failure)});
        }

        pub fn writeDroppedSaveFailureNotice(app: *App, failure: anyerror, reason: []const u8) void {
            writeSaveFailureNotice(app, failure) catch |err| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason={s} err={s} save_err={s}",
                    .{ reason, @errorName(err), @errorName(failure) },
                );
            };
        }

        const AppendHistoryMode = enum {
            strict,
            /// A rendered, user-visible finished turn. A validation or commit
            /// failure must not take the session down: commit in memory, warn,
            /// and keep the process alive.
            finished_prompt,
        };

        /// What a commit names of its turn: the workspace capture token, 0
        /// for none, and the turn's id, 0 for the turn whose writes come
        /// now. The loop can commit a turn after the next one began, so it
        /// names the turn (`Session.commitTurnOf`).
        const CommitIds = struct { capture: u64 = 0, host: u64 = 0 };

        fn appendHistoryTurnWithPendingPresentation(
            app: *App,
            agent: *AppAgent,
            turn: types.HistoryTurn,
            mode: AppendHistoryMode,
            snapshot_file_ownership: ?types.SnapshotFileOwnership,
            /// The turn's workspace capture token from its finished prompt,
            /// and its turn id (`types.FinishedPrompt.capture_turn`, `turn_id`).
            ids: CommitIds,
            defer_save_notice: bool,
        ) !?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence")) {
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, ids, defer_save_notice);
            }
            const interrupted = switch (turn) {
                .interrupted => |entry| entry,
                else => return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, ids, defer_save_notice),
            };
            var pending = agent.session_persistence.pending_cancelled_command orelse {
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, ids, defer_save_notice);
            };
            agent.session_persistence.pending_cancelled_command = null;
            const call = interrupted.tool_call orelse {
                pending.discard(app.alloc);
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, ids, defer_save_notice);
            };
            const is_command = try captured_command.isToolCall(
                app.alloc,
                call.name,
                call.arguments_json,
            );
            if (!is_command or
                !std.mem.eql(u8, call.id, pending.lifecycle_id.call_id))
            {
                pending.discard(app.alloc);
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, ids, defer_save_notice);
            }
            defer pending.discard(app.alloc);

            if (interrupted.cancelled_command) |authoritative| {
                var enriched_presentation = authoritative;
                if (enriched_presentation.command_artifact_handle == null) {
                    enriched_presentation.command_artifact_handle =
                        pending.command_artifact_handle;
                }
                var enriched_interrupted = interrupted;
                enriched_interrupted.cancelled_command = enriched_presentation;
                return appendHistoryTurnWithOutcome(
                    app,
                    agent,
                    .{ .interrupted = enriched_interrupted },
                    mode,
                    snapshot_file_ownership,
                    ids,
                    defer_save_notice,
                );
            }

            var enriched_interrupted = interrupted;
            enriched_interrupted.cancelled_command = .{
                .command_artifact_handle = pending.command_artifact_handle,
            };
            const enriched: types.HistoryTurn = .{ .interrupted = enriched_interrupted };
            return appendHistoryTurnWithOutcome(app, agent, enriched, mode, snapshot_file_ownership, ids, defer_save_notice);
        }

        fn ensurePendingCancelledCommand(
            app: *App,
            agent: *AppAgent,
            id: types.ToolLifecycleId,
        ) ?*PendingCancelledCommand {
            if (agent.session_persistence.pending_cancelled_command) |*pending| {
                if (pending.matches(id)) return pending;
                discardAnyPendingCancelledCommand(app, agent, "lifecycle_replaced");
            }

            const call_id = app.alloc.dupe(u8, id.call_id) catch |err| {
                debug_trace.logf(
                    "session",
                    "cancelled command metadata identity unavailable call_id={s} err={s}",
                    .{ id.call_id, @errorName(err) },
                );
                return null;
            };
            agent.session_persistence.pending_cancelled_command = .{
                .lifecycle_id = .{
                    .turn_id = id.turn_id,
                    .call_id = call_id,
                },
            };
            return &agent.session_persistence.pending_cancelled_command.?;
        }

        fn discardPendingCancelledCommand(
            app: *App,
            agent: *AppAgent,
            id: types.ToolLifecycleId,
            reason: []const u8,
        ) void {
            const pending = if (agent.session_persistence.pending_cancelled_command) |*value|
                value
            else
                return;
            if (!pending.matches(id)) return;
            discardAnyPendingCancelledCommand(app, agent, reason);
        }

        fn discardAnyPendingCancelledCommand(app: *App, agent: *AppAgent, reason: []const u8) void {
            const pending = if (agent.session_persistence.pending_cancelled_command) |*value|
                value
            else
                return;
            debug_trace.logf(
                "session",
                "cancelled command metadata discarded call_id={s} reason={s}",
                .{ pending.lifecycle_id.call_id, reason },
            );
            pending.discard(app.alloc);
            agent.session_persistence.pending_cancelled_command = null;
        }

        fn appendHistoryTurnWithOutcome(
            app: *App,
            agent: *AppAgent,
            turn: types.HistoryTurn,
            mode: AppendHistoryMode,
            snapshot_file_ownership: ?types.SnapshotFileOwnership,
            ids: CommitIds,
            defer_save_notice: bool,
        ) !?anyerror {
            var prepared = try (if (comptime @hasDecl(@TypeOf(agent.session), "prepareHistoryEntry"))
                agent.session.prepareHistoryEntry(app.alloc, turn)
            else
                types.dupeHistoryTurn(app.alloc, turn));
            var prepared_owned = true;
            defer if (prepared_owned) types.freeHistoryTurn(app.alloc, prepared);
            if (comptime !agents.hasAgentField(App, "session_persistence")) {
                if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                    agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                    prepared_owned = false;
                } else {
                    try agent.session.appendHistoryEntry(app.alloc, prepared);
                }
                if (snapshot_file_ownership) |ownership| ownership.transfer();
                ensureCachedSessionTitle(app, agent) catch {};
                commitJsHostSnapshot(app, agent, "history_turn", .clear);
                return null;
            }
            // The turn's end capture was taken on its worker as the turn
            // finished (`endWorkspaceCapture`); this commit, which may run on
            // the UI thread, only writes what is held, and a retry reuses it.
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            if (agent.session_persistence.v2) |v2| {
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                const save_failure = try commitV2HistoryTurn(app, agent, v2, &prepared, mode, ids, defer_save_notice);
                if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                    agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                    prepared_owned = false;
                } else {
                    try agent.session.appendHistoryEntry(app.alloc, prepared);
                }
                if (snapshot_file_ownership) |ownership| ownership.transfer();
                ensureCachedSessionTitle(app, agent) catch {};
                return save_failure;
            }
            agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                prepared_owned = false;
            } else {
                try agent.session.appendHistoryEntry(app.alloc, prepared);
            }
            if (snapshot_file_ownership) |ownership| ownership.transfer();
            ensureCachedSessionTitle(app, agent) catch {};
            commitJsHostSnapshot(app, agent, "history_turn", .clear);
            return null;
        }

        /// Saves a finished turn to v2 with v1's failure modes. Returning
        /// cleanly means the caller commits the turn in memory: it was saved,
        /// a close held its end back, or its failure was recorded and shown.
        fn commitV2HistoryTurn(
            app: *App,
            agent: *AppAgent,
            v2: *session_adapter.Session,
            prepared: *types.HistoryTurn,
            mode: AppendHistoryMode,
            ids: CommitIds,
            defer_save_notice: bool,
        ) !?anyerror {
            const failure: anyerror = saved: {
                v2.prepareTurnOf(ids.host, prepared) catch |err| break :saved err;
                const captures = &agent.session_persistence.turn_capture;
                // The token the turn's finished prompt carried, never one
                // asked of `captures`: a turn the UI commits late must not
                // take a later turn's captures (D98). The session writes
                // none when it no longer holds this token's.
                const capture_token: ?session_adapter.Session.CaptureTurn = if (ids.capture != 0) @fromBackingInt(ids.capture) else null;
                if (comptime turn_capture.supported) {
                    if (agent.session_persistence.workspace_capture) debug_trace.logf("workspace", "event=workspace_capture_commit session={s} held={} thread={d}", .{ v2.id(), capture_token != null, std.Thread.getCurrentId() });
                }
                // The turn it commits, which may end after the next turn
                // began (`Session.commitTurnOf`).
                v2.commitTurnOf(ids.host, prepared.*, agent.session.languageSnapshot(), capture_token) catch |err| break :saved err;
                captures.committed(capture_token);
                return null;
            };
            // A close held the turn's end back (`Session.admit`): the turn
            // stays open for the next launch, so nothing failed to save. This
            // is the one place a finished turn's save becomes a save failure,
            // so no notice, deferred notice, or shutdown failure ever carries
            // it (`tests/tla/recovery/HeadlessClose.tla` CloseResumes).
            if (failure == error.TurnEndHeld) return null;
            switch (mode) {
                .strict => return failure,
                .finished_prompt => {
                    recordShutdownFailure(agent, failure);
                    if (!defer_save_notice) {
                        try writeSaveFailureNotice(app, failure);
                    }
                    return @as(?anyerror, failure);
                },
            }
        }

        /// What a workspace capture of `agent`'s session needs, or null when
        /// captures are off or the session is not saved.
        fn workspaceCaptureContext(app: *App, agent: *AppAgent) ?turn_capture.Context {
            if (comptime !@hasField(App, "workspace_root")) return null;
            const persistence = &agent.session_persistence;
            if (!persistence.workspace_capture) return null;
            const v2 = persistence.v2 orelse return null;
            // The session's own store: a subagent's agent has no `v2_store`.
            return .{ .session = v2, .home = v2.store.home, .path = app.workspace_root, .alloc = std.heap.c_allocator, .cancel = captureCancelFlag(agent) };
        }

        /// The flag that ends `agent`'s workspace captures early: set by a
        /// cancel that stops its turn, never by a steer or a subagent's report
        /// that only interrupts the model (`WorkerRuntime.turn_cancel_requested`).
        fn captureCancelFlag(agent: *AppAgent) ?*const std.atomic.Value(bool) {
            if (comptime !agents.hasAgentField(App, "worker") or !@hasField(@FieldType(AppAgent, "worker"), "turn_cancel_requested")) return null;
            return &agent.worker.turn_cancel_requested;
        }

        /// `AgentRuntimeDeps.reach_workspace` on v2 (D98).
        pub fn reachWorkspace(app: *App, agent: *AppAgent, dir: []const u8, tool_name: []const u8) void {
            const context = workspaceCaptureContext(app, agent) orelse return;
            agent.session_persistence.turn_capture.reach(context, dir, tool_name, &agent.session_persistence.write_mutex);
        }

        /// `AgentRuntimeDeps.start_workspace_capture` on v2 (D98).
        pub fn startWorkspaceCapture(app: *App, agent: *AppAgent, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
            const captures = &agent.session_persistence.turn_capture;
            if (step == .settle) return captures.settle();
            const context = workspaceCaptureContext(app, agent) orelse return;
            switch (step) {
                .begin => captures.begin(context, fresh),
                .capture => captures.start(context, &agent.session_persistence.write_mutex),
                .settle => unreachable,
            }
        }

        /// The repository as the turn left it, taken on the agent's worker
        /// as its turn finishes and before the finished prompt reaches the
        /// UI, whose commit writes it (D98). Returns the turn's token, which
        /// the finished prompt carries to that commit; null when captures
        /// are off. A capture can take seconds, so it never runs on the UI
        /// thread.
        pub fn endWorkspaceCapture(app: *App, agent: *AppAgent) ?session_adapter.Session.CaptureTurn {
            if (comptime !turn_capture.supported) return null;
            const context = workspaceCaptureContext(app, agent) orelse return null;
            return agent.session_persistence.turn_capture.end(context, &agent.session_persistence.write_mutex);
        }

        /// Writes `patch` to `agent`'s own session, and for main to the
        /// person's settings as well. A subagent's model choice is kept in its
        /// own session alone, so a choice made for it from any view, with the
        /// card, the picker or `/model` on its screen, never changes the
        /// person's settings (`src/core/app/provider_runtime.zig`
        /// `subagentPreferences`).
        pub fn commitRuntimePreferences(
            app: *App,
            agent: *AppAgent,
            given: SessionPreferencePatch,
        ) PreferenceCommitResult {
            var result = PreferenceCommitResult{};
            // The model may be `agent`'s own saved one, as a fork's instance
            // hands in after a provider switch: the session patch frees that
            // text, so every write below reads this copy.
            const model_copy: ?[]u8 = if (given.model) |model| app.alloc.dupe(u8, model) catch |err| {
                result.settings_error = err;
                result.session_error = err;
                return result;
            } else null;
            defer if (model_copy) |model| app.alloc.free(model);
            var patch = given;
            patch.model = model_copy;
            applySessionPreferencePatch(app, agent, patch) catch |err| {
                result.session_error = err;
            };
            if (patch.model != null or patch.fast_mode != null) {
                agent.session_persistence.fast_mode_model_bound =
                    patch.model != null and patch.fast_mode != null;
            }
            // A subagent keeps no workspace seed for new sessions either: its
            // preferences live in its own session alone.
            const subagent = if (comptime @hasField(App, "screen_owner")) agent.role == .subagent else false;

            if (!subagent) {
                var settings_attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    patch.userSettingsPatch(),
                );
                switch (settings_attempt) {
                    .outcome => |outcome| {
                        result.settings_outcome = outcome;
                        settings_attempt = undefined;
                    },
                    .failure => |failure| {
                        result.settings_error = failure.err;
                        result.settings_failure_cleanup = failure.cleanup;
                        settings_attempt = undefined;
                    },
                }
            }
            if (result.settings_error == null and !subagent) {
                applyPreferencePatch(
                    app.alloc,
                    &agent.session_persistence.workspace_preferences,
                    patch,
                ) catch |err| {
                    result.session_error = err;
                };
            }

            if (result.session_error == null) {
                commitJsHostSnapshot(app, agent, "preferences", .keep);
            }

            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (agent.session_persistence.v2) |v2| {
                if (result.session_error != null) return result;
                const preferences = agent.session_persistence.session_preferences orelse return result;
                // An instance launched after the first runs this run's pair
                // in its preferences (`keepRunPair`). The session keeps its
                // own pair unless this change picked a model.
                var without_run_model: ?session_codec.DurableSessionPreferences = null;
                defer if (without_run_model) |*value| value.deinit(app.alloc);
                if (patch.model == null and isLaterInstance(app, agent)) {
                    without_run_model = withSavedModel(app.alloc, v2, preferences) catch |err| {
                        result.session_error = err;
                        warnDegraded(app, agent, err) catch {};
                        return result;
                    };
                }
                v2.setPreferences(without_run_model orelse preferences) catch |err| {
                    result.session_error = err;
                    warnDegraded(app, agent, err) catch {};
                };
                return result;
            }
            return result;
        }

        /// `preferences` with the model and provider `v2` has saved in place of
        /// theirs. Caller owns.
        fn withSavedModel(
            alloc: Allocator,
            v2: *session_adapter.Session,
            preferences: session_codec.DurableSessionPreferences,
        ) !session_codec.DurableSessionPreferences {
            var saved = try v2.currentPreferences(alloc);
            defer saved.deinit(alloc);
            var copy = try preferences.dupe(alloc);
            errdefer copy.deinit(alloc);
            const model = try alloc.dupe(u8, saved.model);
            alloc.free(copy.model);
            copy.model = model;
            copy.provider = saved.provider;
            return copy;
        }

        pub fn activeSessionId(agent: *AppAgent) ?[]const u8 {
            if (agent.session_persistence.v2) |v2| return v2.id();
            if (agent.session_persistence.js_host_session) |*owner| return owner.state.id;
            return null;
        }

        /// The id of `agent`'s session once it is on disk, so `fx --resume`
        /// finds it; null for one that holds no turn yet (D2).
        pub fn savedSessionId(agent: *AppAgent) ?[]const u8 {
            const v2 = agent.session_persistence.v2 orelse return null;
            if (!v2.saved()) return null;
            return v2.id();
        }

        /// Writes an OSC 7577 resume report after each main loop pass, and only
        /// when the main chat's saved session changes. It runs only when the
        /// terminal gave fx a token. The main chat, not a subagent on screen, is
        /// what a restart brings back.
        /// A resume report that names the session folder also starts the Rex
        /// resume rule, once per process.
        pub fn reportProgramResume(app: *App) void {
            if (comptime (!@hasField(App, "program_resume") or !@hasDecl(App, "programResumeToken"))) return;
            const token = App.programResumeToken() orelse return;
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("program_resume", "report dropped reason=no_open_instance", .{});
                return;
            };
            const session_id = savedSessionId(agent) orelse return;
            if (!app.program_resume.changed(session_id)) return;
            const folder = sessionFolderRealPath(app.alloc, agent) catch |err| blk: {
                debug_trace.logf("program_resume", "reason=folder_unavailable err={s}", .{@errorName(err)});
                break :blk null;
            };
            defer if (folder) |path| app.alloc.free(path);
            const report = programResumeBytes(app, token, session_id, folder) orelse return;
            const resumed = app.program_resume.reported;
            const kind: []const u8 = if (resumed) "resume" else "clear";
            debug_trace.logf("program_resume", "report kind={s} bytes={d}", .{ kind, report.bytes.len });
            app.writeProgramResume(report.bytes);
            if (resumed and report.names_folder) {
                if (folder) |path| startRexRule(app, path);
            }
        }

        /// Shows one notice when the Rex resume rule was added. Every other
        /// outcome is only traced.
        pub fn noticeRexRule(app: *App) void {
            if (comptime !@hasField(App, "rex_rule")) return;
            const outcome = app.rex_rule.takeOutcome() orelse return;
            if (outcome != .added) {
                debug_trace.logf("rex_rule", "outcome={s}", .{@tagName(outcome)});
                return;
            }
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rule", "notice dropped reason=no_open_instance", .{});
                return;
            };
            app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "rex",
                .tone = .information,
                .body = "fx added its Rex resume rule",
            }) catch |err| debug_trace.logf("rex_rule", "notice dropped err={s}", .{@errorName(err)});
        }

        const ProgramResumeReport = struct {
            bytes: []const u8,
            /// True when the report names the session folder, not the session ID.
            names_folder: bool,
        };

        /// The report for the main chat's session. It names `folder` when the
        /// folder is known and fits, and the session ID otherwise. The caller
        /// keeps ownership of `folder`.
        fn programResumeBytes(app: *App, token: []const u8, session_id: []const u8, folder: ?[]const u8) ?ProgramResumeReport {
            const Reporter = @TypeOf(app.program_resume);
            // pathForPeerReexec allocates two copies of the path, so twice the path size fits any path fx can hold.
            var path_buffer: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
            const executable: []const u8 = App.programResumeExecutable(&path_buffer) orelse "fx";
            const process = Reporter.Process{
                .pid = @intCast(std.c.getpid()),
                .time_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s),
                .executable = executable,
                .cwd = app.workspace_root,
            };
            if (folder) |path| {
                // `update` records the session before it encodes, so a folder that does not fit is checked here, not by a second call.
                if (Reporter.resumeValueFits(token, process, path)) {
                    const bytes = app.program_resume.update(token, process, session_id, path) orelse return null;
                    return .{ .bytes = bytes, .names_folder = true };
                }
                debug_trace.logf("program_resume", "reason=folder_does_not_fit", .{});
            }
            const bytes = app.program_resume.update(token, process, session_id, session_id) orelse return null;
            return .{ .bytes = bytes, .names_folder = false };
        }

        /// Starts the Rex resume rule for the session folder that a resume report
        /// named. The Installer runs it once per process and ignores later calls,
        /// and it copies what it keeps, so the arguments live in a scratch arena.
        fn startRexRule(app: *App, session_folder: []const u8) void {
            if (comptime !@hasField(App, "rex_rule")) return;
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rule", "start dropped reason=no_open_instance", .{});
                return;
            };
            const sessions_dir = std.Io.Dir.path.dirname(session_folder) orelse return;
            var scratch = std.heap.ArenaAllocator.init(app.alloc);
            defer scratch.deinit();
            const alloc = scratch.allocator();
            const state_dir = rexStateDir(alloc, agent) catch |err| {
                debug_trace.logf("rex_rule", "state dir unavailable err={s}", .{@errorName(err)});
                return;
            };
            app.rex_rule.start(app.alloc, .{
                .env = .{
                    .rex_bin_dir = io_mod.getenv("REX_BIN_DIR"),
                    .rex_block = io_mod.getenv("REX_BLOCK"),
                    .rex_server = io_mod.getenv("REX_SERVER"),
                    .xdg_config_home = io_mod.getenv("XDG_CONFIG_HOME"),
                    .home = io_mod.getenv("HOME"),
                    .token_ok = true,
                },
                .workspace_root = app.workspace_root,
                .state_dir = state_dir,
                .sessions_dir = sessions_dir,
                .exe_path = ownExePath(alloc),
                .setting_on = app.rex_resume_rule_enabled,
                .pid = @intCast(std.c.getpid()),
            });
        }

        /// fx's own absolute path for the Rex rule. The Linux fallback is
        /// `/proc/<pid>/exe`, which names one process, so a rule written with it
        /// would never match again; that path counts as unknown.
        fn ownExePath(alloc: Allocator) ?[]const u8 {
            const path = self_exe.pathForPeerReexec(alloc) catch return null;
            if (std.mem.startsWith(u8, path, "/proc/")) {
                alloc.free(path);
                return null;
            }
            return path;
        }

        const rex_state_dir_name = "rex";

        /// `<profile root>/rex`, the folder the Rex resume rule keeps its state in.
        fn rexStateDir(alloc: Allocator, agent: *AppAgent) ![]u8 {
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;
            return profile_paths.rootPath(alloc, v2.store.home, &.{rex_state_dir_name});
        }

        /// The real path of the main chat's saved session folder. Caller owns it.
        fn sessionFolderRealPath(alloc: Allocator, agent: *AppAgent) ![]u8 {
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;
            const folder = try v2.folderPath(alloc);
            defer alloc.free(folder);
            return io_mod.realpathAlloc(alloc, folder);
        }

        /// Writes the report that removes this terminal's resume record, when fx
        /// has reported one. Called when the person quits.
        pub fn clearProgramResume(app: *App) void {
            if (comptime (!@hasField(App, "program_resume") or !@hasDecl(App, "programResumeToken"))) return;
            const token = App.programResumeToken() orelse return;
            const pid: u32 = @intCast(std.c.getpid());
            const time_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
            const bytes = app.program_resume.clear(token, pid, time_s) orelse return;
            debug_trace.logf("program_resume", "report kind=clear bytes={d}", .{bytes.len});
            app.writeProgramResume(bytes);
        }

        /// Replaces the cached footer title. App owns the copy.
        pub fn setCachedSessionTitle(app: *App, agent: *AppAgent, title: []const u8) !void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            agent.session_title.clearRetainingCapacity();
            try appendTitleWithoutControlBytes(app, agent, title);
            syncTerminalTitle(app, agent);
            renameRexSession(app, agent);
        }

        /// In a Rex tab, asks Rex to name its session after the main chat's
        /// title. A subagent's title never reaches Rex. The rename runs in the
        /// background and decides there whether Rex lets agents rename.
        fn renameRexSession(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "rex_rename") or !@hasField(App, "main_agent")) return;
            const first = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rename", "rename dropped reason=no_open_instance", .{});
                return;
            };
            if (agent != first) return;
            if (firstFramePending(app)) return app.rex_rename.deferUntilFirstFrame();
            requestRexRename(app, agent);
        }

        /// Sends the rename that a resumed title asked for before the first
        /// frame, once the frame is on screen.
        pub fn renameRexSessionAfterFirstFrame(app: *App) void {
            if (comptime !@hasField(App, "rex_rename") or !@hasField(App, "main_agent")) return;
            if (firstFramePending(app)) return;
            if (!app.rex_rename.takeDeferred()) return;
            const first = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rename", "rename dropped reason=no_open_instance", .{});
                return;
            };
            requestRexRename(app, first);
        }

        fn firstFramePending(app: *App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            if (comptime !@hasField(@TypeOf(app.shell), "render_requests")) return false;
            return app.shell.render_requests.hasReason(.first_frame);
        }

        fn requestRexRename(app: *App, agent: *AppAgent) void {
            const title = cachedSessionTitle(agent) orelse return;
            app.rex_rename.request(app.alloc, .{
                .env = .{
                    .rex_bin_dir = io_mod.getenv("REX_BIN_DIR"),
                    .rex_block = io_mod.getenv("REX_BLOCK"),
                    .rex_server = io_mod.getenv("REX_SERVER"),
                },
                .workspace_root = app.workspace_root,
                .setting_on = app.rex_session_rename_enabled,
                .title = title,
            });
        }

        pub fn clearCachedSessionTitle(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            agent.session_title.clearRetainingCapacity();
            syncTerminalTitle(app, agent);
        }

        /// Drops C0 and DEL bytes before the cached title reaches the statusline.
        /// Derived titles come from untrusted prompt text and display sidecars;
        /// `/rename` input is already rejected by `session_display_metadata.validateTitle`.
        fn appendTitleWithoutControlBytes(app: *App, agent: *AppAgent, title: []const u8) !void {
            var start: usize = 0;
            for (title, 0..) |byte, index| {
                if (byte >= 0x20 and byte != 0x7f) continue;
                try agent.session_title.appendSlice(app.alloc, title[start..index]);
                start = index + 1;
            }
            try agent.session_title.appendSlice(app.alloc, title[start..]);
        }

        fn terminalTitle(app: *App) host_capability.TerminalTitle {
            if (comptime @hasDecl(App, "terminalTitle")) {
                return app.terminalTitle();
            }
            if (comptime builtin.is_test) return host_capability.unavailable_terminal_title;
            @compileError("interactive session runtime requires a terminal title host capability");
        }

        /// Terminal tabs show the agent on screen: its session title once one
        /// exists, before its first prompt the running build and workspace.
        /// Another agent's title leaves the tab alone until it is on screen.
        pub fn syncTerminalTitle(app: *App, agent: *AppAgent) void {
            if (comptime !provider_runtime.supported(App)) return;
            // The agent the user sees, not a hidden one the loop is visiting,
            // as the terminal's program status does.
            if (comptime @hasField(App, "agent_on_screen")) {
                const on_screen: *const AppAgent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
                if (agent != on_screen) return;
            }
            syncTerminalTitleWith(app, agent, terminalTitle(app));
        }

        pub fn syncTerminalTitleWith(
            app: *App,
            agent: *AppAgent,
            provider: host_capability.TerminalTitle,
        ) void {
            if (comptime !provider_runtime.supported(App)) return;
            if (cachedSessionTitle(agent)) |title| {
                provider.set(title);
                return;
            }
            const basename = if (comptime @hasField(App, "workspace_root"))
                std.Io.Dir.path.basename(app.workspace_root)
            else
                "";
            const folder = if (basename.len == 0) "workspace" else basename;
            const prefix = "fx v" ++ build_options.app_version ++ " | ";
            var label_buffer: [prefix.len + std.Io.Dir.max_path_bytes]u8 = undefined;
            const label = std.mem.print(&label_buffer, "{s}{s}", .{ prefix, folder }) catch |err| {
                debug_trace.logf("session", "terminal title workspace omitted err={s}", .{@errorName(err)});
                provider.set("fx v" ++ build_options.app_version);
                return;
            };
            provider.set(label);
        }

        pub fn cachedSessionTitle(agent: *AppAgent) ?[]const u8 {
            if (comptime !agents.hasAgentField(App, "session_title")) return null;
            return if (agent.session_title.items.len == 0) null else agent.session_title.items;
        }

        /// Derives and caches the title on the first turn of a fresh session.
        /// Derivation freezes at the first usable prompt, so this is a no-op
        /// once a title is cached.
        pub fn ensureCachedSessionTitle(app: *App, agent: *AppAgent) !void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            if (agent.session_title.items.len > 0) return;
            var display = session_display_metadata.deriveFromHistory(
                app.alloc,
                agent.session.agent.history.items,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            defer display.deinit(app.alloc);
            if (!display.present) return;
            try setCachedSessionTitle(app, agent, display.title);
        }

        /// Starts background title generation for a fresh session on the first
        /// user prompt submit. Fire-and-forget: every gate failure is a silent
        /// no-op because the locally derived title remains in place. The
        /// generated title is applied by `pollSessionTitleGeneration`.
        pub fn maybeStartSessionTitleGeneration(app: *App, agent: *AppAgent, prompt: []const u8) void {
            if (comptime host_target.is_wasm) return;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            if (comptime !@hasField(App, "session_title_generation")) return;
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (comptime !@hasField(App, "auth")) return;
            if (comptime !@hasDecl(App, "agentStreamProvider")) return;
            if (comptime !@hasDecl(App, "sessionTitleModel")) return;
            if (comptime !provider_runtime.supported(App)) return;

            const excerpt = session_title_generation.promptExcerpt(prompt) orelse return;
            const title_model = titleModelFor(app, agent, app.sessionTitleModel(agent));
            const session_id = activeSessionId(agent) orelse return;
            const gate: session_title_generation.Gate = .{
                .setting_enabled = app.session_title_generation,
                .provider_supports_titles = title_model != null,
                .session_untitled = agent.session_title.items.len == 0 and
                    agent.session.agent.history.items.len == 0,
                .recovery_replay = false,
                .task_running = agent.session_persistence.title_generation.task != null,
                .title_started = agent.session_persistence.title_generation.startedFor(session_id),
            };
            if (!session_title_generation.shouldGenerate(gate)) {
                var without_record = gate;
                without_record.title_started = false;
                if (session_title_generation.shouldGenerate(without_record)) {
                    debug_trace.logf("session", "event=title_generation_skipped reason=already_started session={s}", .{session_id});
                }
                return;
            }

            switch (spawnTitleTask(app, agent, session_id, title_model.?, excerpt, .first_prompt)) {
                .spawned => |task| agent.session_persistence.title_generation.start(task),
                .no_sign_in => return,
                .failed => |err| agent.session_persistence.title_generation.recordSpawnFailure(session_id, title_model.?, err),
            }
        }

        const TitleSpawn = union(enum) {
            spawned: *session_title_generation.Task,
            /// The app holds no sign-in, or one that `agent`'s provider does
            /// not take.
            no_sign_in,
            failed: anyerror,
        };

        /// Starts one background title request for `agent`'s session. The app
        /// holds one sign-in for all its instances, so the request goes out
        /// only with a sign-in that `agent`'s provider takes (R4.8), and with
        /// the session's AI Gateway routing.
        fn spawnTitleTask(
            app: *App,
            agent: *AppAgent,
            session_id: []const u8,
            title_model: []const u8,
            excerpt: []const u8,
            source: session_title_generation.Source,
        ) TitleSpawn {
            const credential = app.auth.gatewayCredential() orelse return .no_sign_in;
            const provider = provider_runtime.providerOf(app, agent);
            if (!model_provider.authorizesCredential(provider, credential.source)) {
                debug_trace.logf("session", "event=title_generation_skipped reason=sign_in_not_for_provider provider={t} source={t} session={s}", .{ provider, credential.source, session_id });
                return .no_sign_in;
            }

            const routing: model_capabilities.GatewayRouting = if (comptime agents.hasAgentField(App, "worker")) routing: {
                const settings = agent.worker.effectiveAgentTurnSettings();
                break :routing .on(provider, settings.provider_order, settings.provider_strict);
            } else .{};
            const task = session_title_generation.Task.create(.{
                .session_id = session_id,
                .model = title_model,
                .prompt_excerpt = excerpt,
                .source = source,
                .api_key = credential.api_key,
                .gateway_team = credential.gateway_team,
                .account_id = app.auth.accountId(),
                .credential_source = credential.source,
                .reads_shared_sign_in = true,
                .stream_provider = app.agentStreamProvider(agent),
                .gateway_routing = routing,
            }) catch |err| return .{ .failed = err };
            task.spawn() catch |err| {
                debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={s}", .{@errorName(err)});
                task.destroy();
                return .{ .failed = err };
            };
            return .{ .spawned = task };
        }

        /// What a bare `/rename` did.
        pub const TitleRenameStart = union(enum) {
            started,
            already_running,
            /// The chat holds no message with text yet.
            nothing_to_name,
            no_session,
            /// Why fx cannot ask the title model, for a notice.
            unavailable: []const u8,
            /// The request could not start.
            failed: anyerror,
        };

        /// Asks the title model, in the background, to name `agent`'s session
        /// again from its newest messages. `pollSessionTitleGeneration`
        /// applies the answer. The `session_titles` setting turns off only the
        /// automatic first title: here the person asks for one.
        pub fn startTitleRename(app: *App, agent: *AppAgent) !TitleRenameStart {
            const unavailable_here: TitleRenameStart = .{ .unavailable = "fx can't ask a model for a title here" };
            if (comptime host_target.is_wasm) return unavailable_here;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return unavailable_here;
            if (comptime !agents.hasAgentField(App, "session")) return unavailable_here;
            if (comptime !@hasField(App, "auth")) return unavailable_here;
            if (comptime !@hasDecl(App, "agentStreamProvider")) return unavailable_here;
            if (comptime !@hasDecl(App, "sessionTitleModel")) return unavailable_here;
            if (comptime !provider_runtime.supported(App)) return unavailable_here;

            if (agent.session_persistence.title_generation.rename_task != null) return .already_running;
            const excerpt = try session_title_generation.recentMessagesExcerpt(app.alloc, agent.session.agent.history.items) orelse return .nothing_to_name;
            defer app.alloc.free(excerpt);
            const session_id = activeSessionId(agent) orelse return .no_session;
            const title_model = titleModelFor(app, agent, app.sessionTitleModel(agent)) orelse
                return .{ .unavailable = session_title_generation.no_title_model_text };
            return switch (spawnTitleTask(app, agent, session_id, title_model, excerpt, .recent_messages)) {
                .spawned => |task| started: {
                    agent.session_persistence.title_generation.startRename(task);
                    debug_trace.logf("session", "event=title_rename_started session={s}", .{session_id});
                    break :started .started;
                },
                .no_sign_in => .{ .unavailable = session_title_generation.needs_sign_in_text },
                .failed => |err| .{ .failed = err },
            };
        }

        /// The provider's title model, or a Token Pass model when the team
        /// has Token Pass and the agent's AI Gateway model is a Token Pass
        /// model.
        fn titleModelFor(app: *App, agent: *AppAgent, provider_title_model: ?[]const u8) ?[]const u8 {
            const default_model = provider_title_model orelse return null;
            if (comptime !provider_runtime.supported(App)) return default_model;
            if (provider_runtime.providerOf(app, agent) != .gateway) return default_model;
            return token_pass_team.modelForSideCall(.title, provider_runtime.modelOf(app, agent), default_model);
        }

        /// Applies `agent`'s finished title requests on the main loop: the one a
        /// bare `/rename` asked for and the session's first. Returns true when
        /// the session title changed.
        pub fn pollSessionTitleGeneration(app: *App, agent: *AppAgent) !bool {
            const renamed = try applyTitleRename(app, agent);
            const generated = try applyGeneratedTitle(app, agent);
            return renamed or generated;
        }

        /// Saves the title a bare `/rename` asked for as the person's own, so a
        /// generated first title never replaces it, or keeps the old title and
        /// says why.
        fn applyTitleRename(app: *App, agent: *AppAgent) !bool {
            if (comptime host_target.is_wasm) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (comptime !agents.hasAgentField(App, "session_title")) return false;
            const task = agent.session_persistence.title_generation.takeCompletedRename() orelse return false;
            defer task.destroy();
            // An answer for another session, title or failure, says nothing
            // about the one on screen now.
            const active_id = activeSessionId(agent) orelse "";
            if (!std.mem.eql(u8, active_id, task.session_id)) {
                debug_trace.logf("session", "event=title_rename_apply result=dropped reason=session_changed session={s}", .{task.session_id});
                return false;
            }
            const title = task.takeTitle() orelse {
                debug_trace.logf("session", "event=title_rename_apply result=unavailable session={s}", .{task.session_id});
                try writeTitleRenameKept(app, agent, task.failure_reason orelse .spawn_failed, task.failure_detail);
                return false;
            };
            defer std.heap.c_allocator.free(title);
            renameActiveSession(app, agent, title) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.EmptyTitle, error.TitleTooLong, error.InvalidTitle, error.MultilineTitle => {
                    try writeTitleRenameKept(app, agent, .unsanitizable, "");
                    return false;
                },
                error.NoActiveSession => {
                    try writeTitleRenameKept(app, agent, .no_active_session, "");
                    return false;
                },
                else => {
                    // The title is set for this process; only the save failed.
                    debug_trace.logf("session", "event=title_rename_apply result=unsaved session={s} err={s}", .{ task.session_id, @errorName(err) });
                    const notice = try app.alloc.print("renamed for this process but not saved ({s})", .{@errorName(err)});
                    defer app.alloc.free(notice);
                    try writeTitleRenameNotice(app, agent, .warning, notice);
                    return true;
                },
            };
            debug_trace.logf("session", "event=title_rename_apply result=installed session={s}", .{task.session_id});
            const notice = try app.alloc.print("renamed to \"{s}\"", .{cachedSessionTitle(agent) orelse title});
            defer app.alloc.free(notice);
            try writeTitleRenameNotice(app, agent, .neutral, notice);
            return true;
        }

        /// `kept "<title>": <why> (<detail>)`, for a bare `/rename` that gave no
        /// new title.
        fn writeTitleRenameKept(app: *App, agent: *AppAgent, reason: session_title_generation.FailureReason, detail: []const u8) !void {
            try writeTitleRenameKeptText(app, agent, session_title_generation.failureText(reason), detail);
        }

        fn writeTitleRenameKeptText(app: *App, agent: *AppAgent, why: []const u8, detail: []const u8) !void {
            var notice: std.Io.Writer.Allocating = .init(app.alloc);
            defer notice.deinit();
            if (cachedSessionTitle(agent)) |current| {
                try notice.writer.print("kept \"{s}\": {s}", .{ current, why });
            } else {
                try notice.writer.print("kept the current title: {s}", .{why});
            }
            if (detail.len > 0) try notice.writer.print(" ({s})", .{detail});
            try writeTitleRenameNotice(app, agent, .warning, notice.written());
        }

        /// Says what a bare `/rename` did as it starts, so the person sees at
        /// once that fx is working on it (R2.1).
        pub fn announceTitleRenameStart(app: *App, agent: *AppAgent, start: TitleRenameStart) !void {
            switch (start) {
                .started => try writeTitleRenameNotice(app, agent, .neutral, "naming the session from its recent messages…"),
                .already_running => try writeTitleRenameNotice(app, agent, .neutral, "already naming the session"),
                .nothing_to_name => try writeTitleRenameNotice(app, agent, .neutral, session_title_generation.nothing_to_name_text),
                .no_session => try writeTitleRenameNotice(app, agent, .@"error", "no active session to rename"),
                .unavailable => |why| try writeTitleRenameKeptText(app, agent, why, ""),
                .failed => |err| try writeTitleRenameKept(app, agent, .spawn_failed, @errorName(err)),
            }
        }

        /// A `/rename` result shows on the screen of the agent it renamed; on
        /// another screen it would read as that agent's.
        fn writeTitleRenameNotice(app: *App, agent: *AppAgent, tone: types.NoticeTone, body: []const u8) !void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            if (agents.screenAgentOf(app) != agent) {
                debug_trace.logf("session", "event=title_rename_notice_skipped reason=agent_not_on_screen", .{});
                return;
            }
            try app.writeDomainNotice(.{ .topic = "session", .tone = tone, .body = body }, true);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        /// Applies a finished background first-title generation.
        fn applyGeneratedTitle(app: *App, agent: *AppAgent) !bool {
            if (comptime host_target.is_wasm) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (comptime !agents.hasAgentField(App, "session_title")) return false;
            if (comptime !agents.hasAgentField(App, "session")) return false;
            const task = agent.session_persistence.title_generation.takeCompleted() orelse return false;
            defer task.destroy();
            agent.session_persistence.title_generation.recordFinished(task);
            const title = task.takeTitle() orelse {
                debug_trace.logf("session", "event=title_generation_apply result=unavailable session={s}", .{task.session_id});
                return false;
            };
            defer std.heap.c_allocator.free(title);
            const active_id = activeSessionId(agent) orelse {
                debug_trace.logf("session", "event=title_generation_apply result=dropped reason=no_active_session", .{});
                agent.session_persistence.title_generation.recordDropped(.no_active_session, "");
                return false;
            };
            if (!std.mem.eql(u8, active_id, task.session_id)) {
                debug_trace.logf(
                    "session",
                    "event=title_generation_apply result=dropped reason=session_changed session={s} active={s}",
                    .{ task.session_id, active_id },
                );
                agent.session_persistence.title_generation.recordDropped(.session_changed, "");
                return false;
            }
            var installed = false;
            {
                agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                if (agent.session_persistence.v2) |v2| {
                    installed = v2.installGeneratedTitle(agent.session.agent.history.items, title) catch |err| {
                        debug_trace.logf(
                            "session",
                            "event=title_generation_apply result=failed session={s} err={s}",
                            .{ task.session_id, @errorName(err) },
                        );
                        agent.session_persistence.title_generation.recordDropped(.install_failed, @errorName(err));
                        return false;
                    };
                    if (!installed) {
                        agent.session_persistence.title_generation.recordDropped(.user_title_present, "");
                    }
                } else {
                    debug_trace.logf(
                        "session",
                        "event=title_generation_apply result=dropped reason=not_writable session={s}",
                        .{task.session_id},
                    );
                    agent.session_persistence.title_generation.recordDropped(.not_writable, "");
                }
            }
            if (!installed) return false;
            try setCachedSessionTitle(app, agent, title);
            invalidateSessionPickerCaches(agent);
            debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
            return true;
        }

        pub const RenameError = session_display_metadata.TitleError || error{NoActiveSession};

        /// Renames the active session in memory and in session metadata.
        pub fn renameActiveSession(app: *App, agent: *AppAgent, raw: []const u8) !void {
            const title = try session_display_metadata.validateTitle(raw);
            if (comptime !agents.hasAgentField(App, "session_persistence")) return error.NoActiveSession;
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;

            try setCachedSessionTitle(app, agent, title);
            // The person's title wins over one a bare `/rename` still waits
            // for, also when the save below fails.
            agent.session_persistence.title_generation.dropRename("person_named");

            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            try v2.rename(title);
            invalidateSessionPickerCaches(agent);
        }

        pub fn activeSessionDisplayPath(
            agent: *AppAgent,
            alloc: Allocator,
        ) !?[]u8 {
            const v2 = agent.session_persistence.v2 orelse return null;
            return try v2.folderPath(alloc);
        }

        pub fn childCapability(agent: *AppAgent) ?*session_child_store.SessionChildCapability {
            if (agent.session_persistence.v2 == null) return null;
            return activeChildCapability(agent) catch null;
        }

        /// The open session's side-file capability.
        fn activeChildCapability(agent: *AppAgent) !*session_child_store.SessionChildCapability {
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            return v2.childCapability();
        }

        pub fn subagentHost(app: *App) ?*subagent_tool_host.Runtime {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return app.main_agent.session_persistence.subagent_host;
        }

        /// The host of the agent in context: main's for main, a subagent's
        /// own for a subagent, where its `subagent` calls go.
        pub fn ownSubagentHost(agent: *AppAgent) ?*subagent_tool_host.Runtime {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return agent.session_persistence.subagent_host;
        }

        /// Points what holds `agent` back at the app after `App.init` copies
        /// it: the store's notice and the subagent host.
        pub fn rebindAfterMove(app: *App, agent: *AppAgent) void {
            syncAcceptedInputHooks(agent);
            if (agent.session_persistence.v2_store) |store| {
                if (store.notice != null) store.notice = .{ .context = app, .emit = conversionNotice };
            }
            const host = agent.session_persistence.subagent_host orelse return;
            host.rebindHost(app, subagentAuthorityResolver(app));
            bindToolboxBehind(app, host);
        }

        /// Points `host`'s children at the app's tools behind toolbox, so a
        /// child whose profile lists one keeps toolbox to reach it. Bound
        /// again after the app moves, as the host's callbacks are.
        fn bindToolboxBehind(app: *App, host: *subagent_tool_host.Runtime) void {
            if (comptime @hasField(App, "toolbox_behind")) host.authority_resolver.toolbox_behind = &app.toolbox_behind;
        }

        /// Stops the subagent host, joining its child threads, before the
        /// session they append to can close (`tests/tla/session_manager/Wiring.tla`
        /// ParentOutlivesChildren).
        pub fn disableSubagentHost(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.subagent_host) |host| {
                host.deinit();
                agent.session_persistence.subagent_host = null;
            }
            if (agent.session_persistence.v2_children) |children| {
                children.deinit();
                app.alloc.destroy(children);
                agent.session_persistence.v2_children = null;
            }
        }

        pub fn finalizePersistence(app: *App, agent: *AppAgent) void {
            // The picker's open ends before the screen it serves goes, which
            // `App.deinit` frees next (`tests/tla/session_picker/SessionOpen.tla`
            // ShellOutlivesWorker).
            agent.session_persistence.session_picker_open.deinit();
            closeWritableSession(app, agent);
        }

        pub fn recordShutdownFailure(agent: *AppAgent, err: anyerror) void {
            if (agent.session_persistence.shutdown_failure == null) {
                agent.session_persistence.shutdown_failure = err;
            }
            debug_trace.logf("session", "shutdown finished prompt persistence failed err={s}", .{@errorName(err)});
        }

        pub fn finalizePersistenceWithResumeHandoff(app: *App, agent: *AppAgent) ?ResumeHandoff {
            endHookedSession(app, agent);
            return closeWritableSessionWithResumeHandoff(app, agent);
        }

        /// The session a resume line names when the process's exit is cut
        /// before its own close: the one that close would name for `agent`,
        /// or null when it would name none.
        pub fn exitResumeSessionId(agent: *AppAgent) ?[]const u8 {
            const v2 = agent.session_persistence.v2 orelse return null;
            if (!shouldCreateResumeHandoff(.{
                .intent = agent.session_persistence.resume_handoff_intent,
                .has_writable_session = true,
                .is_pristine = !v2.saved(),
            })) return null;
            return v2.id();
        }

        pub fn requestResumeHandoff(agent: *AppAgent) void {
            agent.session_persistence.resume_handoff_intent = .requested;
        }

        pub fn requestUpgradeResumeHandoff(agent: *AppAgent) void {
            agent.session_persistence.resume_handoff_intent = .upgrade_requested;
        }

        /// Takes back `requestUpgradeResumeHandoff` when the restart is cancelled.
        pub fn cancelUpgradeResumeHandoff(agent: *AppAgent) void {
            if (agent.session_persistence.resume_handoff_intent != .upgrade_requested) return;
            agent.session_persistence.resume_handoff_intent = .none;
        }

        pub fn prepareResumeHandoff(agent: *AppAgent) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (agent.session_persistence.v2 == null) return error.SessionPersistenceUnavailable;
        }

        pub fn suspendToJobControl(app: *App, footer_rows: u16) !void {
            const paste_events_enabled = if (comptime @hasField(App, "terminal_input_runtime"))
                app.terminal_input_runtime.paste_events_enabled
            else
                true;
            return app_lifecycle.suspendToJobControl(
                &app.terminal,
                &app.shell,
                &app.metrics,
                footer_rows,
                paste_events_enabled,
            );
        }

        pub fn deinitPersistence(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.switch_deferred_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=persistence_deinit save_err={s}",
                    .{@errorName(failure)},
                );
                agent.session_persistence.switch_deferred_save_failure = null;
            }
            closeWritableSession(app, agent);
            agent.session_persistence.deinit(app.alloc);
        }

        pub fn deinitPersistenceForProcessExit(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.switch_deferred_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=process_exit save_err={s}",
                    .{@errorName(failure)},
                );
                agent.session_persistence.switch_deferred_save_failure = null;
            }
            closeWritableSession(app, agent);
            agent.session_persistence.deinitForProcessExit(app.alloc);
            finishCaptureMaintenance(app, agent);
        }

        /// Retention's maintenance is the process's, so only the process's
        /// end finishes it, once every worker has stopped (D98): the main
        /// agent's persistence goes last. An agent's close, the first
        /// instance's included, runs on the input loop while fx goes on, so it
        /// leaves the maintenance running and never waits for it. The
        /// maintenance owns copies of what it reads and opens its own session
        /// store, so a close frees nothing it uses.
        pub fn finishCaptureMaintenance(app: *App, agent: *AppAgent) void {
            if (comptime !turn_capture.supported or !@hasField(App, "main_agent")) return;
            if (agent != &app.main_agent) return;
            turn_capture.finishMaintenance();
        }

        /// The fork copies that agents' closes left running
        /// (`turn_capture.ForkCopy.leave`) end here, for a full teardown that
        /// the process outlives, such as a host's or a test's, once every agent
        /// that could own one has closed. The process's end awaits them in
        /// `Persistence.deinitForProcessExit` (RULES.md R3.9).
        pub fn finishLeftForkCopies() void {
            if (comptime !turn_capture.supported) return;
            turn_capture.finishLeftForkCopies();
        }

        pub fn requestPersistenceShutdown(agent: *AppAgent) void {
            agent.session_persistence.session_picker_load.requestStop();
            agent.session_persistence.session_picker_open.cancel("shutdown");
            agent.session_persistence.title_generation.requestStop();
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                agent.session_persistence.pending_input_restore.onSessionClosed();
            }
        }

        fn LiveHistorySink(comptime SinkApp: type) type {
            return struct {
                app: *SinkApp,
                /// Whose history this is, for the names of its MCP calls.
                agent: ?*AppAgent = null,
                /// Keeps the paths of the edits replayed, when this replay
                /// opens the session (see `recordResumedEdit`).
                resumed_edits: ?*change_tracker.ChangeTracker = null,

                const Self = @This();

                fn appendNotice(self: *Self, notice: types.SemanticNotice) !void {
                    try self.app.writeDomainNotice(notice, true);
                }

                fn setCreatedAtMs(_: *Self, _: i64) void {}

                fn materializeCommandReplay(_: *const Self) bool {
                    return true;
                }

                fn appendTurnSummary(self: *Self, summary: types.TurnSummary) !void {
                    if (comptime @hasField(SinkApp, "shell")) {
                        if (comptime @hasDecl(@TypeOf(self.app.shell), "appendTurnSummaryEntry")) {
                            _ = try self.app.shell.appendTurnSummaryEntry(self.app.alloc, summary);
                        }
                    }
                }

                fn appendUserTurn(self: *Self, user: types.UserTurn, has_prior_turns: bool) !void {
                    try self.app.writeUserPromptCardWithSpacing(user, has_prior_turns);
                }

                fn appendRaw(self: *Self, text: []const u8) !void {
                    try self.app.writeTranscript(text, true);
                }

                fn appendTurnCancellation(self: *Self, question: transcript_runtime.CancelQuestion) !void {
                    const line = try transcript_runtime.formatHistoricalTurnCancellation(self.app.alloc, question);
                    defer self.app.alloc.free(line);
                    try self.app.writeTranscriptClassified(
                        line,
                        true,
                        .turn_cancellation,
                    );
                }

                fn appendToolStatus(
                    self: *Self,
                    kind: types.ToolOutcomeKind,
                    status: []const u8,
                ) !u32 {
                    if (comptime @hasDecl(SinkApp, "writeCompletedToolStatusReturningEntryId")) {
                        return self.app.writeCompletedToolStatusReturningEntryId(kind, status, true);
                    }
                    try self.app.writeCompletedToolStatus(kind, status, true);
                    return 0;
                }

                fn appendCommandOutput(
                    self: *Self,
                    stream: command_output_content.Stream,
                    text: []const u8,
                ) !void {
                    try self.app.writeCommandOutputChunk(stream, text, true);
                }

                fn finishCommandOutput(self: *Self) !void {
                    try self.app.flushCommandOutputSummary(true);
                }

                fn attachHistoricalToolDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetail")) {
                        try self.app.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolDetailWithLifecycle(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                    lifecycle_id: types.ToolLifecycleId,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetailWithLifecycle")) {
                        try self.app.attachHistoricalToolDetailWithLifecycle(
                            entry_id,
                            call,
                            result,
                            lifecycle_id,
                        );
                    } else {
                        try self.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolDetailAfterCommandOutput(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetailAfterCommandOutput")) {
                        try self.app.attachHistoricalToolDetailAfterCommandOutput(
                            entry_id,
                            call,
                            result,
                        );
                    } else {
                        try self.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolCallWithoutResult(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolCallWithoutResult")) {
                        try self.app.attachHistoricalToolCallWithoutResult(entry_id, call);
                    }
                }

                fn attachHistoricalBridgeCall(
                    self: *Self,
                    entry_id: u32,
                    tool: []const u8,
                    outcome: types.ToolOutcomeKind,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalBridgeCall")) {
                        try self.app.attachHistoricalBridgeCall(entry_id, tool, outcome);
                    }
                }

                pub fn attachHistoricalMcpToolName(self: *Self, entry_id: u32, name: types.McpToolName) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalMcpToolName")) {
                        try self.app.attachHistoricalMcpToolName(entry_id, name);
                    }
                }

                fn attachHistoricalCommandOutput(self: *Self, entry_id: u32) void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCommandOutput")) {
                        self.app.attachHistoricalCommandOutput(entry_id);
                    }
                }

                fn attachHistoricalCancelledCommandDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    command_artifact_handle: ?[]const u8,
                    replayed_output: bool,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCancelledCommandDetail")) {
                        try self.app.attachHistoricalCancelledCommandDetail(
                            entry_id,
                            call,
                            command_artifact_handle,
                            replayed_output,
                        );
                    }
                }

                fn attachHistoricalCancelledCallDetail(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCancelledCallDetail")) {
                        try self.app.attachHistoricalCancelledCallDetail(entry_id, call);
                    }
                }

                fn appendQuestionResolution(
                    self: *Self,
                    answers: []const types.QuestionAnswer,
                ) !u32 {
                    return self.app.writeHistoricalQuestionResolution(answers);
                }

                fn appendDiff(self: *Self, payload: diff.DiffEntryPayload) !void {
                    try self.app.registerAndEmitDiffBlock(payload);
                }

                fn appendAssistantText(self: *Self, text: []const u8) !void {
                    try SinkApp.pacerEmit(self.app, text);
                }

                fn appendAssistantTable(
                    self: *Self,
                    table: assistant_presentation.TablePayload,
                ) !void {
                    try self.app.appendAssistantTable(table);
                }

                fn appendAssistantCodeBlock(
                    self: *Self,
                    block: assistant_presentation.CodeBlockPayload,
                ) !void {
                    try self.app.appendAssistantCodeBlock(block);
                }

                fn appendAssistantThematicRule(self: *Self) !void {
                    try self.app.appendAssistantThematicRule();
                }
            };
        }

        fn DetachedHistorySink(comptime Projection: type) type {
            return struct {
                app: *App,
                projection: *Projection,
                labels: *const HistoricalSessionLabels,
                /// Whose history this is, for the names of its MCP calls.
                agent: ?*AppAgent = null,
                /// The session the history comes from, when it is not yet
                /// the agent's open one: the picker's open replays first.
                session: ?*session_adapter.Session = null,
                /// Keeps the paths of the edits replayed, when this replay
                /// opens the session (see `recordResumedEdit`).
                resumed_edits: ?*change_tracker.ChangeTracker = null,

                const Self = @This();

                fn activityKind(self: *Self, call: types.ToolCall) types.ToolActivityKind {
                    return self.app.historicalToolActivityKind(agents.screenAgentOf(self.app), call);
                }

                /// Names the row of a saved call that acts on a terminal
                /// session, such as an interact or a stop, by the session's
                /// full launch command from its recorded label, so resumed
                /// rows reclip to the live width; `label` is the verb the
                /// finished row puts first.
                fn attachSessionCommandDisplay(self: *Self, entry_id: u32, call: types.ToolCall, label: []const u8) void {
                    var scratch_state = std.heap.ArenaAllocator.init(self.projection.alloc);
                    defer mem_utils.deinit_arena(scratch_state);
                    const scratch = scratch_state.allocator();
                    const reflow = historicalSessionReflow(scratch, self.app.toolRegistry(agents.screenAgentOf(self.app)), self.labels, call) orelse {
                        debug_trace.logf(
                            "session",
                            "historical session command unknown entry_id={d}",
                            .{entry_id},
                        );
                        return;
                    };
                    self.projection.setHistoricalToolCommandMetadata(
                        entry_id,
                        reflow,
                        label,
                    ) catch |err| debug_trace.logf(
                        "session",
                        "historical session command metadata unavailable entry_id={d} err={s}",
                        .{ entry_id, @errorName(err) },
                    );
                }

                fn attachCommandDisplay(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    // Use the app's live workspace root: the replayed status
                    // phrases are generated with that same root, so this keeps
                    // both halves of the row consistent. No live session runs
                    // a saved call's command, so a session action's row reads
                    // the session's recorded label.
                    switch (tooling_presentation.startedCommandRow(
                        self.projection.alloc,
                        self.app.toolRegistry(agents.screenAgentOf(self.app)),
                        self.app.workspace_root,
                        null,
                        call,
                    )) {
                        .named => |row| {
                            defer self.projection.alloc.free(row.display);
                            self.projection.setHistoricalToolCommandMetadata(
                                entry_id,
                                row.display,
                                row.action_label,
                            ) catch |err| debug_trace.logf(
                                "session",
                                "historical command metadata unavailable entry_id={d} err={s}",
                                .{ entry_id, @errorName(err) },
                            );
                        },
                        .session => |label| self.attachSessionCommandDisplay(entry_id, call, label),
                        .none, .unnamed => {},
                    }
                }

                fn appendNotice(self: *Self, notice: types.SemanticNotice) !void {
                    _ = try self.projection.appendNotice(notice);
                }

                fn setCreatedAtMs(self: *Self, created_at_ms: i64) void {
                    self.projection.setCreatedAtMs(created_at_ms);
                }

                fn materializeCommandReplay(_: *const Self) bool {
                    return false;
                }

                fn appendTurnSummary(self: *Self, summary: types.TurnSummary) !void {
                    try self.projection.appendTurnSummary(summary);
                }

                fn appendUserTurn(self: *Self, user: types.UserTurn, _: bool) !void {
                    // A report's turn comes back as its subagent row, as it
                    // showed live.
                    if (try subagent_reports.row(self.projection.alloc, user)) |shown| {
                        defer shown.deinit(self.projection.alloc);
                        const entry_id = try self.projection.appendToolStatus(shown.outcome, shown.status);
                        try self.projection.attachSubagentReportDetail(entry_id, subagent_reports.Row.call, shown.result(self.projection.created_at_ms));
                        return;
                    }
                    _ = try self.projection.appendUserTurn(user);
                }

                fn appendRaw(self: *Self, text: []const u8) !void {
                    _ = try self.projection.appendRawClassified(text, .unknown_raw);
                }

                fn appendTurnCancellation(self: *Self, question: transcript_runtime.CancelQuestion) !void {
                    const line = try transcript_runtime.formatHistoricalTurnCancellation(self.projection.alloc, question);
                    defer self.projection.alloc.free(line);
                    _ = try self.projection.appendRawClassified(
                        line,
                        .turn_cancellation,
                    );
                }

                fn appendToolStatus(
                    self: *Self,
                    kind: types.ToolOutcomeKind,
                    status: []const u8,
                ) !u32 {
                    return self.projection.appendToolStatus(kind, status);
                }

                fn appendCommandOutput(
                    self: *Self,
                    stream: command_output_content.Stream,
                    text: []const u8,
                ) !void {
                    try self.projection.appendCommandOutput(null, stream, text);
                }

                fn finishCommandOutput(self: *Self) !void {
                    try self.projection.finishCommandOutput(null);
                }

                fn attachHistoricalToolDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    try self.projection.attachHistoricalToolDetail(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolDetailWithLifecycle(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                    lifecycle_id: types.ToolLifecycleId,
                ) !void {
                    try self.projection.attachHistoricalToolDetailWithLifecycle(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                        lifecycle_id,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolDetailAfterCommandOutput(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    try self.projection.attachHistoricalToolDetailAfterCommandOutput(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolCallWithoutResult(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                ) !void {
                    try self.projection.attachHistoricalToolCallWithoutResult(entry_id, call);
                }

                fn attachHistoricalBridgeCall(
                    self: *Self,
                    entry_id: u32,
                    tool: []const u8,
                    outcome: types.ToolOutcomeKind,
                ) !void {
                    try self.projection.attachHistoricalBridgeCall(entry_id, tool, outcome);
                }

                pub fn attachHistoricalMcpToolName(self: *Self, entry_id: u32, name: types.McpToolName) !void {
                    if (comptime @hasDecl(Projection, "attachHistoricalMcpToolName")) {
                        try self.projection.attachHistoricalMcpToolName(entry_id, name);
                    }
                }

                fn attachHistoricalCommandOutput(self: *Self, entry_id: u32) void {
                    self.projection.attachHistoricalCommandOutput(entry_id);
                }

                fn attachHistoricalCancelledCommandDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    command_artifact_handle: ?[]const u8,
                    replayed_output: bool,
                ) !void {
                    try self.projection.attachHistoricalCancelledCommandDetail(
                        entry_id,
                        call,
                        command_artifact_handle,
                        replayed_output,
                    );
                    // The live row's command metadata, so the compact view
                    // shows the command's short form, as it did live.
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalCancelledCallDetail(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    try self.projection.attachHistoricalCancelledCallDetail(entry_id, call, self.activityKind(call));
                }

                fn appendQuestionResolution(
                    self: *Self,
                    answers: []const types.QuestionAnswer,
                ) !u32 {
                    return self.projection.appendQuestionAnswers(answers);
                }

                fn appendDiff(self: *Self, payload: diff.DiffEntryPayload) !void {
                    try self.projection.appendDiff(payload);
                }

                fn appendAssistantText(self: *Self, text: []const u8) !void {
                    try self.projection.appendAssistantText(text);
                }

                fn appendAssistantTable(
                    self: *Self,
                    table: assistant_presentation.TablePayload,
                ) !void {
                    try self.projection.appendAssistantTable(table);
                }

                fn appendAssistantCodeBlock(
                    self: *Self,
                    block: assistant_presentation.CodeBlockPayload,
                ) !void {
                    try self.projection.appendAssistantCodeBlock(block);
                }

                fn appendAssistantThematicRule(self: *Self) !void {
                    try self.projection.appendAssistantThematicRule();
                }
            };
        }

        /// Maps historical shell session ids to their launch-command label so a
        /// resumed transcript can render the same `Observed <command>` text the
        /// live session showed, after the in-memory execution registry is gone.
        /// Session ids restart per process, so a session resumed across epochs
        /// can contain two runs that both produced `shell-1`; the later record
        /// wins, matching the most recent epoch's live rendering.
        const HistoricalSessionLabels = struct {
            const Label = struct {
                /// Compact-bound text baked into frozen status lines.
                label: []const u8,
                /// Reflow-bound command stored as tool detail metadata so group
                /// projection can reclip resumed rows to the live terminal width.
                reflow: ?[]const u8,
            };

            workspace_root: []const u8,
            map: collections.StringArrayMap(Label) = .empty,
            /// Calls whose saved output later `read_tool_result` rows read, so
            /// those rows name them as the live session did.
            saved_output_sources: tool_presentation.ReplayedSavedOutputSources = .{},

            fn deinit(self: *HistoricalSessionLabels, alloc: Allocator) void {
                var it = self.map.iterator();
                while (it.next()) |entry| {
                    alloc.free(entry.key_ptr.*);
                    alloc.free(entry.value_ptr.label);
                    if (entry.value_ptr.reflow) |value| alloc.free(value);
                }
                self.map.deinit(alloc);
                self.saved_output_sources.deinit(alloc);
            }
        };

        /// Returns the recorded launch-command label for a session-scoped call
        /// (borrowed from `labels`), or null when the session is unknown.
        fn historicalSessionTarget(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?[]const u8 {
            const entry = historicalSessionLabelEntry(arena, registry, labels, call) orelse return null;
            return entry.label;
        }

        /// Returns the recorded reflow-bound launch command for a
        /// session-scoped call (borrowed from `labels`), or null when the
        /// session is unknown or no full display was recorded.
        fn historicalSessionReflow(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?[]const u8 {
            const entry = historicalSessionLabelEntry(arena, registry, labels, call) orelse return null;
            return entry.reflow;
        }

        /// The recorded label of the session `call` acts on. Only a call
        /// whose presentation names a session target acts on one, as its
        /// live status line reads it (`tooling_presentation.sessionTargetId`):
        /// a `session_id` that any other call carries, such as a
        /// strict-schema run's "null", never names its row.
        fn historicalSessionLabelEntry(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?HistoricalSessionLabels.Label {
            const session_id = tooling_presentation.sessionTargetId(arena, registry, call) orelse return null;
            return labels.map.get(session_id);
        }

        /// Reads the session id out of a persisted shell status payload into
        /// `buffer`, returning a slice of it. The preview can be truncated
        /// mid-JSON, so fall back to a bounded scan for the leading
        /// `"session_id"` field when a full parse fails.
        fn historicalSessionIdFromOutput(
            alloc: Allocator,
            output: []const u8,
            buffer: *[128]u8,
        ) ?[]const u8 {
            if (copyParsedSessionId(alloc, output, buffer)) |session_id| return session_id;
            const key = "\"session_id\":\"";
            const start = (std.mem.find(u8, output, key) orelse return null) + key.len;
            const end = std.mem.findScalarPos(u8, output, start, '"') orelse return null;
            return copyHistoricalSessionId(output[start..end], buffer);
        }

        fn copyParsedSessionId(alloc: Allocator, output: []const u8, buffer: *[128]u8) ?[]const u8 {
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                alloc,
                output,
                .{},
            ) catch return null;
            defer parsed.deinit();
            if (parsed.value != .object) return null;
            const value = parsed.value.object.get("session_id") orelse return null;
            if (value != .string) return null;
            return copyHistoricalSessionId(value.string, buffer);
        }

        fn copyHistoricalSessionId(raw: []const u8, buffer: *[128]u8) ?[]const u8 {
            if (!validHistoricalSessionId(raw)) return null;
            @memcpy(buffer[0..raw.len], raw);
            return buffer[0..raw.len];
        }

        fn validHistoricalSessionId(session_id: []const u8) bool {
            if (session_id.len == 0 or session_id.len > 128) return false;
            for (session_id) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
            }
            return true;
        }

        /// Records the launch command of a completed `run` call whose result
        /// still owns a live session, so later interact/stop calls naming that
        /// session render the command instead of the raw session id. Calls
        /// that run no command, or whose result names no session, return
        /// without recording: an interact or a stop can carry a `command` the
        /// tool drops, such as a strict-schema model's "null", and that must
        /// not rename the session.
        fn recordHistoricalSessionLabel(
            app: *App,
            labels: *HistoricalSessionLabels,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) Allocator.Error!void {
            var scratch_state = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(scratch_state);
            const scratch = scratch_state.allocator();
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return;
            if (!tooling_presentation.isCapturedCommandCall(app.toolRegistry(agents.screenAgentOf(app)), call, args)) return;
            // The shell drops a null placeholder command before it runs.
            const command = tool_args.nullablePlaceholderStringArg(args, "command") orelse return;
            const output = if (result.output.len > 0)
                result.output
            else
                result.preview orelse return;
            var session_id_buffer: [128]u8 = undefined;
            const session_id = historicalSessionIdFromOutput(scratch, output, &session_id_buffer) orelse return;
            const label = (try tooling_presentation.formatHistoricalTerminalDisplayTarget(
                app.alloc,
                command,
                labels.workspace_root,
            )) orelse {
                debug_trace.logf(
                    "session",
                    "historical session label withheld call_id={s} session_id={s}",
                    .{ call.id, session_id },
                );
                return;
            };
            errdefer app.alloc.free(label);
            const reflow: ?[]const u8 = (try tooling_presentation.formatRunCommandDetailBounded(
                app.alloc,
                command,
                labels.workspace_root,
                tooling_presentation.max_run_command_reflow_bytes,
            )) orelse null;
            errdefer if (reflow) |value| app.alloc.free(value);
            const owned_id = try app.alloc.dupe(u8, session_id);
            errdefer app.alloc.free(owned_id);
            const gop = try labels.map.getOrPut(app.alloc, owned_id);
            if (gop.found_existing) {
                app.alloc.free(owned_id);
                app.alloc.free(gop.value_ptr.label);
                if (gop.value_ptr.reflow) |value| app.alloc.free(value);
            }
            gop.value_ptr.* = .{ .label = label, .reflow = reflow };
        }

        /// Reads an older compaction cycle of `agent`, whose transcript is
        /// on screen, from its session log for Ctrl+O: `back` cycles before
        /// the held entries, 1 being the newest. Finds where the cycle
        /// starts here, walking back from the cycles already found, and
        /// reads only that cycle's turns, on a background thread;
        /// `pollTranscriptArchive` replays them once they are read. A read of
        /// the same cycle already running goes on.
        pub fn loadTranscriptArchive(app: *App, agent: *AppAgent, back: u32) !void {
            if (comptime !@hasField(App, "shell") or !@hasDecl(App, "beginResumeProjection")) return error.TranscriptArchiveUnavailable;
            if (back == 0) return error.TranscriptArchiveUnavailable;
            const read = &agent.session_persistence.transcript_archive_read;
            const generation = app.shell.transcript_archive_generation;
            if (read.pendingFor(back, generation)) return;
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            const started_ns = io_mod.nanoTimestamp();
            const held_start = agent.session_persistence.resumed_archive_boundary orelse return error.TranscriptArchiveUnavailable;
            const cache = &agent.session_persistence.transcript_archive_boundaries;
            const stale = if (cache.key) |key| !std.meta.eql(key.newest, held_start) else true;
            if (stale) {
                cache.starts.clearRetainingCapacity();
                cache.key = .{ .newest = held_start, .holds_previous = false };
                cache.damaged_from = null;
                cache.held_start = held_start;
            }
            while (cache.starts.items.len < back) {
                // Below `back`, a u32, so the cast holds.
                const next_back: u32 = @intCast(cache.starts.items.len + 1);
                const end = (if (next_back == 1) cache.held_start else cache.starts.items[next_back - 2]) orelse
                    return if (cache.damages(next_back)) error.TranscriptArchiveDamaged else error.TranscriptArchiveUnavailable;
                try cache.starts.append(app.alloc, cache.startOf(next_back, try v2.previousCompactionCursor(end)));
            }
            const start = cache.starts.items[back - 1];
            const reader = try v2.cycleReader(std.heap.c_allocator);
            try read.start(reader, .{ .back = back, .start = start, .generation = generation });
            debug_trace.logf("full_transcript_cache", "archive_read_started back={d} generation={d} find_us={d}", .{
                back,
                generation,
                @divTrunc(io_mod.nanoTimestamp() - started_ns, std.time.ns_per_us),
            });
        }

        /// The detached transcript a finished read's turns replay into, a
        /// few turns per loop turn (`pollTranscriptArchive`).
        const ArchiveReplay = struct {
            alloc: Allocator,
            projection: resume_projection.ResumeProjection,
            labels: HistoricalSessionLabels,
            has_prior_turns: bool = false,
            /// The next turn to replay.
            next: usize = 0,
            replay_ns: i128 = 0,
            /// The longest loop turn spent replaying.
            longest_slice_ns: i128 = 0,

            fn create(app: *App, back: u32) !*ArchiveReplay {
                const self = try app.alloc.create(ArchiveReplay);
                errdefer app.alloc.destroy(self);
                self.* = .{
                    .alloc = app.alloc,
                    .projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1),
                    .labels = .{ .workspace_root = app.workspace_root },
                };
                // Apart from the live ids: Ctrl+O joins this cycle to the held entries.
                self.projection.runtime.notebook.next_entry_id = transcript_runtime.archiveEntryIdBase(back);
                return self;
            }

            fn destroy(context: *anyopaque) void {
                const self: *ArchiveReplay = @ptrCast(@alignCast(context));
                self.projection.deinit();
                self.labels.deinit(self.alloc);
                self.alloc.destroy(self);
            }
        };

        /// How long one loop turn replays a read's turns before it lets
        /// input and painting run; a turn always replays whole.
        const archive_replay_slice_ns: i128 = 4 * std.time.ns_per_ms;

        /// Replays the cycle a background read of `agent`'s session log
        /// finished into a detached transcript, a few turns per call, and
        /// installs it for Ctrl+O once every turn is in. A read that a
        /// compaction, resume, or drop made stale is dropped. Returns whether
        /// it installed one.
        pub fn pollTranscriptArchive(app: *App, agent: *AppAgent) !bool {
            if (comptime !@hasField(App, "shell") or !@hasDecl(App, "beginResumeProjection")) return false;
            const read = &agent.session_persistence.transcript_archive_read;
            if (read.dropIfStale(app.shell.transcript_archive_generation)) return false;
            const task = read.completed() orelse return false;
            const back = task.request.back;
            const outcome = advanceTranscriptArchiveReplay(app, agent, task) catch |err| {
                read.finish();
                return err;
            };
            switch (outcome) {
                .replaying => return false,
                .installed => {
                    read.finish();
                    return true;
                },
                .empty_cycle_skipped => {
                    // This read is done, so the next one is not taken for it.
                    read.finish();
                    try loadTranscriptArchive(app, agent, back);
                    return false;
                },
            }
        }

        const ArchiveReplayOutcome = enum { replaying, installed, empty_cycle_skipped };

        /// One loop turn of `pollTranscriptArchive`'s replay of `task`'s
        /// turns, and the install once they are all in.
        fn advanceTranscriptArchiveReplay(app: *App, agent: *AppAgent, task: *session_persistence.TranscriptArchiveRead.Task) !ArchiveReplayOutcome {
            if (task.failure) |err| return err;
            const back = task.request.back;
            const cache = &agent.session_persistence.transcript_archive_boundaries;
            const replay: *ArchiveReplay = if (task.replay) |held| @ptrCast(@alignCast(held.state)) else blk: {
                const created = try ArchiveReplay.create(app, back);
                task.replay = .{ .state = created, .deinit_fn = ArchiveReplay.destroy };
                break :blk created;
            };
            var sink = DetachedHistorySink(resume_projection.ResumeProjection){
                .app = app,
                .projection = &replay.projection,
                .labels = &replay.labels,
            };
            const slice_started_ns = io_mod.nanoTimestamp();
            while (replay.next < task.turns.items.len) {
                try replayHistoryToSinkIncremental(app, agent, &sink, task.turns.items[replay.next..][0..1], &replay.has_prior_turns, &replay.labels);
                replay.next += 1;
                if (io_mod.nanoTimestamp() - slice_started_ns >= archive_replay_slice_ns) break;
            }
            const slice_ns = io_mod.nanoTimestamp() - slice_started_ns;
            replay.replay_ns += slice_ns;
            replay.longest_slice_ns = @max(replay.longest_slice_ns, slice_ns);
            if (replay.next < task.turns.items.len) return .replaying;
            const projection = &replay.projection;
            if (projection.runtime.notebook.entries.items.len == 0) if (task.request.start) |empty_start| {
                // Two compactions with no turn between leave an empty cycle;
                // it is not a page of its own, so the cycle before it takes
                // its place. Each skip moves to an older compaction line, so
                // this ends.
                const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
                if (cache.starts.items.len < back) return error.TranscriptArchiveUnavailable;
                cache.starts.items[back - 1] = cache.startOf(back, try v2.previousCompactionCursor(empty_start));
                cache.starts.shrinkRetainingCapacity(back);
                debug_trace.logf("full_transcript_cache", "archive_empty_cycle_skipped back={d}", .{back});
                return .empty_cycle_skipped;
            };
            const archived = try projection.intoArchivedRuntime();
            const entries = archived.notebook.entries.items.len;
            // A read that stops at a damaged line still shows what it read.
            const damaged = task.damaged or cache.damages(back);
            try app.shell.installTranscriptArchive(app.alloc, back, task.request.start != null, archived, damaged);
            debug_trace.logf("full_transcript_cache", "archive_loaded back={d} entries={d} damaged={} read_us={d} replay_us={d} longest_slice_us={d}", .{
                back,
                entries,
                damaged,
                @divTrunc(task.read_ns, std.time.ns_per_us),
                @divTrunc(replay.replay_ns, std.time.ns_per_us),
                @divTrunc(replay.longest_slice_ns, std.time.ns_per_us),
            });
            return .installed;
        }

        /// Whether `agent`'s transcript is the one on the screen's slot: the
        /// agent on screen, or the hidden one a visit put there.
        fn transcriptInContext(app: *App, agent: *AppAgent) bool {
            if (comptime @hasDecl(App, "screenAgent")) return app.screenAgent() == agent;
            return true;
        }

        fn setResumedArchiveBoundary(agent: *AppAgent, visit: session_adapter.Session.CycleVisit) void {
            agent.session_persistence.resumed_archive_boundary = null;
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            // A cut cycle's older turns stay in the log, and Ctrl+O starts at
            // the cut as the screen does.
            if (visit.cut) return;
            const v2 = agent.session_persistence.v2 orelse return;
            const newest = v2.previousCompactionCursor(null) catch return;
            const boundary = if (!visit.holds_previous_cycle)
                newest.cursor
            else if (newest.cursor) |cursor|
                (v2.previousCompactionCursor(cursor) catch return).cursor
            else
                null;
            agent.session_persistence.resumed_archive_boundary = boundary;
        }

        /// Whether Ctrl+O can page into older compaction cycles: only when a
        /// resume left older cycles unloaded in the session log.
        fn syncTranscriptArchiveAvailable(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "transcript_archive_available")) return;
            if (!transcriptInContext(app, agent)) return;
            if (agent.session_persistence.v2 == null) {
                app.shell.transcript_archive_available = false;
                return;
            }
            app.shell.transcript_archive_available = agent.session_persistence.resumed_archive_boundary != null;
        }

        /// Builds the notebook of the agent in context from `history`, as
        /// resume builds main's: for a subagent's agent the first time this
        /// process shows its conversation. The projection is installed
        /// into a scratch transcript and only its slot is moved in, so the
        /// screen, which shows another agent, is untouched.
        pub fn rebuildChildView(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            if (comptime !@hasDecl(App, "installResumeProjectionInto")) return;
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            var projection = try app.beginResumeProjection(agent);
            defer projection.deinit();
            var sink = DetachedHistorySink(@TypeOf(projection)){
                .app = app,
                .projection = &projection,
                .labels = &labels,
                .agent = agent,
            };
            const visit = try replayResumedHistoryToSink(app, agent, &sink, history, &labels);
            try projection.finalize();
            var scratch: transcript_runtime.TranscriptRuntime = .{};
            defer scratch.deinit(app.alloc);
            // The install prepares history for the screen's width, so the
            // scratch takes the screen's view before anything reads it.
            scratch.adoptTranscriptView(&app.shell);
            // The scratch transcript runs the agent's window before the
            // replay is installed, as main's resume does.
            try scratch.setTranscriptWindowSaved(app.alloc, agent.session_persistence.v2 != null);
            try app.installResumeProjectionInto(agent, &projection, &scratch, visit.holds_previous_cycle);
            var slot: transcript_runtime.TranscriptSlot = .{};
            scratch.swapSlot(&slot);
            app.shell.swapSlot(&slot);
            transcript_runtime.TranscriptRuntime.deinitSlot(&slot, app.alloc);
            setResumedArchiveBoundary(agent, visit);
            syncTranscriptArchiveAvailable(app, agent);
        }

        /// Whether the replayed turns are the cycle before the newest
        /// compaction, because no turn finished after it, and whether the
        /// cycle was cut (`session_adapter.Session.CycleVisit`).
        fn replayResumedHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            context_history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !session_adapter.Session.CycleVisit {
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                // The screen holds the newest compaction cycle; Ctrl+O reads
                // the older ones from the log.
                if (agent.session_persistence.v2) |v2| {
                    const Visitor = struct {
                        app: *App,
                        agent: *AppAgent,
                        sink: @TypeOf(sink),
                        labels: *HistoricalSessionLabels,
                        has_prior_turns: bool = false,

                        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
                            return replayHistoryToSinkIncremental(self.app, self.agent, self.sink, &.{turn}, &self.has_prior_turns, self.labels);
                        }

                        /// The notice goes where the cut cycle's turns start.
                        pub fn cycleCut(self: *@This()) !void {
                            try self.sink.appendNotice(.{ .topic = "session", .tone = .information, .body = session_adapter.open_cut_notice });
                        }
                    };
                    var visitor = Visitor{ .app = app, .agent = agent, .sink = sink, .labels = labels };
                    return v2.visitHistorySinceCompaction(app.alloc, &visitor);
                }
            }
            try replayHistoryToSink(app, agent, sink, context_history, labels);
            return .{};
        }

        /// Replays `history` to `sink` with the resume notice. A fork's notice
        /// names the command that reopens its source, so it follows the
        /// replay, where it stays in view however long the session is; the
        /// other notices open it. Returns what `replayResumedHistoryToSink`
        /// returns.
        fn replayWithResumeNotice(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
            history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !session_adapter.Session.CycleVisit {
            // Only a real title enters the cache: the fallback placeholder must
            // not count as an existing title, or background title generation
            // would consider the session already named and never run.
            if (display.present) try setCachedSessionTitle(app, agent, display.title);
            if (notice != .fork) try writeResumeNotice(app, sink, display, notice);
            const visit = try replayResumedHistoryToSink(app, agent, sink, history, labels);
            if (notice == .fork) try writeResumeNotice(app, sink, display, notice);
            return visit;
        }

        fn writeResumeNotice(
            app: *App,
            sink: anytype,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
        ) !void {
            switch (notice) {
                .session => {
                    // A saved title is outside text (R4.6).
                    const title = try text_utils.dupeTerminalSafeText(app.alloc, display.title);
                    defer app.alloc.free(title);
                    try sink.appendNotice(.{
                        .topic = "session resumed",
                        .tone = .neutral,
                        .body = title,
                    });
                },
                .upgrade => |upgrade| {
                    var body: std.Io.Writer.Allocating = .init(app.alloc);
                    defer body.deinit();
                    try writeUpgradeNoticeBody(&body.writer, upgrade);
                    const owned_body = try body.toOwnedSlice();
                    defer app.alloc.free(owned_body);
                    try sink.appendNotice(.{
                        .topic = "",
                        .tone = .success,
                        .body = owned_body,
                    });
                },
                .fork => |source_id| {
                    const title = try text_utils.dupeTerminalSafeText(app.alloc, display.title);
                    defer app.alloc.free(title);
                    try sink.appendNotice(.{
                        .topic = "session forked",
                        .tone = .neutral,
                        .body = title,
                    });
                    // Plain lines, and the command alone on its own, so
                    // selecting that line copies only the command. The blank
                    // line keeps a row between it and the input box while it
                    // is the newest entry.
                    const lines = try app.alloc.print("Resume the original session with:\nfx --resume {s}\n\n", .{source_id});
                    defer app.alloc.free(lines);
                    try sink.appendRaw(lines);
                },
            }
        }

        /// A turn that resumed an interrupted request replays as the line it
        /// showed live, not as fx's note to the model.
        fn appendHistoryUserTurn(sink: anytype, user: types.UserTurn, has_prior_turns: bool) !void {
            if (std.mem.eql(u8, user.text, session_runtime.resumed_request_prompt)) {
                return sink.appendNotice(session_runtime.resumed_request_notice);
            }
            return sink.appendUserTurn(user, has_prior_turns);
        }

        fn replayHistory(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            var sink = LiveHistorySink(App){ .app = app, .agent = agent };
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            return replayHistoryToSink(app, agent, &sink, history, &labels);
        }

        fn replayHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !void {
            var has_prior_turns = false;
            return replayHistoryToSinkIncremental(app, agent, sink, history, &has_prior_turns, labels);
        }

        fn replayHistoryToSinkIncremental(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            history: []const types.HistoryTurn,
            has_prior_turns: *bool,
            labels: *HistoricalSessionLabels,
        ) !void {
            for (history) |turn| {
                switch (turn) {
                    .compacted_summary => {},
                    .assistant => |entry| {
                        if (promptTime(entry.user, entry.execution.turn_summary)) |at| sink.setCreatedAtMs(at);
                        try appendHistoryUserTurn(sink, entry.user, has_prior_turns.*);
                        has_prior_turns.* = true;
                        try writeExecutionHistoryToSink(app, agent, sink, entry.execution, labels);
                        if (entry.execution.turn_summary) |summary| {
                            sink.setCreatedAtMs(summary.completed_at_ms);
                        }
                        const final_calls = full_transcript_metadata.stepModelCalls(entry.execution.model_calls, entry.execution.tool_steps.len);
                        try writeModelCallNotices(sink, final_calls, .before);
                        if (entry.assistant.len > 0) {
                            try writeAssistantHistoryMarkdownToSink(app, sink, entry.assistant);
                        }
                        try writeModelCallNotices(sink, final_calls, .after);
                        if (entry.execution.turn_summary) |summary| {
                            try sink.appendTurnSummary(summary);
                        }
                    },
                    .interrupted => |entry| {
                        if (promptTime(entry.user, entry.execution.turn_summary)) |at| sink.setCreatedAtMs(at);
                        try appendHistoryUserTurn(sink, entry.user, has_prior_turns.*);
                        has_prior_turns.* = true;
                        try writeExecutionHistoryToSink(app, agent, sink, entry.execution, labels);
                        if (entry.execution.turn_summary) |summary| {
                            sink.setCreatedAtMs(summary.completed_at_ms);
                        }
                        const final_calls = full_transcript_metadata.stepModelCalls(entry.execution.model_calls, entry.execution.tool_steps.len);
                        try writeModelCallNotices(sink, final_calls, .before);
                        if (entry.assistant) |assistant| {
                            if (assistant.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, assistant);
                        }
                        try writeModelCallNotices(sink, final_calls, .after);
                        var wrote_cancelled_call = false;
                        if (entry.cancelled_command) |presentation| {
                            try writeCancelledCommandPresentation(app, agent, sink, entry.tool_call.?, presentation, labels);
                        } else if (try cancelledCallOf(app, agent, entry)) |call| {
                            wrote_cancelled_call = try writeCancelledCallPresentation(app, agent, sink, call, entry.cancelled_wait, labels);
                        }
                        if (entry.tool_call) |call| {
                            try writeBridgeCallRows(app, sink, entry.execution.bridge_calls, call.id);
                        }
                        // The cancelled call's row says the turn stopped, as
                        // it did live.
                        switch (interruptedTurnEnd(entry, wrote_cancelled_call)) {
                            .none => {},
                            .cancellation => try sink.appendTurnCancellation(entry.cancel_question),
                            .notice => try sink.appendNotice(
                                session_runtime.interruptedTurnNotice(entry),
                            ),
                        }
                        if (entry.execution.turn_summary) |summary| {
                            try sink.appendTurnSummary(summary);
                        }
                    },
                }
            }
        }

        /// Replay canonical session turns into a detached presentation using
        /// the exact same tool, message, markdown, diff, and command-output
        /// adapters as ordinary session resume.
        pub fn appendHistoryToDetachedProjection(
            app: *App,
            agent: *AppAgent,
            projection: anytype,
            history: []const types.HistoryTurn,
            has_prior_turns: *bool,
        ) !void {
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            var sink = DetachedHistorySink(@TypeOf(projection.*)){
                .app = app,
                .projection = projection,
                .labels = &labels,
                .agent = agent,
            };
            return replayHistoryToSinkIncremental(
                app,
                agent,
                &sink,
                history,
                has_prior_turns,
                &labels,
            );
        }

        /// The call a saved call shows as: for a toolbox run of a built-in
        /// tool, the call fx ran for it, so its rows read after a resume as
        /// they did live. Any other call as it is.
        fn shownHistoricalCall(app: *App, agent: *AppAgent, arena: std.mem.Allocator, call: types.ToolCall) !types.ToolCall {
            return try toolbox.shownBuiltinRun(arena, app.toolAdvertisementSet(agent).registry, call) orelse call;
        }

        /// The MCP tool a starting call runs or a toolbox open opens, for its
        /// compact rows: from the live catalog, which the session then
        /// records so a resume knows it before the servers connect (D46),
        /// else from that record. Null for any other call, and for one
        /// neither knows. Copied into `arena`.
        pub fn liveMcpToolName(
            app: *App,
            agent: *AppAgent,
            arena: std.mem.Allocator,
            tool_name: []const u8,
            arguments_json: ?[]const u8,
        ) !?types.McpToolName {
            const alias = try toolbox.mcpToolTarget(arena, tool_name, arguments_json) orelse return null;
            if (comptime @hasField(App, "mcp")) {
                if (try app.mcp.toolIdentity(arena, alias)) |identity| {
                    rememberMcpToolName(agent, alias, identity);
                    return .{ .server = identity.server, .tool = identity.tool };
                }
            }
            return recordedMcpToolName(agent, arena, alias);
        }

        /// Gives a saved MCP call's row the tool it ran: from the session's
        /// record, which says what the call ran, else from the live catalog.
        /// A call neither knows keeps a row that names no server.
        fn attachReplayedMcpToolName(app: *App, agent: *AppAgent, sink: anytype, entry_id: u32, alias: []const u8) !void {
            if (comptime !@hasDecl(@TypeOf(sink.*), "attachHistoricalMcpToolName")) return;
            var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena_state.deinit();
            const name = try replayedMcpToolName(app, agent, sink, arena_state.allocator(), alias) orelse return;
            try sink.attachHistoricalMcpToolName(entry_id, name);
        }

        /// The MCP tool `alias` named when a saved call ran: from the
        /// session's record, which says what the call ran, else from the live
        /// catalog. Null when neither knows it. Lives in `arena`.
        fn replayedMcpToolName(app: *App, agent: *AppAgent, sink: anytype, arena: std.mem.Allocator, alias: []const u8) !?types.McpToolName {
            if (try recordedMcpToolNameIn(agent, replaySessionOf(agent, sink), arena, alias)) |name| return name;
            if (comptime !@hasField(App, "mcp")) return null;
            const identity = try app.mcp.toolIdentity(arena, alias) orelse return null;
            return .{ .server = identity.server, .tool = identity.tool };
        }

        /// A saved call with the MCP tool it runs or opens named
        /// (`replayedMcpToolName`), so its status line names it as it did
        /// live, before the servers connect. Lives in `arena`.
        fn namedHistoricalCall(app: *App, agent: *AppAgent, sink: anytype, arena: std.mem.Allocator, call: types.ToolCall) !types.ToolCall {
            var named = call;
            if (try toolbox.mcpToolTarget(arena, call.name, call.arguments_json)) |alias| {
                named.mcp_tool = try replayedMcpToolName(app, agent, sink, arena, alias);
            }
            return named;
        }

        /// The session whose saved calls `sink` replays: one the picker is
        /// still opening, else the agent's open one.
        fn replaySessionOf(agent: *AppAgent, sink: anytype) ?*session_adapter.Session {
            if (comptime @hasField(@TypeOf(sink.*), "session")) {
                if (sink.session) |session| return session;
            }
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return agent.session_persistence.v2;
        }

        fn recordedMcpToolName(agent: *AppAgent, arena: std.mem.Allocator, alias: []const u8) !?types.McpToolName {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return recordedMcpToolNameIn(agent, agent.session_persistence.v2, arena, alias);
        }

        fn recordedMcpToolNameIn(agent: *AppAgent, replayed: ?*session_adapter.Session, arena: std.mem.Allocator, alias: []const u8) !?types.McpToolName {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            const session = replayed orelse return null;
            const identity = try agent.session_persistence.tool_identities.lookup(std.heap.c_allocator, arena, session, alias) orelse return null;
            return .{ .server = identity.server, .tool = identity.tool };
        }

        /// A record that cannot be written costs only the resumed rows' names.
        fn rememberMcpToolName(agent: *AppAgent, alias: []const u8, identity: anytype) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const session = agent.session_persistence.v2 orelse return;
            agent.session_persistence.tool_identities.remember(std.heap.c_allocator, session, alias, identity) catch |err| {
                debug_trace.logf("session", "MCP tool identity not recorded for resume tool={s} err={s}", .{ alias, @errorName(err) });
            };
        }

        fn writeCancelledCommandPresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            presentation: types.CancelledCommandPresentation,
            labels: *HistoricalSessionLabels,
        ) !void {
            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const call = try shownHistoricalCall(app, agent, action_arena.allocator(), model_call);
            const action = try app.describeToolActionDeniedWithAdvertised(
                agent,
                action_arena.allocator(),
                call,
                historicalSessionTarget(action_arena.allocator(), app.toolAdvertisementSet(agent).registry, labels, call),
                "Cancelled",
                &.{},
            );
            const entry_id = try writeCompletedToolStatus(sink, .cancelled, action);
            const replayed_output = try writeCommandReplay(
                app,
                agent,
                sink,
                presentation.output_replay,
                call.id,
            );
            try sink.attachHistoricalCancelledCommandDetail(
                entry_id,
                call,
                presentation.command_artifact_handle,
                replayed_output,
            );
        }

        /// The open call of a turn the user cancelled whose row a resume
        /// shows as live did: "Cancelled" and its call. A command's row comes
        /// from its `cancelled_command` presentation (D100), or not at all,
        /// and a question shows its prompt live and never a row
        /// (`startToolVisibleLifecycle`), through toolbox too. Null when the
        /// turn has no such call.
        fn cancelledCallOf(app: *App, agent: *AppAgent, entry: types.InterruptedHistoryTurn) !?types.ToolCall {
            if (entry.cancelled_command != null) return null;
            if (entry.terminal_reason != .cancelled or entry.cancellation_origin != .turn) return null;
            const call = entry.tool_call orelse return null;
            var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer shown_arena.deinit();
            const shown = try shownHistoricalCall(app, agent, shown_arena.allocator(), call);
            return switch (app.historicalToolActivityKind(agent, shown)) {
                .command, .ask => null,
                else => call,
            };
        }

        /// Writes the row of `model_call`, which the turn cancelled while it
        /// ran, as live wrote it, and returns whether it wrote one. A
        /// `subagent` wait names the subagents its row named live (D102); a
        /// wait saved before that names none. A call that names nothing after
        /// "Cancelled" gets no row, so the turn's own notice says it stopped.
        fn writeCancelledCallPresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            cancelled_wait: ?types.CancelledWaitPresentation,
            labels: *HistoricalSessionLabels,
        ) !bool {
            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const arena = action_arena.allocator();
            const call = try namedHistoricalCall(app, agent, sink, arena, try shownHistoricalCall(app, agent, arena, model_call));
            const target = if (cancelled_wait) |wait|
                wait.waited_for
            else
                historicalSessionTarget(arena, app.toolAdvertisementSet(agent).registry, labels, call) orelse
                    try tool_presentation.readToolResultDisplayTarget(
                        arena,
                        app.toolAdvertisementSet(agent).registry,
                        call,
                        &labels.saved_output_sources,
                    );
            const label = "Cancelled";
            const action = try app.describeToolActionDeniedWithAdvertised(agent, arena, call, target, label, &.{});
            if (std.mem.eql(u8, std.mem.trim(u8, action, " "), label)) return false;
            const entry_id = try writeCompletedToolStatus(sink, .cancelled, action);
            try sink.attachHistoricalCancelledCallDetail(entry_id, call);
            // An MCP call's row names the server and tool it ran, as live.
            if (try toolbox.mcpToolAlias(arena, call.name, call.arguments_json)) |alias| {
                try attachReplayedMcpToolName(app, agent, sink, entry_id, alias);
            }
            return true;
        }

        fn writeExecutionHistory(app: *App, agent: *AppAgent, execution: types.ExecutionMemory) !void {
            var sink = LiveHistorySink(App){ .app = app, .agent = agent };
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            return writeExecutionHistoryToSink(app, agent, &sink, execution, &labels);
        }

        fn writeExecutionHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            execution: types.ExecutionMemory,
            labels: *HistoricalSessionLabels,
        ) !void {
            var steering_index: usize = 0;
            for (execution.tool_steps, 0..) |step, step_index| {
                try writePersistedSteeringAtBoundary(
                    app,
                    sink,
                    execution.steering,
                    &steering_index,
                    step_index,
                );
                const calls = full_transcript_metadata.stepModelCalls(execution.model_calls, step_index);
                try writeModelCallNotices(sink, calls, .before);
                if (step.assistant) |assistant| {
                    if (assistant.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, assistant);
                }
                try writeModelCallNotices(sink, calls, .after);

                for (step.tool_calls) |call| {
                    if (findPersistedToolResult(step.tool_results, call.id)) |result| {
                        try writeCompletedToolResult(app, agent, sink, call, result, labels);
                        try writeBridgeCallRows(app, sink, execution.bridge_calls, call.id);
                        try writePermissionFeedback(sink, result.permission_feedback);
                    } else {
                        var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
                        defer shown_arena.deinit();
                        try writeUnreportedToolStatus(app, sink, try shownHistoricalCall(app, agent, shown_arena.allocator(), call));
                        try writeBridgeCallRows(app, sink, execution.bridge_calls, call.id);
                    }
                }

                for (step.tool_results) |result| {
                    if (!hasPersistedToolCall(step.tool_calls, result.tool_call_id)) {
                        try writeUnpairedToolResult(app, sink, result);
                        try writePermissionFeedback(sink, result.permission_feedback);
                    }
                }
            }
            while (steering_index < execution.steering.len) : (steering_index += 1) {
                const steering = execution.steering[steering_index];
                if (steering.assistant_prefix) |prefix| {
                    if (prefix.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, prefix);
                }
                if (steering.text.len == 0 or isRecoveryPrompt(steering.text)) continue;
                try writeSavedSteering(sink, steering.text);
            }
        }

        /// When a saved turn's message was sent: its own line's time, else its
        /// summary's start. A turn with neither keeps the clock it finds.
        fn promptTime(user: types.UserTurn, summary: ?types.TurnSummary) ?i64 {
            if (user.sent_at_ms > 0) return user.sent_at_ms;
            const value = summary orelse return null;
            return value.started_at_ms;
        }

        /// Writes each call record of one part of a step as the full-only
        /// notice Ctrl+O shows, at the time the call settled. A failed call
        /// that was sent again shows its next try, as it did live.
        fn writeModelCallNotices(sink: anytype, calls: full_transcript_metadata.StepCalls, part: enum { before, after }) !void {
            const records = if (part == .before) calls.before else calls.after;
            const first = if (part == .before) 0 else calls.before.len;
            for (records, first..) |saved, index| {
                var record = saved;
                if (record.next_try == null) {
                    record.next_try = full_transcript_metadata.savedNextTry(calls.all, index);
                    record.retry_cause = full_transcript_metadata.savedRetryCause(calls.all, index);
                }
                var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
                defer body.deinit();
                try full_transcript_metadata.writeModelCallText(&body.writer, record);
                sink.setCreatedAtMs(record.at_ms);
                try sink.appendNotice(.{
                    .topic = full_transcript_metadata.model_call_topic,
                    .tone = full_transcript_metadata.modelCallTone(record),
                    .body = body.written(),
                    .visibility = .full_only,
                });
            }
        }

        /// Whether a saved steering entry is fx's own prompt to a stalled turn,
        /// which was never on screen, so a replay leaves it out.
        fn isRecoveryPrompt(text: []const u8) bool {
            if (recovery_prompt.fromSaved(text) == null) return false;
            debug_trace.logf("session", "replay skipped a recovery prompt bytes={d}", .{text.len});
            return true;
        }

        /// A saved steering entry as the message it was: the user's update, a
        /// parent's steer as the words its parent wrote, which draw the same
        /// way, or a subagent's report a boundary took, which draws as its card.
        /// Every sink copies the text, so the turn borrows `text`.
        fn savedSteeringTurn(text: []u8) types.UserTurn {
            if (agent_frame.isFrame(text)) return .{ .text = text, .author = .child };
            // The parent's words are the end of `text`, past its label, so the
            // turn keeps the same `[]u8` slice of the saved text.
            if (runtime_execution_memory.parentSteeringText(text)) |own| {
                return .{ .text = text[text.len - own.len ..], .author = .user };
            }
            return .{ .text = text, .author = .user };
        }

        /// A saved steering entry as it was shown live: fx's resume notice as the
        /// notice a resumed request shows, and any other text as the user's own
        /// message (RULES.md R4.4: fx's own text is never the user's words).
        fn writeSavedSteering(sink: anytype, text: []u8) !void {
            if (std.mem.eql(u8, text, continuation.resume_notice)) {
                return sink.appendNotice(session_runtime.resumed_request_notice);
            }
            return sink.appendUserTurn(savedSteeringTurn(text), true);
        }

        fn writePersistedSteeringAtBoundary(
            app: *App,
            sink: anytype,
            steering: []const types.PersistedSteering,
            index: *usize,
            tool_step_count: usize,
        ) !void {
            while (index.* < steering.len and
                steering[index.*].after_tool_step_count == tool_step_count)
            {
                const item = steering[index.*];
                if (item.assistant_prefix) |prefix| {
                    if (prefix.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, prefix);
                }
                if (item.text.len > 0 and !isRecoveryPrompt(item.text)) {
                    try writeSavedSteering(sink, item.text);
                }
                index.* += 1;
            }
        }

        fn writePermissionFeedback(sink: anytype, feedback: []const []const u8) !void {
            for (feedback) |text| {
                if (text.len == 0) continue;
                try sink.appendUserTurn(.{
                    .text = @constCast(text),
                }, true);
            }
        }

        fn findPersistedToolResult(
            results: []const types.PersistedToolResult,
            tool_call_id: []const u8,
        ) ?types.PersistedToolResult {
            for (results) |result| {
                if (std.mem.eql(u8, result.tool_call_id, tool_call_id)) return result;
            }
            return null;
        }

        fn hasPersistedToolCall(
            calls: []const types.ToolCall,
            tool_call_id: []const u8,
        ) bool {
            for (calls) |call| {
                if (std.mem.eql(u8, call.id, tool_call_id)) return true;
            }
            return false;
        }

        fn writeCompletedToolResult(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            result: types.PersistedToolResult,
            labels: *HistoricalSessionLabels,
        ) !void {
            try labels.saved_output_sources.record(
                app.alloc,
                app.toolAdvertisementSet(agent).registry,
                labels.workspace_root,
                model_call,
                result,
            );
            // A toolbox run of a built-in tool shows as the call fx ran for
            // it, as its rows did live.
            var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer shown_arena.deinit();
            const call = try namedHistoricalCall(app, agent, sink, shown_arena.allocator(), try shownHistoricalCall(app, agent, shown_arena.allocator(), model_call));
            if (try writeAnsweredQuestionResult(app, sink, call, result)) return;
            if (try writeCommittedFilePresentation(app, agent, sink, call, result)) return;

            const is_command = try captured_command.isToolCall(
                app.alloc,
                call.name,
                call.arguments_json,
            );
            const context_deferred = types.isContextDeferredToolResult(result);
            const deferred = types.isDeferredToolResult(result);
            const permission_denial_reason = tool_result_errors.toolPermissionDenialReason(result.output);

            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const action_target = historicalSessionTarget(action_arena.allocator(), app.toolAdvertisementSet(agent).registry, labels, call) orelse
                try tool_presentation.readToolResultDisplayTarget(
                    action_arena.allocator(),
                    app.toolAdvertisementSet(agent).registry,
                    call,
                    &labels.saved_output_sources,
                );
            const command_decision = if (is_command)
                try tool_presentation.commandOutcomeDecision(
                    action_arena.allocator(),
                    result.command_process_presentation,
                )
            else
                null;
            const terminal_action_decision = if (std.mem.eql(u8, call.name, "terminal"))
                try tool_presentation.terminalActionOutcomeDecision(
                    action_arena.allocator(),
                    result.terminal_action_presentation,
                )
            else
                null;
            // A shell run that returned its command running, captured or tty,
            // has no exit status and reads "Still running", as it did live.
            const outcome_decision = command_decision orelse terminal_action_decision orelse
                try tool_presentation.runningCommandDecision(call, result.output);
            const formatted_action_base = if (deferred)
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    if (context_deferred)
                        types.context_deferred_tool_status_label
                    else
                        types.deferred_tool_result_output,
                    &.{},
                )
            else if (permission_denial_reason) |reason|
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    tool_admission.permissionDeniedStatusLabel(reason),
                    &.{},
                )
            else if (outcome_decision) |decision|
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    decision.label,
                    &.{},
                )
            else if (try tooling_presentation.subagentStatusLine(action_arena.allocator(), call, result.output)) |line|
                line
            else if (result.status == .success)
                try app.describeToolActionCompletedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    &.{},
                )
            else
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    try tooling_presentation.subagentFailureLabel(call, result.output),
                    &.{},
                );
            // A failed MCP call's line says why, as it did live: read from
            // the full stored copy by handle when truncated, falling back to
            // the saved preview only when no full copy is available.
            const action_detail = if (outcome_decision) |decision|
                decision.detail
            else if (!deferred and permission_denial_reason == null and result.status == .failure and
                try toolbox.mcpToolAlias(action_arena.allocator(), call.name, call.arguments_json) != null)
                try historicalMcpFailureCause(agent, action_arena.allocator(), result)
            else
                null;
            const formatted_action = if (action_detail) |detail|
                try action_arena.allocator().print(
                    "{s}: {s}",
                    .{ formatted_action_base, detail },
                )
            else
                formatted_action_base;
            const action = try app.alloc.dupe(u8, formatted_action);
            defer app.alloc.free(action);

            const outcome: types.ToolOutcomeKind = if (context_deferred)
                .deferred
            else if (deferred or permission_denial_reason != null)
                .denied
            else if (outcome_decision) |decision|
                decision.outcome
            else if (result.status == .success)
                .completed
            else
                .failed;
            // tty runs are not captured commands but still own a live session
            // with a launch command worth recording for later session rows.
            if (outcome == .completed and (is_command or std.mem.eql(u8, call.name, "shell"))) {
                try recordHistoricalSessionLabel(app, labels, call, result);
            }
            const entry_id = try writeCompletedToolStatus(
                sink,
                outcome,
                action,
            );
            if (!is_command or deferred or permission_denial_reason != null) {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
                if (try toolbox.mcpToolAlias(action_arena.allocator(), call.name, call.arguments_json)) |alias| {
                    try attachReplayedMcpToolName(app, agent, sink, entry_id, alias);
                }
                return;
            }
            if (!sink.materializeCommandReplay()) {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
                return;
            }
            const wrote_command_output =
                try writeCommandReplay(
                    app,
                    agent,
                    sink,
                    result.command_output_replay,
                    result.tool_call_id,
                ) or
                try writeStoredCommandOutput(app, agent, sink, result) or
                try writeSavedCommandOutput(sink, result.output);
            // Attach terminal detail after historical command chunks so typed
            // process presentation joins the existing block instead of
            // synthesizing a second, empty command-output block.
            if (wrote_command_output) {
                try sink.attachHistoricalToolDetailAfterCommandOutput(
                    entry_id,
                    call,
                    result,
                );
            } else {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
            }
            if (wrote_command_output) {
                sink.attachHistoricalCommandOutput(entry_id);
                return;
            }

            debug_trace.logf(
                "session",
                "resume command replay fell back to raw result call_id={s}",
                .{result.tool_call_id},
            );
            try writeReplayResultFallback(sink, result.output);
        }

        fn writeCommandReplay(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            replay_value: ?types.CommandOutputReplay,
            call_id: []const u8,
        ) !bool {
            const replay = replay_value orelse return false;
            const descriptor = switch (replay) {
                .available => |value| value,
                .unavailable => {
                    debug_trace.logf(
                        "session",
                        "resume command replay unavailable call_id={s}",
                        .{call_id},
                    );
                    return false;
                },
            };
            if (agent.session_persistence.v2 == null) return false;
            const capability = activeChildCapability(agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay capability unavailable handle_bytes={d} err={s}",
                    .{ descriptor.handle.len, @errorName(err) },
                );
                return false;
            };
            if (!validateCommandReplay(app.alloc, capability, descriptor)) {
                debug_trace.logf(
                    "session",
                    "resume command replay invalid handle_bytes={d}",
                    .{descriptor.handle.len},
                );
                return false;
            }

            var reader = command_replay_store.Reader.open(
                app.alloc,
                capability,
                descriptor,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay reopen failed handle_bytes={d} err={s}",
                    .{ descriptor.handle.len, @errorName(err) },
                );
                return false;
            };
            defer reader.deinit();
            var wrote = false;
            while (try reader.next(app.alloc)) |frame| {
                defer app.alloc.free(frame.payload);
                try sink.appendCommandOutput(frame.stream, frame.payload);
                wrote = true;
            }
            if (wrote) try sink.finishCommandOutput();
            return wrote;
        }

        fn validateCommandReplay(
            alloc: Allocator,
            capability: *session_child_store.SessionChildCapability,
            descriptor: types.CommandOutputReplayDescriptor,
        ) bool {
            var reader = command_replay_store.Reader.open(
                alloc,
                capability,
                descriptor,
            ) catch return false;
            defer reader.deinit();
            reader.validateToEnd() catch return false;
            return true;
        }

        /// Builds the full review of a resumed edit the first time it is
        /// opened, from the spilled snapshots. Runs at most once per entry. A
        /// missing or corrupt artifact leaves only the preview and never
        /// fails; the full-diff expansion is simply absent. The built diff is
        /// owned by `entry` and allocated with `std.heap.c_allocator`.
        pub fn materializeDeferredDiff(
            app: *App,
            agent: *AppAgent,
            entry: *diff.DiffEntry,
            styles: diff.FormatStyles,
        ) void {
            const deferred = entry.deferred orelse return;
            entry.deferred = null;
            defer deferred.deinit(std.heap.c_allocator);
            const capability = childCapability(agent) orelse {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} reason=no_session",
                    .{deferred.call_id},
                );
                return;
            };
            var pack = result_store.loadDiffContentManaged(
                app.alloc,
                capability,
                deferred.call_id,
                deferred.content_handle,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} err={s}; preview only",
                    .{ deferred.call_id, @errorName(err) },
                );
                return;
            };
            defer pack.deinit(app.alloc);
            const after = pack.after_content orelse return;
            entry.full = diff.formatFileChangeFullDiff(
                std.heap.c_allocator,
                pack.previous_content,
                .{ .after_content = after, .lifecycle_id = deferred.lifecycle_id },
                styles,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} err={s}; preview only",
                    .{ deferred.call_id, @errorName(err) },
                );
                return;
            };
            debug_trace.logf(
                "session",
                "event=diff_content_loaded call_id={s} previous_bytes={d} after_bytes={d}",
                .{
                    deferred.call_id,
                    if (pack.previous_content) |content| content.len else 0,
                    after.len,
                },
            );
        }

        /// The `@` picker lists the files a resumed session edited as recent.
        /// Only a replay that opens the session keeps them: a replay of an
        /// older cycle or of a subagent's view has no `resumed_edits`, and the
        /// picker's open keeps them apart until it installs the session
        /// (`tests/tla/session_picker/SessionOpen.tla` OldKeptUntilInstall).
        fn recordResumedEdit(sink: anytype, path: []const u8) void {
            if (comptime !@hasField(@TypeOf(sink.*), "resumed_edits")) return;
            const tracker = sink.resumed_edits orelse return;
            tracker.recordResumedEdit(std.heap.c_allocator, path) catch |err| {
                // Without it the picker lists this file in its usual place.
                debug_trace.logf("session", "resumed edit not listed as recent err={s}", .{@errorName(err)});
            };
        }

        fn resumedEditsOf(agent: *AppAgent) ?*change_tracker.ChangeTracker {
            if (comptime !agents.hasAgentField(App, "change_tracker")) return null;
            return &agent.change_tracker;
        }

        fn writeCommittedFilePresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) !bool {
            const presentation = result.committed_file_presentation orelse return false;
            if (!showsCommittedFilePresentation(call, result)) return false;
            recordResumedEdit(sink, presentation.path);
            if (!@hasDecl(App, "preparePersistedFileDiff") or
                !@hasDecl(App, "registerAndEmitDiffBlock")) return false;

            // Spilled snapshots stay on disk: the transcript renders the inline
            // preview, and the full review is built only when it is opened.
            var deferred: ?diff.DeferredFullDiff = null;
            if (presentation.content_handle) |handle| {
                if (presentation.lifecycle_id) |lifecycle_id| {
                    if (presentation.previous_content == null or presentation.after_content == null) {
                        deferred = try diff.DeferredFullDiff.clone(
                            std.heap.c_allocator,
                            result.tool_call_id,
                            handle,
                            lifecycle_id,
                        );
                    }
                }
            }

            var payload = app.preparePersistedFileDiff(presentation) catch |err| {
                if (deferred) |value| value.deinit(std.heap.c_allocator);
                debug_trace.logf(
                    "session",
                    "resume committed file presentation unavailable call_id={s} err={s}",
                    .{ result.tool_call_id, @errorName(err) },
                );
                return false;
            };
            payload.deferred = deferred;
            var owns_payload = true;
            errdefer if (owns_payload) diff.freeDiffEntryPayload(std.heap.c_allocator, payload);

            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const base = try app.describeToolActionCompletedWithAdvertised(
                agent,
                action_arena.allocator(),
                call,
                presentation.path,
                &.{},
            );
            const action = try tool_presentation.formatToolStatusWithStats(
                action_arena.allocator(),
                base,
                presentation.additions,
                presentation.deletions,
                .{
                    .added = ui_render.diff_added_marker_style,
                    .removed = ui_render.diff_removed_marker_style,
                },
            );
            const entry_id = try writeCompletedToolStatus(sink, .completed, action);
            try sink.appendDiff(payload);
            owns_payload = false;

            if (presentation.lifecycle_id) |lifecycle_id| {
                try sink.attachHistoricalToolDetailWithLifecycle(
                    entry_id,
                    call,
                    result,
                    lifecycle_id,
                );
                return true;
            }
            try sink.attachHistoricalToolDetail(entry_id, call, result);
            return true;
        }

        /// `call` is the call the saved one shows as (`shownHistoricalCall`):
        /// a question asked through toolbox keeps toolbox's name on its result.
        fn writeAnsweredQuestionResult(
            app: *App,
            sink: anytype,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) !bool {
            if (result.status != .success or
                !std.mem.eql(u8, call.name, "ask_user_question") or
                !@hasDecl(App, "writeHistoricalQuestionResolution")) return false;

            var answer_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(answer_arena);
            const answers = (try question_answer.decodeJson(
                answer_arena.allocator(),
                result.output,
            )) orelse return false;

            const entry_id = try sink.appendQuestionResolution(answers);
            try sink.attachHistoricalToolDetail(entry_id, call, result);
            return true;
        }

        fn writeStoredCommandOutput(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            result: types.PersistedToolResult,
        ) !bool {
            const handle = result.output_handle orelse return false;
            if (agent.session_persistence.v2 == null) return false;
            const capability = activeChildCapability(agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay could not open result handle={s} err={s}",
                    .{ handle, @errorName(err) },
                );
                return false;
            };
            const output = result_store.readForReplayManaged(
                app.alloc,
                capability,
                handle,
                result.stored_output_bytes,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay could not read result handle={s} err={s}",
                    .{ handle, @errorName(err) },
                );
                return false;
            };
            defer app.alloc.free(output);
            return writeSavedCommandOutput(sink, output);
        }

        fn historicalMcpFailureCause(
            agent: *AppAgent,
            arena: Allocator,
            result: types.PersistedToolResult,
        ) !?[]const u8 {
            if (result.truncated) {
                if (result.output_handle) |handle| {
                    if (agent.session_persistence.v2 != null and
                        result.stored_output_bytes > 0 and
                        result.stored_output_bytes <= result_store.stored_text_max_bytes)
                    {
                        if (activeChildCapability(agent) catch null) |capability| {
                            if (result_store.readForReplayManaged(
                                arena,
                                capability,
                                handle,
                                result.stored_output_bytes,
                            ) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => null,
                            }) |full_stored| {
                                return tool_presentation.mcpFailureCause(arena, full_stored);
                            }
                        }
                    }
                }
            }
            return tool_presentation.mcpFailureCause(arena, result.display_output orelse result.output);
        }

        fn writeUnreportedToolStatus(
            app: *App,
            sink: anytype,
            call: types.ToolCall,
        ) !void {
            const status = try app.alloc.print(
                "● Tool completion was not reported: {s}",
                .{call.name},
            );
            defer app.alloc.free(status);
            const entry_id = try writeCompletedToolStatus(sink, .failed, status);
            try sink.attachHistoricalToolCallWithoutResult(entry_id, call);
        }

        fn writeUnpairedToolResult(
            app: *App,
            sink: anytype,
            result: types.PersistedToolResult,
        ) !void {
            const status = try app.alloc.print(
                "● {s} tool result: {s}",
                .{ @tagName(result.status), result.tool_name },
            );
            defer app.alloc.free(status);
            _ = try writeCompletedToolStatus(sink, switch (result.status) {
                .success => .completed,
                .failure => .failed,
            }, status);
            try writeReplayResultFallback(sink, result.output);
        }

        fn writeCompletedToolStatus(
            sink: anytype,
            kind: types.ToolOutcomeKind,
            status: []const u8,
        ) !u32 {
            return sink.appendToolStatus(kind, status);
        }

        /// Writes the row of each call that the command of shell call
        /// `call_id` made through `fx mcp call`, as its live row ended, right
        /// after the shell call's row, so the two share a group again (D99).
        fn writeBridgeCallRows(
            app: *App,
            sink: anytype,
            records: []const types.BridgeCallRecord,
            call_id: []const u8,
        ) !void {
            for (records) |record| {
                if (!std.mem.eql(u8, record.call_id, call_id)) continue;
                var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const name = if (comptime @hasField(@TypeOf(sink.*), "agent")) if (sink.agent) |agent| try replayedMcpToolName(app, agent, sink, arena, record.tool) else null else null;
                const words = try mcp_tool_words.words(arena, record.tool, name, "");
                const status = try tooling_presentation.bridgeCallRowSummary(arena, words, record.outcome);
                const kind = record.outcome.toolOutcome();
                const entry_id = try writeCompletedToolStatus(sink, kind, status);
                try sink.attachHistoricalBridgeCall(entry_id, record.tool, kind);
                if (comptime @hasField(@TypeOf(sink.*), "agent")) if (sink.agent) |agent| {
                    try attachReplayedMcpToolName(app, agent, sink, entry_id, record.tool);
                };
            }
        }

        fn writeSavedCommandOutput(sink: anytype, output: []const u8) !bool {
            var wrote = false;
            wrote = try writeCommandEnvelope(sink, output, "<stdout>\n", "\n</stdout>", .stdout) or wrote;
            wrote = try writeCommandEnvelope(sink, output, "<stderr>\n", "\n</stderr>", .stderr) or wrote;
            if (wrote) try sink.finishCommandOutput();
            return wrote;
        }

        fn writeCommandEnvelope(
            sink: anytype,
            output: []const u8,
            open: []const u8,
            close: []const u8,
            stream: command_output_content.Stream,
        ) !bool {
            const text = envelopeBody(output, open, close) orelse return false;
            if (text.len == 0) return false;
            var remaining = text;
            while (std.mem.findScalar(u8, remaining, '\n')) |newline_index| {
                try sink.appendCommandOutput(stream, remaining[0 .. newline_index + 1]);
                remaining = remaining[newline_index + 1 ..];
            }
            if (remaining.len > 0) try sink.appendCommandOutput(stream, remaining);
            return true;
        }

        fn envelopeBody(output: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
            const start = std.mem.find(u8, output, open) orelse return null;
            const body = output[start + open.len ..];
            const end = std.mem.find(u8, body, close) orelse return null;
            return body[0..end];
        }

        fn writeReplayResultFallback(sink: anytype, output: []const u8) !void {
            if (output.len == 0) return;
            try sink.appendRaw(output);
            if (!std.mem.endsWith(u8, output, "\n")) try sink.appendRaw("\n");
        }

        fn AssistantHistoryMarkdownReplay(comptime Sink: type) type {
            return struct {
                sink: *Sink,

                const Self = @This();

                fn flushText(self: *Self, out: *std.ArrayList(u8)) !void {
                    if (out.items.len == 0) return;
                    try self.sink.appendAssistantText(out.items);
                    out.clearRetainingCapacity();
                }

                fn deliverTable(
                    raw: *anyopaque,
                    table: assistant_presentation.TablePayload,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantTable(table);
                }

                fn deliverCodeBlock(
                    raw: *anyopaque,
                    block: assistant_presentation.CodeBlockPayload,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantCodeBlock(block);
                }

                fn deliverThematicRule(
                    raw: *anyopaque,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantThematicRule();
                }
            };
        }

        fn writeAssistantHistoryMarkdown(app: *App, text: []const u8) !void {
            var sink = LiveHistorySink(App){ .app = app };
            return writeAssistantHistoryMarkdownToSink(app, &sink, text);
        }

        fn writeAssistantHistoryMarkdownToSink(
            app: *App,
            sink: anytype,
            text: []const u8,
        ) !void {
            var processor = assistant_presentation.MarkdownProcessor{};
            defer processor.deinit(app.alloc);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            const Sink = @TypeOf(sink.*);
            const Replay = AssistantHistoryMarkdownReplay(Sink);
            var replay = Replay{ .sink = sink };
            var table_completion = assistant_presentation.TableCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverTable,
            };
            var code_completion = assistant_presentation.CodeBlockCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverCodeBlock,
            };
            var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverThematicRule,
            };
            const completions = assistant_presentation.MarkdownCompletions{
                .table = &table_completion,
                .code = &code_completion,
                .thematic_rule = &thematic_rule_completion,
            };

            try processor.pushWithCompletions(app.alloc, text, &out, completions);
            try processor.flushWithCompletions(app.alloc, &out, completions);
            try replay.flushText(&out);
            try sink.appendAssistantText("\n");
        }

        /// Ends the writable session in the user's hooks runtime before it closes. Every close goes through
        /// this or `finalizePersistenceWithResumeHandoff`, so each session ends once.
        fn endHookedSession(app: *App, agent: *AppAgent) void {
            if (comptime !host_target.is_wasm and @hasField(App, "user_hooks")) {
                if (agent.session_persistence.v2) |v2| {
                    // A close while fx exits reports exit; any other close reports other.
                    const exiting = if (comptime @hasField(App, "should_exit")) app.should_exit else false;
                    if (app.user_hooks) |*rt| {
                        const mode = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
                        rt.endSession(v2.id(), if (exiting) "exit" else "other", mode.label());
                    }
                }
            }
        }

        fn closeWritableSession(app: *App, agent: *AppAgent) void {
            endHookedSession(app, agent);
            agent.session_persistence.resume_handoff_intent = .none;
            _ = closeWritableSessionWithResumeHandoff(app, agent);
        }

        fn closeWritableSessionWithResumeHandoff(app: *App, agent: *AppAgent) ?ResumeHandoff {
            // A bare `/rename` belongs to the session it names: it ends with
            // it, so the next session can ask for its own.
            agent.session_persistence.title_generation.dropRename("session_closed");
            // Clear worker hooks before taking write_mutex to keep lock order worker_mutex -> write_mutex.
            clearAcceptedInputHooks(agent);
            const handoff_intent = agent.session_persistence.resume_handoff_intent;
            agent.session_persistence.resume_handoff_intent = .none;
            agent.session_persistence.resumed_archive_boundary = null;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            // The degraded warning is about this session: the next one that
            // opens, new, resumed, forked, or picked, warns again.
            agent.session_persistence.degraded_warning_emitted = false;
            discardAnyPendingCancelledCommand(app, agent, "writable_session_close");
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                agent.session_persistence.pending_input_restore.onSessionClosed();
            }
            if (agent.session_persistence.v2) |v2| return closeV2Session(app, agent, v2, handoff_intent);
            return null;
        }

        /// Closes; the manager ends an open turn as `closed`, and a session
        /// with no turn leaves nothing on disk (D2).
        fn closeV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session, handoff_intent: ResumeHandoffIntent) ?ResumeHandoff {
            const create_handoff = shouldCreateResumeHandoff(.{
                .intent = handoff_intent,
                .has_writable_session = true,
                .is_pristine = !v2.saved(),
            });
            const handoff: ?ResumeHandoff = if (create_handoff) blk: {
                const session_id = app.alloc.dupe(u8, v2.id()) catch |err| {
                    debug_trace.logf("session", "resume handoff unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    break :blk null;
                };
                break :blk .{ .session_id = session_id };
            } else null;
            if (comptime @hasDecl(@TypeOf(agent.session), "clearWebFetchArtifacts")) {
                agent.session.clearWebFetchArtifacts();
            }
            if (comptime @hasDecl(App, "flushMonitorRecordForSession")) {
                if (v2.saved()) app.flushMonitorRecordForSession(agent, v2.id());
            }
            disableSubagentHost(app, agent);
            v2.close();
            agent.session_persistence.v2 = null;
            return handoff;
        }

        /// Subagents on v2 keep their state in the session's log (D22). A
        /// host that cannot start leaves them off and says why, as on v1.
        fn enableSubagentHostV2(app: *App, agent: *AppAgent, v2: *session_adapter.Session) void {
            disableSubagentHost(app, agent);
            const children = app.alloc.create(subagent_child_state.V2Children) catch |err| {
                debug_trace.logf("session", "interactive subagent host unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                return;
            };
            children.* = subagent_child_state.V2Children.init(app.alloc, v2, app.workspace_root);
            agent.session_persistence.subagent_host = subagent_tool_host.Runtime.create(
                app.alloc,
                children,
                subagentAuthorityResolver(app),
                if (comptime @hasDecl(App, "runSubagentChild"))
                    .{
                        .context = app,
                        .bind_fn = App.bindSubagentWorker,
                        .run_fn = App.runSubagentChild,
                        .restart_waits_fn = if (comptime runtime_profile.allows(App, .auto_upgrade) and @hasDecl(App, "subagentRestartWaits")) App.subagentRestartWaits else null,
                    }
                else
                    .{},
            ) catch |err| {
                debug_trace.logf("session", "interactive subagent host unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                children.deinit();
                app.alloc.destroy(children);
                return;
            };
            agent.session_persistence.v2_children = children;
            bindToolboxBehind(app, agent.session_persistence.subagent_host.?);
            // The person answers every agent's prompts in the terminal, so a
            // child's change that only a person may allow can reach them.
            agent.session_persistence.subagent_host.?.managed.person_at_root = true;
            // Its children report to this agent, through the main loop.
            if (comptime @hasDecl(App, "postSubagentReport")) {
                const host = agent.session_persistence.subagent_host.?;
                host.report_sink = .{ .context = app, .post_fn = App.postSubagentReport, .mail_waiting_fn = App.subagentMailWaiting };
                // A subagent's own host can message the subagent's parent,
                // and its children are as deep as fx nests.
                host.owner_has_parent = agent.role == .subagent;
                host.authority_resolver.children_nest = agent.role != .subagent;
                if (comptime runtime_profile.allows(App, .auto_upgrade)) {
                    // Saves the continuations before the reports below, so
                    // the fold skips the works they replace. Their slots start
                    // from the main loop (`takePosts`): this can run inside
                    // `App.init`, before the app moves.
                    host.continueStoppedWorks();
                }
                // What a restart left owed reaches this agent now.
                host.resumeReports(v2);
            }
        }

        fn subagentAuthorityResolver(app: *App) subagent_authority.HostResolver {
            return .{
                .context = app,
                .resolve_fn = resolveSubagentAuthority,
                .child_permission_mode_fn = subagentOwnPermissionMode,
                .parent_permission_mode_fn = subagentParentPermissionMode,
                .base_fn = resolveSubagentBase,
            };
        }

        /// The permission mode agent `parent_id` works in now, which its
        /// subagents follow unless their own screen sets one or their profile
        /// sets a stricter one: an
        /// instance's own, or a subagent's as the host that started it
        /// resolves it. A subagent parent whose mode can't be resolved gives
        /// ask, so no child runs looser than its parent. Null for an id that
        /// is neither, whose children's authority doesn't resolve anyway.
        fn subagentParentPermissionMode(raw: ?*anyopaque, alloc: Allocator, parent_id: []const u8) ?types.PermissionMode {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (parentResolverOf(app, parent_id)) |parent| return parent.currentMode(alloc, parent_id) catch |err| {
                debug_trace.logf("subagent", "parent permission mode unavailable parent={s} err={s}; using ask", .{ parent_id, @errorName(err) });
                return .ask;
            };
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const instance = instanceWithSession(app, parent_id) orelse return null;
            return app_permission_runtime.Runtime(App).modeOf(app, instance);
        }

        /// fx's own tools, MCP integrations, and MCP view, before any
        /// profile, for a subagent whose profile decides them. Configured
        /// denies still remove tools here, as they do for every agent.
        fn resolveSubagentBase(
            raw: ?*anyopaque,
            alloc: Allocator,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const integrations = if (comptime @hasDecl(App, "snapshotMcpToolNames"))
                try app.snapshotMcpToolNames(alloc)
            else
                try alloc.alloc([]u8, 0);
            defer {
                for (integrations) |name| alloc.free(name);
                alloc.free(integrations);
            }
            const rules: types.PermissionRuleSet = if (comptime @hasField(App, "permission_engine")) app.permission_engine.rules else .{};
            var mcp_view: ?mcp_access.View = if (comptime @hasDecl(App, "snapshotMcpAccessView"))
                try app.snapshotMcpAccessView(alloc, root_id, root_id)
            else
                null;
            defer if (mcp_view) |*view| view.deinit(alloc);
            return subagent_tool_host.captureHostAuthorityWithMcpView(
                alloc,
                .{
                    .tool_set = if (comptime @hasDecl(App, "baseToolSet")) app.baseToolSet() else app.toolAdvertisementSet(&app.main_agent),
                    .mode = .full,
                },
                integrations,
                rules,
                &.{},
                .{},
                if (mcp_view) |*view| view else null,
            );
        }

        /// The permission mode the user chose on subagent `child_id`'s own
        /// screen, if any. Main's authority lock guards it and the list
        /// of subagents, for the slot and worker threads that resolve here.
        fn subagentOwnPermissionMode(raw: ?*anyopaque, child_id: []const u8) ?types.PermissionMode {
            if (comptime !@hasField(App, "child_agents")) return null;
            const app: *App = @ptrCast(@alignCast(raw.?));
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent) continue;
                if (std.mem.eql(u8, child.id, child_id)) return child.agent.permission_mode;
            }
            return null;
        }

        /// The resolver of the host that started subagent `root_id`, when
        /// `root_id` is a subagent rather than an instance.
        fn parentResolverOf(app: *App, root_id: []const u8) ?*subagent_authority.Resolver {
            if (comptime !@hasField(App, "child_agents")) return null;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (!std.mem.eql(u8, child.id, root_id)) continue;
                const host = child.parent_host orelse return null;
                return host.authorityResolver();
            }
            return null;
        }

        /// The instance whose own session is `root_id`, the first or a launched
        /// one, or null. Call under the authority lock, which guards the list
        /// of hosted agents.
        fn instanceWithSession(app: *App, root_id: []const u8) ?*AppAgent {
            if (app.main_agent.session_persistence.v2) |v2| if (std.mem.eql(u8, v2.id(), root_id)) return &app.main_agent;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.role != .instance) continue;
                    const v2 = child.agent.session_persistence.v2 orelse continue;
                    if (std.mem.eql(u8, v2.id(), root_id)) return &child.agent;
                }
            }
            return null;
        }

        /// A subagent's authority as the parent of its own subagents:
        /// its own, as the host that started it resolves it, so a nested
        /// subagent never holds what its parent lacks. The mode is not part of
        /// it: each of its subagents reads the parent's current mode through
        /// `subagentParentPermissionMode`.
        fn subagentRootAuthority(
            alloc: Allocator,
            parent: *subagent_authority.Resolver,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            var snapshot = parent.resolveForUser(alloc, root_id, .ask) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.HostAuthorityUnavailable,
            };
            defer snapshot.deinit(alloc);
            return try subagent_authority.HostAuthority.captureWithPermissionStateAndMcpView(
                alloc,
                snapshot.tools,
                snapshot.integrations,
                snapshot.rules,
                snapshot.grants,
                snapshot.permission_state,
                if (snapshot.mcp_view) |*view| view else null,
            );
        }

        fn resolveSubagentAuthority(
            raw: ?*anyopaque,
            alloc: Allocator,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (parentResolverOf(app, root_id)) |parent| return subagentRootAuthority(alloc, parent, root_id);
            // The root is an instance, the first or a launched one, and its
            // tree starts from its authority, whichever thread resolves it: a
            // slot thread capturing an admission, or a child's worker checking
            // a tool call. The instance's own profile narrows its tools here too.
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const instance = instanceWithSession(app, root_id) orelse return error.HostAuthorityUnavailable;
            const integrations = if (comptime @hasDecl(App, "snapshotMcpToolNames"))
                try app.snapshotMcpToolNames(alloc)
            else
                try alloc.alloc([]u8, 0);
            defer {
                for (integrations) |name| alloc.free(name);
                alloc.free(integrations);
            }
            var mcp_view: ?mcp_access.View = if (comptime @hasDecl(App, "snapshotMcpAccessView"))
                try app.snapshotMcpAccessView(alloc, root_id, root_id)
            else
                null;
            defer if (mcp_view) |*view| view.deinit(alloc);
            var permission_state = instance.session.snapshotPermissionState(alloc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.HostAuthorityUnavailable,
            };
            defer permission_state.deinit(alloc);
            var authority = try subagent_tool_host.captureHostAuthorityWithMcpView(
                alloc,
                .{
                    .tool_set = app.toolAdvertisementSet(instance),
                    .mode = .full,
                },
                integrations,
                if (comptime @hasField(App, "permission_engine")) app.permission_engine.rules else .{},
                if (comptime @hasField(App, "permission_engine")) app_permission_runtime.Runtime(App).grantsLocked(app, instance) else &.{},
                permission_state,
                if (mcp_view) |*view| view else null,
            );
            errdefer authority.deinit(alloc);
            // The instance's own profile narrows the MCP servers its tree starts
            // from, as it narrows the tools above.
            if (comptime agents.hasAgentField(App, "profile")) {
                try subagent_authority.narrowHostToMcpServers(alloc, &authority, &instance.profile.profile);
            }
            return authority;
        }

        pub fn commitContextCompaction(
            app: *App,
            agent: *AppAgent,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
        ) !void {
            const prepared = try session_runtime.prepareCompactedHistory(app.alloc, agent.session.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(agent.session.agent.history.items) });
            var prepared_owned = true;
            defer if (prepared_owned) types.freeHistoryTurnSlice(app.alloc, prepared);
            // A child's own agent holds its session, so its compaction
            // is saved here like main's.
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                if (agent.session_persistence.v2) |v2| {
                    try v2.commitCompaction(summary, active_prefix != null, retained_from);
                } else if (agent.session_persistence.js_host_session) |*owner| {
                    var next = try snapshotCurrentState(app, agent, owner.state, io_mod.milliTimestamp(), .keep);
                    var next_owned = true;
                    defer if (next_owned) next.deinit(app.alloc);
                    const history = try session_runtime.snapshotOwnedContextHistory(app.alloc, prepared, 0, 0);
                    types.freeHistoryTurnSlice(app.alloc, next.history);
                    next.history = history;
                    next.context_history_start = 0;
                    const revision = try agent.session_persistence.js_host_store.commit(app.alloc, next, owner.revision);
                    owner.replaceCommitted(app.alloc, next, revision);
                    next_owned = false;
                }
            }
            agent.session.commitCompactedHistory(app.alloc, prepared);
            prepared_owned = false;
            if (comptime @hasField(App, "shell")) {
                if (comptime @hasDecl(@TypeOf(app.shell), "transcriptWindowCompacted")) {
                    if (transcriptInContext(app, agent)) try app.shell.transcriptWindowCompacted(app.alloc);
                    syncTranscriptArchiveAvailable(app, agent);
                }
            }
        }

        pub fn commitPermissionState(
            _: *App,
            agent: *AppAgent,
            permission_state: session_permission_state.State,
        ) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            return v2.setPermissions(permission_state);
        }

        /// Saves the turn so far as the recovery checkpoint before each model
        /// request, so a reload during the turn can send that request again.
        /// It saves fx's view, without the steps a compaction inside the turn
        /// summarized: a reload rebuilds the request from it as it stands.
        /// Does nothing without a JavaScript host session.
        pub fn saveJsHostTurnPiece(app: *App, agent: *AppAgent, progress: agent_runtime.TurnProgress) void {
            if (comptime !runtime_profile.allows(App, .js_host_sessions)) return;
            const owner = if (agent.session_persistence.js_host_session) |*value| value else return;
            const turn = session_persistence.SavedTurnKey.of(progress.execution);
            // The after-response and final-reply saves hold nothing a reload could use that the save before the request did not.
            if (owner.saved_turn) |saved| {
                if (saved.eql(turn)) return;
            }
            var checkpoint = turnCheckpoint(
                app.alloc,
                progress.user,
                progress.execution,
                provider_runtime.providerOf(app, agent),
                provider_runtime.modelOf(app, agent),
            ) catch |err| {
                debug_trace.logf("session", "event=js_host_session_commit outcome=dropped boundary=turn_piece err={s}", .{@errorName(err)});
                return;
            };
            defer checkpoint.deinit(app.alloc);
            commitJsHostSnapshot(app, agent, "turn_piece", .{ .set = .{ .checkpoint = &checkpoint, .turn = turn } });
        }

        fn commitJsHostSnapshot(app: *App, agent: *AppAgent, boundary: []const u8, checkpoint: CheckpointAction) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            if (comptime !runtime_profile.allows(App, .js_host_sessions)) return;
            commitJsHostSnapshotEnabled(app, agent, boundary, checkpoint);
        }

        fn commitJsHostSnapshotEnabled(app: *App, agent: *AppAgent, boundary: []const u8, checkpoint: CheckpointAction) void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const owner = if (agent.session_persistence.js_host_session) |*value|
                value
            else
                return;
            // A failed turn-end commit must not make the next turn skip its first save.
            if (std.meta.activeTag(checkpoint) == .clear) owner.saved_turn = null;
            var next = snapshotCurrentState(
                app,
                agent,
                owner.state,
                io_mod.milliTimestamp(),
                checkpoint,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_commit outcome=dropped boundary={s} id={s} err={s}",
                    .{ boundary, owner.state.id, @errorName(err) },
                );
                return;
            };
            var next_owned = true;
            defer if (next_owned) next.deinit(app.alloc);
            const revision = agent.session_persistence.js_host_store.commit(
                app.alloc,
                next,
                owner.revision,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_commit outcome=dropped boundary={s} id={s} expected_revision={s} err={s}",
                    .{
                        boundary,
                        owner.state.id,
                        owner.revision orelse "",
                        @errorName(err),
                    },
                );
                return;
            };

            owner.replaceCommitted(app.alloc, next, revision);
            switch (checkpoint) {
                .keep, .clear => {},
                .set => |value| owner.saved_turn = value.turn,
            }
            next_owned = false;
        }

        fn snapshotCurrentState(
            app: *App,
            agent: *AppAgent,
            base_state: session_codec.DurableSessionState,
            now_ms: i64,
            checkpoint: CheckpointAction,
        ) !session_codec.DurableSessionState {
            const preferences = agent.session_persistence.session_preferences orelse
                base_state.preferences;
            const id = try app.alloc.dupe(u8, base_state.id);
            errdefer app.alloc.free(id);
            const origin = try app.alloc.dupe(
                u8,
                base_state.origin_workspace_root,
            );
            errdefer app.alloc.free(origin);
            const workspace = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(workspace);
            const owned_preferences = try preferences.dupe(app.alloc);
            errdefer {
                var value = owned_preferences;
                value.deinit(app.alloc);
            }
            const history = try agent.session.snapshotHistory(app.alloc);
            errdefer session_runtime.freeHistoryTurnSlice(app.alloc, history);
            const permission_state = try agent.session.snapshotPermissionState(app.alloc);
            errdefer {
                var value = permission_state;
                value.deinit(app.alloc);
            }
            const recovery_checkpoint: ?session_codec.RecoveryCheckpoint = switch (checkpoint) {
                .keep => if (base_state.recovery_checkpoint) |stored| try stored.dupe(app.alloc) else null,
                .clear => null,
                .set => |value| try value.checkpoint.dupe(app.alloc),
            };
            errdefer if (recovery_checkpoint) |*value| value.deinit(app.alloc);
            return .{
                .id = id,
                .origin_workspace_root = origin,
                .workspace_root = workspace,
                .created_at_ms = base_state.created_at_ms,
                .updated_at_ms = now_ms,
                .conversation_language = agent.session.languageSnapshot(),
                .preferences = owned_preferences,
                .history = history,
                .total_input_tokens = agents.loadTotal(&agent.total_input_tokens),
                .total_output_tokens = agents.loadTotal(&agent.total_output_tokens),
                .permission_state = permission_state,
                .recovery_checkpoint = recovery_checkpoint,
            };
        }

        fn freshState(
            app: *App,
            agent: *AppAgent,
            preferences: session_codec.DurableSessionPreferences,
        ) !session_codec.DurableSessionState {
            const now = io_mod.milliTimestamp();
            const id = try session_store.generateSessionId(app.alloc);
            errdefer app.alloc.free(id);
            const origin = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(origin);
            const workspace = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(workspace);
            const owned_preferences = try preferences.dupe(app.alloc);
            errdefer {
                var value = owned_preferences;
                value.deinit(app.alloc);
            }
            const history = try app.alloc.alloc(types.HistoryTurn, 0);
            errdefer app.alloc.free(history);
            const permission_state = try agent.session.snapshotPermissionState(app.alloc);
            errdefer {
                var value = permission_state;
                value.deinit(app.alloc);
            }
            return .{
                .id = id,
                .origin_workspace_root = origin,
                .workspace_root = workspace,
                .created_at_ms = now,
                .updated_at_ms = now,
                .conversation_language = agent.session.languageSnapshot(),
                .preferences = owned_preferences,
                .history = history,
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .permission_state = permission_state,
            };
        }

        /// The model a resumed session that saved none (`session_codec.no_model`)
        /// runs with: on its own provider, the model a new run takes for it
        /// from the settings now (`config_runtime.settingsModelFor`), else the
        /// not-selected refusal, which a resume raises before it changes
        /// anything. Null when the session saved a model, or when `--model`,
        /// FX_MODEL, `--provider` or FX_PROVIDER decides, as each does for any
        /// session (`restoreRuntimePreferences`). Caller owns it.
        fn resumeModel(app: *App, agent: *AppAgent, preferences: session_codec.DurableSessionPreferences) !?[]u8 {
            if (!session_codec.isNoModel(preferences.model)) return null;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                const persistence = &agent.session_persistence;
                if (persistence.process_model_override != null or persistence.process_provider_override != null) return null;
            }
            if (envProviderMovesResume(agent)) return null;
            var settings = try config_runtime.loadMergedSettings(app.alloc, app.workspace_root);
            defer settings.deinit(app.alloc);
            const default_model = if (comptime @hasDecl(App, "default_gateway_model")) App.default_gateway_model else "";
            return try app.alloc.dupe(u8, try config_runtime.settingsModelFor(default_model, &settings.models, preferences.provider, null));
        }

        /// Whether `FX_PROVIDER` moves a session `agent` resumes to its
        /// provider: only until the person chose the provider and model in a
        /// session of this launch, after which a resumed session stays on
        /// its own provider (R4.7).
        fn envProviderMovesResume(agent: *AppAgent) bool {
            if (config_runtime.providerEnvOverride() == null) return false;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.chose_pair) return false;
            }
            return true;
        }

        fn restoreRuntimePreferences(
            app: *App,
            agent: *AppAgent,
            preferences: session_codec.DurableSessionPreferences,
            resume_model: ?[]const u8,
        ) !void {
            const fast_mode_model_bound = restoredFastModeModelBound(
                agent.session_persistence.fast_mode_model_bound,
                agent.session_persistence.workspace_preferences,
                preferences,
            );
            // The settings an FX_PROVIDER pair borrows its model from.
            var settings: ?config_runtime.Settings = null;
            defer if (settings) |*value| value.deinit(app.alloc);
            const process_provider: ?session_codec.ProviderModel = if (agent.session_persistence.process_provider_override) |override_provider|
                // --provider pins the provider for this resumed launch; the
                // resolved model arrives through process_model_override below.
                .{ .provider = override_provider, .model = preferences.model }
            else if (envProviderMovesResume(agent)) env: {
                settings = try config_runtime.loadMergedSettings(app.alloc, app.workspace_root);
                const selected = settings.?.provider orelse return error.InvalidProviderValue;
                const model = settings.?.models.get(selected) orelse fallback: {
                    const seeded = agent.session_persistence.workspace_preferences orelse return error.ConfiguredModelNotSelected;
                    if (!seeded.provider.eql(selected)) return error.ConfiguredModelNotSelected;
                    break :fallback seeded.model;
                };
                break :env .{ .provider = selected, .model = model };
            } else null;
            // A session saved with no model resumes on its provider with the
            // settings' model for it (`resume_model`).
            const pair = session_codec.resumedRunPair(.{ .provider = preferences.provider, .model = resume_model orelse preferences.model }, .{ .provider = process_provider });
            try provider_runtime.replaceSelection(app, pair.provider, pair.model);
            if (agent.session_persistence.process_model_override) |model| {
                try provider_runtime.replaceModel(app, model);
            }
            try agent.worker.syncQueuedPromptModel(
                std.heap.c_allocator,
                provider_runtime.modelOf(app, agent),
            );
            // The launch's flags are in `preferences` already, and the session
            // keeps them (`launch_choices`). A launch profile's effort and an
            // environment value, such as `FX_ULTRAFAST`, win here for this
            // launch only.
            const effective_effort = agent.session_persistence.process_effort_override orelse preferences.effort;
            // Fast and ultrafast never run together (`restoredSpeeds`).
            const speeds = preferences.restoredSpeeds(
                agent.session_persistence.process_fast_override,
                agent.session_persistence.process_ultrafast_override,
            );
            const effective_fast_mode = speeds.fast_mode;
            const effective_ultrafast_mode = speeds.ultrafast_mode;
            agent.effort = effective_effort;
            app.fast_mode = effective_fast_mode;
            agent.session_persistence.fast_mode_model_bound = if (agent.session_persistence.process_fast_override != null)
                effective_fast_mode
            else
                fast_mode_model_bound;
            // The first turn checks a launch effort against this session's
            // model, and runs at the session's own when the model does not
            // list it.
            if (agent.session_persistence.process_effort_override) |launch| {
                agent.worker.syncQueuedPromptLaunchEffort(launch, preferences.effort);
            } else agent.worker.syncQueuedPromptEffort(effective_effort);
            agent.worker.syncQueuedPromptFastMode(effective_fast_mode);
            agent.worker.syncQueuedPromptUltrafastMode(effective_ultrafast_mode);
        }

        pub fn fastModeModelBound(_: *const App, agent: *const AppAgent) bool {
            return agent.session_persistence.fast_mode_model_bound;
        }

        fn applySessionPreferencePatch(
            app: *App,
            agent: *AppAgent,
            patch: SessionPreferencePatch,
        ) !void {
            try applyPreferencePatch(
                app.alloc,
                &agent.session_persistence.session_preferences,
                patch,
            );
        }

        fn warnDegraded(app: *App, agent: *AppAgent, err: anyerror) !void {
            if (agent.session_persistence.degraded_warning_emitted) {
                debug_trace.logf(
                    "session",
                    "canonical persistence remains degraded err={s}",
                    .{@errorName(err)},
                );
                return;
            }
            try warnNonDurable(app, "session persistence degraded", err);
            // Marked only once written: the callers drop a failed write, so
            // marking it first would hide the warning for the rest of the run.
            agent.session_persistence.degraded_warning_emitted = true;
        }

        fn warnNonDurable(
            app: *App,
            label: []const u8,
            err: anyerror,
        ) !void {
            const notice = try app.alloc.print(
                "{s}: {s}; continuing non-durably",
                .{ label, @errorName(err) },
            );
            defer app.alloc.free(notice);
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = notice,
            }, true);
        }
    };
}

fn replacePreferences(
    alloc: Allocator,
    target: *?session_codec.DurableSessionPreferences,
    source: session_codec.DurableSessionPreferences,
) !void {
    const replacement = try source.dupe(alloc);
    if (target.*) |*current| current.deinit(alloc);
    target.* = replacement;
}

/// What can speak for a launch's provider and model (`settleLaunchPair`).
const LaunchCatalog = union(enum) {
    /// The agent has no session open for the pair yet, as while the startup
    /// picker is open.
    no_session,
    /// The agent no longer runs on the pair's provider: the person moved it.
    moved,
    /// No catalog can: the provider's catalog does not list every model it
    /// serves, or the app's one catalog is of another provider and will not
    /// load this one's.
    none,
    loading,
    failed,
    ready: []const []const u8,
};

/// What `settleLaunchPair` reads of the app and the agent before the catalog.
const LaunchPairFacts = struct {
    session_open: bool,
    agent_provider: model_provider.ProviderId,
    /// The provider on screen, whose catalog the app loads.
    screen_provider: model_provider.ProviderId,
    /// The provider whose catalog the app holds or loads now.
    catalog_provider: model_provider.ProviderId,
    /// Whether the pair's provider's catalog lists every model it serves.
    authoritative: bool,
};

/// What speaks for a launch pair of `pair_provider` before the app's catalog
/// is read, or null when that catalog does. The app keeps one catalog, so it
/// speaks only for its own provider.
fn launchCatalogBeforeRead(pair_provider: model_provider.ProviderId, facts: LaunchPairFacts) ?LaunchCatalog {
    if (!facts.session_open) return .no_session;
    if (!pair_provider.eql(facts.agent_provider)) return .moved;
    if (!facts.authoritative) return .none;
    if (!facts.catalog_provider.eql(pair_provider)) return if (pair_provider.eql(facts.screen_provider)) .loading else .none;
    return null;
}

test "a launch pair waits for its session and its own provider's catalog, and its agent moving off cancels it" {
    const settled: LaunchPairFacts = .{ .session_open = true, .agent_provider = .gateway, .screen_provider = .gateway, .catalog_provider = .gateway, .authoritative = true };
    try std.testing.expectEqual(@as(?LaunchCatalog, null), launchCatalogBeforeRead(.gateway, settled));
    // `fx --resume --model`: the startup picker has opened no session yet.
    var facts = settled;
    facts.session_open = false;
    try std.testing.expectEqual(@as(?LaunchCatalog, .no_session), launchCatalogBeforeRead(.gateway, facts));
    // `/provider` moved the agent to another provider.
    facts = settled;
    facts.agent_provider = .codex;
    try std.testing.expectEqual(@as(?LaunchCatalog, .moved), launchCatalogBeforeRead(.gateway, facts));
    // A second instance on gateway while the first, on screen, holds codex's catalog.
    facts = settled;
    facts.screen_provider = .codex;
    facts.catalog_provider = .codex;
    try std.testing.expectEqual(@as(?LaunchCatalog, .none), launchCatalogBeforeRead(.gateway, facts));
    // The agent on screen, before its own provider's catalog starts loading.
    facts = settled;
    facts.catalog_provider = .codex;
    try std.testing.expectEqual(@as(?LaunchCatalog, .loading), launchCatalogBeforeRead(.gateway, facts));
    facts = settled;
    facts.authoritative = false;
    try std.testing.expectEqual(@as(?LaunchCatalog, .none), launchCatalogBeforeRead(.gateway, facts));
}

/// Whether a session keeps a launch's provider and model: when the catalog
/// lists the model or cannot say, as fx ask's run does, and only once a
/// loading catalog has answered and the agent has a session open for it.
/// A pair whose agent moved off its provider is cancelled, never kept.
fn launchPairVerdict(catalog: LaunchCatalog, model: []const u8) enum { keep, drop, wait, cancel } {
    return switch (catalog) {
        .moved => .cancel,
        .none, .failed => .keep,
        .no_session, .loading => .wait,
        .ready => |ids| for (ids) |id| {
            if (std.mem.eql(u8, id, model)) break .keep;
        } else if (ids.len == 0) .keep else .drop,
    };
}

test "a launch's model is kept once its catalog lists it or cannot say, and only then" {
    const listed = [_][]const u8{ "openai/gpt-5", "anthropic/claude-opus-4.6" };
    try std.testing.expectEqual(.keep, launchPairVerdict(.{ .ready = &listed }, "openai/gpt-5"));
    try std.testing.expectEqual(.drop, launchPairVerdict(.{ .ready = &listed }, "acme/unlisted"));
    // A catalog that lists nothing says nothing.
    try std.testing.expectEqual(.keep, launchPairVerdict(.{ .ready = &.{} }, "acme/unlisted"));
    try std.testing.expectEqual(.wait, launchPairVerdict(.loading, "acme/unlisted"));
    try std.testing.expectEqual(.keep, launchPairVerdict(.failed, "acme/unlisted"));
    try std.testing.expectEqual(.keep, launchPairVerdict(.none, "acme/unlisted"));
    // `fx --resume --model`: the picker has not opened the session yet.
    try std.testing.expectEqual(.wait, launchPairVerdict(.no_session, "openai/gpt-5"));
    // A `/provider` switch moved the agent off the pair's provider.
    try std.testing.expectEqual(.cancel, launchPairVerdict(.moved, "openai/gpt-5"));
}

/// What the launch's flags chose for a session it resumes, which ran on
/// `saved.provider`. A flagged model runs on the provider the resume runs on:
/// the launch's `--provider`, else the session's own, so the conversation
/// stays with its provider unless a flag moves it, as an fx ask resume does
/// (`session_codec.runChoices`, `.session`). Borrows the launch's model.
fn resumedLaunchChoices(persistence: *const session_persistence.Persistence, saved: session_codec.DurableSessionPreferences) session_codec.RunChoices {
    var choices = persistence.launch_choices;
    if (choices.pair) |*pair| {
        if (persistence.process_provider_override == null) pair.provider = saved.provider;
    }
    return choices;
}

/// `preferences` with what the launch's flags chose, in place. Owns its
/// model, as `preferences` does.
fn takeLaunchChoices(alloc: Allocator, preferences: *session_codec.DurableSessionPreferences, choices: session_codec.RunChoices) !void {
    const model = if (choices.pair) |pair| try alloc.dupe(u8, pair.model) else null;
    const next = preferences.withRunChoices(choices);
    if (model) |owned| {
        alloc.free(preferences.model);
        preferences.* = next;
        preferences.model = owned;
    } else preferences.* = next;
}

fn restoredFastModeModelBound(
    current_bound: bool,
    configured: ?session_codec.DurableSessionPreferences,
    restored: session_codec.DurableSessionPreferences,
) bool {
    if (!current_bound) return false;
    const current = configured orelse return false;
    return current.provider.same_authority(restored.provider) and
        std.mem.eql(u8, current.model, restored.model) and
        current.fast_mode == restored.fast_mode;
}

test "restored fast mode remains bound only for the configured model selection" {
    const configured = session_codec.DurableSessionPreferences{
        .model = @constCast("provider/model"),
        .effort = .auto,
        .fast_mode = true,
    };
    const matching = session_codec.DurableSessionPreferences{
        .model = @constCast("provider/model"),
        .effort = types.ReasoningEffort.literal("high"),
        .fast_mode = true,
    };
    const different_model = session_codec.DurableSessionPreferences{
        .model = @constCast("provider/other"),
        .effort = .auto,
        .fast_mode = true,
    };
    const different_fast_mode = session_codec.DurableSessionPreferences{
        .model = @constCast("provider/model"),
        .effort = .auto,
        .fast_mode = false,
    };

    try std.testing.expect(restoredFastModeModelBound(true, configured, matching));
    try std.testing.expect(!restoredFastModeModelBound(false, configured, matching));
    try std.testing.expect(!restoredFastModeModelBound(true, configured, different_model));
    try std.testing.expect(!restoredFastModeModelBound(true, configured, different_fast_mode));
}

fn applyPreferencePatch(
    alloc: Allocator,
    target: *?session_codec.DurableSessionPreferences,
    patch: SessionPreferencePatch,
) !void {
    var current = target.* orelse return error.SessionPreferencesUnavailable;
    if (patch.provider) |provider| current.provider = provider;
    if (patch.model) |model| {
        const replacement = try alloc.dupe(u8, model);
        alloc.free(current.model);
        current.model = replacement;
    }
    if (patch.effort) |effort| current.effort = effort;
    if (patch.fast_mode) |fast_mode| current.fast_mode = fast_mode;
    if (patch.ultrafast_mode) |ultrafast_mode| current.ultrafast_mode = ultrafast_mode;
    target.* = current;
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const TestResumeTarget = union(enum) {
    remembered,
    pick,
    last,
    id: []u8,
    folder: []u8,

    fn deinit(self: *TestResumeTarget, alloc: Allocator) void {
        switch (self.*) {
            .remembered, .pick, .last => {},
            .id, .folder => |id| alloc.free(id),
        }
        self.* = .last;
    }
};

test "session transition retires queued and running compaction only after worker idle" {
    const App = struct {
        alloc: Allocator = std.heap.c_allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        pacer: struct {
            pub fn clear(_: *@This(), _: Allocator) void {}
            pub fn takeDeferredSaveFailure(_: *@This()) ?anyerror {
                return null;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    for ([_]bool{ false, true }) |running| {
        var app: App = .{};
        defer app.agent().worker.deinit(app.alloc);
        try app.agent().worker.enqueueContextCompaction(.{
            .turn_id = 41,
            .model = try app.alloc.dupe(u8, "provider/model"),
            .api_key = try app.alloc.dupe(u8, "key"),
            .history = try app.alloc.alloc(types.HistoryTurn, 0),
        });
        const work = if (running) (try app.agent().worker.tryTakeNextWork(app.alloc)).? else null;
        defer if (work) |item| worker_runtime.freeWorkItem(app.alloc, item);
        const old = app.agent().worker.compactionActivitySnapshot();
        Runtime(App).beginLiveSessionCancellation(&app, (&app).agent());
        try std.testing.expect(app.agent().worker.isCancelRequested());
        if (running) {
            try std.testing.expect(app.agent().worker.isProcessing());
            try std.testing.expect(app.agent().worker.compactionActivitySnapshot().operation.?.phase == .stopping);
            Runtime(App).retireLiveSessionCompaction((&app).agent());
            try std.testing.expect(!app.agent().worker.compactionActivitySnapshot().operation.?.dismissed);
            app.agent().worker.finishProcessing();
        }
        app.agent().worker.waitUntilIdle();
        const terminal = app.agent().worker.compactionActivitySnapshot();
        try std.testing.expect(!terminal.operation.?.active());
        try std.testing.expectEqual(@import("../output/compaction_activity.zig").Outcome.cancelled, terminal.operation.?.phase.terminal.outcome);
        Runtime(App).retireLiveSessionCompaction((&app).agent());
        const retired = app.agent().worker.compactionActivitySnapshot();
        try std.testing.expectEqual(old.operation.?.id, retired.operation.?.id);
        try std.testing.expect(retired.operation.?.dismissed);
        try std.testing.expect(!retired.operation.?.visible(io_mod.milliTimestamp()));
        try std.testing.expect(retired.revision > terminal.revision);
        try std.testing.expect(app.agent().worker.isCancelRequested());
        Runtime(App).retireLiveSessionCompaction((&app).agent());
        try std.testing.expectEqualDeep(retired, app.agent().worker.compactionActivitySnapshot());

        try app.agent().worker.enqueueContextCompaction(.{
            .turn_id = 42,
            .model = try app.alloc.dupe(u8, "provider/model"),
            .api_key = try app.alloc.dupe(u8, "key"),
            .history = try app.alloc.alloc(types.HistoryTurn, 0),
        });
        const next = app.agent().worker.compactionActivitySnapshot();
        try std.testing.expect(@backingInt(next.operation.?.id) > @backingInt(old.operation.?.id));
        try std.testing.expect(next.revision > retired.revision);
        app.agent().worker.settleCompactionActivity(old.operation.?.id, .{ .outcome = .failed });
        try std.testing.expect(!app.agent().worker.dismissCompactionActivity(old.operation.?.id, terminal.revision));
        try std.testing.expectEqualDeep(next, app.agent().worker.compactionActivitySnapshot());
        const next_work = (try app.agent().worker.tryTakeNextWork(app.alloc)).?;
        defer worker_runtime.freeWorkItem(app.alloc, next_work);
        try std.testing.expect(!app.agent().worker.isCancelRequested());
        app.agent().worker.finishProcessing();
    }
}

test "session transition retirement preserves a newer compaction snapshot race" {
    const compaction_activity = @import("../output/compaction_activity.zig");
    const App = struct {
        main_agent: struct {
            worker: struct {
                runtime: worker_runtime.WorkerRuntime = .{},

                pub fn compactionActivitySnapshot(self: *@This()) compaction_activity.Snapshot {
                    const observed = self.runtime.compactionActivitySnapshot();
                    const next = self.runtime.beginCompactionActivity(.manual, null);
                    self.runtime.settleCompactionActivity(next, .{ .outcome = .failed });
                    return observed;
                }

                pub fn dismissCompactionActivity(self: *@This(), id: compaction_activity.OperationId, revision: u64) bool {
                    return self.runtime.dismissCompactionActivity(id, revision);
                }
            } = .{},
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{};
    defer app.agent().worker.runtime.deinit(std.testing.allocator);
    const old = app.agent().worker.runtime.beginCompactionActivity(.manual, null);
    app.agent().worker.runtime.settleCompactionActivity(old, .{ .outcome = .cancelled });
    Runtime(App).retireLiveSessionCompaction((&app).agent());
    const current = app.agent().worker.runtime.compactionActivitySnapshot();
    try std.testing.expect(current.operation.?.id != old);
    try std.testing.expect(!current.operation.?.dismissed);
    try std.testing.expect(current.operation.?.visible(io_mod.milliTimestamp()));
    try std.testing.expectEqual(compaction_activity.Outcome.failed, current.operation.?.phase.terminal.outcome);
}

const FakeWorker = struct {
    model: std.ArrayList(u8) = .empty,
    effort: types.ReasoningEffort = .auto,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// What the loop told the worker about the commit of a finished turn.
    acknowledgements_without_turn: usize = 0,
    acknowledgements_with_turn: usize = 0,
    acknowledged_answer: ?[]const u8 = null,
    acknowledged_ownership: bool = false,
    acknowledged_history_limit: usize = 0,
    /// The person's queued prompts that have not started: the session log's input ids of the recorded ones, and
    /// how many others there are. A queue clear forgets them.
    queued_recorded_ids: []const u64 = &.{},
    queued_unrecorded: usize = 0,
    /// The steering a cancelled turn left that the session still owes (`WorkerRuntime.takeStrandedSteering`).
    stranded: worker_runtime.StrandedSteering = .{},

    fn deinit(self: *FakeWorker, alloc: Allocator) void {
        self.model.deinit(alloc);
        self.* = .{};
    }

    pub fn acknowledgeFinishCommitted(self: *FakeWorker) void {
        self.acknowledgements_without_turn += 1;
    }

    pub fn acknowledgeFinishCommittedTurn(
        self: *FakeWorker,
        _: Allocator,
        turn: types.HistoryTurn,
        ownership: ?types.SnapshotFileOwnership,
        max_history_turns: usize,
    ) void {
        self.acknowledgements_with_turn += 1;
        self.acknowledged_answer = switch (turn) {
            .assistant => |entry| entry.assistant,
            else => null,
        };
        self.acknowledged_ownership = ownership != null;
        self.acknowledged_history_limit = max_history_turns;
    }

    pub fn isCancelRequested(self: *const FakeWorker) bool {
        return self.cancel_requested.load(.seq_cst);
    }

    pub fn queuedPromptCount(self: *const FakeWorker) usize {
        return self.queued_recorded_ids.len + self.queued_unrecorded;
    }

    pub fn requestCancel(self: *FakeWorker) void {
        self.cancel_requested.store(true, .seq_cst);
    }

    pub fn takeStrandedSteering(self: *FakeWorker) worker_runtime.StrandedSteering {
        const stranded = self.stranded;
        self.stranded = .{};
        return stranded;
    }

    pub fn countPendingUserPrompts(self: *FakeWorker) worker_runtime.PendingUserPrompts {
        return .{ .recorded = self.queued_recorded_ids.len, .unrecorded = self.queued_unrecorded };
    }

    pub fn appendPendingRecordedInputIds(self: *FakeWorker, alloc: Allocator, ids: *std.ArrayList(u64)) !void {
        try ids.appendSlice(alloc, self.queued_recorded_ids);
    }

    pub fn clearQueuedPrompts(self: *FakeWorker, _: Allocator, _: []const types.ImageAttachment) void {
        self.queued_recorded_ids = &.{};
        self.queued_unrecorded = 0;
    }

    fn syncQueuedPromptModel(
        self: *FakeWorker,
        alloc: Allocator,
        model: []const u8,
    ) !void {
        self.model.clearRetainingCapacity();
        try self.model.appendSlice(alloc, model);
    }

    fn syncQueuedPromptLaunchEffort(self: *FakeWorker, effort: types.ReasoningEffort, _: types.ReasoningEffort) void {
        self.effort = effort;
    }

    fn syncQueuedPromptEffort(
        self: *FakeWorker,
        effort: types.ReasoningEffort,
    ) void {
        self.effort = effort;
    }

    fn syncQueuedPromptFastMode(self: *FakeWorker, fast_mode: bool) void {
        self.fast_mode = fast_mode;
    }

    fn syncQueuedPromptUltrafastMode(self: *FakeWorker, ultrafast_mode: bool) void {
        self.ultrafast_mode = ultrafast_mode;
    }
};

const PromptCard = struct {
    text: []u8,
    has_prior_turns: bool,

    fn deinit(self: *PromptCard, alloc: Allocator) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

const AssistantPresentationEvent = enum {
    text,
    table,
    code_block,
    thematic_rule,
    raw_transcript,
};

const CapturedCommandOutput = struct {
    stream: command_output_content.Stream,
    text: []u8,
};

const ReplayEvent = enum {
    command_output_chunk,
    command_output_summary_flush,
    completed_tool_status,
    raw_transcript,
};

const TestApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    /// For a switch's cancellation, which clears it (`beginLiveSessionCancellation`).
    pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
    main_agent: struct {
        session_title: std.ArrayList(u8) = .empty,
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        next_image_id: usize = 1,
        effort: types.ReasoningEffort = .auto,
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        routed_model: agents.RoutedModel = .{},
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: Persistence = .{},
        stream: types.StreamState = .{},
        worker: FakeWorker = .{},
    } = .{},
    terminal_title_label: [128]u8 = undefined,
    terminal_title_label_len: usize = 0,
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    requested_resume: ?TestResumeTarget = null,
    terminal: shell_runtime.TerminalState = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    notices: std.ArrayList([]u8) = .empty,
    cards: std.ArrayList(PromptCard) = .empty,
    transcript: std.ArrayList(u8) = .empty,
    raw_transcript_classes: std.ArrayList(transcript_runtime.RawEntryClass) = .empty,
    completed_tool_statuses: std.ArrayList([]u8) = .empty,
    completed_tool_outcomes: std.ArrayList(types.ToolOutcomeKind) = .empty,
    next_transcript_entry_id: u32 = 1,
    historical_question_entry_ids: std.ArrayList(u32) = .empty,
    historical_question_answer_count: usize = 0,
    historical_tool_detail_entry_ids: std.ArrayList(u32) = .empty,
    cancelled_command_detail_count: usize = 0,
    cancelled_command_artifact_handle: ?[]u8 = null,
    cancelled_command_replayed_output: bool = false,
    cancelled_call_detail_count: usize = 0,
    denied_action_targets: std.ArrayList([]u8) = .empty,
    /// Describes a refused or cancelled call by its label alone, as fx does
    /// for a call that names nothing.
    bare_denied_action: bool = false,
    command_stdout: std.ArrayList(u8) = .empty,
    command_stderr: std.ArrayList(u8) = .empty,
    command_output_writes: std.ArrayList(CapturedCommandOutput) = .empty,
    command_output_flush_count: usize = 0,
    replay_events: std.ArrayList(ReplayEvent) = .empty,
    assistant_text: std.ArrayList(u8) = .empty,
    assistant_tables: std.ArrayList(assistant_presentation.TablePayload) = .empty,
    assistant_code_blocks: std.ArrayList(assistant_presentation.CodeBlockPayload) = .empty,
    assistant_thematic_rule_count: usize = 0,
    assistant_presentation_events: std.ArrayList(AssistantPresentationEvent) = .empty,
    fail_system_notice: bool = false,
    fail_notice_substr: ?[]const u8 = null,
    fail_assistant_table_append: bool = false,
    fail_assistant_code_block_append: bool = false,
    writable_seen_during_notice_failure: bool = false,
    fail_startup_resume_anchor: bool = false,
    startup_resume_anchor_count: usize = 0,
    startup_resume_anchor_saw_writable: bool = false,
    startup_resume_anchor_history_len: usize = 0,
    startup_resume_anchor_notice_count: usize = 0,
    startup_resume_anchor_saw_reset: bool = false,
    action_description_allocates_scratch: bool = false,
    live_resume_prepare_count: usize = 0,
    live_resume_finish_count: usize = 0,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    mcp_tool_names: std.ArrayList([]u8) = .empty,
    continued: ?session_codec.RecoveryCheckpoint = null,
    continued_kind: ?continuation.Stop = null,
    continued_count: usize = 0,
    /// `continued_count` when the startup picker's group came back, or null
    /// when it never did.
    group_restored_at: ?usize = null,
    continue_error: ?anyerror = null,

    fn init(alloc: Allocator, workspace_root: []const u8) !TestApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    pub fn restoreStartupPickerGroup(self: *TestApp) void {
        self.group_restored_at = self.continued_count;
    }

    pub fn queueContinuedTurn(
        self: *TestApp,
        _: anytype,
        checkpoint: *const session_codec.RecoveryCheckpoint,
        _: types.RecoveryResume,
        kind: continuation.Stop,
    ) !void {
        if (self.continue_error) |err| return err;
        self.continued_count += 1;
        self.continued_kind = kind;
        if (self.continued) |*old| old.deinit(self.alloc);
        self.continued = try checkpoint.dupe(self.alloc);
    }

    fn toolAdvertisementSet(_: *const TestApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    fn toolRegistry(_: *const TestApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }

    fn historicalToolActivityKind(_: *TestApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }

    pub fn snapshotMcpToolNames(self: *TestApp, alloc: Allocator) ![][]u8 {
        const names = try alloc.alloc([]u8, self.mcp_tool_names.items.len);
        var initialized: usize = 0;
        errdefer {
            for (names[0..initialized]) |name| alloc.free(name);
            alloc.free(names);
        }
        for (self.mcp_tool_names.items, names) |name, *owned| {
            owned.* = try alloc.dupe(u8, name);
            initialized += 1;
        }
        return names;
    }

    pub fn terminalTitle(self: *TestApp) host_capability.TerminalTitle {
        return .{
            .context = self,
            .set_fn = setTerminalTitleLabelForTest,
            .clear_fn = clearTerminalTitleForTest,
        };
    }

    fn setTerminalTitleLabelForTest(raw: ?*anyopaque, label: []const u8) void {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = @min(label.len, self.terminal_title_label.len);
        @memcpy(
            self.terminal_title_label[0..self.terminal_title_label_len],
            label[0..self.terminal_title_label_len],
        );
    }

    fn clearTerminalTitleForTest(raw: ?*anyopaque) void {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = 0;
    }

    fn terminalTitleLabelText(self: *const TestApp) []const u8 {
        return self.terminal_title_label[0..self.terminal_title_label_len];
    }

    fn deinit(self: *TestApp) void {
        // A test that ended a persistence with a running task awaited it, as `App.deinit` does.
        session_persistence.expectNoHandedOffTasksForTest();
        self.pacer.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.agent().session_title.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
        if (self.continued) |*checkpoint| checkpoint.deinit(self.alloc);
        for (self.notices.items) |notice| self.alloc.free(notice);
        self.notices.deinit(self.alloc);
        for (self.cards.items) |*card| card.deinit(self.alloc);
        self.cards.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.raw_transcript_classes.deinit(self.alloc);
        for (self.completed_tool_statuses.items) |status| self.alloc.free(status);
        self.completed_tool_statuses.deinit(self.alloc);
        self.completed_tool_outcomes.deinit(self.alloc);
        self.historical_question_entry_ids.deinit(self.alloc);
        self.historical_tool_detail_entry_ids.deinit(self.alloc);
        if (self.cancelled_command_artifact_handle) |handle| self.alloc.free(handle);
        for (self.denied_action_targets.items) |target| self.alloc.free(target);
        self.denied_action_targets.deinit(self.alloc);
        self.command_stdout.deinit(self.alloc);
        self.command_stderr.deinit(self.alloc);
        for (self.command_output_writes.items) |write| self.alloc.free(write.text);
        self.command_output_writes.deinit(self.alloc);
        self.replay_events.deinit(self.alloc);
        self.assistant_text.deinit(self.alloc);
        for (self.assistant_tables.items) |*table| table.deinit(self.alloc);
        self.assistant_tables.deinit(self.alloc);
        for (self.assistant_code_blocks.items) |*block| block.deinit(self.alloc);
        self.assistant_code_blocks.deinit(self.alloc);
        self.assistant_presentation_events.deinit(self.alloc);
        Runtime(TestApp).deinitPersistence(self, self.agent());
        // What that end handed off, and the store it reads through, end with the test.
        session_persistence.awaitHandedOffTasks(null);
        session_persistence.expectNoHandedOffTasksForTest();
        if (self.requested_resume) |*target| target.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        for (self.mcp_tool_names.items) |name| self.alloc.free(name);
        self.mcp_tool_names.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        const fail_match = if (self.fail_notice_substr) |needle| std.mem.find(u8, notice.body, needle) != null else false;
        if (self.fail_system_notice or fail_match) {
            self.writable_seen_during_notice_failure =
                self.agent().session_persistence.v2 != null;
            return error.TestSystemNoticeFailure;
        }
        try self.notices.append(self.alloc, if (notice.topic.len > 0)
            try self.alloc.print(
                "{s} {s}: {s}",
                .{ types.noticeGlyph(notice.tone), notice.topic, notice.body },
            )
        else
            try self.alloc.print("{s} {s}", .{ types.noticeGlyph(notice.tone), notice.body }));
    }

    fn commitStartupResumeReplayAnchor(self: *TestApp) !void {
        self.startup_resume_anchor_count += 1;
        self.startup_resume_anchor_saw_writable = self.agent().session_persistence.v2 != null;
        self.startup_resume_anchor_history_len = self.agent().session.historyLen();
        self.startup_resume_anchor_notice_count = self.notices.items.len;
        self.startup_resume_anchor_saw_reset = self.shell.terminal_reset_pending;
        if (self.fail_startup_resume_anchor) return error.TestStartupResumeAnchorFailure;
    }

    fn prepareLiveSessionResume(self: *TestApp, _: anytype) !void {
        self.live_resume_prepare_count += 1;
        Runtime(TestApp).cancelSessionPicker(self, self.agent());
        self.agent().session.reset(self.alloc);
    }

    fn finishLiveSessionResume(self: *TestApp) !void {
        self.live_resume_finish_count += 1;
    }

    fn writeUserPromptCardWithSpacing(self: *TestApp, user: types.UserTurn, has_prior_turns: bool) !void {
        try self.cards.append(self.alloc, .{
            .text = try self.alloc.dupe(u8, user.text),
            .has_prior_turns = has_prior_turns,
        });
    }

    fn writeTranscript(self: *TestApp, text: []const u8, record: bool) !void {
        try self.writeTranscriptClassified(text, record, .unknown_raw);
    }

    fn writeTranscriptClassified(
        self: *TestApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
        try self.raw_transcript_classes.append(self.alloc, class);
        try self.replay_events.append(self.alloc, .raw_transcript);
        try self.assistant_presentation_events.append(self.alloc, .raw_transcript);
    }

    fn writeCompletedToolStatus(
        self: *TestApp,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !void {
        _ = record;
        const line = if (std.mem.endsWith(u8, text, "\n"))
            try self.alloc.dupe(u8, text)
        else
            try self.alloc.print("{s}\n", .{text});
        try self.completed_tool_statuses.append(self.alloc, line);
        try self.completed_tool_outcomes.append(self.alloc, kind);
        try self.replay_events.append(self.alloc, .completed_tool_status);
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *TestApp,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !u32 {
        try self.writeCompletedToolStatus(kind, text, record);
        return self.allocateTranscriptEntryId();
    }

    pub fn writeHistoricalQuestionResolution(
        self: *TestApp,
        answers: []const types.QuestionAnswer,
    ) !u32 {
        const entry_id = self.allocateTranscriptEntryId();
        try self.historical_question_entry_ids.append(self.alloc, entry_id);
        self.historical_question_answer_count += answers.len;
        return entry_id;
    }

    pub fn attachHistoricalToolDetail(
        self: *TestApp,
        entry_id: u32,
        _: types.ToolCall,
        _: types.PersistedToolResult,
    ) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *TestApp,
        entry_id: u32,
        _: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
        self.cancelled_command_detail_count += 1;
        self.cancelled_command_replayed_output = replayed_output;
        if (command_artifact_handle) |handle| {
            self.cancelled_command_artifact_handle = try self.alloc.dupe(u8, handle);
        }
    }

    pub fn attachHistoricalCancelledCallDetail(self: *TestApp, entry_id: u32, _: types.ToolCall) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
        self.cancelled_call_detail_count += 1;
    }

    fn allocateTranscriptEntryId(self: *TestApp) u32 {
        const entry_id = self.next_transcript_entry_id;
        self.next_transcript_entry_id +%= 1;
        return entry_id;
    }

    fn writeCommandOutputChunk(self: *TestApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = record;
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        try self.command_output_writes.append(self.alloc, .{
            .stream = stream,
            .text = owned,
        });
        try self.replay_events.append(self.alloc, .command_output_chunk);
        switch (stream) {
            .stdout => try self.command_stdout.appendSlice(self.alloc, text),
            .stderr => try self.command_stderr.appendSlice(self.alloc, text),
        }
    }

    fn flushCommandOutputSummary(self: *TestApp, record: bool) !void {
        _ = record;
        self.command_output_flush_count += 1;
        try self.replay_events.append(self.alloc, .command_output_summary_flush);
    }

    fn describeToolActionCompletedWithAdvertised(self: *TestApp, _: anytype, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        if (self.action_description_allocates_scratch) {
            _ = try arena.dupe(u8, "temporary parsed arguments");
        }
        if (std.mem.eql(u8, call.name, "run_command")) {
            return arena.dupe(u8, "● Ran pwd");
        }
        if (try testMcpCallLine(arena, call, .completed)) |line| return line;
        if (display_target) |target| {
            return arena.print("● Completed {s} {s}", .{ call.name, target });
        }
        return arena.print("● Completed {s}", .{call.name});
    }

    /// An MCP call's line as fx writes it, from the names resume gave it.
    fn testMcpCallLine(arena: Allocator, call: types.ToolCall, state: tooling_presentation.McpCallState) !?[]const u8 {
        const words = try tooling_presentation.mcpRunWords(arena, call) orelse return null;
        const line = try tooling_presentation.mcpCallLine(arena, state, words);
        return try tooling_presentation.formatToolActionValue(arena, line.label, line.value);
    }

    fn describeToolActionDeniedWithAdvertised(self: *TestApp, _: anytype, arena: Allocator, call: types.ToolCall, target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        if (self.action_description_allocates_scratch) {
            _ = try arena.dupe(u8, "temporary parsed arguments");
        }
        if (target) |text| {
            const owned = try self.alloc.dupe(u8, text);
            errdefer self.alloc.free(owned);
            try self.denied_action_targets.append(self.alloc, owned);
        }
        if (self.bare_denied_action) return label;
        if (try testMcpCallLine(arena, call, .{ .ended = label })) |line| return line;
        return arena.print("● {s} {s}", .{ label, call.name });
    }

    fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestApp = @ptrCast(@alignCast(ctx));
        try self.assistant_text.appendSlice(self.alloc, text);
        try self.assistant_presentation_events.append(self.alloc, .text);
    }

    fn appendAssistantTable(
        self: *TestApp,
        table: assistant_presentation.TablePayload,
    ) !void {
        if (self.fail_assistant_table_append) {
            return error.TestAssistantTableAppendFailure;
        }
        try self.assistant_presentation_events.append(self.alloc, .table);
        try self.assistant_tables.append(self.alloc, table);
    }

    fn appendAssistantCodeBlock(
        self: *TestApp,
        block: assistant_presentation.CodeBlockPayload,
    ) !void {
        if (self.fail_assistant_code_block_append) {
            return error.TestAssistantCodeBlockAppendFailure;
        }
        try self.assistant_presentation_events.append(self.alloc, .code_block);
        try self.assistant_code_blocks.append(self.alloc, block);
    }

    fn appendAssistantThematicRule(self: *TestApp) !void {
        self.assistant_thematic_rule_count += 1;
        try self.assistant_presentation_events.append(self.alloc, .thematic_rule);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const FakeJsHostSessionStore = struct {
    state: ?session_codec.DurableSessionState = null,
    revision: []const u8 = "revision-1",
    updated_at_ms: i64 = 1,
    list_error: ?anyerror = null,
    load_error: ?anyerror = null,
    commit_error: ?anyerror = null,
    load_missing: bool = false,
    commit_count: usize = 0,
    committed_state: ?session_codec.DurableSessionState = null,
    expected_revision: ?[]u8 = null,

    fn deinit(self: *FakeJsHostSessionStore, alloc: Allocator) void {
        if (self.state) |*state| state.deinit(alloc);
        if (self.committed_state) |*state| state.deinit(alloc);
        if (self.expected_revision) |revision| alloc.free(revision);
        self.* = .{};
    }

    fn store(self: *FakeJsHostSessionStore) JsHostSessionStore {
        return .{
            .ctx = self,
            .load_fn = load,
            .commit_fn = commit,
            .list_fn = list,
        };
    }

    fn load(raw: ?*anyopaque, alloc: Allocator, id: []const u8) !?js_host_session_store.Loaded {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        if (self.load_error) |err| return err;
        if (self.load_missing) return null;
        const state = self.state orelse return null;
        if (!std.mem.eql(u8, state.id, id)) return null;
        var owned_state = try state.dupe(alloc);
        errdefer owned_state.deinit(alloc);
        return .{
            .state = owned_state,
            .revision = try alloc.dupe(u8, self.revision),
        };
    }

    fn commit(
        raw: ?*anyopaque,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        self.commit_count += 1;
        if (self.commit_error) |err| return err;
        if (self.expected_revision) |revision| alloc.free(revision);
        self.expected_revision = if (expected_revision) |revision|
            try alloc.dupe(u8, revision)
        else
            null;
        if (self.committed_state) |*committed| committed.deinit(alloc);
        self.committed_state = try state.dupe(alloc);
        return alloc.dupe(u8, "revision-next");
    }

    fn list(raw: ?*anyopaque, alloc: Allocator) ![]js_host_session_store.Metadata {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        if (self.list_error) |err| return err;
        const state = self.state orelse return alloc.alloc(js_host_session_store.Metadata, 0);
        const entries = try alloc.alloc(js_host_session_store.Metadata, 1);
        errdefer alloc.free(entries);
        entries[0] = .{
            .id = try alloc.dupe(u8, state.id),
            .updated_at_ms = self.updated_at_ms,
        };
        return entries;
    }
};

fn makeJsHostTestState(
    alloc: Allocator,
    id: []const u8,
    user: []const u8,
    assistant: []const u8,
) !session_codec.DurableSessionState {
    const history = try alloc.alloc(types.HistoryTurn, 1);
    errdefer alloc.free(history);
    history[0] = try session_runtime.makeAssistantTurn(alloc, user, assistant);
    errdefer session_runtime.freeHistoryTurn(alloc, history[0]);
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    const origin = try alloc.dupe(u8, "/origin");
    errdefer alloc.free(origin);
    const workspace = try alloc.dupe(u8, "/workspace");
    errdefer alloc.free(workspace);
    const model = try alloc.dupe(u8, "restored/model");
    errdefer alloc.free(model);
    return .{
        .id = owned_id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = 10,
        .updated_at_ms = 20,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = model,
            .effort = types.ReasoningEffort.literal("high"),
            .fast_mode = true,
        },
        .history = history,
        .context_history_start = 0,
        .total_input_tokens = 17,
        .total_output_tokens = 23,
    };
}

test "js-host resume restores transcript context preferences and revision" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{
        .state = try makeJsHostTestState(
            alloc,
            "restored-session",
            "remember this prompt",
            "remembered reply",
        ),
        .updated_at_ms = 99,
    };
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "startup/model",
        .user_global,
        "startup/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    app.requested_resume = .last;
    // A routed model from the session open before the resume.
    app.agent().routed_model.note(.{ .at_ms = 1, .provider = "gateway", .model = "restored/model", .routed_model = "openai/gpt-5" });

    try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());

    try std.testing.expect(app.agent().routed_model.routedFor("gateway", "restored/model") == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(usize, 1), app.cards.items.len);
    try std.testing.expectEqualStrings("remember this prompt", app.cards.items[0].text);
    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "remembered reply") != null);
    try std.testing.expectEqualStrings("restored/model", app.selected_model.items);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), app.agent().effort);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(!Runtime(TestApp).fastModeModelBound(&app, (&app).agent()));
    try std.testing.expectEqual(@as(u64, 17), app.agent().total_input_tokens);
    try std.testing.expectEqual(@as(u64, 23), app.agent().total_output_tokens);
    try std.testing.expectEqualStrings(
        "restored-session",
        app.agent().session_persistence.js_host_session.?.state.id,
    );
    try std.testing.expectEqualStrings(
        "revision-1",
        app.agent().session_persistence.js_host_session.?.revision.?,
    );
}

test "a launch's flagged model resumes on the session's own provider, unless its --provider moves it" {
    var persistence: session_persistence.Persistence = .{};
    persistence.launch_choices = .{ .pair = .{ .provider = .gateway, .model = "flag/model" }, .fast_mode = false };
    var saved_model = "saved/model".*;
    const saved: session_codec.DurableSessionPreferences = .{ .provider = .codex, .model = &saved_model, .effort = .auto, .fast_mode = true };
    // `fx --resume --model flag/model`: the conversation stays with the
    // provider it ran on, with the flagged model.
    const kept = resumedLaunchChoices(&persistence, saved);
    try std.testing.expectEqual(model_provider.ProviderId.codex, kept.pair.?.provider);
    try std.testing.expectEqualStrings("flag/model", kept.pair.?.model);
    try std.testing.expectEqual(@as(?bool, false), kept.fast_mode);
    // `fx --resume --provider gateway --model flag/model` moves it.
    persistence.process_provider_override = .gateway;
    try std.testing.expectEqual(model_provider.ProviderId.gateway, resumedLaunchChoices(&persistence, saved).pair.?.provider);
    // The launch's own choices stay as they were, for its next session.
    try std.testing.expectEqual(model_provider.ProviderId.gateway, persistence.launch_choices.pair.?.provider);
}

test "a launch's flagged --model waits for its catalog, and a --provider alone is kept at once" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const persistence = &(&app).agent().session_persistence;
    // `fx --provider gateway`: the provider's own model, which no catalog refuses.
    try Runtime(TestApp).adoptLaunchChoices(&app, (&app).agent(), .{ .pair = .{ .provider = .gateway, .model = "settings/model" } });
    try std.testing.expectEqualStrings("settings/model", persistence.launch_choices.pair.?.model);
    try std.testing.expect(persistence.launch_pair_choice == null);
    // `fx --model flag/model`.
    try Runtime(TestApp).adoptLaunchChoices(&app, (&app).agent(), .{ .pair = .{ .provider = .gateway, .model = "flag/model" }, .pair_model_flagged = true });
    try std.testing.expect(persistence.launch_choices.pair == null);
    try std.testing.expectEqualStrings("flag/model", persistence.launch_pair_choice.?.model);
}

test "a launch's flags replace what a resumed session saved, and the session keeps them" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{
        .state = try makeJsHostTestState(alloc, "restored-session", "remember this prompt", "remembered reply"),
        .updated_at_ms = 99,
    };
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    // `fx --resume --model flag/model --no-fast`, with FX_ULTRAFAST=1 in its
    // environment.
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "startup/model",
        .process_override,
        "flag/model",
        .auto,
        false,
        false,
        false,
        true,
        null,
        false,
        null,
    );
    try Runtime(TestApp).adoptLaunchChoices(&app, (&app).agent(), .{ .pair = .{ .provider = .gateway, .model = "flag/model" }, .pair_model_flagged = true, .fast_mode = false });
    // This app has no model catalog, so nothing can refuse the model.
    try std.testing.expect(try Runtime(TestApp).settleLaunchPair(&app, (&app).agent()));
    app.agent().session_persistence.js_host_store = fake.store();
    app.requested_resume = .last;

    try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());

    const preferences = app.agent().session_persistence.session_preferences.?;
    try std.testing.expectEqualStrings("flag/model", preferences.model);
    try std.testing.expect(!preferences.fast_mode);
    // The session's own effort stays, and Ultrafast from the environment is
    // this launch's only.
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), preferences.effort);
    try std.testing.expect(!preferences.ultrafast_mode);
    // The test app's profile turns the host's commits off; the snapshot it
    // would commit holds the choices.
    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, (&app).agent(), "preferences", .keep);
    const saved = fake.committed_state.?.preferences;
    try std.testing.expectEqualStrings("flag/model", saved.model);
    try std.testing.expect(!saved.fast_mode and !saved.ultrafast_mode);
    try std.testing.expectEqualStrings("flag/model", app.selected_model.items);
    try std.testing.expect(!app.fast_mode);
}

test "a new session keeps the launch's flags, and its --effort only once a turn accepts it" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const agent = (&app).agent();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        agent,
        .gateway,
        "startup/model",
        .user_global,
        "startup/model",
        .auto,
        false,
        false,
        false,
        null,
        .literal("low"),
        null,
        null,
    );
    try Runtime(TestApp).adoptLaunchChoices(&app, agent, .{ .effort = .literal("low"), .ultrafast_mode = true });
    agent.session_persistence.js_host_store = fake.store();
    try Runtime(TestApp).beginFreshJsHostSession(&app, agent, null);

    const persistence = &agent.session_persistence;
    try std.testing.expect(persistence.session_preferences.?.ultrafast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.auto, persistence.session_preferences.?.effort);
    try std.testing.expectEqual(types.ReasoningEffort.auto, persistence.workspace_preferences.?.effort);
    try std.testing.expect(persistence.launch_effort_choice.?.eql(.literal("low")));

    Runtime(TestApp).saveLaunchEffort(&app, agent, .literal("low"));
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), persistence.session_preferences.?.effort);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), persistence.launch_choices.effort.?);
    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, agent, "preferences", .keep);
    const saved = fake.committed_state.?.preferences;
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), saved.effort);
    try std.testing.expect(saved.ultrafast_mode);
}

/// Opens a v2 session in `workspace` for `agent`, whose newest history turn
/// is a turn a previous process stopped after one finished tool step.
fn seedStoppedTurn(alloc: Allocator, agent: anytype, workspace: []const u8) !void {
    try seedStoppedTurnBy(alloc, agent, workspace, .user);
}

fn seedStoppedTurnBy(alloc: Allocator, agent: anytype, workspace: []const u8, author: types.MessageAuthor) !void {
    const persistence = &agent.session_persistence;
    _ = try persistence.adoptStore(alloc, try session_adapter.Store.openFromEnv(alloc));
    var model = "test-model".*;
    persistence.v2 = try session_adapter.Session.create(alloc, persistence.v2_store.?, workspace, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    });
    var steps = [_]types.ToolExecutionStep{.{}};
    const stopped = try types.dupeHistoryTurn(alloc, .{ .interrupted = .{
        .user = .{ .text = @constCast("work"), .author = author },
        .execution = .{ .tool_steps = &steps },
        .stopped_by_exit = true,
        .terminal_reason = .cancelled,
    } });
    try agent.session.agent.history.append(alloc, stopped);
}

test "a resumed turn's prompt joins the person's recall only when the person sent it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    // A parent's task and a turn a subagent's report opened are model text:
    // sent again from the composer, they would speak as the person.
    for ([_]types.MessageAuthor{ .user, .parent, .child }) |author| {
        var app = try TestApp.init(alloc, paths.workspace);
        defer app.deinit();
        const agent = (&app).agent();
        try seedStoppedTurnBy(alloc, agent, paths.workspace, author);
        agent.session_persistence.pending_request_resume = .{};

        Runtime(TestApp).startPendingResume(&app, agent);

        try std.testing.expectEqual(@as(usize, 1), app.continued_count);
        const recall = &app.input_runtime.composer_history;
        try std.testing.expectEqual(@as(usize, @intFromBool(author == .user)), recall.entries.items.len);
        if (author == .user) try std.testing.expectEqualStrings("work", recall.entryText(0).?);
    }
}

test "only the person's own prompt on the main conversation joins the recall" {
    try std.testing.expect(recallsContinuedPrompt(true, .user));
    try std.testing.expect(!recallsContinuedPrompt(true, .parent));
    try std.testing.expect(!recallsContinuedPrompt(true, .child));
    // A subagent's screen shares the composer's recall with the main one.
    try std.testing.expect(!recallsContinuedPrompt(false, .user));
}

test "a resumed request that cannot be queued says so in a notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const agent = (&app).agent();
    try seedStoppedTurn(alloc, agent, paths.workspace);
    agent.session_persistence.pending_request_resume = .{};
    app.continue_error = error.AccessDenied;

    Runtime(TestApp).startPendingResume(&app, agent);

    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "could not send the interrupted request again") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "AccessDenied") != null);
    try std.testing.expect(agent.session_persistence.pending_request_resume == null);
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
}

test "the startup picker brings back the session's host group, and its profile's mode, before the interrupted request goes on" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const agent = (&app).agent();
    try seedStoppedTurn(alloc, agent, paths.workspace);
    agent.session_persistence.pending_request_resume = .{};

    Runtime(TestApp).startPickedSessionWork(&app, agent, true);

    try std.testing.expectEqual(@as(usize, 1), app.continued_count);
    // The group, which sets the restored profile's permission mode, came
    // back before the request was queued on the running worker.
    try std.testing.expectEqual(@as(?usize, 0), app.group_restored_at);
}

test "a picker that is not the startup one restores no group, and the interrupted request still goes on" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const agent = (&app).agent();
    try seedStoppedTurn(alloc, agent, paths.workspace);
    agent.session_persistence.pending_request_resume = .{};

    Runtime(TestApp).startPickedSessionWork(&app, agent, false);

    try std.testing.expectEqual(@as(usize, 1), app.continued_count);
    try std.testing.expectEqual(@as(?usize, null), app.group_restored_at);
}

test "a crash-stopped turn resumes as the same turn with the resume notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const agent = (&app).agent();
    try seedStoppedTurn(alloc, agent, paths.workspace);
    agent.session_persistence.pending_request_resume = .{};

    Runtime(TestApp).startPendingResume(&app, agent);

    try std.testing.expectEqual(@as(usize, 1), app.continued_count);
    try std.testing.expectEqual(continuation.Stop.interrupted, app.continued_kind.?);
    const checkpoint = app.continued.?;
    try std.testing.expectEqualStrings("work", checkpoint.user.text);
    const steering = checkpoint.execution.steering;
    try std.testing.expectEqual(@as(usize, 1), steering.len);
    try std.testing.expectEqualStrings(continuation.resume_notice, steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), steering[0].after_tool_step_count);
}

test "a yielded turn still resumes with no notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const agent = (&app).agent();
    try seedStoppedTurn(alloc, agent, paths.workspace);
    agent.session_persistence.pending_request_resume = .{};
    agent.session_persistence.pending_resume_yielded = true;

    Runtime(TestApp).startPendingResume(&app, agent);

    try std.testing.expectEqual(@as(usize, 1), app.continued_count);
    try std.testing.expectEqual(continuation.Stop.yielded, app.continued_kind.?);
    try std.testing.expectEqual(@as(usize, 0), app.continued.?.execution.steering.len);
}

test "a libfx terminal session continues the turn its reload stopped" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{
        .state = try makeJsHostTestState(
            alloc,
            "reloaded-session",
            "remember this prompt",
            "remembered reply",
        ),
        .updated_at_ms = 99,
    };
    defer fake.deinit(alloc);
    if (fake.state) |*state| {
        state.recovery_checkpoint = try session_codec.unsentTurnCheckpoint(
            .{ .text = @constCast("reloaded work") },
            .{},
            .gateway,
            "test/model",
        ).dupe(alloc);
    }
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "startup/model",
        .user_global,
        "startup/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    (&app).agent().session_persistence.js_host_store = fake.store();
    app.requested_resume = .last;

    try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());
    Runtime(TestApp).startPendingResume(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.continued_count);
    try std.testing.expectEqual(continuation.Stop.interrupted, app.continued_kind.?);
    const checkpoint = app.continued.?;
    try std.testing.expectEqualStrings("reloaded work", checkpoint.user.text);
    const steering = checkpoint.execution.steering;
    try std.testing.expectEqual(@as(usize, 1), steering.len);
    try std.testing.expectEqualStrings(continuation.resume_notice, steering[0].text);
}

test "js-host compaction store failure preserves live history and revision" {
    const alloc = std.testing.allocator;
    var fake: FakeJsHostSessionStore = .{
        .state = try makeJsHostTestState(alloc, "saved-session", "old request", "old reply"),
        .commit_error = error.SessionRevisionConflict,
    };
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try configureTestPreferences(&app);
    app.agent().session_persistence.js_host_store = fake.store();
    app.requested_resume = .last;
    try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());
    const summary: types.CompactedSummaryHistoryTurn = .{
        .summary = @constCast("<context_handoff>new summary</context_handoff>"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    };
    try std.testing.expectError(error.SessionRevisionConflict, Runtime(TestApp).commitContextCompaction(&app, (&app).agent(), summary, null, null));
    try std.testing.expectEqualStrings("old reply", app.agent().session.agent.history.items[0].assistant.assistant);
    try std.testing.expectEqualStrings("revision-1", app.agent().session_persistence.js_host_session.?.revision.?);
    try std.testing.expect(fake.committed_state == null);
    fake.commit_error = null;
    try Runtime(TestApp).commitContextCompaction(&app, (&app).agent(), summary, null, null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expect(app.agent().session.agent.history.items[0] == .compacted_summary);
    try std.testing.expectEqualStrings("revision-next", app.agent().session_persistence.js_host_session.?.revision.?);
    try std.testing.expectEqualStrings("revision-1", fake.expected_revision.?);
    try std.testing.expectEqualStrings(summary.summary, fake.committed_state.?.history[0].compacted_summary.summary);
}

test "js-host resume store failures and missing records fall back to fresh sessions" {
    const alloc = std.testing.allocator;
    const cases = [_]enum { list_failure, load_missing, corrupt_payload }{
        .list_failure,
        .load_missing,
        .corrupt_payload,
    };
    for (cases) |case| {
        var fake = FakeJsHostSessionStore{
            .state = try makeJsHostTestState(alloc, "unusable-session", "old prompt", "old reply"),
        };
        defer fake.deinit(alloc);
        switch (case) {
            .list_failure => fake.list_error = error.SessionStoreUnavailable,
            .load_missing => fake.load_missing = true,
            .corrupt_payload => fake.load_error = error.InvalidSessionFormat,
        }
        var app = try TestApp.init(alloc, "/workspace");
        defer app.deinit();
        try Runtime(TestApp).configureStartupPreferences(
            &app,
            (&app).agent(),
            .gateway,
            "fresh/model",
            .user_global,
            "fresh/model",
            .auto,
            false,
            true,
            false,
            null,
            null,
            null,
            null,
        );
        app.agent().session_persistence.js_host_store = fake.store();
        app.requested_resume = .last;
        app.agent().routed_model.note(.{ .at_ms = 1, .provider = "gateway", .model = "fresh/model", .routed_model = "openai/gpt-5" });

        try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());

        try std.testing.expect(app.agent().routed_model.routedFor("gateway", "fresh/model") == null);
        const owner = app.agent().session_persistence.js_host_session orelse
            return error.TestExpectedFreshJsHostSession;
        try std.testing.expect(!std.mem.eql(u8, "unusable-session", owner.state.id));
        try std.testing.expectEqual(@as(usize, 0), owner.state.history.len);
        try std.testing.expect(owner.revision == null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "Run /help for commands") != null);
    }
}

test "js-host picker request stays unsupported and starts fresh" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "fresh/model",
        .user_global,
        "fresh/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    app.requested_resume = .pick;

    try Runtime(TestApp).resumeRequestedJsHostSession(&app, (&app).agent());

    try std.testing.expect(app.agent().session_persistence.js_host_session != null);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "picker is unavailable") != null);
}

test "js-host completed and interrupted turns propagate revisions preserve owner on conflict and reset fresh" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "fresh/model",
        .user_global,
        "fresh/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), null);

    const first_turn = try session_runtime.makeAssistantTurn(alloc, "first prompt", "first reply");
    defer session_runtime.freeHistoryTurn(alloc, first_turn);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), first_turn);
    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, (&app).agent(), "history_turn", .clear);
    try std.testing.expectEqual(@as(usize, 1), fake.commit_count);
    try std.testing.expect(fake.expected_revision == null);
    try std.testing.expectEqual(@as(usize, 1), fake.committed_state.?.history.len);
    try std.testing.expectEqualStrings(
        "revision-next",
        app.agent().session_persistence.js_host_session.?.revision.?,
    );

    fake.commit_error = error.SessionRevisionConflict;
    const second_turn: types.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("second prompt") },
        .assistant = @constCast("partial reply"),
    } };
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), second_turn);
    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, (&app).agent(), "history_turn", .clear);
    try std.testing.expectEqual(@as(usize, 2), fake.commit_count);
    try std.testing.expectEqual(@as(usize, 2), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(usize, 1), app.agent().session_persistence.js_host_session.?.state.history.len);
    try std.testing.expectEqualStrings(
        "revision-next",
        app.agent().session_persistence.js_host_session.?.revision.?,
    );

    const previous_id = try alloc.dupe(u8, app.agent().session_persistence.js_host_session.?.state.id);
    defer alloc.free(previous_id);
    app.agent().session.reset(alloc);
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), null);
    try std.testing.expect(!std.mem.eql(
        u8,
        previous_id,
        app.agent().session_persistence.js_host_session.?.state.id,
    ));
    try std.testing.expect(app.agent().session_persistence.js_host_session.?.revision == null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.js_host_session.?.state.history.len);
}

test "js-host /new starts with what the closing session saved, not the workspace's preferences" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "fresh/model",
        .user_global,
        "fresh/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), null);

    // As a resumed session would, this one saved a model and effort of its own.
    const owner = &app.agent().session_persistence.js_host_session.?;
    alloc.free(owner.state.preferences.model);
    owner.state.preferences.model = try alloc.dupe(u8, "resumed/model");
    owner.state.preferences.effort = types.ReasoningEffort.literal("high");
    const previous_id = try alloc.dupe(u8, owner.state.id);
    defer alloc.free(previous_id);

    // `beginFresh` takes these on a JS host; this native test app calls the
    // JS-host steps directly, as the tests above do.
    var carried = Runtime(TestApp).jsHostSavedPreferences(&app, (&app).agent());
    defer if (carried) |*value| value.deinit(alloc);
    try std.testing.expectEqualStrings("resumed/model", carried.?.model);
    app.agent().session.reset(alloc);
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), carried);

    const fresh = &app.agent().session_persistence.js_host_session.?.state;
    try std.testing.expect(!std.mem.eql(u8, previous_id, fresh.id));
    try std.testing.expectEqualStrings("resumed/model", fresh.preferences.model);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), fresh.preferences.effort);
    try std.testing.expectEqualStrings("resumed/model", app.agent().session_persistence.session_preferences.?.model);
}

test "js-host snapshot commits keep activeSessionId memory stable across a turn" {
    const alloc = std.testing.allocator;
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "test/model",
        .user_global,
        "test/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), null);

    // Borrowed at turn start by `lifecycleContext` and held across mid-turn commits.
    const borrowed = Runtime(TestApp).activeSessionId((&app).agent()).?;
    const expected = try alloc.dupe(u8, borrowed);
    defer alloc.free(expected);

    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, (&app).agent(), "turn_piece", .keep);
    const after_snapshot = Runtime(TestApp).activeSessionId((&app).agent()).?;
    try std.testing.expectEqual(borrowed.ptr, after_snapshot.ptr);
    try std.testing.expectEqualStrings(expected, borrowed);

    try Runtime(TestApp).commitContextCompaction(
        &app,
        (&app).agent(),
        .{ .summary = @constCast("summary"), .removed_turn_count = 0, .compaction_count = 1 },
        null,
        null,
    );
    const after_compaction = Runtime(TestApp).activeSessionId((&app).agent()).?;
    try std.testing.expectEqual(borrowed.ptr, after_compaction.ptr);
    try std.testing.expectEqualStrings(expected, borrowed);
}

test "js-host preference changes snapshot the updated session preferences" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var fake = FakeJsHostSessionStore{};
    defer fake.deinit(alloc);
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "fresh/model",
        .user_global,
        "fresh/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    app.agent().session_persistence.js_host_store = fake.store();
    try Runtime(TestApp).beginFreshJsHostSession(&app, (&app).agent(), null);

    var result = Runtime(TestApp).commitRuntimePreferences(&app, (&app).agent(), .{
        .model = "browser/model",
        .effort = types.ReasoningEffort.literal("high"),
        .fast_mode = true,
    });
    defer result.deinit(alloc);
    Runtime(TestApp).commitJsHostSnapshotEnabled(&app, (&app).agent(), "preferences", .keep);

    try std.testing.expect(result.session_error == null);
    try std.testing.expectEqual(@as(usize, 1), fake.commit_count);
    try std.testing.expectEqualStrings("browser/model", fake.committed_state.?.preferences.model);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), fake.committed_state.?.preferences.effort);
    try std.testing.expect(fake.committed_state.?.preferences.fast_mode);
}

test "a preference commit whose model is the agent's own saved model saves it to settings too" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "fork/model",
        .user_global,
        "fork/model",
        .auto,
        false,
        true,
        false,
        null,
        null,
        null,
        null,
    );
    // A fork's instance keeps its model in its own session preferences, so a
    // finished provider switch hands in that very text
    // (`provider_runtime.modelOf`), which the session patch replaces.
    const own_model = app.agent().session_persistence.session_preferences.?.model;

    var result = Runtime(TestApp).commitRuntimePreferences(&app, (&app).agent(), .{
        .provider = .gateway,
        .model = own_model,
    });
    defer result.deinit(alloc);

    try std.testing.expect(result.settings_error == null);
    try std.testing.expect(result.session_error == null);
    try std.testing.expectEqualStrings("fork/model", app.agent().session_persistence.session_preferences.?.model);
    var settings = try config_runtime.loadMergedSettings(alloc, paths.workspace);
    defer settings.deinit(alloc);
    try std.testing.expectEqualStrings("fork/model", settings.models.get(.gateway).?);
}

test "cold resume image id rebase rejects overflow before admission" {
    var images = [_]types.ImageAttachment{.{
        .id = std.math.maxInt(usize),
        .path = @constCast("/tmp/restored.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("restored"), .images = &images },
        .assistant = @constCast("done"),
    } }};

    try std.testing.expectError(
        error.ImageIdOverflow,
        nextImageIdForResume(std.testing.allocator, &history),
    );
}

test "session runtime owns temporary interactive image snapshot capture" {
    const alloc = std.testing.allocator;
    const SnapshotCaptureApp = struct {
        alloc: Allocator,
        main_agent: struct {
            session_persistence: Persistence = .{},
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var source = try tmp.dir.createFile(std.testing.io, "interactive.png", .{});
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ninteractive");
    }
    const source_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "interactive.png",
    );
    defer alloc.free(source_path);

    var app = SnapshotCaptureApp{ .alloc = alloc };
    defer app.agent().session_persistence.deinit(alloc);
    var attachment = types.ImageAttachment{
        .id = 1,
        .path = try alloc.dupe(u8, source_path),
        .media_type = try alloc.dupe(u8, "image/png"),
    };
    defer image_attachments.discardImageAttachment(alloc, attachment);

    try Runtime(SnapshotCaptureApp).captureImageAttachment(&app, (&app).agent(), &attachment);

    try std.testing.expect(app.agent().session_persistence.image_snapshot_temp_dir != null);
    try std.testing.expect(attachment.snapshot_path != null);
    try std.testing.expect(std.mem.startsWith(
        u8,
        attachment.snapshot_path.?,
        app.agent().session_persistence.image_snapshot_temp_dir.?,
    ));
}

fn testPaths(alloc: Allocator, tmp: *std.testing.TmpDir) !struct { home: []u8, workspace: []u8 } {
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    errdefer alloc.free(home);
    // fx keeps `.fx` private, and resuming a session verifies that.
    const fx_dir = try std.Io.Dir.path.joinZ(alloc, &.{ home, ".fx" });
    defer alloc.free(fx_dir);
    if (std.c.chmod(fx_dir.ptr, 0o700) != 0) return error.TestChmodFailed;
    return .{ .home = home, .workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace") };
}

fn configureTestPreferences(app: anytype) !void {
    const App = @TypeOf(app.*);
    try Runtime(App).configureStartupPreferences(
        app,
        app.agent(),
        .gateway,
        "configured/model",
        .user_workspace,
        "configured/model",
        types.ReasoningEffort.literal("high"),
        true,
        true,
        false,
        null,
        null,
        null,
        null,
    );
}

/// Saves `history` as a new session in the app's store, as a run of
/// prompts would, with the preferences of a session saved earlier, and
/// returns its id. Caller frees.
fn writeSessionFixture(app: *TestApp, history: []const types.HistoryTurn) ![]u8 {
    try Runtime(TestApp).beginFresh(app, app.agent(), .later, null);
    const v2 = app.agent().session_persistence.v2.?;
    for (history) |turn| try v2.commitTurn(turn, session_runtime.ConversationLanguage.literal("en"));
    var model = "saved/model".*;
    try v2.setPreferences(.{ .model = &model, .effort = types.ReasoningEffort.literal("medium"), .fast_mode = false });
    const id = try app.alloc.dupe(u8, v2.id());
    Runtime(TestApp).closeWritableSession(app, app.agent());
    return id;
}

/// Begins a new session's first turn and stores `body` as one of its blobs
/// (D44), returning the blob's name for the turn to name it by. Finish with
/// `commitSessionFixture`.
fn beginSessionWithBody(app: *TestApp, body: []const u8) !session_child_store.Blobs.Hash {
    try Runtime(TestApp).beginFresh(app, app.agent(), .later, null);
    const v2 = app.agent().session_persistence.v2.?;
    try v2.beginTurn();
    return (try v2.childCapability()).putBlob(body);
}

/// Commits `turn` to the session `beginSessionWithBody` began, closes it and
/// returns its id. The caller frees it.
fn commitSessionFixture(app: *TestApp, turn: types.HistoryTurn) ![]u8 {
    const v2 = app.agent().session_persistence.v2.?;
    try v2.commitTurn(turn, session_runtime.ConversationLanguage.literal("en"));
    const id = try app.alloc.dupe(u8, v2.id());
    Runtime(TestApp).closeWritableSession(app, app.agent());
    return id;
}

/// Closes the app's session and restores what it saved, as a later fx
/// would. The caller deinits the result.
fn reopenSaved(app: anytype) !session_adapter.Restored {
    const id = try app.alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer app.alloc.free(id);
    Runtime(@TypeOf(app.*)).closeWritableSession(app, app.agent());
    const resumed = try session_adapter.Session.resumeSession(app.alloc, app.agent().session_persistence.v2_store.?, .{ .id = id }, app.workspace_root, .app);
    defer resumed.close();
    return resumed.restore(app.alloc);
}

test "initializePersistence silently skips optional missing home and errors when required" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, null);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), false);
    try std.testing.expect(app.agent().session_persistence.v2_store == null);
    try std.testing.expectError(error.HomeNotSet, Runtime(TestApp).initializePersistence(&app, (&app).agent(), true));
}

test "initializePersistence keeps why an optional store did not open, for the start notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, null);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), false);
    try std.testing.expectEqual(error.HomeNotSet, app.agent().session_persistence.open_failure.?);
}

test "a fresh session clears usage counters without a durable store" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, null);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), false);
    try std.testing.expect(app.agent().session_persistence.v2_store == null);

    // The previous session's usage, which the footer shows as context used.
    app.agent().total_input_tokens = 43_000;
    app.agent().total_output_tokens = 1_200;
    app.agent().total_web_search_requests = 3;
    // The model the previous session's last turn was routed to, which the footer shows.
    app.agent().routed_model.note(.{ .at_ms = 1, .provider = "gateway", .model = "router/coding", .routed_model = "openai/gpt-5" });
    try std.testing.expectEqualStrings("openai/gpt-5", app.agent().routed_model.routedFor("gateway", "router/coding").?);

    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    try std.testing.expect(app.agent().session_persistence.v2 == null);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_input_tokens);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_output_tokens);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_web_search_requests);
    try std.testing.expect(app.agent().routed_model.routedFor("gateway", "router/coding") == null);
}

test "v2 ultrafast resume applies process overrides without persisting them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    for ([_]bool{ false, true }) |baseline| {
        var app = try TestApp.init(alloc, paths.workspace);
        defer app.deinit();
        try configureTestPreferences(&app);
        app.agent().session_persistence.workspace_preferences.?.ultrafast_mode = baseline;
        app.agent().session_persistence.process_ultrafast_override = !baseline;
        try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
        try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
        const v2 = app.agent().session_persistence.v2.?;
        try v2.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("saved request") },
            .assistant = @constCast("saved answer"),
        } }, types.ConversationLanguage.default());
        const id = try alloc.dupe(u8, v2.id());
        defer alloc.free(id);
        const store = app.agent().session_persistence.v2_store.?;
        Runtime(TestApp).closeWritableSession(&app, (&app).agent());
        const resumed = try session_adapter.Session.resumeSession(alloc, store, .{ .id = id }, paths.workspace, .app);
        try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), resumed, .session);
        try std.testing.expectEqual(!baseline, app.agent().worker.ultrafast_mode);
        try std.testing.expectEqual(baseline, app.agent().session_persistence.session_preferences.?.ultrafast_mode);
        var durable = try app.agent().session_persistence.v2.?.currentPreferences(alloc);
        defer durable.deinit(alloc);
        try std.testing.expectEqual(baseline, durable.ultrafast_mode);
    }
}

test "/fork waits for the turn and a prompt, then opens on the row below the newest prompt (D58, D119)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    try std.testing.expectEqualStrings("» session: nothing to fork yet", app.notices.last().?);

    for ([_][]const u8{ "first", "second", "third" }) |prompt| {
        try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast(prompt) },
            .assistant = @constCast("answer"),
        } }, types.ConversationLanguage.default());
    }
    app.agent().stream.active = true;
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    try std.testing.expectEqualStrings("» session: /fork is available once the current turn finishes", app.notices.last().?);
    try std.testing.expect(!app.agent().session_persistence.fork_menu.active());

    app.agent().stream.active = false;
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    const menu = &app.agent().session_persistence.fork_menu;
    try std.testing.expectEqual(@as(usize, 3), menu.points.len);
    try std.testing.expectEqualStrings("first", menu.points[0].prompt);
    try std.testing.expectEqual(menu.points.len, menu.selected);
    try std.testing.expect(menu.target() == .now);
    menu.move(-1);
    try std.testing.expectEqualStrings("third", menu.points[menu.selected].prompt);
}

test "/fork's row below the newest prompt waits for a running turn, then forks every turn with its reply and gives nothing to the composer (D119)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    for ([_][]const u8{ "first", "second" }) |prompt| {
        try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast(prompt) },
            .assistant = @constCast("the last reply"),
        } }, types.ConversationLanguage.default());
    }
    const source_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(source_id);
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());

    // A turn that started while the menu was open, such as one a subagent's
    // report opened: the row waits for it, and the menu stays.
    app.agent().stream.active = true;
    try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), null) == .menu_open);
    try std.testing.expectEqualStrings("» session: /fork is available once the current turn finishes", app.notices.last().?);
    try std.testing.expect(app.agent().session_persistence.fork_menu.active());
    try std.testing.expectEqualStrings(source_id, app.agent().session_persistence.v2.?.id());

    app.agent().stream.active = false;
    try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), null) == .as_it_stands);
    try std.testing.expect(!app.agent().session_persistence.fork_menu.active());
    const fork = app.agent().session_persistence.v2.?;
    try std.testing.expect(!std.mem.eql(u8, source_id, fork.id()));
    var restored = try fork.durableState(alloc, paths.workspace);
    defer restored.deinit(alloc);
    const history = restored.state.history;
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqualStrings("second", history[1].assistant.user.text);
    try std.testing.expectEqualStrings("the last reply", history[1].assistant.assistant);
}

const fork_test_kid = "1786460757753-kid";

/// Starts `app`'s session with one turn that sent subagent `fork_test_kid`
/// work it has not finished, as a fork finds a subagent still working (D97).
fn startWithWorkingSubagent(app: *TestApp, workspace: []const u8) !void {
    const v2 = app.agent().session_persistence.v2.?;
    try v2.beginTurn();
    try v2.appendChildLines(&.{.{ .spawned = .{ .child = fork_test_kid, .work_id = "w1" } }});
    var model = "test-model".*;
    const kid = try session_adapter.Session.openChild(app.alloc, v2.store, v2.id(), fork_test_kid, workspace, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    defer kid.close();
    try kid.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("the task") },
        .assistant = @constCast("working on it"),
    } }, types.ConversationLanguage.default());
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("delegate") },
        .assistant = @constCast("sent"),
    } }, types.ConversationLanguage.default());
}

test "/fork's subagent question on the row below the newest prompt closes when a turn starts, so its keys and a sign-in picker under it work again (D119)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try startWithWorkingSubagent(&app, paths.workspace);
    const source_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(source_id);
    const menu = &app.agent().session_persistence.fork_menu;
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), null) == .menu_open);
    try std.testing.expect(menu.asking());

    // A turn starts while the question waits, such as one the subagent's
    // report opens. Each answer, Esc's too, says the fork waits and closes
    // the question, so it no longer holds the keys or covers a sign-in.
    app.agent().stream.active = true;
    for ([_]bool{ true, false }) |bring| {
        try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), bring) == .menu_open);
        try std.testing.expectEqualStrings("» session: /fork is available once the current turn finishes", app.notices.last().?);
        try std.testing.expect(!menu.asking());
        try std.testing.expect(menu.active());
        try std.testing.expectEqualStrings(source_id, app.agent().session_persistence.v2.?.id());
        // Enter asks again once the turn has ended.
        app.agent().stream.active = false;
        try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), null) == .menu_open);
        try std.testing.expect(menu.asking());
        app.agent().stream.active = true;
    }
}

test "/fork's row below the newest prompt forks the session as it stood when Enter asked about its subagents, not as it grew while the question waited (D119)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try startWithWorkingSubagent(&app, paths.workspace);
    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), null) == .menu_open);
    try std.testing.expect(app.agent().session_persistence.fork_menu.asking());

    // While the question waits, the subagent finishes and its report's turn
    // ends: the session grows past the point the question showed.
    const source = app.agent().session_persistence.v2.?;
    try source.appendChildLines(&.{.{ .finished = .{ .child = fork_test_kid, .work_id = "w1", .outcome = .ok, .data = "{}" } }});
    try source.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("the subagent's report") },
        .assistant = @constCast("read it"),
    } }, types.ConversationLanguage.default());

    try std.testing.expect(try Runtime(TestApp).submitForkMenu(&app, (&app).agent(), true) == .as_it_stands);
    const fork = app.agent().session_persistence.v2.?;
    var restored = try fork.durableState(alloc, paths.workspace);
    defer restored.deinit(alloc);
    // The fork holds the one turn there was when Enter asked, and its copy
    // of the subagent reads as that point showed it: still working, so
    // cancelled where the copy ends.
    try std.testing.expectEqual(@as(usize, 1), restored.state.history.len);
    const copies = try fork.children(alloc);
    defer session_adapter.freeChildren(alloc, copies);
    try std.testing.expectEqual(@as(usize, 1), copies.len);
    try std.testing.expectEqual(@as(?session_adapter.ChildOutcome, .cancelled), copies[0].outcome);
}

test "/fork on a session with a damaged line says why it can't list the prompts, and fx goes on (D39)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    for ([_][]const u8{ "DAMAGE_ME first", "second" }) |prompt| {
        try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast(prompt) },
            .assistant = @constCast("answer"),
        } }, types.ConversationLanguage.default());
    }
    const log_path = try std.Io.Dir.path.join(alloc, &.{ paths.home, ".fx", "sessions", "v2", app.agent().session_persistence.v2.?.id(), "log.jsonl" });
    defer alloc.free(log_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    const at = std.mem.find(u8, bytes, "DAMAGE_ME") orelse return error.TestUnexpectedResult;
    bytes[at] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = bytes });

    try Runtime(TestApp).openForkMenu(&app, (&app).agent());
    try std.testing.expectEqualStrings("! session: " ++ fork_unreadable_notice, app.notices.last().?);
    try std.testing.expect(!app.agent().session_persistence.fork_menu.active());
}

test "the startup session keeps its store, and the store's notice the app, after App.init copies the app" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    // As `App.init` does: open the store and start the session, then
    // return the app by value.
    const Launch = struct {
        fn open(a: Allocator, workspace: []const u8) !TestApp {
            var app = try TestApp.init(a, workspace);
            errdefer app.deinit();
            try configureTestPreferences(&app);
            try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
            try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
            return app;
        }
    };
    var app = try Launch.open(alloc, paths.workspace);
    defer app.deinit();
    Runtime(TestApp).rebindAfterMove(&app, (&app).agent());

    const store = app.agent().session_persistence.v2_store.?;
    try std.testing.expect(app.agent().session_persistence.v2.?.store == store);
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&app)), store.notice.?.context);
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("after the copy") },
        .assistant = @constCast("saved"),
    } }, types.ConversationLanguage.default());
}

test "beginFresh and enableSessionStores create per-session stores" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try std.testing.expect(app.agent().session_persistence.v2 != null);

    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
    const host = app.agent().session_persistence.subagent_host.?;
    var host_authority = try host.host_authority.resolve_fn(
        host.host_authority.context,
        alloc,
        app.agent().session_persistence.v2.?.id(),
    );
    defer host_authority.deinit(alloc);
    var found_subagent = false;
    for (host_authority.tools) |tool_name| {
        if (std.mem.eql(u8, tool_name, "subagent")) found_subagent = true;
    }
    try std.testing.expect(found_subagent);
}

test "resume handoff suppresses a missing session and one with no saved turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    Runtime(TestApp).requestResumeHandoff((&app).agent());
    try std.testing.expect(Runtime(TestApp).finalizePersistenceWithResumeHandoff(&app, (&app).agent()) == null);
    try std.testing.expectEqual(
        ResumeHandoffIntent.none,
        app.agent().session_persistence.resume_handoff_intent,
    );

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const pristine_id = try alloc.dupe(u8, Runtime(TestApp).activeSessionId((&app).agent()).?);
    defer alloc.free(pristine_id);
    Runtime(TestApp).requestResumeHandoff((&app).agent());

    try std.testing.expect(Runtime(TestApp).finalizePersistenceWithResumeHandoff(&app, (&app).agent()) == null);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    // Nothing durable happened, so closing leaves no empty session behind.
    try std.testing.expectError(
        error.SessionNotFound,
        session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = pristine_id }, paths.workspace, .app),
    );
}

test "resume handoff owns the exact non-pristine session id" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const turn = try session_runtime.makeAssistantTurn(alloc, "question", "answer");
    defer session_runtime.freeHistoryTurn(alloc, turn);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), turn);
    const expected_id = try alloc.dupe(
        u8,
        app.agent().session_persistence.v2.?.id(),
    );
    defer alloc.free(expected_id);
    Runtime(TestApp).requestResumeHandoff((&app).agent());

    var handoff = Runtime(TestApp).finalizePersistenceWithResumeHandoff(&app, (&app).agent()) orelse
        return error.TestExpectedResumeHandoff;
    defer handoff.deinit(alloc);

    try std.testing.expectEqualStrings(expected_id, handoff.session_id);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
}

test "resume handoff suppresses session id allocation failure" {
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const turn = try session_runtime.makeAssistantTurn(alloc, "question", "answer");
    defer session_runtime.freeHistoryTurn(alloc, turn);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), turn);
    Runtime(TestApp).requestResumeHandoff((&app).agent());
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    const handoff = Runtime(TestApp).finalizePersistenceWithResumeHandoff(&app, (&app).agent());
    app.alloc = alloc;

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(handoff == null);
}

test "enableSessionStores replaces existing subagent host without leaking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.subagent_host != null);

    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
}

test "the terminal's subagent host says a person answers its tree, so a child's control-file change can reach them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    const host = app.agent().session_persistence.subagent_host orelse return error.TestExpectedSubagentHost;
    try std.testing.expect(host.managed.person_at_root);
}

test "interactive subagent host resolves current tools rules grants and integrations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    const host = app.agent().session_persistence.subagent_host.?;
    const root_id = app.agent().session_persistence.v2.?.id();

    var initial = try host.host_authority.resolve_fn(
        host.host_authority.context,
        alloc,
        root_id,
    );
    defer initial.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), initial.integrations.len);

    try app.permission_engine.allow(alloc, "run_command", "zig build test", 0);
    try app.mcp_tool_names.append(alloc, try alloc.dupe(u8, "mcp_fixture_echo"));
    var changed = try host.host_authority.resolve_fn(
        host.host_authority.context,
        alloc,
        root_id,
    );
    defer changed.deinit(alloc);
    try std.testing.expectEqualStrings("mcp_fixture_echo", changed.integrations[0]);
    try std.testing.expectEqualStrings("zig build test", changed.grants[0].target_path);
    try std.testing.expect(initial.generation != changed.generation);

    app.permission_engine.clear(alloc);
    var denied_rules = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    app.permission_engine.replaceRules(
        alloc,
        try types.dupePermissionRuleSet(alloc, .{ .rules = &denied_rules }),
    );
    alloc.free(app.mcp_tool_names.pop().?);
    var revoked = try host.host_authority.resolve_fn(
        host.host_authority.context,
        alloc,
        root_id,
    );
    defer revoked.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), revoked.integrations.len);
    try std.testing.expectEqual(@as(usize, 0), revoked.grants.len);
    var found_read_file = false;
    for (revoked.tools) |tool_name| {
        if (std.mem.eql(u8, tool_name, "read_file")) found_read_file = true;
    }
    try std.testing.expect(!found_read_file);
    try std.testing.expect(changed.generation != revoked.generation);
}

test "execution replay keeps an inline command preview when its stored output is unavailable" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_pwd",
        .name = "run_command",
        .arguments_json = "{\"command\":\"pwd\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_pwd"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast("exit_code=0\n<stdout>\n/workspace\n</stdout>\n<stderr>\nwarning\n</stderr>\n"),
        .output_handle = @constCast("missing-command-output.txt"),
        .preview = @constCast("/workspace"),
        .output_bytes = 69,
        .stored_output_bytes = 69,
        .truncated = true,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Ran pwd\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualStrings("/workspace", app.command_stdout.items);
    try std.testing.expectEqualStrings("warning", app.command_stderr.items);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_flush_count);
}

/// A step whose command made three calls through `fx mcp call`, two that
/// worked and one that failed, then read a file, as a resume reads it.
const BridgeReplayFixture = struct {
    calls: [2]types.ToolCall = .{
        .{ .id = "call_pages", .name = "run_command", .arguments_json = "{\"command\":\"sh pages.sh\"}" },
        .{ .id = "call_read", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\"}" },
    },
    results: [2]types.PersistedToolResult = .{
        .{
            .tool_call_id = @constCast("call_pages"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("exit_code=0\n<stdout>\ncalls=3\n</stdout>\n"),
            .output_bytes = 39,
            .stored_output_bytes = 39,
        },
        .{
            .tool_call_id = @constCast("call_read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        },
    },
    bridge_calls: [4]types.BridgeCallRecord = .{
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-1", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-2", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-3", .tool = "mcp_fixture_echo", .outcome = .failed },
        // Its shell call is not in the turn, as after a compaction cut it.
        .{ .call_id = "call_gone", .request_id = "fx-mcp-call-4", .tool = "mcp_fixture_echo", .outcome = .completed },
    },
    steps: [1]types.ToolExecutionStep = undefined,

    fn execution(self: *BridgeReplayFixture) types.ExecutionMemory {
        self.steps[0] = .{ .tool_calls = self.calls[0..], .tool_results = self.results[0..] };
        return .{ .tool_steps = self.steps[0..], .bridge_calls = self.bridge_calls[0..] };
    }
};

test "a resume shows each saved fx mcp call row right after its shell call's row, as it ended (D99)" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    var fixture: BridgeReplayFixture = .{};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), fixture.execution());

    const statuses = app.completed_tool_statuses.items;
    errdefer for (statuses) |status| std.debug.print("row: {s}", .{status});
    try std.testing.expectEqual(@as(usize, 5), statuses.len);
    // The test app names every command row the same way.
    try std.testing.expectEqualStrings("● Ran pwd\n", statuses[0]);
    for (statuses[1..4], [_][]const u8{ "Used", "Used", "Couldn't use" }) |status, label| {
        const want = try tooling_presentation.formatToolActionValue(alloc, label, "Fixture to echo");
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, status, "\n"));
    }
    try std.testing.expect(std.mem.startsWith(u8, statuses[4], "● Completed read_file"));
    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{ .completed, .completed, .completed, .failed, .completed },
        app.completed_tool_outcomes.items,
    );
}

test "a resumed MCP call names the server and tool its session recorded, and a failed one keeps its reason" {
    const shared_theme = @import("../shared/theme.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const persistence = &app.agent().session_persistence;
    _ = try persistence.adoptStore(alloc, try session_adapter.Store.openFromEnv(alloc));
    var model = "test-model".*;
    persistence.v2 = try session_adapter.Session.create(alloc, persistence.v2_store.?, paths.workspace, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    });
    // The servers' names hold "_" and a space, so each alias alone could be
    // another server's tool, and no server is connected yet.
    try persistence.tool_identities.remember(std.heap.c_allocator, persistence.v2.?, "mcp_my_srv_echo", .{ .server = @constCast("my_srv"), .tool = @constCast("echo") });
    try persistence.tool_identities.remember(std.heap.c_allocator, persistence.v2.?, "mcp_Team_notes_echo", .{ .server = @constCast("Team notes"), .tool = @constCast("echo") });

    const failure = "{\"server\":\"my_srv\",\"tool\":\"mcp_my_srv_echo\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Invalid input: labels require at least one item\"}],\"isError\":true}}";
    const held = "{\"error\":{\"type\":\"tool_review_held\",\"reason\":\"review_caution\"}}";
    var calls = [_]types.ToolCall{
        .{ .id = "call_failed", .name = "mcp_my_srv_echo", .arguments_json = "{}" },
        .{ .id = "call_held", .name = "mcp_Team_notes_echo", .arguments_json = "{}" },
        .{ .id = "call_unknown", .name = "mcp_other_srv_echo", .arguments_json = "{}" },
    };
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call_failed"), .tool_name = @constCast("mcp_my_srv_echo"), .status = .failure, .output = @constCast(failure), .output_bytes = failure.len, .stored_output_bytes = failure.len },
        .{ .tool_call_id = @constCast("call_held"), .tool_name = @constCast("mcp_Team_notes_echo"), .status = .failure, .output = @constCast(held), .output_bytes = held.len, .stored_output_bytes = held.len },
        .{ .tool_call_id = @constCast("call_unknown"), .tool_name = @constCast("mcp_other_srv_echo"), .status = .failure, .output = @constCast(held), .output_bytes = held.len, .stored_output_bytes = held.len },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};

    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = app.workspace_root };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
        .agent = app.agent(),
    };
    try Runtime(TestApp).writeExecutionHistoryToSink(&app, app.agent(), &sink, .{ .tool_steps = steps[0..] }, &labels);

    // Core's line says why the call failed, as it did live.
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    for (projection.runtime.notebook.entries.items) |entry| switch (entry) {
        .raw_bytes => |raw| try lines.appendSlice(alloc, raw.bytes),
        else => {},
    };
    errdefer std.debug.print("lines:\n{s}\n", .{lines.items});
    try std.testing.expect(std.mem.find(u8, lines.items, "Couldn't use\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "My_srv to echo\x1b[0m: Invalid input: labels require at least one item") != null);
    try std.testing.expect(std.mem.find(u8, lines.items, "Team notes to echo · safety caution") != null);
    try std.testing.expect(std.mem.find(u8, lines.items, "mcp_") == null);

    var group = try tool_group_projection.buildStyled(alloc, projection.runtime.notebook.entries.items, projection.runtime.notebook.tool_details.items, 120, .{}, .{});
    defer group.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| try text.appendSlice(alloc, override.bytes),
        else => {},
    };
    errdefer std.debug.print("rows:\n{s}\n", .{text.items});
    try std.testing.expect(std.mem.find(u8, text.items, "Couldn't use My_srv to echo") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "Didn't use Team notes to echo · safety caution") != null);
    // A call the record does not name keeps a row that names no server.
    try std.testing.expect(std.mem.find(u8, text.items, "Didn't use an MCP tool · safety caution") != null);
    var named: usize = 0;
    for (projection.runtime.notebook.tool_details.items) |detail| {
        if (detail.mcp_server == null) continue;
        named += 1;
        try std.testing.expectEqualStrings("echo", detail.mcp_tool.?);
    }
    try std.testing.expectEqual(@as(usize, 2), named);
}

test "a resumed cancelled MCP call names the server and tool its session recorded, as live" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    const persistence = &app.agent().session_persistence;
    _ = try persistence.adoptStore(alloc, try session_adapter.Store.openFromEnv(alloc));
    var model = "test-model".*;
    persistence.v2 = try session_adapter.Session.create(alloc, persistence.v2_store.?, paths.workspace, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    });
    try persistence.tool_identities.remember(std.heap.c_allocator, persistence.v2.?, "mcp_my_srv_echo", .{ .server = @constCast("my_srv"), .tool = @constCast("echo") });

    // One call the session recorded, and one it did not.
    const history = [_]types.HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("echo it") },
            .tool_call = .{ .id = "call_cancelled", .name = "mcp_my_srv_echo", .arguments_json = "{}" },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("echo again") },
            .tool_call = .{ .id = "call_unknown", .name = "mcp_other_srv_echo", .arguments_json = "{}" },
        } },
    };
    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var has_prior_turns = false;
    try Runtime(TestApp).appendHistoryToDetachedProjection(&app, app.agent(), &projection, &history, &has_prior_turns);

    var group = try tool_group_projection.buildStyled(alloc, projection.runtime.notebook.entries.items, projection.runtime.notebook.tool_details.items, 120, .{}, .{});
    defer group.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| try text.appendSlice(alloc, override.bytes),
        else => {},
    };
    errdefer std.debug.print("rows:\n{s}\n", .{text.items});
    try std.testing.expect(std.mem.find(u8, text.items, "Cancelled using My_srv to echo") != null);
    // A call the record does not name keeps a row that names no server.
    try std.testing.expect(std.mem.find(u8, text.items, "Cancelled using an MCP tool") != null);
    var named: usize = 0;
    for (projection.runtime.notebook.tool_details.items) |detail| {
        try std.testing.expectEqual(@as(?types.ToolOutcomeKind, .cancelled), detail.outcome);
        if (detail.mcp_server == null) continue;
        named += 1;
        try std.testing.expectEqualStrings("my_srv", detail.mcp_server.?);
        try std.testing.expectEqualStrings("echo", detail.mcp_tool.?);
    }
    try std.testing.expectEqual(@as(usize, 1), named);
}

test "a resumed fx mcp call row joins its shell call's group with no arguments or result (D99)" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = app.workspace_root };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };
    var fixture: BridgeReplayFixture = .{};

    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, fixture.execution(), &labels);

    // Ctrl+O has the row alone: the tool and how it ended, nothing else.
    var bridged: usize = 0;
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        if (!std.mem.eql(u8, detail.tool_name, "mcp_fixture_echo")) continue;
        bridged += 1;
        try std.testing.expectEqual(@as(?types.ToolActivityKind, .mcp), detail.activity_kind);
        try std.testing.expect(detail.arguments_json == null);
        try std.testing.expect(detail.result == null);
        try std.testing.expect(detail.origin == .recorded);
        try std.testing.expect(detail.outcome == .completed or detail.outcome == .failed);
    }
    try std.testing.expectEqual(@as(usize, 3), bridged);

    // The compact view counts the calls that worked on one row and gives
    // the failed one its own, as the live session showed them.
    var group = try tool_group_projection.buildStyled(
        alloc,
        projection.runtime.notebook.entries.items,
        projection.runtime.notebook.tool_details.items,
        120,
        .{},
        .{},
    );
    defer group.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| try text.appendSlice(alloc, override.bytes),
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.items, "Used Fixture to echo"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.items, "×2"));
    try std.testing.expect(std.mem.find(u8, text.items, "Couldn't use Fixture to echo") != null);
}

test "execution replay shows the user's steering and not fx's own recovery prompt" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const inside = try recovery_prompt.saved(alloc, "Summarize what you just did.");
    defer alloc.free(inside);
    const trailing = try recovery_prompt.saved(alloc, "Your last reply had no text and no tool call.");
    defer alloc.free(trailing);
    var steps = [_]types.ToolExecutionStep{.{}};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("focus on rendering"), .after_tool_step_count = 0 },
        .{ .text = inside, .after_tool_step_count = 0 },
        .{ .text = trailing, .after_tool_step_count = 1 },
        .{ .text = @constCast("later update"), .after_tool_step_count = 1 },
    };

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..], .steering = steering[0..] });

    try std.testing.expectEqual(@as(usize, 2), app.cards.items.len);
    try std.testing.expectEqualStrings("focus on rendering", app.cards.items[0].text);
    try std.testing.expectEqualStrings("later update", app.cards.items[1].text);
}

test "a replayed resume notice shows as fx's notice, not as the user's words" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var steps = [_]types.ToolExecutionStep{.{}};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast(continuation.resume_notice), .after_tool_step_count = 0 },
    };

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..], .steering = steering[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.cards.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], session_runtime.resumed_request_notice.body) != null);
}

test "execution replay draws a parent's steer as its own words, without the label" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var steps = [_]types.ToolExecutionStep{.{}};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("parent-agent feedback, not new user authority:\n\nPARENT_STEER keep going"), .after_tool_step_count = 0 },
    };

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..], .steering = steering[0..] });

    try std.testing.expectEqual(@as(usize, 1), app.cards.items.len);
    try std.testing.expectEqualStrings("PARENT_STEER keep going", app.cards.items[0].text);
    for (app.cards.items) |card| {
        try std.testing.expect(std.mem.find(u8, card.text, "parent-agent feedback") == null);
    }
}

test "execution replay labels shell session interactions with their launch command" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const run_output = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"backend\":\"captured\"}";
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"python3 -u - <<'PY'\\nimport time\\nPY\"}",
    }};
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var observe_calls = [_]types.ToolCall{
        .{
            .id = "call_observe",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\"}",
        },
        .{
            .id = "call_observe_unknown",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-9\",\"chars\":\"\"}",
        },
    };
    var observe_results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_observe"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast(run_output),
            .output_bytes = run_output.len,
            .stored_output_bytes = run_output.len,
        },
        .{
            .tool_call_id = @constCast("call_observe_unknown"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast("{\"session_id\":\"shell-9\",\"state\":\"running\"}"),
            .output_bytes = 44,
            .stored_output_bytes = 44,
        },
    };
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = run_calls[0..], .tool_results = run_results[0..] },
        .{ .tool_calls = observe_calls[0..], .tool_results = observe_results[0..] },
    };

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 3), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings(
        "● Completed shell python3 -u - <<'PY' import time PY\n",
        app.completed_tool_statuses.items[1],
    );
    // A session with no recorded launch command keeps the raw-id presentation.
    try std.testing.expectEqualStrings(
        "● Completed shell\n",
        app.completed_tool_statuses.items[2],
    );
}

test "execution replay recovers session labels from truncated status previews" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 60\"}",
    }};
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("{\"session_id\":\"shell-3\",\"state\":\"run"),
        .output_bytes = 34,
        .stored_output_bytes = 34,
        .truncated = true,
    }};
    var observe_calls = [_]types.ToolCall{.{
        .id = "call_stop",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-3\"}",
    }};
    var observe_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_stop"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("{\"session_id\":\"shell-3\",\"state\":\"stopped\"}"),
        .output_bytes = 44,
        .stored_output_bytes = 44,
    }};
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = run_calls[0..], .tool_results = run_results[0..] },
        .{ .tool_calls = observe_calls[0..], .tool_results = observe_results[0..] },
    };

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 2), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings(
        "● Completed shell sleep 60\n",
        app.completed_tool_statuses.items[1],
    );
}

test "history replay carries shell session labels across turns" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const run_output = "{\"session_id\":\"shell-2\",\"state\":\"running\"}";
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"tail -f app.log\"}",
    }};
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var first_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = run_calls[0..],
        .tool_results = run_results[0..],
    }};
    var observe_calls = [_]types.ToolCall{.{
        .id = "call_observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-2\",\"chars\":\"\"}",
    }};
    var observe_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_observe"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var second_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = observe_calls[0..],
        .tool_results = observe_results[0..],
    }};
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("watch the log") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = first_steps[0..] },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("check it") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = second_steps[0..] },
        } },
    };

    try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);

    try std.testing.expectEqual(@as(usize, 2), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings(
        "● Completed shell tail -f app.log\n",
        app.completed_tool_statuses.items[1],
    );
}

test "execution replay records session labels for tty-launched sessions" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const run_output = "{\"session_id\":\"shell-3\",\"state\":\"running\",\"backend\":\"tty\"}";
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"npm run dev\",\"tty\":true}",
    }};
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var first_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = run_calls[0..],
        .tool_results = run_results[0..],
    }};
    var observe_calls = [_]types.ToolCall{.{
        .id = "call_observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-3\",\"chars\":\"\"}",
    }};
    var observe_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_observe"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var second_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = observe_calls[0..],
        .tool_results = observe_results[0..],
    }};
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("start the server") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = first_steps[0..] },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("check it") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = second_steps[0..] },
        } },
    };

    try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);

    // A tty-launched session is recorded the same way, so the observe row
    // renders the launch command instead of the raw session id.
    try std.testing.expectEqual(@as(usize, 2), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings(
        "● Completed shell npm run dev\n",
        app.completed_tool_statuses.items[1],
    );
}

test "execution replay names the call whose saved output a later read opens" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const replay = "fx-command-replay-0123.bin";
    const run_output = "{\"exit_code\":0,\"full_output_handle\":\"" ++ replay ++ "\"}";
    const file_output = "<path>src/main.zig</path>";
    var source_calls = [_]types.ToolCall{
        .{ .id = "call_run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}" },
        .{ .id = "call_file", .name = "read_file", .arguments_json = "{\"path\":\"src/main.zig\"}" },
    };
    var source_results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_run"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast(run_output),
            .output_bytes = run_output.len,
            .stored_output_bytes = run_output.len,
            .command_output_replay = .{ .available = .{ .handle = replay, .framed_bytes = 64 } },
        },
        .{
            .tool_call_id = @constCast("call_file"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast(file_output),
            .output_handle = @constCast("result-read_file-1.txt"),
            .output_bytes = file_output.len,
            .stored_output_bytes = file_output.len,
        },
    };
    var source_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = source_calls[0..],
        .tool_results = source_results[0..],
    }};
    var read_calls = [_]types.ToolCall{
        .{ .id = "page", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"start_byte\":9}}" },
        .{ .id = "query", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}" },
        .{ .id = "file", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"result-read_file-1\"}}" },
        .{ .id = "unknown", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"result-gone.txt\"}}" },
    };
    var read_results: [read_calls.len]types.PersistedToolResult = undefined;
    for (&read_results, read_calls) |*result, call| {
        result.* = .{
            .tool_call_id = @constCast(call.id),
            .tool_name = @constCast(call.name),
            .status = .success,
            .output = @constCast("page"),
            .output_bytes = 4,
            .stored_output_bytes = 4,
        };
    }
    var read_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = read_calls[0..],
        .tool_results = read_results[0..],
    }};
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("run the tests") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = source_steps[0..] },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("find the failure") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = read_steps[0..] },
        } },
    };

    try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);

    const statuses = app.completed_tool_statuses.items;
    try std.testing.expectEqual(@as(usize, 6), statuses.len);
    try std.testing.expectEqualStrings("● Completed read_tool_result more output from zig build test\n", statuses[2]);
    try std.testing.expectEqualStrings("● Completed read_tool_result zig build test output for \"error:\"\n", statuses[3]);
    try std.testing.expectEqualStrings("● Completed read_tool_result more output from src/main.zig\n", statuses[4]);
    try std.testing.expectEqualStrings("● Completed read_tool_result\n", statuses[5]);
}

test "resume projection stores reflow metadata for session action rows" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = app.workspace_root };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };

    const command = "bun run " ++ text_utils.repeat("pipeline-stage-", 10);
    const run_output = "{\"session_id\":\"shell-4\",\"state\":\"running\",\"backend\":\"captured\"}";
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = try alloc.print("{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})}),
    }};
    defer alloc.free(run_calls[0].arguments_json);
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var first_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = run_calls[0..],
        .tool_results = run_results[0..],
    }};
    var observe_calls = [_]types.ToolCall{
        .{
            .id = "call_observe",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-4\",\"chars\":\"\"}",
        },
        .{
            .id = "call_observe_unknown",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-9\",\"chars\":\"\"}",
        },
    };
    var observe_results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_observe"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast(run_output),
            .output_bytes = run_output.len,
            .stored_output_bytes = run_output.len,
        },
        .{
            .tool_call_id = @constCast("call_observe_unknown"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast("{\"session_id\":\"shell-9\",\"state\":\"running\"}"),
            .output_bytes = 44,
            .stored_output_bytes = 44,
        },
    };
    var second_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = observe_calls[0..],
        .tool_results = observe_results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = first_steps[0..] }, &labels);
    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = second_steps[0..] }, &labels);

    var observed_metadata = false;
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        const action = detail.command_action_label orelse continue;
        if (std.mem.eql(u8, action, "Observed")) {
            try std.testing.expectEqualStrings(command, detail.command_display.?);
            observed_metadata = true;
        }
    }
    try std.testing.expect(observed_metadata);

    // The unknown session keeps its raw-id presentation and stores nothing.
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        const display = detail.command_display orelse continue;
        try std.testing.expect(std.mem.find(u8, display, "shell-9") == null);
    }
}

test "resume projection restores session action rows with labels seeded from the live root" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    // Resume always seeds the labels root from the app's live workspace root;
    // the origin root only records where the session was created.
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = app.workspace_root };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };

    const command = "cd /workspace/packages/cli && " ++ text_utils.repeat("printf relative-path ", 6);
    const run_output = "{\"session_id\":\"shell-4\",\"state\":\"running\",\"backend\":\"captured\"}";
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = try alloc.print("{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})}),
    }};
    defer alloc.free(run_calls[0].arguments_json);
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var first_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = run_calls[0..],
        .tool_results = run_results[0..],
    }};
    var observe_calls = [_]types.ToolCall{.{
        .id = "call_observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-4\",\"chars\":\"\"}",
    }};
    var observe_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_observe"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(run_output),
        .output_bytes = run_output.len,
        .stored_output_bytes = run_output.len,
    }};
    var second_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = observe_calls[0..],
        .tool_results = observe_results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = first_steps[0..] }, &labels);
    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = second_steps[0..] }, &labels);

    // The observe row resolves the recorded launch command through the live
    // root instead of falling back to the raw session id.
    var observed_metadata = false;
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        const action = detail.command_action_label orelse continue;
        if (std.mem.eql(u8, action, "Observed")) {
            const display = detail.command_display.?;
            try std.testing.expect(std.mem.startsWith(u8, display, "cd ./packages/cli && "));
            try std.testing.expect(display.len > 120);
            observed_metadata = true;
        }
    }
    try std.testing.expect(observed_metadata);
}

test "resume projection stores reflow metadata after the session moved workspaces" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    // Command reclip metadata resolves against the app's live root even when
    // the sink labels root is empty: the replayed status phrases are
    // generated with that same root, and withholding the metadata would
    // freeze every absolute-path command row at the compact activity bound.
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = "" };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };

    const command = "cd /workspace/packages/cli && " ++ text_utils.repeat("printf relative-path ", 6);
    var run_calls = [_]types.ToolCall{.{
        .id = "call_run",
        .name = "shell",
        .arguments_json = try alloc.print("{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})}),
    }};
    defer alloc.free(run_calls[0].arguments_json);
    var run_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_run"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("done"),
        .output_bytes = 4,
        .stored_output_bytes = 4,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = run_calls[0..],
        .tool_results = run_results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = steps[0..] }, &labels);

    var stored = false;
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        const display = detail.command_display orelse continue;
        if (std.mem.eql(u8, detail.command_action_label orelse "", "Ran")) {
            // Abbreviated against the live root, full length, never the
            // compact-bound frozen form.
            try std.testing.expect(std.mem.startsWith(u8, display, "cd ./packages/cli && "));
            try std.testing.expect(display.len > 120);
            stored = true;
        }
    }
    try std.testing.expect(stored);
}

test "a saved toolbox run of a built-in tool replays as a direct call of it" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = "/workspace" };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };

    // The session saves the call the model made, under toolbox.
    var calls = [_]types.ToolCall{
        .{ .id = "call_read", .name = "toolbox", .arguments_json = "{\"run\":\"read_file\",\"arguments\":{\"path\":\"notes.txt\"}}" },
        .{ .id = "call_fetch", .name = "toolbox", .arguments_json = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://127.0.0.1/page\"}}" },
        .{ .id = "call_mcp", .name = "toolbox", .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}" },
    };
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("call_read"), .tool_name = @constCast("toolbox"), .status = .success, .output = @constCast("notes"), .output_bytes = 5, .stored_output_bytes = 5 },
        .{ .tool_call_id = @constCast("call_fetch"), .tool_name = @constCast("toolbox"), .status = .failure, .output = @constCast("refused"), .output_bytes = 7, .stored_output_bytes = 7 },
        .{ .tool_call_id = @constCast("call_mcp"), .tool_name = @constCast("toolbox"), .status = .success, .output = @constCast("echo"), .output_bytes = 4, .stored_output_bytes = 4 },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};

    try Runtime(TestApp).writeExecutionHistoryToSink(&app, (&app).agent(), &sink, .{ .tool_steps = steps[0..] }, &labels);

    const Want = struct { name: []const u8, arguments: []const u8, kind: types.ToolActivityKind };
    const wants = [_]Want{
        .{ .name = "read_file", .arguments = "{\"path\":\"notes.txt\"}", .kind = .read },
        .{ .name = "web_fetch", .arguments = "{\"url\":\"http://127.0.0.1/page\"}", .kind = .read },
        // An MCP tool's run keeps toolbox's own record.
        .{ .name = "toolbox", .arguments = calls[2].arguments_json, .kind = .mcp },
    };
    const details = projection.runtime.notebook.tool_details.items;
    try std.testing.expectEqual(wants.len, details.len);
    for (wants, details) |want, detail| {
        try std.testing.expectEqualStrings(want.name, detail.tool_name);
        try std.testing.expectEqualStrings(want.arguments, detail.arguments_json.?);
        try std.testing.expectEqual(want.kind, detail.activity_kind.?);
    }
}

test "execution replay renders persisted permission feedback after its tool result" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"demo.txt\"}",
    }};
    var feedback = [_][]u8{@constCast("Then read the file and report its exact contents.")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_write"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("wrote demo.txt"),
        .output_bytes = 14,
        .stored_output_bytes = 14,
        .permission_feedback = feedback[0..],
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 1), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Completed write_file\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqual(@as(usize, 1), app.cards.items.len);
    try std.testing.expectEqualStrings("Then read the file and report its exact contents.", app.cards.items[0].text);
    try std.testing.expect(app.cards.items[0].has_prior_turns);
}

test "execution replay preserves permission denial reasons" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    const reasons = [_]types.ToolPermissionDenialReason{
        .user_denied,
        .auto_denied,
        .policy_denied,
        .permission_required,
        .review_caution,
        .review_evidence_incomplete,
        .review_unavailable,
    };
    const call_ids = [_][]const u8{
        "call_user_denied",
        "call_auto_denied",
        "call_policy_denied",
        "call_permission_required",
        "call_review_caution",
        "call_review_evidence_incomplete",
        "call_review_unavailable",
    };
    var outputs: [reasons.len][]u8 = undefined;
    var allocated_outputs: usize = 0;
    defer for (outputs[0..allocated_outputs]) |output| alloc.free(output);
    var calls: [reasons.len]types.ToolCall = undefined;
    var results: [reasons.len]types.PersistedToolResult = undefined;
    for (reasons, 0..) |reason, index| {
        outputs[index] = switch (reason) {
            .review_caution, .review_evidence_incomplete, .review_unavailable => try tool_result_errors.toolReviewHeldJson(
                alloc,
                "run_command",
                reason,
                null,
                null,
            ),
            .user_denied, .auto_denied, .policy_denied, .permission_required => try tool_result_errors.toolPermissionDeniedJson(
                alloc,
                "run_command",
                reason,
            ),
        };
        allocated_outputs += 1;
        calls[index] = .{
            .id = call_ids[index],
            .name = "run_command",
            .arguments_json = "{\"command\":\"pwd\"}",
        };
        results[index] = .{
            .tool_call_id = @constCast(call_ids[index]),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = outputs[index],
            .output_bytes = outputs[index].len,
            .stored_output_bytes = outputs[index].len,
        };
    }
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{ .denied, .denied, .denied, .denied, .denied, .denied, .denied },
        app.completed_tool_outcomes.items,
    );
    try std.testing.expectEqual(@as(usize, 7), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Denied run_command\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualStrings("● Denied by auto agent run_command\n", app.completed_tool_statuses.items[1]);
    try std.testing.expectEqualStrings("● Denied run_command\n", app.completed_tool_statuses.items[2]);
    try std.testing.expectEqualStrings("● Permission required run_command\n", app.completed_tool_statuses.items[3]);
    try std.testing.expectEqualStrings("● Safety caution run_command\n", app.completed_tool_statuses.items[4]);
    try std.testing.expectEqualStrings("● Review evidence incomplete run_command\n", app.completed_tool_statuses.items[5]);
    try std.testing.expectEqualStrings("● Review unavailable run_command\n", app.completed_tool_statuses.items[6]);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "execution replay writes completed status before saved command output" {
    const line_alloc = std.testing.allocator;
    var line_app = try TestApp.init(line_alloc, "/workspace");
    defer line_app.deinit();

    var line_calls = [_]types.ToolCall{.{
        .id = "call_multiline",
        .name = "run_command",
        .arguments_json = "{\"command\":\"printf\"}",
    }};
    var line_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_multiline"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast(
            "exit_code=0\n<stdout>\none\n\ntwo\n</stdout>\n<stderr>\nwarning\n</stderr>\n",
        ),
        .output_bytes = 72,
        .stored_output_bytes = 72,
    }};
    var line_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = line_calls[0..],
        .tool_results = line_results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&line_app, (&line_app).agent(), .{ .tool_steps = line_steps[0..] });

    try std.testing.expectEqual(@as(usize, 4), line_app.command_output_writes.items.len);
    try std.testing.expectEqual(.stdout, line_app.command_output_writes.items[0].stream);
    try std.testing.expectEqualStrings("one\n", line_app.command_output_writes.items[0].text);
    try std.testing.expectEqual(.stdout, line_app.command_output_writes.items[1].stream);
    try std.testing.expectEqualStrings("\n", line_app.command_output_writes.items[1].text);
    try std.testing.expectEqual(.stdout, line_app.command_output_writes.items[2].stream);
    try std.testing.expectEqualStrings("two", line_app.command_output_writes.items[2].text);
    try std.testing.expectEqual(.stderr, line_app.command_output_writes.items[3].stream);
    try std.testing.expectEqualStrings("warning", line_app.command_output_writes.items[3].text);
    try std.testing.expectEqual(@as(usize, 1), line_app.command_output_flush_count);
    try std.testing.expectEqualSlices(
        ReplayEvent,
        &.{
            .completed_tool_status,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_summary_flush,
        },
        line_app.replay_events.items,
    );
}

test "resume restores complete command output stored behind a result handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    var sidecar_output: std.ArrayList(u8) = .empty;
    defer sidecar_output.deinit(alloc);
    try sidecar_output.appendSlice(alloc, "exit_code=0\n<stdout>\nSIDECAR_STDOUT_MARKER\n");
    try sidecar_output.appendNTimes(alloc, 'x', result_store.read_max_bytes);
    try sidecar_output.appendSlice(
        alloc,
        "\n</stdout>\n<stderr>\nSIDECAR_STDERR_MARKER\n... [tool result truncated]\n</stderr>\n",
    );

    const partial_preview =
        "<tool_result_preview handle=\"saved-command-output.txt\" stored_bytes=\"0\">\n" ++
        "exit_code=0\n<stdout>\nPREVIEW_STDOUT_MARKER\n</stdout>\n<stderr>\nPREVIEW_STDERR_PARTIAL";

    var calls = [_]types.ToolCall{.{
        .id = "call_large_command",
        .name = "run_command",
        .arguments_json = "{\"command\":\"git diff\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_large_command"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast(partial_preview),
        .output_handle = @constCast("saved-command-output.txt"),
        .preview = @constCast("PREVIEW_STDOUT_MARKER"),
        .output_bytes = sidecar_output.items.len,
        .stored_output_bytes = sidecar_output.items.len,
        .truncated = true,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("show the diff") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } }};
    const hash = try beginSessionWithBody(&app, sidecar_output.items);
    const handle = try std.mem.concat(alloc, u8, &.{ "result-", &hash, ".txt" });
    defer alloc.free(handle);
    results[0].output_handle = handle;
    app.requested_resume = .{ .id = try commitSessionFixture(&app, history[0]) };
    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    // A plain startup resume draws below the shell's earlier output.
    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_count);
    try std.testing.expect(!app.startup_resume_anchor_saw_reset);
    try std.testing.expect(std.mem.find(u8, app.command_stdout.items, "SIDECAR_STDOUT_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, app.command_stdout.items, "PREVIEW_STDOUT_MARKER") == null);
    try std.testing.expect(std.mem.find(u8, app.command_stderr.items, "SIDECAR_STDERR_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, app.command_stderr.items, "... [tool result truncated]") != null);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_flush_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "resume falls back to saved command output when replay contains an empty frame" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    const saved_output =
        "exit_code=0\n<stdout>\nFALLBACK_STDOUT_MARKER\n</stdout>\n" ++
        "<stderr>\n</stderr>\n";
    const replay_handle = "fx-command-replay-empty-frame.bin";
    var empty_replay: ["FXRPLY01".len + 9]u8 = @splat(0);
    @memcpy(empty_replay[0.."FXRPLY01".len], "FXRPLY01");

    var calls = [_]types.ToolCall{.{
        .id = "call_empty_replay",
        .name = "run_command",
        .arguments_json = "{\"command\":\"printf fallback\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_empty_replay"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast(saved_output),
        .output_bytes = saved_output.len,
        .stored_output_bytes = saved_output.len,
        .command_output_replay = .{ .available = .{
            .handle = replay_handle,
            .framed_bytes = empty_replay.len,
        } },
        .command_process_presentation = .{ .exit_code = 0 },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("show fallback output") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } }};
    const hash = try beginSessionWithBody(&app, &empty_replay);
    const handle = try std.mem.concat(alloc, u8, &.{ "fx-command-replay-", &hash, ".bin" });
    defer alloc.free(handle);
    results[0].command_output_replay.?.available.handle = handle;
    app.requested_resume = .{ .id = try commitSessionFixture(&app, history[0]) };
    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    try std.testing.expectEqualStrings("FALLBACK_STDOUT_MARKER", app.command_stdout.items);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_writes.items.len);
    try std.testing.expectEqual(.stdout, app.command_output_writes.items[0].stream);
    try std.testing.expectEqualStrings(
        "FALLBACK_STDOUT_MARKER",
        app.command_output_writes.items[0].text,
    );
    try std.testing.expectEqual(@as(usize, 1), app.command_output_flush_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "historical command replay prefers tagged frames and preserves exit outcome" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    // A body is stored only while its session is on disk (D44).
    try app.agent().session_persistence.v2.?.beginTurn();
    const capability = try app.agent().session_persistence.v2.?.childCapability();

    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(
        capture_alloc,
        1,
        capability,
    );
    capture.appendAccepted(capture_alloc, .stdout, "first");
    capture.appendAccepted(capture_alloc, .stderr, "second\n");
    capture.appendAccepted(capture_alloc, .stdout, " third\n");
    capture.seal(capture_alloc);
    const replay = capture.retain(capture_alloc) orelse
        return error.TestExpectedReplay;

    var calls = [_]types.ToolCall{.{
        .id = "call_nonzero",
        .name = "run_command",
        .arguments_json = "{\"command\":\"false\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_nonzero"),
        .tool_name = @constCast("run_command"),
        .status = .failure,
        .output = @constCast("tool_execution_failed metadata only"),
        .output_bytes = 35,
        .stored_output_bytes = 35,
        .command_output_replay = replay,
        .command_process_presentation = .{ .exit_code = 7 },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqualStrings("● Exited 7 run_command\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqual(@as(usize, 3), app.command_output_writes.items.len);
    try std.testing.expectEqual(.stdout, app.command_output_writes.items[0].stream);
    try std.testing.expectEqualStrings("first", app.command_output_writes.items[0].text);
    try std.testing.expectEqual(.stderr, app.command_output_writes.items[1].stream);
    try std.testing.expectEqualStrings("second\n", app.command_output_writes.items[1].text);
    try std.testing.expectEqual(.stdout, app.command_output_writes.items[2].stream);
    try std.testing.expectEqualStrings(" third\n", app.command_output_writes.items[2].text);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expectEqualSlices(
        ReplayEvent,
        &.{
            .completed_tool_status,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_summary_flush,
        },
        app.replay_events.items,
    );
}

test "historical command timeout preserves its typed outcome" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_timeout",
        .name = "run_command",
        .arguments_json = "{\"command\":\"sleep 5\"}",
    }};
    const output =
        "timeout=true\n" ++
        "timeout_ms=25\n" ++
        "cleanup_scope=process_group_and_tracked_descendants\n" ++
        "cleanup_guarantee=best_effort\n";
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_timeout"),
        .tool_name = @constCast("run_command"),
        .status = .failure,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
        .command_process_presentation = .timed_out,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqualStrings(
        "● Timed out run_command\n",
        app.completed_tool_statuses.items[0],
    );
    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{.failed},
        app.completed_tool_outcomes.items,
    );
}

test "historical terminal actions preserve typed return and failure causes" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{
        .{
            .id = "start_exit",
            .name = "terminal",
            .arguments_json = "{\"action\":\"start\",\"command\":\"true\"}",
        },
        .{
            .id = "wait_ceiling",
            .name = "terminal",
            .arguments_json = "{\"action\":\"wait\",\"session_id\":\"terminal-1\"}",
        },
        .{
            .id = "wait_missing",
            .name = "terminal",
            .arguments_json = "{\"action\":\"wait\",\"session_id\":\"terminal-2\"}",
        },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("start_exit"),
            .tool_name = @constCast("terminal"),
            .status = .success,
            .output = @constCast("start exited"),
            .output_bytes = 12,
            .stored_output_bytes = 12,
            .terminal_action_presentation = .{ .returned = .{ .exited = 0 } },
        },
        .{
            .tool_call_id = @constCast("wait_ceiling"),
            .tool_name = @constCast("terminal"),
            .status = .success,
            .output = @constCast("wait ceiling"),
            .output_bytes = 12,
            .stored_output_bytes = 12,
            .terminal_action_presentation = .{ .returned = .safety_ceiling },
        },
        .{
            .tool_call_id = @constCast("wait_missing"),
            .tool_name = @constCast("terminal"),
            .status = .failure,
            .output = @constCast("wait missing"),
            .output_bytes = 12,
            .stored_output_bytes = 12,
            .terminal_action_presentation = .{ .failed = .session_not_found },
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 3), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings(
        "● Exited 0 terminal\n",
        app.completed_tool_statuses.items[0],
    );
    try std.testing.expectEqualStrings(
        "● Wait limit reached for terminal\n",
        app.completed_tool_statuses.items[1],
    );
    try std.testing.expectEqualStrings(
        "● Failed terminal: terminal session not found\n",
        app.completed_tool_statuses.items[2],
    );
    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{ .completed, .completed, .failed },
        app.completed_tool_outcomes.items,
    );
}

test "execution replay releases action-formatting scratch allocations" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    app.action_description_allocates_scratch = true;

    var calls = [_]types.ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("README"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqualStrings("● Completed read_file\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{.completed},
        app.completed_tool_outcomes.items,
    );
}

test "upgrade notice body identifies stable notes and dev changes" {
    const cases = [_]struct {
        upgrade: UpgradeNotice,
        expected: []const u8,
    }{
        .{
            .upgrade = .{
                .version = "9.9.9",
                .channel = .stable,
                .previous_revision = "",
                .revision = "",
            },
            .expected = "fx has been updated to v9.9.9 (\x1b]8;;https://fx.sh/changelog#v9.9.9\x1b\\\x1b[4mnotes\x1b[24m\x1b]8;;\x1b\\)",
        },
        .{
            .upgrade = .{
                .version = "9.9.9",
                .channel = .dev,
                .previous_revision = "1111111111111111111111111111111111111111",
                .revision = "abcdef0123456789abcdef0123456789abcdef01",
            },
            .expected = "fx has been updated to dev abcdef012345 (v9.9.9) (\x1b]8;;https://github.com/vercel-labs/fx/compare/1111111111111111111111111111111111111111...abcdef0123456789abcdef0123456789abcdef01\x1b\\\x1b[4mchanges\x1b[24m\x1b]8;;\x1b\\)",
        },
        .{
            .upgrade = .{
                .version = "9.9.9",
                .channel = .dev,
                .previous_revision = "",
                .revision = "abcdef0123456789abcdef0123456789abcdef01",
            },
            .expected = "fx has been updated to dev abcdef012345 (v9.9.9) (\x1b]8;;https://github.com/vercel-labs/fx/commit/abcdef0123456789abcdef0123456789abcdef01\x1b\\\x1b[4mchanges\x1b[24m\x1b]8;;\x1b\\)",
        },
    };

    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeUpgradeNoticeBody(&out.writer, case.upgrade);
        try std.testing.expectEqualStrings(case.expected, out.writer.buffered());
    }
}

test "an upgrade notice underlines its notes link and nothing after it, on every row the notice wraps to" {
    // From #5865's deep review (FXC-4189): the notes label is the notice
    // body that fx builds with styles inside a link, its own underline on
    // and off (`update_notes.Destination.writeHyperlinkLabel`).
    const alloc = std.testing.allocator;
    const transcript_blocks = @import("../../ui/render_engine/transcript_blocks.zig");
    const vt_emulator = @import("../terminal/engine.zig");
    const upgrades = [_]struct { upgrade: UpgradeNotice, label: []const u8 }{
        .{ .upgrade = .{ .version = "9.9.9", .channel = .stable, .previous_revision = "", .revision = "" }, .label = "notes" },
        .{ .upgrade = .{ .version = "9.9.9", .channel = .dev, .previous_revision = "", .revision = "abcdef0123456789abcdef0123456789abcdef01" }, .label = "changes" },
    };
    const styles = [_]transcript_blocks.Styles{
        .{},
        .{ .system_notice_text_style = "\x1b[38;5;250m", .notice_information_style = "\x1b[36m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" },
    };
    for (upgrades) |case| for (styles) |style| for ([_]u16{ 12, 16, 24, 31, 33, 40, 80 }) |cols| {
        errdefer std.debug.print("{s} at {d} columns\n", .{ case.label, cols });
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try writeUpgradeNoticeBody(&body.writer, case.upgrade);
        const notice = try transcript_blocks.renderSemanticNotice(alloc, .{ .topic = "", .tone = .information, .body = body.writer.buffered() }, style, cols);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        const fed = try std.mem.replaceOwned(u8, alloc, notice, "\n", "\r\n");
        defer alloc.free(fed);
        const rows: u16 = @intCast(std.mem.count(u8, notice, "\n") + 2);
        var grid = try vt_emulator.Grid.init(alloc, cols, rows);
        defer grid.deinit();
        try grid.feed(fed);
        // The linked cells spell the label, every one underlined, and no
        // other cell is underlined.
        var linked: std.ArrayList(u8) = .empty;
        defer linked.deinit(alloc);
        for (1..@as(usize, rows) + 1) |row| for (1..@as(usize, cols) + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            try std.testing.expectEqual(cell.style.hyperlink_id != 0, cell.style.flags.underline);
            if (cell.style.hyperlink_id != 0) try linked.append(alloc, @intCast(cell.codepoint));
        };
        try std.testing.expectEqualStrings(case.label, linked.items);
    };
}

test "execution replay projects answered questions as a semantic card and retains detail" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_question",
        .name = "ask_user_question",
        .arguments_json = "{\"questions\":[]}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_question"),
        .tool_name = @constCast("ask_user_question"),
        .status = .success,
        .output = @constCast("[{\"question\":\"Which verification depth should I use?\",\"answer\":\"Thorough\"}]"),
        .output_bytes = 82,
        .stored_output_bytes = 82,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.completed_tool_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.historical_question_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.historical_question_answer_count);
    try std.testing.expectEqual(@as(usize, 1), app.historical_tool_detail_entry_ids.items.len);
    try std.testing.expectEqual(
        app.historical_question_entry_ids.items[0],
        app.historical_tool_detail_entry_ids.items[0],
    );
}

test "execution replay projects a question answered through toolbox as a direct one" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_question",
        .name = "toolbox",
        .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_question"),
        .tool_name = @constCast("toolbox"),
        .status = .success,
        .output = @constCast("[{\"question\":\"Which verification depth should I use?\",\"answer\":\"Thorough\"}]"),
        .output_bytes = 82,
        .stored_output_bytes = 82,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.completed_tool_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.historical_question_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.historical_question_answer_count);
    try std.testing.expectEqual(@as(usize, 1), app.historical_tool_detail_entry_ids.items.len);
    try std.testing.expectEqual(
        app.historical_question_entry_ids.items[0],
        app.historical_tool_detail_entry_ids.items[0],
    );
}

test "execution replay keeps invalid question results on the generic path" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "cancelled", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}" },
        .{ .id = "malformed", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}" },
        .{ .id = "failed", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("cancelled"),
            .tool_name = @constCast("ask_user_question"),
            .status = .success,
            .output = @constCast("(user cancelled the question)"),
            .output_bytes = 29,
            .stored_output_bytes = 29,
        },
        .{
            .tool_call_id = @constCast("malformed"),
            .tool_name = @constCast("ask_user_question"),
            .status = .success,
            .output = @constCast("[{\"question\":\"Q\"}]"),
            .output_bytes = 18,
            .stored_output_bytes = 18,
        },
        .{
            .tool_call_id = @constCast("failed"),
            .tool_name = @constCast("ask_user_question"),
            .status = .failure,
            .output = @constCast("[{\"question\":\"Q\",\"answer\":\"A\"}]"),
            .output_bytes = 31,
            .stored_output_bytes = 31,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.historical_question_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.completed_tool_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.historical_tool_detail_entry_ids.items.len);
}

test "execution replay preserves paired deferred tools without command output" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{
        .{
            .id = "call_read",
            .name = "read_file",
            .arguments_json = "{\"path\":\"nested/input.txt\"}",
        },
        .{
            .id = "call_command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"cat nested/input.txt\"}",
        },
        .{
            .id = "call_legacy",
            .name = "read_file",
            .arguments_json = "{\"path\":\"stale.txt\"}",
        },
        .{
            .id = "call_scoped_pending",
            .name = "read_file",
            .arguments_json = "{\"path\":\"made/input.txt\"}",
        },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_read"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(types.context_deferred_tool_result_output),
            .output_bytes = types.context_deferred_tool_result_output.len,
            .stored_output_bytes = types.context_deferred_tool_result_output.len,
        },
        .{
            .tool_call_id = @constCast("call_command"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast(types.context_deferred_tool_result_output),
            .output_handle = @constCast("should-not-be-read.txt"),
            .preview = @constCast("should not be rendered"),
            .output_bytes = types.context_deferred_tool_result_output.len,
            .stored_output_bytes = types.context_deferred_tool_result_output.len,
            .truncated = true,
            .command_output_replay = .unavailable,
            .command_process_presentation = .{ .exit_code = 7 },
        },
        .{
            .tool_call_id = @constCast("call_legacy"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(types.deferred_tool_result_output),
            .output_bytes = types.deferred_tool_result_output.len,
            .stored_output_bytes = types.deferred_tool_result_output.len,
        },
        .{
            .tool_call_id = @constCast("call_scoped_pending"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(types.scoped_instructions_pending_tool_result_output),
            .output_bytes = types.scoped_instructions_pending_tool_result_output.len,
            .stored_output_bytes = types.scoped_instructions_pending_tool_result_output.len,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{ .deferred, .deferred, .denied, .denied },
        app.completed_tool_outcomes.items,
    );
    try std.testing.expectEqual(@as(usize, 4), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Reading project instructions before continuing: read_file\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualStrings("● Reading project instructions before continuing: run_command\n", app.completed_tool_statuses.items[1]);
    try std.testing.expectEqualStrings("● Not executed read_file\n", app.completed_tool_statuses.items[2]);
    try std.testing.expectEqualStrings("● Not executed read_file\n", app.completed_tool_statuses.items[3]);
    try std.testing.expectEqual(@as(usize, 4), app.historical_tool_detail_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_writes.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_stdout.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_stderr.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_flush_count);
    try std.testing.expectEqualSlices(
        ReplayEvent,
        &.{ .completed_tool_status, .completed_tool_status, .completed_tool_status, .completed_tool_status },
        app.replay_events.items,
    );
}

test "execution replay keeps failed and unpaired persisted results visible without a system notice" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call_failed",
        .name = "run_command",
        .arguments_json = "{\"command\":\"false\"}",
    }};
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_failed"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast("malformed command result"),
            .output_bytes = 24,
            .stored_output_bytes = 24,
        },
        .{
            .tool_call_id = @constCast("missing_call"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("unpaired result"),
            .output_bytes = 15,
            .stored_output_bytes = 15,
        },
        .{
            .tool_call_id = @constCast("missing_deferred_call"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(types.deferred_tool_result_output),
            .output_bytes = types.deferred_tool_result_output.len,
            .stored_output_bytes = types.deferred_tool_result_output.len,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    try Runtime(TestApp).writeExecutionHistory(&app, (&app).agent(), .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Failed run_command\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualStrings("● success tool result: read_file\n", app.completed_tool_statuses.items[1]);
    try std.testing.expectEqualStrings("● failure tool result: read_file\n", app.completed_tool_statuses.items[2]);
    try std.testing.expectEqualSlices(
        types.ToolOutcomeKind,
        &.{ .failed, .completed, .failed },
        app.completed_tool_outcomes.items,
    );
    try std.testing.expectEqualStrings(
        "malformed command result\nunpaired result\nNot executed\n",
        app.transcript.items,
    );
    try std.testing.expectEqualSlices(
        ReplayEvent,
        &.{
            .completed_tool_status,
            .raw_transcript,
            .raw_transcript,
            .completed_tool_status,
            .raw_transcript,
            .raw_transcript,
            .completed_tool_status,
            .raw_transcript,
            .raw_transcript,
        },
        app.replay_events.items,
    );
}

test "upgrade resume restores active session with the installed version notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).configureStartupPreferences(
        &app,
        (&app).agent(),
        .gateway,
        "configured/model",
        .process_override,
        "env/model",
        types.ReasoningEffort.literal("high"),
        true,
        false,
        false,
        null,
        null,
        null,
        null,
    );
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    var calls = [_]types.ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file contents"),
        .output_handle = @constCast("result-read-file.txt"),
        .preview = @constCast("file contents"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("I'll inspect it."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("hello") },
            .assistant = @constCast("hi"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect file") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = steps[0..] },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("run server") },
            .assistant = @constCast("The historical server is no longer owned."),
            .execution = .{ .tool_steps = steps[0..] },
        } },
    };
    const session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(session_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_id) };
    app.agent().total_web_search_requests = 99;

    _ = try Runtime(TestApp).resumeRequestedSessionAfterUpgrade(
        &app,
        (&app).agent(),
        "9.9.9",
        .stable,
        "",
        "",
    );

    try std.testing.expect(app.requested_resume == null);
    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_count);
    try std.testing.expect(app.startup_resume_anchor_saw_writable);
    // The relaunch's first frame clears the terminal before it draws.
    try std.testing.expect(app.startup_resume_anchor_saw_reset);
    try std.testing.expectEqual(@as(usize, 3), app.startup_resume_anchor_history_len);
    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_notice_count);
    try std.testing.expectEqualStrings(session_id, app.agent().session_persistence.v2.?.id());
    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
    try std.testing.expectEqual(@as(usize, 3), app.agent().session.historyLen());
    const context = try app.agent().session.snapshotContextHistory(alloc);
    defer session_runtime.freeHistoryTurnSlice(alloc, context);
    try std.testing.expectEqual(@as(usize, 3), context.len);
    try std.testing.expectEqualStrings("hello", context[0].assistant.user.text);
    try std.testing.expectEqualStrings("inspect file", context[1].assistant.user.text);
    try std.testing.expectEqualStrings("run server", context[2].assistant.user.text);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expectEqualStrings(
        "✓ fx has been updated to v9.9.9 (\x1b]8;;https://fx.sh/changelog#v9.9.9\x1b\\\x1b[4mnotes\x1b[24m\x1b]8;;\x1b\\)",
        app.notices.items[0],
    );
    try std.testing.expectEqual(@as(usize, 2), app.completed_tool_statuses.items.len);
    try std.testing.expectEqualStrings("● Completed read_file\n", app.completed_tool_statuses.items[0]);
    try std.testing.expectEqualStrings("● Completed read_file\n", app.completed_tool_statuses.items[1]);
    try std.testing.expectEqual(@as(usize, 3), app.cards.items.len);
    try std.testing.expect(!app.cards.items[0].has_prior_turns);
    try std.testing.expect(app.cards.items[1].has_prior_turns);
    try std.testing.expect(app.cards.items[2].has_prior_turns);
    try std.testing.expectEqualStrings("hello", app.cards.items[0].text);
    try std.testing.expectEqualStrings("inspect file", app.cards.items[1].text);
    try std.testing.expectEqualStrings("run server", app.cards.items[2].text);
    try std.testing.expectEqualStrings(
        "hi\nI'll inspect it.\nI'll inspect it.\nThe historical server is no longer owned.\n",
        app.assistant_text.items,
    );
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_input_tokens);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_output_tokens);
    try std.testing.expectEqual(@as(u64, 0), app.agent().total_web_search_requests);
    try std.testing.expectEqualStrings("env/model", app.selected_model.items);
    try std.testing.expectEqualStrings(
        "saved/model",
        app.agent().session_persistence.session_preferences.?.model,
    );
    try std.testing.expectEqual(types.ReasoningEffort.literal("medium"), app.agent().effort);
    try std.testing.expect(!app.fast_mode);
}

test "upgrade resume caches the derived title for a session with usable history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("hello") },
            .assistant = @constCast("hi"),
        } },
    };
    const session_hello_id = try writeSessionFixture(&app, &history);
    defer alloc.free(session_hello_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_hello_id) };

    _ = try Runtime(TestApp).resumeRequestedSessionAfterUpgrade(
        &app,
        (&app).agent(),
        "9.9.9",
        .stable,
        "",
        "",
    );

    try std.testing.expectEqualStrings("hello", app.agent().session_title.items);
}

test "resumeRequestedSession releases the writer when the startup replay anchor fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const anchor_failure_id = try writeSessionFixture(&app, &history);
    defer alloc.free(anchor_failure_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, anchor_failure_id) };
    app.fail_startup_resume_anchor = true;

    try std.testing.expectError(
        error.TestStartupResumeAnchorFailure,
        Runtime(TestApp).resumeRequestedSession(&app, (&app).agent()),
    );

    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_count);
    try std.testing.expect(app.startup_resume_anchor_saw_writable);
    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_history_len);
    try std.testing.expectEqual(@as(usize, 1), app.startup_resume_anchor_notice_count);
    try std.testing.expect(app.requested_resume == null);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);

    // The session was let go: it opens again.
    (try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = anchor_failure_id }, paths.workspace, .app)).close();
}

test "requested pick target opens the session picker instead of loading a session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const saved_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(saved_session_id);

    app.requested_resume = .pick;
    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    try std.testing.expectEqual(@as(?TestResumeTarget, null), app.requested_resume);
    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try waitForSessionPickerLoad(&app);
    try std.testing.expectEqual(@as(usize, 0), app.agent().session.historyLen());
    try std.testing.expect(app.agent().session_persistence.v2 == null);
}

test "canceling a startup session picker starts a writable fresh session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.agent().session_persistence.v2 == null);

    Runtime(TestApp).cancelSessionPickerToComposer(&app, (&app).agent());

    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.agent().session_persistence.v2 != null);
}

test "canceling the picker in a conversation that saves no session keeps that conversation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    // A conversation began but saved no session, as after a /new whose
    // session could not be created.
    app.agent().session_persistence.conversation = 1;
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.agent().session_persistence.v2 == null);

    Runtime(TestApp).cancelSessionPickerToComposer(&app, (&app).agent());

    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    try std.testing.expectEqual(@as(u64, 1), app.agent().session_persistence.conversation);
}

test "a resumed session's subagent host finds abandoned child work interrupted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const v2 = app.agent().session_persistence.v2.?;
    // Child lines need the parent on disk.
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("delegate") },
        .assistant = @constCast("ok"),
    } }, session_runtime.ConversationLanguage.literal("en"));
    const parent_id = v2.id();
    var registry = try subagent_child_state.Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    var active = subagent_child_state.ActiveWork{
        .id = try alloc.dupe(u8, "abandoned-work"),
        .message = try alloc.dupe(u8, "review this"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    try registry.appendOneOff(alloc, "child", active);
    {
        // An earlier process started the work and exited before it finished.
        var earlier = subagent_child_state.V2Children.init(alloc, v2, paths.workspace);
        defer earlier.deinit();
        try (subagent_child_state.Store{ .children = &earlier, .parent_id = parent_id }).save(alloc, registry);
    }
    const session_id = try alloc.dupe(u8, parent_id);
    defer alloc.free(session_id);
    Runtime(TestApp).closeWritableSession(&app, (&app).agent());

    // The reopen repair finishes the open work (D33) before the host loads it.
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_id) };
    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
    const state_store = subagent_child_state.Store{ .children = app.agent().session_persistence.v2_children.?, .parent_id = session_id };
    var recovered = try state_store.load(alloc);
    defer recovered.deinit(alloc);
    try std.testing.expectEqual(subagent_child_state.Phase.interrupted, recovered.children[0].phase);
    try std.testing.expect(recovered.children[0].active == null);
}

test "interactive session resume uses the live transition and shared restore path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const saved_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(saved_session_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.session_picker.isLoading());
    try waitForSessionPickerLoad(&app);

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    // Enter only starts the open: the session it replaces stays until the
    // install (`tests/tla/session_picker/SessionOpen.tla` OldKeptUntilInstall).
    try std.testing.expectEqual(@as(usize, 0), app.live_resume_prepare_count);
    try std.testing.expectEqualStrings(saved_session_id, Runtime(TestApp).openingSessionId(app.agent()).?);
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqual(@as(usize, 1), app.live_resume_prepare_count);
    try std.testing.expectEqual(@as(usize, 1), app.live_resume_finish_count);
    try std.testing.expectEqualStrings(
        saved_session_id,
        app.agent().session_persistence.v2.?.id(),
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expectEqualStrings("» session resumed: saved prompt", app.notices.items[0]);
    try std.testing.expect(!app.agent().session_persistence.session_picker.active);

    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
}

test "interactive session resume preserves the current writer when the target is unavailable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const current_id = try alloc.dupe(
        u8,
        app.agent().session_persistence.v2.?.id(),
    );
    defer alloc.free(current_id);

    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .ready;
    var missing_summary = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "missing-session"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer missing_summary.deinit(alloc);
    try picker.appendSummary(alloc, &missing_summary);

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqualStrings(
        current_id,
        app.agent().session_persistence.v2.?.id(),
    );
    try std.testing.expect(picker.active);
    try std.testing.expectEqualStrings("missing-session", picker.selectedId("").?);
    try std.testing.expectEqual(session_catalog.ResumeFailure.unavailable, picker.selection_failure.?);
    try std.testing.expect(Runtime(TestApp).openingSessionId(app.agent()) == null);
    try std.testing.expectEqual(@as(usize, 0), app.live_resume_prepare_count);
}

test "Esc while a picked session opens keeps the open session, frees the pick, and a second Enter opens nothing extra" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const saved_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(saved_session_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const current_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(current_id);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);
    const picker = &app.agent().session_persistence.session_picker;

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try std.testing.expect(Runtime(TestApp).cancelSessionPickerOpen(&app, (&app).agent()));
    try std.testing.expect(Runtime(TestApp).openingSessionId(app.agent()) == null);
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqualStrings(current_id, app.agent().session_persistence.v2.?.id());
    try std.testing.expect(picker.active);
    try std.testing.expectEqual(@as(usize, 0), app.live_resume_prepare_count);
    // Nothing of the dropped open stays: its session's lock is free.
    const store = app.agent().session_persistence.v2_store.?;
    const probe = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, store, .{ .id = saved_session_id }, paths.workspace, .app);
    probe.close();
    // With nothing opening, Esc closes the picker as before.
    try std.testing.expect(!Runtime(TestApp).cancelSessionPickerOpen(&app, (&app).agent()));

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqual(@as(usize, 1), app.live_resume_prepare_count);
    try std.testing.expectEqualStrings(saved_session_id, app.agent().session_persistence.v2.?.id());
    try std.testing.expect(!picker.active);
}

test "a failed open shows on its row while that row is selected, and in a notice once the selection moved" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    for (0..2) |_| alloc.free(try writeSessionFixture(&app, &history));
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);
    const picker = &app.agent().session_persistence.session_picker;

    // Another holder has the selected session open, so opening it fails.
    const busy_id = try alloc.dupe(u8, picker.selectedId("").?);
    defer alloc.free(busy_id);
    const store = app.agent().session_persistence.v2_store.?;
    const holder = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, store, .{ .id = busy_id }, paths.workspace, .app);
    defer holder.close();

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try std.testing.expect(picker.moveVisibleItems("", 1, 5));
    const notices_before = app.notices.items.len;
    try waitForSessionPickerOpen(&app);
    try std.testing.expect(picker.active);
    // The selected row is another session, which did not fail.
    try std.testing.expectEqual(@as(?session_catalog.ResumeFailure, null), picker.selection_failure);
    try std.testing.expectEqual(notices_before + 1, app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[notices_before], "This session is open in another fx") != null);

    try std.testing.expect(picker.moveVisibleItems("", -1, 5));
    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, picker.selection_failure.?);
    try std.testing.expectEqual(notices_before + 1, app.notices.items.len);
}

test "a launch resume of a session another fx holds opens the picker on its busy row, and f opens a fork while the holder keeps the session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const busy_id = try writeSessionFixture(&app, &history);
    defer alloc.free(busy_id);
    const store = app.agent().session_persistence.v2_store.?;
    const holder = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, store, .{ .id = busy_id }, paths.workspace, .app);
    defer holder.close();

    app.requested_resume = .last;
    try std.testing.expectEqual(Runtime(TestApp).GroupRestore.on_pick, try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent()));
    const picker = &app.agent().session_persistence.session_picker;
    try std.testing.expect(picker.active);
    try std.testing.expectEqual(SessionPickerScope.current_workspace, picker.scope);
    try waitForSessionPickerLoad(&app);
    try waitForSessionPickerOpen(&app);
    try std.testing.expectEqualStrings(busy_id, picker.selectedId("").?);
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, picker.selection_failure.?);
    try std.testing.expect(Runtime(TestApp).sessionPickerOffersFork(app.agent()));

    try Runtime(TestApp).forkSelectedSession(&app, (&app).agent());
    try waitForSessionPickerOpen(&app);
    try std.testing.expect(!picker.active);
    const fork_id = app.agent().session_persistence.v2.?.id();
    try std.testing.expect(!std.mem.eql(u8, busy_id, fork_id));
    try std.testing.expect(store.sessionBusy(busy_id));
}

test "a failure notice that names a moved-from session shows its saved title as terminal-safe text" {
    const alloc = std.testing.allocator;
    var picker: SessionPicker = .{ .active = true, .load_state = .ready };
    defer picker.deinit(alloc);
    var summary = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "titled"),
        .title = try alloc.dupe(u8, "\x1b]999;owned\x07\x1b[31mInjectedTitle \u{1f469}\u{200d}\u{1f4bb}"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer summary.deinit(alloc);
    try picker.appendSummary(alloc, &summary);

    const body = try Runtime(TestApp).movedSelectionFailureNotice(alloc, &picker, "titled", .open_elsewhere);
    defer alloc.free(body);
    try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
    // A joined emoji keeps its joiner.
    try std.testing.expect(std.mem.find(u8, body, "InjectedTitle \u{1f469}\u{200d}\u{1f4bb}: This session is open in another fx") != null);
}

test "a conversion's notices, problem, and exit reason show v1 file names as terminal-safe text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const store = app.agent().session_persistence.v2_store.?;

    const before = app.notices.items.len;
    store.notice.?.emit(store.notice.?.context, "This session was converted without terminal/bad\x1b[31m\x1b]999;owned\x07link \u{1f469}\u{200d}\u{1f4bb} because it is not a file or folder.");
    try std.testing.expectEqual(error.InvalidSessionFormat, store.problem.set("images/bad\x1b[31mimg.png can't be read (DurablePathUnsafe)", .{}));
    Runtime(TestApp).noteConversionProblem(&app, store, error.InvalidSessionFormat);
    try std.testing.expectEqual(before + 2, app.notices.items.len);
    for (app.notices.items[before..]) |notice| {
        try std.testing.expect(std.mem.findScalar(u8, notice, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, notice, 0x07) == null);
    }
    try std.testing.expect(std.mem.find(u8, app.notices.items[before], "terminal/bad\\x1b[31m\\x1b]999;owned\\x07link \u{1f469}\u{200d}\u{1f4bb}") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items[before + 1], "images/bad\\x1b[31mimg.png can't be read") != null);

    const refusal = Runtime(TestApp).conversionRefusal(app.agent(), alloc, error.InvalidSessionFormat).?;
    defer alloc.free(refusal);
    try std.testing.expectEqualStrings("images/bad\\x1b[31mimg.png can't be read (DurablePathUnsafe)", refusal);
}

test "the resume and fork lines show a saved title as terminal-safe text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    const Sink = struct {
        bodies: std.ArrayList(u8) = .empty,

        pub fn appendNotice(self: *@This(), notice: types.SemanticNotice) !void {
            try self.bodies.appendSlice(std.testing.allocator, notice.body);
            try self.bodies.append(std.testing.allocator, '\n');
        }

        pub fn appendRaw(_: *@This(), _: []const u8) !void {}
    };
    var sink: Sink = .{};
    defer sink.bodies.deinit(alloc);
    const display: session_display_metadata.DisplayMetadata = .{ .present = true, .title = @constCast("\x1b]0;owned\x07\x1b[31mInjectedTitle") };
    try Runtime(TestApp).writeResumeNotice(&app, &sink, &display, .session);
    try Runtime(TestApp).writeResumeNotice(&app, &sink, &display, .{ .fork = "source" });
    try std.testing.expect(std.mem.findScalar(u8, sink.bodies.items, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, sink.bodies.items, 0x07) == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, sink.bodies.items, "InjectedTitle"));
}

test "the app's teardown ends the picker's open before the screen the open serves goes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    alloc.free(try writeSessionFixture(&app, &history));
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);

    try std.testing.expect(try Runtime(TestApp).resumeSelectedSession(&app, (&app).agent()));
    // `App.deinit` frees the screen right after this and the await of the
    // tasks the end handed off, and only later the rest of the persistence
    // (`tests/tla/session_picker/SessionOpen.tla` ShellOutlivesWorker).
    Runtime(TestApp).finalizePersistence(&app, (&app).agent());
    try std.testing.expect(!app.agent().session_persistence.session_picker_open.busy());
    session_persistence.awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), session_persistence.handedOffTasksForTest());
}

test "resumeRequestedSession replays persisted model Markdown without parsing generated summaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    var completed_tool_names = [_][]u8{@constCast("**RAW_COMPLETED_TOOL_MARKER**")};
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("assistant model turn") },
            .assistant = @constCast(
                "# ASSISTANT_HEADING_MARKER\n" ++
                    "- [x] ASSISTANT_TASK_MARKER\n",
            ),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("background model turn") },
            .assistant = @constCast(
                "| Name | Value |\n" ++
                    "| --- | --- |\n" ++
                    "| BACKGROUND_TABLE_MARKER | 42 |\n",
            ),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("interrupted model turn") },
            .assistant = @constCast(
                "```zig\n" ++
                    "const INTERRUPTED_CODE_MARKER = true;\n" ++
                    "```\n" ++
                    "---",
            ),
            .completed_tool_names = completed_tool_names[0..],
        } },
    };
    const markdown_replay_id = try writeSessionFixture(&app, &history);
    defer alloc.free(markdown_replay_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, markdown_replay_id) };

    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    const expected_events = [_]AssistantPresentationEvent{
        .text,
        .text,
        .table,
        .text,
        .code_block,
        .thematic_rule,
        .text,
        .raw_transcript,
    };
    try std.testing.expectEqualSlices(
        AssistantPresentationEvent,
        &expected_events,
        app.assistant_presentation_events.items,
    );
    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "ASSISTANT_HEADING_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "ASSISTANT_TASK_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "# ASSISTANT_HEADING_MARKER") == null);
    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "- [x] ASSISTANT_TASK_MARKER") == null);
    try std.testing.expect(std.mem.endsWith(u8, app.assistant_text.items, "\n\n\n"));
    try std.testing.expectEqual(@as(usize, 1), app.assistant_tables.items.len);
    try std.testing.expectEqualStrings(
        "BACKGROUND_TABLE_MARKER",
        app.assistant_tables.items[0].rows[1].cells[0],
    );
    try std.testing.expectEqual(@as(usize, 1), app.assistant_code_blocks.items.len);
    try std.testing.expectEqualStrings("zig", app.assistant_code_blocks.items[0].language);
    try std.testing.expectEqualStrings(
        "const INTERRUPTED_CODE_MARKER = true;\n",
        app.assistant_code_blocks.items[0].code,
    );
    try std.testing.expectEqual(@as(usize, 1), app.assistant_thematic_rule_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "What can fx do differently?") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "System:") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Cancelling") == null);
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.turn_cancellation,
        app.raw_transcript_classes.last().?,
    );
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
}

test "resume Markdown replay releases undelivered table payloads once" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    app.fail_assistant_table_append = true;

    try std.testing.expectError(
        error.TestAssistantTableAppendFailure,
        Runtime(TestApp).writeAssistantHistoryMarkdown(
            &app,
            "| Name | Value |\n| --- | --- |\n| table | 42 |\n",
        ),
    );
}

test "resume Markdown replay releases undelivered code payloads once" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    app.fail_assistant_code_block_append = true;

    try std.testing.expectError(
        error.TestAssistantCodeBlockAppendFailure,
        Runtime(TestApp).writeAssistantHistoryMarkdown(
            &app,
            "```zig\nconst value = 42;\n```\n",
        ),
    );
}

test "resumeRequestedSession cleans final owner after post-transfer failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const session_id = try writeSessionFixture(&app, &.{.{ .assistant = .{
        .user = .{ .text = @constCast("post-transfer failure") },
        .assistant = @constCast("ok"),
    } }});
    defer alloc.free(session_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_id) };
    app.fail_system_notice = true;

    try std.testing.expectError(
        error.TestSystemNoticeFailure,
        Runtime(TestApp).resumeRequestedSession(&app, (&app).agent()),
    );
    try std.testing.expect(app.writable_seen_during_notice_failure);
    try std.testing.expect(app.requested_resume == null);
    try std.testing.expect(app.agent().session_persistence.v2 == null);

    // The failed resume let the session go: it opens again.
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = session_id }, paths.workspace, .app);
    defer reopened.close();
    try std.testing.expectEqualStrings(session_id, reopened.id());
}

test "resumeRequestedSession replays active-tool interruption with live cancellation notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("inspect the browser") },
            .tool_call = .{
                .id = "call_browser",
                .name = "browser_snapshot",
                .arguments_json = "{\"url\":\"http://localhost:3000\"}",
            },
        } },
    };
    const session_1_id = try writeSessionFixture(&app, &history);
    defer alloc.free(session_1_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_1_id) };

    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.cards.items.len);
    try std.testing.expectEqualStrings("inspect the browser", app.cards.items[0].text);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "What can fx do differently?") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "System:") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Cancelling") == null);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expectEqualStrings("» session resumed: inspect the browser", app.notices.items[0]);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "localhost") == null);
}

test "resumeRequestedSession preserves failed partial terminal reason" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("stream a response") },
            .assistant = @constCast("partial response"),
            .terminal_reason = .failed,
        } },
    };
    const session_1_id = try writeSessionFixture(&app, &history);
    defer alloc.free(session_1_id);
    app.requested_resume = .{ .id = try alloc.dupe(u8, session_1_id) };

    _ = try Runtime(TestApp).resumeRequestedSession(&app, (&app).agent());

    try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "partial response") != null);
    try std.testing.expectEqual(@as(usize, 2), app.notices.items.len);
    try std.testing.expectEqualStrings("✗ Failed", app.notices.items[1]);
    try std.testing.expect(std.mem.find(u8, app.notices.items[1], "cancelled") == null);
}

test "cancelled command presentation survives a persisted session restart" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var session_id: ?[]u8 = null;
    defer if (session_id) |id| alloc.free(id);

    {
        var app = try TestApp.init(alloc, paths.workspace);
        defer app.deinit();
        try configureTestPreferences(&app);
        try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
        try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
        // The turn is open on disk while its command runs (D44).
        try app.agent().session_persistence.v2.?.beginTurn();
        const capability = Runtime(TestApp).childCapability((&app).agent()) orelse
            return error.TestExpectedSessionCapability;
        const capture = try command_replay_store.Capture.create(alloc, 1, capability);
        capture.setPolicyBeforeCapture(.required);
        try capture.appendAcceptedRequired(alloc, .stdout, "INTERRUPT_START\n");
        try capture.appendAcceptedRequired(alloc, .stderr, "warning\n");
        const descriptor = (try capture.retainRequired(alloc)) orelse
            return error.TestExpectedReplay;
        defer {
            capture.releaseRetained(alloc);
            alloc.destroy(capture);
        }
        const lifecycle_id = types.ToolLifecycleId{
            .turn_id = 7,
            .call_id = "cancelled-command",
        };
        Runtime(TestApp).recordToolTerminal(
            &app,
            (&app).agent(),
            .{ .terminal = .{
                .id = lifecycle_id,
                .outcome = .{ .kind = .cancelled, .summary = "Cancelled slow" },
                .command_artifact_handle = "fx-command-cancelled.log",
            } },
            true,
        );

        try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
            .user = .{ .text = @constCast("run the slow command") },
            .assistant = @constCast("I started it."),
            .tool_call = .{
                .id = "cancelled-command",
                .name = "terminal",
                .arguments_json = "{\"action\":\"exec\",\"command\":\"slow\"}",
            },
            .cancelled_command = .{
                .output_replay = .{ .available = descriptor },
            },
        } });
        session_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
        Runtime(TestApp).finalizePersistence(&app, (&app).agent());
    }

    var resumed = try TestApp.init(alloc, paths.workspace);
    defer resumed.deinit();
    try configureTestPreferences(&resumed);
    try Runtime(TestApp).initializePersistence(&resumed, (&resumed).agent(), true);
    resumed.requested_resume = .{ .id = try alloc.dupe(u8, session_id.?) };
    _ = try Runtime(TestApp).resumeRequestedSession(&resumed, (&resumed).agent());

    try std.testing.expectEqualStrings("INTERRUPT_START\n", resumed.command_stdout.items);
    try std.testing.expectEqualStrings("warning\n", resumed.command_stderr.items);
    try std.testing.expectEqual(@as(usize, 1), resumed.command_output_flush_count);
    try std.testing.expectEqual(@as(usize, 1), resumed.cancelled_command_detail_count);
    try std.testing.expect(resumed.cancelled_command_replayed_output);
    try std.testing.expectEqualStrings(
        "fx-command-cancelled.log",
        resumed.cancelled_command_artifact_handle.?,
    );
    try std.testing.expectEqualSlices(
        ReplayEvent,
        &.{
            .completed_tool_status,
            .command_output_chunk,
            .command_output_chunk,
            .command_output_summary_flush,
        },
        resumed.replay_events.items,
    );
}

test "cancelled command metadata allocation failure preserves core presentation" {
    const alloc = testing_allocator.no_resize;
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    const app_alloc = failing.allocator();
    var app = try TestApp.init(app_alloc, "/workspace");
    defer app.deinit();
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 8,
        .call_id = "capture-unavailable",
    };
    failing.fail_index = failing.alloc_index;
    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = .cancelled, .summary = "Cancelled" },
        } },
        true,
    );
    failing.fail_index = std.math.maxInt(usize);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
        .user = .{ .text = @constCast("cancel") },
        .tool_call = .{
            .id = "capture-unavailable",
            .name = "run_command",
            .arguments_json = "{\"command\":\"slow\"}",
        },
        .cancelled_command = .{},
    } });

    const history = try app.agent().session.snapshotHistory(alloc);
    defer session_runtime.freeHistoryTurnSlice(alloc, history);
    const presentation = history[0].interrupted.cancelled_command orelse
        return error.TestExpectedCancelledCommandPresentation;
    try std.testing.expect(presentation.output_replay == null);
}

fn expectCancelledHistoryKeepsAuthoritativeReplay() !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    // The turn is open on disk while its command runs (D44).
    try app.agent().session_persistence.v2.?.beginTurn();
    const capability = Runtime(TestApp).childCapability((&app).agent()) orelse
        return error.TestExpectedSessionCapability;
    const authoritative = try command_replay_store.Capture.create(
        alloc,
        1,
        capability,
    );
    authoritative.setPolicyBeforeCapture(.required);
    try authoritative.appendAcceptedRequired(
        alloc,
        .stdout,
        "SHARED-CANCELLED-OUTPUT\n",
    );
    const descriptor = (try authoritative.retainRequired(alloc)) orelse
        return error.TestExpectedReplay;
    var published = false;
    defer {
        if (published)
            authoritative.releaseRetained(alloc)
        else
            authoritative.discard(alloc);
        alloc.destroy(authoritative);
    }

    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 9,
        .call_id = "authoritative-cancelled-command",
    };
    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = .cancelled, .summary = "Cancelled" },
            .command_artifact_handle = "fx-command-cancelled.log",
        } },
        true,
    );

    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
        .user = .{ .text = @constCast("cancel") },
        .tool_call = .{
            .id = "authoritative-cancelled-command",
            .name = "terminal",
            .arguments_json = "{\"action\":\"exec\",\"command\":\"slow\",\"timeout_ms\":600000}",
        },
        .cancelled_command = .{
            .output_replay = .{ .available = descriptor },
        },
    } });
    published = true;

    const history = try app.agent().session.snapshotHistory(alloc);
    defer session_runtime.freeHistoryTurnSlice(alloc, history);
    const stored = switch (history[0].interrupted.cancelled_command.?
        .output_replay orelse return error.TestExpectedReplay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings(descriptor.handle, stored.handle);
    try std.testing.expectEqualStrings(
        "fx-command-cancelled.log",
        history[0].interrupted.cancelled_command.?
            .command_artifact_handle orelse return error.TestExpectedArtifactHandle,
    );
    const page = try command_replay_store.readAgentPageManaged(
        alloc,
        capability,
        stored.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(
        std.mem.find(u8, page, "SHARED-CANCELLED-OUTPUT") != null,
    );
}

test "a cancelled command's history keeps the authoritative replay" {
    try expectCancelledHistoryKeepsAuthoritativeReplay();
}

test "cancelled command metadata does not create output replay" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 9,
        .call_id = "identity-unavailable",
    };
    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = .cancelled, .summary = "Cancelled" },
        } },
        true,
    );
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
        .user = .{ .text = @constCast("cancel") },
        .tool_call = .{
            .id = "identity-unavailable",
            .name = "run_command",
            .arguments_json = "{\"command\":\"slow\"}",
        },
    } });

    const history = try app.agent().session.snapshotHistory(alloc);
    defer session_runtime.freeHistoryTurnSlice(alloc, history);
    const presentation = history[0].interrupted.cancelled_command orelse
        return error.TestExpectedCancelledCommandPresentation;
    try std.testing.expect(presentation.output_replay == null);
}

test "ordinary command terminal creates no cancellation metadata" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 10,
        .call_id = "completed-command",
    };
    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = .completed, .summary = "Completed" },
        } },
        true,
    );
    try std.testing.expect(app.agent().session_persistence.pending_cancelled_command == null);
}

test "cancelled durable terminal action preserves exec metadata" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const exec_id = types.ToolLifecycleId{
        .turn_id = 11,
        .call_id = "cancelled-exec",
    };
    const durable_id = types.ToolLifecycleId{
        .turn_id = 11,
        .call_id = "cancelled-read",
    };

    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = exec_id,
            .outcome = .{ .kind = .cancelled, .summary = "Cancelled exec" },
        } },
        true,
    );

    Runtime(TestApp).recordToolTerminal(
        &app,
        (&app).agent(),
        .{ .terminal = .{
            .id = durable_id,
            .outcome = .{ .kind = .cancelled, .summary = "Cancelled read" },
        } },
        false,
    );

    const pending = app.agent().session_persistence.pending_cancelled_command orelse
        return error.TestExpectedEqual;
    try std.testing.expect(pending.matches(exec_id));
}

test "history replay keeps compaction handoffs internal" {
    const alloc = std.testing.allocator;
    const summaries = [_][]const u8{
        "",
        "PRIVATE_LEGACY_SUMMARY",
        "<context_handoff>\n## Authoritative continuation state\n" ++
            "- operation sequence=507 call_id=PRIVATE_CALL result_handle=PRIVATE_RESULT\n" ++
            "## Conversation summary\nPRIVATE_SUMMARY\n</context_handoff>",
    };
    for (summaries) |summary| {
        var app = try TestApp.init(alloc, "/workspace");
        defer app.deinit();
        const history = [_]types.HistoryTurn{
            .{ .compacted_summary = .{ .summary = @constCast(summary), .removed_turn_count = 1, .compaction_count = 1 } },
            .{ .assistant = .{
                .user = .{ .text = @constCast("Visible request") },
                .assistant = @constCast("Visible response"),
            } },
            .{ .compacted_summary = .{ .summary = @constCast(summary), .removed_turn_count = 1, .compaction_count = 2 } },
        };

        try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);

        try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.cards.items.len);
        try std.testing.expectEqualStrings("Visible request", app.cards.items[0].text);
        try std.testing.expect(!app.cards.items[0].has_prior_turns);
        try std.testing.expect(std.mem.find(u8, app.assistant_text.items, "Visible response") != null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "PRIVATE_") == null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "context_handoff") == null);
        try std.testing.expectEqualStrings(summary, history[0].compacted_summary.summary);

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        try session_runtime.appendHistoryChatMessages(arena.allocator(), &messages, &history);
        try std.testing.expectEqual(@as(usize, 4), messages.items.len);
        try std.testing.expect(std.mem.find(u8, messages.items[0].content.?, summary) != null);
        try std.testing.expect(std.mem.find(u8, messages.items[3].content.?, summary) != null);
    }
}

test "zero-output cancelled command restores detail without an output block" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("cancel immediately") },
        .tool_call = .{
            .id = "zero-output",
            .name = "run_command",
            .arguments_json = "{\"command\":\"sleep 20\"}",
        },
        .cancelled_command = .{},
    } }};

    try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);

    try std.testing.expectEqual(@as(usize, 1), app.completed_tool_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_writes.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_flush_count);
    try std.testing.expectEqual(@as(usize, 1), app.cancelled_command_detail_count);
    try std.testing.expect(!app.cancelled_command_replayed_output);
    try std.testing.expectEqual(@as(usize, 1), app.historical_tool_detail_entry_ids.items.len);
}

test "a cancelled call that is no command keeps its row on replay, in place of the turn's notice" {
    const alloc = std.testing.allocator;
    const Case = struct {
        name: []const u8,
        turn: types.InterruptedHistoryTurn,
        row: bool,
        /// Whether the turn's own "Cancelled" notice follows.
        notice: bool = false,
        target: ?[]const u8 = null,
        /// Whether fx describes the call by its label alone.
        bare: bool = false,
    };
    const read: types.ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    const wait: types.ToolCall = .{ .id = "wait", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" };
    const command: types.ToolCall = .{ .id = "cmd", .name = "shell", .arguments_json = "{\"command\":\"sleep 20\"}" };
    const question: types.ToolCall = .{ .id = "ask", .name = "ask_user_question", .arguments_json = "{\"questions\":[{\"question\":\"Which one?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}" };
    const toolbox_question: types.ToolCall = .{ .id = "ask", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[{\"question\":\"Which one?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}}" };
    const toolbox_command: types.ToolCall = .{ .id = "cmd", .name = "toolbox", .arguments_json = "{\"run\":\"shell\",\"arguments\":{\"command\":\"sleep 20\"}}" };
    const cases = [_]Case{
        .{ .name = "read", .turn = .{ .user = .{ .text = @constCast("read") }, .tool_call = read }, .row = true },
        .{ .name = "wait with names (D102)", .turn = .{ .user = .{ .text = @constCast("wait") }, .tool_call = wait, .cancelled_wait = .{ .waited_for = "lander" } }, .row = true, .target = "lander" },
        .{ .name = "wait saved before D102", .turn = .{ .user = .{ .text = @constCast("wait") }, .tool_call = wait }, .row = true },
        // Unchanged: a command with no presentation, a failed turn, a turn
        // that compaction cancelled, and a turn with no open call.
        .{ .name = "command", .turn = .{ .user = .{ .text = @constCast("run") }, .tool_call = command }, .row = false, .notice = true },
        // A question shows its prompt live, never a row, and a call that names
        // nothing after "Cancelled" gets none either; the turn's notice stays.
        .{ .name = "question", .turn = .{ .user = .{ .text = @constCast("ask") }, .tool_call = question }, .row = false, .notice = true },
        // A toolbox run reads as the call fx ran for it.
        .{ .name = "question through toolbox", .turn = .{ .user = .{ .text = @constCast("ask") }, .tool_call = toolbox_question }, .row = false, .notice = true },
        .{ .name = "command through toolbox", .turn = .{ .user = .{ .text = @constCast("run") }, .tool_call = toolbox_command }, .row = false, .notice = true },
        .{ .name = "names nothing", .turn = .{ .user = .{ .text = @constCast("read") }, .tool_call = read }, .row = false, .notice = true, .bare = true },
        .{ .name = "failed", .turn = .{ .user = .{ .text = @constCast("read") }, .tool_call = read, .terminal_reason = .failed }, .row = false },
        .{ .name = "compaction", .turn = .{ .user = .{ .text = @constCast("read") }, .tool_call = read, .cancellation_origin = .compaction }, .row = false },
        .{ .name = "no call", .turn = .{ .user = .{ .text = @constCast("stop") } }, .row = false, .notice = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var app = try TestApp.init(alloc, "/workspace");
        defer app.deinit();
        app.bare_denied_action = case.bare;
        const history = [_]types.HistoryTurn{.{ .interrupted = case.turn }};
        try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);
        const rows: usize = if (case.row) 1 else 0;
        try std.testing.expectEqual(rows, app.completed_tool_statuses.items.len);
        try std.testing.expectEqual(rows, app.cancelled_call_detail_count);
        if (case.row) {
            try std.testing.expect(std.mem.startsWith(u8, app.completed_tool_statuses.items[0], "● Cancelled "));
            try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, app.completed_tool_outcomes.items[0]);
        }
        // A cancelled call's row says the turn stopped, so no notice of the
        // turn's own follows it.
        try std.testing.expectEqual(case.notice, std.mem.find(u8, app.transcript.items, "Cancelled") != null);
        if (case.target) |target| {
            try std.testing.expectEqual(@as(usize, 1), app.denied_action_targets.items.len);
            try std.testing.expectEqualStrings(target, app.denied_action_targets.items[0]);
        } else if (case.row) {
            try std.testing.expectEqual(@as(usize, 0), app.denied_action_targets.items.len);
        }
    }
}

test "a command cancelled before it printed anything keeps its row across a persisted session restart (D100)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var session_id: ?[]u8 = null;
    defer if (session_id) |id| alloc.free(id);

    {
        var app = try TestApp.init(alloc, paths.workspace);
        defer app.deinit();
        try configureTestPreferences(&app);
        try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
        try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
        try app.agent().session_persistence.v2.?.beginTurn();
        // The command printed nothing, so core keeps no replay, and its
        // terminal names no artifact.
        Runtime(TestApp).recordToolTerminal(
            &app,
            (&app).agent(),
            .{ .terminal = .{
                .id = .{ .turn_id = 7, .call_id = "silent-command" },
                .outcome = .{ .kind = .cancelled, .summary = "Cancelled sleep 30" },
            } },
            true,
        );
        try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
            .user = .{ .text = @constCast("run the slow command") },
            .tool_call = .{
                .id = "silent-command",
                .name = "shell",
                .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 30\"}",
            },
        } });
        session_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
        Runtime(TestApp).finalizePersistence(&app, (&app).agent());
    }

    var resumed = try TestApp.init(alloc, paths.workspace);
    defer resumed.deinit();
    try configureTestPreferences(&resumed);
    try Runtime(TestApp).initializePersistence(&resumed, (&resumed).agent(), true);
    resumed.requested_resume = .{ .id = try alloc.dupe(u8, session_id.?) };
    _ = try Runtime(TestApp).resumeRequestedSession(&resumed, (&resumed).agent());

    // The command's row comes back, with no output under it.
    try std.testing.expectEqual(@as(usize, 1), resumed.cancelled_command_detail_count);
    try std.testing.expect(!resumed.cancelled_command_replayed_output);
    try std.testing.expect(resumed.cancelled_command_artifact_handle == null);
    try std.testing.expectEqual(@as(usize, 0), resumed.command_output_flush_count);
    try std.testing.expectEqualSlices(ReplayEvent, &.{.completed_tool_status}, resumed.replay_events.items);
}

test "a resumed cancelled command row has the live row's command metadata, for its short form" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    var source_runtime: transcript_runtime.TranscriptRuntime = .{};
    defer source_runtime.deinit(alloc);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &source_runtime, 0, 1);
    defer projection.deinit();
    var labels = Runtime(TestApp).HistoricalSessionLabels{ .workspace_root = app.workspace_root };
    defer labels.deinit(app.alloc);
    var sink = Runtime(TestApp).DetachedHistorySink(@TypeOf(projection)){
        .app = &app,
        .projection = &projection,
        .labels = &labels,
    };
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("cancel it") },
        .tool_call = .{
            .id = "cancelled-run",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch .ready && sleep 30\"}",
        },
        .cancelled_command = .{},
    } }};

    try Runtime(TestApp).replayHistoryToSink(&app, (&app).agent(), &sink, &history, &labels);

    // The same display and label the live row stores when the call starts,
    // which the compact view needs to show `Cancelled touch, sleep`.
    var cancelled_rows: usize = 0;
    for (projection.runtime.notebook.tool_details.items) |*detail| {
        const outcome = detail.outcome orelse continue;
        if (outcome != .cancelled) continue;
        cancelled_rows += 1;
        try std.testing.expectEqualStrings("touch .ready && sleep 30", detail.command_display.?);
        try std.testing.expectEqualStrings("Ran", detail.command_action_label.?);
    }
    try std.testing.expectEqual(@as(usize, 1), cancelled_rows);
}

test "cancelled command replay rejects unsafe handles without partial output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    const unsafe_handles = [_][]const u8{
        "../escape.bin",
        "/tmp/escape.bin",
        "nested/escape.bin",
    };
    for (unsafe_handles, 0..) |handle, index| {
        var call_id_buf: [32]u8 = undefined;
        const call_id = try std.mem.print(&call_id_buf, "unsafe-{d}", .{index});
        const history = [_]types.HistoryTurn{.{ .interrupted = .{
            .user = .{ .text = @constCast("cancel") },
            .tool_call = .{
                .id = call_id,
                .name = "run_command",
                .arguments_json = "{\"command\":\"slow\"}",
            },
            .cancelled_command = .{ .output_replay = .{ .available = .{
                .handle = handle,
                .framed_bytes = 32,
            } } },
        } }};
        try Runtime(TestApp).replayHistory(&app, (&app).agent(), &history);
    }

    try std.testing.expectEqual(unsafe_handles.len, app.completed_tool_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_writes.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.command_output_flush_count);
    try std.testing.expectEqual(unsafe_handles.len, app.cancelled_command_detail_count);
    try std.testing.expect(!app.cancelled_command_replayed_output);
    try std.testing.expectEqual(unsafe_handles.len, app.historical_tool_detail_entry_ids.items.len);
}

test "authoritative cancelled replay survives history insertion failure" {
    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    // The turn is open on disk while its command runs (D44).
    try app.agent().session_persistence.v2.?.beginTurn();
    const capability = Runtime(TestApp).childCapability((&app).agent()).?;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    const capture = try command_replay_store.Capture.create(
        capture_alloc,
        1,
        capability,
    );
    capture.setPolicyBeforeCapture(.required);
    try capture.appendAcceptedRequired(
        capture_alloc,
        .stdout,
        "externally owned\n",
    );
    const descriptor = (try capture.retainRequired(capture_alloc)) orelse
        return error.TestExpectedReplay;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .interrupted = .{
            .user = .{ .text = @constCast("cancel") },
            .tool_call = .{
                .id = "failed-external-insert",
                .name = "terminal",
                .arguments_json = "{\"action\":\"exec\",\"command\":\"slow\",\"timeout_ms\":600000}",
            },
            .cancelled_command = .{
                .output_replay = .{ .available = descriptor },
            },
        } }),
    );
    const page = try command_replay_store.readAgentPageManaged(
        alloc,
        capability,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "externally owned") != null);
}

test "context checkpoint persists before releasing summarized model memory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    const first = try session_runtime.makeAssistantTurn(alloc, "first", "one");
    defer session_runtime.freeHistoryTurn(alloc, first);
    const second = try session_runtime.makeAssistantTurn(alloc, "second", "two");
    defer session_runtime.freeHistoryTurn(alloc, second);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), first);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), second);
    const summary: types.CompactedSummaryHistoryTurn = .{
        .summary = @constCast("<context_handoff>both turns</context_handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 1,
    };
    try Runtime(TestApp).commitContextCompaction(&app, (&app).agent(), summary, null, null);

    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    var restored = try reopenSaved(&app);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), restored.history.len);
    try std.testing.expect(restored.history[0] == .compacted_summary);
}

test "handle-free conversation result is externalized before live commit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    var calls = [_]types.ToolCall{.{
        .id = "missing-artifact",
        .name = "shell",
        .arguments_json = "{\"command\":\"printf done\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("missing-artifact"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("done"),
        .output_bytes = 4,
        .stored_output_bytes = 4,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &calls,
        .tool_results = &results,
    }};

    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), .{ .assistant = .{
        .user = .{ .text = @constCast("run it") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } });
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    const live_result = app.agent().session.agent.history.items[0].assistant.execution
        .tool_steps[0].tool_results[0];
    try std.testing.expect(live_result.output_handle != null);
    const session_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(session_id);
    Runtime(TestApp).closeWritableSession(&app, (&app).agent());
    const resumed = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = session_id }, paths.workspace, .app);
    defer resumed.close();
    var restored = try resumed.restore(alloc);
    defer restored.deinit(alloc);
    const stored_result = restored.history[0].assistant.execution
        .tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(
        live_result.output_handle.?,
        stored_result.output_handle.?,
    );
    const stored = try result_store.readByRangeManaged(
        alloc,
        try resumed.childCapability(),
        live_result.output_handle.?,
        0,
        64,
    );
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "done") != null);
}

const SnapshotOwnershipProbe = struct {
    transfers: usize = 0,

    fn retain(_: *anyopaque) void {}

    fn release(_: *anyopaque) void {}

    fn transfer(raw: *anyopaque) void {
        const self: *SnapshotOwnershipProbe = @ptrCast(@alignCast(raw));
        self.transfers += 1;
    }

    fn handle(self: *SnapshotOwnershipProbe) types.SnapshotFileOwnership {
        return .{
            .ctx = self,
            .retain_fn = retain,
            .release_fn = release,
            .transfer_fn = transfer,
        };
    }
};

test "appendFinishedPrompt transfers snapshot ownership after history acceptance" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/tmp/workspace");
    defer app.deinit();
    var probe = SnapshotOwnershipProbe{};

    try Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("inspect") },
            .assistant = @constCast("done"),
        } },
        .summary = .{
            .started_at_ms = 100,
            .completed_at_ms = 250,
            .turn_duration_ms = 150,
            .token_progress = .{ .input_tokens = 2, .output_tokens = 3 },
        },
        .snapshot_file_ownership = probe.handle(),
    });

    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqual(
        @as(?types.TurnSummary, .{
            .started_at_ms = 100,
            .completed_at_ms = 250,
            .turn_duration_ms = 150,
            .token_progress = .{ .input_tokens = 2, .output_tokens = 3 },
        }),
        types.historyTurnSummary(app.agent().session.agent.history.items[0]),
    );
    try std.testing.expectEqual(@as(usize, 1), probe.transfers);
}

test "appendFinishedPrompt gives the worker the turn it committed, with its snapshot files and the history limit" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/tmp/workspace");
    defer app.deinit();
    var probe = SnapshotOwnershipProbe{};

    try Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("inspect") },
            .assistant = @constCast("done"),
        } },
        .snapshot_file_ownership = probe.handle(),
    });

    const worker = &app.agent().worker;
    try std.testing.expectEqual(@as(usize, 1), worker.acknowledgements_with_turn);
    try std.testing.expectEqual(@as(usize, 0), worker.acknowledgements_without_turn);
    try std.testing.expectEqualStrings("done", worker.acknowledged_answer.?);
    try std.testing.expect(worker.acknowledged_ownership);
    try std.testing.expectEqual(@as(usize, 8), worker.acknowledged_history_limit);
}

test "appendFinishedPrompt acknowledges a turn it could not commit without the turn" {
    const alloc = testing_allocator.no_resize;
    var app = try TestApp.init(alloc, "/tmp/workspace");
    defer app.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("inspect") },
                .assistant = @constCast("done"),
            } },
        }),
    );

    // Nothing was added to history, so the worker is not told of a turn, and
    // the mail it holds for the commit still goes on.
    const worker = &app.agent().worker;
    try std.testing.expectEqual(@as(usize, 0), worker.acknowledgements_with_turn);
    try std.testing.expectEqual(@as(usize, 1), worker.acknowledgements_without_turn);
}

test "appendFinishedPrompt does not transfer snapshot ownership when history insertion fails" {
    const alloc = testing_allocator.no_resize;
    var app = try TestApp.init(alloc, "/tmp/workspace");
    defer app.deinit();
    var probe = SnapshotOwnershipProbe{};
    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("inspect") },
                .assistant = @constCast("done"),
            } },
            .snapshot_file_ownership = probe.handle(),
        }),
    );

    try std.testing.expectEqual(@as(usize, 0), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(usize, 0), probe.transfers);
}

test "appendFinishedPrompt keeps the session alive when the turn cannot be saved" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    // A finished turn whose file evidence carries an empty path: the
    // conversation validator rejects the write with InvalidConversationEvent.
    var evidence = [_]types.FileEvidence{.{
        .path = @constCast(""),
        .tool_call_id = @constCast("call_poison"),
        .tool_name = @constCast("grep_files"),
        .action = .search,
        .status = .success,
    }};
    const poisoned = types.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("done"),
        .execution = .{ .files = evidence[0..] },
    } };

    try Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{ .turn = poisoned });

    // The turn stays in memory and the process keeps running.
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    // The failure is latched for shutdown reporting.
    try std.testing.expectEqual(
        @as(?anyerror, error.InvalidConversationEvent),
        app.agent().session_persistence.shutdown_failure,
    );
    // The user sees a warning instead of a disappearing process.
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "Couldn't save this turn") != null);

    // A later clean turn still persists; the writer is not latched shut.
    const clean = try session_runtime.makeAssistantTurn(alloc, "next", "fine");
    defer session_runtime.freeHistoryTurn(alloc, clean);
    try Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), .{ .turn = clean });

    try std.testing.expectEqual(@as(usize, 2), app.agent().session.historyLen());
    // Only the clean turn is saved.
    var restored = try reopenSaved(&app);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), restored.history.len);
    try std.testing.expectEqualStrings("next", restored.history[0].assistant.user.text);
}

/// Saves each workspace capture as a real item named by `label` and its
/// phase, such as `A-start`, so a test can read which turn holds it.
const CaptureLabelRecorder = struct {
    var label: []const u8 = "";

    fn record(context: turn_capture.Context, turn: session_adapter.Session.CaptureTurn, phase: @import("../workspace/capture_store.zig").Phase, lock: *std.Io.Mutex, trigger_tool: ?[]const u8, skip: ?@import("../workspace/workspace_capture.zig").Reason) void {
        _ = .{ trigger_tool, skip };
        var buf: [64]u8 = undefined;
        const payload = std.mem.print(&buf, "{{\"capture\":\"{s}-{t}\"}}", .{ label, phase }) catch return;
        lock.lockUncancelable(io_mod.getIo());
        defer lock.unlock(io_mod.getIo());
        _ = context.session.saveWorkspaceCapture(turn, payload, switch (phase) {
            .start => .start,
            .end => .end,
        }) catch {};
    }
};

test "the app commits each finished prompt with the capture token it carries, even when two turns end before the first commit" {
    if (comptime !turn_capture.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    const persistence = &app.agent().session_persistence;
    const v2 = persistence.v2.?;
    const captures = &persistence.turn_capture;
    captures.recorder = &CaptureLabelRecorder.record;
    const context: turn_capture.Context = .{ .session = v2, .home = "/nonexistent-fx-test-home", .path = paths.workspace, .alloc = std.heap.c_allocator };

    // Prompt A's answer is still paced when B arrives as steering after A's
    // end capture, and C after B's, before the UI commits A. The worker sets
    // each finished prompt's token from its end capture.
    const prompts = [_][]const u8{ "A", "B", "C" };
    var finished: [prompts.len]types.FinishedPrompt = undefined;
    var turns: [prompts.len]types.HistoryTurn = undefined;
    var made: usize = 0;
    defer for (turns[0..made]) |turn| session_runtime.freeHistoryTurn(alloc, turn);
    for (prompts, &finished, &turns, 0..) |name, *prompt, *turn, index| {
        captures.begin(context, index == 0);
        CaptureLabelRecorder.label = name;
        captures.start(context, &persistence.write_mutex);
        const token = captures.end(context, &persistence.write_mutex).?;
        turn.* = try session_runtime.makeAssistantTurn(alloc, name, "ok");
        made += 1;
        prompt.* = .{ .turn = turn.*, .capture_turn = @backingInt(token) };
    }
    for (finished) |prompt| try Runtime(TestApp).appendFinishedPrompt(&app, (&app).agent(), prompt);

    // A's captures were dropped when C began, so A's commit writes none;
    // B and C each write their own, never the next turn's.
    const log_path = try std.Io.Dir.path.join(alloc, &.{ v2.store.home, ".fx", "sessions", "v2", v2.id(), "log.jsonl" });
    defer alloc.free(log_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    var owner: [prompts.len]usize = @splat(0);
    var committed: usize = 0;
    var pending: [prompts.len]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "turn_committed") != null) {
            committed += 1;
            for (&pending, &owner) |*held, *turn| if (held.*) {
                turn.* = committed;
                held.* = false;
            };
        } else if (std.mem.find(u8, line, "turn_interrupted") != null) {
            pending = @splat(false);
        } else if (std.mem.find(u8, line, "workspace_capture") != null) {
            for (prompts, &pending) |name, *held| {
                var needle_buf: [8]u8 = undefined;
                if (std.mem.find(u8, line, try std.mem.print(&needle_buf, "{s}-", .{name})) != null) held.* = true;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 3), committed);
    try std.testing.expectEqual([_]usize{ 0, 2, 3 }, owner);
}

test "an app agent's captures stop for its cancel, not for a steer that interrupts the model" {
    const App = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
    };
    const alloc = std.testing.allocator;
    var app: App = .{};
    const worker = &app.main_agent.worker;
    defer worker.deinit(alloc);
    const flag = Runtime(App).captureCancelFlag(&app.main_agent).?;
    try std.testing.expect(worker.beginDirectProcessing(41));
    // A follow-up typed during the start capture interrupts the model, but
    // the capture keeps running.
    try worker.admitInteractivePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "follow-up"),
        .images = &.{},
        .model = try alloc.dupe(u8, "model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    });
    try std.testing.expect(worker.isCancelRequested());
    try std.testing.expect(!flag.load(.seq_cst));
    // The user's Ctrl+C stops it.
    worker.requestInteractiveCancel(.ask);
    try std.testing.expect(flag.load(.seq_cst));
    worker.finishProcessing();
}

test "appendHistoryTurn preserves canonical turns above the context limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    app.agent().session.max_history_turns = 2;
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    const users = [_][]const u8{ "one", "two", "three" };
    const assistants = [_][]const u8{ "first", "second", "third" };
    for (users, assistants) |user, assistant| {
        const turn = try session_runtime.makeAssistantTurn(alloc, user, assistant);
        defer session_runtime.freeHistoryTurn(alloc, turn);
        try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), turn);
    }

    var loaded = try reopenSaved(&app);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), loaded.history.len);
    try std.testing.expectEqualStrings("one", loaded.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("three", loaded.history[2].assistant.user.text);
}

test "session picker refuses activation while a response is active" {
    const alloc = std.testing.allocator;
    var app = try TestApp.init(alloc, "/workspace");
    defer app.deinit();
    app.agent().stream.active = true;

    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());

    try std.testing.expect(!app.agent().session_persistence.session_picker.active);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "unavailable") != null);
}

test "session picker reopen keeps the loaded page visible while refreshing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("cached prompt") },
        .assistant = @constCast("cached response"),
    } }};
    const cached_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(cached_session_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);
    try std.testing.expectEqual(.ready, app.agent().session_persistence.session_picker.load_state);
    try std.testing.expectEqualStrings(
        cached_session_id,
        app.agent().session_persistence.session_picker.selectedId(app.input_runtime.edit_state.input.items).?,
    );

    Runtime(TestApp).cancelSessionPicker(&app, (&app).agent());
    // Another fx saves a session.
    var other = try TestApp.init(alloc, paths.workspace);
    defer other.deinit();
    try configureTestPreferences(&other);
    try Runtime(TestApp).initializePersistence(&other, (&other).agent(), true);
    const external_session_id = try writeSessionFixture(&other, &history);
    defer alloc.free(external_session_id);
    {
        // Another fx renames the session.
        const renamed = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = cached_session_id }, paths.workspace, .app);
        defer renamed.close();
        try renamed.rename("renamed externally");
    }
    app.agent().session_persistence.session_picker_cache.loaded_at_ns = 0;
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());

    try std.testing.expectEqual(.ready, app.agent().session_persistence.session_picker.load_state);
    try std.testing.expectEqualStrings(
        cached_session_id,
        app.agent().session_persistence.session_picker.selectedId(app.input_runtime.edit_state.input.items).?,
    );
    try waitForSessionPickerPrewarm(&app);
    const picker = &app.agent().session_persistence.session_picker;
    try std.testing.expectEqual(@as(usize, 2), picker.summaries.items.len);
    try std.testing.expectEqualStrings(cached_session_id, picker.selectedId("").?);
    const renamed = session_catalog.summaryAt(picker.summaries.items, "renamed externally", 0);
    try std.testing.expect(renamed != null);
    try std.testing.expectEqualStrings(cached_session_id, renamed.?.id);

    Runtime(TestApp).cancelSessionPicker(&app, (&app).agent());
    {
        // Another fx deletes the session.
        try app.agent().session_persistence.v2_store.?.manager.delete(external_session_id);
    }
    app.agent().session_persistence.session_picker_cache.loaded_at_ns = 0;
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerPrewarm(&app);
    try std.testing.expectEqual(@as(usize, 1), picker.summaries.items.len);
    try std.testing.expectEqualStrings(cached_session_id, picker.selectedId("").?);
}

test "session picker refresh preserves selection and loaded pagination" {
    const alloc = std.testing.allocator;
    var cache: SessionPickerCatalogCache = .{};
    defer cache.catalog.deinit(alloc);
    var picker: SessionPicker = .{ .active = true };
    defer picker.deinit(alloc);

    for ([_][]const u8{ "one", "two", "three" }, 0..) |id, index| {
        var summary = try session_summary_codec.cloneSessionSummary(alloc, .{
            .id = @constCast(id),
            .created_at_ms = 1,
            .updated_at_ms = @intCast(3 - index),
            .conversation_language = .literal("en"),
            .history_len = 1,
            .workspace_root = @constCast("/workspace"),
        });
        errdefer summary.deinit(alloc);
        try cache.catalog.summaries.append(alloc, summary);
    }
    try applySessionPickerCatalogPage(&picker, alloc, &cache, "/workspace", "", null, 1, false);
    try applySessionPickerCatalogPage(&picker, alloc, &cache, "/workspace", "", picker.continuation.?.view(), 1, true);
    picker.selected = 1;
    try std.testing.expectEqualStrings("two", picker.selectedId("").?);

    var added = try session_summary_codec.cloneSessionSummary(alloc, .{
        .id = @constCast("new"),
        .created_at_ms = 4,
        .updated_at_ms = 4,
        .conversation_language = .literal("en"),
        .history_len = 1,
        .workspace_root = @constCast("/workspace"),
    });
    cache.catalog.summaries.insert(alloc, 0, added) catch |err| {
        added.deinit(alloc);
        return err;
    };
    try applySessionPickerCatalogPage(&picker, alloc, &cache, "/workspace", "", null, 1, false);
    try std.testing.expectEqual(@as(usize, 3), picker.summaries.items.len);
    try std.testing.expectEqual(@as(usize, 2), picker.selected);
    try std.testing.expectEqualStrings("two", picker.selectedId("").?);
    try std.testing.expectEqualStrings("two", picker.continuation.?.id);

    try applySessionPickerCatalogPage(&picker, alloc, &cache, "/workspace", "", picker.continuation.?.view(), 1, true);
    try std.testing.expectEqual(@as(usize, 4), picker.summaries.items.len);
    try std.testing.expectEqualStrings("three", picker.summaries.items[3].id);
    try std.testing.expect(!picker.has_more);
    try std.testing.expectEqualStrings("two", picker.selectedId("").?);
}

test "session picker loads on demand and shares one catalog across workspace views" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("prewarmed prompt") },
        .assistant = @constCast("prewarmed response"),
    } }};
    const prewarmed_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(prewarmed_session_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    try std.testing.expect(!app.agent().session_persistence.session_picker_cache.ready);
    try std.testing.expect(app.agent().session_persistence.session_picker_load.task == null);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerPrewarm(&app);
    try std.testing.expectEqual(.ready, app.agent().session_persistence.session_picker.load_state);
    try std.testing.expectEqualStrings(
        prewarmed_session_id,
        app.agent().session_persistence.session_picker.selectedId(app.input_runtime.edit_state.input.items).?,
    );
    try std.testing.expect(try Runtime(TestApp).toggleSessionPickerScope(&app, (&app).agent()));
    try std.testing.expectEqual(.ready, app.agent().session_persistence.session_picker.load_state);
    try std.testing.expectEqual(SessionPickerScope.all_workspaces, app.agent().session_persistence.session_picker.scope);
    try std.testing.expectEqualStrings(
        prewarmed_session_id,
        app.agent().session_persistence.session_picker.selectedId(app.input_runtime.edit_state.input.items).?,
    );
}

test "session picker reuses a held catalog after resize and workspace switch" {
    const alloc = std.testing.allocator;
    const catalog_alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    for ([_]bool{ false, true }) |finished_before_switch| {
        var app = try TestApp.init(alloc, paths.workspace);
        defer app.deinit();
        try configureTestPreferences(&app);
        try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
        try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
        try app.input_runtime.edit_state.input.appendSlice(alloc, "saved");

        const loader = &app.agent().session_persistence.session_picker_load;
        const generation = loader.allocateGeneration();
        const held = try createHeldSessionPickerTask(
            generation,
            app.agent().session_persistence.v2.?.id(),
            app.agent().session_persistence.v2_store.?,
        );
        loader.task = held;
        held.catalog = .{};
        for (0..100) |index| {
            var id_buffer: [32]u8 = undefined;
            const id = try std.mem.print(&id_buffer, "saved-{d}", .{index});
            var summary = try session_summary_codec.cloneSessionSummary(catalog_alloc, .{
                .id = @constCast(id),
                // The composer text "saved" searches the titles.
                .title = @constCast(id),
                .workspace_root = if (index % 2 == 0) paths.workspace else @constCast("/foreign-workspace"),
                .created_at_ms = 1,
                .updated_at_ms = @intCast(100 - index),
                .conversation_language = .literal("en"),
                .history_len = 1,
            });
            held.catalog.?.summaries.append(catalog_alloc, summary) catch |err| {
                summary.deinit(catalog_alloc);
                return err;
            };
        }
        try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
        const picker = &app.agent().session_persistence.session_picker;
        try std.testing.expect(picker.isLoading());
        held.done.store(finished_before_switch, .release);
        app.shell.layout.rows = 80;
        try std.testing.expect(try Runtime(TestApp).toggleSessionPickerScope(&app, (&app).agent()));
        try std.testing.expect(loader.task == held);
        try std.testing.expect(loader.pending == null);
        try std.testing.expectEqual(generation, picker.generation);
        try std.testing.expect(!held.abandoned);
        try std.testing.expect(!held.cancel_requested.load(.acquire));

        held.done.store(true, .release);
        try Runtime(TestApp).pollSessionPicker(&app, (&app).agent());
        try std.testing.expectEqual(SessionPickerScope.all_workspaces, picker.scope);
        try std.testing.expectEqual(.ready, picker.load_state);
        try std.testing.expectEqual(resumePageLimitForRows(80), picker.summaries.items.len);
        try std.testing.expect(picker.has_more);
        try std.testing.expectEqualStrings("saved", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("/foreign-workspace", picker.summaries.items[1].workspace_root.?);
        try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    }
}

test "session picker keeps the visible scope when a stale catalog completes" {
    const alloc = std.testing.allocator;
    const catalog_alloc = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    var all_catalog: session_catalog_cache.ActionableSessionCatalog = .{};
    defer all_catalog.deinit(catalog_alloc);
    try all_catalog.summaries.append(catalog_alloc, .{
        .id = try catalog_alloc.dupe(u8, "foreign-session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .workspace_root = try catalog_alloc.dupe(u8, "/foreign-workspace"),
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    });

    const active_id = app.agent().session_persistence.v2.?.id();
    try app.agent().session_persistence.session_picker_cache.install(
        &all_catalog,
        active_id,
    );

    try Runtime(TestApp).openAllSessionPicker(&app, (&app).agent());
    const picker = &app.agent().session_persistence.session_picker;
    try std.testing.expectEqual(SessionPickerScope.all_workspaces, picker.scope);
    try std.testing.expectEqual(.ready, picker.load_state);

    const stale = try createHeldSessionPickerTask(
        picker.generation,
        active_id,
        app.agent().session_persistence.v2_store.?,
    );
    stale.catalog = .{};
    try stale.catalog.?.summaries.append(catalog_alloc, .{
        .id = try catalog_alloc.dupe(u8, "stale-foreign-session"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .workspace_root = try catalog_alloc.dupe(u8, "/foreign-workspace"),
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    });
    stale.done.store(true, .release);
    app.agent().session_persistence.session_picker_load.task = stale;

    try std.testing.expect(try Runtime(TestApp).toggleSessionPickerScope(&app, (&app).agent()));
    try std.testing.expectEqual(SessionPickerScope.current_workspace, picker.scope);
    try std.testing.expectEqual(@as(usize, 0), picker.summaries.items.len);

    try Runtime(TestApp).pollSessionPicker(&app, (&app).agent());
    try std.testing.expectEqual(SessionPickerScope.current_workspace, picker.scope);
    try std.testing.expectEqual(@as(usize, 0), picker.summaries.items.len);
}

test "session picker current mode filters workspace and all mode includes every workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-a");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-b");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-a");
    defer alloc.free(workspace_a);
    const workspace_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-b");
    defer alloc.free(workspace_b);

    const home = try TestHome.install(alloc, home_path);
    defer home.deinit();

    var app = try TestApp.init(alloc, workspace_a);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history_a = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("alpha workspace prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const history_b = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("beta workspace prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const workspace_a_session_id = try writeSessionFixture(&app, &history_a);
    defer alloc.free(workspace_a_session_id);
    {
        var app_b = try TestApp.init(alloc, workspace_b);
        defer app_b.deinit();
        try configureTestPreferences(&app_b);
        try Runtime(TestApp).initializePersistence(&app_b, (&app_b).agent(), true);
        alloc.free(try writeSessionFixture(&app_b, &history_b));
    }

    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);
    const picker = &app.agent().session_persistence.session_picker;
    try std.testing.expectEqual(SessionPickerScope.current_workspace, picker.scope);
    try std.testing.expectEqual(@as(usize, 1), picker.summaries.items.len);
    try std.testing.expectEqualStrings(workspace_a_session_id, picker.summaries.items[0].id);

    Runtime(TestApp).cancelSessionPicker(&app, (&app).agent());
    try Runtime(TestApp).openAllSessionPicker(&app, (&app).agent());
    try waitForSessionPickerLoad(&app);
    try std.testing.expectEqual(SessionPickerScope.all_workspaces, picker.scope);
    try std.testing.expectEqual(@as(usize, 2), picker.summaries.items.len);
    var found_workspace_a = false;
    var found_workspace_b = false;
    for (picker.summaries.items) |summary| {
        const workspace_root = summary.workspace_root orelse continue;
        found_workspace_a = found_workspace_a or std.mem.eql(u8, workspace_root, workspace_a);
        found_workspace_b = found_workspace_b or std.mem.eql(u8, workspace_root, workspace_b);
    }
    try std.testing.expect(found_workspace_a);
    try std.testing.expect(found_workspace_b);
}

test "session picker excludes empty sessions and reports loading" {
    const alloc = std.testing.allocator;
    var picker: SessionPicker = .{ .active = true, .load_state = .loading };
    defer picker.deinit(alloc);

    try std.testing.expect(picker.isLoading());
    var empty_summary = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "empty-session"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 0,
    };
    defer empty_summary.deinit(alloc);
    try picker.appendSummary(alloc, &empty_summary);

    try std.testing.expectEqual(@as(usize, 0), picker.summaries.items.len);
}

test "session picker navigation clamps at both ends instead of wrapping" {
    const alloc = std.testing.allocator;
    var picker: SessionPicker = .{ .active = true, .load_state = .ready };
    defer picker.deinit(alloc);

    for ([_][]const u8{ "first", "second" }) |id| {
        var summary = session_store.SessionSummary{
            .id = try alloc.dupe(u8, id),
            .created_at_ms = 0,
            .updated_at_ms = 0,
            .conversation_language = session_runtime.ConversationLanguage.literal("en"),
            .history_len = 1,
        };
        defer summary.deinit(alloc);
        try picker.appendSummary(alloc, &summary);
    }

    // At the top, moving up stays on the first item (no wrap to the last).
    try std.testing.expect(picker.moveVisibleItems("", -1, 2));
    try std.testing.expectEqual(@as(usize, 0), picker.selected);

    // At the bottom, moving down stays on the last item (no wrap to the first).
    picker.selected = 1;
    try std.testing.expect(picker.moveVisibleItems("", 1, 2));
    try std.testing.expectEqual(@as(usize, 1), picker.selected);
}

test "a session picker move starts from the rows a short terminal draws" {
    const alloc = std.testing.allocator;
    var picker: SessionPicker = .{ .active = true, .load_state = .ready };
    defer picker.deinit(alloc);
    for ([_][]const u8{ "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9" }) |id| {
        var summary = session_store.SessionSummary{
            .id = try alloc.dupe(u8, id),
            .created_at_ms = 0,
            .updated_at_ms = 0,
            .conversation_language = session_runtime.ConversationLanguage.literal("en"),
            .history_len = 1,
        };
        defer summary.deinit(alloc);
        try picker.appendSummary(alloc, &summary);
    }

    // Opened on the fifth session with six rows, the window starts at 0;
    // three rows draw it from the third. Up stays inside the drawn rows.
    picker.selected = 4;
    picker.window_start = 0;
    try std.testing.expect(picker.moveVisibleItems("", -1, 3));
    try std.testing.expectEqual(@as(usize, 3), picker.selected);
    try std.testing.expectEqual(@as(usize, 2), picker.window_start);
}

test "session picker selects the first visible session from a loaded page" {
    try std.testing.expectEqual(
        @as(usize, 10),
        selectionAfterLoadedPage(10, 20, true),
    );
    try std.testing.expectEqual(
        @as(usize, 10),
        selectionAfterLoadedPage(10, 10, true),
    );
    try std.testing.expectEqual(
        @as(usize, 9),
        selectionAfterLoadedPage(10, 10, false),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        selectionAfterLoadedPage(0, 0, false),
    );
}

test "session picker clears selection feedback when the target context changes" {
    const alloc = std.testing.allocator;
    var picker: SessionPicker = .{ .active = true, .load_state = .ready };
    defer picker.deinit(alloc);

    var first = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "first"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer first.deinit(alloc);
    try picker.appendSummary(alloc, &first);

    var second = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "second"),
        .created_at_ms = 0,
        .updated_at_ms = 0,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer second.deinit(alloc);
    try picker.appendSummary(alloc, &second);

    picker.selection_failure = .open_elsewhere;
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, picker.selection_failure.?);
    try std.testing.expect(picker.moveVisibleItems("", 1, 2));
    try std.testing.expectEqual(@as(usize, 1), picker.selected);
    try std.testing.expectEqual(@as(?session_catalog.ResumeFailure, null), picker.selection_failure);

    picker.selection_failure = .unavailable;
    picker.resetForQuery();
    try std.testing.expectEqual(@as(usize, 0), picker.selected);
    try std.testing.expectEqual(@as(?session_catalog.ResumeFailure, null), picker.selection_failure);
}

test "session picker summary append releases ownership when cloning fails" {
    const alloc = testing_allocator.no_resize;
    var summary = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "allocation-failure"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer summary.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(alloc, .{
        .fail_index = 0,
    });
    var picker: SessionPicker = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        picker.appendSummary(failing.allocator(), &summary),
    );
    try std.testing.expectEqual(@as(usize, 0), picker.summaries.items.len);
    picker.deinit(failing.allocator());
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "session picker discards a held stale request after cancellation and reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved prompt") },
        .assistant = @constCast("saved response"),
    } }};
    const reopened_session_id = try writeSessionFixture(&app, &history);
    defer alloc.free(reopened_session_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    var picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.generation = 41;
    var old_summary = session_store.SessionSummary{
        .id = try alloc.dupe(u8, "old-continuation"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .history_len = 1,
    };
    defer old_summary.deinit(alloc);
    try picker.appendSummary(alloc, &old_summary);

    const held = try createHeldSessionPickerTask(
        picker.generation,
        app.agent().session_persistence.v2.?.id(),
        app.agent().session_persistence.v2_store.?,
    );
    held.failure = error.SessionStoreUnavailable;
    app.agent().session_persistence.session_picker_load.task = held;

    Runtime(TestApp).cancelSessionPicker(&app, (&app).agent());
    try std.testing.expect(!picker.active);
    try std.testing.expectEqual(@as(usize, 0), picker.summaries.items.len);
    try std.testing.expect(held.abandoned);
    try std.testing.expect(held.cancel_requested.load(.acquire));
    try std.testing.expect(app.agent().session_persistence.session_picker_load.matchingInitialGeneration(
        app.agent().session_persistence.v2.?.id(),
    ) == null);
    try std.testing.expectEqualStrings(app.agent().session_persistence.v2.?.id(), held.request.active_id.?);

    try Runtime(TestApp).openSessionPicker(&app, (&app).agent());
    const reopened_generation = picker.generation;
    try std.testing.expect(picker.active);
    try std.testing.expect(picker.isLoading());
    try std.testing.expect(app.agent().session_persistence.session_picker_load.pending != null);
    try std.testing.expectEqual(
        reopened_generation,
        app.agent().session_persistence.session_picker_load.pending.?.generation,
    );

    held.done.store(true, .release);
    try Runtime(TestApp).pollSessionPicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try std.testing.expect(picker.isLoading());
    try waitForSessionPickerLoad(&app);

    try std.testing.expect(picker.active);
    try std.testing.expectEqual(@as(usize, 1), picker.summaries.items.len);
    try std.testing.expectEqualStrings(reopened_session_id, picker.summaries.items[0].id);
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
}

test "session picker source invalidation discards a finished catalog and pending request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    const loader = &app.agent().session_persistence.session_picker_load;
    const active_id = app.agent().session_persistence.v2.?.id();
    const held = try createHeldSessionPickerTask(loader.allocateGeneration(), active_id, app.agent().session_persistence.v2_store.?);
    loader.task = held;
    held.catalog = .{};
    held.done.store(true, .release);
    loader.pending = try SessionPickerLoad.PageRequest.init(loader.allocateGeneration(), active_id);

    Runtime(TestApp).invalidateSessionPickerCaches((&app).agent());
    try std.testing.expect(held.abandoned);
    try std.testing.expect(loader.pending == null);
    try Runtime(TestApp).pollSessionPicker(&app, (&app).agent());
    try std.testing.expect(loader.task == null);
    try std.testing.expect(!app.agent().session_persistence.session_picker_cache.ready);
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
}

test "session picker reports worker failure when the shared stop flag is set" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);

    const loader = &app.agent().session_persistence.session_picker_load;
    const generation = loader.allocateGeneration();
    const active_id = app.agent().session_persistence.v2.?.id();
    const held = try createHeldSessionPickerTask(generation, active_id, app.agent().session_persistence.v2_store.?);
    loader.task = held;
    held.failure = error.OutOfMemory;
    held.cancel_requested.store(true, .release);
    held.done.store(true, .release);
    const picker = &app.agent().session_persistence.session_picker;
    picker.active = true;
    picker.generation = generation;
    try std.testing.expectEqual(generation, loader.matchingInitialGeneration(active_id).?);

    try Runtime(TestApp).pollSessionPicker(&app, (&app).agent());
    try std.testing.expect(picker.active);
    try std.testing.expectEqual(.failed, picker.load_state);
    try std.testing.expect(!app.agent().session_persistence.session_picker_cache.ready);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "OutOfMemory") != null);
}

test "session picker page requests own the active session ID" {
    const alloc = std.testing.allocator;
    const active_id = try alloc.dupe(u8, "active-session");
    var request = try SessionPickerLoad.PageRequest.init(
        1,
        active_id,
    );
    defer request.deinit();
    alloc.free(active_id);

    try std.testing.expectEqualStrings("active-session", request.active_id.?);
}

test "persistence shutdown drops pending picker work" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    app.agent().session_persistence.session_picker_load.pending =
        try SessionPickerLoad.PageRequest.init(1, null);

    Runtime(TestApp).requestPersistenceShutdown((&app).agent());

    try std.testing.expect(app.agent().session_persistence.session_picker_load.pending == null);
}

test "persistence shutdown cancels an active picker task, and the end never waits for it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);

    const task = try createHeldSessionPickerTask(
        1,
        "active-session",
        app.agent().session_persistence.v2_store.?,
    );
    task.thread = try std.Thread.spawn(.{}, waitForPickerCancellation, .{task});
    app.agent().session_persistence.session_picker_load.task = task;

    const started_ms = io_mod.milliTimestamp();
    Runtime(TestApp).requestPersistenceShutdown((&app).agent());
    app.agent().session_persistence.session_picker_load.deinit();
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 500);
    // A listing that still ran went to the handed-off tasks; it ends once
    // its cancel lands.
    session_persistence.awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), session_persistence.handedOffTasksForTest());
}

fn createHeldSessionPickerTask(
    generation: u64,
    active_id: []const u8,
    store: *session_adapter.Store,
) !*SessionPickerLoad.Task {
    const alloc = std.heap.c_allocator;
    var request = try SessionPickerLoad.PageRequest.init(
        generation,
        active_id,
    );
    errdefer request.deinit();
    const task = try alloc.create(SessionPickerLoad.Task);
    task.* = .{ .request = request, .store = store };
    return task;
}

fn waitForPickerCancellation(task: *SessionPickerLoad.Task) void {
    // As the real listing does, after `done`: an owner's end hands a running
    // listing off, and the app's end waits for this to free it.
    defer @import("../session/hand_off.zig").noteTaskEnded();
    while (!task.cancel_requested.load(.acquire)) {
        io_mod.sleep(std.time.ns_per_ms);
    }
    task.done.store(true, .release);
}

fn waitForSessionPickerLoad(app: *TestApp) !void {
    const deadline_ms = io_mod.milliTimestamp() + 5_000;
    while (io_mod.milliTimestamp() < deadline_ms) {
        try Runtime(TestApp).pollSessionPicker(app, app.agent());
        const picker = &app.agent().session_persistence.session_picker;
        if (!picker.isLoading() and !picker.loading_more) return;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return error.TestExpectedEqual;
}

fn waitForSessionPickerOpen(app: *TestApp) !void {
    const deadline_ms = io_mod.milliTimestamp() + 5_000;
    while (io_mod.milliTimestamp() < deadline_ms) {
        try Runtime(TestApp).pollSessionPickerOpen(app, app.agent());
        if (!app.agent().session_persistence.session_picker_open.busy()) return;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return error.TestSessionOpenTimedOut;
}

fn waitForSessionPickerPrewarm(app: *TestApp) !void {
    const deadline_ms = io_mod.milliTimestamp() + 5_000;
    while (io_mod.milliTimestamp() < deadline_ms) {
        try Runtime(TestApp).pollSessionPicker(app, app.agent());
        const loader = &app.agent().session_persistence.session_picker_load;
        if (loader.task == null and loader.pending == null) return;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return error.TestExpectedEqual;
}

test "new session releases the old writer and replaces the subagent host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }

    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).enableSessionStores(&app, (&app).agent());

    const old_id = try alloc.dupe(
        u8,
        app.agent().session_persistence.v2.?.id(),
    );
    defer alloc.free(old_id);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    try std.testing.expect(!std.mem.eql(
        u8,
        old_id,
        app.agent().session_persistence.v2.?.id(),
    ));

    try std.testing.expect(app.agent().session_persistence.subagent_host != null);
}

test "renameActiveSession requires an active session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try std.testing.expectError(
        error.NoActiveSession,
        Runtime(TestApp).renameActiveSession(&app, (&app).agent(), "no session yet"),
    );
}

test "renameActiveSession saves the title with the session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).enableSessionStores(&app, (&app).agent());
    const turn = try session_runtime.makeAssistantTurn(alloc, "question", "answer");
    defer session_runtime.freeHistoryTurn(alloc, turn);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), turn);

    try Runtime(TestApp).renameActiveSession(&app, (&app).agent(), "  deploy pipeline fix  ");

    // Cached for the footer without re-reading the sidecar.
    try std.testing.expectEqualStrings(
        "deploy pipeline fix",
        Runtime(TestApp).cachedSessionTitle((&app).agent()).?,
    );

    // The tab shows the renamed title.
    try std.testing.expectEqualStrings("deploy pipeline fix", app.terminalTitleLabelText());

    var saved = try reopenSaved(&app);
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings("deploy pipeline fix", saved.title.?);
}

test "ensureCachedSessionTitle derives from the first prompt and then freezes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    // No history yet: nothing to derive.
    try Runtime(TestApp).ensureCachedSessionTitle(&app, (&app).agent());
    try std.testing.expect(Runtime(TestApp).cachedSessionTitle((&app).agent()) == null);

    try app.agent().session.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("add a session name display to the bottom status row in fx") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } });
    try Runtime(TestApp).ensureCachedSessionTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings(
        "add a session name display to the bottom",
        Runtime(TestApp).cachedSessionTitle((&app).agent()).?,
    );

    // A later turn must not move the frozen title.
    try app.agent().session.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("a totally different second prompt") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } });
    try Runtime(TestApp).ensureCachedSessionTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings(
        "add a session name display to the bottom",
        Runtime(TestApp).cachedSessionTitle((&app).agent()).?,
    );

    // A fresh session clears it.
    Runtime(TestApp).clearCachedSessionTitle(&app, (&app).agent());
    try std.testing.expect(Runtime(TestApp).cachedSessionTitle((&app).agent()) == null);
}

const TitleGenerationFakeApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: struct {
        session_title: std.ArrayList(u8) = .empty,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: Persistence = .{},
    } = .{},
    session_title_generation: bool = true,
    auth: TitleTestAuth = .{},
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
    stream_content: []const u8 = "Refactor the renderer loop",
    stream_error: ?anyerror = null,

    const TitleTestAuth = struct {
        fn gatewayCredential(_: *const TitleTestAuth) ?@import("../auth/auth_runtime.zig").GatewayCredential {
            return .{ .api_key = "test-key", .gateway_team = null, .source = .ai_gateway_api_key };
        }

        pub fn accountId(_: *const TitleTestAuth) ?[]const u8 {
            return null;
        }
    };

    fn init(alloc: Allocator, workspace_root: []const u8) !TitleGenerationFakeApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *TitleGenerationFakeApp) void {
        self.agent().session_title.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().session_persistence.deinit(self.alloc);
        // A title request still running went to the handed-off tasks, and its
        // provider reads this app, so it ends first, as in `App.deinit`.
        session_persistence.awaitHandedOffTasks(null);
        self.alloc.free(self.workspace_root);
    }

    pub fn agentStreamProvider(self: *TitleGenerationFakeApp, _: anytype) @import("../agent/stream_provider.zig").Provider {
        return .{ .context = self, .stream_fn = titleStream };
    }

    pub fn sessionTitleModel(_: *TitleGenerationFakeApp, _: anytype) ?[]const u8 {
        return "test/title-model";
    }

    fn titleStream(raw: ?*anyopaque, _: Allocator, request: @import("../agent/stream_provider.zig").ModelRequest) anyerror!@import("../agent/stream_provider.zig").Result {
        const self: *TitleGenerationFakeApp = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqualStrings("test/title-model", request.model);
        try std.testing.expectEqual(@as(usize, 1), request.messages.len);
        if (self.stream_error) |err| return err;
        try request.admission.admit();
        return .{ .completed = .{ .completion = .{
            .content = self.stream_content,
            .finish_reason = .stop,
        }, .ownership = .borrowed } };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

/// Opens a new session for the title tests, as a first prompt finds it.
fn initTitleTestSession(app: *TitleGenerationFakeApp, alloc: Allocator, root: []const u8) !void {
    _ = try app.agent().session_persistence.adoptStore(alloc, try session_adapter.Store.openFromEnv(alloc));
    var model = "test-model".*;
    app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, app.agent().session_persistence.v2_store.?, root, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    });
}

fn awaitTitleTask(app: *TitleGenerationFakeApp) !void {
    var waited_ms: i64 = 0;
    while (app.agent().session_persistence.title_generation.task != null) {
        if (waited_ms > 10_000) return error.TitleGenerationTimedOut;
        io_mod.sleep(10 * std.time.ns_per_ms);
        waited_ms += 10;
        _ = try Runtime(TitleGenerationFakeApp).pollSessionTitleGeneration(app, app.agent());
    }
}

/// Waits for the `/rename` request's thread to end, then applies it.
fn awaitTitleRename(app: *TitleGenerationFakeApp) !void {
    const task = app.agent().session_persistence.title_generation.rename_task orelse return error.TestExpectedRenameTask;
    task.join();
    _ = try Runtime(TitleGenerationFakeApp).pollSessionTitleGeneration(app, app.agent());
    try std.testing.expect(app.agent().session_persistence.title_generation.rename_task == null);
}

test "a bare /rename names the session again from its recent messages and keeps that title" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    const R = Runtime(TitleGenerationFakeApp);

    try std.testing.expectEqual(R.TitleRenameStart.nothing_to_name, try R.startTitleRename(&app, app.agent()));
    try initTitleTestSession(&app, alloc, paths.workspace);
    try std.testing.expectEqual(R.TitleRenameStart.nothing_to_name, try R.startTitleRename(&app, app.agent()));

    const first: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("https://example.slack.com/archives/C1/p1") },
        .assistant = @constCast("The thread asks for a release checklist."),
        .execution = .{},
    } };
    try app.agent().session.appendHistoryEntry(alloc, first);
    try app.agent().session_persistence.v2.?.commitTurn(first, session_runtime.ConversationLanguage.literal("en"));
    try R.ensureCachedSessionTitle(&app, app.agent());

    app.stream_content = "Release checklist";
    try std.testing.expectEqual(R.TitleRenameStart.started, try R.startTitleRename(&app, app.agent()));
    try std.testing.expectEqual(R.TitleRenameStart.already_running, try R.startTitleRename(&app, app.agent()));
    try awaitTitleRename(&app);
    try std.testing.expectEqualStrings("Release checklist", R.cachedSessionTitle(app.agent()).?);
    // The title is the person's own now: a generated first title never replaces it.
    try std.testing.expect(!try app.agent().session_persistence.v2.?.installGeneratedTitle(app.agent().session.agent.history.items, "Slack thread"));
    var saved = try reopenSaved(&app);
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings("Release checklist", saved.title.?);
}

test "a bare /rename ends with the session it names" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    const R = Runtime(TitleGenerationFakeApp);
    try initTitleTestSession(&app, alloc, paths.workspace);
    const first: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("slack thread") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } };
    try app.agent().session.appendHistoryEntry(alloc, first);
    try std.testing.expectEqual(R.TitleRenameStart.started, try R.startTitleRename(&app, app.agent()));
    R.closeWritableSession(&app, app.agent());
    try std.testing.expect(app.agent().session_persistence.title_generation.rename_task == null);
}

test "a bare /rename that gets no title keeps the old one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    const R = Runtime(TitleGenerationFakeApp);
    try initTitleTestSession(&app, alloc, paths.workspace);
    const first: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("slack thread") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } };
    try app.agent().session.appendHistoryEntry(alloc, first);
    try R.renameActiveSession(&app, app.agent(), "slack thread");

    app.stream_error = error.ConnectionRefused;
    try std.testing.expectEqual(R.TitleRenameStart.started, try R.startTitleRename(&app, app.agent()));
    try awaitTitleRename(&app);
    try std.testing.expectEqualStrings("slack thread", R.cachedSessionTitle(app.agent()).?);

    // A title the person types while one is asked for wins.
    app.stream_error = null;
    app.stream_content = "Late model title";
    try std.testing.expectEqual(R.TitleRenameStart.started, try R.startTitleRename(&app, app.agent()));
    try R.renameActiveSession(&app, app.agent(), "Typed title");
    try std.testing.expect(app.agent().session_persistence.title_generation.rename_task == null);
    _ = try R.pollSessionTitleGeneration(&app, app.agent());
    try std.testing.expectEqualStrings("Typed title", R.cachedSessionTitle(app.agent()).?);
}

test "session title generation installs the model title for a fresh session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);

    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);
    // The first turn commits while the title is generated.
    const first: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("refactor the renderer loop") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } };
    try app.agent().session.appendHistoryEntry(alloc, first);
    try app.agent().session_persistence.v2.?.commitTurn(first, session_runtime.ConversationLanguage.literal("en"));
    try awaitTitleTask(&app);

    try std.testing.expectEqualStrings(
        "Refactor the renderer loop",
        Runtime(TitleGenerationFakeApp).cachedSessionTitle((&app).agent()).?,
    );
    const session_id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(session_id);
    var saved = try reopenSaved(&app);
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings("Refactor the renderer loop", saved.title.?);

    const last = &app.agent().session_persistence.title_generation.last;
    try std.testing.expectEqual(.installed, last.status);
    try std.testing.expectEqualStrings("test/title-model", last.model());
    try std.testing.expectEqualStrings(session_id, last.sessionId());
    try std.testing.expect(last.elapsed_ms >= 0);
}

test "session title generation never overwrites a user-set title" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);

    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);

    // The first turn commits and the user renames before the task lands.
    const first: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("refactor the renderer loop") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } };
    try app.agent().session.appendHistoryEntry(alloc, first);
    try app.agent().session_persistence.v2.?.commitTurn(first, session_runtime.ConversationLanguage.literal("en"));
    try app.agent().session_persistence.v2.?.rename("My custom title");
    try awaitTitleTask(&app);

    var saved = try reopenSaved(&app);
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings("My custom title", saved.title.?);
    try std.testing.expect(Runtime(TitleGenerationFakeApp).cachedSessionTitle((&app).agent()) == null);
}

test "session title generation gates on setting, history, and prompt text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);

    // No usable text: nothing starts.
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "   ");
    try std.testing.expect(app.agent().session_persistence.title_generation.task == null);

    // Setting off: nothing starts.
    app.session_title_generation = false;
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task == null);
    app.session_title_generation = true;

    // Existing history: nothing starts.
    try app.agent().session.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("earlier prompt") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } });
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task == null);
}

test "session title generation never sends a sign-in its agent's provider does not take" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);

    // The agent runs on Codex while the app holds an AI Gateway key.
    app.selected_provider = .codex;
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task == null);

    // On AI Gateway the same key titles the session.
    app.selected_provider = .gateway;
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);
    try awaitTitleTask(&app);
}

test "session title generation starts once per session, even before a stopped turn reaches the history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);
    app.stream_content = "";

    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);
    try awaitTitleTask(&app);
    try std.testing.expectEqual(.failed, app.agent().session_persistence.title_generation.last.status);

    // The history is still empty, as when the next prompt interrupts the
    // first turn before that turn is committed.
    try std.testing.expectEqual(@as(usize, 0), app.agent().session.agent.history.items.len);
    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "now write the regression test");
    try std.testing.expect(app.agent().session_persistence.title_generation.task == null);
}

test "session title generation keeps the derived title when the provider fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);
    app.stream_content = "";

    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);
    try awaitTitleTask(&app);

    try std.testing.expect(Runtime(TitleGenerationFakeApp).cachedSessionTitle((&app).agent()) == null);

    const last = &app.agent().session_persistence.title_generation.last;
    try std.testing.expectEqual(.failed, last.status);
    try std.testing.expectEqual(session_title_generation.FailureReason.unsanitizable, last.reason.?);
    try std.testing.expectEqualStrings("test/title-model", last.model());
}

test "session title generation retains a transport failure for diagnostics" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TitleGenerationFakeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initTitleTestSession(&app, alloc, paths.workspace);
    app.stream_error = error.ConnectionRefused;

    Runtime(TitleGenerationFakeApp).maybeStartSessionTitleGeneration(&app, (&app).agent(), "refactor the renderer loop");
    try std.testing.expect(app.agent().session_persistence.title_generation.task != null);
    try awaitTitleTask(&app);

    try std.testing.expect(Runtime(TitleGenerationFakeApp).cachedSessionTitle((&app).agent()) == null);
    const last = &app.agent().session_persistence.title_generation.last;
    try std.testing.expectEqual(.failed, last.status);
    try std.testing.expectEqual(session_title_generation.FailureReason.transport_error, last.reason.?);
    try std.testing.expectEqualStrings("ConnectionRefused", last.detail);
    try std.testing.expectEqualStrings("test/title-model", last.model());
    try std.testing.expectEqualStrings(app.agent().session_persistence.v2.?.id(), last.sessionId());
    try std.testing.expect(last.elapsed_ms >= 0);
}

test "title generation load retains spawn failures and apply-time drops" {
    var load: TitleGenerationLoad = .{};
    defer load.deinit();

    load.recordSpawnFailure("sess-123", "test/title-model", error.ThreadQuotaExceeded);
    try std.testing.expectEqual(TitleGenerationLoad.Status.failed, load.last.status);
    try std.testing.expectEqual(session_title_generation.FailureReason.spawn_failed, load.last.reason.?);
    try std.testing.expectEqualStrings("ThreadQuotaExceeded", load.last.detail);
    try std.testing.expectEqualStrings("test/title-model", load.last.model());
    try std.testing.expectEqualStrings("sess-123", load.last.sessionId());

    // Apply-time drops only rewrite a successful result.
    load.recordDropped(.session_changed, "");
    try std.testing.expectEqual(TitleGenerationLoad.Status.failed, load.last.status);

    load.last.status = .installed;
    load.recordDropped(.user_title_present, "");
    try std.testing.expectEqual(TitleGenerationLoad.Status.dropped, load.last.status);
    try std.testing.expectEqual(session_title_generation.FailureReason.user_title_present, load.last.reason.?);
}

test "terminal title shows the session title once cached and falls back to build and workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try std.testing.expectEqualStrings("", app.terminalTitleLabelText());
    Runtime(TestApp).syncTerminalTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings("fx v" ++ build_options.app_version ++ " | workspace", app.terminalTitleLabelText());

    try app.selected_model.appendSlice(alloc, "zai/glm-5.2");
    Runtime(TestApp).syncTerminalTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings("fx v" ++ build_options.app_version ++ " | workspace", app.terminalTitleLabelText());

    try app.agent().session.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("wire the release notes generator") },
        .assistant = @constCast("ok"),
        .execution = .{},
    } });
    try Runtime(TestApp).ensureCachedSessionTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings(
        "wire the release notes generator",
        Runtime(TestApp).cachedSessionTitle((&app).agent()).?,
    );
    try std.testing.expectEqualStrings("wire the release notes generator", app.terminalTitleLabelText());

    app.selected_model.clearRetainingCapacity();
    try app.selected_model.appendSlice(alloc, "anthropic/claude-opus-5");
    Runtime(TestApp).syncTerminalTitle(&app, (&app).agent());
    try std.testing.expectEqualStrings("wire the release notes generator", app.terminalTitleLabelText());

    Runtime(TestApp).clearCachedSessionTitle(&app, (&app).agent());
    try std.testing.expect(Runtime(TestApp).cachedSessionTitle((&app).agent()) == null);
    try std.testing.expectEqualStrings("fx v" ++ build_options.app_version ++ " | workspace", app.terminalTitleLabelText());
}

test "cached session title drops control bytes before they reach the terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try app.selected_model.appendSlice(alloc, "provider/\x07\x1b]2;owned\x7fmodel");
    try Runtime(TestApp).setCachedSessionTitle(&app, (&app).agent(), "safe\x07\x1b]2;owned\x7ftail");
    try std.testing.expectEqualStrings(
        "safe]2;ownedtail",
        Runtime(TestApp).cachedSessionTitle((&app).agent()).?,
    );
    try std.testing.expectEqualStrings("safe]2;ownedtail", app.terminalTitleLabelText());
}

test "terminal title uses the workspace basename and handles unnamed roots" {
    const cases = [_]struct { path: []const u8, folder: []const u8 }{
        .{ .path = "/projects/fx", .folder = "fx" },
        .{ .path = "/projects/fx/", .folder = "fx" },
        .{ .path = "/projects/my project é", .folder = "my project é" },
        .{ .path = "/", .folder = "workspace" },
        .{ .path = "", .folder = "workspace" },
    };
    for (cases) |case| {
        var app = try TestApp.init(std.testing.allocator, case.path);
        defer app.deinit();
        Runtime(TestApp).syncTerminalTitle(&app, (&app).agent());
        var expected_buffer: [128]u8 = undefined;
        const expected = try std.mem.print(&expected_buffer, "fx v{s} | {s}", .{ build_options.app_version, case.folder });
        try std.testing.expectEqualStrings(expected, app.terminalTitleLabelText());
    }
}

test "terminal title shows the session title once cached and keeps model context out" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();

    try app.selected_model.appendSlice(alloc, "provider/" ++ text_utils.repeat("model", 20));
    try Runtime(TestApp).setCachedSessionTitle(&app, (&app).agent(), "session-" ++ text_utils.repeat("title", 20));

    const expected = "session-" ++ text_utils.repeat("title", 20);
    try std.testing.expectEqualStrings(expected, app.terminalTitleLabelText());
    try std.testing.expect(std.mem.find(u8, app.terminalTitleLabelText(), "model") == null);
}

test "a failed history delivery is kept for shutdown, and later turns still save" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer alloc.free(paths.home);
    defer alloc.free(paths.workspace);
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    Runtime(TestApp).recordShutdownFailure((&app).agent(), error.InputOutput);
    const turn = try session_runtime.makeAssistantTurn(alloc, "request", "answer");
    defer session_runtime.freeHistoryTurn(alloc, turn);
    try Runtime(TestApp).appendHistoryTurn(&app, (&app).agent(), turn);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqual(@as(?anyerror, error.InputOutput), app.agent().session_persistence.shutdown_failure);
    var restored = try reopenSaved(&app);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), restored.history.len);
}

test "a live session switch drops the finishes it holds, so a later report is not held" {
    const App = struct {
        alloc: Allocator = std.heap.c_allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const alloc = std.testing.allocator;
    var app: App = .{};
    defer app.pacer.deinit(app.alloc);
    defer app.agent().worker.deinit(alloc);
    const worker = &app.agent().worker;
    worker.enableCommitGate();

    // Turn A's finish was committed and acknowledged at drain while its
    // presentation stayed in the pacer; turn B's finish is still queued.
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
    try worker.pushEvent(alloc, .{ .finish_prompt = &.{ .turn = turn } });
    var taken = worker.takeEvents();
    for (taken.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
    taken.deinit(alloc);
    worker.acknowledgeFinishCommitted();
    try app.pacer.enqueue(app.alloc, "still showing");
    try std.testing.expect(app.pacer.deferFinish(@import("../../ui/assistant/pacer.zig").DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));
    try worker.pushEvent(alloc, .{ .finish_prompt = &.{ .turn = turn } });
    try std.testing.expectEqual(@as(u32, 1), worker.unacknowledged_finishes);

    // The switch cancels and clears the pacer's presentation without touching the
    // commit gate, then drops only the queued events.
    Runtime(App).beginLiveSessionCancellation(&app, (&app).agent());
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expectEqual(@as(u32, 1), worker.unacknowledged_finishes);
    worker.discardEvents(alloc);
    try std.testing.expectEqual(@as(u32, 0), worker.unacknowledged_finishes);

    // The new session's first turn finishes and is committed, and a report missed it.
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    worker.direct_steering_closed = true;
    try worker.pushEvent(alloc, .{ .finish_prompt = &.{ .turn = turn } });
    try worker.postMail(alloc, .{
        .author = .child,
        .prompt = try alloc.dupe(u8, "a report"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    });
    worker.finishProcessing();
    worker.acknowledgeFinishCommitted();
    const work = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedReportToStart;
    defer worker_runtime.freeWorkItem(alloc, work);
    try std.testing.expectEqualStrings("a report", work.prompt.prompt);
}

test "an agent's close on the input loop leaves the capture maintenance running, which only the process's end finishes" {
    if (comptime !turn_capture.supported) return error.SkipZigTest;
    const input_loop_guard = @import("../shared/input_loop_guard.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try turn_capture.HeldMaintenanceForTest.start(home);
    defer turn_capture.HeldMaintenanceForTest.end();
    var app = try Eb03SwitchApp.init(alloc, home);

    // The agent is the app's main agent, as the first instance's is when
    // `/close` closes it while another instance runs.
    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    app.deinit();
    const after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, after);
    try std.testing.expect(turn_capture.HeldMaintenanceForTest.running());
}

const Eb03SwitchApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: agents.Agent = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    terminal: shell_runtime.TerminalState = .{},
    pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    notices: std.ArrayList([]u8) = .empty,
    /// How many prompts the worker never had the next session change finds.
    drops_unstarted_prompts: usize = 0,

    fn init(alloc: Allocator, workspace_root: []const u8) !Eb03SwitchApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *Eb03SwitchApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        for (self.notices.items) |notice| self.alloc.free(notice);
        self.notices.deinit(self.alloc);
        Runtime(Eb03SwitchApp).deinitPersistence(self, self.agent());
        session_persistence.awaitHandedOffTasks(null);
        session_persistence.expectNoHandedOffTasksForTest();
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().session_title.deinit(self.alloc);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.deinit(self.alloc);
        self.agent().managed_executions.deinit();
        self.agent().change_tracker.deinit(std.heap.c_allocator);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *Eb03SwitchApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, notice.body));
    }

    pub fn clearPendingSubmissionForSessionTransition(self: *Eb03SwitchApp, target: *agents.Agent) usize {
        target.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
        defer self.drops_unstarted_prompts = 0;
        return self.drops_unstarted_prompts;
    }

    fn writeTranscriptClassified(
        self: *Eb03SwitchApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        _ = self;
        _ = text;
        _ = record;
        _ = class;
    }

    fn stopStream(self: *Eb03SwitchApp, target: *agents.Agent) void {
        _ = self;
        target.stream.active = false;
    }

    pub fn clearPendingImages(self: *Eb03SwitchApp, target: *agents.Agent) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }

    fn toolAdvertisementSet(_: *const Eb03SwitchApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn nextImageId(_: *Eb03SwitchApp, target: *agents.Agent) usize {
        return image_attachments.allocateImageId(&target.next_image_id);
    }

    pub fn peekNextImageId(_: *const Eb03SwitchApp, target: *const agents.Agent) usize {
        return target.next_image_id;
    }

    fn writeUserPromptCardWithSpacing(_: *Eb03SwitchApp, _: types.UserTurn, _: bool) !void {}
    fn writeTranscript(_: *Eb03SwitchApp, _: []const u8, _: bool) !void {}
    fn writeCompletedToolStatus(_: *Eb03SwitchApp, _: types.ToolOutcomeKind, _: []const u8, _: bool) !void {}
    fn writeCommandOutputChunk(_: *Eb03SwitchApp, _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    fn flushCommandOutputSummary(_: *Eb03SwitchApp, _: bool) !void {}
    fn pacerEmit(_: *anyopaque, _: []const u8) anyerror!void {}
    fn appendAssistantTable(_: *Eb03SwitchApp, _: assistant_presentation.TablePayload) !void {}
    fn appendAssistantCodeBlock(_: *Eb03SwitchApp, _: assistant_presentation.CodeBlockPayload) !void {}
    fn appendAssistantThematicRule(_: *Eb03SwitchApp) !void {}
    fn describeToolActionCompletedWithAdvertised(_: *Eb03SwitchApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn describeToolActionDeniedWithAdvertised(_: *Eb03SwitchApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn toolRegistry(_: *const Eb03SwitchApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }
    fn historicalToolActivityKind(_: *Eb03SwitchApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }
};

fn eb03DrainPendingInputRestore(app: anytype, agent: anytype) !void {
    const restore_test_controls = @import("restore_test_controls.zig");
    try Runtime(@TypeOf(app.*)).pollPendingInputRestore(app, agent);
    restore_test_controls.awaitRunning(&agent.session_persistence.pending_input_restore);
    try Runtime(@TypeOf(app.*)).pollPendingInputRestore(app, agent);
    if (agent.session_persistence.pending_input_restore.isActive()) {
        return error.TestPendingInputRestoreStillActive;
    }
}

fn eb03MakeQueuedPrompt(alloc: Allocator, text: []const u8) !worker_runtime.QueuedPrompt {
    return .{
        .author = .user,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

test "eb03: restore on resume into empty composer writes singular notice and withdraws after composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);

    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const id1 = try v2.recordInputAccepted("queued before crash");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    // Normal resume finds the pending record, restores it, emits notice, then withdraws it.
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("queued before crash", app.input_runtime.edit_state.input.items);
    var restore_notices: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer.") != null) {
            restore_notices += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), restore_notices);

    var remaining = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
    _ = id1;
}

test "eb03: restore on resume appends to non-empty composer and emits plural notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);

    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("first queued");
    _ = try v2.recordInputAccepted("second queued");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "existing draft");
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("existing draft\n\nfirst queued\n\nsecond queued", app.input_runtime.edit_state.input.items);
    var restore_notices: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "2 prompts you sent before fx stopped were not delivered. They are back in the composer.") != null) {
            restore_notices += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), restore_notices);
}

test "eb03: no restore on a second resume" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);

    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("restore once");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var first = try TestApp.init(alloc, paths.workspace);
    defer first.deinit();
    try Runtime(TestApp).initializePersistence(&first, (&first).agent(), true);
    const reopened_first = try session_adapter.Session.resumeSession(alloc, first.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&first, (&first).agent(), reopened_first, .session);
    try eb03DrainPendingInputRestore(&first, (&first).agent());
    try std.testing.expectEqualStrings("restore once", first.input_runtime.edit_state.input.items);
    Runtime(TestApp).closeWritableSession(&first, (&first).agent());

    var second = try TestApp.init(alloc, paths.workspace);
    defer second.deinit();
    try Runtime(TestApp).initializePersistence(&second, (&second).agent(), true);
    const reopened_second = try session_adapter.Session.resumeSession(alloc, second.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&second, (&second).agent(), reopened_second, .session);
    try eb03DrainPendingInputRestore(&second, (&second).agent());

    try std.testing.expectEqualStrings("", second.input_runtime.edit_state.input.items);
    for (second.notices.items) |notice| {
        try std.testing.expect(std.mem.find(u8, notice, "was not delivered") == null);
    }
}

test "eb03: large prompt above inline limit survives resume into composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);

    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const large_prompt = try alloc.alloc(u8, 256 * 1024 + 256);
    defer alloc.free(large_prompt);
    @memset(large_prompt, 'L');
    _ = try v2.recordInputAccepted(large_prompt);
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings(large_prompt, app.input_runtime.edit_state.input.items);
}

test "eb03: accepted_input_hooks bind, rebind after move, clear on close, and send a prompt the log cannot hold unrecorded, with trace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ paths.home, "eb03-host-failopen.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "session,worker");

    const Launch = struct {
        fn open(a: Allocator, workspace: []const u8) !Eb03SwitchApp {
            var app = try Eb03SwitchApp.init(a, workspace);
            errdefer app.deinit();
            try configureTestPreferences(&app);
            // No v2 session yet -> hooks stay unset.
            Runtime(Eb03SwitchApp).enableSessionStores(&app, app.agent());
            if (app.agent().worker.accepted_input_hooks != null) return error.TestUnexpectedHooks;
            try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
            try Runtime(Eb03SwitchApp).beginFresh(&app, app.agent(), .later, null);
            Runtime(Eb03SwitchApp).enableSessionStores(&app, app.agent());
            return app;
        }
    };

    var app = try Launch.open(alloc, paths.workspace);
    defer app.deinit();
    Runtime(Eb03SwitchApp).rebindAfterMove(&app, app.agent());
    try std.testing.expect(app.agent().worker.accepted_input_hooks != null);

    // Before turn 1 the session waits in memory with no folder for blobs, so its log cannot hold a paste above a
    // log line's limit. The prompt goes on unrecorded rather than never being sent (FXC-4089).
    const paste = try alloc.alloc(u8, 5_000_000);
    defer alloc.free(paste);
    @memset(paste, 'p');
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, paste));
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.queuedPromptCount());
    try std.testing.expectEqual(@as(?u64, null), app.agent().worker.queued_prompts.items[0].input_id);
    try std.testing.expect(app.agent().worker.unsavedInputCause() == null);

    // Valid prompt after move writes to v2 session.
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, "valid prompt"));
    var pending = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.ids.len);
    try std.testing.expectEqualStrings("valid prompt", pending.texts[0]);

    // The log refuses invalid UTF-8, and would refuse it again, so the prompt goes on unrecorded rather than
    // never being sent, and the trace holds kind and byte length, never text (FXC-4089).
    const failing_secret = "bad\xffsecret-text";
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, failing_secret));
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.queuedPromptCount());
    try std.testing.expectEqual(@as(?u64, null), app.agent().worker.queued_prompts.items[2].input_id);
    try std.testing.expect(app.agent().worker.unsavedInputCause() == null);

    Runtime(Eb03SwitchApp).closeWritableSession(&app, app.agent());
    try std.testing.expect(app.agent().worker.accepted_input_hooks == null);

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "kind=user") != null);
    try std.testing.expect(std.mem.find(u8, trace, "bytes=15") != null);
    try std.testing.expect(std.mem.find(u8, trace, "bytes=5000000 reason=cannot_hold err=TooLarge") != null);
    try std.testing.expect(std.mem.find(u8, trace, "bytes=15 reason=cannot_hold err=InvalidArgument") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=input_accepted_write_failed") == null);
    try std.testing.expect(std.mem.find(u8, trace, "secret-text") == null);
}

test "a prompt the log cannot hold goes on unrecorded, and a storage fault keeps it in the composer" {
    try std.testing.expect(logCannotHold(error.TooLarge));
    try std.testing.expect(logCannotHold(error.InvalidArgument));
    for ([_]anyerror{ error.NoSpaceLeft, error.Io, error.AccessDenied, error.ReadOnlyFileSystem, error.SessionClosed, error.InvalidTransition, error.OutOfMemory }) |fault| {
        try std.testing.expect(!logCannotHold(fault));
    }
}

test "a /new that drops prompts which had not started says once how many were not sent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&app, app.agent());

    const countNotices = struct {
        fn count(notices: []const []u8, text: []const u8) usize {
            var n: usize = 0;
            for (notices) |notice| {
                if (std.mem.eql(u8, notice, text)) n += 1;
            }
            return n;
        }
    }.count;
    const plural_notice = "Your last 3 prompts had not started, so they were not sent.";

    app.drops_unstarted_prompts = 1;
    try Runtime(Eb03SwitchApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countNotices(app.notices.items, dropped_unstarted_prompt_notice));

    // The prompts held behind the one that had not started are counted with it.
    app.drops_unstarted_prompts = 3;
    try Runtime(Eb03SwitchApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countNotices(app.notices.items, plural_notice));

    // A switch with no such prompt says nothing more.
    try Runtime(Eb03SwitchApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countNotices(app.notices.items, dropped_unstarted_prompt_notice));
    try std.testing.expectEqual(@as(usize, 1), countNotices(app.notices.items, plural_notice));
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.switch_dropped_unstarted_prompts);
}

test "eb03: /new switch keeps accepted records and shows singular and plural switch notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&app, app.agent());

    // Singular: 1 queued prompt across /new.
    const sid1 = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(sid1);
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, "stay one"));
    try Runtime(Eb03SwitchApp).newSession(&app, app.agent());

    var saw_singular = false;
    for (app.notices.items) |notice| {
        if (std.mem.eql(u8, notice, "1 queued prompt was not sent. It comes back when you reopen the session you left.")) {
            saw_singular = true;
        }
    }
    try std.testing.expect(saw_singular);

    // Plural: 2 queued prompts across /new.
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn two") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, "stay two a"));
    try app.agent().worker.admitInteractivePrompt(std.heap.c_allocator, try eb03MakeQueuedPrompt(std.heap.c_allocator, "stay two b"));
    const sid2 = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
    defer alloc.free(sid2);
    try Runtime(Eb03SwitchApp).newSession(&app, app.agent());

    var saw_plural = false;
    for (app.notices.items) |notice| {
        if (std.mem.eql(u8, notice, "2 queued prompts were not sent. They come back when you reopen the session you left.")) {
            saw_plural = true;
        }
    }
    try std.testing.expect(saw_plural);

    // Records stayed in both old sessions without withdrawal.
    Runtime(Eb03SwitchApp).closeWritableSession(&app, app.agent());
    const store = app.agent().session_persistence.v2_store.?;
    const reopened1 = try session_adapter.Session.resumeSession(alloc, store, .{ .id = sid1 }, paths.workspace, .app);
    defer reopened1.close();
    var p1 = try reopened1.pendingAcceptedInputs(alloc);
    defer p1.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), p1.ids.len);
    try std.testing.expectEqualStrings("stay one", p1.texts[0]);

    const reopened2 = try session_adapter.Session.resumeSession(alloc, store, .{ .id = sid2 }, paths.workspace, .app);
    defer reopened2.close();
    var p2 = try reopened2.pendingAcceptedInputs(alloc);
    defer p2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), p2.ids.len);
    try std.testing.expectEqualStrings("stay two a", p2.texts[0]);
    try std.testing.expectEqualStrings("stay two b", p2.texts[1]);
}

fn eb03WriteImageSnapshot(
    alloc: Allocator,
    dir: std.Io.Dir,
    root_path: []const u8,
    name: []const u8,
    id: usize,
    payload: []const u8,
) !types.ImageAttachment {
    const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root_path, "snapshots" });
    defer alloc.free(snap_dir);
    {
        var f = try dir.createFile(io_mod.getIo(), name, .{});
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(), payload);
        try f.sync(io_mod.getIo());
    }
    const src_path = try std.Io.Dir.path.join(alloc, &.{ root_path, name });
    var attachment = types.ImageAttachment{
        .id = id,
        .path = src_path,
        .media_type = try alloc.dupe(u8, "image/png"),
    };
    errdefer types.freeImageAttachment(alloc, attachment);
    try image_attachments.captureImageSnapshot(alloc, &attachment, snap_dir);
    return attachment;
}

fn eb03MakeImageQueuedPrompt(
    alloc: Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
) !worker_runtime.QueuedPrompt {
    var qp = try eb03MakeQueuedPrompt(alloc, text);
    errdefer worker_runtime.freeQueuedPrompt(alloc, qp);
    qp.images = try types.dupeImageAttachmentSlice(alloc, images);
    return qp;
}

test "eb03-b4a2: restore with matching image file attaches image and token to composer and stores no image bytes in log" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    const raw_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw_root);
    const png_bytes = "\x89PNG\r\n\x1a\nEB03_UNIQUE_IMAGE_MARKER_BYTES";
    const att = try eb03WriteImageSnapshot(alloc, tmp.dir, raw_root, "pic.png", 1, png_bytes);
    defer types.freeImageAttachment(alloc, att);

    var writer = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(Eb03SwitchApp).initializePersistence(&writer, writer.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&writer, writer.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&writer, writer.agent());
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);

    try writer.agent().worker.admitInteractivePrompt(
        std.heap.c_allocator,
        try eb03MakeImageQueuedPrompt(std.heap.c_allocator, "describe [Image #1]", &.{att}),
    );
    Runtime(Eb03SwitchApp).closeWritableSession(&writer, writer.agent());

    // Record never holds image bytes (raw or base64).
    const log_path = try std.Io.Dir.path.join(alloc, &.{ paths.home, ".fx", "sessions", "v2", sid, "log.jsonl" });
    defer alloc.free(log_path);
    var log_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), log_path, .{});
    defer log_file.close(io_mod.getIo());
    const log_bytes = try io_mod.readFileToEnd(alloc, &log_file, 1024 * 1024);
    defer alloc.free(log_bytes);
    try std.testing.expect(std.mem.find(u8, log_bytes, "EB03_UNIQUE_IMAGE_MARKER_BYTES") == null);
    try std.testing.expect(std.mem.find(u8, log_bytes, "inline_data") == null);

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(Eb03SwitchApp).installResumedV2Session(&app, app.agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    const restored_id = app.agent().pending_images.items[0].id;
    try std.testing.expectEqual(restored_id, app.input_runtime.entities.image_tokens.items[0].id);
    try std.testing.expectEqualStrings(att.snapshot_sha256.?, app.agent().pending_images.items[0].snapshot_sha256.?);
    try std.testing.expectEqualStrings(att.snapshot_path.?, app.agent().pending_images.items[0].snapshot_path.?);
    try std.testing.expectEqualStrings("image/png", app.agent().pending_images.items[0].media_type);
    const tok = app.input_runtime.entities.image_tokens.items[0].span;
    var expected_ph_buf: [32]u8 = undefined;
    const expected_ph = try image_attachments.formatImagePlaceholder(&expected_ph_buf, restored_id);
    try std.testing.expectEqualStrings(expected_ph, app.input_runtime.edit_state.input.items[tok.raw_start..tok.raw_end]);
    try std.testing.expect(app.notices.items.len >= 1);
    for (app.notices.items) |notice| {
        try std.testing.expect(std.mem.find(u8, notice, "could not be restored") == null);
    }
}

test "eb03-b4a2: restore with missing image file leaves image out and adds missing-image sentence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    const raw_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw_root);
    const att = try eb03WriteImageSnapshot(alloc, tmp.dir, raw_root, "gone.png", 1, "\x89PNG\r\n\x1a\nrest");
    defer types.freeImageAttachment(alloc, att);

    var writer = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(Eb03SwitchApp).initializePersistence(&writer, writer.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&writer, writer.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&writer, writer.agent());
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);

    try writer.agent().worker.admitInteractivePrompt(
        std.heap.c_allocator,
        try eb03MakeImageQueuedPrompt(std.heap.c_allocator, "check [Image #1]", &.{att}),
    );
    Runtime(Eb03SwitchApp).closeWritableSession(&writer, writer.agent());

    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), att.snapshot_path.?);

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(Eb03SwitchApp).installResumedV2Session(&app, app.agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqualStrings("check [Image #1]", app.input_runtime.edit_state.input.items);
    var saw_notice = false;
    for (app.notices.items) |notice| {
        if (std.mem.eql(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer. 1 image could not be restored.")) {
            saw_notice = true;
        }
    }
    try std.testing.expect(saw_notice);
}

test "eb03-b4a2: restore with hash-mismatched image files leaves them out and adds plural sentence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    const raw_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw_root);
    const att1 = try eb03WriteImageSnapshot(alloc, tmp.dir, raw_root, "a.png", 1, "\x89PNG\r\n\x1a\naaaa");
    defer types.freeImageAttachment(alloc, att1);
    const att2 = try eb03WriteImageSnapshot(alloc, tmp.dir, raw_root, "b.png", 2, "\x89PNG\r\n\x1a\nbbbb");
    defer types.freeImageAttachment(alloc, att2);

    var writer = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(Eb03SwitchApp).initializePersistence(&writer, writer.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&writer, writer.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&writer, writer.agent());
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);

    try writer.agent().worker.admitInteractivePrompt(
        std.heap.c_allocator,
        try eb03MakeImageQueuedPrompt(std.heap.c_allocator, "compare [Image #1] and [Image #2]", &.{ att1, att2 }),
    );
    Runtime(Eb03SwitchApp).closeWritableSession(&writer, writer.agent());

    // Tamper both snapshot files so SHA-256 fails.
    for ([_][]const u8{ att1.snapshot_path.?, att2.snapshot_path.? }) |snap| {
        var f = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), snap, .{ .mode = .read_write });
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(), "\x89PNG\r\n\x1a\ntampered");
        try f.sync(io_mod.getIo());
    }

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(Eb03SwitchApp).installResumedV2Session(&app, app.agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
    var saw_notice = false;
    for (app.notices.items) |notice| {
        if (std.mem.eql(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer. 2 images could not be restored.")) {
            saw_notice = true;
        }
    }
    try std.testing.expect(saw_notice);
}

test "eb03-b4d: installResumedV2Session leaves composer empty before main-loop restore" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("deferred prompt");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    app.shell.render_requests.request(.first_frame);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    for (app.notices.items) |notice| {
        try std.testing.expect(std.mem.find(u8, notice, "was not delivered") == null);
    }
    var remaining_before = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining_before.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), remaining_before.ids.len);

    // While first_frame is still pending, polling does not start or apply the restore.
    try Runtime(TestApp).pollPendingInputRestore(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.pending_input_restore.state == .queued);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // Once first_frame clears, main-loop polling runs the job, updates composer + notice, and withdraws.
    app.shell.render_requests.clearReason(.first_frame);
    try eb03DrainPendingInputRestore(&app, (&app).agent());
    try std.testing.expectEqualStrings("deferred prompt", app.input_runtime.edit_state.input.items);
    var restore_notices: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer.") != null) {
            restore_notices += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), restore_notices);
    var remaining_after = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining_after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining_after.ids.len);
}

test "eb03-b4d: stale restore result for another session is dropped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ paths.home, "eb03-b4d-stale.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "session");

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    try writer.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn a") },
        .assistant = @constCast("done a"),
    } }, types.ConversationLanguage.default());
    _ = try writer.agent().session_persistence.v2.?.recordInputAccepted("from session a");
    const sid_a = try alloc.dupe(u8, writer.agent().session_persistence.v2.?.id());
    defer alloc.free(sid_a);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    try writer.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn b") },
        .assistant = @constCast("done b"),
    } }, types.ConversationLanguage.default());
    const sid_b = try alloc.dupe(u8, writer.agent().session_persistence.v2.?.id());
    defer alloc.free(sid_b);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened_a = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid_a }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened_a, .session);
    const restore_test_controls = @import("restore_test_controls.zig");
    // Start A's background restore job, then switch to session B before it applies.
    try app.agent().session_persistence.pending_input_restore.startQueued();
    restore_test_controls.awaitRunning(&app.agent().session_persistence.pending_input_restore);
    const reopened_b = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid_b }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened_b, .session);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    for (app.notices.items) |notice| {
        try std.testing.expect(std.mem.find(u8, notice, "was not delivered") == null);
    }

    // Also test a completed task from A reaching pollPendingInputRestore after v2 switched to B.
    const reopened_a2 = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid_a }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened_a2, .session);
    try app.agent().session_persistence.pending_input_restore.startQueued();
    restore_test_controls.awaitRunning(&app.agent().session_persistence.pending_input_restore);
    // Swap the open session to B directly without clearing the completed task from A.
    Runtime(TestApp).closeWritableSession(&app, (&app).agent());
    app.agent().session_persistence.v2 = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid_b }, paths.workspace, .app);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    Runtime(TestApp).closeWritableSession(&app, (&app).agent());
    const check_a = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid_a }, paths.workspace, .app);
    defer check_a.close();
    var remaining_a = try check_a.pendingAcceptedInputs(alloc);
    defer remaining_a.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), remaining_a.ids.len);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=pending_input_restore_dropped reason=session_changed") != null);
}

test "eb03-b4d: restore arriving after user typed appends after blank line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("restored prompt");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try app.input_runtime.insertionState().insertSlice(alloc, "typed meanwhile");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("typed meanwhile\n\nrestored prompt", app.input_runtime.edit_state.input.items);
    var remaining = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
}

test "eb03-b4d: restore over a draft history browsing set aside appends to that draft" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("restored prompt");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);

    // Up recalled an entry over a typed draft, and the entry was cleared.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "browsed draft");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    // Browsing ended, so Up and Down can no longer swap the restored prompt
    // out for the draft.
    try std.testing.expectEqualStrings("browsed draft\n\nrestored prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expect(app.input_runtime.composer_history.draftView() == null);
}

/// A resumed session whose log holds one accepted prompt, "restored prompt",
/// that was never answered, with its restore still to run.
fn eb03ResumeWithRestoredPrompt(alloc: Allocator, paths: anytype, app: *TestApp) !void {
    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("restored prompt");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    try Runtime(TestApp).initializePersistence(app, app.agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(app, app.agent(), reopened, .session);
}

test "eb03-b4d: restore over a recalled history entry gives the browsed-away draft back first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    // Up recalled an entry over a typed draft, and the entry still shows.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.textReplacementState().replace(alloc, "history entry");
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "browsed draft");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    // The draft comes back and the prompt follows it, so no Up or Down can
    // swap the restored prompt out. The entry stays in history.
    try std.testing.expectEqualStrings("browsed draft\n\nrestored prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("history entry", app.input_runtime.composer_history.entryText(0).?);
}

test "eb03-b4d: restore of only unreadable prompts leaves history browsing as it was" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "browsed draft");
    var unreadable = [_]u64{424242};
    var task: session_persistence.PendingInputRestore.Task = .{
        .session_id = @constCast(app.agent().session_persistence.v2.?.id()),
        .reader = undefined,
        .pending = .{ .ids = &.{}, .texts = &.{}, .images = &.{}, .unreadable_ids = &unreadable },
    };
    try Runtime(TestApp).applyPendingInputRestore(&app, (&app).agent(), &task);

    // Nothing came back to the composer, so nothing in it changed.
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("browsed draft", app.input_runtime.composer_history.draftText().?);
}

test "eb03-b4d: restore while help holds a set-aside draft closes help and meets the draft" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    // A shortcut bound to /help set the draft aside, and "mo" is help's query.
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.openHelpMenu();
    try app.input_runtime.textReplacementState().replace(alloc, "mo");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expect(app.input_runtime.help_menu_draft == null);
    try std.testing.expectEqualStrings("keep my draft\n\nrestored prompt", app.input_runtime.edit_state.input.items);
}

test "eb03-b4d: restore over an edited recalled entry gives the browsed-away draft back first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    // Up recalled an entry over a typed draft, and the person edited it.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.textReplacementState().replace(alloc, "history entry, edited");
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "browsed draft");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    // As Down does, the edit goes and the draft comes back; the entry stays.
    try std.testing.expectEqualStrings("browsed draft\n\nrestored prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
    try std.testing.expectEqualStrings("history entry", app.input_runtime.composer_history.entryText(0).?);
}

test "eb03-b4d: restore while help holds a browsed-away draft gives the draft back first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    // History browsing set the draft aside behind an empty composer, then a
    // shortcut opened help over that state, and "mo" is help's query.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "browsed draft");
    app.input_runtime.openHelpMenu();
    try app.input_runtime.textReplacementState().replace(alloc, "mo");
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("browsed draft\n\nrestored prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(?usize, null), app.input_runtime.composer_history.activeIndex());
}

test "eb03-b4d: restore of only unreadable prompts leaves an open help menu as it was" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try eb03ResumeWithRestoredPrompt(alloc, paths, &app);

    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.openHelpMenu();
    try app.input_runtime.textReplacementState().replace(alloc, "mo");
    var unreadable = [_]u64{424242};
    var task: session_persistence.PendingInputRestore.Task = .{
        .session_id = @constCast(app.agent().session_persistence.v2.?.id()),
        .reader = undefined,
        .pending = .{ .ids = &.{}, .texts = &.{}, .images = &.{}, .unreadable_ids = &unreadable },
    };
    try Runtime(TestApp).applyPendingInputRestore(&app, (&app).agent(), &task);

    // Nothing came back to the composer, so help and its query stay.
    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("mo", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.help_menu_draft.?.edit.input.items);
}

test "eb03: restore skips pending record with deleted blob, restores others, withdraws bad id, and adds sentence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);

    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const large_prompt = try alloc.alloc(u8, 256 * 1024 + 256);
    defer alloc.free(large_prompt);
    @memset(large_prompt, 'B');
    _ = try v2.recordInputAccepted(large_prompt);
    _ = try v2.recordInputAccepted("surviving prompt");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    // Delete the blob for the large prompt.
    const blobs_rel = try std.Io.Dir.path.join(alloc, &.{ "home", ".fx", "sessions", "v2", sid, "blobs" });
    defer alloc.free(blobs_rel);
    var blobs_dir = try tmp.dir.openDir(io_mod.getIo(), blobs_rel, .{ .iterate = true });
    defer blobs_dir.close(io_mod.getIo());
    var it = blobs_dir.iterate();
    while (try it.next(io_mod.getIo())) |entry| {
        if (entry.kind == .file) try blobs_dir.deleteFile(io_mod.getIo(), entry.name);
    }

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("surviving prompt", app.input_runtime.edit_state.input.items);
    var saw_notice = false;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer. 1 prompt could not be restored.") != null) {
            saw_notice = true;
        }
    }
    try std.testing.expect(saw_notice);

    var remaining = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
}

test "eb03: failed pending input restore scan shows error notice and keeps records for retry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("keep across failed scan");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);

    // Corrupt log.jsonl in place so the open handle fails to scan, keeping the original bytes for retry.
    const log_rel = try std.Io.Dir.path.join(alloc, &.{ "home", ".fx", "sessions", "v2", sid, "log.jsonl" });
    defer alloc.free(log_rel);
    const saved_log = try tmp.dir.readFileAlloc(io_mod.getIo(), log_rel, alloc, .limited(1 << 20));
    defer alloc.free(saved_log);
    {
        var f = try tmp.dir.openFile(io_mod.getIo(), log_rel, .{ .mode = .read_write });
        defer f.close(io_mod.getIo());
        // The open input's own line: the restore reads only the lines of the
        // inputs still open, so a damaged line elsewhere doesn't stop it.
        const at = std.mem.find(u8, saved_log, "keep across failed scan").?;
        const line_start = if (std.mem.findScalarLast(u8, saved_log[0..at], '\n')) |end| end + 1 else 0;
        try f.writePositionalAll(io_mod.getIo(), "not valid json\n", line_start);
    }

    try eb03DrainPendingInputRestore(&app, (&app).agent());
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    var saw_err = false;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "Couldn't restore prompts sent before fx stopped:") != null) {
            saw_err = true;
        }
    }
    try std.testing.expect(saw_err);

    // Restore log.jsonl bytes; no input_withdrawn was written, so the next resume still finds it.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = log_rel, .data = saved_log });
    Runtime(TestApp).closeWritableSession(&app, (&app).agent());
    const retry = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    defer retry.close();
    var pending = try retry.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.ids.len);
    try std.testing.expectEqualStrings("keep across failed scan", pending.texts[0]);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "eb03: restore with FIFO at snapshot path does not block and counts image not restored" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    const raw_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw_root);
    const att = try eb03WriteImageSnapshot(alloc, tmp.dir, raw_root, "fifo.png", 1, "\x89PNG\r\n\x1a\nrest");
    defer types.freeImageAttachment(alloc, att);

    var writer = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(Eb03SwitchApp).initializePersistence(&writer, writer.agent(), true);
    try Runtime(Eb03SwitchApp).beginFresh(&writer, writer.agent(), .later, null);
    Runtime(Eb03SwitchApp).enableSessionStores(&writer, writer.agent());
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);

    try writer.agent().worker.admitInteractivePrompt(
        std.heap.c_allocator,
        try eb03MakeImageQueuedPrompt(std.heap.c_allocator, "check [Image #1]", &.{att}),
    );
    Runtime(Eb03SwitchApp).closeWritableSession(&writer, writer.agent());

    // Replace the snapshot file with a FIFO; restore must not block and must count 1 image not restored.
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), att.snapshot_path.?);
    const snap_z = try alloc.printSentinel("{s}", .{att.snapshot_path.?}, 0);
    defer alloc.free(snap_z);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(snap_z.ptr, 0o600));

    var app = try Eb03SwitchApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(Eb03SwitchApp).initializePersistence(&app, app.agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(Eb03SwitchApp).installResumedV2Session(&app, app.agent(), reopened, .session);
    try eb03DrainPendingInputRestore(&app, app.agent());

    try std.testing.expectEqualStrings("check [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.agent().pending_images.items.len);
    var saw_notice = false;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "1 prompt you sent before fx stopped was not delivered. It is back in the composer. 1 image could not be restored.") != null) {
            saw_notice = true;
        }
    }
    try std.testing.expect(saw_notice);
}

test "eb03: restore result is held while recovering and applied on first poll after handoff" {
    const alloc = std.testing.allocator;
    const restore_test_controls = @import("restore_test_controls.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("held until handoff");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);

    // Install a resume projection: its flow owes every row until its first frame commits.
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
    errdefer projection.deinit();
    _ = try projection.appendRawClassified("resumed line\n", .unknown_raw);
    try projection.finalize();
    projection.install(&app.shell);

    try app.agent().session_persistence.pending_input_restore.startQueued();
    restore_test_controls.awaitRunning(&app.agent().session_persistence.pending_input_restore);

    // Poll before the first frame commits: result must be held, composer empty, no restore notice.
    const notices_before = app.notices.items.len;
    try Runtime(TestApp).pollPendingInputRestore(&app, (&app).agent());
    try std.testing.expect(app.agent().session_persistence.pending_input_restore.isActive());
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(notices_before, app.notices.items.len);

    // The first frame's commit ends the unwritten state; next poll applies it at once.
    app.shell.flow_unwritten = false;
    try Runtime(TestApp).pollPendingInputRestore(&app, (&app).agent());
    try std.testing.expect(!app.agent().session_persistence.pending_input_restore.isActive());
    try std.testing.expectEqualStrings("held until handoff", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(notices_before + 1, app.notices.items.len);
}

test "eb03: failed restore notice still withdraws accepted inputs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    _ = try v2.recordInputAccepted("withdraw despite failed notice");
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);

    app.fail_notice_substr = "was not delivered";
    try eb03DrainPendingInputRestore(&app, (&app).agent());

    try std.testing.expectEqualStrings("withdraw despite failed notice", app.input_runtime.edit_state.input.items);
    var remaining = try app.agent().session_persistence.v2.?.pendingAcceptedInputs(alloc);
    defer remaining.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), remaining.ids.len);
}

test "a resume report names the first open instance's session once the first instance has closed" {
    const alloc = std.testing.allocator;
    const ui_program_resume = @import("../../ui/terminal/program_resume.zig");
    const Session = struct {
        id_text: []const u8,

        pub fn saved(_: *const @This()) bool {
            return true;
        }

        pub fn id(self: *const @This()) []const u8 {
            return self.id_text;
        }

        pub fn folderPath(_: *const @This(), _: std.mem.Allocator) ![]u8 {
            return error.FolderUnavailable;
        }
    };
    const Agent = struct {
        role: agents.Role = .instance,
        session_persistence: struct { v2: ?Session = null } = .{},
    };
    const Child = struct { agent: Agent };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        workspace_root: []const u8 = "/Users/example/project",
        main_agent: Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
        instances: struct { first_open: bool = true } = .{},
        program_resume: ui_program_resume.Reporter = .{},
        written: std.ArrayList(u8) = .empty,

        pub fn programResumeToken() ?[]const u8 {
            return "fx-test-resume-token-0123456789";
        }

        pub fn programResumeExecutable(_: anytype) ?[]const u8 {
            return "/Users/example/bin/fx";
        }

        pub fn writeProgramResume(self: *@This(), bytes: []const u8) void {
            self.written.appendSlice(self.alloc, bytes) catch unreachable;
        }
    };
    var second: Child = .{ .agent = .{ .session_persistence = .{ .v2 = .{ .id_text = "second-session" } } } };
    var app: FakeApp = .{
        .main_agent = .{ .session_persistence = .{ .v2 = .{ .id_text = "first-session" } } },
        .instances = .{ .first_open = false },
    };
    defer app.child_agents.deinit(alloc);
    defer app.written.deinit(alloc);
    try app.child_agents.append(alloc, &second);

    Runtime(FakeApp).reportProgramResume(&app);

    // The report carries its resume argument in base64, so the test looks for each ID's base64.
    const base64 = std.base64.standard.Encoder;
    var second_b64: [base64.calcSize("second-session".len)]u8 = undefined;
    var first_b64: [base64.calcSize("first-session".len)]u8 = undefined;
    _ = base64.encode(&second_b64, "second-session");
    _ = base64.encode(&first_b64, "first-session");
    try std.testing.expect(std.mem.find(u8, app.written.items, &second_b64) != null);
    try std.testing.expect(std.mem.find(u8, app.written.items, &first_b64) == null);
}

test "the Rex resume rule notice reaches the open instance once the first instance has closed" {
    const alloc = std.testing.allocator;
    const Outcome = enum { added, unchanged };
    const RexRule = struct {
        outcome: ?Outcome = null,

        pub fn takeOutcome(self: *@This()) ?Outcome {
            const outcome = self.outcome;
            self.outcome = null;
            return outcome;
        }
    };
    const Child = struct { agent: agents.Agent };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
        instances: struct { first_open: bool = true } = .{},
        rex_rule: RexRule = .{},
    };
    var second: Child = .{ .agent = .{} };
    var app: FakeApp = .{ .instances = .{ .first_open = false }, .rex_rule = .{ .outcome = .added } };
    defer app.child_agents.deinit(alloc);
    try app.child_agents.append(alloc, &second);

    Runtime(FakeApp).noticeRexRule(&app);

    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    var events = second.agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("fx added its Rex resume rule", events.items[0].semantic_notice.body);
}

test "the Rex resume rule notice is dropped, and main takes none, when no instance is open" {
    const alloc = std.testing.allocator;
    const Outcome = enum { added, unchanged };
    const RexRule = struct {
        outcome: ?Outcome = null,

        pub fn takeOutcome(self: *@This()) ?Outcome {
            const outcome = self.outcome;
            self.outcome = null;
            return outcome;
        }
    };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*struct { agent: agents.Agent }) = .empty,
        instances: struct { first_open: bool = true } = .{},
        rex_rule: RexRule = .{},
    };
    var app: FakeApp = .{ .instances = .{ .first_open = false }, .rex_rule = .{ .outcome = .added } };
    defer app.child_agents.deinit(alloc);

    Runtime(FakeApp).noticeRexRule(&app);

    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
}

test "the Rex rule takes its state folder from the first open instance once the first instance has closed" {
    const alloc = std.testing.allocator;
    const Session = struct {
        store: struct { home: []const u8 },
    };
    const Agent = struct {
        role: agents.Role = .instance,
        session_persistence: struct { v2: ?Session = null } = .{},
    };
    const Child = struct { agent: Agent };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        workspace_root: []const u8 = "/Users/example/project",
        main_agent: Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
        instances: struct { first_open: bool = true } = .{},
        rex_resume_rule_enabled: bool = false,
        rex_rule: struct {
            state_dir: ?[]u8 = null,

            pub fn start(self: *@This(), start_alloc: std.mem.Allocator, args: @import("../rex_rule/installer.zig").StartArgs) void {
                self.state_dir = start_alloc.dupe(u8, args.state_dir) catch unreachable;
            }
        } = .{},
    };
    var second: Child = .{ .agent = .{ .session_persistence = .{ .v2 = .{ .store = .{ .home = "/Users/example/.fx" } } } } };
    var app: FakeApp = .{ .instances = .{ .first_open = false } };
    defer app.child_agents.deinit(alloc);
    defer if (app.rex_rule.state_dir) |dir| alloc.free(dir);
    try app.child_agents.append(alloc, &second);

    Runtime(FakeApp).startRexRule(&app, "/Users/example/.fx/sessions/second-session");

    const expected = try profile_paths.rootPath(alloc, "/Users/example/.fx", &.{Runtime(FakeApp).rex_state_dir_name});
    defer alloc.free(expected);
    try std.testing.expect(app.rex_rule.state_dir != null);
    try std.testing.expectEqualStrings(expected, app.rex_rule.state_dir.?);
}

/// Traces one scope into a temporary file while a test runs, and reads back what it wrote.
const TraceCapture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator, scope: []const u8) !TraceCapture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir_path);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, scope);
        return .{ .tmp = tmp, .path = path };
    }

    /// Stops the trace and returns what it wrote. The caller frees it.
    fn finish(self: *const TraceCapture, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *TraceCapture, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

const RexRenameChild = struct { agent: agents.Agent };

const RexRenameFake = struct {
    deferred: bool = true,
    requests: usize = 0,
    title: []const u8 = "",

    pub fn deferUntilFirstFrame(self: *@This()) void {
        self.deferred = true;
    }

    pub fn takeDeferred(self: *@This()) bool {
        const deferred = self.deferred;
        self.deferred = false;
        return deferred;
    }

    pub fn request(self: *@This(), _: std.mem.Allocator, args: anytype) void {
        self.requests += 1;
        self.title = args.title;
    }
};

const RexRenameApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/Users/example/project",
    rex_session_rename_enabled: bool = true,
    main_agent: agents.Agent = .{},
    child_agents: std.ArrayList(*RexRenameChild) = .empty,
    instances: struct { first_open: bool = true } = .{},
    rex_rename: RexRenameFake = .{},
};

test "a resume report with no open instance writes nothing and traces the drop" {
    const alloc = std.testing.allocator;
    const ui_program_resume = @import("../../ui/terminal/program_resume.zig");
    const Session = struct {
        id_text: []const u8,

        pub fn saved(_: *const @This()) bool {
            return true;
        }

        pub fn id(self: *const @This()) []const u8 {
            return self.id_text;
        }

        pub fn folderPath(_: *const @This(), _: std.mem.Allocator) ![]u8 {
            return error.FolderUnavailable;
        }
    };
    const Agent = struct {
        role: agents.Role = .instance,
        session_persistence: struct { v2: ?Session = null } = .{},
    };
    const Child = struct { agent: Agent };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        workspace_root: []const u8 = "/Users/example/project",
        main_agent: Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
        instances: struct { first_open: bool = true } = .{},
        program_resume: ui_program_resume.Reporter = .{},
        writes: usize = 0,

        pub fn programResumeToken() ?[]const u8 {
            return "fx-test-resume-token-0123456789";
        }

        pub fn programResumeExecutable(_: anytype) ?[]const u8 {
            return "/Users/example/bin/fx";
        }

        pub fn writeProgramResume(self: *@This(), _: []const u8) void {
            self.writes += 1;
        }
    };
    var app: FakeApp = .{ .main_agent = .{ .session_persistence = .{ .v2 = .{ .id_text = "first-session" } } }, .instances = .{ .first_open = false } };
    defer app.child_agents.deinit(alloc);

    var capture = try TraceCapture.start(alloc, "program_resume");
    defer capture.deinit(alloc);
    defer debug_trace.resetForTest();
    Runtime(FakeApp).reportProgramResume(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 0), app.writes);
    try std.testing.expect(std.mem.find(u8, trace, "report dropped reason=no_open_instance") != null);
}

test "the Rex rule start is traced and starts nothing when no instance is open" {
    const alloc = std.testing.allocator;
    const Session = struct {
        store: struct { home: []const u8 },
    };
    const Agent = struct {
        role: agents.Role = .instance,
        session_persistence: struct { v2: ?Session = null } = .{},
    };
    const Child = struct { agent: Agent };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        workspace_root: []const u8 = "/Users/example/project",
        main_agent: Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
        instances: struct { first_open: bool = true } = .{},
        rex_resume_rule_enabled: bool = false,
        rex_rule: struct {
            state_dir: ?[]u8 = null,

            pub fn start(self: *@This(), start_alloc: std.mem.Allocator, args: @import("../rex_rule/installer.zig").StartArgs) void {
                self.state_dir = start_alloc.dupe(u8, args.state_dir) catch unreachable;
            }
        } = .{},
    };
    var app: FakeApp = .{
        .main_agent = .{ .session_persistence = .{ .v2 = .{ .store = .{ .home = "/Users/example/.fx" } } } },
        .instances = .{ .first_open = false },
    };
    defer app.child_agents.deinit(alloc);
    defer if (app.rex_rule.state_dir) |dir| alloc.free(dir);

    var capture = try TraceCapture.start(alloc, "rex_rule");
    defer capture.deinit(alloc);
    defer debug_trace.resetForTest();
    Runtime(FakeApp).startRexRule(&app, "/Users/example/.fx/sessions/second-session");
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expect(app.rex_rule.state_dir == null);
    try std.testing.expect(std.mem.find(u8, trace, "start dropped reason=no_open_instance") != null);
}

test "the Rex session rename follows the first open instance once the first instance has closed" {
    const alloc = std.testing.allocator;
    var second: RexRenameChild = .{ .agent = .{} };
    defer second.agent.session_title.deinit(alloc);
    try second.agent.session_title.appendSlice(alloc, "second title");
    var app: RexRenameApp = .{ .instances = .{ .first_open = false }, .rex_rename = .{ .deferred = false } };
    defer app.main_agent.session_title.deinit(alloc);
    defer app.child_agents.deinit(alloc);
    try app.main_agent.session_title.appendSlice(alloc, "first title");
    try app.child_agents.append(alloc, &second);

    Runtime(RexRenameApp).renameRexSession(&app, &second.agent);

    try std.testing.expectEqual(@as(usize, 1), app.rex_rename.requests);
    try std.testing.expectEqualStrings("second title", app.rex_rename.title);
}

test "the deferred Rex session rename after the first frame follows the first open instance once the first instance has closed" {
    const alloc = std.testing.allocator;
    var second: RexRenameChild = .{ .agent = .{} };
    defer second.agent.session_title.deinit(alloc);
    try second.agent.session_title.appendSlice(alloc, "second title");
    var app: RexRenameApp = .{ .instances = .{ .first_open = false } };
    defer app.main_agent.session_title.deinit(alloc);
    defer app.child_agents.deinit(alloc);
    try app.main_agent.session_title.appendSlice(alloc, "first title");
    try app.child_agents.append(alloc, &second);

    Runtime(RexRenameApp).renameRexSessionAfterFirstFrame(&app);

    try std.testing.expectEqual(@as(usize, 1), app.rex_rename.requests);
    try std.testing.expectEqualStrings("second title", app.rex_rename.title);
}

test "a deferred Rex session rename with no open instance is traced and sent nowhere" {
    const alloc = std.testing.allocator;
    var app: RexRenameApp = .{ .instances = .{ .first_open = false } };
    defer app.main_agent.session_title.deinit(alloc);
    defer app.child_agents.deinit(alloc);
    try app.main_agent.session_title.appendSlice(alloc, "first title");

    var capture = try TraceCapture.start(alloc, "rex_rename");
    defer capture.deinit(alloc);
    defer debug_trace.resetForTest();
    Runtime(RexRenameApp).renameRexSessionAfterFirstFrame(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 0), app.rex_rename.requests);
    try std.testing.expect(std.mem.find(u8, trace, "rename dropped reason=no_open_instance") != null);
}

test "a Rex session rename with no open instance is traced and sent nowhere" {
    const alloc = std.testing.allocator;
    var app: RexRenameApp = .{ .instances = .{ .first_open = false } };
    defer app.main_agent.session_title.deinit(alloc);
    defer app.child_agents.deinit(alloc);
    try app.main_agent.session_title.appendSlice(alloc, "first title");

    var capture = try TraceCapture.start(alloc, "rex_rename");
    defer capture.deinit(alloc);
    defer debug_trace.resetForTest();
    Runtime(RexRenameApp).renameRexSession(&app, &app.main_agent);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 0), app.rex_rename.requests);
    try std.testing.expect(std.mem.find(u8, trace, "rename dropped reason=no_open_instance") != null);
}

/// A v2 store under `root` whose workspace holds a session a closed window
/// left open, so `hasInterruptedTurn` reports an interrupted turn. The
/// caller frees the store with `deinit` and `destroy`.
fn openInterruptedStore(alloc: Allocator, root: []const u8) !*session_adapter.Store {
    const store = try alloc.create(session_adapter.Store);
    errdefer alloc.destroy(store);
    store.* = try session_adapter.Store.open(alloc, root);
    errdefer store.deinit(alloc);
    var model = "m".*;
    const session = try session_adapter.Session.create(alloc, store, root, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = .literal("en"),
        .permission_state = .{},
    });
    try session.appendProgress(.{ .text = @constCast("go") }, .{}, .{});
    session.close();
    return store;
}

const InterruptedHintApp = struct {
    alloc: Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/Users/example/project",
    main_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    shell: struct {
        render_requests: struct {
            pub fn hasReason(_: *const @This(), _: anytype) bool {
                return false;
            }
        } = .{},
    } = .{},
    instances: struct { first_open: bool = true } = .{},
    notices: usize = 0,

    pub fn writeDomainNotice(self: *@This(), _: anytype, _: bool) !void {
        self.notices += 1;
    }
};

test "an interrupted turn hint goes to the first instance's queue while another instance is on show" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const store = try openInterruptedStore(alloc, root);
    defer {
        store.deinit(alloc);
        alloc.destroy(store);
    }

    var app: InterruptedHintApp = .{ .workspace_root = root };
    var shown: agents.Agent = .{};
    app.screen_owner = &shown;
    app.main_agent.session_persistence.v2_store = store;
    app.main_agent.session_persistence.interrupted_turn_hint_pending = true;

    Runtime(InterruptedHintApp).collectInterruptedTurnHint(&app);

    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(!app.main_agent.session_persistence.interrupted_turn_hint_pending);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("Interrupted turn · /resume to continue", events.items[0].semantic_notice.body);
    var shown_events = shown.worker.takeEvents();
    defer shown_events.deinit(std.heap.c_allocator);
    defer for (shown_events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 0), shown_events.items.len);
}

test "an interrupted turn hint is dropped with a trace when the first instance has closed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const store = try openInterruptedStore(alloc, root);
    defer {
        store.deinit(alloc);
        alloc.destroy(store);
    }

    var app: InterruptedHintApp = .{ .workspace_root = root, .instances = .{ .first_open = false } };
    app.main_agent.session_persistence.v2_store = store;
    app.main_agent.session_persistence.interrupted_turn_hint_pending = true;

    var capture = try TraceCapture.start(alloc, "session");
    defer capture.deinit(alloc);
    defer debug_trace.resetForTest();
    Runtime(InterruptedHintApp).collectInterruptedTurnHint(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(!app.main_agent.session_persistence.interrupted_turn_hint_pending);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 0), events.items.len);
    try std.testing.expect(std.mem.find(u8, trace, "event=interrupted_turn_hint_dropped reason=first_instance_closed") != null);
}

test "app_session_runtime says again that persistence is degraded when the warning could not be written" {
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: struct {
            session_persistence: struct { degraded_warning_emitted: bool = false } = .{},
        } = .{},
        fail_notice: bool = true,
        notices: usize = 0,

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            if (self.fail_notice) return error.InjectedNoticeFailure;
            try std.testing.expectEqualStrings("session", notice.topic);
            try std.testing.expectEqualStrings("session persistence degraded: DiskQuota; continuing non-durably", notice.body);
            self.notices += 1;
        }
    };
    var app: FakeApp = .{};

    try std.testing.expectError(error.InjectedNoticeFailure, Runtime(FakeApp).warnDegraded(&app, &app.main_agent, error.DiskQuota));
    try std.testing.expect(!app.main_agent.session_persistence.degraded_warning_emitted);

    app.fail_notice = false;
    try Runtime(FakeApp).warnDegraded(&app, &app.main_agent, error.DiskQuota);
    try Runtime(FakeApp).warnDegraded(&app, &app.main_agent, error.DiskQuota);
    try std.testing.expectEqual(@as(usize, 1), app.notices);
    try std.testing.expect(app.main_agent.session_persistence.degraded_warning_emitted);
}

test "app_session_runtime warns again about degraded persistence after resuming another session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).warnDegraded(&app, (&app).agent(), error.DiskQuota);
    try std.testing.expect(app.agent().session_persistence.degraded_warning_emitted);

    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    try std.testing.expect(!app.agent().session_persistence.degraded_warning_emitted);

    const before = app.notices.items.len;
    try Runtime(TestApp).warnDegraded(&app, (&app).agent(), error.DiskQuota);
    try std.testing.expectEqual(before + 1, app.notices.items.len);

    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try std.testing.expect(!app.agent().session_persistence.degraded_warning_emitted);
}

const SwitchSaveNoticeApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: agents.Agent = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    terminal: shell_runtime.TerminalState = .{},
    pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    /// Makes the next welcome write fail, so a test can fail a fresh switch
    /// after it cleared the transcript.
    fail_welcome: bool = false,
    /// How many prompts the worker never had the next session change finds.
    drops_unstarted_prompts: usize = 0,

    fn init(alloc: Allocator, workspace_root: []const u8) !SwitchSaveNoticeApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *SwitchSaveNoticeApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        Runtime(SwitchSaveNoticeApp).deinitPersistence(self, self.agent());
        session_persistence.awaitHandedOffTasks(null);
        session_persistence.expectNoHandedOffTasksForTest();
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().session_title.deinit(self.alloc);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.deinit(self.alloc);
        self.agent().managed_executions.deinit();
        self.agent().change_tracker.deinit(std.heap.c_allocator);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *SwitchSaveNoticeApp, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    pub fn clearPendingSubmissionForSessionTransition(self: *SwitchSaveNoticeApp, target: *agents.Agent) usize {
        target.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
        defer self.drops_unstarted_prompts = 0;
        return self.drops_unstarted_prompts;
    }

    fn writeTranscriptClassified(
        self: *SwitchSaveNoticeApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        if (self.fail_welcome and class == .welcome) {
            self.fail_welcome = false;
            return error.InjectedWelcomeFailure;
        }
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, record, class);
    }

    pub fn prepareLiveSessionResume(self: *SwitchSaveNoticeApp, target: *agents.Agent) !void {
        try Runtime(SwitchSaveNoticeApp).prepareLiveSessionResume(self, target);
    }

    pub fn finishLiveSessionResume(self: *SwitchSaveNoticeApp) !void {
        try Runtime(SwitchSaveNoticeApp).finishLiveSessionResume(self);
    }

    fn stopStream(_: *SwitchSaveNoticeApp, target: *agents.Agent) void {
        target.stream.active = false;
    }

    pub fn clearPendingImages(self: *SwitchSaveNoticeApp, target: *agents.Agent) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }

    fn toolAdvertisementSet(_: *const SwitchSaveNoticeApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn nextImageId(_: *SwitchSaveNoticeApp, target: *agents.Agent) usize {
        return image_attachments.allocateImageId(&target.next_image_id);
    }

    pub fn peekNextImageId(_: *const SwitchSaveNoticeApp, target: *const agents.Agent) usize {
        return target.next_image_id;
    }

    fn writeUserPromptCardWithSpacing(_: *SwitchSaveNoticeApp, _: types.UserTurn, _: bool) !void {}
    fn writeTranscript(self: *SwitchSaveNoticeApp, text: []const u8, record: bool) !void {
        try self.shell.writeTranscript(self.alloc, &self.metrics, text, record);
    }
    fn writeCompletedToolStatus(_: *SwitchSaveNoticeApp, _: types.ToolOutcomeKind, _: []const u8, _: bool) !void {}
    fn writeCommandOutputChunk(_: *SwitchSaveNoticeApp, _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    fn flushCommandOutputSummary(_: *SwitchSaveNoticeApp, _: bool) !void {}
    fn pacerEmit(_: *anyopaque, _: []const u8) anyerror!void {}
    fn appendAssistantTable(_: *SwitchSaveNoticeApp, _: assistant_presentation.TablePayload) !void {}
    fn appendAssistantCodeBlock(_: *SwitchSaveNoticeApp, _: assistant_presentation.CodeBlockPayload) !void {}
    fn appendAssistantThematicRule(_: *SwitchSaveNoticeApp) !void {}
    fn describeToolActionCompletedWithAdvertised(_: *SwitchSaveNoticeApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn describeToolActionDeniedWithAdvertised(_: *SwitchSaveNoticeApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn toolRegistry(_: *const SwitchSaveNoticeApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }
    fn historicalToolActivityKind(_: *SwitchSaveNoticeApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }
};

fn countTranscriptSaveFailureNotices(shell: *const transcript_runtime.TranscriptRuntime) usize {
    var count: usize = 0;
    for (shell.notebook.entries.items) |entry| {
        switch (entry) {
            .semantic_notice => |notice| {
                if (std.mem.find(u8, notice.body, "Couldn't save this turn") != null) count += 1;
            },
            else => {},
        }
    }
    return count;
}

test "/resume and /fork hold the session transition from their cancel on, so no queued prompt they count starts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());
    const c_alloc = std.heap.c_allocator;
    try app.agent().worker.admitInteractivePrompt(c_alloc, .{
        .turn_id = 10,
        .author = .user,
        .prompt = try c_alloc.dupe(u8, "queued"),
        .images = &.{},
        .model = try c_alloc.dupe(u8, "test-model"),
        .api_key = try c_alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try c_alloc.alloc(types.HistoryTurn, 0),
        .grants = try c_alloc.alloc(types.PermissionGrant, 0),
    });
    // A worker the switch's cancel wakes starts its next queued prompt unless a stop or the transition holds it.
    const Seen = struct {
        var held_at_cancel: ?bool = null;
        fn observe(worker: *worker_runtime.WorkerRuntime) void {
            held_at_cancel = worker.session_transition_held or worker.worker_stop_requested;
        }
    };
    Seen.held_at_cancel = null;
    app.agent().worker.test_cancel_observer = Seen.observe;

    // `/resume` and `/fork` both begin with this step.
    try Runtime(SwitchSaveNoticeApp).prepareLiveSessionResume(&app, app.agent());

    try std.testing.expectEqual(@as(?bool, true), Seen.held_at_cancel);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.queuedPromptCount());
    // The open session's log recorded it, so the switch counted it as one that comes back, with its id.
    try std.testing.expectEqual(@as(usize, 1), app.agent().session_persistence.switch_kept_queued_prompts);
    try std.testing.expectEqual(@as(usize, 1), app.agent().session_persistence.switch_recorded_input_ids.items.len);
    // The hold ends with the step that took it.
    try std.testing.expect(!app.agent().worker.session_transition_held);
    Runtime(SwitchSaveNoticeApp).noteSwitchDroppedPrompts(&app, app.agent());
}

test "session switch keeps deferred save-failure notice on screen once after clear" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());

    // 1. /new (preserve_scrollback = true) while pacer holds a deferred save failure.
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("prompt one") },
        .assistant = @constCast("answer one\n"),
    } };
    try app.agent().session_persistence.v2.?.commitTurn(turn, types.ConversationLanguage.default());
    try app.pacer.enqueue(app.alloc, "answer one\n");
    var deferred = @import("../../ui/assistant/pacer.zig").DeferredPresentation.fromFinishedPrompt(.{ .turn = turn });
    deferred.save_failure = error.FileTooBig;
    try std.testing.expect(app.pacer.deferFinish(deferred));

    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));

    // No frame painted the notice in this test, so a second /new carries it
    // once more: the new session shows it once, never twice.
    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));

    // 2. /fork (preserve_scrollback = false) while pacer holds a deferred save failure.
    try app.agent().session_persistence.v2.?.commitTurn(turn, types.ConversationLanguage.default());
    try app.pacer.enqueue(app.alloc, "answer two\n");
    var deferred_fork = @import("../../ui/assistant/pacer.zig").DeferredPresentation.fromFinishedPrompt(.{ .turn = turn });
    deferred_fork.save_failure = error.FileTooBig;
    try std.testing.expect(app.pacer.deferFinish(deferred_fork));

    try Runtime(SwitchSaveNoticeApp).openForkMenu(&app, app.agent());
    const chosen = try Runtime(SwitchSaveNoticeApp).submitForkMenu(&app, app.agent(), null);
    if (chosen == .before_prompt) app.alloc.free(chosen.before_prompt);
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));
}

test "a save failure that finishes while a session switch waits shows once after the switch, or in the old session if it is cancelled" {
    const alloc = std.testing.allocator;
    const app_callbacks = @import("app_callbacks.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());
    const Bindings = app_callbacks.Bindings(SwitchSaveNoticeApp);

    // 1. /new arrived while the turn was open, so the switch waits. The
    // reveal then finishes with a failed save before the switch applies.
    app.agent().session_persistence.pending_live_session_policy = .carry_forward;
    const finished = Bindings.finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig });
    try std.testing.expect(finished == .committed);
    // The switch would clear a notice written now, so none is written yet.
    try std.testing.expectEqual(@as(usize, 0), countTranscriptSaveFailureNotices(&app.shell));
    try Runtime(SwitchSaveNoticeApp).settlePendingLiveSessionTransition(&app, app.agent());
    try std.testing.expect(app.agent().session_persistence.pending_live_session_policy == null);
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));

    // 2. The waiting switch is cancelled: the old session keeps the notice.
    const before = countTranscriptSaveFailureNotices(&app.shell);
    app.agent().session_persistence.pending_live_session_policy = .carry_forward;
    const finished_again = Bindings.finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig });
    try std.testing.expect(finished_again == .committed);
    try std.testing.expectEqual(before, countTranscriptSaveFailureNotices(&app.shell));
    try Runtime(SwitchSaveNoticeApp).cancelPendingLiveSessionForTimeout(&app, app.agent());
    try std.testing.expectEqual(before + 1, countTranscriptSaveFailureNotices(&app.shell));
    try std.testing.expect(app.agent().session_persistence.switch_deferred_save_failure == null);
}

test "a TUI prompt image whose save fails stays inline, and the turn goes on" {
    // D89: an image the store does not save keeps its bytes inline, as
    // `fx ask` and ACP keep it. The TUI used to return the error, which
    // failed the turn before its first request.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());

    var bytes = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0xff };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    var digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/shot.png"),
        .media_type = @constCast("image/png"),
        .snapshot_sha256 = &digest_hex,
        .inline_data = &bytes,
    }};
    // The save runs out of memory once the blob is on disk, where it copies
    // the blob's path.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const Callbacks = @import("app_callbacks.zig").Bindings(SwitchSaveNoticeApp).SessionCallbacks;
    try Callbacks.promptImages(@ptrCast(app.agent()), failing.allocator(), &images);
    try std.testing.expect(images[0].inline_data != null);
    try std.testing.expectEqual(@as(?[]u8, null), images[0].blob_path);
}

test "a turn end that a close held back is no save failure: a waiting switch still shows the earlier real one once" {
    const alloc = std.testing.allocator;
    const app_callbacks = @import("app_callbacks.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());
    const Bindings = app_callbacks.Bindings(SwitchSaveNoticeApp);
    const v2 = app.agent().session_persistence.v2.?;

    // The turn's pieces are saved, and then the close marks its session, so
    // the session holds back the turn's cancelled end.
    const user: types.UserTurn = .{ .text = @constCast("work") };
    try v2.appendProgress(user, .{}, .{});
    _ = session_adapter.closeOpenTurns();
    // /new waits for the turn, and a real save failure finished first.
    app.agent().session_persistence.pending_live_session_policy = .carry_forward;
    try std.testing.expect(Bindings.finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig }) == .committed);
    var prepared: types.HistoryTurn = .{ .interrupted = .{ .user = user, .terminal_reason = .cancelled } };
    const failure = try Runtime(SwitchSaveNoticeApp).commitV2HistoryTurn(&app, app.agent(), v2, &prepared, .finished_prompt, .{}, true);
    // A deferred notice goes to the turn's presentation, as the pacer
    // carries it.
    if (failure) |held| try std.testing.expect(Bindings.finishPromptPresentation(&app, .{ .save_failure = held }) == .committed);
    try Runtime(SwitchSaveNoticeApp).settlePendingLiveSessionTransition(&app, app.agent());

    try std.testing.expectEqual(@as(?anyerror, null), failure);
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));
    try std.testing.expectEqual(@as(?anyerror, null), app.agent().session_persistence.shutdown_failure);
}

test "a save failure whose notice no frame painted yet shows once after a switch that starts later" {
    const alloc = std.testing.allocator;
    const app_callbacks = @import("app_callbacks.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(&app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(&app, app.agent());

    // The reveal finishes with a failed save while no switch waits, so the
    // notice goes into this transcript. No frame paints it before /new.
    const finished = app_callbacks.Bindings(SwitchSaveNoticeApp).finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig });
    try std.testing.expect(finished == .committed);
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));

    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));
    try std.testing.expect(app.agent().session_persistence.switch_deferred_save_failure == null);
}

fn countVisibleSaveFailureNotices(shell: *const transcript_runtime.TranscriptRuntime) usize {
    var count: usize = 0;
    for (shell.notebook.entries.items) |entry| {
        switch (entry) {
            .semantic_notice => |notice| {
                if (!notice.inline_hidden and std.mem.find(u8, notice.body, "Couldn't save this turn") != null) count += 1;
            },
            else => {},
        }
    }
    return count;
}

fn initSwitchSaveNoticeTestApp(app: *SwitchSaveNoticeApp) !void {
    try configureTestPreferences(app);
    try Runtime(SwitchSaveNoticeApp).initializePersistence(app, app.agent(), true);
    try Runtime(SwitchSaveNoticeApp).beginFresh(app, app.agent(), .later, null);
    Runtime(SwitchSaveNoticeApp).enableSessionStores(app, app.agent());
}

test "a painted save-failure notice is not written again after Ctrl+L and /new" {
    const alloc = std.testing.allocator;
    const app_callbacks = @import("app_callbacks.zig");
    const app_render_runtime = @import("app_render_runtime.zig");
    const RowProvenance = @import("../../ui/render_engine/transcript_blocks.zig").RowProvenance;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    const finished = app_callbacks.Bindings(SwitchSaveNoticeApp).finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig });
    try std.testing.expect(finished == .committed);
    const written = app.agent().session_persistence.written_save_failure orelse return error.TestExpectedWrittenNotice;
    // A committed frame paints the notice.
    const painted = [_]RowProvenance{
        .{ .row = 1, .source = .{ .entry = .{ .entry_id = written.entry_id, .entry_class = .system_notice } } },
    };
    Runtime(SwitchSaveNoticeApp).forgetPaintedSaveFailure(app.agent(), &painted);

    // Ctrl+L resets the screen, so the committed rows no longer show the
    // notice; /new must still not write it again.
    try std.testing.expect(try app_render_runtime.Runtime(SwitchSaveNoticeApp).resetVisualEpoch(&app, .ctrl_l));
    try std.testing.expectEqual(@as(usize, 0), countVisibleSaveFailureNotices(&app.shell));
    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 0), countTranscriptSaveFailureNotices(&app.shell));
}

test "a /new after Esc leaves the closed session's Cancelling for it, and the new session never says Cancelled" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    // Esc said "Cancelling…" for turn 41, and its mark is not synced yet.
    // Turns 39 and 40's notices wait below it (#6032's deep review).
    app.agent().cancel_notice = .{ .turn = agents.NoticeTurn.of(41).?, .shown_on = .line };
    for ([_]u64{ 39, 40 }) |turn| try std.testing.expect(app.agent().closing_cancel_notices.park(.{ .turn = agents.NoticeTurn.of(turn).?, .shown_on = .line }));
    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    // The closed session's close keeps its cancels; the new session's
    // transcript has no line to change (`tests/tla/recovery/Resume.tla`
    // ShownCancelKept, `tests/tla/turn_cancel/TurnCancel.tla`
    // NoticeOnItsScreen).
    try std.testing.expect(app.agent().cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().closing_cancel_notices.len);
}

test "a cancelled turn's end that the session saves keeps its cancel, and another turn's end does not (D108)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    app.agent().cancel_notice = .{ .turn = agents.NoticeTurn.of(41).?, .shown_on = .line };
    const user: types.UserTurn = .{ .text = @constCast("work") };
    // An earlier turn's finish saves nothing about turn 41's cancel.
    try Runtime(SwitchSaveNoticeApp).appendFinishedPrompt(&app, app.agent(), .{ .turn = .{ .interrupted = .{ .user = user, .terminal_reason = .cancelled } }, .turn_id = 40 });
    try std.testing.expect(!app.agent().worker.turnFinal(41));
    try Runtime(SwitchSaveNoticeApp).appendFinishedPrompt(&app, app.agent(), .{ .turn = .{ .interrupted = .{ .user = user, .terminal_reason = .cancelled } }, .turn_id = 41 });
    try std.testing.expect(app.agent().worker.turnFinal(41));
}

test "an unpainted save-failure notice shows again after Ctrl+L, once" {
    const alloc = std.testing.allocator;
    const app_callbacks = @import("app_callbacks.zig");
    const app_render_runtime = @import("app_render_runtime.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    const finished = app_callbacks.Bindings(SwitchSaveNoticeApp).finishPromptPresentation(&app, .{ .save_failure = error.FileTooBig });
    try std.testing.expect(finished == .committed);
    try std.testing.expectEqual(@as(usize, 1), countVisibleSaveFailureNotices(&app.shell));

    // No frame painted the notice before Ctrl+L hid it.
    try std.testing.expect(try app_render_runtime.Runtime(SwitchSaveNoticeApp).resetVisualEpoch(&app, .ctrl_l));
    try std.testing.expectEqual(@as(usize, 1), countVisibleSaveFailureNotices(&app.shell));

    // Still unpainted, so /new carries it once.
    try Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));
}

test "a fresh switch that fails after it cleared the transcript still shows the held save failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("prompt one") },
        .assistant = @constCast("answer one\n"),
    } };
    try app.agent().session_persistence.v2.?.commitTurn(turn, types.ConversationLanguage.default());
    try app.pacer.enqueue(app.alloc, "answer one\n");
    var deferred = @import("../../ui/assistant/pacer.zig").DeferredPresentation.fromFinishedPrompt(.{ .turn = turn });
    deferred.save_failure = error.FileTooBig;
    try std.testing.expect(app.pacer.deferFinish(deferred));

    app.fail_welcome = true;
    try std.testing.expectError(error.InjectedWelcomeFailure, Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent()));
    try std.testing.expectEqual(@as(usize, 1), countTranscriptSaveFailureNotices(&app.shell));
    try std.testing.expect(app.agent().session_persistence.switch_deferred_save_failure == null);
}

test "a fresh switch that fails after it dropped a prompt which had not started still says so" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try SwitchSaveNoticeApp.init(alloc, paths.workspace);
    defer app.deinit();
    try initSwitchSaveNoticeTestApp(&app);

    app.drops_unstarted_prompts = 1;
    app.fail_welcome = true;
    try std.testing.expectError(error.InjectedWelcomeFailure, Runtime(SwitchSaveNoticeApp).newSession(&app, app.agent()));
    var notices: usize = 0;
    for (app.shell.notebook.entries.items) |entry| {
        switch (entry) {
            .semantic_notice => |notice| {
                if (std.mem.eql(u8, notice.body, dropped_unstarted_prompt_notice)) notices += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), notices);
    // The next switch has nothing left to say about it.
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.switch_dropped_unstarted_prompts);
}

test "FXC-2245: TUI resume uses display_output when present and falls back to output" {
    const new_output = "Path not found: nowhere&quot;dir";
    const old_output = "Path not found: old&quot;dir";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();

    var writer = try TestApp.init(alloc, paths.workspace);
    defer writer.deinit();
    try configureTestPreferences(&writer);
    try Runtime(TestApp).initializePersistence(&writer, (&writer).agent(), true);
    try Runtime(TestApp).beginFresh(&writer, (&writer).agent(), .later, null);
    const v2 = writer.agent().session_persistence.v2.?;
    var calls = [_]types.ToolCall{
        .{ .id = "call_new", .name = "read_file", .arguments_json = "{\"path\":\"nowhere\\\"dir\"}" },
        .{ .id = "call_old", .name = "read_file", .arguments_json = "{\"path\":\"old\\\"dir\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_new"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(new_output),
            .display_output = @constCast("Path not found: nowhere\"dir"),
            .output_bytes = new_output.len,
            .stored_output_bytes = new_output.len,
        },
        .{
            .tool_call_id = @constCast("call_old"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(old_output),
            .output_bytes = old_output.len,
            .stored_output_bytes = old_output.len,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("resume failures") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };
    try v2.prepareTurn(&turn);
    defer for (&results) |result| {
        if (result.output_handle) |handle| alloc.free(handle);
        if (result.preview) |preview| alloc.free(preview);
    };
    try v2.commitTurn(turn, types.ConversationLanguage.default());
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&writer, (&writer).agent());

    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    try Runtime(TestApp).installResumedV2Session(&app, (&app).agent(), reopened, .session);
    const resumed_results = app.agent().session.agent.history.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqualStrings("Path not found: nowhere\"dir", resumed_results[0].display_output.?);
    try std.testing.expectEqualStrings("Path not found: nowhere&quot;dir", resumed_results[0].output);
    try std.testing.expect(resumed_results[1].display_output == null);
    try std.testing.expectEqualStrings("Path not found: old&quot;dir", resumed_results[1].output);
}

/// A test app for a switch's notice of the root agent's queued prompts, with `profile`'s capabilities.
fn QueuedNoticeApp(comptime profile: runtime_profile.Profile) type {
    return struct {
        pub const host_profile = profile;
        alloc: Allocator = std.heap.c_allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            session_persistence: struct {
                switch_kept_queued_prompts: usize = 0,
                switch_unsaved_queued_prompts: usize = 0,
                switch_dropped_unstarted_prompts: usize = 0,
                switch_dropped_queued_prompts: usize = 0,
                switch_dropped_unconfirmed_prompts: usize = 0,
                switch_stranded_steering: worker_runtime.StrandedSteering = .{},
                switch_left_session: bool = false,
            } = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        notices: std.ArrayList([]u8) = .empty,
        fail_notices: bool = false,

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            if (self.fail_notices) return error.InjectedNoticeFailure;
            try self.notices.append(std.testing.allocator, try std.testing.allocator.dupe(u8, notice.body));
        }
    };
}

test "a prompts notice that cannot be written traces every group, the ones that come back with this session too" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "notice.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "session");

    const App = QueuedNoticeApp(runtime_profile.native);
    var app: App = .{ .fail_notices = true };
    Runtime(App).writePromptsNotice(&app, .{ .unsent = 1, .here = 2, .gone = 3 });

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "unstarted prompt notice dropped kind=semantic_notice size=1 prompts=1 back_queued=0 here_queued=2 gone_queued=3 unsaved_queued=0 unconfirmed=0 subagent_unconfirmed=0 subagent_queued=0 queued=0 err=InjectedNoticeFailure") != null);
}

/// Queues a prompt the session log keeps and one it does not, runs the switch's cancellation, which clears the
/// queue, then ends the switch as it opened a session or as it failed, and checks its one notice.
fn expectSwitchQueuedNotice(comptime profile: runtime_profile.Profile, expected: []const u8) !void {
    const App = QueuedNoticeApp(profile);
    const alloc = std.heap.c_allocator;
    var app: App = .{};
    defer app.pacer.deinit(app.alloc);
    defer app.agent().worker.deinit(alloc);
    defer {
        for (app.notices.items) |body| std.testing.allocator.free(body);
        app.notices.deinit(std.testing.allocator);
    }
    for ([_]?u64{ 7, null }, 0..) |input_id, index| {
        try app.agent().worker.admitInteractivePrompt(alloc, .{
            .turn_id = 10 + index,
            .input_id = input_id,
            .author = .user,
            .prompt = try alloc.dupe(u8, "queued"),
            .images = &.{},
            .model = try alloc.dupe(u8, "test-model"),
            .api_key = try alloc.dupe(u8, "test-key"),
            .permission_mode = .auto,
            .history = try alloc.alloc(types.HistoryTurn, 0),
            .grants = try alloc.alloc(types.PermissionGrant, 0),
        });
    }

    Runtime(App).beginLiveSessionCancellation(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.queuedPromptCount());
    Runtime(App).noteSwitchDroppedPrompts(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expectEqualStrings(expected, app.notices.items[0]);
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.switch_kept_queued_prompts);
    try std.testing.expectEqual(@as(usize, 0), app.agent().session_persistence.switch_unsaved_queued_prompts);
}

/// A steer the person typed, as the worker queues it for the running turn; `input_id` when the session log keeps it.
fn strandedSteerPrompt(alloc: Allocator, input_id: ?u64) !worker_runtime.QueuedPrompt {
    return .{
        .turn_id = 41,
        .input_id = input_id,
        .author = .user,
        .prompt = try alloc.dupe(u8, "steer"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

/// Leaves in the worker what a cancelled turn strands: a steer whose request left with no response byte, and one no
/// request carried, then runs the switch: its cancellation, its leave of the session, and its notice.
fn expectSwitchStrandedSteeringNotice(input_id: ?u64, expected: ?[]const u8) !void {
    return expectStrandedSteeringSwitchEnd(runtime_profile.native, input_id, .opened, expected);
}

const StrandedSwitchEnd = enum { opened, failed_in_place, failed_after_wipe };

/// As `expectSwitchStrandedSteeringNotice`, ending the switch as it opened a session, as it failed before it left
/// the session that owes the steering, or as it failed after it left it.
fn expectStrandedSteeringSwitchEnd(comptime profile: runtime_profile.Profile, input_id: ?u64, end: StrandedSwitchEnd, expected: ?[]const u8) !void {
    const App = QueuedNoticeApp(profile);
    const alloc = std.heap.c_allocator;
    var app: App = .{};
    defer app.pacer.deinit(app.alloc);
    defer app.agent().worker.deinit(alloc);
    defer {
        for (app.notices.items) |body| std.testing.allocator.free(body);
        app.notices.deinit(std.testing.allocator);
    }
    const worker = &app.agent().worker;
    var output = std.heap.ArenaAllocator.init(alloc);
    defer output.deinit();
    try std.testing.expect(worker.beginDirectProcessing(41));
    try std.testing.expect(try worker.admitActiveSteering(alloc, try strandedSteerPrompt(alloc, input_id)));
    _ = try worker.takeSteeringBoundaryInto(alloc, output.allocator(), 41, .model);
    try std.testing.expect(worker.deliverModelRequest(41));
    try std.testing.expect(try worker.admitActiveSteering(alloc, try strandedSteerPrompt(alloc, if (input_id) |id| id + 1 else null)));
    _ = try worker.takeSteeringBoundaryInto(alloc, output.allocator(), 41, .model);
    // The switch's cancel ends the turn before any request carries the second steer or a byte answers the first.
    worker.finishProcessing();

    Runtime(App).beginLiveSessionCancellation(&app, app.agent());
    switch (end) {
        .opened => {
            Runtime(App).closeSessionForSwitch(&app, app.agent());
            Runtime(App).noteSwitchDroppedPrompts(&app, app.agent());
        },
        .failed_in_place => Runtime(App).noteSwitchLosses(&app, app.agent()),
        .failed_after_wipe => {
            Runtime(App).closeSessionForSwitch(&app, app.agent());
            Runtime(App).noteSwitchLosses(&app, app.agent());
        },
    }
    // The switch keeps no count of its own that a later switch could name again.
    const kept = app.agent().session_persistence.switch_stranded_steering;
    try std.testing.expectEqual(@as(usize, 0), kept.unsent.total() + kept.unconfirmed.total());

    if (expected) |text| {
        try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
        try std.testing.expectEqualStrings(text, app.notices.items[0]);
    } else {
        try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    }
    // No switch keeps a note that it left for the next one to read.
    try std.testing.expect(!app.agent().session_persistence.switch_left_session);
    const left = worker.closeQueueForExit();
    switch (end) {
        // Nothing of the left session's steering stays for the next session's requests to drop, or its exit to
        // name.
        .opened, .failed_after_wipe => {
            try std.testing.expectEqual(@as(usize, 0), left.total());
            try std.testing.expectEqual(@as(usize, 0), left.unconfirmed.total());
        },
        // The switch never left the session that owes it, so it stays in that session's worker, whose next
        // request carries it and whose exit names it.
        .failed_in_place => {
            try std.testing.expectEqual(@as(usize, 1), left.unrecorded);
            try std.testing.expectEqual(@as(usize, 1), left.unconfirmed.unrecorded);
        },
    }
}

test "a switch names, once, its stopped subagents' prompts that no request carried and that may not have reached the model" {
    const App = QueuedNoticeApp(runtime_profile.native);
    var app: App = .{};
    defer app.pacer.deinit(app.alloc);
    defer {
        for (app.notices.items) |body| std.testing.allocator.free(body);
        app.notices.deinit(std.testing.allocator);
    }
    app.agent().session_persistence.switch_dropped_queued_prompts = 1;
    app.agent().session_persistence.switch_dropped_unconfirmed_prompts = 2;

    Runtime(App).noteSwitchDroppedPrompts(&app, app.agent());
    Runtime(App).noteSwitchDroppedPrompts(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expectEqualStrings("1 queued subagent prompt was not sent. 2 subagent prompts may not have reached the model.", app.notices.items[0]);
}

test "a switch that fails before it left the session leaves the steering in its worker, unnamed, for that session's exit" {
    try expectStrandedSteeringSwitchEnd(runtime_profile.native, null, .failed_in_place, null);
}

test "on a host with no saved sessions, a switch that fails after it cleared the conversation names the steering it stranded" {
    // As fx-term.wasm, where a fresh session's start can fail after the clear (`beginFreshJsHostSession`).
    try expectStrandedSteeringSwitchEnd(runtime_profile.wasm, null, .failed_after_wipe, "1 queued prompt was not sent. It was not saved, so it cannot come back. 1 prompt may not have reached the model. It was not saved, so it cannot come back.");
}

test "on a host with no saved sessions, a switch that fails before it cleared the conversation leaves the steering there" {
    try expectStrandedSteeringSwitchEnd(runtime_profile.wasm, null, .failed_in_place, null);
}

test "a switch names the steering an unsaved session's cancelled turn left, and leaves none for the next session" {
    try expectSwitchStrandedSteeringNotice(null, "1 queued prompt was not sent. It was not saved, so it cannot come back. 1 prompt may not have reached the model. It was not saved, so it cannot come back.");
    // The saved session keeps both in its cancelled turn, which comes back with it, as at the exit.
    try expectSwitchStrandedSteeringNotice(7, null);
}

test "a switch promises back only the queued prompts its session log keeps, and on a host with no saved sessions none" {
    try expectSwitchQueuedNotice(runtime_profile.native, "1 queued prompt was not sent. It comes back when you reopen the session you left. 1 more queued prompt was not sent. It was not saved, so it cannot come back.");
    // As fx-term.wasm, which keeps no session.
    try expectSwitchQueuedNotice(runtime_profile.wasm, "2 queued prompts were not sent. They were not saved, so they cannot come back.");
}

/// Opens a real session for `app`, records two accepted inputs, queues them in the root agent's worker as the
/// person's prompts, and runs the switch's cancellation, which clears the queue. Returns the session.
fn queueTwoRecordedThenBeginSwitch(app: *TestApp, ids: *[2]u64) !*session_adapter.Session {
    try configureTestPreferences(app);
    try Runtime(TestApp).initializePersistence(app, app.agent(), true);
    try Runtime(TestApp).beginFresh(app, app.agent(), .later, null);
    const v2 = app.agent().session_persistence.v2.?;
    // A session with a turn is one that a reopen finds.
    try v2.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    for ([_][]const u8{ "first queued", "second queued" }, ids) |text, *id| id.* = try v2.recordInputAccepted(text);
    app.agent().worker.queued_recorded_ids = ids;
    Runtime(TestApp).beginLiveSessionCancellation(app, app.agent());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.queuedPromptCount());
    return v2;
}

test "a switch that fails after it cleared the queue withdraws the recorded prompts, so they do not come back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    var ids: [2]u64 = undefined;
    const v2 = try queueTwoRecordedThenBeginSwitch(&app, &ids);

    // The switch fails here, and the person stays in this session.
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    // A reopen of the session gives back what its log still holds pending.
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    defer reopened.close();
    var pending = try reopened.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);
    var said: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "2 queued prompts were not sent, and they will not come back.") != null) said += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), said);
}

test "a switch that opens a session leaves the recorded prompts pending in the log it left, so its reopen gives them back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    var ids: [2]u64 = undefined;
    const v2 = try queueTwoRecordedThenBeginSwitch(&app, &ids);

    Runtime(TestApp).noteSwitchDroppedPrompts(&app, app.agent());

    // A reopen of the session gives back what its log still holds pending.
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    const reopened = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = sid }, paths.workspace, .app);
    defer reopened.close();
    var pending = try reopened.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), pending.ids.len);
    var said: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, "2 queued prompts were not sent. They come back when you reopen the session you left.") != null) said += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), said);
}

/// How many of `id`'s queued prompts its log still holds pending, after a reopen.
fn pendingAfterReopen(app: *TestApp, workspace: []const u8, id: []const u8) !usize {
    const reopened = try session_adapter.Session.resumeSession(std.testing.allocator, app.agent().session_persistence.v2_store.?, .{ .id = id }, workspace, .app);
    defer reopened.close();
    var pending = try reopened.pendingAcceptedInputs(std.testing.allocator);
    defer pending.deinit(std.testing.allocator);
    return pending.ids.len;
}

/// How many input withdrawals `id`'s log holds.
fn withdrawalsInLog(app: *TestApp, id: []const u8) !usize {
    const alloc = std.testing.allocator;
    const path = try std.Io.Dir.path.join(alloc, &.{ app.agent().session_persistence.v2_store.?.manager.root_path, id, "log.jsonl" });
    defer alloc.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    return std.mem.count(u8, bytes, "input_withdrawn");
}

/// How many notices say `text`.
fn noticesSaying(app: *TestApp, text: []const u8) usize {
    var said: usize = 0;
    for (app.notices.items) |notice| {
        if (std.mem.find(u8, notice, text) != null) said += 1;
    }
    return said;
}

test "a /new that fails after its new session opened leaves the prompts pending in the session it left, and writes nothing into the new one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    var ids: [2]u64 = undefined;
    const old = try queueTwoRecordedThenBeginSwitch(&app, &ids);
    const old_id = try alloc.dupe(u8, old.id());
    defer alloc.free(old_id);
    // As /new does before a failure in keepRunPair, finishLiveSessionTransition, or noteStoppedSubagentTasks:
    // the old session closes and beginFresh opens the new one; then the errdefer says what was lost.
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    try Runtime(TestApp).beginFresh(&app, app.agent(), .later, null);
    const fresh = app.agent().session_persistence.v2.?;
    try fresh.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("fresh turn") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    const fresh_id = try alloc.dupe(u8, fresh.id());
    defer alloc.free(fresh_id);
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "2 queued prompts were not sent. They come back when you reopen the session you left."));
    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "will not come back"));
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 2), try pendingAfterReopen(&app, paths.workspace, old_id));
    try std.testing.expectEqual(@as(usize, 0), try withdrawalsInLog(&app, fresh_id));
    try std.testing.expectEqual(@as(usize, 0), try withdrawalsInLog(&app, old_id));
}

test "a switch that fails after it closed a saved session says its only queued prompt, which had no record, was not saved" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, app.agent(), true);
    try Runtime(TestApp).beginFresh(&app, app.agent(), .later, null);
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    // A saved session whose one queued prompt has no record, as after a failed write of its accepted input.
    app.agent().worker.queued_unrecorded = 1;
    Runtime(TestApp).beginLiveSessionCancellation(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.queuedPromptCount());

    // The switch closed the session and opened none, then failed.
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "1 queued prompt was not sent. It was not saved, so it cannot come back."));
    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "will not come back"));
}

/// The steering a cancelled turn of a session whose log did not keep it leaves: one steer no request carried, and one
/// whose request got no response byte.
const unsaved_stranded_steering: worker_runtime.StrandedSteering = .{ .unsent = .{ .unrecorded = 1 }, .unconfirmed = .{ .unrecorded = 1 } };

fn expectNoStrandedSteeringLeft(app: *TestApp) !void {
    const left = app.agent().worker.stranded;
    try std.testing.expectEqual(@as(usize, 0), left.unsent.total() + left.unconfirmed.total());
    const kept = app.agent().session_persistence.switch_stranded_steering;
    try std.testing.expectEqual(@as(usize, 0), kept.unsent.total() + kept.unconfirmed.total());
}

test "a switch that fails after it closed a saved session names the steering it stranded once, and keeps no count of it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, app.agent(), true);
    try Runtime(TestApp).beginFresh(&app, app.agent(), .later, null);
    try app.agent().session_persistence.v2.?.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("turn one") },
        .assistant = @constCast("done"),
    } }, types.ConversationLanguage.default());
    app.agent().worker.stranded = unsaved_stranded_steering;
    Runtime(TestApp).beginLiveSessionCancellation(&app, app.agent());

    // The switch left the session, which takes what it owes from the idle worker, and opened none, then failed.
    Runtime(TestApp).closeSessionForSwitch(&app, app.agent());
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "1 queued prompt was not sent. It was not saved, so it cannot come back."));
    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "1 prompt may not have reached the model. It was not saved, so it cannot come back."));
    try expectNoStrandedSteeringLeft(&app);
}

test "a switch that began with no saved session and fails after it opened one names the steering it stranded there" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    // A store, but no saved session, as after a save failed: nothing the person typed has a record.
    try Runtime(TestApp).initializePersistence(&app, app.agent(), true);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    app.agent().worker.queued_unrecorded = 1;
    app.agent().worker.stranded = unsaved_stranded_steering;
    Runtime(TestApp).beginLiveSessionCancellation(&app, app.agent());

    // The switch cleared the conversation and opened the next session, then failed: the person is no longer
    // where the steering was taken.
    Runtime(TestApp).closeSessionForSwitch(&app, app.agent());
    try Runtime(TestApp).beginFresh(&app, app.agent(), .later, null);
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "2 queued prompts were not sent. They were not saved, so they cannot come back."));
    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "1 prompt may not have reached the model. It was not saved, so it cannot come back."));
    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "will not come back"));
    // None goes back into the new session's worker, whose first request would drop it.
    try expectNoStrandedSteeringLeft(&app);
}

/// The paths of a switch that began in no saved session and failed after it cleared that conversation.
const UnsavedSwitchWipe = enum {
    /// `/resume`: the picked session went in, and the install's `closeWritableSession` closed it again.
    resume_installed,
    /// `/new` with a store: `laterInstanceRunPair` or `beginFresh` failed before a session opened.
    new_before_open,
    /// No store at all.
    no_store,
};

fn expectFailedSwitchAfterWipeNamesStranded(path: UnsavedSwitchWipe) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    // A store but no saved session, as after a save failed, or no store: nothing the person typed has a record.
    if (path != .no_store) try Runtime(TestApp).initializePersistence(&app, app.agent(), true);
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    app.agent().worker.queued_unrecorded = 1;
    app.agent().worker.stranded = unsaved_stranded_steering;
    Runtime(TestApp).beginLiveSessionCancellation(&app, app.agent());

    // The switch cleared the conversation it began in, then failed.
    Runtime(TestApp).closeSessionForSwitch(&app, app.agent());
    if (path == .resume_installed) {
        try Runtime(TestApp).beginFresh(&app, app.agent(), .later, null);
        Runtime(TestApp).closeWritableSession(&app, app.agent());
    }
    try std.testing.expect(app.agent().session_persistence.v2 == null);
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "2 queued prompts were not sent. They were not saved, so they cannot come back."));
    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "1 prompt may not have reached the model. It was not saved, so it cannot come back."));
    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "will not come back"));
    // None goes back into the worker, whose next request carries none of the cleared conversation and would drop it.
    try expectNoStrandedSteeringLeft(&app);
}

test "a /resume from no saved session that fails after the picked session went in names the steering it stranded" {
    try expectFailedSwitchAfterWipeNamesStranded(.resume_installed);
}

test "a /new from a store with no saved session that fails before a session opened names the steering it stranded" {
    try expectFailedSwitchAfterWipeNamesStranded(.new_before_open);
}

test "a switch with no session store that fails after it cleared the conversation names the steering it stranded" {
    try expectFailedSwitchAfterWipeNamesStranded(.no_store);
}

test "a switch that fails before it cleared the conversation of no saved session keeps the steering there" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, app.agent(), true);
    app.agent().worker.stranded = unsaved_stranded_steering;
    Runtime(TestApp).beginLiveSessionCancellation(&app, app.agent());

    // Stopping the subagents failed: the switch never left the conversation, so the steering stays in its worker.
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "may not have reached the model"));
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.stranded.unsent.total() + app.agent().worker.stranded.unconfirmed.total());
    try std.testing.expect(!app.agent().session_persistence.switch_left_session);
}

test "a switch that fails after it closed the session and opened none leaves the prompts pending there, and says they come back with it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    var ids: [2]u64 = undefined;
    const old = try queueTwoRecordedThenBeginSwitch(&app, &ids);
    const old_id = try alloc.dupe(u8, old.id());
    defer alloc.free(old_id);
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "2 queued prompts were not sent. They come back when you reopen the session you left."));
    try std.testing.expectEqual(@as(usize, 2), try pendingAfterReopen(&app, paths.workspace, old_id));
}

test "a switch that fails before it left the session and cannot withdraw the prompts says they come back with this session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    var ids: [2]u64 = undefined;
    const v2 = try queueTwoRecordedThenBeginSwitch(&app, &ids);
    const sid = try alloc.dupe(u8, v2.id());
    defer alloc.free(sid);
    // As when appendPendingRecordedInputIds fails: its catch keeps no ids, so no withdrawal can be written.
    app.agent().session_persistence.switch_recorded_input_ids.clearAndFree(app.alloc);
    // The switch fails in stopSubagentsForSwitch, before it closed this session: the person stays here.
    Runtime(TestApp).noteSwitchLosses(&app, app.agent());
    try std.testing.expectEqualStrings(sid, app.agent().session_persistence.v2.?.id());

    try std.testing.expectEqual(@as(usize, 1), noticesSaying(&app, "2 queued prompts were not sent. They come back when you reopen this session."));
    try std.testing.expectEqual(@as(usize, 0), noticesSaying(&app, "the session you left"));
    Runtime(TestApp).closeWritableSession(&app, app.agent());
    try std.testing.expectEqual(@as(usize, 2), try pendingAfterReopen(&app, paths.workspace, sid));
}

/// An app that holds only a launch prompt's state.
const LaunchPromptApp = struct {
    main_agent: struct { submission: @import("../session/submission_state.zig").State = .{} } = .{},
};

/// The words a folder restart into `session_id` prints for the launch prompt
/// `app` holds, which it does not send.
fn launchPromptRestartReason(app: *LaunchPromptApp, session_id: []const u8) ![]const u8 {
    const prompt = Runtime(LaunchPromptApp).takeWaitingLaunchPrompt(&app.main_agent, session_id) orelse return error.TestNoLaunchPrompt;
    defer std.testing.allocator.free(prompt.text);
    try std.testing.expect(!prompt.sends);
    var relaunch = try session_persistence.FolderRelaunch.init("/other", session_id);
    relaunch.unsent_named_session = prompt.named_session;
    return relaunch.unsentReason();
}

test "a plain launch's prompt that a pick moved to wait restarts as for another session (D112)" {
    var app: LaunchPromptApp = .{};
    app.main_agent.submission.launch_prompt = try std.testing.allocator.dupe(u8, "PLAIN_PROMPT");
    // The pick of a session the launch did not name, as `installPickedSession` does.
    app.main_agent.submission.launch_prompt_waits = true;
    try std.testing.expectEqualStrings(
        "the first prompt of the launch was for another session, so it was not sent",
        try launchPromptRestartReason(&app, "picked"),
    );
}

test "a bare --resume's prompt restarts with the words that the launch named no session (D112)" {
    var app: LaunchPromptApp = .{};
    app.main_agent.submission.launch_prompt = try std.testing.allocator.dupe(u8, "BARE_PROMPT");
    app.main_agent.submission.launch_prompt_has_session = false;
    app.main_agent.submission.launch_prompt_waits = true;
    try std.testing.expectEqualStrings(
        "the launch named no session, so its first prompt was not sent",
        try launchPromptRestartReason(&app, "picked"),
    );
}

test "a restored MCP failure reads a 20 KiB zod cause from the full stored copy by handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(alloc, &tmp);
    defer {
        alloc.free(paths.home);
        alloc.free(paths.workspace);
    }
    const home = try TestHome.install(alloc, paths.home);
    defer home.deinit();
    var app = try TestApp.init(alloc, paths.workspace);
    defer app.deinit();
    try configureTestPreferences(&app);
    try Runtime(TestApp).initializePersistence(&app, (&app).agent(), true);
    try Runtime(TestApp).beginFresh(&app, (&app).agent(), .later, null);
    try (&app).agent().session_persistence.v2.?.beginTurn();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const filler = try arena.alloc(u8, 20 * 1024);
    @memset(filler, 'y');
    const full_reply = try arena.print(
        "MCP protocol error -32602: Invalid arguments: [{{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"message\":\"{s}\"}}]",
        .{filler},
    );
    const capability = try Runtime(TestApp).activeChildCapability((&app).agent());
    const prepared = try result_store.prepareManaged(arena, capability, "call-mcp-20k", "mcp_fixture_echo", full_reply.len, full_reply, 16 * 1024);
    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(prepared.memory.preview.?.len <= result_store.summary_preview_bytes);
    const restored_preview_block = try result_store.formatStoredResultOutput(
        arena,
        prepared.memory.output_handle.?,
        prepared.memory.preview.?,
        full_reply.len,
    );
    const persisted: types.PersistedToolResult = .{
        .tool_call_id = @constCast("call-mcp-20k"),
        .tool_name = @constCast("mcp_fixture_echo"),
        .status = .failure,
        .output = restored_preview_block,
        .output_handle = @constCast(prepared.memory.output_handle.?),
        .preview = @constCast(prepared.memory.preview.?),
        .output_bytes = full_reply.len,
        .stored_output_bytes = full_reply.len,
        .truncated = true,
    };
    const detail = (try Runtime(TestApp).historicalMcpFailureCause((&app).agent(), arena, persisted)).?;
    try std.testing.expectEqualStrings("arguments rejected: limit is a string, the schema wants a number", detail);

    // Without a stored handle (old session with preview only), fall back without fabricating text.
    var no_handle = persisted;
    no_handle.output_handle = null;
    const fallback = (try Runtime(TestApp).historicalMcpFailureCause((&app).agent(), arena, no_handle)).?;
    try std.testing.expectEqualStrings("the server rejected the call's parameters (-32602)", fallback);
}
