const std = @import("std");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const wait_card = @import("../../core/agent/wait_card.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const auth_runtime = @import("../../core/auth/auth_runtime.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const turn_clock = @import("../../core/output/turn_clock.zig");
const model_cache_runtime = @import("../../core/app/model_cache_runtime.zig");
const mcp_host_menu_presentation = @import("mcp_host_menu_presentation.zig");
const monitor_menu_presentation = @import("monitor_menu_presentation.zig");
const picker_state = @import("../../core/input/picker_state.zig");
const session_adapter = @import("../../core/session/session_adapter.zig");
const session_catalog = @import("../../core/session/session_catalog.zig");
const session_store = @import("../../core/session/session_store.zig");
const info_panel_presentation = @import("info_panel_presentation.zig");
const usage_presentation = @import("usage_presentation.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const settings_catalog = @import("../../core/config/settings_catalog.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const workspace_access = @import("../../core/workspace/workspace_access.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const workspace_menu = @import("../../core/workspace/workspace_menu.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const transcript_presentation = @import("../../core/output/transcript_presentation.zig");
const effort_menu = @import("../../core/input/effort_menu.zig");
const info_panel = @import("../../core/input/info_panel.zig");
const usage_menu = @import("../../core/session/usage_menu.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const render_request = @import("../render_request.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
const transcript_runtime = @import("../transcript/runtime.zig");

const activity_overlay = render_engine.activity_overlay;
const StreamState = types.StreamState;
const ActivityBlink = render_request.ActivityBlink;
const ActivityProjection = activity_runtime.ActivityProjection;
const InputRuntime = core_input_runtime.Runtime;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

pub const SkillsMenuProjection = struct {
    active: bool = false,
    items: []const skill_runtime.Skill = &.{},
    actual_indices: []const u32 = &.{},
    index_ready: bool = false,
    source_filter: skill_runtime.SkillMenuSourceFilter = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",

    pub fn itemCount(self: SkillsMenuProjection) usize {
        if (self.index_ready) return self.actual_indices.len;
        return skill_runtime.skillMenuFilterQueryCount(
            self.items,
            self.source_filter,
            self.query,
        );
    }

    pub fn itemAt(
        self: SkillsMenuProjection,
        display_index: usize,
    ) ?*const skill_runtime.Skill {
        if (!self.index_ready) {
            const actual_index = skill_runtime.skillMenuActualIndexAtQuery(
                self.items,
                self.source_filter,
                self.query,
                display_index,
            ) orelse return null;
            return &self.items[actual_index];
        }
        if (display_index >= self.actual_indices.len) return null;
        const actual_index: usize = self.actual_indices[display_index];
        if (actual_index >= self.items.len) return null;
        return &self.items[actual_index];
    }
};

pub const ModelMenuProjection = struct {
    active: bool = false,
    load_state: model_cache_runtime.ModelMenuLoadState = .loading,
    catalog_state: model_cache_runtime.ModelMenuCatalogState = .{},
    items: []const model_cache_runtime.ModelMenuItem = &.{},
    shows_display_names: bool = false,
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    /// Whether the team has Token Pass. Only then does the menu name Token
    /// Pass and lead with its models.
    token_pass: bool = false,

    pub fn providerFilter(self: ModelMenuProjection) model_cache_runtime.ModelProviderFilter {
        return @fromBackingInt(@intCast(@min(self.provider_index, model_cache_runtime.model_provider_filter_count - 1)));
    }

    pub fn filteredItemCount(self: ModelMenuProjection) usize {
        return model_cache_runtime.modelMenuFilteredItemCount(self.items, self.providerFilter(), self.query, self.shows_display_names);
    }

    pub fn itemAt(self: ModelMenuProjection, display_index: usize) ?*const model_cache_runtime.ModelMenuItem {
        return model_cache_runtime.modelMenuItemAt(self.items, self.providerFilter(), self.query, self.shows_display_names, display_index);
    }

    pub fn itemLabel(self: ModelMenuProjection, item: model_cache_runtime.ModelMenuItem) []const u8 {
        return item.displayName(self.shows_display_names);
    }
};

pub const SessionMenuProjection = struct {
    active: bool = false,
    load_state: session_catalog.LoadState = .loading,
    summaries: []const session_store.SessionSummary = &.{},
    has_more: bool = false,
    loading_more: bool = false,
    scope: session_catalog.Scope = .current_workspace,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    now_ms: i64 = 0,
    selection_failure: ?session_catalog.ResumeFailure = null,
    /// The rows are a listing's first part; the rest still loads.
    rest_loading: bool = false,
    /// Enter was ignored while sessions were still loading (R3.8).
    enter_while_loading: bool = false,
    /// The session the picker opens, whose row shows it opening.
    opening_id: ?[]const u8 = null,
    /// The picker asks where the session it opens works (D112).
    folder_question: ?FolderQuestion = null,
    /// Animation phase of the opening row's loading marker.
    marker_phase: i16 = 0,

    pub const FolderQuestion = struct {
        /// The folder the session works in, which still exists.
        folder: []const u8,
        session_id: []const u8,
        /// The restart would stop other work here, so the row says what to do.
        refused: bool = false,
    };

    /// Whether a row under the list speaks for the selected session: why
    /// its open failed, or the folder question.
    pub fn hasFeedback(self: SessionMenuProjection) bool {
        return self.selection_failure != null or self.folder_question != null;
    }

    /// Whether the hint row explains why Enter was ignored while the session
    /// list was still loading: derived from loading state so it clears as soon
    /// as the list is ready, fails, or closes (R3.8).
    pub fn showsLoadingEnterHint(self: SessionMenuProjection) bool {
        return self.enter_while_loading and
            (self.load_state == .loading or (self.load_state == .ready and self.rest_loading and self.filteredItemCount() == 0));
    }

    pub fn filteredItemCount(self: SessionMenuProjection) usize {
        return session_catalog.filteredCount(self.summaries, self.query);
    }

    pub fn navigationItemCount(self: SessionMenuProjection) usize {
        return self.filteredItemCount() + @intFromBool(self.has_more);
    }

    pub fn isLoadMoreIndex(self: SessionMenuProjection, display_index: usize) bool {
        return self.has_more and display_index == self.filteredItemCount();
    }

    pub fn itemAt(self: SessionMenuProjection, display_index: usize) ?*const session_store.SessionSummary {
        return session_catalog.summaryAt(self.summaries, self.query, display_index);
    }

    pub fn isOpening(self: SessionMenuProjection, summary: session_store.SessionSummary) bool {
        const id = self.opening_id orelse return false;
        return std.mem.eql(u8, id, summary.id);
    }

    /// Whether a listed row shows its session opening, so the frame keeps
    /// its loading marker blinking.
    pub fn showsOpening(self: SessionMenuProjection) bool {
        if (self.opening_id == null or self.load_state != .ready) return false;
        var index: usize = 0;
        while (self.itemAt(index)) |summary| : (index += 1) {
            if (self.isOpening(summary.*)) return true;
        }
        return false;
    }
};

pub const ForkMenuProjection = struct {
    /// The session's prompts, oldest first.
    points: []const session_adapter.Session.ForkPoint = &.{},
    selected: usize = 0,
    window_start: usize = 0,
    /// While the menu asks whether the fork takes copies of the session's
    /// subagents: how many it can copy (D97).
    question: ?usize = null,

    pub fn active(self: ForkMenuProjection) bool {
        return self.points.len > 0;
    }
};

/// What the `/effort` menu shows: the current model's reasoning effort
/// levels, the one in use, and the one highlighted.
pub const EffortMenuProjection = struct {
    active: bool = false,
    model: []const u8 = "",
    /// The levels that match the query: `default`, then the model's levels.
    levels: []const types.ReasoningEffort = &.{},
    /// The level in use, or null when the query leaves it out.
    current: ?usize = null,
    selected: usize = 0,
    window_start: usize = 0,
};

pub fn effortMenuProjection(menu: *const effort_menu.State) EffortMenuProjection {
    if (!menu.active) return .{};
    return .{
        .active = true,
        .model = menu.model.items,
        .levels = menu.levels(),
        .current = menu.current,
        .selected = menu.selected,
        .window_start = menu.window_start,
    };
}

/// How much an agent's state asks of the user, which decides how bright the
/// agent list draws it.
pub const AgentStateTone = enum {
    /// Nothing is going on.
    idle,
    /// It is working, or finished since the user last looked.
    active,
    /// It waits for the user: an approval, a question, or a request only
    /// the user can continue.
    needs_user,
};

/// Whether a row in the combined agent and monitor list represents an agent or
/// a running monitor of the originating instance.
const AgentsMenuRowKind = enum {
    agent,
    monitor,
};

/// One row of the agent list: an open instance, one of its subagents, or a
/// running monitor of the originating instance, and how it is doing.
pub const AgentsMenuRow = struct {
    kind: AgentsMenuRowKind = .agent,
    /// How fx names it: "main", "fx 3" while several instances are open, a
    /// subagent's own name such as "reviewer", or a monitor's stable ID such
    /// as "mon-1".
    name: []const u8,
    /// A subagent, drawn on its instance's branch.
    subagent: bool = false,
    /// A subagent's own subagent, drawn on its parent's branch.
    nested: bool = false,
    /// Its session's title, or empty before it has one.
    title: []const u8,
    /// What a subagent is for, the one line its parent started it with, which
    /// the row shows while it has no title; empty for an instance and for a
    /// subagent with none.
    purpose: []const u8 = "",
    /// The agent profile it runs in, or empty for the main one, which the
    /// list leaves unnamed.
    profile: []const u8 = "",
    /// What it is doing, such as "needs approval", or "working 12s" while a
    /// subagent is in a tool call, for as long as that call has run.
    state: []const u8,
    state_tone: AgentStateTone = .idle,
    /// The model its turns use, as the agent's settings name it, such as
    /// "anthropic/claude-opus-4-7"; empty when unknown or for monitor rows.
    model: []const u8 = "",
    /// Its reasoning effort, such as "high", when the model takes one and
    /// it is not the default; else empty.
    effort: []const u8 = "",
    /// Formatted monitor summary, such as "every 5m · 4/100"; empty for agent
    /// rows.
    monitor_summary: []const u8 = "",
};

/// The agent list ↓ and Ctrl+X open: every open agent in switch order, each
/// instance followed by its own subagents, then running monitors of the
/// originating instance.
pub const AgentsMenuProjection = struct {
    rows: []const AgentsMenuRow = &.{},
    selected: usize = 0,
    window_start: usize = 0,
    /// Delete closes the selected row: a subagent's, or an instance's while
    /// another stays open.
    selected_closable: bool = false,
    /// The selected row is an instance's, not a subagent's.
    selected_instance: bool = false,
    /// The selected row is a monitor row, so Enter opens its detail and Delete
    /// does not arm or close an agent.
    selected_monitor: bool = false,
    /// The first Delete armed the selected row's close.
    close_armed: bool = false,
    /// What the user typed in the composer to search the list; `rows` holds
    /// the rows that match it.
    search: []const u8 = "",

    /// A search that matches nothing still shows the list, with no rows.
    pub fn active(self: AgentsMenuProjection) bool {
        return self.rows.len > 0 or self.search.len > 0;
    }
};

pub const HelpMenuProjection = struct {
    active: bool = false,
    category: ?command_specs.SlashPresentationCategory = null,
    registry: command_specs.SlashRegistry = .{},
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",

    pub fn filteredItemCount(self: HelpMenuProjection) usize {
        return command_specs.helpCatalogCountForCategory(self.registry, self.category, self.query);
    }

    pub fn itemAt(self: HelpMenuProjection, display_index: usize) ?*const command_specs.PackedSlashSpec {
        return command_specs.helpCatalogSpecAtForCategory(self.registry, self.category, self.query, display_index);
    }
};

pub const SettingsMenuProjection = struct {
    active: bool = false,
    category: settings_catalog.Category = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    snapshot: settings_catalog.Snapshot = .{},
    query: []const u8 = "",
    models: ModelMenuProjection = .{},

    pub fn filteredItemCount(self: SettingsMenuProjection) usize {
        return settings_catalog.filteredCount(self.snapshot, self.category, self.query);
    }

    pub fn itemAt(self: SettingsMenuProjection, display_index: usize) ?settings_catalog.Item {
        return settings_catalog.itemAt(self.snapshot, self.category, self.query, display_index);
    }
};

const StatuslineMenuProjection = struct {
    active: bool = false,
    selected_index: usize = 0,
    snapshot: settings_catalog.Snapshot = .{},
};

pub fn statuslineMenuProjection(
    menu: *const settings_catalog.StatuslineMenu,
    snapshot: settings_catalog.Snapshot,
) StatuslineMenuProjection {
    return .{
        .active = menu.active,
        .selected_index = menu.selected_index,
        .snapshot = snapshot,
    };
}

pub const UsageMenuProjection = usage_presentation.Projection;
pub const usageShowsTables = usage_presentation.showsTables;
pub const usageIsPlan = usage_presentation.isPlan;
pub const usageCodexHasPeriods = usage_presentation.codexHasPeriods;

pub fn usageMenuProjection(
    menu: *const usage_menu.State,
    query: []const u8,
) UsageMenuProjection {
    return .{
        .active = menu.active,
        .period = menu.period,
        .selected_model = menu.selected_model,
        .model_window_start = menu.model_window_start,
        .detail = menu.detail,
        .query = query,
        .snapshot = if (menu.snapshot) |*snapshot| snapshot else null,
    };
}

pub const WorkspaceMenuProjection = struct {
    active: bool = false,
    selected_row: usize = 0,
    primary_directory: []const u8 = "",
    saved_suppressed: bool = false,
    entries: []const workspace_access.Entry = &.{},
};

pub fn workspaceMenuProjection(
    menu: *const workspace_menu.State,
    primary_directory: []const u8,
    access: *const workspace_access.WorkspaceAccess,
) WorkspaceMenuProjection {
    return .{
        .active = menu.active,
        .selected_row = menu.selectedRow(access.entries) orelse 0,
        .primary_directory = primary_directory,
        .saved_suppressed = access.saved_suppressed,
        .entries = access.entries,
    };
}

/// A read-only panel such as `/status` opens: its title, its rows, how far
/// they are scrolled, and whether they do not all fit, so its hint offers ↑↓.
pub const InfoPanelProjection = struct {
    active: bool = false,
    title: []const u8 = "",
    rows: []const info_panel.Row = &.{},
    scroll: usize = 0,
    overflows: bool = false,
};

pub fn infoPanelProjection(panel: *const info_panel.State, cols: u16, terminal_rows: u16) InfoPanelProjection {
    var projection: InfoPanelProjection = .{
        .active = panel.active,
        .title = panel.title(),
        .rows = panel.rows(),
        .scroll = panel.scroll,
    };
    projection.overflows = info_panel_presentation.overflows(projection, cols, terminal_rows);
    return projection;
}

pub const CompactCommandMenuProjection = union(enum) {
    statusline: StatuslineMenuProjection,
    info_panel: InfoPanelProjection,
    workspace: WorkspaceMenuProjection,
};

pub fn settingsMenuProjection(
    menu: *const settings_catalog.Menu,
    snapshot: settings_catalog.Snapshot,
    query: []const u8,
) SettingsMenuProjection {
    return .{
        .active = menu.active,
        .category = menu.category,
        .selected_index = menu.selected_index,
        .window_start = menu.window_start,
        .snapshot = snapshot,
        .query = query,
    };
}

/// `/settings` and the model list under its Model row, for the composer
/// text `text`. While the list is open it owns the search, so the setting
/// rows list as for an empty one.
pub fn settingsMenuWithModels(
    menu: *const settings_catalog.Menu,
    snapshot: settings_catalog.Snapshot,
    cache: *const model_cache_runtime.Runtime,
    text: []const u8,
) SettingsMenuProjection {
    var projection = settingsMenuProjection(menu, snapshot, if (cache.menu.active) "" else text);
    projection.models = modelMenuProjection(cache, text);
    return projection;
}

pub fn helpMenuProjection(
    menu: *const command_specs.HelpMenu,
    registry: command_specs.SlashRegistry,
    query: []const u8,
) HelpMenuProjection {
    return .{
        .active = menu.active,
        .category = menu.category,
        .registry = registry,
        .selected_index = menu.selected_index,
        .window_start = menu.window_start,
        .query = query,
    };
}

/// `text` is the composer text, which holds the menu's search.
pub fn skillsMenuProjection(skills: *const skill_runtime.Runtime, text: []const u8) SkillsMenuProjection {
    return .{
        .active = skills.menuVisible(text),
        .items = skills.items,
        .actual_indices = skills.menu_index.actual_indices.items,
        .index_ready = skills.menu_index_ready,
        .source_filter = skills.menu.source_filter,
        .selected_index = skills.menu.selected_index,
        .window_start = skills.menu.window_start,
        .query = skills.menu.query(text),
    };
}

/// `query` is the menu's search, the composer text.
pub fn modelMenuProjection(cache: *const model_cache_runtime.Runtime, query: []const u8) ModelMenuProjection {
    return .{
        .active = cache.menu.active,
        .load_state = cache.menu.load_state,
        .catalog_state = cache.menu.catalog_state,
        .items = cache.menu.items.items,
        .shows_display_names = cache.menu.shows_display_names,
        .provider_index = cache.menu.provider_index,
        .selected_index = cache.menu.selected_index,
        .window_start = cache.menu.window_start,
        .query = query,
        .token_pass = cache.tokenPassStatus() == .active,
    };
}

pub const max_static_status_activity_rows: u16 = 3;

/// The work that runs for the person while the screen shows other things:
/// hidden subagents that work and the monitors of the agent on screen.
pub const BackgroundWork = struct {
    working_subagents: usize = 0,
    retrying_subagents: usize = 0,
    retrying_cause: []const u8 = "",
    monitors: usize = 0,
    reminders: usize = 0,
};

/// Sliced parts of the idle "waiting on ..." activity row so narrow rows drop
/// hint, clock, cause, and prefix cleanly without cutting mid-clause.
pub const WaitLabel = struct {
    base: []const u8 = "",
    retrying_count: usize = 0,
    cause: []const u8 = "",
    after: []const u8 = "",
    clock: []const u8 = "",
    hint: []const u8 = "",

    pub fn isEmpty(self: WaitLabel) bool {
        return self.base.len == 0;
    }
};

pub const RenderContext = struct {
    slash_registry: command_specs.SlashRegistry = .{},
    stream: StreamState,
    compaction: @import("../../core/output/compaction_activity.zig").Snapshot = .{},
    pending_prompt_activity: bool = false,
    /// The clock of the waiting row while no turn runs: a waiting prompt's from
    /// its Enter, or a switch's the person started (`PromptRow.clockOr`).
    waiting_clock: ?turn_clock.Marks = null,
    completed_assistant_presentation_tail: bool = false,
    // Pacer emitting visible text, including the post-finish tail drain.
    writing_response: bool = false,
    has_api_key: bool,
    model: []const u8,
    pending_images: []const types.ImageAttachment = &.{},
    composer_visible: bool = true,
    permission_mode: types.PermissionMode = .ask,
    steering_messages: []const []const u8 = &.{},
    steering_waits_for_boundary: bool = false,
    fast_indicator_active: bool = false,
    effort: types.ReasoningEffort = .auto,
    model_supports_effort: bool = false,
    ctrl_c_pending: bool = false,
    shimmer_pos: i16 = -render_request.animation_padding,
    now_ms: i64 = 0,
    model_query_active: bool = false,
    copy_query_active: bool = false,
    model_picker_stage: picker_state.ModelPickerStage = .model,
    model_completions_loading: bool = false,
    model_completions_failed: bool = false,
    model_completions: []const []const u8 = &.{},
    model_completion_index: usize = 0,
    model_completion_window_start: usize = 0,
    model_completion_anchor: usize = 0,
    provider_query_active: bool = false,
    provider_picker_stage: picker_state.ProviderPickerStage = .provider,
    provider_picker_completions: []const []const u8 = &.{},
    /// Parallel to `provider_picker_completions`; an empty entry renders no annotation.
    provider_picker_annotations: []const []const u8 = &.{},
    provider_picker_detail_lines: []const []const u8 = &.{},
    provider_picker_completion_index: usize = 0,
    provider_picker_completion_window_start: usize = 0,
    provider_picker_completion_anchor: usize = 0,
    file_query_active: bool = false,
    file_completions: []const file_index.SearchResult = &.{},
    file_completion_index: usize = 0,
    file_completion_has_selection: bool = true,
    file_completion_status: ?[]const u8 = null,
    file_completion_window_start: usize = 0,
    file_completion_anchor: usize = 0,
    file_completions_loading: bool = false,
    file_completions_failed: bool = false,
    inline_completion_suffix: []const u8 = "",
    /// A request waits for the sign-in fx opened for it, or for the person's
    /// answer, so the auth picker shows while the turn is active.
    auth_picker_during_turn: bool = false,
    /// A request waits for the person's answer, which a provider switch
    /// ends, so the provider picker shows while the turn is active.
    provider_picker_during_turn: bool = false,
    auth_picker: auth_runtime.PickerView = .{
        .active = false,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
    },
    skills_menu: SkillsMenuProjection = .{},
    mcp_host_menu: mcp_host_menu_presentation.Projection = .{},
    monitor_menu: monitor_menu_presentation.Projection = .{},
    help_menu: HelpMenuProjection = .{},
    settings_menu: SettingsMenuProjection = .{},
    model_menu: ModelMenuProjection = .{},
    session_menu: SessionMenuProjection = .{},
    fork_menu: ForkMenuProjection = .{},
    effort_menu: EffortMenuProjection = .{},
    agents_menu: AgentsMenuProjection = .{},
    statusline_menu: StatuslineMenuProjection = .{},
    info_panel: InfoPanelProjection = .{},
    usage_menu: UsageMenuProjection = .{},
    workspace_menu: WorkspaceMenuProjection = .{},
    upgrade_status: []const u8 = "",
    /// The agent indicator on the footer's right, such as "fx 2/3 ↓": the
    /// agent on screen and the key that opens the agent list. Empty with a
    /// single agent.
    agent_label: []const u8 = "",
    /// A hidden agent waiting on an answer, shown on the right.
    waiting_note: []const u8 = "",
    /// What MCP has to say, after the notes above on the right.
    mcp_status: []const u8 = "",
    /// The `/hook` command that runs, such as "Running /hook test… Esc twice stops it", shown with the other statuses.
    hook_status: []const u8 = "",
    /// "Preparing trace…" while a `/trace` job runs, shown with the other statuses.
    trace_status: []const u8 = "",
    /// A short note that goes away by itself, such as "Copied to clipboard." (`status_note.zig`), shown with the
    /// other statuses.
    status_note: []const u8 = "",
    /// Whether the note says something failed, so it shows in the warning style.
    status_note_warns: bool = false,
    /// When true, `status_note` may replace an approval's keys row on narrow
    /// widths (used while orphan control-string discard is ignoring plain keys
    /// so the recovery hint is never hidden, R3.8).
    status_note_replaces_hint: bool = false,
    /// A setting change that waits for its hooks, such as "Checking hooks for the permission mode… Esc twice stops it".
    gate_status: []const u8 = "",
    /// What runs out of sight, such as "1 subagent working · 2 monitors",
    /// shown on the right after the status above it (`input_presentation.composeHintRow`).
    background: BackgroundWork = .{},
    /// The activity row while the agent on screen is idle and its own
    /// subagents or active monitors still run, such as "• waiting on 1 monitor
    /// (18m42s) · ↓ to view".
    subagent_wait: WaitLabel = .{},
    /// When `subagent_wait`'s clock started, 0 without one; its bullet blinks
    /// in step with that clock's seconds.
    subagent_wait_since_ms: i64 = 0,
    /// Whether `subagent_wait` includes active monitors, so the hint row does
    /// not duplicate the monitor count while the activity row shows it.
    monitor_wait_active: bool = false,
    danger_status: []const u8 = "",
    danger_status_compact: []const u8 = "",
    esc_clear_armed: bool = false,
    esc_interrupt_armed: bool = false,
    question: ?question_prompt.Projection = null,
    /// The wait a view shows as a card for a subagent's item that only the
    /// person can continue. It takes the block the question panel takes, and
    /// never shows beside one.
    wait_card: ?*const wait_card.WaitCardPrompt = null,
    statusline: ui_render.StatuslineItems = .{},
    activity: ActivityProjection = .none,
    transcript_depth: transcript_presentation.Depth = .inline_mode,
    input: *const InputRuntime,
};

pub fn activeCompactCommandMenu(ctx: RenderContext) ?CompactCommandMenuProjection {
    if (ctx.statusline_menu.active) return .{ .statusline = ctx.statusline_menu };
    if (ctx.info_panel.active) return .{ .info_panel = ctx.info_panel };
    if (ctx.workspace_menu.active) return .{ .workspace = ctx.workspace_menu };
    return null;
}

const steering_composer_gap_rows: u16 = 1;
pub const max_steering_message_rows: u16 = 2;
/// Rows a message layout holds: steering previews show two, fork menu
/// prompts three.
pub const max_message_layout_rows: u16 = 3;

pub const SteeringMessageLayout = struct {
    rows: [max_message_layout_rows][]const u8 = @splat(""),
    row_count: u16 = 0,
    content_width: u16,
    truncated: bool = false,
};

fn steering_unit_width(raw: []const u8) usize {
    var width: usize = 0;
    var safe_start: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const rune = display_width.decodeNextRune(raw, index);
        const end = index + rune.len;
        if (!text_utils.isTerminalSafe(raw[index..end])) {
            width += display_width.visibleWidth(raw[safe_start..index]);
            width += text_utils.terminalSafeVisibleWidth(raw[index..end]);
            safe_start = end;
        }
        index = end;
    }
    return width + display_width.visibleWidth(raw[safe_start..]);
}

/// The offset past the lines of only spaces and tabs that begin at `start`.
fn skipBlankLines(message: []const u8, start: usize) usize {
    var offset = start;
    while (true) {
        var end = offset;
        while (end < message.len and (message[end] == ' ' or message[end] == '\t')) end += 1;
        if (end == message.len) return end;
        if (message[end] != '\n' and message[end] != '\r') return offset;
        const cr = message[end] == '\r';
        end += 1;
        if (cr and end < message.len and message[end] == '\n') end += 1;
        offset = end;
    }
}

/// The end of `message[start..end]` without the spaces and tabs at its end,
/// while something is left. A row of only spaces keeps them.
fn rowEndWithoutBreakSpaces(message: []const u8, start: usize, end: usize) usize {
    var kept = end;
    while (kept > start and (message[kept - 1] == ' ' or message[kept - 1] == '\t')) kept -= 1;
    return if (kept > start) kept else end;
}

/// Borrows at most `max_message_layout_rows` visible row slices; measurement and
/// painting share this layout. Blank lines around text take no row, so a preview
/// never shows an empty row or a lone `…` for them. A message with no text, such
/// as a queued image-only one, keeps its single row so its marker still shows.
pub fn steering_message_layout(
    message: []const u8,
    width: u16,
    waits_for_boundary: bool,
    row_limit: u16,
) SteeringMessageLayout {
    var layout: SteeringMessageLayout = .{
        .content_width = if (waits_for_boundary) width -| 2 else width,
    };
    const limit = @min(row_limit, max_message_layout_rows);
    const first_text = skipBlankLines(message, 0);
    var offset: usize = if (first_text == message.len) 0 else first_text;
    while (layout.row_count < limit) {
        const start = offset;
        var cells: usize = 0;
        var ellipsis_end = start;
        var last_space: ?usize = null;
        while (offset < message.len and message[offset] != '\n' and message[offset] != '\r') {
            const unit = display_width.displayUnitAt(message, offset);
            const raw = message[offset .. offset + unit.byte_len];
            const unit_width = if (message[offset] == '\t')
                1
            else if (text_utils.isTerminalSafe(raw))
                unit.cell_width
            else
                steering_unit_width(raw);
            if (unit_width > layout.content_width - cells) break;
            if (message[offset] == ' ' or message[offset] == '\t') last_space = offset;
            cells += unit_width;
            offset += unit.byte_len;
            if (cells < layout.content_width) ellipsis_end = offset;
        }
        var end = offset;
        // A row cut at a space ends at its last word, without the spaces
        // before the cut.
        var soft_wrap = false;
        const soft_separator = offset < message.len and (message[offset] == ' ' or message[offset] == '\t');
        if (soft_separator) {
            while (offset < message.len and (message[offset] == ' ' or message[offset] == '\t')) offset += 1;
            soft_wrap = true;
        }
        const hard_break = offset < message.len and (message[offset] == '\n' or message[offset] == '\r');
        if (hard_break) {
            const cr = message[offset] == '\r';
            offset += 1;
            if (cr and offset < message.len and message[offset] == '\n') offset += 1;
            offset = skipBlankLines(message, offset);
        } else if (!soft_separator and offset < message.len) {
            if (last_space) |space| {
                if (space > start) {
                    end = space;
                    offset = space + 1;
                    soft_wrap = true;
                }
            }
        }
        if (soft_wrap) end = rowEndWithoutBreakSpaces(message, start, end);
        layout.rows[layout.row_count] = message[start..end];
        layout.row_count += 1;
        if (offset == message.len) break;
        if (layout.row_count == limit or (!hard_break and end == start)) {
            layout.rows[layout.row_count - 1] = message[start..@min(end, ellipsis_end)];
            layout.truncated = true;
            break;
        }
    }
    return layout;
}

/// How many waiting messages the banner shows, the newest ones. One row
/// above them counts the rest, so a long list never covers the rows above
/// it, such as a waiting prompt's card and its notices.
pub const max_banner_messages: usize = 3;

const BannerMessages = struct {
    /// The newest messages, oldest first.
    shown: []const []const u8,
    /// How many older messages are past `max_banner_messages`.
    hidden: usize,
};

fn bannerMessages(messages: []const []const u8) BannerMessages {
    const shown_count = @min(messages.len, max_banner_messages);
    return .{ .shown = messages[messages.len - shown_count ..], .hidden = messages.len - shown_count };
}

/// What the banner paints in its rows: the newest messages that fit and, when any message does not show, one
/// count row above them that counts every one that does not.
const BannerLayout = struct {
    /// The number the count row shows, or null when it does not show.
    hidden_count: ?usize,
    /// The messages that show, oldest first. The oldest shows only its first `oldest_row_limit` rows.
    shown: []const []const u8,
    oldest_row_limit: u16,
    /// The rows the count row and the messages take.
    rows: u16,
};

/// The banner's layout in `row_budget` rows, without the composer gap. The count row shows only with room for a
/// message row under it.
pub fn bannerLayout(
    messages: []const []const u8,
    width: u16,
    waits_for_boundary: bool,
    row_budget: u16,
) BannerLayout {
    const banner = bannerMessages(messages);
    const without_count = fitNewestMessages(banner.shown, width, waits_for_boundary, row_budget);
    const hides_none = banner.hidden == 0 and without_count.start == 0;
    if (hides_none or row_budget <= 1) return without_count.layout(banner.shown, null);
    const under_count = fitNewestMessages(banner.shown, width, waits_for_boundary, row_budget - 1);
    var layout = under_count.layout(banner.shown, banner.hidden + under_count.start);
    layout.rows += 1;
    return layout;
}

/// The newest of a list of messages that fit in a row budget: `messages[start..]`, the oldest of them cut to
/// `oldest_row_limit` rows.
const NewestMessagesFit = struct {
    start: usize,
    oldest_row_limit: u16,
    rows: u16,

    fn layout(fit: NewestMessagesFit, messages: []const []const u8, hidden_count: ?usize) BannerLayout {
        return .{
            .hidden_count = hidden_count,
            .shown = messages[fit.start..],
            .oldest_row_limit = fit.oldest_row_limit,
            .rows = fit.rows,
        };
    }
};

fn fitNewestMessages(
    messages: []const []const u8,
    width: u16,
    waits_for_boundary: bool,
    row_budget: u16,
) NewestMessagesFit {
    var fit: NewestMessagesFit = .{ .start = messages.len, .oldest_row_limit = 0, .rows = 0 };
    while (fit.start > 0 and fit.rows < row_budget) {
        const message_rows = steering_message_layout(
            messages[fit.start - 1],
            width,
            waits_for_boundary,
            max_steering_message_rows,
        ).row_count;
        fit.start -= 1;
        fit.oldest_row_limit = @min(message_rows, row_budget - fit.rows);
        fit.rows += fit.oldest_row_limit;
    }
    return fit;
}

/// Room for the count row's text with any count.
pub const hidden_count_buf_len = 48;

/// The count row's text, such as `… 61 more queued`. Borrows `buf`.
pub fn hiddenCountText(buf: *[hidden_count_buf_len]u8, hidden: usize) []const u8 {
    return std.mem.print(buf, "… {d} more queued", .{hidden}) catch "… more queued";
}

pub fn steeringBannerRowsForMessages(
    messages: []const []const u8,
    waits_for_boundary: bool,
    width: u16,
) u16 {
    if (messages.len == 0 or !waits_for_boundary) return 0;
    const unbounded_rows = std.math.maxInt(u16);
    return bannerLayout(messages, width, waits_for_boundary, unbounded_rows).rows +| steering_composer_gap_rows;
}

pub fn steeringBannerRows(ctx: RenderContext, width: u16) u16 {
    return steeringBannerRowsForMessages(
        ctx.steering_messages,
        ctx.steering_waits_for_boundary,
        width,
    );
}

test "steering banner reserves message rows and one composer gap" {
    for ([_]bool{ false, true }) |waiting| {
        try std.testing.expectEqual(@as(u16, if (waiting) 3 else 0), steeringBannerRowsForMessages(&.{"first\nsecond\nthird"}, waiting, 80));
    }
    try std.testing.expectEqual(
        @as(u16, 0),
        steeringBannerRowsForMessages(&.{}, true, 80),
    );
    try std.testing.expectEqual(
        @as(u16, 0),
        steeringBannerRowsForMessages(&.{ "first", "second" }, false, 80),
    );
    try std.testing.expectEqual(
        @as(u16, 5),
        steeringBannerRowsForMessages(&.{ "first steering message", "second steering message" }, true, 12),
    );
}

test "a long waiting list takes the rows of its newest few messages and one count row" {
    const many = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten" };
    // The newest messages, one row each, the count row, and the composer gap.
    try std.testing.expectEqual(@as(u16, max_banner_messages + 2), steeringBannerRowsForMessages(&many, true, 80));
    const banner = bannerMessages(&many);
    try std.testing.expectEqual(@as(usize, many.len - max_banner_messages), banner.hidden);
    try std.testing.expectEqualStrings("ten", banner.shown[banner.shown.len - 1]);
    try std.testing.expectEqual(max_banner_messages, banner.shown.len);
    var buf: [hidden_count_buf_len]u8 = undefined;
    try std.testing.expectEqualStrings("… 7 more queued", hiddenCountText(&buf, banner.hidden));
    // A list that fits shows every message and no count row.
    const few = many[0..max_banner_messages];
    try std.testing.expectEqual(@as(usize, 0), bannerMessages(few).hidden);
    try std.testing.expectEqual(@as(u16, max_banner_messages + 1), steeringBannerRowsForMessages(few, true, 80));
}

test "a banner too short for its newest messages counts every message it hides" {
    const messages = [_][]const u8{ "long-1\nmore", "long-2\nmore", "long-3\nmore", "long-4\nmore", "long-5\nmore" };

    // The count row and two messages of two rows each: three are hidden, one of them a newest one.
    const short = bannerLayout(&messages, 60, true, 5);
    try std.testing.expectEqual(@as(?usize, 3), short.hidden_count);
    try std.testing.expectEqual(@as(usize, 2), short.shown.len);
    try std.testing.expectEqualStrings("long-4\nmore", short.shown[0]);
    try std.testing.expectEqual(@as(u16, 2), short.oldest_row_limit);
    try std.testing.expectEqual(@as(u16, 5), short.rows);

    // Three messages that do not fit get a count row too.
    const three = bannerLayout(messages[2..], 60, true, 3);
    try std.testing.expectEqual(@as(?usize, 2), three.hidden_count);
    try std.testing.expectEqual(@as(usize, 1), three.shown.len);
    try std.testing.expectEqual(@as(u16, 3), three.rows);

    // One row leaves no room for a message under a count row.
    const one_row = bannerLayout(&messages, 60, true, 1);
    try std.testing.expectEqual(@as(?usize, null), one_row.hidden_count);
    try std.testing.expectEqualStrings("long-5\nmore", one_row.shown[0]);
    try std.testing.expectEqual(@as(u16, 1), one_row.oldest_row_limit);

    // With room for all, the row count the footer reserves is the layout's, with the composer gap.
    const roomy = bannerLayout(&messages, 60, true, std.math.maxInt(u16));
    try std.testing.expectEqual(@as(?usize, 2), roomy.hidden_count);
    try std.testing.expectEqual(roomy.rows + steering_composer_gap_rows, steeringBannerRowsForMessages(&messages, true, 60));
}

test "steering preview layout retains prefix slices at row boundaries" {
    const cases = [_]struct { text: []const u8, width: u16, first: []const u8, second: []const u8, truncated: bool }{
        .{ .text = "first\r\nsecond\nthird", .width = 20, .first = "first", .second = "second", .truncated = true },
        .{ .text = "abcdefghij", .width = 4, .first = "abcd", .second = "efg", .truncated = true },
        .{ .text = "abcd\nefgh", .width = 4, .first = "abcd", .second = "efgh", .truncated = false },
        .{ .text = "one two three", .width = 7, .first = "one two", .second = "three", .truncated = false },
        .{ .text = "abc \ndef", .width = 3, .first = "abc", .second = "def", .truncated = false },
        .{ .text = "界海語", .width = 3, .first = "界", .second = "海", .truncated = true },
        .{ .text = "first\n\nthird", .width = 20, .first = "first", .second = "third", .truncated = false },
        .{ .text = "\n \t\nfirst\r\n\r\n  \nsecond\nthird", .width = 20, .first = "first", .second = "second", .truncated = true },
    };
    for (cases) |case| {
        const layout = steering_message_layout(case.text, case.width, false, 2);
        try std.testing.expectEqual(@as(u16, 2), layout.row_count);
        try std.testing.expectEqualStrings(case.first, layout.rows[0]);
        try std.testing.expectEqualStrings(case.second, layout.rows[1]);
        try std.testing.expectEqual(case.truncated, layout.truncated);
    }
}

test "steering preview rows never end in the spaces of their wrap point" {
    const cases = [_]struct { text: []const u8, width: u16, first: []const u8, second: []const u8 }{
        // The run crosses the cut.
        .{ .text = "aaaa  bbbb", .width = 5, .first = "aaaa", .second = "bbbb" },
        // The run comes before the last space that fits.
        .{ .text = "aa  bbbbbb", .width = 7, .first = "aa", .second = "bbbbbb" },
        // The run crosses the cut and a line break follows it.
        .{ .text = "aaaa  \nbbb", .width = 5, .first = "aaaa", .second = "bbb" },
        // A row of only spaces keeps them, so it still takes its row.
        .{ .text = "      bbbb", .width = 4, .first = "    ", .second = "bbbb" },
        // A row that ends at a line break, not at a cut, keeps its spaces.
        .{ .text = "aaaa \nbbb", .width = 10, .first = "aaaa ", .second = "bbb" },
        // Tabs in the run stay off the row too, before the last space that
        // fits and across the cut.
        .{ .text = "aa\t bbbbbb", .width = 6, .first = "aa", .second = "bbbbbb" },
        .{ .text = "aaaa\t\tbbbb", .width = 5, .first = "aaaa", .second = "bbbb" },
    };
    for (cases) |case| {
        const layout = steering_message_layout(case.text, case.width, false, 2);
        try std.testing.expectEqual(@as(u16, 2), layout.row_count);
        try std.testing.expectEqualStrings(case.first, layout.rows[0]);
        try std.testing.expectEqualStrings(case.second, layout.rows[1]);
    }
}

test "a one-row steering preview cut at a run of spaces ends at its last word before its ellipsis" {
    for ([_][]const u8{ "aaaa  bbbb", "aaaa\t\tbbbb" }) |text| {
        const layout = steering_message_layout(text, 6, false, 1);
        try std.testing.expectEqual(@as(u16, 1), layout.row_count);
        try std.testing.expect(layout.truncated);
        try std.testing.expectEqualStrings("aaaa", layout.rows[0]);
    }
}

test "steering preview layout skips blank lines, so they draw no empty row or lone ellipsis" {
    const trailing = steering_message_layout("only line\n  \n\n", 20, false, 2);
    try std.testing.expectEqual(@as(u16, 1), trailing.row_count);
    try std.testing.expectEqualStrings("only line", trailing.rows[0]);
    try std.testing.expect(!trailing.truncated);

    // A message with no text keeps one row, as a queued image-only message needs.
    for ([_][]const u8{ "", " \n\t\n" }) |no_text| {
        const blank = steering_message_layout(no_text, 20, false, 2);
        try std.testing.expectEqual(@as(u16, 1), blank.row_count);
        try std.testing.expect(!blank.truncated);
    }
    try std.testing.expectEqual(@as(u16, 2), steeringBannerRowsForMessages(&.{" \n "}, true, 80));

    // A queued steering message with a blank line reserves its two real rows.
    try std.testing.expectEqual(@as(u16, 3), steeringBannerRowsForMessages(&.{"first\n\nthird"}, true, 80));
}

pub fn transientActivityGapRows(shell: *const TranscriptRuntime, tool_before_activity: bool) u16 {
    if (tool_before_activity) return 0;
    return shell.transientAssistantGapRows();
}

pub fn activityOverlayInput(
    shell: *TranscriptRuntime,
    projection: ActivityProjection,
    place_mid_line_active: bool,
    cursor_row: u16,
    cursor_col: u16,
    footer_top_for_extra: u16,
) activity_overlay.Input {
    const entry_bound_active = switch (projection) {
        .tool_slot => true,
        .none, .turn_thinking => false,
    };
    const active_label_present = switch (projection) {
        .turn_thinking => true,
        .tool_slot => |slot| slot.thinking_label != null,
        .none => false,
    };
    const tool_before_activity = switch (projection) {
        .tool_slot => |slot| slot.thinking_label != null,
        .none, .turn_thinking => false,
    };
    const stream_active = switch (projection) {
        .tool_slot => |slot| slot.active,
        .none, .turn_thinking => false,
    };
    const placement_cursor_col = if (entry_bound_active and stream_active and cursor_col == 1)
        2
    else
        cursor_col;
    return .{
        .active_label_present = active_label_present,
        .activity_rows = activityProjectionRows(projection, shell.layout.cols),
        .tool_before_activity = tool_before_activity,
        .cursor_row = cursor_row,
        .cursor_col = placement_cursor_col,
        .transient_gap_rows = transientActivityGapRows(shell, tool_before_activity),
        .place_mid_line_active = place_mid_line_active,
        .entry_bound_active = entry_bound_active,
        .stream_active = stream_active,
        .footer_top_for_extra = footer_top_for_extra,
        .footer_clearance_rows = if (active_label_present)
            render_engine.transcript_blocks.footerBoundaryGapRowsForTail(.turn_summary)
        else
            0,
    };
}

pub fn activityProjectionRows(projection: ActivityProjection, cols: u16) u16 {
    return switch (projection) {
        .turn_thinking => |thinking| if (thinking.tone == .thinking)
            1
        else
            shimmer_runtime.staticActivityLabelRows(thinking.label, cols, max_static_status_activity_rows),
        .none, .tool_slot => 1,
    };
}

pub fn frameOwnedActivityProjection(
    buf: []u8,
    shell: *TranscriptRuntime,
    ctx: RenderContext,
    approval: ?approval_prompt.Projection,
) ActivityProjection {
    if (approval != null or ctx.question != null) return .none;
    const compaction = activity_status.compactionProjection(buf, ctx.compaction, ctx.now_ms);
    switch (waitRow(ctx)) {
        .waiting => |clock| return activity_status.waitingProjection(buf, clock, ctx.now_ms),
        .none => {},
    }
    switch (ctx.activity) {
        .tool_slot => {},
        .turn_thinking => |thinking| {
            if (thinking.tone != .thinking) return fitStatusLabel(thinking, shell.layout.cols);
        },
        .none => {},
    }
    if (compaction != .none) return compaction;
    const turn = turnActivityProjection(buf, shell, ctx);
    if (turn == .none and !ctx.subagent_wait.isEmpty()) {
        return fitWaitStatusLabel(buf, ctx.subagent_wait, shell.layout.cols);
    }
    return turn;
}

fn balanceParensPrefix(text: []const u8) []const u8 {
    var trimmed = std.mem.trimEnd(u8, text, " ");
    while (trimmed.len > 0) {
        var open: usize = 0;
        var close: usize = 0;
        for (trimmed) |c| {
            if (c == '(') open += 1 else if (c == ')') close += 1;
        }
        if (open == close) return trimmed;
        const ch: u8 = if (open > close) '(' else ')';
        const cut = std.mem.findScalarLast(u8, trimmed, ch) orelse break;
        trimmed = std.mem.trimEnd(u8, trimmed[0..cut], " ");
    }
    return trimmed;
}

fn formatWaitLabel(
    buf: []u8,
    label: WaitLabel,
    include_prefix: bool,
    cause: []const u8,
    add_ellipsis: bool,
    include_clock: bool,
    include_hint: bool,
) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    const prefix = "• waiting on ";
    const base = if (!include_prefix and std.mem.startsWith(u8, label.base, prefix))
        label.base[prefix.len..]
    else
        label.base;
    writer.writeAll(base) catch return null;
    if (label.retrying_count > 0) {
        writer.print(" ({d} retrying", .{label.retrying_count}) catch return null;
        if (cause.len > 0) {
            writer.writeAll(" · ") catch return null;
            writer.writeAll(cause) catch return null;
            if (add_ellipsis) writer.writeAll("…") catch return null;
        }
        writer.writeByte(')') catch return null;
    }
    writer.writeAll(label.after) catch return null;
    if (include_clock) writer.writeAll(label.clock) catch return null;
    if (include_hint) writer.writeAll(label.hint) catch return null;
    return writer.buffered();
}

/// Drop ladder into `buf` (clamped to `buf.len`): hint, clock, truncated cause
/// with ellipsis and balanced parens, cause, then prefix.
fn fitWaitStatusLabel(buf: []u8, label: WaitLabel, cols: u16) ActivityProjection {
    const steps = [_]struct { cause: []const u8, clock: bool, hint: bool }{
        .{ .cause = label.cause, .clock = true, .hint = true },
        .{ .cause = label.cause, .clock = true, .hint = false },
        .{ .cause = label.cause, .clock = false, .hint = false },
    };
    for (steps) |step| {
        if (formatWaitLabel(buf, label, true, step.cause, false, step.clock, step.hint)) |out| {
            if (cols == 0 or fitsColumns(out, cols)) {
                return .{ .turn_thinking = .{ .label = out, .tone = .live } };
            }
        }
    }
    if (label.retrying_count > 0 and label.cause.len > 0 and cols > 0) {
        if (formatWaitLabel(buf, label, true, "", false, false, false)) |frame| {
            const overhead = display_width.visibleWidthIgnoringAnsi(frame) + display_width.visibleWidth(" · …");
            if (cols > overhead) {
                const room = cols - overhead;
                const raw_prefix = display_width.prefixByWidthIgnoringAnsi(label.cause, room);
                const balanced = balanceParensPrefix(raw_prefix);
                if (balanced.len > 0) {
                    if (formatWaitLabel(buf, label, true, balanced, true, false, false)) |out| {
                        if (fitsColumns(out, cols)) {
                            return .{ .turn_thinking = .{ .label = out, .tone = .live } };
                        }
                    }
                }
            }
        }
    }
    if (formatWaitLabel(buf, label, true, "", false, false, false)) |no_cause| {
        if (cols == 0 or fitsColumns(no_cause, cols)) {
            return .{ .turn_thinking = .{ .label = no_cause, .tone = .live } };
        }
    }
    if (formatWaitLabel(buf, label, false, "", false, false, false)) |compact| {
        return .{ .turn_thinking = .{ .label = compact, .tone = .live } };
    }
    const clamped = text_utils.utf8PrefixByBytes(label.base, buf.len);
    @memcpy(buf[0..clamped.len], clamped);
    return .{ .turn_thinking = .{ .label = buf[0..clamped.len], .tone = .live } };
}

fn fitsColumns(label: []const u8, cols: u16) bool {
    return display_width.prefixByWidthIgnoringAnsi(label, cols).len == label.len;
}

/// A status with a short form shows it when the full label is wider than the
/// row, so the action at the end of a "needs you" line is never clipped.
fn fitStatusLabel(thinking: ActivityProjection.TurnThinking, cols: u16) ActivityProjection {
    const short = thinking.short_label orelse return .{ .turn_thinking = thinking };
    // The prefix reads the label only up to its first character past
    // `cols`, so a long label costs a frame no more than a short one.
    if (cols == 0 or display_width.prefixByWidthIgnoringAnsi(thinking.label, cols).len == thinking.label.len) {
        return .{ .turn_thinking = thinking };
    }
    return .{ .turn_thinking = .{ .label = short, .tone = thinking.tone } };
}

// At no columns the row draws neither form, so the status keeps the full one.
test "a status keeps its full label at no columns" {
    const thinking: ActivityProjection.TurnThinking = .{
        .label = "\u{26a0} Blocked by the content filter \u{b7} press Esc and rephrase",
        .short_label = "\u{26a0} Blocked \u{b7} Esc",
        .tone = .danger,
    };
    try std.testing.expectEqualStrings(thinking.label, fitStatusLabel(thinking, 0).turn_thinking.label);
}

test "a status shows its short form only when the row is narrower than its text" {
    const thinking: ActivityProjection.TurnThinking = .{
        .label = "⚠ Blocked by the content filter · press Esc and rephrase",
        .short_label = "⚠ Blocked by content filter · Esc, then rephrase",
        .tone = .danger,
    };
    try std.testing.expectEqualStrings(thinking.label, fitStatusLabel(thinking, 80).turn_thinking.label);
    const width: u16 = @intCast(display_width.visibleWidthIgnoringAnsi(thinking.label));
    try std.testing.expectEqualStrings(thinking.label, fitStatusLabel(thinking, width).turn_thinking.label);
    const narrow = fitStatusLabel(thinking, width - 1).turn_thinking;
    try std.testing.expectEqualStrings(thinking.short_label.?, narrow.label);
    try std.testing.expectEqual(ActivityProjection.Tone.danger, narrow.tone);

    var no_short = thinking;
    no_short.short_label = null;
    try std.testing.expectEqualStrings(thinking.label, fitStatusLabel(no_short, 20).turn_thinking.label);
}

test "a status reads its label only up to the columns of its row" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    for ([_]usize{ 60, 600 }, 0..) |words, index| {
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(alloc);
        try label.appendSlice(alloc, "\u{26a0} ");
        for (0..words) |_| try label.appendSlice(alloc, "word ");
        const thinking: ActivityProjection.TurnThinking = .{ .label = label.items, .short_label = "\u{26a0} short", .tone = .danger };
        const before = display_width.unitReadsForTest();
        try std.testing.expectEqualStrings("\u{26a0} short", fitStatusLabel(thinking, 40).turn_thinking.label);
        reads[index] = display_width.unitReadsForTest() - before;
    }
    errdefer std.debug.print("{d} reads for 60 words, {d} for 600\n", .{ reads[0], reads[1] });
    try std.testing.expectEqual(reads[0], reads[1]);
}

/// How the activity row's bullet shows in this frame: on the clock of what
/// holds the row, or with the animation for a row with no clock.
pub fn frameActivityBlink(ctx: RenderContext) ActivityBlink {
    if (ctx.compaction.operation) |op| {
        if (op.active() and op.visible(ctx.now_ms)) {
            return clockBlink(activity_status.compactionClock(op), ctx.now_ms);
        }
    }
    // The frame that paints a waiting row is no animation (`waitHoldsRow`),
    // so its bullet blinks on the clock from Enter, the cycle the turn's row
    // goes on with.
    switch (waitRow(ctx)) {
        .none => {},
        .waiting => |clock| return clockBlink(activity_status.waitingStream(clock), ctx.now_ms),
    }
    if (subagentWaitShown(ctx)) {
        // No turn clock while idle: blink on the wait's own clock, so each
        // displayed second is one on/off period.
        return clockBlink(.{ .turn_started_ms = ctx.subagent_wait_since_ms }, ctx.now_ms);
    }
    return clockBlink(ctx.stream, ctx.now_ms);
}

/// The bullet on `clock`'s turn clock, or with the animation when it times
/// nothing, such as "waiting on N subagents" after a turn that saved no end
/// time.
fn clockBlink(clock: StreamState, now_ms: i64) ActivityBlink {
    const lit = activity_status.activityBlinkVisible(clock, now_ms) orelse return .animation;
    return .of(lit);
}

/// Whether the waiting row holds the activity row, and on which clock.
const WaitRow = union(enum) {
    none,
    waiting: turn_clock.Marks,
};

/// A compaction takes the row first. A running turn shows its own row, on
/// the clock its prompt handed it. With no turn running, a waiting prompt, or
/// a switch the person started, shows Working on its clock from Enter, from
/// the first frame and over a status the last turn left
/// (`tests/tla/turn_clock/TurnRow.tla` FirstFrameHasClock, WorkingWhileSetup).
fn waitRow(ctx: RenderContext) WaitRow {
    if (ctx.compaction.operation) |op| {
        if (op.visible(ctx.now_ms)) return .none;
    }
    if (ctx.stream.active) return .none;
    const clock = ctx.waiting_clock orelse return .none;
    if (clock.started_ms <= 0) return .none;
    // A wall clock that stepped back still shows (0s) and a lit bullet.
    var shown = clock;
    shown.started_ms = @min(clock.started_ms, ctx.now_ms);
    return .{ .waiting = shown };
}

/// Whether the waiting row holds the activity row. It changes only on its
/// beat (`activity_status.nextBeatMs`), so the frame that paints it is no
/// animation.
pub fn waitHoldsRow(ctx: RenderContext) bool {
    return waitRow(ctx) != .none;
}

/// Whether the activity row is the "waiting on ..." one: nothing of
/// the agent's own turn is going on or still being written out.
fn subagentWaitShown(ctx: RenderContext) bool {
    return !ctx.subagent_wait.isEmpty() and !ctx.stream.active and !ctx.pending_prompt_activity and
        !ctx.writing_response and !ctx.completed_assistant_presentation_tail;
}

/// Whether the activity row currently displays the "waiting on ..." label
/// rather than a higher-priority approval, question, compaction, or status row.
pub fn subagentWaitRowShown(ctx: RenderContext, approval_active: bool) bool {
    if (!subagentWaitShown(ctx)) return false;
    if (approval_active or ctx.question != null) return false;
    if (waitRow(ctx) != .none) return false;
    switch (ctx.activity) {
        .turn_thinking => |thinking| if (thinking.tone != .thinking) return false,
        .none, .tool_slot => {},
    }
    if (ctx.compaction.operation) |op| {
        if (op.visible(ctx.now_ms)) return false;
    }
    return true;
}

/// Whether the activity row displays a wait label that already counts active
/// monitors, so the hint row omits its duplicate monitor count.
fn monitorWaitShown(ctx: RenderContext, approval_active: bool) bool {
    return ctx.monitor_wait_active and subagentWaitRowShown(ctx, approval_active);
}

fn turnActivityProjection(
    buf: []u8,
    shell: *TranscriptRuntime,
    ctx: RenderContext,
) ActivityProjection {
    _ = shell;
    if (!ctx.stream.active) {
        if (ctx.completed_assistant_presentation_tail) {
            var deferred_stream = ctx.stream;
            deferred_stream.phase = .generating;
            deferred_stream.last_activity_kind = null;
            if (activity_status.buildTurnLabel(buf, deferred_stream, ctx.now_ms)) |label| {
                return .{ .turn_thinking = .{ .label = label } };
            }
            return .{ .turn_thinking = .{ .label = "• Generating" } };
        }
        if (!ctx.writing_response) return .none;
        return .{ .turn_thinking = .{
            .label = activity_status.buildCompletedTurnLabel(buf, ctx.stream),
            .tone = .neutral,
        } };
    }

    var visible_stream = ctx.stream;
    visible_stream.last_activity_kind = null;
    if (activity_status.buildTurnLabel(buf, visible_stream, ctx.now_ms)) |label| {
        return .{ .turn_thinking = .{ .label = label } };
    }
    return .{ .turn_thinking = .{
        .label = activity_status.markedTurnPhaseLabel(visible_stream.phase),
    } };
}

fn toolSlotLabelWithTokens(buf: []u8, label: []const u8, stream: StreamState) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(label) catch return label;
    activity_status.appendTurnTokenSuffix(&out, stream) catch return out.buffered();
    return out.buffered();
}

fn appendConnectedToolLabel(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    label: []const u8,
    cols: u16,
) !void {
    var marker_start: usize = 0;
    while (marker_start < label.len and label[marker_start] == 0x1b) {
        const ansi_end = display_width.ansiSequenceEnd(label, marker_start);
        if (ansi_end <= marker_start) break;
        marker_start = ansi_end;
    }
    const marker = display_width.decodeNextRune(label, marker_start);
    if (marker.len == 0) return;
    const marker_end = @min(marker_start + marker.len, label.len);
    const marker_bytes = label[marker_start..marker_end];
    const line_end = std.mem.findScalar(u8, label[marker_end..], '\n') orelse label[marker_end..].len;

    // The live label arrives with the formatter's bold styling; the connected
    // row belongs to the dimmed group block, so restyle it plain gray.
    var connected: std.ArrayList(u8) = .empty;
    defer connected.deinit(alloc);
    try connected.appendSlice(alloc, ui_render.statusline_style);
    // `■` is the cancelled marker older sessions recorded before `▪`.
    if (std.mem.eql(u8, marker_bytes, "●") or std.mem.eql(u8, marker_bytes, "▪") or std.mem.eql(u8, marker_bytes, "■")) {
        try connected.appendSlice(alloc, "└");
        try appendWithoutAnsi(alloc, &connected, label[marker_end .. marker_end + line_end]);
    } else {
        try appendWithoutAnsi(alloc, &connected, label[0 .. marker_end + line_end]);
    }

    const clipped = try render_engine.transcript_blocks.formatCompactCommandStatus(
        alloc,
        connected.items,
        cols,
    );
    defer alloc.free(clipped);
    try out.appendSlice(alloc, clipped);
    try out.appendSlice(alloc, ui_render.reset_style);
}

fn appendWithoutAnsi(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) !void {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            const ansi_end = display_width.ansiSequenceEnd(text, index);
            if (ansi_end > index) {
                index = ansi_end;
                continue;
            }
        }
        try out.append(alloc, text[index]);
        index += 1;
    }
}

pub fn activityProjectionLabel(projection: ActivityProjection) ?[]const u8 {
    return switch (projection) {
        .none => null,
        .turn_thinking => |thinking| thinking.label,
        .tool_slot => |slot| slot.thinking_label orelse slot.fallback_label,
    };
}

test "skillsMenuProjection mirrors runtime menu state" {
    var skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "managed desc", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
        .{ .name = "workspace", .description = "workspace desc", .path = "/tmp/workspace/SKILL.md", .source = .workspace_fx },
    };
    var runtime: skill_runtime.Runtime = .{ .items = &skills };
    runtime.menu.active = true;
    runtime.menu.source_filter = .fx;
    runtime.menu.selected_index = 1;
    runtime.menu.window_start = 1;

    const projection = skillsMenuProjection(&runtime, "work");

    try std.testing.expect(projection.active);
    try std.testing.expectEqual(@as(usize, skills.len), projection.items.len);
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.fx, projection.source_filter);
    try std.testing.expectEqual(@as(usize, 1), projection.selected_index);
    try std.testing.expectEqual(@as(usize, 1), projection.window_start);
    try std.testing.expectEqualStrings("work", projection.query);
}

test "skillsMenuProjection hides zero-result mentions and preserves command menus" {
    var skills = [_]skill_runtime.Skill{
        .{ .name = "managed", .description = "managed desc", .path = "/tmp/managed/SKILL.md", .source = .global_fx },
    };
    var runtime: skill_runtime.Runtime = .{ .items = &skills };

    runtime.openMenuAt(.dollar, .{ .start = 0, .end = "$missing".len }, "$missing");
    try std.testing.expect(!skillsMenuProjection(&runtime, "$missing").active);
    try std.testing.expect(skillsMenuProjection(&runtime, "$man").active);

    runtime.openMenuAt(.command, null, "missing");
    try std.testing.expect(skillsMenuProjection(&runtime, "missing").active);
}

test "modelMenuProjection mirrors cache-owned catalog state" {
    var cache = model_cache_runtime.Runtime.init(std.testing.allocator, "/v1/models");
    defer cache.deinit();
    cache.menu.load_state = .failed;
    cache.menu.catalog_state = .{
        .access_level = .public_only,
        .public_only_reason = .credential_refresh_failed,
        .private_models_hidden = true,
        .failure = .{ .category = .transport, .retryable = true },
    };

    const projection = modelMenuProjection(&cache, "");

    try std.testing.expectEqual(cache.menu.load_state, projection.load_state);
    try std.testing.expectEqual(cache.menu.catalog_state, projection.catalog_state);
}

pub fn activityFallbackLabel(buf: []u8, projection: ActivityProjection, ctx: RenderContext) []const u8 {
    return switch (projection) {
        .none => "",
        .turn_thinking => |thinking| thinking.label,
        .tool_slot => |slot| slot.thinking_label orelse toolSlotLabelWithTokens(buf, slot.fallback_label, ctx.stream),
    };
}

pub fn appendActivityToolLabel(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    projection: ActivityProjection,
    cols: u16,
) !void {
    switch (projection) {
        .tool_slot => |slot| if (slot.thinking_label != null) {
            try appendConnectedToolLabel(alloc, out, slot.fallback_label, cols);
        },
        .none, .turn_thinking => {},
    }
}

test "frame-owned thinking activity projects the thinking label" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{ .active = true, .phase = .thinking },
        .has_api_key = true,
        .model = "gpt-5.1",
        .shimmer_pos = 0,
        .input = &input,
    };

    var dot_buf: [128]u8 = undefined;
    switch (frameOwnedActivityProjection(&dot_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings("• Thinking", thinking.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "frame compaction overrides idle and tool activity but not blocking feedback or questions" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var state: @import("../../core/output/compaction_activity.zig").State = .{};
    const id = state.begin(.manual, null, 1_000);
    state.running(id, .summary);
    var ctx: RenderContext = .{
        .stream = .{},
        .compaction = state.snapshot,
        .now_ms = 2_500,
        .has_api_key = true,
        .model = "test",
        .input = &input,
    };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("• Compacting 0% (1s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    try std.testing.expectEqual(ActivityBlink.dark, frameActivityBlink(ctx));
    try std.testing.expect(!ctx.stream.active);
    ctx.activity = .{ .tool_slot = .{ .entry_id = 1, .fallback_label = "reading", .active = true, .kind = .read } };
    try std.testing.expectEqualStrings("• Compacting 0% (1s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    ctx.activity = .{ .turn_thinking = .{ .label = "Blocking status", .tone = .danger } };
    try std.testing.expectEqualStrings("Blocking status", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    ctx.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(frameOwnedActivityProjection(&buf, &shell, ctx, null) == .none);
    ctx.question = null;
    state.settle(id, .{ .outcome = .cancelled }, 2_500);
    ctx.compaction = state.snapshot;
    ctx.activity = .none;
    try std.testing.expectEqual(ActivityProjection.Tone.neutral, frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.tone);
    try std.testing.expect(state.dismiss(id, state.snapshot.revision));
    ctx.compaction = state.snapshot;
    try std.testing.expect(frameOwnedActivityProjection(&buf, &shell, ctx, null) == .none);
}

test "an idle agent waiting on its subagents shows a live row that a turn or question replaces" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "test",
        .input = &input,
    };
    var buf: [256]u8 = undefined;
    try std.testing.expect(frameOwnedActivityProjection(&buf, &shell, ctx, null) == .none);

    ctx.subagent_wait = .{ .base = "• waiting on 3 subagents", .hint = " · ↓ to view" };
    const waiting = frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking;
    try std.testing.expectEqualStrings("• waiting on 3 subagents · ↓ to view", waiting.label);
    try std.testing.expectEqual(ActivityProjection.Tone.live, waiting.tone);
    // A row narrower than the label drops the key hint instead of wrapping.
    shell.layout.cols = 30;
    try std.testing.expectEqualStrings("• waiting on 3 subagents", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    shell.layout.cols = 0;
    // Without a clock, the frame phase drives the blink.
    ctx.now_ms = 10_000;
    try std.testing.expectEqual(ActivityBlink.animation, frameActivityBlink(ctx));
    // With a clock, each of its seconds starts with the bullet on.
    ctx.subagent_wait_since_ms = 10_300;
    ctx.now_ms = 10_500;
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
    ctx.now_ms = 10_900;
    try std.testing.expectEqual(ActivityBlink.dark, frameActivityBlink(ctx));
    ctx.now_ms = 11_300;
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
    ctx.subagent_wait_since_ms = 0;

    // A waiting prompt's row takes the subagents' place, on its clock from Enter.
    ctx.pending_prompt_activity = true;
    ctx.waiting_clock = .{ .started_ms = 10_000 };
    try std.testing.expectEqualStrings("• Working (1s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    ctx.pending_prompt_activity = false;
    ctx.waiting_clock = null;

    ctx.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(frameOwnedActivityProjection(&buf, &shell, ctx, null) == .none);
}

test "a waiting prompt's first frame says Working with its seconds from Enter, over a status the last turn left" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{},
        .pending_prompt_activity = true,
        .waiting_clock = .{ .started_ms = 20_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };

    var label_buf: [128]u8 = undefined;
    switch (frameOwnedActivityProjection(&label_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqualStrings("• Working (0s)", thinking.label);
            try std.testing.expectEqual(ActivityProjection.Tone.live, thinking.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
    try std.testing.expect(waitHoldsRow(ctx));

    var retry_ctx = ctx;
    retry_ctx.activity = .{ .turn_thinking = .{
        .label = "Previous request failed",
        .tone = .danger,
    } };
    switch (frameOwnedActivityProjection(&label_buf, &shell, retry_ctx, null)) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings("• Working (0s)", thinking.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "a waiting row counts from Enter and blinks on that one clock" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .pending_prompt_activity = true,
        .waiting_clock = .{ .started_ms = 18_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("• Working (2s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    ctx.waiting_clock = .{ .started_ms = 5_000 };
    ctx.now_ms = 5_000 + 75 * std.time.ms_per_s;
    try std.testing.expectEqualStrings("• Working (1m15s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);

    // Each of its seconds starts with the bullet on.
    ctx.waiting_clock = .{ .started_ms = 10_000 };
    ctx.now_ms = 12_100;
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
    ctx.now_ms = 12_600;
    try std.testing.expectEqual(ActivityBlink.dark, frameActivityBlink(ctx));
    // A clock held for the person's sign-in keeps its seconds and a steady bullet.
    ctx.waiting_clock = .{ .started_ms = 10_000, .waiting_since_ms = 11_200 };
    try std.testing.expectEqualStrings("• Working (1s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
    // A wall clock that stepped back behind the start shows (0s) and a lit bullet, never a bare word.
    ctx.waiting_clock = .{ .started_ms = 30_000 };
    try std.testing.expectEqualStrings("• Working (0s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));
}

test "a turn on screen shows its own row on the clock its prompt handed it, not the waiting row" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var buf: [128]u8 = undefined;
    // The prompt was entered at 17.9 s; its turn began on screen with that start.
    var ctx: RenderContext = .{
        .stream = .{ .active = true, .turn_started_ms = 17_900 },
        .waiting_clock = .{ .started_ms = 19_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };
    try std.testing.expectEqualStrings("• Working (2s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    try std.testing.expect(!waitHoldsRow(ctx));
    try std.testing.expectEqual(ActivityBlink.of(activity_status.activityBlinkVisible(ctx.stream, ctx.now_ms).?), frameActivityBlink(ctx));
    // A visible compaction takes the row from a waiting prompt too.
    ctx.stream = .{};
    var activity: @import("../../core/output/compaction_activity.zig").State = .{};
    _ = activity.begin(.manual, null, 19_000);
    ctx.compaction = activity.snapshot;
    try std.testing.expect(!waitHoldsRow(ctx));
    try std.testing.expectEqualStrings("• Compacting 0% (1s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
}

test "a waiting row never leaves its bullet to the animation phase" {
    // The frame that paints a waiting row is no animation (`waitHoldsRow`),
    // so the phase it was given is whatever the last animated row left.
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const base: RenderContext = .{ .stream = .{}, .has_api_key = true, .model = "gpt-5.1", .input = &input };
    const now_ms: i64 = 20_000;
    var rows: [4]RenderContext = @splat(base);
    // A prompt that waits to start, after an idle subagent wait.
    rows[0].pending_prompt_activity = true;
    rows[0].subagent_wait = .{ .base = "• waiting on 1 subagent", .hint = " · ↓ to view" };
    rows[0].subagent_wait_since_ms = now_ms - 2_300;
    rows[0].waiting_clock = .{ .started_ms = now_ms - 100 };
    // A waiting row in the first and the second half of one of its seconds,
    // and one whose clock starts after the frame's.
    for (rows[1..], [_]i64{ now_ms - 2_100, now_ms - 2_600, now_ms + 500 }) |*row, started_ms| {
        row.pending_prompt_activity = true;
        row.waiting_clock = .{ .started_ms = started_ms };
    }
    const expected = [_]ActivityBlink{ .lit, .lit, .dark, .lit };
    for (rows, expected) |row, blink| {
        var ctx = row;
        ctx.now_ms = now_ms;
        try std.testing.expect(waitHoldsRow(ctx));
        try std.testing.expectEqual(blink, frameActivityBlink(ctx));
    }
}

test "a running turn's own status keeps the row, and a waiting prompt's row replaces a status the last turn left" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var buf: [128]u8 = undefined;
    const retrying: ActivityProjection.TurnThinking = .{ .label = "• Gateway error · retrying (try 2)", .tone = .live };
    var ctx: RenderContext = .{
        .stream = .{ .active = true, .turn_started_ms = 10_000 },
        .activity = .{ .turn_thinking = retrying },
        .waiting_clock = .{ .started_ms = 18_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };
    // The retry's own row says more, so it stays, and its bullet keeps the turn's clock.
    try std.testing.expectEqualStrings(retrying.label, frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
    try std.testing.expectEqual(ActivityBlink.of(activity_status.activityBlinkVisible(ctx.stream, ctx.now_ms).?), frameActivityBlink(ctx));
    try std.testing.expect(!waitHoldsRow(ctx));

    // No turn runs: the waiting prompt's row takes the row from a status the last turn left.
    ctx.stream = .{};
    ctx.pending_prompt_activity = true;
    ctx.activity = .{ .turn_thinking = .{ .label = "⚠ Blocked by the content filter", .tone = .danger } };
    try std.testing.expectEqualStrings("• Working (2s)", frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label);
}

test "frame-owned activity renders the thinking elapsed counter from the frame clock" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{ .active = true, .turn_started_ms = 1_000 },
        .now_ms = 4_200,
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };

    var counter_buf: [128]u8 = undefined;
    switch (frameOwnedActivityProjection(&counter_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings("• Working (3s)", thinking.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "frame-owned activity keeps active tools out of the turn status row" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .last_visible_transcript_tail_kind = .tool_status,
    };
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{ .active = true, .last_activity_kind = .read, .read_count = 1 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .tool_slot = .{
            .entry_id = 123,
            .fallback_label = "reading src/main.zig",
            .active = true,
            .kind = .read,
        } },
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&active_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
            try std.testing.expectEqualStrings("• Working", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "current frame-owned activity leaves the focused tool in the transcript" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{
            .active = true,
            .phase = .running,
            .turn_started_ms = 1_000,
            .command_count = 1,
            .last_activity_kind = .command,
            .token_progress = .{
                .input_tokens = 50_000,
                .output_tokens = 1_250,
                .input_exact = false,
                .output_exact = false,
            },
        },
        .has_api_key = true,
        .model = "test-model",
        .activity = .{ .tool_slot = .{
            .entry_id = 123,
            .fallback_label = "● Running\x1b[0m \x1b[38;5;245mzig build test\x1b[0m\n",
            .active = true,
            .kind = .command,
        } },
        .now_ms = 13_000,
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    const projection = frameOwnedActivityProjection(&active_buf, &shell, ctx, null);
    switch (projection) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings(
            "• Running (12s) (↑50k ↓1.2k)",
            thinking.label,
        ),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    var streaming_buf: [256]u8 = undefined;
    var streaming_ctx = ctx;
    streaming_ctx.stream.phase = .generating;
    streaming_ctx.writing_response = true;
    switch (frameOwnedActivityProjection(&streaming_buf, &shell, streaming_ctx, null)) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings(
            "• Generating (12s) (↑50k ↓1.2k)",
            thinking.label,
        ),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "minimal connected tool label clips with an ellipsis" {
    const shared_theme = @import("../../core/shared/theme.zig");
    const alloc = std.testing.allocator;
    const projection: ActivityProjection = .{ .tool_slot = .{
        .entry_id = 123,
        .fallback_label = "● Running\x1b[0m \x1b[38;5;245mzig build test with a deliberately long target\x1b[0m\n",
        .thinking_label = "• Thinking",
        .active = true,
        .kind = .command,
    } };

    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(alloc);
    try appendActivityToolLabel(alloc, &label, projection, 24);

    try std.testing.expect(std.mem.startsWith(u8, label.items, shared_theme.fx_dark.statusline_style ++ "└ Running"));
    try std.testing.expect(std.mem.find(u8, label.items, "\x1b[1m") == null);
    try std.testing.expect(std.mem.find(u8, label.items, "…") != null);
    try std.testing.expect(std.mem.findScalar(u8, label.items, '\n') == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(label.items) <= 24);
}

test "frame-owned activity keeps a live retrying status in place of the thinking row" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{ .active = true },
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .turn_thinking = .{
            .label = "• Gateway error · retrying (try 4) · 1m 20s",
            .tone = .live,
        } },
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&active_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.live, thinking.tone);
            try std.testing.expectEqualStrings("• Gateway error · retrying (try 4) · 1m 20s", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "frame-owned activity preserves route recovery status tone" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .turn_thinking = .{
            .label = "⚠ API error · attempt 1/3 failed · retrying",
            .tone = .warning,
        } },
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&active_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.warning, thinking.tone);
            try std.testing.expectEqualStrings("⚠ API error · attempt 1/3 failed · retrying", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    var question_ctx = ctx;
    question_ctx.question = .{
        .current_entry = null,
        .current_index = 0,
        .entry_count = 0,
    };
    try std.testing.expect(frameOwnedActivityProjection(&active_buf, &shell, question_ctx, null) == .none);
}

test "frame-owned activity shows live streaming token progress" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{
            .active = true,
            .phase = .generating,
            .turn_started_ms = 1_000,
            .token_progress = .{
                .input_tokens = 50_000,
                .output_tokens = 1_250,
                .input_exact = false,
                .output_exact = false,
            },
        },
        .writing_response = true,
        .has_api_key = true,
        .model = "test-model",
        .activity = .none,
        .now_ms = 13_000,
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&active_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", thinking.label);
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    // Pacer caught up mid-response and is waiting on the next chunk: the
    // Generating phase holds instead of flipping inside every gap.
    var drained_ctx = ctx;
    drained_ctx.writing_response = false;
    var drained_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&drained_buf, &shell, drained_ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", thinking.label);
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    // The model moved on to a tool payload that prints nothing: only the phase
    // word changes while the marker, turn clock, and token totals remain.
    var composing_ctx = drained_ctx;
    composing_ctx.stream.phase = .running;
    composing_ctx.stream.turn_started_ms = 1_000;
    composing_ctx.now_ms = 13_000;
    var stalled_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&stalled_buf, &shell, composing_ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqualStrings("• Running (12s) (↑50k ↓1.2k)", thinking.label);
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    var tail_ctx = ctx;
    tail_ctx.stream.active = false;
    tail_ctx.completed_assistant_presentation_tail = true;
    var tail_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&tail_buf, &shell, tail_ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", thinking.label);
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    var done_ctx = tail_ctx;
    done_ctx.writing_response = false;
    done_ctx.completed_assistant_presentation_tail = false;
    var done_buf: [256]u8 = undefined;
    try std.testing.expect(frameOwnedActivityProjection(&done_buf, &shell, done_ctx, null) == .none);
}

test "static turn status reserves wrapped activity rows" {
    const label = "⚠ API access denied · HTTP 403 · Provider: wafer · Your team has restricted access to this provider. Contact the owner of the account.";
    const projection: ActivityProjection = .{ .turn_thinking = .{
        .label = label,
        .tone = .danger,
    } };
    const normal_thinking: ActivityProjection = .{ .turn_thinking = .{
        .label = label,
        .tone = .thinking,
    } };

    try std.testing.expectEqual(@as(u16, 1), activityProjectionRows(normal_thinking, 42));
    try std.testing.expect(activityProjectionRows(projection, 42) > 1);
    try std.testing.expectEqual(@as(u16, 1), activityProjectionRows(projection, 160));
}

test "static turn status wraps at word boundaries" {
    const label = "⚠ aaaaaaaa bbbbbbbbbbb";
    const projection: ActivityProjection = .{ .turn_thinking = .{
        .label = label,
        .tone = .danger,
    } };

    try std.testing.expectEqual(@as(u16, 3), activityProjectionRows(projection, 12));
    try std.testing.expectEqual(@as(u16, 1), activityProjectionRows(projection, 30));
}

test "frame-owned activity uses clipped command activity label" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    var shell = TranscriptRuntime{
        .last_visible_transcript_tail_kind = .assistant_turn,
    };
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{
            .active = true,
            .command_count = 1,
            .last_activity_kind = .command,
            .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
        },
        .has_api_key = true,
        .model = "gpt-5.1",
        .activity = .{ .tool_slot = .{
            .entry_id = 123,
            .fallback_label = "running read-only tools",
            .active = true,
            .kind = .command,
        } },
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    switch (frameOwnedActivityProjection(&active_buf, &shell, ctx, null)) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(ActivityProjection.Tone.thinking, thinking.tone);
            try std.testing.expectEqualStrings("• Working (↑10 ↓20)", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "monitor activity: wait label fits 40 cols for single monitor and mixed subagent + monitor, and monitorWaitShown tracks priority" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var buf: [256]u8 = undefined;

    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .subagent_wait = .{ .base = "• waiting on 1 monitor", .clock = " (18m42s)", .hint = " · ↓ to view" },
        .subagent_wait_since_ms = 10_000,
        .monitor_wait_active = true,
        .now_ms = 10_200,
    };

    // 80 cols keeps the full label.
    shell.layout.cols = 80;
    try std.testing.expectEqualStrings(
        "• waiting on 1 monitor (18m42s) · ↓ to view",
        frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label,
    );
    try std.testing.expect(monitorWaitShown(ctx, false));
    try std.testing.expectEqual(ActivityBlink.lit, frameActivityBlink(ctx));

    // 40 cols drops the key hint and keeps the elapsed clock for a single monitor.
    shell.layout.cols = 40;
    const single_40 = frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label;
    try std.testing.expectEqualStrings("• waiting on 1 monitor (18m42s)", single_40);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(single_40) <= 40);

    // Mixed label drops key hint at 48 cols, and drops clock too at 40 cols so it stays on one row.
    ctx.subagent_wait = .{ .base = "• waiting on 1 subagent", .after = " and 1 monitor", .clock = " (18m42s)", .hint = " · ↓ to view" };
    shell.layout.cols = 80;
    try std.testing.expectEqualStrings(
        "• waiting on 1 subagent and 1 monitor (18m42s) · ↓ to view",
        frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label,
    );
    shell.layout.cols = 48;
    try std.testing.expectEqualStrings(
        "• waiting on 1 subagent and 1 monitor (18m42s)",
        frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label,
    );
    shell.layout.cols = 40;
    const mixed_40 = frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label;
    try std.testing.expectEqualStrings("• waiting on 1 subagent and 1 monitor", mixed_40);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(mixed_40) <= 40);

    ctx.subagent_wait = .{ .base = "• waiting on 12 subagents", .after = " and 16 monitors", .clock = " (18m42s)", .hint = " · ↓ to view" };
    const large = frameOwnedActivityProjection(&buf, &shell, ctx, null).turn_thinking.label;
    try std.testing.expectEqualStrings("12 subagents and 16 monitors", large);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(large) <= 40);

    // Priority: approval, question, foreground turn, and error status hide the wait row,
    // so monitorWaitShown becomes false and the hint row can keep showing the monitor count.
    try std.testing.expect(!monitorWaitShown(ctx, true));
    var with_question = ctx;
    with_question.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(!monitorWaitShown(with_question, false));
    var with_stream = ctx;
    with_stream.stream.active = true;
    try std.testing.expect(!monitorWaitShown(with_stream, false));
    var with_error = ctx;
    with_error.activity = .{ .turn_thinking = .{ .label = "Request failed", .tone = .danger } };
    try std.testing.expect(!monitorWaitShown(with_error, false));
}

test "live retrying: WaitLabel drop ladder preserves balanced parens and clamps to buf" {
    var buf: [256]u8 = undefined;
    const label: WaitLabel = .{
        .base = "• waiting on 1 subagent",
        .retrying_count = 1,
        .cause = "local-long-retry-provider (timeout detail)",
        .clock = " (12s)",
        .hint = " · ↓ to view",
    };
    try std.testing.expectEqualStrings(
        "• waiting on 1 subagent (1 retrying · local-long-retry-provider (timeout detail)) (12s) · ↓ to view",
        fitWaitStatusLabel(&buf, label, 140).turn_thinking.label,
    );
    // Drop hint, then clock, then truncate cause keeping balanced parens.
    const no_hint = fitWaitStatusLabel(&buf, label, 90).turn_thinking.label;
    try std.testing.expect(std.mem.find(u8, no_hint, "to view") == null);
    try std.testing.expect(std.mem.endsWith(u8, no_hint, "(12s)"));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(no_hint) <= 90);

    const cut = fitWaitStatusLabel(&buf, label, 68).turn_thinking.label;
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(cut) <= 68);
    try std.testing.expect(std.mem.count(u8, cut, "(") == std.mem.count(u8, cut, ")"));
    try std.testing.expect(std.mem.find(u8, cut, "1 retrying") != null);

    // Tiny output buffer clamps safely without panic.
    var tiny: [12]u8 = undefined;
    const clamped = fitWaitStatusLabel(&tiny, label, 200).turn_thinking.label;
    try std.testing.expect(clamped.len <= tiny.len);
}

/// The most bytes `fuzzLiveRetryingCause` reads for its raw cause input.
/// A saved input past it replays as empty.
const live_retrying_cause_buffer_bytes: usize = 384;

fn expectSafeCauseText(text: []const u8) !void {
    try std.testing.expect(text.len <= types.SafeCause.max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        try std.testing.expect(cp >= 0x20 and cp != 0x7f and !(cp >= 0x80 and cp <= 0x9f));
    }
}

fn fuzzLiveRetryingCause(_: void, smith: *std.testing.Smith) anyerror!void {
    const Status = types.RouteRecoveryStatus;
    const FailureKind = @typeInfo(@FieldType(Status, "failure")).optional.child;
    const kind_values = std.enums.values(Status.Kind);
    const failure_values = std.enums.values(FailureKind);

    var raw_buf: [live_retrying_cause_buffer_bytes]u8 = undefined;
    const raw = raw_buf[0..smith.slice(&raw_buf)];
    const kind = kind_values[smith.index(kind_values.len)];
    const failure_idx = smith.index(failure_values.len + 1);
    const failure: ?FailureKind = if (failure_idx == failure_values.len) null else failure_values[failure_idx];
    const safety_review = smith.value(bool);
    const cause_len = smith.value(u8);
    const cols = smith.valueRangeAtMost(u16, 0, 200);
    const buf_len: usize = smith.valueRangeAtMost(u16, 0, 256);
    const retrying_count: usize = smith.valueRangeAtMost(u8, 0, 12);
    const inject_offset = smith.value(u16);
    const use_bearer = smith.value(bool);

    const safe = types.SafeCause.init(raw);
    try expectSafeCauseText(safe.slice());
    if (raw.len == 0) try std.testing.expectEqual(@as(usize, 0), safe.len);

    // Planted secret surrounded by spaces is masked even amid ANSI/UTF-8 noise.
    const secret_sk = "sk-proj-" ++ "RetryFuzzSecret9876543210abcdef";
    const secret_sk_probe = "RetryFuzzSecret";
    const secret_bearer = "Bearer " ++ "retry-fuzz-bearer-123456";
    const secret_bearer_probe = "retry-fuzz-bearer";
    const secret = if (use_bearer) secret_bearer else secret_sk;
    const probe = if (use_bearer) secret_bearer_probe else secret_sk_probe;
    const inject_pos: usize = if (raw.len == 0) 0 else @as(usize, inject_offset) % (raw.len + 1);
    var planted_buf: [live_retrying_cause_buffer_bytes + 64]u8 = undefined;
    var planted_len: usize = 0;
    @memcpy(planted_buf[planted_len..][0..inject_pos], raw[0..inject_pos]);
    planted_len += inject_pos;
    planted_buf[planted_len] = ' ';
    planted_len += 1;
    @memcpy(planted_buf[planted_len..][0..secret.len], secret);
    planted_len += secret.len;
    planted_buf[planted_len] = ' ';
    planted_len += 1;
    const tail = raw[inject_pos..];
    @memcpy(planted_buf[planted_len..][0..tail.len], tail);
    planted_len += tail.len;
    const planted_safe = types.SafeCause.init(planted_buf[0..planted_len]);
    try expectSafeCauseText(planted_safe.slice());
    if (std.mem.find(u8, raw, probe) == null) {
        try std.testing.expect(std.mem.find(u8, planted_safe.slice(), probe) == null);
    }

    var text: @FieldType(Status, "text") = .{};
    const text_len = @min(raw.len, text.bytes.len);
    @memcpy(text.bytes[0..text_len], raw[0..text_len]);
    text.len = @intCast(text_len);
    const status: Status = .{
        .kind = kind,
        .text = text,
        .cause_len = cause_len,
        .failure = failure,
        .safety_review = safety_review,
    };
    const live = types.LiveRecovery.fromStatus(status);
    if (safety_review) {
        try std.testing.expect(live == null);
    } else switch (kind) {
        .waiting, .retrying => {
            const cause = live.?.retrying;
            try expectSafeCauseText(cause.slice());
            if (cause_len > 0 and cause_len <= text_len) {
                const expected = types.SafeCause.init(raw[0..cause_len]);
                try std.testing.expectEqualStrings(expected.slice(), cause.slice());
            } else if (cause_len <= text_len and text_len > 0 and !std.mem.eql(u8, raw[0..text_len], "Recovering")) {
                try std.testing.expectEqual(@as(usize, 0), cause.len);
            }
        },
        .need_user => {
            try std.testing.expectEqual(types.LiveRecovery.need_user, live.?);
            try std.testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(types.LiveRecovery, "need_user")));
        },
        .recovered, .failed, .terminal_provider_error, .unsafe_assistant_output, .unsafe_tool_start, .content_filter => {
            try std.testing.expect(live == null);
        },
    }

    var review_status = status;
    review_status.safety_review = true;
    try std.testing.expect(types.LiveRecovery.fromStatus(review_status) == null);

    var need_status = status;
    need_status.safety_review = false;
    need_status.kind = .need_user;
    try std.testing.expectEqual(types.LiveRecovery.need_user, types.LiveRecovery.fromStatus(need_status).?);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(types.LiveRecovery, "need_user")));

    const balanced_safe = balanceParensPrefix(safe.slice());
    try std.testing.expect(std.mem.startsWith(u8, safe.slice(), balanced_safe));
    try std.testing.expect(std.unicode.utf8ValidateSlice(balanced_safe));
    try std.testing.expectEqual(std.mem.count(u8, balanced_safe, "("), std.mem.count(u8, balanced_safe, ")"));
    try std.testing.expect(!std.mem.endsWith(u8, balanced_safe, " "));

    const balanced_raw = balanceParensPrefix(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, balanced_raw));
    try std.testing.expectEqual(std.mem.count(u8, balanced_raw, "("), std.mem.count(u8, balanced_raw, ")"));

    const label: WaitLabel = .{
        .base = "• waiting on 1 subagent",
        .retrying_count = retrying_count,
        .cause = safe.slice(),
        .clock = " (12s)",
        .hint = " · ↓ to view",
    };
    var out_storage: [256]u8 = undefined;
    const out_buf = out_storage[0..buf_len];
    const projected = fitWaitStatusLabel(out_buf, label, cols).turn_thinking.label;
    try std.testing.expect(projected.len <= out_buf.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(projected));
    for (projected) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    if (cols > 0 and std.mem.find(u8, projected, " · ") != null) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(projected) <= cols);
    }
    const cause_balanced = std.mem.count(u8, safe.slice(), "(") == std.mem.count(u8, safe.slice(), ")");
    if (cause_balanced) {
        try std.testing.expectEqual(std.mem.count(u8, projected, "("), std.mem.count(u8, projected, ")"));
    } else if (cols > 0 and std.mem.find(u8, projected, "…)") != null and std.mem.find(u8, safe.slice(), "…") == null) {
        try std.testing.expectEqual(std.mem.count(u8, projected, "("), std.mem.count(u8, projected, ")"));
    }
}

test "live_retrying_cause: SafeCause, LiveRecovery.fromStatus, and WaitLabel stay bounded, masked, and balanced on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        fuzz_seed.sequence(.{ "", 0, 0, 0, 0, 0, 0, 0, 0, 0 }),
        fuzz_seed.sequence(.{ "Gateway error · in 5s (try 2)", 0, 3, 0, 13, 60, 256, 1, 4, 0 }),
        fuzz_seed.sequence(.{ "Recovering", 0, 4, 0, 0, 80, 128, 2, 0, 1 }),
        fuzz_seed.sequence(.{ "\x1b[31merr\r\n(((detail\x7f\xc2\x9b", 1, 0, 0, 200, 48, 96, 1, 5, 0 }),
        fuzz_seed.sequence(.{ "provider (timeout detail (nested", 1, 1, 0, 32, 54, 120, 3, 10, 1 }),
        fuzz_seed.sequence(.{ "Signed in · retrying (try 2)", 1, 3, 0, 0, 40, 24, 1, 0, 0 }),
        fuzz_seed.sequence(.{ "café — 中文字 \xff\xfe", 2, 2, 0, 12, 30, 12, 1, 3, 0 }),
        fuzz_seed.sequence(.{ "review detail", 0, 3, 1, 13, 100, 256, 1, 2, 1 }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzLiveRetryingCause, &seeds);
    try std.testing.fuzz({}, fuzzLiveRetryingCause, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").live_retrying_cause.*),
    });
}

test "every saved input of the live_retrying_cause fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").live_retrying_cause, live_retrying_cause_buffer_bytes);
}
