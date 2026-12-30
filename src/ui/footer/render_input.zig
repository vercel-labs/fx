const std = @import("std");
const question_prompt = @import("../../core/agent/question_prompt.zig");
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
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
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
const render_request = @import("../render_request.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
const transcript_runtime = @import("../transcript/runtime.zig");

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
    /// Enter was ignored while sessions were still loading (RULES D9).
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
    /// as the list is ready, fails, or closes (RULES D9).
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

pub const max_static_status_activity_rows: u8 = 3;

/// The work that runs for the person while the screen shows other things:
/// hidden subagents that work and the monitors of the agent on screen.
pub const BackgroundWork = struct {
    working_subagents: usize = 0,
    monitors: usize = 0,
    reminders: usize = 0,
};

pub const RenderContext = struct {
    slash_registry: command_specs.SlashRegistry = .{},
    stream: StreamState,
    compaction: @import("../../core/output/compaction_activity.zig").Snapshot = .{},
    /// The clock of the waiting row while no turn runs: a waiting prompt's from
    /// its Enter, or a switch's the person started (`PromptRow.clockOr`).
    waiting_clock: ?turn_clock.Marks = null,
    completed_assistant_presentation_tail: bool = false,
    // Pacer emitting visible text, including the post-finish tail drain.
    writing_response: bool = false,
    has_api_key: bool,
    model: []const u8,
    pending_images: []const types.ImageAttachment = &.{},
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
    /// so the recovery hint is never hidden, RULES D9).
    status_note_replaces_hint: bool = false,
    /// A setting change that waits for its hooks, such as "Checking hooks for the permission mode… Esc twice stops it".
    gate_status: []const u8 = "",
    /// What runs out of sight, such as "1 subagent working · 2 monitors",
    /// shown on the right after the status above it (`input_presentation.composeHintRow`).
    background: BackgroundWork = .{},
    /// Idle wait state for the on-screen agent, populated once per frame when the
    /// two-row wait path is active. Defaults to empty (no idle wait, no problem).
    idle_wait: activity_status.IdleWait = .{},
    /// Formatted held turn summary appended after the idle-wait label.
    pending_summary: ?[]const u8 = null,
    /// Suppresses the idle-wait live row (for example, during exit flush or session handoff).
    suppress_idle_wait: bool = false,
    danger_status: []const u8 = "",
    danger_status_compact: []const u8 = "",
    esc_clear_armed: bool = false,
    esc_interrupt_armed: bool = false,
    question: ?question_prompt.Projection = null,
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

pub const LiveRow = struct {
    pub const Kind = enum { turn, wait_setup, status, compaction, waiting_on };

    kind: Kind,
    /// Borrows the caller's `buf` passed to `buildLiveRow` (or a static literal
    /// / slice in `ctx`). Valid until `buf` is reused or the frame ends.
    label: []const u8,
    tone: ActivityProjection.Tone = .thinking,
    max_rows: u8 = 1,
    /// Exact byte offset inside `label` where `dim_style` begins (for example,
    /// the `" · "` before the held turn summary on `.waiting_on`, or `" (↑"` on
    /// `.turn`). Never computed by substring search, so `" · "` inside a
    /// `SubagentProblem` stays bright.
    dim_from: ?usize = null,
    blink: render_request.ActivityBlink = .animation,
    /// Non-null when the row only needs 500 ms beat wakeups (`requestWaitRowDue`)
    /// instead of 50 ms animation ticks.
    beat_clock: ?turn_clock.Marks = null,

    pub fn rowCount(self: LiveRow, cols: u16) u16 {
        return if (self.max_rows <= 1) 1 else shimmer_runtime.staticActivityLabelRows(self.label, cols, self.max_rows);
    }
};

pub fn buildLiveRow(buf: []u8, shell: *const TranscriptRuntime, ctx: RenderContext, approval: ?approval_prompt.Projection) ?LiveRow {
    if (approval != null or ctx.question != null or ctx.transcript_depth.active()) return null;
    const compaction_op = if (ctx.compaction.operation) |op| (if (op.visible(ctx.now_ms)) op else null) else null;
    if (!ctx.stream.active and compaction_op == null and (ctx.activity != .turn_thinking or (ctx.activity.turn_thinking.tone != .warning and ctx.activity.turn_thinking.tone != .live))) if (ctx.waiting_clock) |clock| if (clock.started_ms > 0) {
        var shown = clock;
        shown.started_ms = @min(clock.started_ms, ctx.now_ms);
        const stream = activity_status.waitingStream(shown);
        return .{ .kind = .wait_setup, .label = activity_status.buildTurnLabel(buf, stream, ctx.now_ms) orelse activity_status.markedTurnPhaseLabel(.working), .tone = .live, .blink = clockBlink(stream, ctx.now_ms), .beat_clock = shown };
    };
    const base_blink = if (compaction_op) |op| (if (op.active()) clockBlink(activity_status.compactionClock(op), ctx.now_ms) else clockBlink(ctx.stream, ctx.now_ms)) else clockBlink(ctx.stream, ctx.now_ms);
    switch (ctx.activity) {
        .turn_thinking => |thinking| if (thinking.tone != .thinking) return .{ .kind = .status, .label = fitStatusLabel(thinking, shell.layout.cols).turn_thinking.label, .tone = thinking.tone, .max_rows = max_static_status_activity_rows, .blink = base_blink },
        .none => {},
    }
    if (compaction_op) |op| {
        const thinking = activity_status.compactionProjection(buf, ctx.compaction, ctx.now_ms).turn_thinking;
        return .{ .kind = .compaction, .label = thinking.label, .tone = thinking.tone, .max_rows = if (op.active()) 1 else max_static_status_activity_rows, .blink = base_blink, .beat_clock = if (op.active()) turn_clock.compactionMarks(op) else null };
    }
    if (!ctx.stream.active) {
        if (ctx.completed_assistant_presentation_tail) {
            var deferred = ctx.stream;
            deferred.phase = .generating;
            const label = activity_status.buildTurnLabel(buf, deferred, ctx.now_ms) orelse "• Generating";
            return .{ .kind = .turn, .label = label, .dim_from = std.mem.find(u8, label, " (↑"), .blink = base_blink };
        }
        if (ctx.writing_response) return .{ .kind = .turn, .label = activity_status.buildCompletedTurnLabel(buf, ctx.stream), .tone = .neutral, .blink = base_blink };
        return if (ctx.idle_wait.active() and !ctx.suppress_idle_wait) buildWaitingOnRow(buf, ctx.idle_wait, ctx.pending_summary, ctx.now_ms) else null;
    }
    var visible = ctx.stream;
    visible.phase = activity_status.displayTurnPhase(visible.phase, shell.collapse_tool_calls, shell.activeToolActivityCount());
    const label = activity_status.buildTurnLabel(buf, visible, ctx.now_ms) orelse activity_status.markedTurnPhaseLabel(visible.phase);
    return .{ .kind = .turn, .label = label, .dim_from = std.mem.find(u8, label, " (↑"), .blink = base_blink };
}

fn buildWaitingOnRow(buf: []u8, wait: activity_status.IdleWait, pending_summary: ?[]const u8, now_ms: i64) ?LiveRow {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(activity_status.wait_status_prefix) catch return null;
    if (wait.subagents > 0) {
        fmt_rt.print(&out, "{d} subagent{s}", .{ wait.subagents, if (wait.subagents == 1) "" else "s" }) catch return null;
        if (wait.problem) |problem| {
            const shown_count = @min(@as(usize, problem.count), wait.subagents);
            if (shown_count > 0) writeSubagentProblem(&out, problem, shown_count) catch {};
        }
        if (wait.monitors > 0) {
            const saved = out.end;
            fmt_rt.print(&out, " and {d} monitor{s}", .{ wait.monitors, if (wait.monitors == 1) "" else "s" }) catch {
                out.end = saved;
            };
        }
    } else {
        fmt_rt.print(&out, "{d} monitor{s}", .{ wait.monitors, if (wait.monitors == 1) "" else "s" }) catch return null;
    }
    const started = if (wait.since_ms > 0) @min(wait.since_ms, now_ms) else 1;
    if (wait.since_ms > 0) appendElapsed(&out, @divTrunc(now_ms - started, activity_status.activity_clock_ms_per_second)) catch {};
    var dim_from: ?usize = null;
    if (pending_summary) |raw_summary| {
        const summary = std.mem.trimStart(u8, raw_summary, " ");
        if (summary.len > 0) {
            const saved = out.end;
            if (appendSummarySuffix(&out, summary)) {
                dim_from = saved;
            } else |_| {
                out.end = saved;
            }
        }
    }
    const beat_clock: turn_clock.Marks = .{ .started_ms = started };
    return .{ .kind = .waiting_on, .label = out.buffered(), .tone = .live, .dim_from = dim_from, .blink = clockBlink(activity_status.waitingStream(beat_clock), now_ms), .beat_clock = beat_clock };
}

fn appendSummarySuffix(out: *std.Io.Writer, summary: []const u8) std.Io.Writer.Error!void {
    try out.writeAll(" · ");
    try out.writeAll(summary);
}

fn appendElapsed(out: *std.Io.Writer, seconds: i64) std.Io.Writer.Error!void {
    const saved = out.end;
    errdefer out.end = saved;
    try out.writeAll(" (");
    try activity_status.writeElapsed(out, seconds);
    try out.writeByte(')');
}

/// Appends `" (<count> <kind>[ · <sanitized detail>])"` to `out`.
/// Copy below is draft placeholder text; final wording requires UI approval
/// when a producer first populates `IdleWait.problem`.
fn writeSubagentProblem(out: *std.Io.Writer, problem: activity_status.SubagentProblem, shown_count: usize) std.Io.Writer.Error!void {
    const max = activity_status.SubagentProblem.max_detail_bytes;
    const kind_text: []const u8 = switch (problem.kind) {
        .needs_user => if (shown_count == 1) "needs you" else "need you",
        .errored => if (shown_count == 1) "error" else "errors",
        .stalled => "stalled",
        .retrying => "retrying",
    };
    const bounded = text_utils.utf8PrefixByBytes(std.mem.trim(u8, problem.detail, " \t"), max);
    // 128 invalid UTF-8 bytes each expand to 3-byte U+FFFD (384 bytes worst case).
    var clean_buf: [max * 3]u8 = undefined;
    var clean_w: std.Io.Writer = .fixed(&clean_buf);
    var i: usize = 0;
    while (i < bounded.len) {
        const rune = display_width.decodeNextRune(bounded, i);
        if (rune.len == 0) break;
        const cp = rune.codepoint;
        // Stop at line breaks and 7-bit / C1 escape introducers.
        switch (cp) {
            '\n', '\r', 0x1b, 0x85, 0x90, 0x98, 0x9b, 0x9d, 0x9e, 0x9f, 0x2028, 0x2029 => break,
            else => {},
        }
        i += rune.len;
        if (cp < 0x20 or cp == 0x7f or text_utils.isNonPrintingCodepoint(cp)) continue;
        clean_w.writeAll(if (cp == 0xfffd and rune.len == 1) "\u{fffd}" else bounded[i - rune.len .. i]) catch break;
    }
    const detail = std.mem.trim(u8, text_utils.utf8PrefixByBytes(clean_w.buffered(), max), " ");
    const saved_end = out.end;
    errdefer out.end = saved_end;
    try fmt_rt.print(out, " ({d} {s}", .{ shown_count, kind_text });
    if (detail.len > 0) try fmt_rt.print(out, " · {s}", .{detail});
    try out.writeByte(')');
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

/// The bullet on `clock`'s turn clock, or with the animation when it times
/// nothing, such as "Waiting on N subagents" after a turn that saved no end
/// time.
fn clockBlink(clock: StreamState, now_ms: i64) ActivityBlink {
    const lit = activity_status.activityBlinkVisible(clock, now_ms) orelse return .animation;
    return .of(lit);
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
    const row = buildLiveRow(&dot_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Thinking", row.label);
}

test "collapsed mode shows Thinking instead of Running when no tool is active" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{};
    defer shell.deinit(alloc);
    const ctx: RenderContext = .{
        .stream = .{ .active = true, .phase = .running },
        .has_api_key = true,
        .model = "gpt-5.1",
        .shimmer_pos = 0,
        .input = &input,
    };

    var dot_buf: [128]u8 = undefined;
    // Expanded mode keeps the held Running label unchanged.
    try std.testing.expectEqualStrings("• Running", buildLiveRow(&dot_buf, &shell, ctx, null).?.label);

    // Collapsed mode with zero active tools flips held Running to Thinking.
    shell.collapse_tool_calls = true;
    try std.testing.expectEqualStrings("• Thinking", buildLiveRow(&dot_buf, &shell, ctx, null).?.label);

    // Once a tool is active (provisional or authoritative), collapsed mode shows Running again.
    _ = try shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "c1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } });
    try std.testing.expectEqualStrings("• Running", buildLiveRow(&dot_buf, &shell, ctx, null).?.label);

    // After the tool finishes, it returns to Thinking while waiting on the next step.
    _ = try shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .step_id = 1, .call_id = "c1" },
        .outcome = .{ .kind = .completed, .summary = "Ran" },
    } });
    try std.testing.expectEqualStrings("• Thinking", buildLiveRow(&dot_buf, &shell, ctx, null).?.label);

    // A provisional (streaming) tool still counts as active so Running stays up.
    _ = try shell.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = .{ .turn_id = 1, .step_id = 2, .call_id = "c2" },
        .tool_name = "shell",
        .activity_kind = .command,
    } });
    try std.testing.expectEqualStrings("• Running", buildLiveRow(&dot_buf, &shell, ctx, null).?.label);

    // Non-running phase (working) stays unchanged even when collapsed.
    _ = try shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .step_id = 2, .call_id = "c2" },
        .outcome = .{ .kind = .completed, .summary = "Ran" },
    } });
    var working_ctx = ctx;
    working_ctx.stream.phase = .working;
    try std.testing.expectEqualStrings("• Working", buildLiveRow(&dot_buf, &shell, working_ctx, null).?.label);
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
    const compact = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Compacting 0% (1s)", compact.label);
    try std.testing.expectEqual(ActivityBlink.dark, compact.blink);
    try std.testing.expect(!ctx.stream.active);
    ctx.activity = .{ .turn_thinking = .{ .label = "Blocking status", .tone = .danger } };
    try std.testing.expectEqualStrings("Blocking status", buildLiveRow(&buf, &shell, ctx, null).?.label);
    ctx.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.question = null;
    state.settle(id, .{ .outcome = .cancelled }, 2_500);
    ctx.compaction = state.snapshot;
    ctx.activity = .none;
    try std.testing.expectEqual(ActivityProjection.Tone.neutral, buildLiveRow(&buf, &shell, ctx, null).?.tone);
    try std.testing.expect(state.dismiss(id, state.snapshot.revision));
    ctx.compaction = state.snapshot;
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
}

test "an idle agent has no standalone wait activity row until a turn starts" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "test",
        .input = &input,
        .now_ms = 11_300,
    };
    var buf: [256]u8 = undefined;
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);

    // A waiting prompt's row takes the activity row, on its clock from Enter.
    ctx.waiting_clock = .{ .started_ms = 10_000 };
    try std.testing.expectEqualStrings("• Working (1s)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    ctx.waiting_clock = null;

    ctx.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
}

test "a waiting prompt's first frame says Working with its seconds from Enter, over a status the last turn left" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{},
        .waiting_clock = .{ .started_ms = 20_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };

    var label_buf: [128]u8 = undefined;
    const row = buildLiveRow(&label_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Working (0s)", row.label);
    try std.testing.expectEqual(ActivityProjection.Tone.live, row.tone);
    try std.testing.expectEqual(ActivityBlink.lit, row.blink);
    try std.testing.expectEqual(LiveRow.Kind.wait_setup, row.kind);

    var retry_ctx = ctx;
    retry_ctx.activity = .{ .turn_thinking = .{
        .label = "Previous request failed",
        .tone = .danger,
    } };
    try std.testing.expectEqualStrings("• Working (0s)", buildLiveRow(&label_buf, &shell, retry_ctx, null).?.label);
}

test "a waiting row counts from Enter and blinks on that one clock" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .waiting_clock = .{ .started_ms = 18_000 },
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 20_000,
    };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("• Working (2s)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    ctx.waiting_clock = .{ .started_ms = 5_000 };
    ctx.now_ms = 5_000 + 75 * std.time.ms_per_s;
    try std.testing.expectEqualStrings("• Working (1m15s)", buildLiveRow(&buf, &shell, ctx, null).?.label);

    // Each of its seconds starts with the bullet on.
    ctx.waiting_clock = .{ .started_ms = 10_000 };
    ctx.now_ms = 12_100;
    try std.testing.expectEqual(ActivityBlink.lit, buildLiveRow(&buf, &shell, ctx, null).?.blink);
    ctx.now_ms = 12_600;
    try std.testing.expectEqual(ActivityBlink.dark, buildLiveRow(&buf, &shell, ctx, null).?.blink);
    // A clock held for the person's sign-in keeps its seconds and a steady bullet.
    ctx.waiting_clock = .{ .started_ms = 10_000, .waiting_since_ms = 11_200 };
    const held = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Working (1s)", held.label);
    try std.testing.expectEqual(ActivityBlink.lit, held.blink);
    // A wall clock that stepped back behind the start shows (0s) and a lit bullet, never a bare word.
    ctx.waiting_clock = .{ .started_ms = 30_000 };
    const back = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Working (0s)", back.label);
    try std.testing.expectEqual(ActivityBlink.lit, back.blink);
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
    const turn = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Working (2s)", turn.label);
    try std.testing.expect(turn.kind != .wait_setup);
    try std.testing.expectEqual(ActivityBlink.of(activity_status.activityBlinkVisible(ctx.stream, ctx.now_ms).?), turn.blink);
    // A visible compaction takes the row from a waiting prompt too.
    ctx.stream = .{};
    var activity: @import("../../core/output/compaction_activity.zig").State = .{};
    _ = activity.begin(.manual, null, 19_000);
    ctx.compaction = activity.snapshot;
    const compact = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expect(compact.kind != .wait_setup);
    try std.testing.expectEqualStrings("• Compacting 0% (1s)", compact.label);
}

test "a waiting row never leaves its bullet to the animation phase" {
    // The frame that paints a waiting row is no animation (`waitHoldsRow`),
    // so the phase it was given is whatever the last animated row left.
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const base: RenderContext = .{ .stream = .{}, .has_api_key = true, .model = "gpt-5.1", .input = &input };
    const now_ms: i64 = 20_000;
    var rows: [4]RenderContext = @splat(base);
    // A prompt that waits to start after being idle.
    rows[0].waiting_clock = .{ .started_ms = now_ms - 100 };
    // A waiting row in the first and the second half of one of its seconds,
    // and one whose clock starts after the frame's.
    for (rows[1..], [_]i64{ now_ms - 2_100, now_ms - 2_600, now_ms + 500 }) |*row, started_ms| {
        row.waiting_clock = .{ .started_ms = started_ms };
    }
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var buf: [128]u8 = undefined;
    const expected = [_]ActivityBlink{ .lit, .lit, .dark, .lit };
    for (rows, expected) |row, blink| {
        var ctx = row;
        ctx.now_ms = now_ms;
        const built = buildLiveRow(&buf, &shell, ctx, null).?;
        try std.testing.expectEqual(LiveRow.Kind.wait_setup, built.kind);
        try std.testing.expectEqual(blink, built.blink);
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
    const status_row = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings(retrying.label, status_row.label);
    try std.testing.expectEqual(ActivityBlink.of(activity_status.activityBlinkVisible(ctx.stream, ctx.now_ms).?), status_row.blink);
    try std.testing.expect(status_row.kind != .wait_setup);

    // No turn runs: the waiting prompt's row takes the row from a status the last turn left.
    ctx.stream = .{};
    ctx.activity = .{ .turn_thinking = .{ .label = "⚠ Blocked by the content filter", .tone = .danger } };
    try std.testing.expectEqualStrings("• Working (2s)", buildLiveRow(&buf, &shell, ctx, null).?.label);

    for ([_]ActivityProjection.Tone{ .warning, .live }) |tone| {
        ctx.activity = .{ .turn_thinking = .{ .label = "⚠ Waiting for the sign-in server · in 2s (try 2)", .tone = tone } };
        const retry_row = buildLiveRow(&buf, &shell, ctx, null).?;
        try std.testing.expectEqual(LiveRow.Kind.status, retry_row.kind);
        try std.testing.expectEqualStrings(ctx.activity.turn_thinking.label, retry_row.label);
    }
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
    try std.testing.expectEqualStrings("• Working (3s)", (buildLiveRow(&counter_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult).label);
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
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    const row = buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, row.tone);
    try std.testing.expectEqualStrings("• Working", row.label);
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
        .now_ms = 13_000,
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("• Running (12s) (↑50k ↓1.2k)", (buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult).label);

    var streaming_buf: [256]u8 = undefined;
    var streaming_ctx = ctx;
    streaming_ctx.stream.phase = .generating;
    streaming_ctx.writing_response = true;
    try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", (buildLiveRow(&streaming_buf, &shell, streaming_ctx, null) orelse return error.TestUnexpectedResult).label);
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
    const row = buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ActivityProjection.Tone.live, row.tone);
    try std.testing.expectEqualStrings("• Gateway error · retrying (try 4) · 1m 20s", row.label);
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
    const row = buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ActivityProjection.Tone.warning, row.tone);
    try std.testing.expectEqualStrings("⚠ API error · attempt 1/3 failed · retrying", row.label);

    var question_ctx = ctx;
    question_ctx.question = .{
        .current_entry = null,
        .current_index = 0,
        .entry_count = 0,
    };
    try std.testing.expect(buildLiveRow(&active_buf, &shell, question_ctx, null) == null);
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
    const row = buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", row.label);
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, row.tone);

    // Pacer caught up mid-response and is waiting on the next chunk: the
    // Generating phase holds instead of flipping inside every gap.
    var drained_ctx = ctx;
    drained_ctx.writing_response = false;
    var drained_buf: [256]u8 = undefined;
    const drained = buildLiveRow(&drained_buf, &shell, drained_ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", drained.label);
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, drained.tone);

    // The model moved on to a tool payload that prints nothing: only the phase
    // word changes while the marker, turn clock, and token totals remain.
    var composing_ctx = drained_ctx;
    composing_ctx.stream.phase = .running;
    composing_ctx.stream.turn_started_ms = 1_000;
    composing_ctx.now_ms = 13_000;
    var stalled_buf: [256]u8 = undefined;
    const stalled = buildLiveRow(&stalled_buf, &shell, composing_ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Running (12s) (↑50k ↓1.2k)", stalled.label);
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, stalled.tone);

    var tail_ctx = ctx;
    tail_ctx.stream.active = false;
    tail_ctx.completed_assistant_presentation_tail = true;
    var tail_buf: [256]u8 = undefined;
    const tail = buildLiveRow(&tail_buf, &shell, tail_ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("• Generating (12s) (↑50k ↓1.2k)", tail.label);
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, tail.tone);

    var done_ctx = tail_ctx;
    done_ctx.writing_response = false;
    done_ctx.completed_assistant_presentation_tail = false;
    var done_buf: [256]u8 = undefined;
    try std.testing.expect(buildLiveRow(&done_buf, &shell, done_ctx, null) == null);
}

test "static turn status reserves wrapped activity rows" {
    const label = "⚠ API access denied · HTTP 403 · Provider: wafer · Your team has restricted access to this provider. Contact the owner of the account.";
    const status_row: LiveRow = .{ .kind = .status, .label = label, .tone = .danger, .max_rows = max_static_status_activity_rows };
    const normal_thinking: LiveRow = .{ .kind = .turn, .label = label };

    try std.testing.expectEqual(@as(u16, 1), normal_thinking.rowCount(42));
    try std.testing.expect(status_row.rowCount(42) > 1);
    try std.testing.expectEqual(@as(u16, 1), status_row.rowCount(160));
}

test "static turn status wraps at word boundaries" {
    const status_row: LiveRow = .{ .kind = .status, .label = "⚠ aaaaaaaa bbbbbbbbbbb", .tone = .danger, .max_rows = max_static_status_activity_rows };

    try std.testing.expectEqual(@as(u16, 3), status_row.rowCount(12));
    try std.testing.expectEqual(@as(u16, 1), status_row.rowCount(30));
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
        .input = &input,
    };

    var active_buf: [256]u8 = undefined;
    const row = buildLiveRow(&active_buf, &shell, ctx, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ActivityProjection.Tone.thinking, row.tone);
    try std.testing.expectEqualStrings("• Working (↑10 ↓20)", row.label);
    try std.testing.expectEqual(std.mem.find(u8, row.label, " (↑"), row.dim_from);
}

test "buildLiveRow formats waiting_on, sanitizes SubagentProblem, enforces modals, and rolls back small buffers" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var buf: [512]u8 = undefined;
    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 128_000,
        .idle_wait = .{ .subagents = 2, .monitors = 1, .since_ms = 1_000, .problem = .{ .kind = .retrying, .count = 5, .detail = "Gateway error\nline2" } },
    };
    const row = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.waiting_on, row.kind);
    try std.testing.expectEqual(ActivityProjection.Tone.live, row.tone);
    try std.testing.expectEqual(@as(u8, 1), row.max_rows);
    try std.testing.expectEqual(@as(?usize, null), row.dim_from);
    try std.testing.expectEqualStrings("• Waiting on 2 subagents (2 retrying · Gateway error) and 1 monitor (2m7s)", row.label);
    // Modals and full transcript suppress the live row.
    var card: question_prompt.QuestionPrompt = .{};
    defer card.deinit(std.testing.allocator);
    _ = try card.syncFromWait(std.testing.allocator, 1, .{ .kind = .need_user, .need = .quota }, "worker");
    ctx.question = card.projection();
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.question = null;
    ctx.transcript_depth = .full;
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.transcript_depth = .inline_mode;
    // Sanitization, count == 0 drop, monitor-only drop, and since_ms == 0 2 Hz beat.
    ctx.idle_wait = .{ .subagents = 1, .since_ms = 1_000, .problem = .{ .kind = .needs_user, .count = 0, .detail = "ignored" } };
    try std.testing.expectEqualStrings("• Waiting on 1 subagent (2m7s)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    ctx.idle_wait = .{ .subagents = 0, .monitors = 2, .since_ms = 0, .problem = .{ .kind = .errored, .count = 1, .detail = "ignored" } };
    const mon = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Waiting on 2 monitors", mon.label);
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 1 }), mon.beat_clock);
    for ([_][]const u8{ "\x1b[2Jbad", "\xc2\x9b2Jbad", "   " }) |detail| {
        ctx.idle_wait = .{ .subagents = 1, .since_ms = 1_000, .problem = .{ .kind = .stalled, .count = 1, .detail = detail } };
        try std.testing.expectEqualStrings("• Waiting on 1 subagent (1 stalled) (2m7s)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    }
    ctx.idle_wait = .{ .subagents = 1, .since_ms = 1_000, .problem = .{ .kind = .retrying, .count = 1, .detail = "foo\tbar\x00\u{202e}baz" } };
    try std.testing.expectEqualStrings("• Waiting on 1 subagent (1 retrying · foobarbaz) (2m7s)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    // Small buffers roll back cleanly with no split UTF-8 or dangling separator.
    ctx.idle_wait = .{ .subagents = 1, .monitors = 1, .since_ms = 1_000, .problem = .{ .kind = .errored, .count = 1, .detail = "err" } };
    for (0..80) |len| {
        if (buildLiveRow(buf[0..len], &shell, ctx, null)) |short| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(short.label));
            try std.testing.expect(!std.mem.endsWith(u8, short.label, " · "));
            try std.testing.expect(!std.mem.endsWith(u8, short.label, " ("));
        }
    }
}

test "buildLiveRow priority chain and subagent problem contract" {
    const alloc = std.testing.allocator;
    const CompactionState = @import("../../core/output/compaction_activity.zig").State;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{};
    defer shell.deinit(alloc);
    var prompt: approval_prompt.ApprovalPrompt = .{};
    defer prompt.deinit(alloc);
    _ = try prompt.syncRequest(alloc, .{ .label = "shell.run echo hi" });
    const approval = prompt.projection().?;
    var card: question_prompt.QuestionPrompt = .{};
    defer card.deinit(alloc);
    _ = try card.syncFromWait(alloc, 1, .{ .kind = .need_user, .need = .quota }, "worker");
    var compact_state: CompactionState = .{};
    const cid = compact_state.begin(.manual, null, 10_000);
    compact_state.running(cid, .summary);

    var buf: [512]u8 = undefined;
    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
        .now_ms = 15_000,
        .waiting_clock = .{ .started_ms = 12_000 },
        .activity = .{ .turn_thinking = .{ .label = "⚠ Status error", .tone = .danger } },
        .idle_wait = .{ .subagents = 1, .since_ms = 0 },
    };

    // Modals and full transcript suppress every live row kind.
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, approval) == null);
    ctx.question = .{ .current_entry = null, .current_index = 0, .entry_count = 0 };
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.question = card.projection();
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.question = null;
    ctx.transcript_depth = .full;
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
    ctx.transcript_depth = .inline_mode;

    // Priority chain: wait_setup > status > compaction > turn > waiting_on > null.
    const setup = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.wait_setup, setup.kind);
    try std.testing.expectEqual(ActivityProjection.Tone.live, setup.tone);
    try std.testing.expectEqual(@as(?usize, null), setup.dim_from);

    ctx.waiting_clock = null;
    ctx.compaction = compact_state.snapshot;
    const status = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.status, status.kind);
    try std.testing.expectEqual(max_static_status_activity_rows, status.max_rows);
    try std.testing.expectEqual(@as(?usize, null), status.dim_from);

    ctx.activity = .none;
    ctx.stream = .{ .active = true, .phase = .working, .token_progress = .{ .input_tokens = 12, .output_tokens = 34 } };
    const compact = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.compaction, compact.kind);
    try std.testing.expectEqual(@as(u8, 1), compact.max_rows);
    compact_state.settle(cid, .{ .outcome = .cancelled }, 15_000);
    ctx.compaction = compact_state.snapshot;
    try std.testing.expectEqual(max_static_status_activity_rows, buildLiveRow(&buf, &shell, ctx, null).?.max_rows);

    ctx.compaction = .{};
    const turn_tok = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.turn, turn_tok.kind);
    try std.testing.expectEqual(std.mem.find(u8, turn_tok.label, " (↑"), turn_tok.dim_from);
    try std.testing.expect(turn_tok.dim_from != null);

    ctx.stream.token_progress = .{};
    try std.testing.expectEqual(@as(?usize, null), buildLiveRow(&buf, &shell, ctx, null).?.dim_from);

    ctx.stream = .{ .active = false, .token_progress = .{ .input_tokens = 3, .output_tokens = 4 } };
    ctx.completed_assistant_presentation_tail = true;
    const tail = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.turn, tail.kind);
    try std.testing.expectEqual(std.mem.find(u8, tail.label, " (↑"), tail.dim_from);
    ctx.completed_assistant_presentation_tail = false;
    ctx.writing_response = true;
    const done = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.turn, done.kind);
    try std.testing.expectEqual(ActivityProjection.Tone.neutral, done.tone);
    ctx.writing_response = false;

    const untimed = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqual(LiveRow.Kind.waiting_on, untimed.kind);
    try std.testing.expectEqualStrings("• Waiting on 1 subagent", untimed.label);
    try std.testing.expectEqual(@as(?turn_clock.Marks, .{ .started_ms = 1 }), untimed.beat_clock);
    try std.testing.expectEqual(@as(?usize, null), untimed.dim_from);

    ctx.idle_wait = .{ .reminders = 2 };
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);

    // Table-driven SubagentProblem kinds, counts, clamping, and monitors.
    const cases = [_]struct {
        wait: activity_status.IdleWait,
        expected: []const u8,
    }{
        .{ .wait = .{ .subagents = 1, .problem = .{ .kind = .needs_user, .count = 1, .detail = "approval" } }, .expected = "• Waiting on 1 subagent (1 needs you · approval)" },
        .{ .wait = .{ .subagents = 2, .problem = .{ .kind = .needs_user, .count = 2 } }, .expected = "• Waiting on 2 subagents (2 need you)" },
        .{ .wait = .{ .subagents = 1, .problem = .{ .kind = .errored, .count = 1, .detail = "Provider error" } }, .expected = "• Waiting on 1 subagent (1 error · Provider error)" },
        .{ .wait = .{ .subagents = 3, .problem = .{ .kind = .errored, .count = 2 } }, .expected = "• Waiting on 3 subagents (2 errors)" },
        .{ .wait = .{ .subagents = 1, .problem = .{ .kind = .stalled, .count = 1 } }, .expected = "• Waiting on 1 subagent (1 stalled)" },
        .{ .wait = .{ .subagents = 2, .problem = .{ .kind = .stalled, .count = 2, .detail = "no progress" } }, .expected = "• Waiting on 2 subagents (2 stalled · no progress)" },
        .{ .wait = .{ .subagents = 1, .problem = .{ .kind = .retrying, .count = 1, .detail = "Gateway error" } }, .expected = "• Waiting on 1 subagent (1 retrying · Gateway error)" },
        .{ .wait = .{ .subagents = 2, .problem = .{ .kind = .retrying, .count = 9, .detail = "Rate limited" } }, .expected = "• Waiting on 2 subagents (2 retrying · Rate limited)" },
        .{ .wait = .{ .subagents = 2, .problem = .{ .kind = .retrying, .count = 0, .detail = "ignored" } }, .expected = "• Waiting on 2 subagents" },
        .{ .wait = .{ .subagents = 0, .monitors = 1, .problem = .{ .kind = .errored, .count = 1, .detail = "ignored" } }, .expected = "• Waiting on 1 monitor" },
        .{ .wait = .{ .subagents = 2, .monitors = 3, .since_ms = 10_000, .problem = .{ .kind = .stalled, .count = 1 } }, .expected = "• Waiting on 2 subagents (1 stalled) and 3 monitors (5s)" },
        .{ .wait = .{ .subagents = 1, .monitors = 1, .since_ms = 20_000 }, .expected = "• Waiting on 1 subagent and 1 monitor (0s)" },
    };
    for (cases) |c| {
        ctx.idle_wait = c.wait;
        const row = buildLiveRow(&buf, &shell, ctx, null).?;
        try std.testing.expectEqual(LiveRow.Kind.waiting_on, row.kind);
        try std.testing.expectEqual(ActivityProjection.Tone.live, row.tone);
        try std.testing.expectEqual(@as(u8, 1), row.max_rows);
        try std.testing.expectEqual(@as(?usize, null), row.dim_from);
        try std.testing.expectEqualStrings(c.expected, row.label);
    }
}

test "buildLiveRow fuzz: random events and malformed subagent problems" {
    const alloc = std.testing.allocator;
    const CompactionState = @import("../../core/output/compaction_activity.zig").State;
    const Problem = activity_status.SubagentProblem;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var shell = TranscriptRuntime{};
    defer shell.deinit(alloc);
    var prompt: approval_prompt.ApprovalPrompt = .{};
    defer prompt.deinit(alloc);
    _ = try prompt.syncRequest(alloc, .{ .label = "shell.run true" });
    const approval = prompt.projection().?;
    var card: question_prompt.QuestionPrompt = .{};
    defer card.deinit(alloc);
    _ = try card.syncFromWait(alloc, 1, .{ .kind = .need_user, .need = .quota }, "worker");
    var buf: [512]u8 = undefined;

    const checkRow = struct {
        fn run(row: LiveRow, max_len: ?usize) !void {
            errdefer std.debug.print("checkRow fail kind={s} len={d} max={?d} dim={?d} valid_utf8={}\n", .{
                @tagName(row.kind),
                row.label.len,
                max_len,
                row.dim_from,
                std.unicode.utf8ValidateSlice(row.label),
            });
            if (max_len) |limit| try std.testing.expect(row.label.len <= limit);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.label));
            var it = std.unicode.Utf8View.initUnchecked(row.label).iterator();
            while (it.nextCodepoint()) |cp| {
                try std.testing.expect(cp >= 0x20 and cp != 0x7f);
                try std.testing.expect(!(cp >= 0x80 and cp <= 0x9f));
                try std.testing.expect(!text_utils.isNonPrintingCodepoint(cp));
            }
            if (row.dim_from) |off| {
                try std.testing.expect(off <= row.label.len);
                if (off < row.label.len) try std.testing.expect((row.label[off] & 0xc0) != 0x80);
            }
            try std.testing.expect(!std.mem.endsWith(u8, row.label, " · "));
            try std.testing.expect(!std.mem.endsWith(u8, row.label, " ("));
        }
    }.run;

    const raw_ff: [128]u8 = @splat(0xff);
    const long_a: [200]u8 = @splat('a');
    const broken = [_][]const u8{
        "\n",            "\r",            "\x1b[2J",           "\xc2\x9b2J",
        "\xc2\x90",      "\xc2\x9d",      "\xc2\x85",          "\xe2\x80\xa8",
        "\xe2\x80\xa9",  "\xe2\x80\xae",  "\xe2\x81\xa6",      "\xef\xbb\xbf",
        "\x00",          "a\tb",          "\x7f",              &raw_ff,
        &long_a,         "ok\x1b[2Jbad",  "ok\xc2\x9b2Jbad",   "ok\xc2\x90bad",
        "ok\xc2\x9dbad", "ok\xc2\x85bad", "ok\xe2\x80\xa8bad", "ok\xe2\x80\xa9bad",
        "\xc2\x98x",     "\xc2\x9ex",     "\xc2\x9fx",         "\x9b2J",
    };

    var ctx: RenderContext = .{ .stream = .{}, .has_api_key = true, .model = "gpt-5.1", .input = &input, .now_ms = 50_000 };
    for (broken) |detail| {
        ctx.idle_wait = .{ .subagents = 2, .monitors = 1, .since_ms = 42_000, .problem = .{ .kind = .retrying, .count = 1, .detail = detail } };
        for (0..41) |len| {
            if (buildLiveRow(buf[0..len], &shell, ctx, null)) |row| {
                try checkRow(row, len);
                try std.testing.expectEqual(std.mem.count(u8, row.label, "("), std.mem.count(u8, row.label, ")"));
            }
        }
        const full = buildLiveRow(&buf, &shell, ctx, null).?;
        try checkRow(full, buf.len);
        if (std.mem.find(u8, detail, "\x1b[2J") != null or std.mem.find(u8, detail, "\xc2\x9b2J") != null) {
            try std.testing.expect(std.mem.find(u8, full.label, "2J") == null);
        }
    }
    ctx.idle_wait = .{ .subagents = 1, .problem = .{ .kind = .retrying, .count = 1, .detail = "a\tb" } };
    try std.testing.expectEqualStrings("• Waiting on 1 subagent (1 retrying · ab)", buildLiveRow(&buf, &shell, ctx, null).?.label);
    ctx.idle_wait = .{ .subagents = 1, .problem = .{ .kind = .retrying, .count = 1, .detail = &long_a } };
    const capped = buildLiveRow(&buf, &shell, ctx, null).?;
    const prefix = "• Waiting on 1 subagent (1 retrying · ";
    try std.testing.expect(capped.label.len - prefix.len - 1 <= Problem.max_detail_bytes);
    ctx.idle_wait = .{ .subagents = 1, .problem = .{ .kind = .retrying, .count = 1, .detail = &raw_ff } };
    const replaced = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expect(replaced.label.len - prefix.len - 1 <= Problem.max_detail_bytes);

    var prng = std.Random.DefaultPrng.init(20261229);
    const rng = prng.random();
    const phases = std.meta.tags(types.TurnPhase);
    const tones = std.meta.tags(ActivityProjection.Tone);
    const kinds = std.meta.tags(Problem.Kind);
    const nasty = [_]u8{ 0x00, '\t', '\n', '\r', 0x1b, 0x7f, 0x80, 0x85, 0x90, 0x9b, 0x9d, 0xc2, 0xe2, 0xef, 0xff };
    const status_labels = [_][]const u8{ "⚠ Retry later", "• Reconnecting", "Status note", "⚠ Denied" };
    var detail_buf: [200]u8 = undefined;

    for (0..1_000) |_| {
        const now_ms: i64 = @intCast(rng.intRangeAtMost(u64, 0, 10_000_000));
        const dlen = rng.intRangeAtMost(usize, 0, detail_buf.len);
        rng.bytes(detail_buf[0..dlen]);
        for (detail_buf[0..dlen]) |*b| {
            if (rng.uintLessThan(u8, 4) == 0) b.* = nasty[rng.uintLessThan(usize, nasty.len)];
        }
        var cs: CompactionState = .{};
        if (rng.uintLessThan(u8, 4) == 0) {
            const id = cs.begin(.manual, null, @min(now_ms, @as(i64, @intCast(rng.intRangeAtMost(u64, 0, 10_000_000)))));
            if (rng.boolean()) cs.settle(id, .{ .outcome = .cancelled }, now_ms);
        }
        const has_modal = rng.uintLessThan(u8, 8) == 0;
        const rctx: RenderContext = .{
            .stream = .{
                .active = rng.boolean(),
                .phase = phases[rng.uintLessThan(usize, phases.len)],
                .turn_started_ms = if (rng.boolean()) @intCast(rng.intRangeAtMost(u64, 0, 10_000_000)) else 0,
                .token_progress = if (rng.boolean()) .{ .input_tokens = rng.uintLessThan(u64, 50_000), .output_tokens = rng.uintLessThan(u64, 50_000) } else .{},
            },
            .completed_assistant_presentation_tail = rng.uintLessThan(u8, 5) == 0,
            .writing_response = rng.uintLessThan(u8, 5) == 0,
            .waiting_clock = if (rng.uintLessThan(u8, 4) == 0) .{ .started_ms = @intCast(rng.intRangeAtMost(u64, 0, 10_000_000)) } else null,
            .activity = if (rng.uintLessThan(u8, 4) == 0) .{ .turn_thinking = .{
                .label = status_labels[rng.uintLessThan(usize, status_labels.len)],
                .tone = tones[rng.uintLessThan(usize, tones.len)],
            } } else .none,
            .compaction = cs.snapshot,
            .question = if (has_modal and rng.boolean()) .{ .current_entry = null, .current_index = 0, .entry_count = 0 } else if (has_modal and rng.boolean()) card.projection() else null,
            .transcript_depth = if (has_modal and rng.boolean()) .full else .inline_mode,
            .idle_wait = .{
                .subagents = rng.uintLessThan(usize, 5),
                .monitors = rng.uintLessThan(usize, 4),
                .reminders = rng.uintLessThan(usize, 3),
                .since_ms = if (rng.boolean()) @intCast(rng.intRangeAtMost(u64, 0, 10_000_000)) else 0,
                .problem = if (rng.uintLessThan(u8, 4) != 0) .{
                    .kind = kinds[rng.uintLessThan(usize, kinds.len)],
                    .count = rng.uintLessThan(u16, 8),
                    .detail = detail_buf[0..dlen],
                } else null,
            },
            .now_ms = now_ms,
            .has_api_key = true,
            .model = "gpt-5.1",
            .input = &input,
        };
        const out_len = if (rng.uintLessThan(u8, 3) == 0) rng.intRangeAtMost(usize, 0, 40) else rng.intRangeAtMost(usize, 0, buf.len);
        const maybe_approval: ?approval_prompt.Projection = if (has_modal and rng.boolean()) approval else null;
        if (buildLiveRow(buf[0..out_len], &shell, rctx, maybe_approval)) |row| {
            if (row.kind == .waiting_on or out_len >= 128) {
                try checkRow(row, if (row.kind == .waiting_on) out_len else null);
            } else if (row.dim_from) |off| {
                try std.testing.expect(off <= row.label.len);
                if (off < row.label.len) try std.testing.expect((row.label[off] & 0xc0) != 0x80);
            }
            _ = row.rowCount(@intCast(rng.intRangeAtMost(u16, 0, 120)));
        }
        const wctx: RenderContext = .{ .stream = .{}, .idle_wait = rctx.idle_wait, .now_ms = now_ms, .has_api_key = true, .model = "gpt-5.1", .input = &input };
        if (buildLiveRow(buf[0..out_len], &shell, wctx, null)) |wrow| {
            try std.testing.expectEqual(LiveRow.Kind.waiting_on, wrow.kind);
            try std.testing.expectEqual(@as(?usize, null), wrow.dim_from);
            try checkRow(wrow, out_len);
        }
    }
}

test "buildLiveRow appends pending_summary with exact dim_from, respects suppress_idle_wait, and rolls back on overflow" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var shell = TranscriptRuntime{};
    defer shell.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .idle_wait = .{ .subagents = 1, .since_ms = 1_000 },
        .pending_summary = "  Ran 1 command · 0s (↑2 ↓5)",
        .now_ms = 1_000,
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = &input,
    };
    var buf: [256]u8 = undefined;
    const row = buildLiveRow(&buf, &shell, ctx, null).?;
    try std.testing.expectEqualStrings("• Waiting on 1 subagent (0s) · Ran 1 command · 0s (↑2 ↓5)", row.label);
    const dim = row.dim_from.?;
    try std.testing.expectEqualStrings(" · Ran 1 command · 0s (↑2 ↓5)", row.label[dim..]);

    // Rollback on tiny buffer never leaves dangling separator or out-of-range dim_from.
    for (0..row.label.len) |cap| {
        if (buildLiveRow(buf[0..cap], &shell, ctx, null)) |small| {
            try std.testing.expect(small.dim_from == null);
            try std.testing.expect(!std.mem.endsWith(u8, small.label, " · "));
            try std.testing.expect(std.unicode.utf8ValidateSlice(small.label));
        }
    }

    // Blank summary leaves dim_from null; suppress_idle_wait returns null.
    ctx.pending_summary = "   ";
    try std.testing.expectEqual(@as(?usize, null), buildLiveRow(&buf, &shell, ctx, null).?.dim_from);
    ctx.suppress_idle_wait = true;
    try std.testing.expect(buildLiveRow(&buf, &shell, ctx, null) == null);
}
