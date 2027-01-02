//! An agent's session state: its open session and store, the picker and
//! fork menu over its sessions, and what its session commands have pending.
//! The agents folder holds one per agent, so this file imports nothing from
//! the screen; `src/core/app/app_session_runtime.zig` runs it.

const std = @import("std");
const loop_wake = @import("../agent/loop_wake.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const draft_saver = @import("draft_saver.zig");
const builtin = @import("builtin");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const list_window = @import("../shared/list_window.zig");
const session_catalog = @import("session_catalog.zig");
const session_codec = @import("session_codec.zig");
const js_host_session_store = @import("js_host_session_store.zig");
const session_title_generation = @import("session_title_generation.zig");
const session_open_test_controls = @import("session_open_test_controls.zig");
const session_adapter = @import("session_adapter.zig");
const hand_off = @import("hand_off.zig");
const resume_folder = @import("resume_folder.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_store = @import("session_store.zig");
const session_catalog_cache = @import("session_catalog_cache.zig");
const session_summary_codec = @import("session_summary_codec.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const presentation = @import("../agent/assistant_presentation.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");

const Allocator = std.mem.Allocator;

pub const BackgroundSessionPolicy = enum {
    carry_forward,
    stop_forget,
};

/// The id of the session whose log holds a switch's recorded input ids, kept
/// without an allocation, so it is known whenever the ids are: a session id
/// has at most 255 bytes (`session_layout.validateSessionId`).
const SwitchInputsSession = struct {
    bytes: [255]u8 = undefined,
    len: u8 = 0,

    /// Keeps `id` when no session is kept yet; a longer one is not kept.
    pub fn keep(self: *SwitchInputsSession, id: []const u8) void {
        if (self.len != 0 or id.len == 0 or id.len > self.bytes.len) return;
        @memcpy(self.bytes[0..id.len], id);
        self.len = @intCast(id.len);
    }

    /// Whether a session is kept.
    pub fn kept(self: *const SwitchInputsSession) bool {
        return self.len != 0;
    }

    /// Whether the kept session is `id`.
    pub fn is(self: *const SwitchInputsSession, id: []const u8) bool {
        return self.len != 0 and std.mem.eql(u8, self.bytes[0..self.len], id);
    }
};

/// A save-failure notice in the transcript: its entry and the save's error.
const WrittenSaveFailure = struct {
    entry_id: u32,
    failure: anyerror,
};

pub const LiveSessionWait = union(enum) {
    worker: u64,
    geometry: u64,
};
pub const PendingLiveSessionTarget = union(enum) { fresh, picked_resume, fork: struct { menu: ForkMenu, bring: ?bool } };

/// Where the picker's next page starts: an owned copy of the listing's
/// continuation.
const PickerContinuation = struct {
    updated_at_ms: i64,
    id: []u8,

    pub fn deinit(self: *PickerContinuation, alloc: Allocator) void {
        alloc.free(self.id);
        self.* = undefined;
    }

    pub fn view(self: PickerContinuation) session_store.ResumableSessionContinuation {
        return .{ .updated_at_ms = self.updated_at_ms, .id = self.id };
    }
};

pub const SessionPickerScope = session_catalog.Scope;

pub const ResumeHandoffIntent = enum {
    none,
    requested,
    upgrade_requested,
};

pub const SessionPicker = struct {
    active: bool = false,
    load_state: session_catalog.LoadState = .loading,
    generation: u64 = 0,
    has_more: bool = false,
    loading_more: bool = false,
    summaries: std.ArrayList(session_store.SessionSummary) = .empty,
    continuation: ?PickerContinuation = null,
    selected: usize = 0,
    window_start: usize = 0,
    scope: SessionPickerScope = .current_workspace,
    selection_failure: ?session_catalog.ResumeFailure = null,
    /// Enter arrived before a selectable session row loaded; clears when the
    /// list is ready, fails, or closes so the hint row explains why Enter did
    /// not open a session without a fixed timer (RULES D9).
    enter_while_loading: bool = false,
    /// The session a launch named, which works in another folder (D112):
    /// the listing that shows its row selects it, and the picker opens it
    /// there. Owned by the allocator `deinit` takes.
    launch_pick: ?[]u8 = null,

    pub fn deinit(self: *SessionPicker, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        if (self.continuation) |*continuation| continuation.deinit(alloc);
        if (self.launch_pick) |id| alloc.free(id);
        self.* = .{};
    }

    pub fn appendSummary(
        self: *SessionPicker,
        alloc: Allocator,
        source: *const session_store.SessionSummary,
    ) !void {
        if (!source.hasResumableContent()) return;

        var summary = try session_summary_codec.cloneSessionSummary(alloc, source.*);
        errdefer summary.deinit(alloc);
        try self.summaries.append(alloc, summary);
    }

    pub fn selectedId(self: *const SessionPicker, query: []const u8) ?[]const u8 {
        if (!self.active or self.load_state != .ready) return null;
        if (self.selected >= self.filteredItemCount(query)) return null;
        const summary = session_catalog.summaryAt(self.summaries.items, query, self.selected) orelse return null;
        return summary.id;
    }

    /// Whether the selected row says its session is open in another fx,
    /// which `f` forks and Enter retries.
    pub fn offersFork(self: *const SessionPicker) bool {
        return self.active and self.selection_failure == .open_elsewhere;
    }

    pub fn isLoading(self: *const SessionPicker) bool {
        return self.active and self.load_state == .loading;
    }

    /// The search changed, so the highlight goes back to the first match.
    pub fn resetForQuery(self: *SessionPicker) void {
        self.selected = 0;
        self.window_start = 0;
        self.selection_failure = null;
    }

    pub fn filteredItemCount(self: *const SessionPicker, query: []const u8) usize {
        return session_catalog.filteredCount(self.summaries.items, query);
    }

    pub fn navigationItemCount(self: *const SessionPicker, query: []const u8) usize {
        return self.filteredItemCount(query) + @intFromBool(self.has_more);
    }

    pub fn isLoadMoreSelected(self: *const SessionPicker, query: []const u8) bool {
        return self.active and self.load_state == .ready and self.has_more and
            self.selected == self.filteredItemCount(query);
    }

    pub fn moveVisibleItems(self: *SessionPicker, query: []const u8, delta: i32, visible_items: u16) bool {
        if (!self.active or self.load_state != .ready) return false;
        self.selection_failure = null;
        const count = self.navigationItemCount(query);
        if (count == 0) return true;
        // The move starts from the window these rows draw, which differs
        // from `window_start` when it was set for more rows.
        self.syncWindowStart(query, visible_items);
        // Clamp at both ends instead of wrapping: at the top the selection
        // stays on the first session, at the bottom on the last row.
        const current: i32 = @intCast(self.selected % count);
        var next = current + delta;
        if (next < 0) next = 0;
        if (next >= @as(i32, @intCast(count))) next = @as(i32, @intCast(count)) - 1;
        self.selected = @intCast(next);
        self.syncWindowStart(query, visible_items);
        return true;
    }

    pub fn syncWindowStart(self: *SessionPicker, query: []const u8, visible_items: u16) void {
        const session_count = self.filteredItemCount(query);
        const action_items: u16 = @intFromBool(self.has_more and visible_items > 0);
        const visible_sessions = visible_items -| action_items;
        if (session_count == 0 or visible_sessions == 0) {
            self.window_start = 0;
            return;
        }
        if (self.selected >= session_count) {
            self.window_start = session_count -| visible_sessions;
            return;
        }
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            session_count,
            self.selected,
            visible_sessions,
        );
    }

    fn appendPage(
        self: *SessionPicker,
        alloc: Allocator,
        summaries: []const session_store.SessionSummary,
    ) !void {
        const summary_len = self.summaries.items.len;
        errdefer {
            while (self.summaries.items.len > summary_len) {
                if (self.summaries.pop()) |summary_value| {
                    var summary = summary_value;
                    summary.deinit(alloc);
                }
            }
        }
        for (summaries) |*summary| try self.appendSummary(alloc, summary);
    }
};

/// `/fork`'s menu: the open session's prompts, oldest first (D58), and below
/// the newest one a row that forks the session as it stands (D119).
pub const ForkMenu = struct {
    points: []const session_adapter.Session.ForkPoint = &.{},
    /// A prompt's index, or `points.len` for the row below the newest one.
    selected: usize = 0,
    /// The first menu line shown. It starts past the end, which shows the
    /// newest prompts, and moves only as far as keeps the selection whole.
    window_start: usize = std.math.maxInt(usize),
    /// Once Enter chose a prompt where the session had subagents: those it
    /// had there, while the menu asks whether the fork takes copies of the
    /// ones it can (D97). Null while the prompts show.
    question: ?[]session_adapter.Child = null,
    /// Once Enter chose the row below the newest prompt: the line where the
    /// session stood then, so the question's subagents and the fork come
    /// from that one point while the session grows (D119).
    pinned: ?u64 = null,

    pub fn active(self: *const ForkMenu) bool {
        return self.points.len > 0;
    }

    pub fn asking(self: *const ForkMenu) bool {
        return self.question != null;
    }

    /// Moves the selection, stopping at the oldest prompt and at the row
    /// below the newest one. The question keeps the chosen row.
    pub fn move(self: *ForkMenu, delta: i32) void {
        if (self.points.len == 0 or self.asking()) return;
        const next = @as(i64, @intCast(self.selected)) + delta;
        self.selected = @intCast(std.math.clamp(next, 0, @as(i64, @intCast(self.points.len))));
    }

    /// Whether the row below the newest prompt is selected.
    pub fn forksAsItStands(self: *const ForkMenu) bool {
        return self.selected >= self.points.len;
    }

    /// Where Enter forks: before the selected prompt, or the session as it
    /// stands on the row below the newest prompt, as it stood when Enter
    /// pinned it.
    pub fn target(self: *const ForkMenu) session_adapter.Session.ForkAt {
        if (!self.forksAsItStands()) return .{ .before_turn = self.points[self.selected].turn };
        return if (self.pinned) |line| .{ .pinned = line } else .now;
    }

    /// Back to the rows: the question and the point it pinned go.
    pub fn dropQuestion(self: *ForkMenu, alloc: Allocator) void {
        if (self.question) |children| session_adapter.freeChildren(alloc, children);
        self.question = null;
        self.pinned = null;
    }

    pub fn close(self: *ForkMenu, alloc: Allocator) void {
        session_adapter.Session.freeForkPoints(alloc, self.points);
        if (self.question) |children| session_adapter.freeChildren(alloc, children);
        self.* = .{};
    }
};

test "the fork menu moves from the oldest prompt to the row below the newest, which forks the session as it stands (D119)" {
    const alloc = std.testing.allocator;
    const points = try alloc.alloc(session_adapter.Session.ForkPoint, 2);
    points[0] = .{ .turn = 1, .prompt = try alloc.dupe(u8, "first") };
    points[1] = .{ .turn = 3, .prompt = try alloc.dupe(u8, "second") };
    var menu: ForkMenu = .{ .points = points, .selected = points.len };
    defer menu.close(alloc);
    try std.testing.expect(menu.target() == .now);
    menu.move(1);
    try std.testing.expectEqual(points.len, menu.selected);
    menu.move(-1);
    try std.testing.expectEqual(@as(u64, 3), menu.target().before_turn);
    menu.move(-5);
    try std.testing.expectEqual(@as(u64, 1), menu.target().before_turn);
    menu.move(5);
    try std.testing.expect(menu.target() == .now);
}

test "the fork menu's question keeps the chosen prompt, and closing frees it (D97)" {
    const alloc = std.testing.allocator;
    const points = try alloc.alloc(session_adapter.Session.ForkPoint, 2);
    points[0] = .{ .turn = 1, .prompt = try alloc.dupe(u8, "first") };
    points[1] = .{ .turn = 2, .prompt = try alloc.dupe(u8, "second") };
    const children = try alloc.alloc(session_adapter.Child, 1);
    children[0] = .{
        .id = try alloc.dupe(u8, "kid"),
        .work_id = try alloc.dupe(u8, "w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try alloc.dupe(u8, "{}"),
        .finish_data = null,
        .seq = 4,
    };
    var menu: ForkMenu = .{ .points = points, .selected = 1, .question = children };
    try std.testing.expect(menu.asking());
    menu.move(-1);
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    menu.close(alloc);
    try std.testing.expect(!menu.active() and !menu.asking());
}

pub const SessionPickerCatalogCache = struct {
    ready: bool = false,
    /// False while it holds only v2's sessions, which a listing shows
    /// before v1's folders are read: it is never fresh then.
    complete: bool = true,
    loaded_at_ns: i128 = 0,
    active_id: ?[]u8 = null,
    catalog: session_catalog_cache.ActionableSessionCatalog = .{},
    /// Set while the catalog is one scope's first page from the store's
    /// recent file (D124): it lists nothing past that page, nor any other
    /// scope.
    page_scope: ?PageScope = null,

    pub const PageScope = struct {
        /// Null for every workspace.
        workspace: ?[]u8,
    };

    pub fn deinit(self: *SessionPickerCatalogCache) void {
        const alloc = std.heap.c_allocator;
        if (self.active_id) |id| alloc.free(id);
        if (self.page_scope) |scope| if (scope.workspace) |root| alloc.free(root);
        self.catalog.deinit(alloc);
        self.* = .{};
    }

    /// Whether the catalog lists every session of `workspace`'s scope (every
    /// workspace when null) that it shows, not one other scope's page.
    pub fn covers(self: *const SessionPickerCatalogCache, workspace: ?[]const u8) bool {
        const scope = self.page_scope orelse return true;
        return optionalStringEql(scope.workspace, workspace);
    }

    /// Whether the catalog is a first page, which lists no more than it shows.
    pub fn holdsPageOnly(self: *const SessionPickerCatalogCache) bool {
        return self.page_scope != null;
    }

    pub fn matches(
        self: *const SessionPickerCatalogCache,
        active_id: ?[]const u8,
    ) bool {
        return self.ready and optionalStringEql(self.active_id, active_id);
    }

    pub fn isFresh(self: *const SessionPickerCatalogCache) bool {
        const now_ns = io_mod.nanoTimestamp();
        return self.ready and self.complete and now_ns >= self.loaded_at_ns and
            now_ns - self.loaded_at_ns <= 5 * std.time.ns_per_s;
    }

    pub fn install(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
    ) !void {
        return self.installAt(source, active_id, io_mod.nanoTimestamp());
    }

    /// Installs a listing's first part, v2's sessions alone or the first
    /// page of `page_workspace`'s scope, until the whole listing replaces it.
    pub fn installFirstPart(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
        page: ?PageScope,
    ) !void {
        const alloc = std.heap.c_allocator;
        const owned: ?PageScope = if (page) |scope| .{ .workspace = if (scope.workspace) |root| try alloc.dupe(u8, root) else null } else null;
        errdefer if (owned) |scope| if (scope.workspace) |root| alloc.free(root);
        try self.installAt(source, active_id, io_mod.nanoTimestamp());
        self.complete = false;
        self.page_scope = owned;
    }

    fn installAt(
        self: *SessionPickerCatalogCache,
        source: *session_catalog_cache.ActionableSessionCatalog,
        active_id: ?[]const u8,
        loaded_at_ns: i128,
    ) !void {
        const alloc = std.heap.c_allocator;
        const owned_active_id = if (active_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_active_id) |id| alloc.free(id);
        self.deinit();
        self.* = .{
            .ready = true,
            .loaded_at_ns = loaded_at_ns,
            .active_id = owned_active_id,
            .catalog = source.*,
        };
        source.* = .{};
    }
};

pub fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn replaceSessionPickerPage(
    picker: *SessionPicker,
    alloc: Allocator,
    source: *const session_store.ResumableSessionPage,
) !void {
    var replacement: std.ArrayList(session_store.SessionSummary) = .empty;
    errdefer {
        for (replacement.items) |*summary| summary.deinit(alloc);
        replacement.deinit(alloc);
    }
    for (source.summaries.items) |*summary| {
        if (!summary.hasResumableContent()) continue;
        var copied = try session_summary_codec.cloneSessionSummary(alloc, summary.*);
        replacement.append(alloc, copied) catch |err| {
            copied.deinit(alloc);
            return err;
        };
    }
    for (picker.summaries.items) |*summary| summary.deinit(alloc);
    picker.summaries.deinit(alloc);
    picker.summaries = replacement;
}

pub fn applySessionPickerCatalogPage(
    picker: *SessionPicker,
    alloc: Allocator,
    cache: *const SessionPickerCatalogCache,
    workspace_root: []const u8,
    query: []const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
    append: bool,
) !void {
    const workspace = if (picker.scope == .current_workspace) workspace_root else null;
    // Pages hold only the sessions `query`, the composer text, lists, so the
    // search reaches the whole catalog and "Load more" appears only while
    // matches remain.
    var selected_index: ?usize = null;
    var page_limit = limit;
    if (!append) {
        page_limit = @max(page_limit, picker.summaries.items.len);
        const kept_id: ?[]const u8 = picker.launch_pick orelse picker.selectedId(query);
        if (kept_id) |selected_id| {
            var index: usize = 0;
            const listed = session_catalog.pickerFilter(cache.catalog.summaries.items, workspace, query, .resumable);
            for (cache.catalog.summaries.items, 0..) |summary, position| {
                if (!listed.keeps(position)) continue;
                if (std.mem.eql(u8, summary.id, selected_id)) {
                    selected_index = index;
                    page_limit = @max(page_limit, index + 1);
                    break;
                }
                index += 1;
            }
        }
    }
    var page = try session_catalog.resumablePage(
        alloc,
        cache.catalog.summaries.items,
        workspace,
        query,
        continuation,
        page_limit,
    );
    defer page.deinit(alloc);
    var next: ?PickerContinuation = if (page.has_more and page.summaries.items.len > 0) blk: {
        const last = page.summaries.items[page.summaries.items.len - 1];
        break :blk .{
            .updated_at_ms = last.updated_at_ms,
            .id = try alloc.dupe(u8, last.id),
        };
    } else null;
    defer if (next) |*value| value.deinit(alloc);
    const previous_filtered_count = picker.filteredItemCount(query);
    const selected_load_more = append and
        picker.selected == previous_filtered_count;
    if (append) {
        try picker.appendPage(alloc, page.summaries.items);
    } else {
        try replaceSessionPickerPage(picker, alloc, &page);
    }
    if (picker.continuation) |*prior| prior.deinit(alloc);
    picker.continuation = next;
    next = null;
    picker.has_more = page.has_more;
    picker.loading_more = false;
    picker.load_state = .ready;
    picker.enter_while_loading = false;
    if (!append) {
        if (selected_index) |index| picker.selected = index;
        picker.selected = @min(picker.selected, picker.filteredItemCount(query) -| 1);
        picker.window_start = @min(picker.window_start, picker.selected);
    } else if (selected_load_more) {
        picker.selected = selectionAfterLoadedPage(
            previous_filtered_count,
            picker.filteredItemCount(query),
            picker.has_more,
        );
    }
}

pub fn selectionAfterLoadedPage(
    previous_filtered_count: usize,
    filtered_count: usize,
    has_more: bool,
) usize {
    if (filtered_count > previous_filtered_count) return previous_filtered_count;
    if (has_more) return filtered_count;
    return filtered_count -| 1;
}

/// What the picker does with the session a launch named (D112) after a
/// poll. Pure.
const LaunchPickStep = enum {
    /// No listing shows its row yet, or an open the person chose runs.
    wait,
    /// Open the selected row, the session's own, as Enter does: its folder
    /// question shows there.
    open_row,
    /// No listing can show its row, such as when the listing failed: open
    /// it here, with the line that says it moved, never a silent move.
    open_here,
    /// The person's search hides its row: the picker is theirs now.
    drop,
};

const LaunchPickFacts = struct {
    load_state: session_catalog.LoadState,
    /// The picker shows v2's sessions while the listing still reads v1's.
    rest_loading: bool,
    row_selected: bool,
    searching: bool,
    open_busy: bool,
};

pub fn planLaunchPick(facts: LaunchPickFacts) LaunchPickStep {
    if (facts.open_busy) return .wait;
    if (facts.row_selected) return .open_row;
    if (facts.load_state == .loading or facts.rest_loading) return .wait;
    if (facts.searching) return .drop;
    return .open_here;
}

test "the launch's session opens on its row once a listing shows it, and here only when none can (D112)" {
    const listed: LaunchPickFacts = .{ .load_state = .ready, .rest_loading = false, .row_selected = true, .searching = false, .open_busy = false };
    try std.testing.expectEqual(LaunchPickStep.open_row, planLaunchPick(listed));
    var loading = listed;
    loading.row_selected = false;
    loading.load_state = .loading;
    try std.testing.expectEqual(LaunchPickStep.wait, planLaunchPick(loading));
    var partial = listed;
    partial.row_selected = false;
    partial.rest_loading = true;
    try std.testing.expectEqual(LaunchPickStep.wait, planLaunchPick(partial));
    var failed = loading;
    failed.load_state = .failed;
    try std.testing.expectEqual(LaunchPickStep.open_here, planLaunchPick(failed));
    var unlisted = listed;
    unlisted.row_selected = false;
    try std.testing.expectEqual(LaunchPickStep.open_here, planLaunchPick(unlisted));
}

test "a person's search or open takes the picker from the launch (D112)" {
    const hidden: LaunchPickFacts = .{ .load_state = .ready, .rest_loading = false, .row_selected = false, .searching = true, .open_busy = false };
    try std.testing.expectEqual(LaunchPickStep.drop, planLaunchPick(hidden));
    var opening = hidden;
    opening.open_busy = true;
    opening.row_selected = true;
    try std.testing.expectEqual(LaunchPickStep.wait, planLaunchPick(opening));
}

pub const SessionPickerLoad = struct {
    pub const PageRequest = struct {
        generation: u64,
        active_id: ?[]u8 = null,
        /// The page the picker shows first, which the worker reads from the
        /// store's recent file before it lists every session (D124).
        first_page: ?FirstPage = null,

        pub const FirstPage = struct {
            /// Null for every workspace.
            workspace: ?[]u8,
            limit: usize,
        };

        pub fn init(
            generation: u64,
            active_id: ?[]const u8,
        ) !PageRequest {
            const alloc = std.heap.c_allocator;
            var request: PageRequest = .{ .generation = generation };
            errdefer request.deinit();
            if (active_id) |id| request.active_id = try alloc.dupe(u8, id);
            return request;
        }

        /// Asks the worker for the picker's first page of `workspace`, or of
        /// every workspace when it is null.
        pub fn withFirstPage(self: *PageRequest, workspace: ?[]const u8, limit: usize) !void {
            const owned = if (workspace) |root| try std.heap.c_allocator.dupe(u8, root) else null;
            self.first_page = .{ .workspace = owned, .limit = limit };
        }

        pub fn deinit(self: *PageRequest) void {
            if (self.active_id) |id| std.heap.c_allocator.free(id);
            if (self.first_page) |page| if (page.workspace) |root| std.heap.c_allocator.free(root);
            self.* = undefined;
        }
    };

    /// Where a listing comes from (D26).
    pub const Source = struct { store: *session_adapter.Store, workspace_root: []const u8 };

    pub const Task = struct {
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        // Main-loop-owned; worker failures may also set cancel_requested.
        abandoned: bool = false,
        request: PageRequest,
        catalog: ?session_catalog_cache.ActionableSessionCatalog = null,
        /// v2's sessions alone, newest first, which the worker sets before
        /// it reads v1's folders, so the first rows show meanwhile. The
        /// worker never touches it after `first_part_ready`.
        first_part: ?session_catalog_cache.ActionableSessionCatalog = null,
        first_part_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        /// Main-loop-owned: `takeFirstPart` took it.
        first_part_taken: bool = false,
        /// The first part is the request's first page alone, for its scope,
        /// not every v2 session.
        first_part_is_page: bool = false,
        /// The worker is past its try of the recent file's first page, so the
        /// loop need not arm its wake for it any more.
        first_page_tried: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        /// Shared with the app. A listing that still runs when its owner
        /// ends goes to `handed_off` with it.
        store: *session_adapter.Store,
        failure: ?anyerror = null,
        /// Set once an ended owner handed the running listing off (`handed_off`).
        hand_off: HandOff = undefined,

        const hand_off_ops: HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree };

        fn handOffEnded(link: *HandOff) bool {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            return self.done.load(.acquire);
        }

        fn handOffFree(link: *HandOff) void {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            self.deinit();
        }

        fn requestStop(self: *Task) void {
            if (!self.done.load(.acquire) and
                !self.cancel_requested.swap(true, .acq_rel))
            {
                debug_trace.logf(
                    "core",
                    "session picker load cancellation requested generation={d}",
                    .{self.request.generation},
                );
            }
        }

        /// Joins the worker, which the input loop guard reports unless it ended.
        pub fn deinit(self: *Task) void {
            self.requestStop();
            if (self.thread) |thread| {
                const finished_wait = input_loop_guard.beginFinishedWait(self.done.load(.acquire));
                defer finished_wait.end();
                input_loop_guard.noteBlockingWork(.thread_join);
                thread.join();
            }
            if (self.catalog) |*catalog| catalog.deinit(std.heap.c_allocator);
            if (self.first_part) |*part| part.deinit(std.heap.c_allocator);
            self.request.deinit();
            std.heap.c_allocator.destroy(self);
        }
    };

    task: ?*Task = null,
    pending: ?PageRequest = null,
    next_generation: u64 = 1,
    /// Main-loop-owned: a first page was just put in the picker, so the
    /// loop draws its frame without sleeping first (S4.10).
    page_frame_due: bool = false,

    /// The owner's end, such as an agent's close on the input loop: stops
    /// the listing, frees it if its worker ended, and otherwise hands it to
    /// `handed_off` with the store it lists through. The end never waits for
    /// the worker (RULES H3).
    pub fn deinit(self: *SessionPickerLoad) void {
        self.requestStop();
        if (self.task) |task| {
            if (task.thread == null or task.done.load(.acquire)) {
                task.deinit();
            } else {
                handed_off.takeTask(&task.hand_off, task.store, &Task.hand_off_ops);
            }
        }
        self.* = .{};
    }

    pub fn requestStop(self: *SessionPickerLoad) void {
        if (self.task) |task| task.requestStop();
        if (self.pending) |*pending| {
            debug_trace.logf(
                "core",
                "session picker request dropped reason=shutdown generation={d}",
                .{pending.generation},
            );
            pending.deinit();
            self.pending = null;
        }
    }

    pub fn allocateGeneration(self: *SessionPickerLoad) u64 {
        const generation = self.next_generation;
        self.next_generation +%= 1;
        if (self.next_generation == 0) self.next_generation = 1;
        return generation;
    }

    pub fn schedule(
        self: *SessionPickerLoad,
        source: Source,
        request: PageRequest,
    ) !void {
        if (self.task != null) {
            self.replacePending(request);
            return;
        }
        try self.start(source, request);
    }

    fn replacePending(self: *SessionPickerLoad, request: PageRequest) void {
        if (self.pending) |*pending| {
            debug_trace.logf(
                "core",
                "session picker request dropped reason=superseded generation={d}",
                .{pending.generation},
            );
            pending.deinit();
        }
        self.pending = request;
    }

    pub fn cancelGeneration(self: *SessionPickerLoad, generation: u64) void {
        if (self.task) |task| {
            if (task.request.generation == generation) {
                task.abandoned = true;
                task.requestStop();
                debug_trace.logf(
                    "core",
                    "session picker request abandoned reason=cancelled generation={d}",
                    .{generation},
                );
            }
        }
        if (self.pending) |pending| {
            if (pending.generation == generation) {
                debug_trace.logf(
                    "core",
                    "session picker request dropped reason=cancelled generation={d}",
                    .{generation},
                );
                var owned = self.pending.?;
                self.pending = null;
                owned.deinit();
            }
        }
    }

    pub fn pendingGeneration(self: *const SessionPickerLoad) ?u64 {
        return if (self.pending) |request| request.generation else null;
    }

    pub fn matchingInitialGeneration(
        self: *const SessionPickerLoad,
        active_id: ?[]const u8,
    ) ?u64 {
        if (self.task) |task| {
            if (!task.abandoned and
                optionalStringEql(task.request.active_id, active_id))
            {
                return task.request.generation;
            }
        }
        if (self.pending) |request| {
            if (optionalStringEql(request.active_id, active_id)) {
                return request.generation;
            }
        }
        return null;
    }

    pub fn startPending(self: *SessionPickerLoad, source: Source) !?u64 {
        const request = self.pending orelse return null;
        self.pending = null;
        const generation = request.generation;
        try self.start(source, request);
        return generation;
    }

    pub fn start(
        self: *SessionPickerLoad,
        source: Source,
        request: PageRequest,
    ) !void {
        std.debug.assert(self.task == null);

        const alloc = std.heap.c_allocator;
        var owned_request = request;
        const task = alloc.create(Task) catch |err| {
            owned_request.deinit();
            return err;
        };
        task.* = .{ .request = owned_request, .store = source.store };
        task.thread = std.Thread.spawn(.{}, threadMain, .{task}) catch |err| {
            task.request.deinit();
            alloc.destroy(task);
            return err;
        };
        self.task = task;
    }

    /// Whether the running listing's first page may come at any moment: the
    /// worker has not tried the recent file yet, or the page waits to be
    /// taken. The loop then arms its wake before it sleeps, and the worker
    /// wakes it once the page is ready, so the page shows within S4.10's 5 ms.
    pub fn firstPagePending(self: *const SessionPickerLoad) bool {
        const task = self.task orelse return false;
        if (task.request.first_page == null) return false;
        if (!task.first_page_tried.load(.seq_cst)) return true;
        return self.firstPageReady();
    }

    /// Whether a first page waits to be taken. Read after the loop arms its
    /// wake: a page that came before the arm is found here, and one after it
    /// wakes the loop (`tests/tla/loop_wake/LoopWake.tla` PageNeverWaits).
    pub fn firstPageReady(self: *const SessionPickerLoad) bool {
        const task = self.task orelse return false;
        return task.first_part_ready.load(.seq_cst) and !task.first_part_taken;
    }

    /// Whether a first page waits for its frame; says so once.
    pub fn takePageFrameDue(self: *SessionPickerLoad) bool {
        defer self.page_frame_due = false;
        return self.page_frame_due;
    }

    /// The running listing's first part, once the worker has it; taken once.
    pub fn takeFirstPart(self: *SessionPickerLoad) ?*Task {
        const task = self.task orelse return null;
        if (task.first_part_taken or !task.first_part_ready.load(.acquire)) return null;
        task.first_part_taken = true;
        return task;
    }

    pub fn takeCompleted(self: *SessionPickerLoad) ?*Task {
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.task = null;
        return task;
    }

    /// Hands the loop the request's first page from the store's recent file,
    /// when it can say, before the whole listing starts (D124).
    fn showRecentPage(task: *Task) void {
        defer {
            task.first_page_tried.store(true, .seq_cst);
            loop_wake.notify();
        }
        const page = task.request.first_page orelse return;
        const started = io_mod.nanoTimestamp();
        const summaries = session_adapter.listRecentPage(
            task.store,
            std.heap.c_allocator,
            page.workspace,
            page.limit,
            task.request.active_id,
        ) catch |err| {
            debug_trace.logf("core", "session picker first page not read err={t}", .{err});
            return;
        } orelse {
            debug_trace.logf("core", "session picker first page unknown", .{});
            return;
        };
        task.first_part = .{ .summaries = summaries };
        task.first_part_is_page = true;
        task.first_part_ready.store(true, .seq_cst);
        debug_trace.logf("core", "session picker first page listed sessions={d} elapsed_us={d}", .{ summaries.items.len, @divTrunc(io_mod.nanoTimestamp() - started, std.time.ns_per_us) });
    }

    fn threadMain(task: *Task) void {
        // After `done`: wakes an exit that waits for handed-off tasks.
        defer hand_off.noteTaskEnded();
        defer task.done.store(true, .release);
        if (comptime builtin.is_test) CloseTestHold.pause();
        const started = io_mod.nanoTimestamp();
        const FirstPart = struct {
            task: *Task,

            pub fn v2Listed(first: @This(), listed: []const session_store.SessionSummary) void {
                // The recent file's page already shows; the whole listing
                // replaces it.
                if (first.task.first_part_ready.load(.acquire)) return;
                const alloc = std.heap.c_allocator;
                var part: session_catalog_cache.ActionableSessionCatalog = .{};
                part.summaries.ensureTotalCapacity(alloc, listed.len) catch |err| {
                    // The rows then show with the whole listing.
                    debug_trace.logf("core", "session picker first part dropped err={t}", .{err});
                    return;
                };
                for (listed) |summary| {
                    part.summaries.appendAssumeCapacity(session_summary_codec.cloneSessionSummary(alloc, summary) catch |err| {
                        debug_trace.logf("core", "session picker first part dropped err={t}", .{err});
                        part.deinit(alloc);
                        return;
                    });
                }
                first.task.first_part = part;
                first.task.first_part_ready.store(true, .release);
                debug_trace.logf("core", "session picker first part listed sessions={d}", .{listed.len});
            }
        };
        showRecentPage(task);
        const summaries = session_adapter.listSummariesWith(
            task.store,
            std.heap.c_allocator,
            task.request.active_id,
            &task.cancel_requested,
            FirstPart{ .task = task },
        ) catch |err| {
            debug_trace.logf("core", "session picker catalog stopped err={t}", .{err});
            task.failure = err;
            return;
        };
        task.catalog = .{ .summaries = summaries };
        debug_trace.logf("core", "session picker catalog loaded sessions={d} elapsed_us={d}", .{ summaries.items.len, @divTrunc(io_mod.nanoTimestamp() - started, std.time.ns_per_us) });
    }
};

/// Run during a session read, never while painting the saved rows.
pub fn prepareHistoryLinks(targets: *presentation.FileTargets, allocator: std.mem.Allocator, root: []const u8, turn: types.HistoryTurn) void {
    if (root.len == 0) return;
    const execution = switch (turn) {
        .compacted_summary => return,
        inline else => |entry| entry.execution,
    };
    for (execution.tool_steps) |step| {
        if (step.assistant) |text| presentation.prepareFileLinks(targets, allocator, root, text, 0);
    }
    for (execution.steering) |item| {
        if (item.assistant_prefix) |text| presentation.prepareFileLinks(targets, allocator, root, text, 0);
    }
    const text = switch (turn) {
        .assistant => |entry| entry.assistant,
        .interrupted => |entry| entry.assistant orelse return,
        .compacted_summary => return,
    };
    presentation.prepareFileLinks(targets, allocator, root, text, 0);
}

/// Opens the session the picker chose without the UI thread waiting on it
/// (RULES H3): a worker opens it, converting a v1 session first, decodes its
/// state, and reads its newest compaction cycle; the UI thread replays that
/// cycle into a detached transcript a slice per loop turn; the worker
/// finalizes the transcript; the UI thread installs it all in one step.
/// Until that step the open session stays as it was, so Esc drops the open
/// whole (`tests/tla/session_picker/SessionOpen.tla`).
pub const SessionPickerOpen = struct {
    /// Which thread holds the task: the worker during `read` and
    /// `finalize` until `done`, the UI thread otherwise.
    pub const Stage = enum { read, replay, finalize };

    /// The session an open is for. Owns its strings.
    pub const Request = struct {
        session_id: []u8,
        workspace_root: []u8,
        /// The person chose to open the session here though it works in
        /// another folder, so the read does not ask again.
        stay_here: bool = false,
        /// Another fx has the session open, so the read forks it first,
        /// without its lock (`session_adapter.forkSession`), and opens the
        /// fork instead.
        fork: bool = false,

        pub fn init(session_id: []const u8, workspace_root: []const u8) !Request {
            const id = try Task.alloc.dupe(u8, session_id);
            errdefer Task.alloc.free(id);
            return .{ .session_id = id, .workspace_root = try Task.alloc.dupe(u8, workspace_root) };
        }

        pub fn deinit(self: *Request) void {
            Task.alloc.free(self.session_id);
            Task.alloc.free(self.workspace_root);
            self.* = undefined;
        }
    };

    /// The UI's replay, which the worker finalizes. The app owns its state
    /// and frees it through `deinit_fn`; it imports the screen, which this
    /// file does not.
    pub const Replay = struct {
        state: *anyopaque,
        finalize_fn: *const fn (*anyopaque) anyerror!void,
        deinit_fn: *const fn (*anyopaque) void,
    };

    pub const Task = struct {
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        /// UI thread only: Esc, a picker close, or quit gave the open up.
        abandoned: bool = false,
        stage: Stage = .read,
        request: Request,
        /// Shared with the app, which awaits this task before freeing it.
        store: *session_adapter.Store,
        /// What the read made; the task owns each until the install takes it.
        session: ?*session_adapter.Session = null,
        resumed: ?session_adapter.Resumed = null,
        /// The newest compaction cycle's turns, oldest first, which the
        /// screen holds after the resume (`Session.visitHistorySinceCompaction`).
        cycle: std.ArrayList(types.HistoryTurn) = .empty,
        /// The cycle is the one before the newest compaction, which has no
        /// turn yet.
        holds_previous_cycle: bool = false,
        /// The cycle failed to compact, so `cycle` holds only its newest
        /// turns, the install says so before them, and Ctrl+O reads nothing
        /// older.
        cycle_cut: bool = false,
        /// The session never ran in another workspace, so a saved call's
        /// relative path names a file here.
        ran_only_here: bool = false,
        file_links: presentation.FileTargets = .{},
        replay: ?Replay = null,
        /// What the session's conversion said, such as a file it left out,
        /// which the install shows in the opened session. The worker
        /// appends; the UI thread reads only once the task is done.
        notices: std.ArrayList([]u8) = .empty,
        /// The other folder the session works in, which still exists: the
        /// read stopped before it opened the session, so the person can
        /// choose where it works (D112).
        other_folder: ?[]u8 = null,
        /// The fork a `fork` request made, which the read opens. The worker
        /// writes it during the read; the UI thread reads it once the task
        /// is done.
        forked_id: ?[]u8 = null,
        failure: ?anyerror = null,
        started_ns: i128,
        read_ns: i128 = 0,
        finalize_ns: i128 = 0,
        /// Set once an ended owner handed the running task off (`handed_off`).
        hand_off: HandOff = undefined,

        const alloc = std.heap.c_allocator;

        const hand_off_ops: HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree, .holds_theme = handOffHoldsTheme };

        fn handOffEnded(link: *HandOff) bool {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            return self.done.load(.acquire);
        }

        fn handOffFree(link: *HandOff) void {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            self.await();
            self.destroy();
        }

        fn handOffHoldsTheme(link: *HandOff) bool {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            return self.holdsTheme();
        }

        /// See `SessionPickerOpen.holdsTheme`. An abandoned task, such as
        /// one a closed agent handed off, holds it only while its finalize
        /// runs.
        fn holdsTheme(self: *const Task) bool {
            if (self.abandoned) return self.stage == .finalize and !self.done.load(.acquire);
            return self.stage != .read;
        }

        fn cancelled(self: *const Task) bool {
            return self.cancel_requested.load(.acquire);
        }

        fn run(self: *Task) void {
            // After `done`: wakes an exit that waits for handed-off tasks.
            defer hand_off.noteTaskEnded();
            defer self.done.store(true, .release);
            if (comptime builtin.is_test) CloseTestHold.pause();
            switch (self.stage) {
                .read => {
                    const started = io_mod.nanoTimestamp();
                    defer self.read_ns = io_mod.nanoTimestamp() - started;
                    self.read() catch |err| {
                        self.failure = err;
                    };
                },
                .finalize => {
                    session_open_test_controls.holdFinalize();
                    const started = io_mod.nanoTimestamp();
                    defer self.finalize_ns = io_mod.nanoTimestamp() - started;
                    const replay = self.replay orelse {
                        self.failure = error.SessionPersistenceUnavailable;
                        return;
                    };
                    replay.finalize_fn(replay.state) catch |err| {
                        self.failure = err;
                    };
                },
                .replay => unreachable,
            }
        }

        /// The session the read opens: the fork a `fork` request made, or
        /// the one the picker chose. Only the worker calls it before `done`.
        fn openId(self: *const Task) []const u8 {
            return self.forked_id orelse self.request.session_id;
        }

        fn read(self: *Task) !void {
            if (self.cancelled()) return error.Cancelled;
            if (self.request.fork) {
                const forked = try session_adapter.forkSession(self.store, alloc, self.request.session_id);
                alloc.free(forked.workspace_root);
                self.forked_id = forked.id;
                debug_trace.logf("session", "event=picker_fork session={s} fork={s}", .{ self.request.session_id, forked.id });
                // A cancel from here on leaves the fork saved and closed, as
                // `fx session fork` leaves one.
                if (self.cancelled()) return error.Cancelled;
            }
            if (try self.asksForFolder()) return;
            const id = self.openId();
            const workspace = self.request.workspace_root;
            // A session open in another fx shows as busy at once (D38). A
            // conversion tells this task, never the store's hook, which
            // writes to the screen the UI thread draws.
            const notice: session_adapter.Store.Notice = .{ .context = self, .emit = keepNotice };
            self.session = try session_adapter.Session.resumeSessionOffThread(alloc, self.store, .{ .id = id }, workspace, .app, notice);
            const session = self.session.?;
            self.resumed = try session.durableState(alloc, workspace);
            self.ran_only_here = try session.ranOnlyIn(workspace);
            session_open_test_controls.holdOpen(&self.cancel_requested);
            if (self.cancelled()) return error.Cancelled;
            const Visitor = struct {
                task: *Task,

                pub fn append(visitor: *@This(), turn: types.HistoryTurn) !void {
                    if (visitor.task.cancelled()) return error.Cancelled;
                    if (visitor.task.ran_only_here and !visitor.task.request.fork) {
                        prepareHistoryLinks(&visitor.task.file_links, alloc, visitor.task.request.workspace_root, turn);
                    }
                    try visitor.task.cycle.ensureUnusedCapacity(alloc, 1);
                    visitor.task.cycle.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
                }
            };
            var visitor = Visitor{ .task = self };
            const visit = try session.visitHistorySinceCompaction(alloc, &visitor);
            self.holds_previous_cycle = visit.holds_previous_cycle;
            self.cycle_cut = visit.cut;
        }

        /// Reads the folder the session works in before the open, which
        /// moves the session to this one (D112), without its lock. Returns
        /// true when the person chooses first, unless another fx has the
        /// session open: that shows as busy, as the open would say. A folder
        /// that is gone, or the choice to stay, leaves the line that says so
        /// for the install.
        fn asksForFolder(self: *Task) !bool {
            const here = self.request.workspace_root;
            const saved = session_adapter.sessionFolder(self.store, alloc, self.openId()) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    // The open reports a session it cannot read.
                    debug_trace.logf("session", "event=picker_open_folder_unread err={t}", .{err});
                    return false;
                },
            };
            defer if (saved) |folder| alloc.free(folder);
            const saved_real = if (saved) |folder| try io_mod.realFolderAlloc(alloc, folder) else null;
            defer if (saved_real) |folder| alloc.free(folder);
            var line: std.Io.Writer.Allocating = .init(alloc);
            defer line.deinit();
            switch (resume_folder.choose(saved, saved_real, here)) {
                .here => return false,
                .elsewhere => |folder| {
                    if (!self.request.stay_here) {
                        if (self.store.sessionBusy(self.openId())) return error.SessionBusy;
                        self.other_folder = try alloc.dupe(u8, folder);
                        return true;
                    }
                    try resume_folder.writeMoved(&line.writer, folder, here);
                },
                .gone => |folder| try resume_folder.writeGone(&line.writer, folder, here),
            }
            try self.notices.ensureUnusedCapacity(alloc, 1);
            self.notices.appendAssumeCapacity(try line.toOwnedSlice());
            return false;
        }

        /// Keeps a line the conversion says for the install. The line that
        /// the open is slow is not kept: the row shows the open meanwhile.
        fn keepNotice(context: ?*anyopaque, text: []const u8) void {
            const self: *Task = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, text, session_adapter.slow_conversion_text)) return;
            // It names files of the v1 folder, which is outside text (RULES S8).
            const owned = text_utils.dupeTerminalSafeText(alloc, text) catch {
                debug_trace.logf("session", "event=picker_open_notice_dropped reason=out_of_memory bytes={d}", .{text.len});
                return;
            };
            self.notices.append(alloc, owned) catch {
                alloc.free(owned);
                debug_trace.logf("session", "event=picker_open_notice_dropped reason=out_of_memory bytes={d}", .{text.len});
            };
        }

        /// Shows `notice` each line the conversion said, on the UI thread at
        /// the install, and frees them.
        pub fn showNotices(self: *Task, notice: session_adapter.Store.Notice) void {
            for (self.notices.items) |text| notice.emit(notice.context, text);
            self.clearNotices();
        }

        /// Frees the lines the conversion said, once they are shown.
        pub fn clearNotices(self: *Task) void {
            for (self.notices.items) |text| alloc.free(text);
            self.notices.clearAndFree(alloc);
        }

        /// Takes the session; the caller closes it.
        pub fn takeSession(self: *Task) *session_adapter.Session {
            const session = self.session.?;
            self.session = null;
            return session;
        }

        /// Frees the task and all it still owns. Closing the session gives
        /// its writer lock back (RULES D7).
        pub fn destroy(self: *Task) void {
            std.debug.assert(self.future == null);
            if (self.notices.items.len > 0) {
                debug_trace.logf("session", "event=picker_open_notices_dropped reason=not_installed count={d} session={s}", .{ self.notices.items.len, self.request.session_id });
            }
            for (self.notices.items) |text| alloc.free(text);
            self.notices.deinit(alloc);
            if (self.other_folder) |folder| alloc.free(folder);
            if (self.forked_id) |id| alloc.free(id);
            if (self.replay) |replay| replay.deinit_fn(replay.state);
            for (self.cycle.items) |turn| types.freeHistoryTurn(alloc, turn);
            self.cycle.deinit(alloc);
            self.file_links.deinit(alloc);
            if (self.resumed) |*resumed| resumed.deinit(alloc);
            if (self.session) |session| session.close();
            self.request.deinit();
            alloc.destroy(self);
        }

        /// Every await of the task goes through here. One whose task has set
        /// `done`, its last step, returns at once, so on the input loop it
        /// is a finished wait; one that has not is reported as any other.
        fn await(self: *Task) void {
            if (self.future) |*future| {
                const finished_wait = input_loop_guard.beginFinishedWait(self.done.load(.acquire));
                future.await(io_mod.getIo());
                finished_wait.end();
            }
            self.future = null;
        }

        /// Runs the current stage on the worker; without threads, here. On
        /// a failed spawn the task is done, with the failure.
        fn launch(self: *Task) !void {
            self.done.store(false, .release);
            if (comptime builtin.single_threaded or host_target.is_wasm) {
                self.run();
                return;
            }
            self.future = io_mod.getIo().concurrent(run, .{self}) catch |err| {
                self.failure = err;
                self.done.store(true, .release);
                return err;
            };
        }
    };

    /// What Enter does to the open in flight. Pure, for the planning tests.
    const EnterPlan = enum { start, queue, ignore };

    /// What the UI does with a task its worker finished. Pure.
    pub const DonePlan = enum { drop, fail, ask, replay, install };

    /// The open waits for the person: the session works in `folder`, which
    /// still exists, and fx works here. Nothing is open or locked
    /// (`tests/tla/session_picker/SessionOpen.tla` NoMoveBeforeAnswer).
    pub const Question = struct {
        request: Request,
        folder: []u8,
        /// The person chose the restart while other work runs here, which
        /// the restart would stop; the question says what to do instead.
        refused: bool = false,

        fn deinit(self: *Question) void {
            Task.alloc.free(self.folder);
            self.request.deinit();
            self.* = undefined;
        }
    };

    task: ?*Task = null,
    /// An open Enter asked for while an abandoned one still ran: it starts
    /// once that one is freed, so the process never opens a session twice
    /// at once (RULES D2).
    pending: ?Request = null,
    question: ?Question = null,

    fn planEnter(task_running: bool, task_abandoned: bool, pending: bool) EnterPlan {
        if (pending) return .ignore;
        if (!task_running) return .start;
        return if (task_abandoned) .queue else .ignore;
    }

    pub fn planDone(abandoned: bool, stage: Stage, failure: ?anyerror, asks: bool) DonePlan {
        if (abandoned) return .drop;
        if (failure != null) return .fail;
        return switch (stage) {
            .read => if (asks) .ask else .replay,
            .finalize => .install,
            .replay => unreachable,
        };
    }

    /// The session the picker shows as opening, or null.
    pub fn openingId(self: *const SessionPickerOpen) ?[]const u8 {
        if (self.pending) |request| return request.session_id;
        const task = self.task orelse return null;
        return if (task.abandoned) null else task.request.session_id;
    }

    /// Whether anything of the open is left: work, or a question.
    pub fn busy(self: *const SessionPickerOpen) bool {
        return self.working() or self.question != null;
    }

    /// Whether the open has work in flight or queued, which the main loop
    /// polls for. A question waits on the person, so it is not work.
    pub fn working(self: *const SessionPickerOpen) bool {
        return self.task != null or self.pending != null;
    }

    pub fn asking(self: *SessionPickerOpen) ?*Question {
        return if (self.question) |*question| question else null;
    }

    /// The finished read asks where the session works: its request and
    /// folder move to the question, and the task, which holds nothing
    /// else, is freed. A fork's question is about the fork, which works
    /// where the session it copies does.
    pub fn ask(self: *SessionPickerOpen) !void {
        const task = self.task.?;
        std.debug.assert(task.future == null and task.stage == .read and self.pending == null);
        const folder = task.other_folder.?;
        var request = try Request.init(task.openId(), task.request.workspace_root);
        errdefer request.deinit();
        task.other_folder = null;
        self.question = .{ .request = request, .folder = folder };
        self.task = null;
        task.destroy();
    }

    /// The person chose to open the session here: the open reads it again
    /// and moves it, with the line that says so.
    pub fn answerHere(self: *SessionPickerOpen, store: *session_adapter.Store) !void {
        var question = self.question.?;
        self.question = null;
        Task.alloc.free(question.folder);
        question.request.stay_here = true;
        try self.startRead(store, question.request);
    }

    /// Drops the question: Esc, a restart, or anything that closes the picker.
    pub fn dropQuestion(self: *SessionPickerOpen, reason: []const u8) void {
        var question = self.question orelse return;
        debug_trace.logf("session", "event=picker_folder_question_dropped reason={s} session={s}", .{ reason, question.request.session_id });
        question.deinit();
        self.question = null;
    }

    /// Whether a theme change waits: the UI replays, or the worker
    /// finalizes, a transcript in the current theme, and the finalize
    /// reads the theme (`tests/tla/session_picker/SessionOpen.tla`
    /// NoWorkerReadsAppState). An abandoned open never installs, so it
    /// holds the theme only while its finalize runs: its instance may be
    /// hidden, where no poll frees it (ThemeNotWedged).
    pub fn holdsTheme(self: *const SessionPickerOpen) bool {
        const task = self.task orelse return false;
        return task.holdsTheme();
    }

    /// Starts opening `request`, or queues it behind an abandoned open.
    /// Returns false, freeing `request`, when an open already runs: a
    /// second Enter does nothing.
    pub fn enter(self: *SessionPickerOpen, store: *session_adapter.Store, request: Request) !bool {
        var owned = request;
        const plan = planEnter(self.task != null, if (self.task) |task| task.abandoned else false, self.pending != null);
        switch (plan) {
            .ignore => {
                debug_trace.logf("session", "event=picker_open_ignored reason=open_in_flight session={s}", .{owned.session_id});
                owned.deinit();
                return false;
            },
            .queue => {
                self.pending = owned;
                return true;
            },
            .start => {
                try self.startRead(store, owned);
                return true;
            },
        }
    }

    fn startRead(self: *SessionPickerOpen, store: *session_adapter.Store, request: Request) !void {
        std.debug.assert(self.task == null);
        var owned = request;
        const task = Task.alloc.create(Task) catch |err| {
            owned.deinit();
            return err;
        };
        task.* = .{ .request = owned, .store = store, .started_ns = io_mod.nanoTimestamp() };
        self.task = task;
        try task.launch();
    }

    /// The UI's replay stage begins: the task stays here, held by the UI
    /// thread, which keeps its replay state in it (`setReplay`).
    pub fn beginReplay(self: *SessionPickerOpen) *Task {
        const task = self.task.?;
        std.debug.assert(task.stage == .read and task.done.load(.acquire));
        task.stage = .replay;
        return task;
    }

    /// Hands the UI's finished replay to the worker to finalize.
    pub fn startFinalize(self: *SessionPickerOpen) !void {
        const task = self.task.?;
        std.debug.assert(task.stage == .replay and task.replay != null);
        task.stage = .finalize;
        try task.launch();
    }

    /// The task whose worker finished, still owned here; null while it
    /// runs or while the UI replays.
    pub fn completed(self: *SessionPickerOpen) ?*Task {
        const task = self.task orelse return null;
        if (task.stage == .replay) return null;
        if (!task.done.load(.acquire)) return null;
        task.await();
        return task;
    }

    /// Takes the finished task out for its install, which switches
    /// sessions and so cancels the picker's open: the caller owns it then
    /// and frees it with `Task.destroy`.
    pub fn detach(self: *SessionPickerOpen) *Task {
        const task = self.task.?;
        std.debug.assert(task.future == null and self.pending == null);
        self.task = null;
        return task;
    }

    /// Whether the UI thread has a replay slice to run: the loop then turns
    /// again without waiting, still reading input first.
    pub fn replayDue(self: *const SessionPickerOpen) bool {
        const task = self.task orelse return false;
        return task.stage == .replay;
    }

    /// The task the UI replays into, or null.
    pub fn replaying(self: *SessionPickerOpen) ?*Task {
        const task = self.task orelse return null;
        return if (task.stage == .replay) task else null;
    }

    /// Frees the task `completed` or `replaying` returned, then starts the
    /// open queued behind it, which then shows as opening.
    pub fn finish(self: *SessionPickerOpen) !void {
        const task = self.task orelse return;
        const store = task.store;
        self.task = null;
        task.destroy();
        const request = self.pending orelse return;
        self.pending = null;
        try self.startRead(store, request);
    }

    /// Esc, a picker close, or quit: gives the open up without waiting on
    /// its worker. A finished or replaying open is freed now; a running one
    /// is freed by the poll that finds it done.
    pub fn cancel(self: *SessionPickerOpen, reason: []const u8) void {
        self.dropQuestion(reason);
        if (self.pending) |*request| {
            debug_trace.logf("session", "event=picker_open_cancelled reason={s} stage=queued session={s}", .{ reason, request.session_id });
            request.deinit();
            self.pending = null;
            return;
        }
        const task = self.task orelse return;
        if (task.abandoned) return;
        task.abandoned = true;
        task.cancel_requested.store(true, .release);
        debug_trace.logf("session", "event=picker_open_cancelled reason={s} stage={s} session={s}", .{ reason, @tagName(task.stage), task.request.session_id });
        if (task.stage == .replay or task.done.load(.acquire)) {
            task.await();
            self.task = null;
            task.destroy();
        }
    }

    /// The owner's end, such as an agent's close on the input loop: stops
    /// the open, frees it if its worker ended, and otherwise hands it to
    /// `handed_off` with the store it reads through, since its last step may
    /// be one it cannot stop midway, such as a v1 conversion. The end never
    /// waits for the worker (RULES H3).
    pub fn deinit(self: *SessionPickerOpen) void {
        self.cancel("shutdown");
        if (self.task) |task| {
            if (task.done.load(.acquire)) {
                task.await();
                task.destroy();
            } else {
                handed_off.takeTask(&task.hand_off, task.store, &Task.hand_off_ops);
            }
        }
        self.* = .{};
    }
};

/// The restart the folder question asked for: fx exits, then starts again
/// as `fx --resume <id>` in the session's folder, the one path that reads a
/// folder's settings, instructions, skills, hooks, and MCP servers (D112).
pub const FolderRelaunch = struct {
    const max_session_id_bytes = 256;

    folder_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    folder_len: usize = 0,
    session_id_buf: [max_session_id_bytes]u8 = undefined,
    session_id_len: usize = 0,
    /// The launch's first prompt, which waited for the answer: the new fx
    /// sends it in the session, as any launch prompt goes in. Owned by the
    /// app allocator; whoever holds the restart frees it with `deinit`.
    launch_prompt: ?[]u8 = null,
    /// A launch prompt for another session than the one the restart opens,
    /// or for none: fx prints it before the restart instead of sending it.
    /// Owned like `launch_prompt`.
    unsent_prompt: ?[]u8 = null,
    /// Whether `unsent_prompt` had a session of its own: one the launch
    /// named, or the new one a plain launch opened. A bare `fx --resume`
    /// names none (D112).
    unsent_named_session: bool = true,
    /// The launch flags the restarted fx takes, from `restartArgs`. Owned by
    /// the allocator given to `deinit`.
    args: [][]u8 = &.{},

    /// A waiting launch prompt for the restart, whether it is for the
    /// session the restart opens, and whether it had a session of its own.
    pub const Prompt = struct { text: []u8, sends: bool, named_session: bool };

    /// Why fx prints `unsent_prompt` and does not send it.
    pub fn unsentReason(self: *const FolderRelaunch) []const u8 {
        return if (self.unsent_named_session)
            "the first prompt of the launch was for another session, so it was not sent"
        else
            "the launch named no session, so its first prompt was not sent";
    }

    pub fn init(folder_path: []const u8, session_id_text: []const u8) error{NameTooLong}!FolderRelaunch {
        var relaunch: FolderRelaunch = .{};
        if (folder_path.len > relaunch.folder_buf.len or session_id_text.len > relaunch.session_id_buf.len) return error.NameTooLong;
        @memcpy(relaunch.folder_buf[0..folder_path.len], folder_path);
        relaunch.folder_len = folder_path.len;
        @memcpy(relaunch.session_id_buf[0..session_id_text.len], session_id_text);
        relaunch.session_id_len = session_id_text.len;
        return relaunch;
    }

    pub fn deinit(self: *FolderRelaunch, alloc: Allocator) void {
        if (self.launch_prompt) |prompt| alloc.free(prompt);
        self.launch_prompt = null;
        if (self.unsent_prompt) |prompt| alloc.free(prompt);
        self.unsent_prompt = null;
        for (self.args) |arg| alloc.free(arg);
        if (self.args.len > 0) alloc.free(self.args);
        self.args = &.{};
    }

    /// The restarted fx's flags: this launch's own (`launch_args`, such as
    /// `--ask` or `--model=x`), then `chosen_mode`, the mode the person
    /// chose in this run, which wins. A chosen mode then survives the
    /// restart. When the person chose none, the restart names none, and the
    /// new fx takes the mode as `fx --resume <id>` there would, with the
    /// session's own profile: a mode fx only started in never overrides
    /// that profile's. Caller owns the words.
    pub fn restartArgs(alloc: Allocator, launch_args: []const []const u8, chosen_mode: ?types.PermissionMode) ![][]u8 {
        const mode_words: usize = if (chosen_mode != null) 1 else 0;
        const words = try alloc.alloc([]u8, launch_args.len + mode_words);
        var filled: usize = 0;
        errdefer {
            for (words[0..filled]) |word| alloc.free(word);
            alloc.free(words);
        }
        for (launch_args) |arg| {
            words[filled] = try alloc.dupe(u8, arg);
            filled += 1;
        }
        if (chosen_mode) |mode| {
            words[filled] = try std.mem.concat(alloc, u8, &.{ "--permission-mode=", mode.label() });
            filled += 1;
        }
        return words;
    }

    /// `exe`, the flags, then `--resume <id>`, and the launch's first prompt
    /// after `--` when it waited for the answer, so a prompt that starts with
    /// `-` stays a prompt. Borrows every word; caller frees the slice.
    pub fn argv(self: *const FolderRelaunch, alloc: Allocator, exe: []const u8) ![]const []const u8 {
        const prompt_words: usize = if (self.launch_prompt != null) 2 else 0;
        const words = try alloc.alloc([]const u8, self.args.len + 3 + prompt_words);
        words[0] = exe;
        for (self.args, 1..) |arg, index| words[index] = arg;
        words[self.args.len + 1] = "--resume";
        words[self.args.len + 2] = self.sessionId();
        if (self.launch_prompt) |prompt| {
            words[self.args.len + 3] = "--";
            words[self.args.len + 4] = prompt;
        }
        return words;
    }

    pub fn folder(self: *const FolderRelaunch) []const u8 {
        return self.folder_buf[0..self.folder_len];
    }

    pub fn sessionId(self: *const FolderRelaunch) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    /// Whether the restart would stop work the person still has here:
    /// another instance's conversation, or a turn that runs (I5). The
    /// question then says what to do instead, and nothing restarts.
    pub fn stopsWork(open_instances: usize, turn_running: bool) bool {
        return open_instances > 1 or turn_running;
    }
};

test "the folder restart waits for no work: it is refused while another instance is open or a turn runs" {
    try std.testing.expect(!FolderRelaunch.stopsWork(1, false));
    try std.testing.expect(FolderRelaunch.stopsWork(2, false));
    try std.testing.expect(FolderRelaunch.stopsWork(1, true));
    const relaunch = try FolderRelaunch.init("/a/b", "abc123");
    try std.testing.expectEqualStrings("/a/b", relaunch.folder());
    try std.testing.expectEqualStrings("abc123", relaunch.sessionId());
    const long: [std.Io.Dir.max_path_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, FolderRelaunch.init(&long, "abc123"));
}

test "the folder restart passes the launch's waiting first prompt on after --" {
    const alloc = std.testing.allocator;
    var relaunch = try FolderRelaunch.init("/a", "abc123");
    defer relaunch.deinit(alloc);
    relaunch.args = try FolderRelaunch.restartArgs(alloc, &.{}, .ask);
    const plain = try relaunch.argv(alloc, "/bin/fx");
    defer alloc.free(plain);
    try std.testing.expectEqual(@as(usize, 4), plain.len);
    try std.testing.expectEqualStrings("abc123", plain[3]);
    relaunch.launch_prompt = try alloc.dupe(u8, "-fix the bug");
    const with_prompt = try relaunch.argv(alloc, "/bin/fx");
    defer alloc.free(with_prompt);
    try std.testing.expectEqual(@as(usize, 6), with_prompt.len);
    try std.testing.expectEqualStrings("--resume", with_prompt[2]);
    try std.testing.expectEqualStrings("--", with_prompt[4]);
    try std.testing.expectEqualStrings("-fix the bug", with_prompt[5]);
}

test "the folder restart says why it prints a launch prompt: it was for another session, or the launch named none (D112)" {
    var relaunch = try FolderRelaunch.init("/a", "abc123");
    // A prompt kept for a restart is for another session unless the launch named none.
    try std.testing.expectEqualStrings("the first prompt of the launch was for another session, so it was not sent", relaunch.unsentReason());
    relaunch.unsent_named_session = false;
    try std.testing.expectEqualStrings("the launch named no session, so its first prompt was not sent", relaunch.unsentReason());
}

test "the folder restart starts fx with the launch's flags and the mode the person chose, which wins (D112)" {
    const alloc = std.testing.allocator;
    var relaunch = try FolderRelaunch.init("/a/b", "abc123");
    defer relaunch.deinit(alloc);
    relaunch.args = try FolderRelaunch.restartArgs(alloc, &.{ "--full-access", "--model=x", "--effort=low" }, .ask);
    const argv = try relaunch.argv(alloc, "/bin/fx");
    defer alloc.free(argv);
    const expected = [_][]const u8{ "/bin/fx", "--full-access", "--model=x", "--effort=low", "--permission-mode=ask", "--resume", "abc123" };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| try std.testing.expectEqualStrings(want, got);

    // A mode the person did not choose is not named, so the session's own
    // profile decides it in the new fx, as `fx --resume <id>` there would.
    var bare = try FolderRelaunch.init("/a/b", "abc123");
    defer bare.deinit(alloc);
    bare.args = try FolderRelaunch.restartArgs(alloc, &.{}, null);
    const bare_argv = try bare.argv(alloc, "/bin/fx");
    defer alloc.free(bare_argv);
    try std.testing.expectEqual(@as(usize, 3), bare_argv.len);
    try std.testing.expectEqualStrings("--resume", bare_argv[1]);
}

pub const TitleGenerationLoad = struct {
    task: ?*session_title_generation.Task = null,
    /// The request a bare `/rename` started, which names the session again
    /// from its newest messages. Kept apart from `task`, so neither request
    /// drops the other.
    rename_task: ?*session_title_generation.Task = null,
    last: LastResult = .{},
    /// The session whose title request started. The gate checks it, because
    /// a first turn the next prompt interrupts reaches the history only after
    /// that prompt starts (tests/tla/session_title/SessionTitle.tla
    /// AtMostOneTitleRequest).
    started_session_buf: [LastResult.max_session_bytes]u8 = undefined,
    started_session_len: u8 = 0,
    /// True once turn 1 of the started session finished cleanly, so cancelling
    /// a later turn does not drop turn 1's generated title.
    first_turn_completed: bool = false,

    /// Final state of the most recent attempt, retained for diagnostics after
    /// the task itself is destroyed. `detail` is a static string borrowed from
    /// the task; the model and session id are copied into fixed buffers.
    const LastResult = struct {
        status: Status = .none,
        reason: ?session_title_generation.FailureReason = null,
        detail: []const u8 = "",
        elapsed_ms: i64 = -1,
        model_buf: [max_model_bytes]u8 = undefined,
        model_len: u8 = 0,
        session_buf: [max_session_bytes]u8 = undefined,
        session_len: u8 = 0,

        const max_model_bytes = 128;
        const max_session_bytes = 64;

        pub fn model(self: *const LastResult) []const u8 {
            return self.model_buf[0..self.model_len];
        }

        pub fn sessionId(self: *const LastResult) []const u8 {
            return self.session_buf[0..self.session_len];
        }

        fn copyIds(self: *LastResult, session_id: []const u8, title_model: []const u8) void {
            const model_len: u8 = @intCast(@min(title_model.len, max_model_bytes));
            @memcpy(self.model_buf[0..model_len], title_model[0..model_len]);
            self.model_len = model_len;
            const session_len: u8 = @intCast(@min(session_id.len, max_session_bytes));
            @memcpy(self.session_buf[0..session_len], session_id[0..session_len]);
            self.session_len = session_len;
        }
    };

    pub const Status = enum { none, installed, dropped, failed };

    pub fn deinit(self: *TitleGenerationLoad) void {
        if (self.task) |task| {
            debug_trace.logf("session", "event=title_generation_dropped reason=deinit", .{});
            dropTask(task);
        }
        self.dropRename("deinit");
        self.* = .{};
    }

    /// Frees a request whose answer no one takes: at once when it ended or
    /// never started, and otherwise it is cancelled and goes to `handed_off`,
    /// so the input loop never waits for its model call (RULES H3).
    fn dropTask(task: *session_title_generation.Task) void {
        if (task.thread == null or task.isDone()) return task.destroy();
        task.cancel();
        handed_off.takeTask(&task.hand_off, null, &title_hand_off_ops);
    }

    const title_hand_off_ops: HandOff.Ops = .{ .ended = titleEnded, .free = titleFree };

    fn titleEnded(link: *HandOff) bool {
        const task: *session_title_generation.Task = @alignCast(@fieldParentPtr("hand_off", link));
        return task.isDone();
    }

    fn titleFree(link: *HandOff) void {
        const task: *session_title_generation.Task = @alignCast(@fieldParentPtr("hand_off", link));
        task.destroy();
    }

    pub fn markFirstTurnCompleted(self: *TitleGenerationLoad) void {
        self.first_turn_completed = true;
    }

    /// Cancels turn 1's title task when turn 1 is cancelled, even if its thread
    /// has already finished (`applyGeneratedTitle` drops it on `isCancelled()`).
    /// Leaves turn 1's title untouched once turn 1 has completed cleanly.
    pub fn cancelForTurn(self: *TitleGenerationLoad) void {
        if (self.first_turn_completed) return;
        if (self.task) |task| task.cancel();
    }

    pub fn requestStop(self: *TitleGenerationLoad) void {
        if (self.task) |task| task.cancel();
        if (self.rename_task) |task| task.cancel();
    }

    /// Holds the task a bare `/rename` spawned; the caller checks first that
    /// none runs (`rename_task == null`).
    pub fn startRename(self: *TitleGenerationLoad, task: *session_title_generation.Task) void {
        std.debug.assert(self.rename_task == null);
        self.rename_task = task;
    }

    /// Cancels and frees a `/rename` request that has not been applied, such
    /// as when the person types a title of their own first.
    pub fn dropRename(self: *TitleGenerationLoad, reason: []const u8) void {
        const task = self.rename_task orelse return;
        debug_trace.logf("session", "event=title_rename_dropped reason={s} session={s}", .{ reason, task.session_id });
        self.rename_task = null;
        dropTask(task);
    }

    pub fn takeCompletedRename(self: *TitleGenerationLoad) ?*session_title_generation.Task {
        const task = self.rename_task orelse return null;
        if (!task.isDone()) return null;
        self.rename_task = null;
        return task;
    }

    pub fn start(self: *TitleGenerationLoad, task: *session_title_generation.Task) void {
        if (self.task) |old| {
            debug_trace.logf("session", "event=title_generation_dropped reason=superseded session={s}", .{old.session_id});
            dropTask(old);
        }
        self.task = task;
        self.first_turn_completed = false;
        self.recordStarted(task.session_id);
    }

    /// Whether `session_id` already started a title request.
    pub fn startedFor(self: *const TitleGenerationLoad, session_id: []const u8) bool {
        return self.started_session_len > 0 and
            std.mem.eql(u8, self.started_session_buf[0..self.started_session_len], session_id);
    }

    fn recordStarted(self: *TitleGenerationLoad, session_id: []const u8) void {
        if (session_id.len == 0 or session_id.len > self.started_session_buf.len) {
            debug_trace.logf("session", "event=title_generation_start_unrecorded reason=session_id_len len={d}", .{session_id.len});
            self.started_session_len = 0;
            return;
        }
        @memcpy(self.started_session_buf[0..session_id.len], session_id);
        self.started_session_len = @intCast(session_id.len);
    }

    pub fn recordSpawnFailure(self: *TitleGenerationLoad, session_id: []const u8, model: []const u8, err: anyerror) void {
        self.recordStarted(session_id);
        var last = LastResult{
            .status = .failed,
            .reason = .spawn_failed,
            .detail = @errorName(err),
            .elapsed_ms = 0,
        };
        last.copyIds(session_id, model);
        self.last = last;
    }

    /// Snapshots a finished task's outcome before the caller destroys it.
    pub fn recordFinished(self: *TitleGenerationLoad, task: *session_title_generation.Task) void {
        var last = LastResult{
            .status = switch (task.status) {
                .generated => .installed,
                .pending, .unavailable => .failed,
            },
            .elapsed_ms = if (task.started_at_ms > 0 and task.finished_at_ms >= task.started_at_ms)
                task.finished_at_ms - task.started_at_ms
            else
                -1,
        };
        if (task.status == .unavailable) {
            last.reason = task.failure_reason;
            last.detail = task.failure_detail;
        }
        last.copyIds(task.session_id, task.model);
        self.last = last;
    }

    /// Marks that a generated title was dropped while being applied.
    pub fn recordDropped(self: *TitleGenerationLoad, reason: session_title_generation.FailureReason, detail: []const u8) void {
        if (self.last.status != .installed) return;
        self.last.status = .dropped;
        self.last.reason = reason;
        self.last.detail = detail;
    }

    pub fn takeCompleted(self: *TitleGenerationLoad) ?*session_title_generation.Task {
        const task = self.task orelse return null;
        if (!task.isDone()) return null;
        self.task = null;
        return task;
    }
};

pub fn resumePageLimitForRows(rows: u16) usize {
    // Fill the resume screen: terminal rows minus the composer/divider/hint
    // chrome (4), the menu header (1), the top gap (1), and a trailing
    // "Load more" row (1). Floored so short terminals still page usefully.
    return @max(@as(usize, rows -| 7), session_store.default_resume_page_limit);
}

inline fn failLoaded(err: anytype) @TypeOf(err)!?js_host_session_store.Loaded {
    return @errorCast(failLoadedDynamic(err));
}

noinline fn failLoadedDynamic(err: anyerror) anyerror!?js_host_session_store.Loaded {
    return err;
}

pub const JsHostSessionStore = struct {
    ctx: ?*anyopaque = null,
    // A store made with its defaults reaches no host on any target: the
    // terminal app gives fx-term.wasm the host's own (`app_session_runtime`
    // `initPersistence`), where code that libfx builds cannot reach it.
    load_fn: *const fn (?*anyopaque, Allocator, []const u8) anyerror!?js_host_session_store.Loaded = loadUnavailable,
    commit_fn: *const fn (?*anyopaque, Allocator, session_codec.DurableSessionState, ?[]const u8) anyerror![]u8 = commitUnavailable,
    list_fn: *const fn (?*anyopaque, Allocator) anyerror![]js_host_session_store.Metadata = listUnavailable,

    pub fn load(self: JsHostSessionStore, alloc: Allocator, id: []const u8) !?js_host_session_store.Loaded {
        return self.load_fn(self.ctx, alloc, id);
    }

    pub fn commit(
        self: JsHostSessionStore,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        return self.commit_fn(self.ctx, alloc, state, expected_revision);
    }

    pub fn list(self: JsHostSessionStore, alloc: Allocator) ![]js_host_session_store.Metadata {
        return self.list_fn(self.ctx, alloc);
    }

    fn loadUnavailable(_: ?*anyopaque, _: Allocator, _: []const u8) !?js_host_session_store.Loaded {
        return failLoaded(error.SessionStoreUnavailable);
    }

    fn commitUnavailable(
        _: ?*anyopaque,
        _: Allocator,
        _: session_codec.DurableSessionState,
        _: ?[]const u8,
    ) ![]u8 {
        return error.SessionStoreUnavailable;
    }

    fn listUnavailable(_: ?*anyopaque, _: Allocator) ![]js_host_session_store.Metadata {
        return error.SessionStoreUnavailable;
    }
};

/// How much of the in-flight turn a saved checkpoint holds: its finished tool
/// steps, steering messages, and context notes.
pub const SavedTurnKey = struct {
    tool_steps: usize,
    steering: usize,
    context_notes: usize,

    pub fn of(execution: types.ExecutionMemory) SavedTurnKey {
        return .{
            .tool_steps = execution.tool_steps.len,
            .steering = execution.steering.len,
            .context_notes = execution.context_notes.len,
        };
    }

    pub fn eql(self: SavedTurnKey, other: SavedTurnKey) bool {
        return self.tool_steps == other.tool_steps and
            self.steering == other.steering and
            self.context_notes == other.context_notes;
    }
};

const JsHostSessionOwner = struct {
    state: session_codec.DurableSessionState,
    revision: ?[]u8,
    /// The in-flight turn as the stored checkpoint holds it. Null when no
    /// checkpoint is stored; a session change starts it null.
    saved_turn: ?SavedTurnKey = null,

    pub fn deinit(self: *JsHostSessionOwner, alloc: Allocator) void {
        self.state.deinit(alloc);
        if (self.revision) |revision| alloc.free(revision);
        self.* = undefined;
    }

    /// Replaces `state` and `revision` after a store commit while keeping the
    /// original `state.id` allocation alive, so borrowed slices returned by
    /// `activeSessionId` (such as `lifecycle.scope.session_id` held across a
    /// multi-step turn) stay valid for the lifetime of this session owner.
    pub fn replaceCommitted(
        self: *JsHostSessionOwner,
        alloc: Allocator,
        next_state: session_codec.DurableSessionState,
        revision: []u8,
    ) void {
        var next = next_state;
        std.debug.assert(std.mem.eql(u8, self.state.id, next.id));
        std.mem.swap([]u8, &self.state.id, &next.id);
        if (self.revision) |old_revision| alloc.free(old_revision);
        self.state.deinit(alloc);
        self.state = next;
        self.revision = revision;
    }
};

pub const PendingCancelledCommand = struct {
    lifecycle_id: types.ToolLifecycleId,
    command_artifact_handle: ?[]u8 = null,

    pub fn matches(self: PendingCancelledCommand, id: types.ToolLifecycleId) bool {
        return self.lifecycle_id.eql(id);
    }

    pub fn discard(self: *PendingCancelledCommand, alloc: Allocator) void {
        alloc.free(@constCast(self.lifecycle_id.call_id));
        if (self.command_artifact_handle) |handle| alloc.free(handle);
        self.* = undefined;
    }
};

/// The boundaries of the older compaction cycles, found walking back from
/// the held one as Ctrl+O reads older, so each cycle is found once.
const TranscriptArchiveBoundaries = struct {
    /// The newest compaction, and whether the transcript window held the
    /// cycle before it, when the walk started: a change starts it over.
    key: ?struct { newest: session_adapter.LogCursor, holds_previous: bool } = null,
    /// Where the held entries start: the end of cycle 1 back.
    held_start: ?session_adapter.LogCursor = null,
    /// `starts[k - 1]` is where cycle `k` back starts, and so where cycle
    /// `k + 1` ends; null at the log's start.
    starts: std.ArrayList(?session_adapter.LogCursor) = .empty,
    /// The first cycle back whose start a damaged log line hid: it and every
    /// older cycle Ctrl+O shows may be missing turns.
    damaged_from: ?u32 = null,

    /// Records that finding where cycle `back` starts stopped at a damaged
    /// line, and returns the start to use: none, the log's start.
    pub fn startOf(self: *TranscriptArchiveBoundaries, back: u32, found: session_adapter.Session.PreviousCompaction) ?session_adapter.LogCursor {
        if (found.damaged and self.damaged_from == null) self.damaged_from = back;
        return found.cursor;
    }

    pub fn damages(self: *const TranscriptArchiveBoundaries, back: u32) bool {
        const from = self.damaged_from orelse return false;
        return back >= from;
    }

    pub fn deinit(self: *TranscriptArchiveBoundaries, alloc: Allocator) void {
        self.starts.deinit(alloc);
        self.* = .{};
    }
};

/// Reads one older compaction cycle of the session log for Ctrl+O on a
/// background thread (`loadTranscriptArchive`), so the main thread only
/// replays the turns it read. One read at a time. The task and its turns use
/// `std.heap.c_allocator`, which any thread can free with.
pub const TranscriptArchiveRead = struct {
    task: ?*Task = null,
    /// Reads a newer load or a drop asked to stop, which may still run. The
    /// main thread frees each once it ended (`reapRetired`), and `deinit`
    /// awaits the rest, so a cancel never waits on the input loop (RULES H3).
    retired_head: ?*Task = null,

    /// What a read is for, which the main thread checks when it finishes.
    pub const Request = struct {
        link_root: []const u8 = "",
        /// Cycles before the held entries: 1 is the newest older one.
        back: u32,
        /// The compaction line the cycle opens at, or null at the log's start.
        start: ?session_adapter.LogCursor,
        /// The compaction line that ends the cycle, or null when it runs to
        /// the log's end; it bounds the read of a cycle that failed to
        /// compact.
        end: ?session_adapter.LogCursor = null,
        /// The transcript's archive generation when the read started: a
        /// compaction, resume, or drop since then makes the read stale.
        generation: u64,
    };

    /// Once the read runs, its thread owns `turns`, `damaged`, `cut`,
    /// `failure`, and `read_ns` until `done`: the input loop reads them only
    /// after the task's await (`completed`, `reapRetired`, `deinit`). The loop
    /// owns the rest, and `request` never changes after `start`; `done` and
    /// `cancel_requested` are the two sides' sync points. A cancel that
    /// retires a running read touches only what the loop owns.
    pub const Task = struct {
        /// The read's `std.Io` task, which `completed`, `reapRetired`, and
        /// `deinit` await.
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        file_links: presentation.FileTargets = .{},
        reader: session_adapter.CycleReader,
        request: Request,
        started_ns: i128,
        read_ns: i128 = 0,
        /// The cycle's turns, oldest first, owned by the task.
        turns: std.ArrayList(types.HistoryTurn) = .empty,
        /// Reading stopped at a damaged line, so turns are missing.
        damaged: bool = false,
        /// The cycle failed to compact, so `turns` holds only its newest
        /// turns, and the page says so before them.
        cut: bool = false,
        failure: ?anyerror = null,
        /// The main thread's replay of the turns read, which runs a few
        /// turns per loop turn so no frame waits for the whole cycle. The
        /// app owns its state and frees it through `deinit_fn`.
        replay: ?Replay = null,
        /// The next read on `retired_head`.
        next: ?*Task = null,
        /// Set once an ended owner handed the running read off (`handed_off`).
        hand_off: HandOff = undefined,

        pub const Replay = struct {
            state: *anyopaque,
            deinit_fn: *const fn (*anyopaque) void,
        };

        const alloc = std.heap.c_allocator;

        fn run(self: *Task) void {
            // Runs after `done` is set, so a test that waits for it sees the
            // read ended.
            defer if (comptime builtin.is_test) ArchiveReadHold.noteEnded();
            // After `done`: wakes an exit that waits for handed-off tasks.
            defer hand_off.noteTaskEnded();
            defer self.done.store(true, .release);
            if (comptime builtin.is_test) ArchiveReadHold.pause();
            const Visitor = struct {
                task: *Task,

                pub fn append(visitor: *@This(), turn: types.HistoryTurn) !void {
                    if (visitor.task.cancel_requested.load(.acquire)) return error.TranscriptArchiveReadCancelled;
                    prepareHistoryLinks(&visitor.task.file_links, alloc, visitor.task.request.link_root, turn);
                    try visitor.task.turns.ensureUnusedCapacity(alloc, 1);
                    if (comptime builtin.is_test) ArchiveReadHold.pauseInAppend();
                    visitor.task.turns.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
                }

                pub fn cycleCut(visitor: *@This()) !void {
                    visitor.task.cut = true;
                }
            };
            var visitor = Visitor{ .task = self };
            self.damaged = self.reader.visitHistoryCycle(alloc, .{ .start = self.request.start, .end = self.request.end }, &visitor) catch |err| blk: {
                self.failure = err;
                break :blk false;
            };
            self.read_ns = io_mod.nanoTimestamp() - self.started_ns;
        }

        const hand_off_ops: HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree };

        fn handOffEnded(link: *HandOff) bool {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            return self.done.load(.acquire);
        }

        fn handOffFree(link: *HandOff) void {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            if (self.future) |*future| {
                const finished_wait = input_loop_guard.beginFinishedWait(true);
                future.await(io_mod.getIo());
                finished_wait.end();
            }
            self.deinit();
        }

        pub fn deinit(self: *Task) void {
            if (self.replay) |replay| replay.deinit_fn(replay.state);
            for (self.turns.items) |turn| types.freeHistoryTurn(alloc, turn);
            self.turns.deinit(alloc);
            self.file_links.deinit(alloc);
            alloc.free(self.request.link_root);
            self.reader.deinit();
            alloc.destroy(self);
        }
    };

    /// Whether a read for `back` at `generation` is running or waits to be
    /// taken.
    pub fn pendingFor(self: *const TranscriptArchiveRead, back: u32, generation: u64) bool {
        const task = self.task orelse return false;
        return task.request.back == back and task.request.generation == generation;
    }

    pub fn busy(self: *const TranscriptArchiveRead) bool {
        return self.task != null;
    }

    /// Starts reading with `reader`, which the task takes, after stopping
    /// any read already running. Without threads the read runs here.
    pub fn start(self: *TranscriptArchiveRead, reader: session_adapter.CycleReader, request: Request) !void {
        self.cancel();
        self.reapRetired();
        var owned_reader = reader;
        const task = Task.alloc.create(Task) catch |err| {
            owned_reader.deinit();
            return err;
        };
        task.* = .{ .reader = owned_reader, .request = request, .started_ns = io_mod.nanoTimestamp() };
        task.request.link_root = Task.alloc.dupe(u8, request.link_root) catch |err| {
            owned_reader.deinit();
            Task.alloc.destroy(task);
            return err;
        };
        if (comptime builtin.single_threaded or host_target.is_wasm) {
            task.run();
        } else {
            task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
                task.deinit();
                return err;
            };
        }
        self.task = task;
    }

    /// The finished read, which stays here, and busy, while the main thread
    /// replays its turns; `finish` frees it.
    pub fn completed(self: *TranscriptArchiveRead) ?*Task {
        self.reapRetired();
        const task = self.task orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        task.future = null;
        return task;
    }

    /// Drops a finished read that started at another archive generation,
    /// which a compaction, resume, drop, or clear made stale. Returns
    /// whether it dropped one.
    pub fn dropIfStale(self: *TranscriptArchiveRead, generation: u64) bool {
        const task = self.completed() orelse return false;
        if (task.request.generation == generation) return false;
        debug_trace.logf("full_transcript_cache", "archive_read_dropped back={d} reason=stale turns={d}", .{ task.request.back, task.turns.items.len });
        self.finish();
        return true;
    }

    /// Frees the finished read `completed` returned.
    pub fn finish(self: *TranscriptArchiveRead) void {
        const task = self.task orelse return;
        std.debug.assert(task.future == null);
        self.task = null;
        task.deinit();
    }

    /// Asks a running read to stop and returns at once. The turns it read
    /// are dropped, the log keeps them, and the task goes on `retired_head`
    /// until it ended. Nothing reads its result: `completed` sees only the
    /// newer read.
    fn cancel(self: *TranscriptArchiveRead) void {
        const task = self.task orelse return;
        self.task = null;
        task.cancel_requested.store(true, .release);
        if (task.future == null) {
            // It ran here, or `completed` awaited it: its turns are this thread's.
            debug_trace.logf("full_transcript_cache", "archive_read_dropped back={d} reason=cancelled turns={d}", .{ task.request.back, task.turns.items.len });
            return task.deinit();
        }
        // It may still run, so its turns are its own until it ended: `reapRetired` counts them then.
        debug_trace.logf("full_transcript_cache", "archive_read_dropped back={d} reason=cancelled", .{task.request.back});
        task.next = self.retired_head;
        self.retired_head = task;
    }

    /// Frees each retired read that ended. The await finds its task done.
    fn reapRetired(self: *TranscriptArchiveRead) void {
        var prev: ?*Task = null;
        var curr = self.retired_head;
        while (curr) |task| {
            const next = task.next;
            if (task.done.load(.acquire)) {
                if (prev) |p| p.next = next else self.retired_head = next;
                if (task.future) |*future| {
                    const finished_wait = input_loop_guard.beginFinishedWait(true);
                    future.await(io_mod.getIo());
                    finished_wait.end();
                }
                debug_trace.logf("full_transcript_cache", "archive_read_retired_ended back={d} turns={d}", .{ task.request.back, task.turns.items.len });
                task.deinit();
            } else {
                prev = task;
            }
            curr = next;
        }
    }

    /// The owner's end, such as an agent's close on the input loop: stops
    /// every read, frees each that ended, and hands each that still runs to
    /// `handed_off` with the store it reads through, so the end never waits
    /// for one (RULES H3).
    pub fn deinit(self: *TranscriptArchiveRead) void {
        self.cancel();
        self.reapRetired();
        while (self.retired_head) |task| {
            self.retired_head = task.next;
            handed_off.takeTask(&task.hand_off, task.reader.store, &Task.hand_off_ops);
        }
    }
};

const HandOff = hand_off.HandOff;
const OwnedStore = hand_off.OwnedStore;

/// The tasks that ended owners handed off while they still ran, each asked
/// to stop, and the stores they read through whose owners ended too. A store
/// lives exactly as long as a listed task reads through it: it rides on one
/// such task (`HandOff.store_to_free`), moves to another when that one is
/// freed, and goes with the last. The input loop frees the tasks that ended
/// (`reapHandedOffTasks`), each of whose awaits finds its task done, and the
/// exit awaits the rest (`awaitHandedOffTasks`), so no task is detached
/// (RULES D7). The process has one list, as it has one list of retired MCP
/// hosts, since a closed agent's tasks outlive their owner.
const HandedOffTasks = struct {
    mutex: std.Io.Mutex = .init,
    head: ?*HandOff = null,

    /// Takes a task that still runs, which reads through `store`, if any.
    fn takeTask(self: *HandedOffTasks, link: *HandOff, store: ?*session_adapter.Store, ops: *const HandOff.Ops) void {
        link.* = .{ .store = store, .ops = ops };
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        link.next = self.head;
        self.head = link;
        debug_trace.logf("session", "event=task_handed_off listed={d}", .{self.countLocked()});
    }

    /// Frees `owned` now when no listed task reads through it, or gives it
    /// to one that does.
    fn takeStore(self: *HandedOffTasks, owned: OwnedStore) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.placeStoreLocked(owned);
    }

    fn placeStoreLocked(self: *HandedOffTasks, owned: OwnedStore) void {
        var curr = self.head;
        while (curr) |link| : (curr = link.next) {
            if (link.store != owned.store) continue;
            std.debug.assert(link.store_to_free == null);
            link.store_to_free = owned;
            return;
        }
        owned.free();
        if (comptime builtin.is_test) _ = handed_off_stores_freed.fetchAdd(1, .seq_cst);
    }

    /// Whether no listed task holds `store` any more, so it was freed.
    fn storeFreedLocked(self: *const HandedOffTasks, store: *session_adapter.Store) bool {
        var curr = self.head;
        while (curr) |link| : (curr = link.next) {
            if (link.store == store) return false;
        }
        return true;
    }

    fn holdsTheme(self: *HandedOffTasks) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var curr = self.head;
        while (curr) |link| : (curr = link.next) {
            const holds = link.ops.holds_theme orelse continue;
            if (holds(link)) return true;
        }
        return false;
    }

    fn countLocked(self: *const HandedOffTasks) usize {
        var count: usize = 0;
        var curr = self.head;
        while (curr) |link| : (curr = link.next) count += 1;
        return count;
    }

    /// Frees each listed task that ended, and the store of the last one that
    /// read through it. Returns how many tasks are left.
    fn reap(self: *HandedOffTasks) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var left: usize = 0;
        var prev: ?*HandOff = null;
        var curr = self.head;
        while (curr) |link| {
            const next = link.next;
            if (!link.ops.ended(link)) {
                left += 1;
                prev = link;
                curr = next;
                continue;
            }
            if (prev) |p| p.next = next else self.head = next;
            const owned = link.store_to_free;
            link.ops.free(link);
            // After the task: no listed task that ended before it can still hold the store.
            if (owned) |store| self.placeStoreLocked(store);
            debug_trace.logf("session", "event=handed_off_task_freed store_freed={}", .{owned != null and self.storeFreedLocked(owned.?.store)});
            curr = next;
        }
        return left;
    }
};

var handed_off: HandedOffTasks = .{};

/// Test-only: the stores `handed_off` freed.
var handed_off_stores_freed: std.atomic.Value(u32) = .init(0);

/// Test-only: the handed-off tasks listed now.
pub fn handedOffTasksForTest() usize {
    if (comptime !builtin.is_test) @compileError("handedOffTasksForTest is test-only");
    const io = io_mod.getIo();
    handed_off.mutex.lockUncancelable(io);
    defer handed_off.mutex.unlock(io);
    return handed_off.countLocked();
}

/// Test-only: for a test's end. A handed-off task still listed would outlive
/// its test, and a later test's reap would free it and its store with the
/// wrong test's allocator, so this panics. A test that ends a persistence
/// with a running task awaits it first (`awaitHandedOffTasks`), as
/// `App.deinit` does.
pub fn expectNoHandedOffTasksForTest() void {
    const left = handedOffTasksForTest();
    if (left != 0) std.debug.panic("{d} handed-off task(s) outlived their test: await them with awaitHandedOffTasks before the test ends", .{left});
}

/// Whether a handed-off task reads the theme now, such as a closed agent's
/// open whose finalize still runs, so a theme change waits and the exit
/// keeps the themes it reads (`tests/tla/session_picker/SessionOpen.tla`
/// ThemeHeld).
pub fn handedOffHoldsTheme() bool {
    return handed_off.holdsTheme();
}

/// Test-only: a listed task that holds the theme until `end`, as a closed
/// agent's finalize that still runs does.
pub const ThemeHoldForTest = struct {
    link: HandOff = undefined,
    ended: std.atomic.Value(bool) = .init(false),

    const ops: HandOff.Ops = .{ .ended = endedFn, .free = freeFn, .holds_theme = holdsFn };

    pub fn begin(self: *ThemeHoldForTest) void {
        if (comptime !builtin.is_test) @compileError("ThemeHoldForTest is test-only");
        handed_off.takeTask(&self.link, null, &ops);
    }

    /// Ends the hold and frees the listed task.
    pub fn end(self: *ThemeHoldForTest) void {
        self.ended.store(true, .release);
        awaitHandedOffTasks(null);
    }

    fn endedFn(link: *HandOff) bool {
        const self: *ThemeHoldForTest = @alignCast(@fieldParentPtr("link", link));
        return self.ended.load(.acquire);
    }

    fn freeFn(_: *HandOff) void {}

    fn holdsFn(link: *HandOff) bool {
        return !endedFn(link);
    }
};

/// For each pass of the input loop: frees the handed-off tasks that ended,
/// and the stores no task reads through any more. Never waits.
pub fn reapHandedOffTasks() void {
    _ = handed_off.reap();
}

/// For the app's end, after the agents' persistence ended: awaits the
/// handed-off tasks, each of which a cancel asked to stop, until
/// `deadline_ms` on the awake clock, or with no limit when null, and frees
/// them and their stores. Past the deadline, the tasks still running are
/// left to the exiting process with the stores they read through. Never on
/// the input loop.
pub fn awaitHandedOffTasks(deadline_ms: ?i64) void {
    while (true) {
        const seen = hand_off.tasksEnded();
        const left = handed_off.reap();
        if (left == 0) return;
        const timeout: std.Io.Timeout = if (deadline_ms) |deadline| timeout: {
            const left_ms = deadline - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) {
                debug_trace.logf("session", "event=handed_off_tasks_left_at_exit count={d}", .{left});
                return;
            }
            break :timeout .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } };
        } else .none;
        hand_off.waitForTaskEnd(seen, timeout);
    }
}

/// Scans a resumed session's log for undelivered `input_accepted` records and
/// verifies their snapshot files off the main thread; the main loop owns
/// applying the result and withdrawing the records. Uses `std.heap.c_allocator`
/// so either thread can free.
pub const PendingInputRestore = struct {
    pub const Queued = struct {
        session_id: []u8,
        reader: session_adapter.PendingInputsReader,

        pub fn deinit(self: *Queued) void {
            alloc.free(self.session_id);
            self.reader.deinit();
            self.* = undefined;
        }
    };

    pub const Task = struct {
        future: ?std.Io.Future(void) = null,
        done: std.atomic.Value(bool) = .init(false),
        cancel_requested: std.atomic.Value(bool) = .init(false),
        session_id: []u8,
        reader: session_adapter.PendingInputsReader,
        pending: ?session_adapter.Session.PendingAcceptedInputs = null,
        image_verified: [][]bool = &.{},
        failure: ?anyerror = null,
        next: ?*Task = null,
        /// Set once an ended owner handed the running task off (`handed_off`).
        hand_off: HandOff = undefined,

        const hand_off_ops: HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree };

        fn handOffEnded(link: *HandOff) bool {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            return self.done.load(.acquire);
        }

        fn handOffFree(link: *HandOff) void {
            const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
            self.await();
            self.deinit();
        }

        fn run(self: *Task) void {
            // After `done`: wakes an exit that waits for handed-off tasks.
            defer hand_off.noteTaskEnded();
            defer self.done.store(true, .release);
            if (comptime builtin.is_test) CloseTestHold.pause();
            var pending = self.reader.read(alloc, &self.cancel_requested) catch |err| {
                self.failure = err;
                return;
            };
            errdefer pending.deinit(alloc);
            const verified = verifyAcceptedImages(pending.images, &self.cancel_requested) catch |err| {
                self.failure = err;
                return;
            };
            self.image_verified = verified;
            self.pending = pending;
        }

        /// Every await of the task goes through here: a finished wait on the
        /// input loop once the task has set `done`, its last step, and one
        /// the guard reports while it runs.
        fn await(self: *Task) void {
            if (self.future) |*future| {
                const finished_wait = input_loop_guard.beginFinishedWait(self.done.load(.acquire));
                future.await(io_mod.getIo());
                finished_wait.end();
            }
            self.future = null;
        }

        pub fn deinit(self: *Task) void {
            freeVerifiedImages(self.image_verified);
            if (self.pending) |*pending| pending.deinit(alloc);
            self.reader.deinit();
            alloc.free(self.session_id);
            alloc.destroy(self);
        }
    };

    pub const State = union(enum) {
        idle,
        queued: Queued,
        running: *Task,
    };

    state: State = .idle,
    retired_head: ?*Task = null,

    const alloc = std.heap.c_allocator;

    pub fn needsFastPoll(self: *const PendingInputRestore) bool {
        if (comptime !runtime_profile.host.durable_sessions) return false;
        return switch (self.state) {
            .idle => false,
            .queued => true,
            .running => |task| !task.done.load(.acquire),
        };
    }

    pub fn readySessionId(self: *const PendingInputRestore) ?[]const u8 {
        if (comptime !runtime_profile.host.durable_sessions) return null;
        const task = switch (self.state) {
            .running => |t| t,
            .idle, .queued => return null,
        };
        if (!task.done.load(.acquire)) return null;
        return task.session_id;
    }

    /// Takes ownership of `reader`, freeing it even on allocation error.
    pub fn queue(
        self: *PendingInputRestore,
        session_id: []const u8,
        reader: session_adapter.PendingInputsReader,
    ) !void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var owned_reader = reader;
        self.abandonActive("session_changed");
        const id_copy = alloc.dupe(u8, session_id) catch |err| {
            owned_reader.deinit();
            return err;
        };
        self.state = .{ .queued = .{ .session_id = id_copy, .reader = owned_reader } };
    }

    pub fn startQueued(self: *PendingInputRestore) !void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var queued = switch (self.state) {
            .queued => |q| q,
            .idle, .running => return,
        };
        self.state = .idle;
        const task = alloc.create(Task) catch |err| {
            queued.deinit();
            return err;
        };
        task.* = .{ .session_id = queued.session_id, .reader = queued.reader };
        if (comptime builtin.single_threaded or host_target.is_wasm) {
            task.run();
        } else {
            task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
                task.deinit();
                return err;
            };
        }
        self.state = .{ .running = task };
    }

    pub fn onSessionClosed(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => {},
            .queued => self.abandonActive("session_changed"),
            .running => |task| task.cancel_requested.store(true, .release),
        }
    }

    fn abandonActive(self: *PendingInputRestore, reason: []const u8) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => return,
            .queued => |*queued| {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason={s} session={s}", .{ reason, queued.session_id });
                queued.deinit();
                self.state = .idle;
            },
            .running => |task| {
                task.cancel_requested.store(true, .release);
                task.next = self.retired_head;
                self.retired_head = task;
                self.state = .idle;
                debug_trace.logf("session", "event=pending_input_restore_dropped reason={s} session={s}", .{ reason, task.session_id });
            },
        }
    }

    pub fn reapRetired(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        var prev: ?*Task = null;
        var curr = self.retired_head;
        while (curr) |task| {
            const next = task.next;
            if (task.done.load(.acquire)) {
                if (prev) |p| p.next = next else self.retired_head = next;
                task.await();
                task.deinit();
            } else {
                prev = task;
            }
            curr = next;
        }
    }

    /// Caller owns the returned `Task` and must call `task.deinit()`.
    pub fn takeCompleted(self: *PendingInputRestore) ?*Task {
        if (comptime !runtime_profile.host.durable_sessions) return null;
        self.reapRetired();
        const task = switch (self.state) {
            .running => |t| t,
            .idle, .queued => return null,
        };
        if (!task.done.load(.acquire)) return null;
        task.await();
        self.state = .idle;
        return task;
    }

    pub fn deinit(self: *PendingInputRestore) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        switch (self.state) {
            .idle => {},
            .queued => |*queued| {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=deinit session={s}", .{queued.session_id});
                queued.deinit();
            },
            .running => |task| {
                if (!task.done.load(.acquire)) {
                    debug_trace.logf("session", "event=pending_input_restore_dropped reason=deinit session={s}", .{task.session_id});
                }
                endOrHandOff(task);
            },
        }
        self.state = .idle;
        while (self.retired_head) |task| {
            self.retired_head = task.next;
            endOrHandOff(task);
        }
    }

    /// For the owner's end, which never waits for a task that still runs
    /// (RULES H3): frees an ended one, and hands a running one to `handed_off`
    /// with the store its reader reads through.
    fn endOrHandOff(task: *Task) void {
        task.cancel_requested.store(true, .release);
        if (task.done.load(.acquire)) {
            task.await();
            task.deinit();
            return;
        }
        handed_off.takeTask(&task.hand_off, task.reader.store, &Task.hand_off_ops);
    }

    fn verifyAcceptedImages(
        images: []const []const session_adapter.Session.PendingAcceptedImage,
        cancel_requested: *const std.atomic.Value(bool),
    ) ![][]bool {
        if (images.len == 0) return &.{};
        const out = try alloc.alloc([]bool, images.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |row| {
                if (row.len > 0) alloc.free(row);
            }
            alloc.free(out);
        }
        for (images) |prompt_images| {
            if (prompt_images.len == 0) {
                out[built] = &.{};
                built += 1;
                continue;
            }
            const row = try alloc.alloc(bool, prompt_images.len);
            out[built] = row;
            built += 1;
            for (prompt_images, row) |img, *ok| {
                if (cancel_requested.load(.acquire)) return error.PendingInputRestoreCancelled;
                const valid = image_attachments.verifySnapshotFile(
                    img.snapshot_path,
                    img.snapshot_sha256,
                    img.media_type,
                );
                if (!valid) {
                    debug_trace.logf("session", "event=accepted_image_restore_skipped id={d} reason=missing_or_mismatch", .{img.id});
                }
                ok.* = valid;
            }
        }
        return out;
    }

    fn freeVerifiedImages(verified: [][]bool) void {
        if (verified.len == 0) return;
        for (verified) |row| {
            if (row.len > 0) alloc.free(row);
        }
        alloc.free(verified);
    }
};

pub const Persistence = struct {
    // Serializes event-log mutations with worker usage callbacks. Usage takes
    // its checkpoint mutex first, so callers must not checkpoint while held.
    // UI compaction publication takes worker_mutex before this mutex.
    write_mutex: std.Io.Mutex = .init,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    /// The v2 session's children (D22), borrowed by `subagent_host`.
    v2_children: ?*subagent_child_state.V2Children = null,
    workspace_preferences: ?session_codec.DurableSessionPreferences = null,
    session_preferences: ?session_codec.DurableSessionPreferences = null,
    /// What the session `/new` replaces had saved, read just before that
    /// session closes; the new session starts with it.
    next_session_preferences: ?session_codec.DurableSessionPreferences = null,
    /// Counts the conversations this agent has begun: an instance's first,
    /// then each `/new` or `/clear`, saved or not. Monitors follow it, so a
    /// new conversation that saves no session still ends the old one's.
    conversation: u64 = 0,
    fast_mode_model_bound: bool = false,
    /// `experimental.workspace_capture`, from startup.
    workspace_capture: bool = false,
    /// The current turn's workspace captures (D98).
    turn_capture: turn_capture.TurnCapture = .{},
    /// Forks' capture copies still running or not yet reaped, off the UI
    /// thread (D98); finished at teardown.
    fork_copies: std.ArrayList(*turn_capture.ForkCopy) = .empty,
    js_host_store: JsHostSessionStore = .{},
    js_host_session: ?JsHostSessionOwner = null,
    process_provider_override: ?model_provider.ProviderId = null,
    process_model_override: ?[]u8 = null,
    process_effort_override: ?types.ReasoningEffort = null,
    process_fast_override: ?bool = null,
    process_ultrafast_override: ?bool = null,
    /// What this launch's flags chose (`fx --provider/--model/--effort/--fast/
    /// --ultrafast`, from `session_codec.runChoices`): the person's choices
    /// for every session this launch starts or resumes, which each saves.
    /// Never an environment value or a launch profile's. Its pair's model is
    /// owned. Its effort is set only once a turn's check accepted the launch
    /// effort (`app_worker_runtime` `applySettledLaunchEffort`), and its pair
    /// only once the model's catalog lists the model or cannot say
    /// (`settleLaunchPair`); until then the run uses
    /// `process_effort_override` and `process_model_override`.
    launch_choices: session_codec.RunChoices = .{},
    /// The launch's `--effort`, never a launch profile's, until a turn's check
    /// accepts it into `launch_choices` or refuses it.
    launch_effort_choice: ?types.ReasoningEffort = null,
    /// The provider and model the launch's flags chose, until the catalog of
    /// the provider the agent runs on lists the model or cannot say, which
    /// moves it into `launch_choices`, or does not list it, which drops it, as
    /// fx ask does. Owns its model.
    launch_pair_choice: ?session_codec.ProviderModel = null,
    /// Whether the person chose the provider and model in a session of this
    /// launch (`personChose`), so `FX_PROVIDER` no longer moves a session
    /// it resumes (RULES H7).
    chose_pair: bool = false,
    /// Newline-joined visible startup config warnings to re-show after a picker replaces the transcript.
    startup_config_warnings: []u8 = &.{},
    session_picker: SessionPicker = .{},
    session_picker_load: SessionPickerLoad = .{},
    /// The picker's open of the session Enter chose, off the UI thread.
    session_picker_open: SessionPickerOpen = .{},
    session_picker_cache: SessionPickerCatalogCache = .{},
    fork_menu: ForkMenu = .{},
    /// How many subagent tasks the last switch stopped, for its notice in
    /// the session it opens (D97).
    switch_stopped_tasks: usize = 0,
    /// How many accepted user prompts stayed queued in the previous session
    /// across `/new` or session switch, for its notice in the opened session.
    switch_kept_queued_prompts: usize = 0,
    /// How many prompts the person typed were queued and not started with no
    /// record in the previous session's log, from an unsaved session or a
    /// failed write, which the switch drops for good, for the same notice.
    switch_unsaved_queued_prompts: usize = 0,
    /// The steering the last switch took from the idle worker as it left the session that still owes it
    /// (`WorkerRuntime.takeStrandedSteering`): named, whether the switch then opened a session or failed, when
    /// the left session's log does not keep it.
    switch_stranded_steering: worker_runtime.StrandedSteering = .{},
    /// The session log's input ids of the prompts `switch_kept_queued_prompts`
    /// counts, from the allocator `deinit` takes, so a switch that fails after
    /// it cleared the queue withdraws them and they do not come back later.
    switch_recorded_input_ids: std.ArrayList(u64) = .empty,
    /// The saved session the switch began in, whose log holds those ids: a
    /// withdrawal is written there only while the person is still in it, and
    /// a switch that failed after it closed that session says so, whatever
    /// the ids.
    switch_recorded_session: SwitchInputsSession = .{},
    /// The switch closed the session it began in and cleared its
    /// conversation, so a switch that fails after that never leaves the
    /// person where it began, saved session or not.
    switch_left_session: bool = false,
    /// How many prompts that had not started the last switch dropped, which
    /// the switch withdrew from the session log, for its notice in the opened session.
    switch_dropped_unstarted_prompts: usize = 0,
    /// How many prompts the last switch's stopped subagents' workers had
    /// queued and not started, for the same notice. A subagent's session does
    /// not come back, so they are lost.
    switch_dropped_queued_prompts: usize = 0,
    /// How many prompts a model request of the last switch's stopped
    /// subagents carried with no response byte back, for the same notice.
    switch_dropped_unconfirmed_prompts: usize = 0,
    /// Deferred save-failure notice preserved across `beginLiveSessionCancellation`
    /// and `clearTranscript` until the switched session is ready on screen.
    switch_deferred_save_failure: ?anyerror = null,
    /// The last save-failure notice written to the transcript, so a switch
    /// can carry it when no frame painted it yet.
    written_save_failure: ?WrittenSaveFailure = null,
    title_generation: TitleGenerationLoad = .{},
    degraded_warning_emitted: bool = false,
    pending_cancelled_command: ?PendingCancelledCommand = null,
    /// Where the older compaction cycles Ctrl+O read start in the session log
    /// (`loadTranscriptArchive`).
    transcript_archive_boundaries: TranscriptArchiveBoundaries = .{},
    /// The cursor where the resumed session's in-memory replay began, or null
    /// when the entire current session is held in memory.
    resumed_archive_boundary: ?session_adapter.LogCursor = null,
    history_ran_here: bool = false,
    /// The background read of the cycle Ctrl+O asked for.
    transcript_archive_read: TranscriptArchiveRead = .{},
    /// The deferred, off-main-thread restore of undelivered accepted prompts.
    pending_input_restore: PendingInputRestore = .{},
    /// The input box's unsent text, kept in the session's draft file.
    draft: draft_saver.DraftSaver = .{},
    /// The unsent inputs of `v2`'s log whose prompts the box holds, until
    /// the draft file names them. Allocated with `draft.alloc`.
    held_inputs: draft_saver.HeldInputs = .{},
    image_snapshot_temp_dir: ?[]u8 = null,
    resume_handoff_intent: ResumeHandoffIntent = .none,
    pending_live_session_policy: ?BackgroundSessionPolicy = null,
    pending_live_session_wait: ?LiveSessionWait = null,
    pending_live_session_target: PendingLiveSessionTarget = .fresh,
    pending_live_session_wait_notice_shown: bool = false,
    /// The request the resumed session's newest turn left unfinished, which
    /// `startPendingResume` sends again once the worker runs.
    pending_request_resume: ?types.RecoveryResume = null,
    /// The noted request's turn stopped between steps for an upgrade's
    /// restart: `startPendingResume` continues it as the same turn.
    pending_resume_yielded: bool = false,
    /// Plain `fx` checks, once its first frame is on screen, whether the
    /// session `fx -c` opens left a turn unfinished.
    interrupted_turn_hint_pending: bool = false,
    shutdown_failure: ?anyerror = null,
    /// Why the sessions store did not open at startup, when the session was
    /// not a resume (`required` false), so the start notice can name it.
    open_failure: ?anyerror = null,
    /// On the heap, so the pointer every session keeps survives `App.init`
    /// copying the app after it opens the store (`adoptStore`).
    v2_store: ?*session_adapter.Store = null,
    v2: ?*session_adapter.Session = null,
    /// The MCP tools `v2` called, by alias, so a resume names each call's
    /// server and tool before the servers connect (D46). The worker thread
    /// records them, so it allocates with `std.heap.c_allocator`.
    tool_identities: tool_call_identities.SessionRecord = .{},

    /// Fieldwise initialization avoids retaining undefined optional payloads
    /// in a static release-binary template.
    pub fn initInto(storage: *Persistence) void {
        comptime {
            if (@typeInfo(Persistence).@"struct".field_names.len != 64) {
                @compileError("update Persistence.initInto for the changed field set");
            }
        }
        storage.* = undefined;
        storage.write_mutex = .init;
        storage.subagent_host = null;
        storage.v2_children = null;
        storage.workspace_preferences = null;
        storage.session_preferences = null;
        storage.next_session_preferences = null;
        storage.conversation = 0;
        storage.fast_mode_model_bound = false;
        storage.workspace_capture = false;
        storage.turn_capture = .{};
        storage.fork_copies = .empty;
        storage.js_host_store = .{};
        storage.js_host_session = null;
        storage.process_provider_override = null;
        storage.process_model_override = null;
        storage.process_effort_override = null;
        storage.process_fast_override = null;
        storage.process_ultrafast_override = null;
        storage.launch_choices = .{};
        storage.launch_effort_choice = null;
        storage.launch_pair_choice = null;
        storage.chose_pair = false;
        storage.startup_config_warnings = &.{};
        storage.session_picker = .{};
        storage.session_picker_load = .{};
        storage.session_picker_open = .{};
        storage.session_picker_cache = .{};
        storage.fork_menu = .{};
        storage.switch_stopped_tasks = 0;
        storage.switch_kept_queued_prompts = 0;
        storage.switch_unsaved_queued_prompts = 0;
        storage.switch_stranded_steering = .{};
        storage.switch_recorded_input_ids = .empty;
        storage.switch_recorded_session = .{};
        storage.switch_left_session = false;
        storage.switch_dropped_unstarted_prompts = 0;
        storage.switch_dropped_queued_prompts = 0;
        storage.switch_dropped_unconfirmed_prompts = 0;
        storage.switch_deferred_save_failure = null;
        storage.written_save_failure = null;
        storage.title_generation = .{};
        storage.degraded_warning_emitted = false;
        storage.pending_cancelled_command = null;
        storage.transcript_archive_boundaries = .{};
        storage.resumed_archive_boundary = null;
        storage.history_ran_here = false;
        storage.transcript_archive_read = .{};
        storage.pending_input_restore = .{};
        storage.draft = .{};
        storage.held_inputs = .{};
        storage.image_snapshot_temp_dir = null;
        storage.resume_handoff_intent = .none;
        storage.pending_live_session_policy = null;
        storage.pending_live_session_wait = null;
        storage.pending_live_session_target = .fresh;
        storage.pending_live_session_wait_notice_shown = false;
        storage.pending_request_resume = null;
        storage.pending_resume_yielded = false;
        storage.interrupted_turn_hint_pending = false;
        storage.shutdown_failure = null;
        storage.open_failure = null;
        storage.v2_store = null;
        storage.v2 = null;
        storage.tool_identities = .{};
    }

    pub fn deinit(self: *Persistence, alloc: Allocator) void {
        self.deinitWithCatalog(alloc, .free);
    }

    /// What a person chooses in a session: `/model` and `/provider` choose
    /// the provider and model as one pair, the rest one value each.
    pub const PersonChoice = enum { pair, effort, fast_mode, ultrafast_mode };

    /// The person chose `choice` in the session. It wins over what the
    /// launch's flags, its profile, and the environment chose, here and in
    /// every session this launch opens later. A launch pair that still waits
    /// for its catalog is dropped too, so it never moves the session back to
    /// the launch's provider, and `FX_PROVIDER` no longer moves a session
    /// this launch resumes (RULES H7).
    pub fn personChose(self: *Persistence, alloc: Allocator, choice: PersonChoice) void {
        switch (choice) {
            .pair => {
                if (self.launch_pair_choice) |pair| alloc.free(pair.model);
                self.launch_pair_choice = null;
                if (self.launch_choices.pair) |pair| alloc.free(pair.model);
                self.launch_choices.pair = null;
                self.launch_choices.pair_model_flagged = false;
                if (self.process_model_override) |model| alloc.free(model);
                self.process_model_override = null;
                self.process_provider_override = null;
                self.chose_pair = true;
            },
            .effort => {
                self.process_effort_override = null;
                self.launch_effort_choice = null;
                self.launch_choices.effort = null;
            },
            .fast_mode => {
                self.process_fast_override = null;
                self.launch_choices.fast_mode = null;
            },
            .ultrafast_mode => {
                self.process_ultrafast_override = null;
                self.launch_choices.ultrafast_mode = null;
            },
        }
    }

    /// Copies a fork's workspace captures as a `std.Io` task, so the fork
    /// never waits on git (D98), and frees the copies already done.
    pub fn startForkCaptureCopy(self: *Persistence, alloc: Allocator, home: []const u8, source_id: []const u8, fork: *session_adapter.Session, copies: []const session_adapter.Session.ChildCopy) void {
        var kept: usize = 0;
        for (self.fork_copies.items) |copy| {
            if (copy.done()) {
                copy.finish();
            } else {
                self.fork_copies.items[kept] = copy;
                kept += 1;
            }
        }
        self.fork_copies.shrinkRetainingCapacity(kept);
        const task = turn_capture.ForkCopy.start(home, source_id, fork, copies) orelse return;
        self.fork_copies.append(alloc, task) catch |err| {
            debug_trace.logf("workspace", "event=workspace_capture_fork_refs_left err={t}", .{err});
            task.leave();
        };
    }

    /// Process exit leaves the session picker catalog to the exiting process;
    /// freeing thousands of cached sessions one by one only delays exit.
    pub fn deinitForProcessExit(self: *Persistence, alloc: Allocator) void {
        self.deinitWithCatalog(alloc, .abandon);
        // The fork copies still running, this session's and those closed
        // agents left, each end within their own deadline.
        turn_capture.finishLeftForkCopies();
    }

    fn deinitWithCatalog(self: *Persistence, alloc: Allocator, catalog: enum { free, abandon }) void {
        if (self.pending_request_resume != null) {
            debug_trace.logf("recovery", "event=resume_dropped reason=deinit", .{});
        }
        if (self.pending_live_session_policy) |policy| {
            debug_trace.logf(
                "session",
                "event=live_session_transition_discard reason=deinit policy={s}",
                .{@tagName(policy)},
            );
        }
        if (self.pending_cancelled_command) |*pending| pending.discard(alloc);
        if (self.image_snapshot_temp_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            alloc.free(path);
        }
        if (self.subagent_host) |host| host.deinit();
        if (self.v2_children) |children| {
            children.deinit();
            alloc.destroy(children);
        }
        // Before the session closes: a start capture still running uses it.
        self.turn_capture.deinit();
        self.tool_identities.deinit(std.heap.c_allocator);
        self.switch_recorded_input_ids.deinit(alloc);
        if (self.v2) |v2| v2.close();
        // An agent's close runs this on the input loop: a fork copy still
        // running is left, never waited for (`ForkCopy.leave`).
        for (self.fork_copies.items) |copy| copy.leave();
        self.fork_copies.deinit(alloc);
        if (self.workspace_preferences) |*preferences| preferences.deinit(alloc);
        if (self.session_preferences) |*preferences| preferences.deinit(alloc);
        if (self.next_session_preferences) |*preferences| preferences.deinit(alloc);
        if (self.js_host_session) |*owner| owner.deinit(alloc);
        if (self.process_model_override) |model| alloc.free(model);
        if (self.launch_choices.pair) |pair| alloc.free(pair.model);
        if (self.launch_pair_choice) |pair| alloc.free(pair.model);
        if (self.startup_config_warnings.len > 0) alloc.free(self.startup_config_warnings);
        self.session_picker.deinit(alloc);
        self.session_picker_load.deinit();
        self.session_picker_open.deinit();
        if (catalog == .free) self.session_picker_cache.deinit();
        self.fork_menu.close(alloc);
        if (self.pending_live_session_target == .fork) self.pending_live_session_target.fork.menu.close(alloc);
        self.title_generation.deinit();
        // Before the store, which the readers read through: a read that
        // still runs takes the store with it (`handed_off`).
        self.transcript_archive_read.deinit();
        self.pending_input_restore.deinit();
        // Only the main conversation keeps a draft. At exit `flushDraftForExit`
        // already ended its task; on `/close` of the first instance this runs on
        // the input loop, so a draft task still in flight goes to `handed_off`
        // instead of awaiting here (RULES H3, RULES D7).
        self.held_inputs.deinit(self.draft.alloc);
        if (self.draft.takeRunningTaskForHandOff()) |task| {
            handed_off.takeTask(&task.hand_off, null, &draft_saver.Task.hand_off_ops);
        }
        self.draft.deinit();
        self.transcript_archive_boundaries.deinit(alloc);
        // After the picker's listing and open, which read through it, ended
        // or went to `handed_off`.
        if (self.v2_store) |store| handed_off.takeStore(.{ .store = store, .alloc = alloc });
        self.* = undefined;
    }

    /// Whether the picker shows a listing's first part, v2's sessions,
    /// while the listing still reads v1's: a search with no match yet may
    /// match once those arrive.
    pub fn pickerListingRest(self: *const Persistence) bool {
        const cache = &self.session_picker_cache;
        return self.session_picker.active and cache.ready and !cache.complete and self.session_picker_load.task != null;
    }

    /// Takes `store` and keeps it at a stable address. Sessions point at
    /// their store, and `App.init` copies the app after opening it.
    pub fn adoptStore(self: *Persistence, alloc: Allocator, store: session_adapter.Store) !*session_adapter.Store {
        var value = store;
        const owned = alloc.create(session_adapter.Store) catch |err| {
            value.deinit(alloc);
            return err;
        };
        owned.* = value;
        self.v2_store = owned;
        return owned;
    }
};

test "the session picker filters with the whole composer text, past 256 bytes" {
    const workspace = "/w/" ++ text_utils.repeat("a", 300);
    var picker: SessionPicker = .{ .active = true, .load_state = .ready };
    try picker.summaries.append(std.testing.allocator, .{
        .id = try std.testing.allocator.dupe(u8, "long"),
        .workspace_root = try std.testing.allocator.dupe(u8, workspace),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    });
    defer picker.deinit(std.testing.allocator);

    const prefix = workspace[0..256];
    try std.testing.expectEqual(@as(usize, 1), picker.filteredItemCount(prefix));
    try std.testing.expectEqualStrings("long", picker.selectedId(prefix).?);
    try std.testing.expectEqual(@as(usize, 0), picker.filteredItemCount(prefix ++ "zz"));
    try std.testing.expect(picker.selectedId(prefix ++ "zz") == null);
}

test "persistence in-place initialization preserves empty ownership" {
    var persistence: Persistence = undefined;
    Persistence.initInto(&persistence);
    defer persistence.deinit(std.testing.allocator);

    try std.testing.expect(persistence.v2_store == null);
    try std.testing.expect(persistence.v2 == null);
    try std.testing.expect(persistence.subagent_host == null);
    try std.testing.expect(!persistence.fast_mode_model_bound);
    try std.testing.expect(!persistence.session_picker.active);
    try std.testing.expect(persistence.session_picker_load.task == null);
    try std.testing.expect(!persistence.session_picker_cache.ready);
    try std.testing.expect(persistence.resume_handoff_intent == .none);
}

test "a switch's recorded input ids that no withdrawal took are freed with the persistence" {
    var persistence: Persistence = undefined;
    Persistence.initInto(&persistence);
    defer persistence.deinit(std.testing.allocator);
    try persistence.switch_recorded_input_ids.appendSlice(std.testing.allocator, &.{ 7, 8 });
    persistence.switch_recorded_session.keep("session-1");
}

test "a switch's session is kept once, from 1 to 255 bytes, and the first one stays" {
    var session: SwitchInputsSession = .{};
    session.keep("");
    try std.testing.expect(!session.kept());
    const longest: [255]u8 = @splat('a');
    const too_long: [256]u8 = @splat('b');
    session.keep(&too_long);
    try std.testing.expect(!session.kept());
    session.keep(&longest);
    try std.testing.expect(session.kept());
    try std.testing.expect(session.is(&longest));
    try std.testing.expect(!session.is(longest[0..254]));
    session.keep("another");
    try std.testing.expect(session.is(&longest));
    try std.testing.expect(!session.is("another"));
}

/// A saved session with `turns` turns in one compaction cycle, for the
/// Ctrl+O archive read tests.
const ArchiveReadTestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    /// On the heap, as `Persistence` keeps its store, so a test can hand it
    /// off as an agent's close does (`closeAgent`).
    store: *session_adapter.Store,
    session: *session_adapter.Session,
    session_closed: bool = false,
    store_handed_off: bool = false,
    model: [1]u8 = "m".*,

    fn init(self: *ArchiveReadTestHome, turns: usize) !void {
        const alloc = std.testing.allocator;
        self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .home = undefined, .store = undefined, .session = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try alloc.create(session_adapter.Store);
        errdefer alloc.destroy(self.store);
        self.store.* = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        self.session = try session_adapter.Session.create(alloc, self.store, "/w", .ask, .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        errdefer self.session.close();
        for (0..turns) |_| {
            try self.session.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("question") },
                .assistant = @constCast("answer"),
            } }, types.ConversationLanguage.default());
        }
    }

    /// The session closes, as an agent's close closes it first.
    fn closeSession(self: *ArchiveReadTestHome) void {
        if (self.session_closed) return;
        self.session.close();
        self.session_closed = true;
    }

    /// As an agent's close ends its persistence: the session closes, its
    /// tasks end or go to `handed_off`, then the store does.
    fn closeAgent(self: *ArchiveReadTestHome, read: *TranscriptArchiveRead) void {
        self.closeSession();
        read.deinit();
        self.handOffStore();
    }

    fn handOffStore(self: *ArchiveReadTestHome) void {
        self.store_handed_off = true;
        handed_off.takeStore(.{ .store = self.store, .alloc = std.testing.allocator });
    }

    fn deinit(self: *ArchiveReadTestHome) void {
        self.closeSession();
        // A failed test can leave a handed-off task running on the store.
        awaitHandedOffTasks(null);
        expectNoHandedOffTasksForTest();
        if (!self.store_handed_off) {
            self.store.deinit(std.testing.allocator);
            std.testing.allocator.destroy(self.store);
        }
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn start(self: *ArchiveReadTestHome, read: *TranscriptArchiveRead, generation: u64) !void {
        try read.start(try self.session.cycleReader(std.heap.c_allocator), .{ .back = 1, .start = null, .generation = generation });
    }
};

const test_task_timeout_ms: i64 = 5_000;

fn waitForArchiveRead(read: *TranscriptArchiveRead) !*TranscriptArchiveRead.Task {
    const deadline_ms = io_mod.awakeMilliTimestamp() + test_task_timeout_ms;
    while (true) {
        const seen = hand_off.tasksEnded();
        if (read.completed()) |task| return task;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return error.TestArchiveReadTimedOut;
        hand_off.waitForTaskEnd(seen, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

test "a finished Ctrl+O archive read at an older generation is dropped, and one at the current generation stays" {
    var home: ArchiveReadTestHome = undefined;
    try home.init(2);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();

    try home.start(&read, 4);
    const task = try waitForArchiveRead(&read);
    try std.testing.expectEqual(@as(?anyerror, null), task.failure);
    try std.testing.expectEqual(@as(usize, 2), task.turns.items.len);
    // Still the transcript's generation: it waits for its replay.
    try std.testing.expect(!read.dropIfStale(4));
    try std.testing.expect(read.busy());
    // A compaction, resume, drop, or clear since then: it goes.
    try std.testing.expect(read.dropIfStale(5));
    try std.testing.expect(!read.busy());
    try std.testing.expect(!read.dropIfStale(5));
}

test "cancelling a running Ctrl+O archive read stops it, and the next read finishes whole" {
    var home: ArchiveReadTestHome = undefined;
    try home.init(300);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();

    // Cancelled right after it starts, mostly while it still reads.
    try home.start(&read, 1);
    read.cancel();
    try std.testing.expect(!read.busy());
    try std.testing.expect(read.completed() == null);

    try home.start(&read, 1);
    const task = try waitForArchiveRead(&read);
    try std.testing.expectEqual(@as(?anyerror, null), task.failure);
    try std.testing.expectEqual(@as(usize, 300), task.turns.items.len);
    read.finish();
    try std.testing.expect(!read.busy());
}

/// Tests only: holds each archive read before it reads, while armed, until
/// the test lets it go or `hold_ms` passed, as a read that waits on the disk.
const ArchiveReadHold = struct {
    var armed: std.atomic.Value(bool) = .init(false);
    /// Holds the read inside its next append, before it writes the turn, as
    /// `armed` holds it before it reads.
    var armed_in_append: std.atomic.Value(bool) = .init(false);
    /// 1 while a held read is inside.
    var inside: std.atomic.Value(u32) = .init(0);
    /// 1 once the test let it go.
    var gate: std.atomic.Value(u32) = .init(0);
    const hold_ms: i64 = 3_000;

    fn arm() void {
        inside.store(0, .seq_cst);
        gate.store(0, .seq_cst);
        armed.store(true, .seq_cst);
    }

    fn armInAppend() void {
        inside.store(0, .seq_cst);
        gate.store(0, .seq_cst);
        armed_in_append.store(true, .seq_cst);
    }

    fn pauseInAppend() void {
        if (!armed_in_append.swap(false, .seq_cst)) return;
        hold();
    }

    fn pause() void {
        if (!armed.swap(false, .seq_cst)) return;
        hold();
    }

    fn hold() void {
        const io = io_mod.getIo();
        inside.store(1, .seq_cst);
        io.futexWake(u32, &inside.raw, std.math.maxInt(u32));
        const until = io_mod.awakeMilliTimestamp() + hold_ms;
        while (gate.load(.seq_cst) == 0) {
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) break;
            io.futexWaitTimeout(u32, &gate.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks at the gate again either way.
                error.Canceled => {},
            };
        }
        inside.store(0, .seq_cst);
    }

    fn waitInside() void {
        const io = io_mod.getIo();
        while (inside.load(.seq_cst) == 0) {
            io.futexWaitTimeout(u32, &inside.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }

    fn letGo() void {
        gate.store(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &gate.raw, std.math.maxInt(u32));
    }

    /// The reads that ended, held or not.
    var ended: std.atomic.Value(u32) = .init(0);

    fn noteEnded() void {
        _ = ended.fetchAdd(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &ended.raw, std.math.maxInt(u32));
    }

    /// Returns once `count` reads ended in all, or after 5 s.
    fn waitEnded(count: u32) !void {
        const io = io_mod.getIo();
        const until = io_mod.awakeMilliTimestamp() + 5_000;
        while (true) {
            const now = ended.load(.seq_cst);
            if (now >= count) return;
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) return error.TestArchiveReadNeverEnded;
            io.futexWaitTimeout(u32, &ended.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }
};

/// Tests only: holds the next picker listing, session open, pending input
/// restore, or title request that a test's provider holds, before it works,
/// while armed, until the test lets it go or `hold_ms` passed, so an agent's
/// close finds it still running.
const CloseTestHold = struct {
    var armed: std.atomic.Value(bool) = .init(false);
    /// 1 while a held task is inside.
    var inside: std.atomic.Value(u32) = .init(0);
    /// 1 once the test let it go.
    var gate: std.atomic.Value(u32) = .init(0);
    /// A bound for a test that fails before it lets the task go; each test lets it go itself.
    const hold_ms: i64 = 10_000;

    fn arm() void {
        inside.store(0, .seq_cst);
        gate.store(0, .seq_cst);
        armed.store(true, .seq_cst);
    }

    fn pause() void {
        if (!armed.swap(false, .seq_cst)) return;
        const io = io_mod.getIo();
        inside.store(1, .seq_cst);
        io.futexWake(u32, &inside.raw, std.math.maxInt(u32));
        const until = io_mod.awakeMilliTimestamp() + hold_ms;
        while (gate.load(.seq_cst) == 0) {
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) break;
            io.futexWaitTimeout(u32, &gate.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks at the gate again either way.
                error.Canceled => {},
            };
        }
        inside.store(0, .seq_cst);
    }

    fn waitInside() void {
        const io = io_mod.getIo();
        while (inside.load(.seq_cst) == 0) {
            io.futexWaitTimeout(u32, &inside.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }

    fn letGo() void {
        armed.store(false, .seq_cst);
        gate.store(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &gate.raw, std.math.maxInt(u32));
    }

    /// Lets the held task go once the input loop guard reported a wait after
    /// `seen`, or after `hold_ms`, for a test that joins the held task on the
    /// input loop on purpose.
    fn letGoOnceReported(seen: u32) void {
        defer letGo();
        const until = io_mod.awakeMilliTimestamp() + hold_ms;
        while (input_loop_guard.reportCountForTest() == seen and io_mod.awakeMilliTimestamp() < until) std.atomic.spinLoopHint();
    }

    const agent_stream_provider = @import("../agent/stream_provider.zig");

    /// A title provider whose request holds while armed, then fails.
    fn heldTitleStream(_: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        try request.admission.admit();
        pause();
        return error.Cancelled;
    }
};

test "a Ctrl+O archive read cancelled on the input loop returns while the read still runs, and its turns never reach the newer read" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();

    const ended_before = ArchiveReadHold.ended.load(.seq_cst);
    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    read.cancel();
    const still_reading = ArchiveReadHold.inside.load(.seq_cst) == 1;
    // A newer load starts beside the stopped read, which stays retired.
    home.start(&read, 2) catch |err| {
        input_loop_guard.leave();
        return err;
    };
    input_loop_guard.leave();
    try std.testing.expect(still_reading);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(read.retired_head != null);

    ArchiveReadHold.letGo();
    const task = try waitForArchiveRead(&read);
    try std.testing.expectEqual(@as(u64, 2), task.request.generation);
    try std.testing.expectEqual(@as(usize, 3), task.turns.items.len);
    read.finish();

    // Once the stopped read ended, the loop frees it without a wait the
    // guard reports.
    try ArchiveReadHold.waitEnded(ended_before + 2);
    input_loop_guard.enter();
    read.reapRetired();
    input_loop_guard.leave();
    try std.testing.expect(read.retired_head == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(read.completed() == null);
}

test "closing an agent while its Ctrl+O archive read runs returns at once, and the read and its store go once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const ended_before = ArchiveReadHold.ended.load(.seq_cst);
    const freed_before = handed_off_stores_freed.load(.seq_cst);

    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();

    // The close on the input loop: the guard counts no wait, and the read still runs.
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    home.closeAgent(&read);
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(u32, 1), ArchiveReadHold.inside.load(.seq_cst));
    try std.testing.expect(!read.busy());
    try std.testing.expect(read.retired_head == null);
    // The store the read reads through stays while the read runs.
    input_loop_guard.enter();
    reapHandedOffTasks();
    input_loop_guard.leave();
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));

    // Once the read ended, the loop frees it and its store, with no wait the guard counts.
    ArchiveReadHold.letGo();
    try ArchiveReadHold.waitEnded(ended_before + 1);
    input_loop_guard.enter();
    reapHandedOffTasks();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
    try std.testing.expect(handed_off.head == null);
}

test "the exit awaits a handed-off task until it ends, then frees it and its store" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const freed_before = handed_off_stores_freed.load(.seq_cst);
    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();
    home.closeAgent(&read);

    // Past its deadline, the exit leaves the task that still runs, and its store.
    awaitHandedOffTasks(io_mod.awakeMilliTimestamp());
    try std.testing.expect(handed_off.head != null);
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));
    // Within it, the exit returns once the task ended, with the task and its store freed.
    ArchiveReadHold.letGo();
    awaitHandedOffTasks(io_mod.awakeMilliTimestamp() + 10_000);
    try std.testing.expect(handed_off.head == null);
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
}

/// Test-only: marks each listed task that never ran as ended, so a check
/// that failed leaves no task for the cleanup's await to wait on.
fn endUnrunHandedOffTasks() void {
    const io = io_mod.getIo();
    handed_off.mutex.lockUncancelable(io);
    defer handed_off.mutex.unlock(io);
    var curr = handed_off.head;
    while (curr) |link| : (curr = link.next) {
        if (link.ops == &TranscriptArchiveRead.Task.hand_off_ops) {
            const task: *TranscriptArchiveRead.Task = @alignCast(@fieldParentPtr("hand_off", link));
            if (task.future == null) task.done.store(true, .release);
        } else if (link.ops == &SessionPickerOpen.Task.hand_off_ops) {
            const task: *SessionPickerOpen.Task = @alignCast(@fieldParentPtr("hand_off", link));
            if (task.future == null) task.done.store(true, .release);
        } else if (link.ops == &PendingInputRestore.Task.hand_off_ops) {
            const task: *PendingInputRestore.Task = @alignCast(@fieldParentPtr("hand_off", link));
            if (task.future == null) task.done.store(true, .release);
        }
    }
}

/// A Ctrl+O read that never runs, whose end the test sets, on `home`'s session.
fn unrunArchiveRead(home: *ArchiveReadTestHome) !*TranscriptArchiveRead.Task {
    const task = try TranscriptArchiveRead.Task.alloc.create(TranscriptArchiveRead.Task);
    errdefer TranscriptArchiveRead.Task.alloc.destroy(task);
    task.* = .{ .reader = try home.session.cycleReader(std.heap.c_allocator), .request = .{ .back = 1, .start = null, .generation = 1 }, .started_ns = 0, .cancel_requested = .init(true) };
    return task;
}

test "a handed-off store goes only after every handed-off task that reads through it ended" {
    var home: ArchiveReadTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const freed_before = handed_off_stores_freed.load(.seq_cst);
    // Two closed agents' reads on one store, such as a subagent's read through its instance's store.
    const first = try unrunArchiveRead(&home);
    const second = try unrunArchiveRead(&home);
    home.closeSession();
    handed_off.takeTask(&first.hand_off, home.store, &TranscriptArchiveRead.Task.hand_off_ops);
    handed_off.takeTask(&second.hand_off, home.store, &TranscriptArchiveRead.Task.hand_off_ops);
    defer endUnrunHandedOffTasks();
    home.handOffStore();
    try std.testing.expectEqual(@as(usize, 2), handed_off.reap());
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));

    // The task that carries the store ends first: the store moves to the other.
    const carrier, const other = if (first.hand_off.store_to_free != null) .{ first, second } else .{ second, first };
    try std.testing.expect(carrier.hand_off.store_to_free != null);
    carrier.done.store(true, .release);
    try std.testing.expectEqual(@as(usize, 1), handed_off.reap());
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));
    try std.testing.expect(other.hand_off.store_to_free != null);

    other.done.store(true, .release);
    try std.testing.expectEqual(@as(usize, 0), handed_off.reap());
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
}

test "a store handed off with no task that reads through it goes at once" {
    var home: ArchiveReadTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const freed_before = handed_off_stores_freed.load(.seq_cst);
    var read: TranscriptArchiveRead = .{};
    home.closeAgent(&read);
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
}

test "closing an agent whose picker open still runs hands the open off with its store, and the loop frees both once it ended" {
    var home: ArchiveReadTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const freed_before = handed_off_stores_freed.load(.seq_cst);
    // An open whose worker still runs, which the test ends by hand.
    const task = try SessionPickerOpen.Task.alloc.create(SessionPickerOpen.Task);
    errdefer SessionPickerOpen.Task.alloc.destroy(task);
    task.* = .{ .request = try .init("picked-session", "/w"), .store = home.store, .started_ns = 0 };
    var open: SessionPickerOpen = .{ .task = task };

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    home.closeSession();
    open.deinit();
    home.handOffStore();
    input_loop_guard.leave();
    defer endUnrunHandedOffTasks();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(open.task == null);
    try std.testing.expect(task.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handed_off.reap());
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));

    task.done.store(true, .release);
    input_loop_guard.enter();
    reapHandedOffTasks();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(handed_off.head == null);
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
}

test "closing an agent whose pending-input restore still runs hands it off with its store, and the loop frees both once it ended" {
    if (comptime !runtime_profile.host.durable_sessions) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const freed_before = handed_off_stores_freed.load(.seq_cst);
    // A restore whose worker still runs, and one a session change retired, which the test ends by hand.
    var tasks: [2]*PendingInputRestore.Task = undefined;
    for (&tasks) |*slot| {
        const task = try PendingInputRestore.alloc.create(PendingInputRestore.Task);
        task.* = .{ .session_id = try PendingInputRestore.alloc.dupe(u8, home.session.id()), .reader = home.session.pendingInputsReader() };
        slot.* = task;
    }
    var restore: PendingInputRestore = .{ .state = .{ .running = tasks[0] }, .retired_head = tasks[1] };

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    home.closeSession();
    restore.deinit();
    home.handOffStore();
    input_loop_guard.leave();
    defer endUnrunHandedOffTasks();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(restore.retired_head == null);
    for (tasks) |task| try std.testing.expect(task.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), handed_off.reap());
    try std.testing.expectEqual(freed_before, handed_off_stores_freed.load(.seq_cst));

    for (tasks) |task| task.done.store(true, .release);
    input_loop_guard.enter();
    reapHandedOffTasks();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(handed_off.head == null);
    try std.testing.expectEqual(freed_before + 1, handed_off_stores_freed.load(.seq_cst));
}

test "cancelling a Ctrl+O archive read while it appends turns reads none of them, with tracing on" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const ended_before = ArchiveReadHold.ended.load(.seq_cst);
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "full_transcript_cache");
    defer debug_trace.resetForTest();

    // Held inside its first append, before it writes the turn. A task of its
    // own lets it go, so nothing orders that write against the cancel below,
    // which TSan sees as a race if the cancel reads the turns.
    ArchiveReadHold.armInAppend();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();
    const io = io_mod.getIo();
    var letter = try io.concurrent(ArchiveReadHold.letGo, .{});
    input_loop_guard.enter();
    read.cancel();
    input_loop_guard.leave();
    letter.await(io);

    try ArchiveReadHold.waitEnded(ended_before + 1);
    read.reapRetired();
    try std.testing.expect(read.retired_head == null);
    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 20));
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "archive_read_dropped back=1 reason=cancelled\n") != null);
    try std.testing.expect(std.mem.find(u8, trace, "archive_read_retired_ended back=1 turns=") != null);
}

test "several retired Ctrl+O archive reads that ended are freed in one pass, with no wait the guard counts" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const ended_before = ArchiveReadHold.ended.load(.seq_cst);

    // The first read is held, so the start of the second leaves it retired.
    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();
    read.cancel();
    try home.start(&read, 2);
    read.cancel();
    try std.testing.expect(read.retired_head != null);
    try std.testing.expect(read.retired_head.?.next != null);

    ArchiveReadHold.letGo();
    try ArchiveReadHold.waitEnded(ended_before + 2);
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    read.reapRetired();
    input_loop_guard.leave();
    try std.testing.expect(read.retired_head == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "closing an agent whose retired Ctrl+O archive read already ended makes no listed wait" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const ended_before = ArchiveReadHold.ended.load(.seq_cst);

    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();
    read.cancel();
    ArchiveReadHold.letGo();
    try ArchiveReadHold.waitEnded(ended_before + 1);
    try std.testing.expect(read.retired_head != null);

    // The read had ended: its await is a finished wait, which the guard does not count.
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    read.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(read.retired_head == null);
}

test "a pending-input restore that a session change retired is freed on the input loop once it ended, with no wait the guard counts" {
    if (comptime builtin.single_threaded or host_target.is_wasm or !runtime_profile.host.durable_sessions) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var restore: PendingInputRestore = .{};
    defer restore.deinit();
    try restore.queue(home.session.id(), home.session.pendingInputsReader());
    try restore.startQueued();
    restore.abandonActive("session_changed");
    const task = restore.retired_head orelse return error.TestRestoreNotRetired;
    // A failed yield only looks again sooner.
    while (!task.done.load(.acquire)) std.Thread.yield() catch {};

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    restore.reapRetired();
    input_loop_guard.leave();
    try std.testing.expect(restore.retired_head == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "a cancelled Ctrl+O archive read with no newer read is never handed over once it ends" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: ArchiveReadTestHome = undefined;
    try home.init(3);
    defer home.deinit();
    var read: TranscriptArchiveRead = .{};
    defer read.deinit();
    defer ArchiveReadHold.letGo();
    const ended_before = ArchiveReadHold.ended.load(.seq_cst);

    ArchiveReadHold.arm();
    try home.start(&read, 1);
    ArchiveReadHold.waitInside();
    read.cancel();
    ArchiveReadHold.letGo();
    try ArchiveReadHold.waitEnded(ended_before + 1);

    try std.testing.expect(read.completed() == null);
    try std.testing.expect(read.retired_head == null);
    try std.testing.expect(!read.busy());
    try std.testing.expect(read.completed() == null);
}

test "Enter starts an open only when none is in flight, and queues one behind an abandoned open" {
    const Plan = SessionPickerOpen.EnterPlan;
    try std.testing.expectEqual(Plan.start, SessionPickerOpen.planEnter(false, false, false));
    // A second Enter does nothing (`SessionOpen.tla` OneOpen).
    try std.testing.expectEqual(Plan.ignore, SessionPickerOpen.planEnter(true, false, false));
    try std.testing.expectEqual(Plan.ignore, SessionPickerOpen.planEnter(true, true, true));
    // Never beside the abandoned open, which may still hold the session's
    // lock (`SessionOpen.tla` NoUseAfterFree, OneLockPerSession).
    try std.testing.expectEqual(Plan.queue, SessionPickerOpen.planEnter(true, true, false));
}

test "a finished open stage is dropped once abandoned, else fails, replays, or installs" {
    const Plan = SessionPickerOpen.DonePlan;
    // `SessionOpen.tla` NoHalfOpen: abandoned wins over every outcome.
    try std.testing.expectEqual(Plan.drop, SessionPickerOpen.planDone(true, .read, null, false));
    try std.testing.expectEqual(Plan.drop, SessionPickerOpen.planDone(true, .finalize, null, false));
    try std.testing.expectEqual(Plan.drop, SessionPickerOpen.planDone(true, .read, error.SessionBusy, false));
    try std.testing.expectEqual(Plan.fail, SessionPickerOpen.planDone(false, .read, error.SessionBusy, false));
    try std.testing.expectEqual(Plan.fail, SessionPickerOpen.planDone(false, .finalize, error.OutOfMemory, false));
    try std.testing.expectEqual(Plan.replay, SessionPickerOpen.planDone(false, .read, null, false));
    try std.testing.expectEqual(Plan.ask, SessionPickerOpen.planDone(false, .read, null, true));
    try std.testing.expectEqual(Plan.drop, SessionPickerOpen.planDone(true, .read, null, true));
    try std.testing.expectEqual(Plan.fail, SessionPickerOpen.planDone(false, .read, error.SessionBusy, true));
    try std.testing.expectEqual(Plan.install, SessionPickerOpen.planDone(false, .finalize, null, false));
}

/// A saved session with `turns` turns, closed so an open can take it.
const OpenTestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    id: []u8,
    model: [1]u8 = "m".*,

    fn init(self: *OpenTestHome, turns: usize) !void {
        const alloc = std.testing.allocator;
        self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .home = undefined, .store = undefined, .id = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        const session = try session_adapter.Session.create(alloc, &self.store, "/w", .app, .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        defer session.close();
        for (0..turns) |_| {
            try session.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("question") },
                .assistant = @constCast("answer"),
            } }, types.ConversationLanguage.default());
        }
        self.id = try alloc.dupe(u8, session.id());
    }

    fn deinit(self: *OpenTestHome) void {
        const alloc = std.testing.allocator;
        // A handed-off task can still read through the store: it ends first.
        awaitHandedOffTasks(null);
        expectNoHandedOffTasksForTest();
        alloc.free(self.id);
        self.store.deinit(alloc);
        alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn request(self: *OpenTestHome) !SessionPickerOpen.Request {
        return SessionPickerOpen.Request.init(self.id, "/w");
    }

    /// Whether another open of the session can take its writer lock now.
    fn lockFree(self: *OpenTestHome) !bool {
        const session = session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &self.store, .{ .id = self.id }, "/w", .app) catch |err| switch (err) {
            error.SessionBusy => return false,
            else => return err,
        };
        session.close();
        return true;
    }
};

fn waitForOpenStage(open: *SessionPickerOpen) !*SessionPickerOpen.Task {
    const deadline_ms = io_mod.awakeMilliTimestamp() + test_task_timeout_ms;
    while (true) {
        const seen = hand_off.tasksEnded();
        if (open.completed()) |task| return task;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return error.TestSessionOpenTimedOut;
        hand_off.waitForTaskEnd(seen, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

/// A replay that counts its finalize and its free.
const CountingReplay = struct {
    finalized: usize = 0,
    freed: usize = 0,

    fn finalize(state: *anyopaque) anyerror!void {
        const self: *CountingReplay = @ptrCast(@alignCast(state));
        self.finalized += 1;
    }

    fn free(state: *anyopaque) void {
        const self: *CountingReplay = @ptrCast(@alignCast(state));
        self.freed += 1;
    }

    fn replay(self: *CountingReplay) SessionPickerOpen.Replay {
        return .{ .state = self, .finalize_fn = finalize, .deinit_fn = free };
    }
};

test "an open reads the session off the calling thread, then the replay is finalized there too, and the install takes the session" {
    var home: OpenTestHome = undefined;
    try home.init(2);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    try std.testing.expectEqualStrings(home.id, open.openingId().?);
    // A second Enter while it runs opens nothing extra.
    try std.testing.expect(!try open.enter(&home.store, try home.request()));

    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.replay, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    try std.testing.expectEqual(@as(usize, 2), read.cycle.items.len);
    try std.testing.expect(read.resumed != null and read.ran_only_here);
    // The read holds the session open: no other open can take it.
    try std.testing.expect(!try home.lockFree());

    var counting: CountingReplay = .{};
    const replaying = open.beginReplay();
    replaying.replay = counting.replay();
    try std.testing.expect(open.completed() == null);
    try open.startFinalize();
    const finalized = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.install, SessionPickerOpen.planDone(finalized.abandoned, finalized.stage, finalized.failure, finalized.other_folder != null));
    try std.testing.expectEqual(@as(usize, 1), counting.finalized);

    const session = finalized.takeSession();
    try open.finish();
    try std.testing.expectEqual(@as(usize, 1), counting.freed);
    try std.testing.expect(open.openingId() == null and !open.busy());
    session.close();
    try std.testing.expect(try home.lockFree());
}

/// Makes the test session work in `folder`, as a resume there does.
fn moveOpenTestSession(home: *OpenTestHome, folder: []const u8) !void {
    const session = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, folder, .app);
    session.close();
}

fn expectOpenTestFolder(home: *OpenTestHome, folder: []const u8) !void {
    const saved = (try session_adapter.sessionFolder(&home.store, std.testing.allocator, home.id)).?;
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings(folder, saved);
}

test "an open of a session that works in another folder asks first, holds nothing while it asks, and opens here only when chosen (D112)" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    // The session works in the test's home folder, which exists; the app works in /w.
    try moveOpenTestSession(&home, home.home);
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.ask, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    try std.testing.expectEqualStrings(home.home, read.other_folder.?);
    try std.testing.expect(read.session == null);
    try open.ask();
    try std.testing.expectEqualStrings(home.home, open.asking().?.folder);
    try std.testing.expect(open.openingId() == null and open.busy());
    // While the person chooses, no lock is held and the session stays where it works.
    try std.testing.expect(!home.store.sessionBusy(home.id));
    try expectOpenTestFolder(&home, home.home);

    try open.answerHere(&home.store);
    try std.testing.expect(open.asking() == null);
    const here = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.replay, SessionPickerOpen.planDone(here.abandoned, here.stage, here.failure, here.other_folder != null));
    try std.testing.expectEqual(@as(usize, 1), here.notices.items.len);
    const moved = try std.testing.allocator.print("this session worked in {s} · it now works in /w", .{home.home});
    defer std.testing.allocator.free(moved);
    try std.testing.expectEqualStrings(moved, here.notices.items[0]);
    try expectOpenTestFolder(&home, "/w");
}

test "Esc on the folder question goes back with nothing open, and a closer drops the question" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    try moveOpenTestSession(&home, home.home);
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    try open.ask();
    open.dropQuestion("escape");
    try std.testing.expect(!open.busy());
    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    try open.ask();
    open.cancel("picker_closed");
    try std.testing.expect(!open.busy());
    try expectOpenTestFolder(&home, home.home);
}

test "an open of a session whose folder is gone opens here and says so, without a question" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    // The session works in /w, which does not exist; the app works in the test's home folder.
    try std.testing.expect(try open.enter(&home.store, try SessionPickerOpen.Request.init(home.id, home.home)));
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.replay, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    const gone = try std.testing.allocator.print("/w no longer exists · this session now works in {s}", .{home.home});
    defer std.testing.allocator.free(gone);
    try std.testing.expectEqual(@as(usize, 1), read.notices.items.len);
    try std.testing.expectEqualStrings(gone, read.notices.items[0]);
}

test "an open of a session another fx holds in another folder says it is busy, not where it works" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const holder = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, home.home, .app);
    defer holder.close();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.fail, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    try std.testing.expectEqual(error.SessionBusy, read.failure.?);
    try std.testing.expect(read.other_folder == null);
}

test "a fork open of a session another fx holds opens a fork of it, and the holder keeps the session" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const holder = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, "/w", .app);
    defer holder.close();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    var request = try home.request();
    request.fork = true;
    try std.testing.expect(try open.enter(&home.store, request));
    // The row that shows the open is the session the person chose.
    try std.testing.expectEqualStrings(home.id, open.openingId().?);
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.replay, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    const fork_id = try std.testing.allocator.dupe(u8, read.forked_id.?);
    defer std.testing.allocator.free(fork_id);
    try std.testing.expect(!std.mem.eql(u8, home.id, fork_id));
    try std.testing.expectEqualStrings(fork_id, read.session.?.id());
    try std.testing.expectEqual(@as(usize, 1), read.cycle.items.len);
    try std.testing.expect(home.store.sessionBusy(fork_id));
    try std.testing.expect(!try home.lockFree());
    // Freeing the open gives the fork's lock back; the holder keeps its own.
    try open.finish();
    try std.testing.expect(!home.store.sessionBusy(fork_id));
    try std.testing.expect(!try home.lockFree());
}

test "a fork open of a session another fx holds in another folder asks about the fork, which works there" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    try moveOpenTestSession(&home, home.home);
    const holder = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, home.home, .app);
    defer holder.close();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    var request = try home.request();
    request.fork = true;
    try std.testing.expect(try open.enter(&home.store, request));
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.ask, SessionPickerOpen.planDone(read.abandoned, read.stage, read.failure, read.other_folder != null));
    try std.testing.expectEqualStrings(home.home, read.other_folder.?);
    const fork_id = try std.testing.allocator.dupe(u8, read.forked_id.?);
    defer std.testing.allocator.free(fork_id);
    try open.ask();
    const question = open.asking().?;
    try std.testing.expectEqualStrings(fork_id, question.request.session_id);
    try std.testing.expect(!question.request.fork);
    // The question holds nothing: no lock on the fork, and the holder keeps the session.
    try std.testing.expect(!home.store.sessionBusy(fork_id));
    try std.testing.expect(!try home.lockFree());
}

test "Esc during the replay frees the open at once and gives the session's lock back" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    var counting: CountingReplay = .{};
    open.beginReplay().replay = counting.replay();
    open.cancel("test");
    try std.testing.expect(!open.busy());
    try std.testing.expectEqual(@as(usize, 1), counting.freed);
    try std.testing.expectEqual(@as(usize, 0), counting.finalized);
    try std.testing.expect(try home.lockFree());
}

test "Esc while the worker runs leaves its result to the poll, and an Enter meanwhile waits for that result to be freed" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    open.cancel("test");
    // Abandoned: the row no longer shows it as opening.
    try std.testing.expect(open.openingId() == null and open.busy());
    try std.testing.expect(try open.enter(&home.store, try home.request()));
    try std.testing.expectEqualStrings(home.id, open.openingId().?);

    const abandoned = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.drop, SessionPickerOpen.planDone(abandoned.abandoned, abandoned.stage, abandoned.failure, abandoned.other_folder != null));
    try open.finish();
    // The queued open starts only now, and reads the session whole.
    const read = try waitForOpenStage(&open);
    try std.testing.expectEqual(@as(?anyerror, null), read.failure);
    try std.testing.expect(!read.abandoned);
    try open.finish();
    try std.testing.expect(try home.lockFree());
}

test "an open of a session that is gone fails with its reason and holds nothing" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try SessionPickerOpen.Request.init("missing", "/w")));
    const task = try waitForOpenStage(&open);
    try std.testing.expect(task.failure != null);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.fail, SessionPickerOpen.planDone(task.abandoned, task.stage, task.failure, task.other_folder != null));
    try std.testing.expect(task.session == null);
    try open.finish();
    try std.testing.expect(!open.busy());
}

/// Copies the first "plain" session of `tests/fixtures/v1-sessions` into the
/// home's `~/.fx/sessions`, unconverted, with a symlink in its `terminal/`
/// folder that a conversion leaves out and tells about. Caller owns the id.
fn addV1SessionWithLeftOutFile(home: *OpenTestHome) ![]u8 {
    return addV1SessionLeavingOut(home, "badlink");
}

/// As `addV1SessionWithLeftOutFile`, with the symlink named `link_name`.
fn addV1SessionLeavingOut(home: *OpenTestHome, link_name: []const u8) ![]u8 {
    const io = io_mod.getIo();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixtures_path = try std.Io.Dir.path.join(a, &.{ @import("test_paths").source_root, "..", "tests", "fixtures", "v1-sessions" });
    var fixtures = try std.Io.Dir.cwd().openDir(io, fixtures_path, .{});
    defer fixtures.close(io);
    const manifest = try fixtures.readFileAlloc(io, "manifest.json", a, .limited(1 << 16));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, manifest, .{});
    const id = parsed.object.get("kinds").?.object.get("plain").?.array.items[0].string;

    var source = try fixtures.openDir(io, try std.Io.Dir.path.join(a, &.{ "plain", "sessions", id }), .{ .iterate = true });
    defer source.close(io);
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home.tmp.dir, ".fx");
    defer fx_dir.close();
    var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, "sessions");
    defer sessions.close();
    var target = try io_mod.openOrCreateVerifiedPrivateDir(&sessions, id);
    defer target.close();
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => try target.dir.createDir(io, entry.path, .fromMode(0o700)),
        .file => try target.dir.writeFile(io, .{
            .sub_path = entry.path,
            .data = try source.readFileAlloc(io, entry.path, a, .limited(1 << 24)),
            .flags = .{ .permissions = .fromMode(0o600) },
        }),
        else => return error.UnexpectedFixtureEntry,
    };
    target.dir.createDir(io, "terminal", .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try target.dir.symLink(io, "/etc/hosts", try std.Io.Dir.path.join(a, &.{ "terminal", link_name }), .{});
    return std.testing.allocator.dupe(u8, id);
}

test "a converting open keeps what it left out for the install, and never tells the store's hook, which writes to the screen the UI thread draws" {
    var home: OpenTestHome = undefined;
    try home.init(0);
    defer home.deinit();
    const id = try addV1SessionWithLeftOutFile(&home);
    defer std.testing.allocator.free(id);
    var hooked = std.atomic.Value(usize).init(0);
    home.store.notice = .{ .context = &hooked, .emit = struct {
        fn emit(context: ?*anyopaque, text: []const u8) void {
            _ = text;
            const count: *std.atomic.Value(usize) = @ptrCast(@alignCast(context.?));
            _ = count.fetchAdd(1, .seq_cst);
        }
    }.emit };
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try SessionPickerOpen.Request.init(id, "/w")));
    const task = try waitForOpenStage(&open);
    try std.testing.expectEqual(@as(?anyerror, null), task.failure);
    try std.testing.expectEqual(@as(usize, 0), hooked.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), task.notices.items.len);
    try std.testing.expect(std.mem.find(u8, task.notices.items[0], "converted without terminal/badlink") != null);

    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(std.testing.allocator);
    task.showNotices(.{
        .context = &shown,
        .emit = struct {
            fn emit(context: ?*anyopaque, text: []const u8) void {
                const out: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
                // A line lost here fails the check that follows.
                out.appendSlice(std.testing.allocator, text) catch {};
            }
        }.emit,
    });
    try std.testing.expect(std.mem.find(u8, shown.items, "converted without terminal/badlink") != null);
    try std.testing.expectEqual(@as(usize, 0), task.notices.items.len);
    try open.finish();
}

test "a left-out file whose name holds escape bytes is kept as terminal-safe text" {
    var home: OpenTestHome = undefined;
    try home.init(0);
    defer home.deinit();
    const id = try addV1SessionLeavingOut(&home, "bad\x1b[31m\x1b]0;owned\x07link");
    defer std.testing.allocator.free(id);
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try SessionPickerOpen.Request.init(id, "/w")));
    const task = try waitForOpenStage(&open);
    try std.testing.expectEqual(@as(?anyerror, null), task.failure);
    try std.testing.expectEqual(@as(usize, 1), task.notices.items.len);
    const line = task.notices.items[0];
    try std.testing.expect(std.mem.findScalar(u8, line, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, line, 0x07) == null);
    try std.testing.expect(std.mem.find(u8, line, "converted without terminal/bad") != null);
    try open.finish();
}

test "a theme change waits while the UI replays or the worker finalizes an open, even an abandoned one" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();
    try std.testing.expect(!open.holdsTheme());

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    // The read touches no theme.
    try std.testing.expect(!open.holdsTheme());
    _ = try waitForOpenStage(&open);
    try std.testing.expect(!open.holdsTheme());

    const HeldReplay = struct {
        release: std.Io.Event = .unset,

        fn finalize(state: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(state));
            self.release.waitUncancelable(io_mod.getIo());
        }

        fn free(_: *anyopaque) void {}
    };
    var held: HeldReplay = .{};
    defer held.release.set(io_mod.getIo());
    open.beginReplay().replay = .{ .state = &held, .finalize_fn = HeldReplay.finalize, .deinit_fn = HeldReplay.free };
    try std.testing.expect(open.holdsTheme());
    try open.startFinalize();
    try std.testing.expect(open.holdsTheme());
    // Esc gives the finalize up, but its worker still reads the theme
    // until it ends and the poll frees it.
    open.cancel("test");
    try std.testing.expect(open.holdsTheme());
    held.release.set(io_mod.getIo());
    _ = try waitForOpenStage(&open);
    // Its worker ended, and it never installs: the theme is free before any
    // poll, which an open on a hidden instance never gets.
    try std.testing.expect(!open.holdsTheme());
    try open.finish();
    try std.testing.expect(!open.holdsTheme());
}

test "the theme hold ends on every path: an abandoned read at once, a failed finalize at its poll, and teardown" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    open.cancel("test");
    try std.testing.expect(!open.holdsTheme());
    if (open.task != null) {
        _ = try waitForOpenStage(&open);
        try open.finish();
    }

    const FailingReplay = struct {
        fn finalize(_: *anyopaque) anyerror!void {
            return error.TestFinalizeFailed;
        }

        fn free(_: *anyopaque) void {}
    };
    var state: u8 = 0;
    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    open.beginReplay().replay = .{ .state = &state, .finalize_fn = FailingReplay.finalize, .deinit_fn = FailingReplay.free };
    try open.startFinalize();
    const failed = try waitForOpenStage(&open);
    try std.testing.expectEqual(SessionPickerOpen.DonePlan.fail, SessionPickerOpen.planDone(failed.abandoned, failed.stage, failed.failure, failed.other_folder != null));
    // The poll that shows the failure frees it, and the hold with it.
    try std.testing.expect(open.holdsTheme());
    try open.finish();
    try std.testing.expect(!open.holdsTheme());

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    var counting: CountingReplay = .{};
    open.beginReplay().replay = counting.replay();
    try std.testing.expect(open.holdsTheme());
    open.deinit();
    try std.testing.expect(!open.holdsTheme());
}

test "a closed agent's finalize that still runs holds the theme from the handed-off tasks until it ends" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    const HeldFinalize = struct {
        released: std.atomic.Value(u32) = .init(0),

        fn finalize(state: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(state));
            while (self.released.load(.acquire) == 0) io_mod.getIo().futexWaitUncancelable(u32, &self.released.raw, 0);
        }

        fn release(self: *@This()) void {
            self.released.store(1, .release);
            io_mod.getIo().futexWake(u32, &self.released.raw, 1);
        }

        fn free(_: *anyopaque) void {}
    };
    var held: HeldFinalize = .{};
    // The finalize goes on every path, so the listed task ends before the test does.
    defer {
        held.release();
        awaitHandedOffTasks(null);
    }

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    _ = try waitForOpenStage(&open);
    open.beginReplay().replay = .{ .state = &held, .finalize_fn = HeldFinalize.finalize, .deinit_fn = HeldFinalize.free };
    try open.startFinalize();
    const task = open.task.?;
    try std.testing.expect(!handedOffHoldsTheme());

    // As `Persistence.deinit` does when an agent closes.
    open.deinit();
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());
    try std.testing.expect(handedOffHoldsTheme());

    var seen = hand_off.tasksEnded();
    // Another task's end, or a spurious wake, can end a wait before this
    // task's end, so the test waits again until the task is done.
    hand_off.noteTaskEnded();
    held.release();
    const task_end_timeout_ms: i64 = 10_000;
    const deadline_ms = io_mod.awakeMilliTimestamp() + task_end_timeout_ms;
    while (!task.done.load(.acquire)) {
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return error.TestHandedOffTaskDidNotEnd;
        hand_off.waitForTaskEnd(seen, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
        seen = hand_off.tasksEnded();
    }
    // Its worker ended: the theme is free before the loop frees the task.
    try std.testing.expect(!handedOffHoldsTheme());
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "a closed agent's read that still runs holds no theme" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();
    defer {
        CloseTestHold.letGo();
        awaitHandedOffTasks(null);
    }

    CloseTestHold.arm();
    try std.testing.expect(try open.enter(&home.store, try home.request()));
    CloseTestHold.waitInside();
    open.deinit();
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());
    try std.testing.expect(!handedOffHoldsTheme());
}

test "a listing's first part shows from the cache but is never fresh, and the whole listing replaces it" {
    const alloc = std.heap.c_allocator;
    var cache: SessionPickerCatalogCache = .{};
    defer cache.deinit();
    var part: session_catalog_cache.ActionableSessionCatalog = .{};
    try part.summaries.append(alloc, .{
        .id = try alloc.dupe(u8, "v2"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = types.ConversationLanguage.default(),
        .history_len = 1,
    });
    try cache.installFirstPart(&part, null, null);
    try std.testing.expect(cache.matches(null));
    // A reopen shows these rows and lists again for v1's.
    try std.testing.expect(!cache.isFresh());

    var whole: session_catalog_cache.ActionableSessionCatalog = .{};
    for ([_][]const u8{ "v1", "v2" }) |id| {
        try whole.summaries.append(alloc, .{
            .id = try alloc.dupe(u8, id),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 1,
        });
    }
    try cache.install(&whole, null);
    try std.testing.expect(cache.isFresh());
    try std.testing.expectEqual(@as(usize, 2), cache.catalog.summaries.items.len);
}

test "a session's close frees its draft saver, its folder, and its lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "session", std.Io.File.Permissions.fromMode(0o700));
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const folder = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "session" });
    defer std.testing.allocator.free(folder);

    var persistence: Persistence = .{};
    defer awaitHandedOffTasks(null);
    persistence.draft.alloc = std.testing.allocator;
    try persistence.draft.rebind(1, .{ .folder = folder, .kind = .saved_session }, 64, 0);
    persistence.deinit(std.testing.allocator);
}

test "a person's choice in a session replaces the launch's for it, and leaves the others" {
    const alloc = std.testing.allocator;
    var persistence: Persistence = .{};
    defer persistence.deinit(alloc);
    persistence.process_provider_override = .gateway;
    persistence.process_model_override = try alloc.dupe(u8, "flag/model");
    persistence.process_effort_override = .literal("low");
    persistence.process_fast_override = true;
    persistence.process_ultrafast_override = false;
    persistence.launch_pair_choice = .{ .provider = .gateway, .model = try alloc.dupe(u8, "flag/model") };
    persistence.launch_choices = .{
        .pair = .{ .provider = .gateway, .model = try alloc.dupe(u8, "flag/model") },
        .pair_model_flagged = true,
        .effort = .literal("low"),
        .fast_mode = true,
        .ultrafast_mode = false,
    };
    persistence.launch_effort_choice = .literal("low");

    // `/model` or `/provider`: the pair, which no late catalog brings back.
    persistence.personChose(alloc, .pair);
    try std.testing.expect(persistence.launch_pair_choice == null and persistence.launch_choices.pair == null);
    try std.testing.expect(!persistence.launch_choices.pair_model_flagged);
    try std.testing.expect(persistence.process_model_override == null and persistence.process_provider_override == null);
    try std.testing.expect(persistence.chose_pair);
    try std.testing.expectEqual(@as(?bool, true), persistence.launch_choices.fast_mode);
    try std.testing.expectEqual(@as(?bool, true), persistence.process_fast_override);

    persistence.personChose(alloc, .fast_mode);
    try std.testing.expect(persistence.launch_choices.fast_mode == null and persistence.process_fast_override == null);
    try std.testing.expectEqual(@as(?bool, false), persistence.launch_choices.ultrafast_mode);

    persistence.personChose(alloc, .ultrafast_mode);
    try std.testing.expect(persistence.launch_choices.ultrafast_mode == null and persistence.process_ultrafast_override == null);
    try std.testing.expect(persistence.launch_choices.effort != null);

    persistence.personChose(alloc, .effort);
    try std.testing.expect(persistence.launch_choices.effort == null and persistence.launch_effort_choice == null);
    try std.testing.expect(persistence.process_effort_override == null);
    try std.testing.expect(!persistence.launch_choices.any());
}

test "Esc on an open whose read finished before the tick took it frees it on the input loop as a finished wait" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();

    try std.testing.expect(try open.enter(&home.store, try home.request()));
    const task = open.task.?;
    var spins: u64 = 0;
    while (!task.done.load(.acquire) and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
    try std.testing.expect(task.done.load(.acquire));

    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    open.cancel("escape");
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(open.task == null);
}

test "an agent's close leaves a fork copy still running, so the input loop never waits for it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var hold: turn_capture.TestHold = .{};
    try hold.begin();
    // The hold goes before the left copies are awaited, on every path.
    defer {
        hold.release();
        turn_capture.finishLeftForkCopies();
    }
    var persistence: Persistence = undefined;
    Persistence.initInto(&persistence);
    const copy = try turn_capture.ForkCopy.startEmptyForTest();
    persistence.fork_copies.append(std.testing.allocator, copy) catch |err| {
        copy.leave();
        persistence.deinit(std.testing.allocator);
        return err;
    };

    // A closed agent's state is freed on the input loop (`freeInContext`).
    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    persistence.deinit(std.testing.allocator);
    const after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, after);
}

test "a pending input restore that a session switch retired is freed on the input loop as a finished wait" {
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const session = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, "/w", .app);
    const reader = session.pendingInputsReader();
    session.close();
    var restore: PendingInputRestore = .{};
    defer restore.deinit();

    try restore.queue(home.id, reader);
    try restore.startQueued();
    restore.abandonActive("session_switch");
    const retired = restore.retired_head orelse return error.SkipZigTest;
    var spins: u64 = 0;
    while (!retired.done.load(.acquire) and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
    try std.testing.expect(retired.done.load(.acquire));

    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    const taken = restore.takeCompleted();
    input_loop_guard.leave();
    try std.testing.expect(taken == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(restore.retired_head == null);
}

test "closing an agent while its session open runs returns at once, and the open goes once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var open: SessionPickerOpen = .{};
    defer open.deinit();
    defer CloseTestHold.letGo();

    CloseTestHold.arm();
    try std.testing.expect(try open.enter(&home.store, try home.request()));
    CloseTestHold.waitInside();

    // As `Persistence.deinit` does when an agent closes: the close hands the
    // running open off and returns while it is still held.
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    open.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(open.task == null);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "closing an agent while its pending input restore runs returns at once, and the restore goes once it ended" {
    if (comptime !runtime_profile.host.durable_sessions or builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const session = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, "/w", .app);
    const reader = session.pendingInputsReader();
    session.close();
    var restore: PendingInputRestore = .{};
    defer restore.deinit();
    defer CloseTestHold.letGo();

    CloseTestHold.arm();
    try restore.queue(home.id, reader);
    try restore.startQueued();
    CloseTestHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    restore.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "closing an agent while a pending input restore that a session switch retired still runs returns at once, and the restore goes once it ended" {
    if (comptime !runtime_profile.host.durable_sessions or builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    const session = try session_adapter.Session.resumeSessionWithoutWaiting(std.heap.c_allocator, &home.store, .{ .id = home.id }, "/w", .app);
    const reader = session.pendingInputsReader();
    session.close();
    var restore: PendingInputRestore = .{};
    defer restore.deinit();
    defer CloseTestHold.letGo();

    CloseTestHold.arm();
    try restore.queue(home.id, reader);
    try restore.startQueued();
    CloseTestHold.waitInside();
    restore.abandonActive("session_switch");
    try std.testing.expect(restore.retired_head != null);

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    restore.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(restore.retired_head == null);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

fn startHeldPickerListing(load: *SessionPickerLoad, home: *OpenTestHome) !void {
    const request = try SessionPickerLoad.PageRequest.init(load.allocateGeneration(), null);
    try load.start(.{ .store = &home.store, .workspace_root = "/w" }, request);
}

test "closing an agent while its picker listing runs returns at once, and the listing goes once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var load: SessionPickerLoad = .{};
    defer load.deinit();
    defer CloseTestHold.letGo();

    CloseTestHold.arm();
    try startHeldPickerListing(&load, &home);
    CloseTestHold.waitInside();

    // As `Persistence.deinit` does when an agent closes: the close hands the
    // running listing off with its store and returns while it is still held.
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    load.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(load.task == null);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "joining a picker listing on the input loop is reported while it runs, and not once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const io = io_mod.getIo();
    var home: OpenTestHome = undefined;
    try home.init(1);
    defer home.deinit();
    var load: SessionPickerLoad = .{};
    defer load.deinit();
    defer CloseTestHold.letGo();

    CloseTestHold.arm();
    try startHeldPickerListing(&load, &home);
    CloseTestHold.waitInside();
    const running = load.task.?;
    load.task = null;
    const reports = input_loop_guard.reportCountForTest();
    var letter = try io.concurrent(CloseTestHold.letGoOnceReported, .{reports});
    input_loop_guard.enter();
    running.deinit();
    input_loop_guard.leave();
    letter.await(io);
    try std.testing.expectEqual(reports + 1, input_loop_guard.reportCountForTest());

    try startHeldPickerListing(&load, &home);
    const ended = load.takeCompleted() orelse ended: {
        var spins: u64 = 0;
        while (!load.task.?.done.load(.acquire) and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
        break :ended load.takeCompleted() orelse return error.TestPickerListingNeverEnded;
    };
    input_loop_guard.enter();
    ended.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports + 1, input_loop_guard.reportCountForTest());
}

test "ending Persistence on the input loop while a draft open task still runs hands it off without awaiting" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const folder = try std.Io.Dir.path.join(alloc, &.{ root, "drafts", "workspace" });
    defer alloc.free(folder);

    CloseTestHold.arm();
    draft_saver.test_before_run = CloseTestHold.pause;
    defer {
        draft_saver.test_before_run = null;
        CloseTestHold.letGo();
        awaitHandedOffTasks(null);
    }

    var persistence: Persistence = undefined;
    persistence.initInto();
    persistence.draft = .{ .alloc = alloc };
    try persistence.draft.rebind(1, .{ .folder = folder, .kind = .new_session }, 64 * 1024, 1_000);
    CloseTestHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    // If `deinit` blocks on the input loop, release the hold once the guard
    // reports so the failing test finishes instead of deadlocking.
    var release_if_reported = try io.concurrent(CloseTestHold.letGoOnceReported, .{reports});
    defer release_if_reported.cancel(io);
    input_loop_guard.enter();
    persistence.deinit(alloc);
    input_loop_guard.leave();

    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());
    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "a handed-off draft save task keeps draft.lock until it ends so another window cannot collide (RULES D2)" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    // 1. .new_session: self.lock transfers to task.lock so another window gets LockBusy while the
    //    handed-off save runs, and sees the finished draft once reaped.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "home", .default_dir);
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const folder = try std.Io.Dir.path.join(alloc, &.{ root, "home", ".fx", "drafts", "workspace" });
        defer alloc.free(folder);
        const place: draft_saver.Place = .{ .folder = folder, .kind = .new_session };

        var persistence: Persistence = undefined;
        persistence.initInto();
        persistence.draft = .{ .alloc = alloc };
        try persistence.draft.rebind(1, place, 64 * 1024, 1_000);
        _ = persistence.draft.settleForExit();
        try std.testing.expect(persistence.draft.ready);

        // First save creates the folder and acquires draft.lock.
        persistence.draft.note(1, "v1", &.{}, &.{}, 1_100);
        persistence.draft.startSave("v1", &.{}, &.{}, 64 * 1024, 1_100 + draft_saver.quiet_ms);
        _ = persistence.draft.settleForExit();

        CloseTestHold.arm();
        draft_saver.test_before_run = CloseTestHold.pause;
        defer {
            draft_saver.test_before_run = null;
            CloseTestHold.letGo();
            awaitHandedOffTasks(null);
        }

        persistence.draft.note(2, "stale from closed", &.{}, &.{}, 2_000);
        persistence.draft.startSave("stale from closed", &.{}, &.{}, 64 * 1024, 2_000 + draft_saver.quiet_ms);
        CloseTestHold.waitInside();

        const reports = input_loop_guard.reportCountForTest();
        var release_if_reported = try io.concurrent(CloseTestHold.letGoOnceReported, .{reports});
        defer release_if_reported.cancel(io);
        input_loop_guard.enter();
        persistence.deinit(alloc);
        input_loop_guard.leave();

        try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
        try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

        draft_saver.test_before_run = null;
        var other: draft_saver.DraftSaver = .{ .alloc = alloc };
        defer other.deinit();
        try other.rebind(1, place, 64 * 1024, 3_000);
        _ = other.settleForExit();
        try std.testing.expect(!other.ready);

        CloseTestHold.letGo();
        awaitHandedOffTasks(null);
        try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());

        var after: draft_saver.DraftSaver = .{ .alloc = alloc };
        defer after.deinit();
        try after.rebind(1, place, 64 * 1024, 4_000);
        const settled = after.settleForExit() orelse return error.TestUnexpectedResult;
        try std.testing.expect(after.ready);
        try std.testing.expectEqualStrings("stale from closed", settled.text);
    }

    // 2. .saved_session: draft.lock is scoped to active disk I/O with a bounded worker wait, so a
    //    resuming window waits for an in-flight handed-off .save instead of colliding or giving up.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "session", std.Io.File.Permissions.fromMode(0o700));
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const folder = try std.Io.Dir.path.join(alloc, &.{ root, "session" });
        defer alloc.free(folder);
        const place: draft_saver.Place = .{ .folder = folder, .kind = .saved_session };

        var persistence: Persistence = undefined;
        persistence.initInto();
        persistence.draft = .{ .alloc = alloc };
        try persistence.draft.rebind(1, place, 64 * 1024, 1_000);
        _ = persistence.draft.settleForExit();
        try std.testing.expect(persistence.draft.ready);
        try std.testing.expect(persistence.draft.lock == null);

        CloseTestHold.arm();
        draft_saver.test_before_store = CloseTestHold.pause;
        defer {
            draft_saver.test_before_store = null;
            CloseTestHold.letGo();
            awaitHandedOffTasks(null);
        }

        persistence.draft.note(1, "stale from closed", &.{}, &.{}, 2_000);
        persistence.draft.startSave("stale from closed", &.{}, &.{}, 64 * 1024, 2_000 + draft_saver.quiet_ms);
        CloseTestHold.waitInside();

        const reports = input_loop_guard.reportCountForTest();
        var release_if_reported = try io.concurrent(CloseTestHold.letGoOnceReported, .{reports});
        defer release_if_reported.cancel(io);
        input_loop_guard.enter();
        persistence.deinit(alloc);
        input_loop_guard.leave();
        try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
        try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

        // Start a resuming window while the handed-off .save still holds draft.lock: its open task
        // waits on its worker thread (never fails with LockBusy) until the write completes.
        draft_saver.test_before_store = null;
        var resumed: draft_saver.DraftSaver = .{ .alloc = alloc };
        defer resumed.deinit();
        try resumed.rebind(1, place, 64 * 1024, 3_000);

        CloseTestHold.letGo();
        while (resumed.busy()) {
            resumed.collect();
            std.atomic.spinLoopHint();
        }
        try std.testing.expect(resumed.ready);
        const kept = resumed.takeOffered() orelse return error.TestUnexpectedResult;
        defer kept.deinit(alloc);
        try std.testing.expectEqualStrings("stale from closed", kept.text);

        // Even before reapHandedOffTasks, the resumed window saves new work without overwrite.
        resumed.flushForExitBefore("new window draft", &.{}, &.{}, 64 * 1024, 4_000, null);
        awaitHandedOffTasks(null);
        try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());

        var verify: draft_saver.DraftSaver = .{ .alloc = alloc };
        defer verify.deinit();
        try verify.rebind(1, place, 64 * 1024, 5_000);
        const after = verify.settleForExit() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("new window draft", after.text);
    }
}

test "resuming a saved session right after /close before reap restores the draft and saves later drafts (RULES H1, RULES D9)" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "session", std.Io.File.Permissions.fromMode(0o700));
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const folder = try std.Io.Dir.path.join(alloc, &.{ root, "session" });
    defer alloc.free(folder);
    const place: draft_saver.Place = .{ .folder = folder, .kind = .saved_session };

    var persistence: Persistence = undefined;
    persistence.initInto();
    persistence.draft = .{ .alloc = alloc };
    try persistence.draft.rebind(1, place, 64 * 1024, 1_000);
    _ = persistence.draft.settleForExit();
    try std.testing.expect(persistence.draft.ready);

    CloseTestHold.arm();
    draft_saver.test_before_run = CloseTestHold.pause;
    defer {
        draft_saver.test_before_run = null;
        CloseTestHold.letGo();
        awaitHandedOffTasks(null);
    }

    const ended_before = hand_off.tasksEnded();
    persistence.draft.note(1, "saved before close", &.{}, &.{}, 2_000);
    persistence.draft.startSave("saved before close", &.{}, &.{}, 64 * 1024, 2_000 + draft_saver.quiet_ms);
    CloseTestHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    var release_if_reported = try io.concurrent(CloseTestHold.letGoOnceReported, .{reports});
    defer release_if_reported.cancel(io);
    input_loop_guard.enter();
    persistence.deinit(alloc);
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    // Let the handed-off .save finish writing to disk, WITHOUT calling reapHandedOffTasks() yet
    // (the up-to-250 ms idle pre-reap window after /close).
    draft_saver.test_before_run = null;
    CloseTestHold.letGo();
    while (hand_off.tasksEnded() == ended_before) std.atomic.spinLoopHint();
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    // A second window resumes the saved session right away: it must restore
    // "saved before close" and persist later drafts on exit.
    var resumed: draft_saver.DraftSaver = .{ .alloc = alloc };
    defer resumed.deinit();
    try resumed.rebind(1, place, 64 * 1024, 3_000);
    const offered = resumed.settleForExit() orelse return error.TestUnexpectedResult;
    try std.testing.expect(resumed.ready);
    try std.testing.expectEqualStrings("saved before close", offered.text);
    if (resumed.takeOffered()) |kept| kept.deinit(alloc);

    reapHandedOffTasks();
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());

    resumed.flushForExitBefore("new work in window 2", &.{}, &.{}, 64 * 1024, 4_000, null);
    resumed.deinit();

    var verify: draft_saver.DraftSaver = .{ .alloc = alloc };
    defer verify.deinit();
    try verify.rebind(1, place, 64 * 1024, 5_000);
    const after = verify.settleForExit() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("new work in window 2", after.text);
}

fn startHeldTitleRequest() !*session_title_generation.Task {
    const task = try session_title_generation.Task.create(.{
        .session_id = "session-1",
        .model = "test/title",
        .prompt_excerpt = "fix the renderer",
        .api_key = "key",
        .stream_provider = .{ .stream_fn = CloseTestHold.heldTitleStream },
    });
    errdefer task.destroy();
    try task.spawn();
    return task;
}

/// A title load for a test whose title requests hold until it lets them go.
/// A test defers `end` right after `begin`.
const HeldTitles = struct {
    load: TitleGenerationLoad = .{},

    fn begin() HeldTitles {
        CloseTestHold.arm();
        return .{};
    }

    /// Lets the held requests go and ends the load, then awaits what it
    /// handed off, so no request outlives its test on any path.
    fn end(self: *HeldTitles) void {
        CloseTestHold.letGo();
        self.load.deinit();
        awaitHandedOffTasks(null);
    }
};

test "a title test that fails while its request holds still awaits the request it handed off" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const FailsWhileHeld = struct {
        fn run() !void {
            var held: HeldTitles = .begin();
            defer held.end();
            held.load.start(try startHeldTitleRequest());
            CloseTestHold.waitInside();
            return error.TestFailedWhileHeld;
        }
    };
    // So a failure here leaves no task for the tests after this one.
    defer awaitHandedOffTasks(null);
    try std.testing.expectError(error.TestFailedWhileHeld, FailsWhileHeld.run());
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "closing an agent while its title request runs returns at once, and the request goes once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var held: HeldTitles = .begin();
    defer held.end();
    const titles = &held.load;

    titles.start(try startHeldTitleRequest());
    CloseTestHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    titles.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(titles.task == null);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "the person's own title drops a running bare /rename at once, and the request goes once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var held: HeldTitles = .begin();
    defer held.end();
    const titles = &held.load;

    titles.startRename(try startHeldTitleRequest());
    CloseTestHold.waitInside();

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    titles.dropRename("person_named");
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(titles.rename_task == null);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "a new title request drops the running one at once, and that request goes once it ended" {
    if (comptime builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    var held: HeldTitles = .begin();
    defer held.end();
    const titles = &held.load;

    titles.start(try startHeldTitleRequest());
    CloseTestHold.waitInside();
    const unstarted = try session_title_generation.Task.create(.{
        .session_id = "session-2",
        .model = "test/title",
        .prompt_excerpt = "fix the renderer",
        .stream_provider = .{ .stream_fn = CloseTestHold.heldTitleStream },
    });

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    titles.start(unstarted);
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(titles.task == unstarted);
    try std.testing.expectEqual(@as(u32, 1), CloseTestHold.inside.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), handedOffTasksForTest());

    CloseTestHold.letGo();
    awaitHandedOffTasks(null);
    try std.testing.expectEqual(@as(usize, 0), handedOffTasksForTest());
}

test "applySessionPickerCatalogPage clears enter_while_loading when the list becomes ready (RULES D9)" {
    const alloc = std.testing.allocator;
    const catalog_alloc = std.heap.c_allocator;
    var cache: SessionPickerCatalogCache = .{};
    defer cache.deinit();
    var catalog: session_catalog_cache.ActionableSessionCatalog = .{};
    try catalog.summaries.append(catalog_alloc, .{
        .id = try catalog_alloc.dupe(u8, "s-ready"),
        .workspace_root = try catalog_alloc.dupe(u8, "/Users/example/project"),
        .title = try catalog_alloc.dupe(u8, "first turn"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .{},
        .history_len = 1,
    });
    try cache.install(&catalog, null);

    var picker: SessionPicker = .{
        .active = true,
        .load_state = .loading,
        .enter_while_loading = true,
    };
    defer picker.deinit(alloc);

    try applySessionPickerCatalogPage(&picker, alloc, &cache, "/Users/example/project", "", null, 10, false);
    try std.testing.expectEqual(session_catalog.LoadState.ready, picker.load_state);
    try std.testing.expect(!picker.enter_while_loading);
    try std.testing.expectEqual(@as(usize, 1), picker.summaries.items.len);
}

test "title generation cancel drops an already-done turn 1 task, keeps attempted, and spares turn 2" {
    var titles: TitleGenerationLoad = .{};
    defer titles.deinit();

    const first = try session_title_generation.Task.create(.{
        .session_id = "session-1",
        .model = "test/title",
        .prompt_excerpt = "first prompt",
        .stream_provider = .{ .stream_fn = CloseTestHold.heldTitleStream },
    });
    first.done.store(true, .release);
    titles.start(first);
    titles.cancelForTurn();
    try std.testing.expect(first.isCancelled());
    try std.testing.expect(titles.startedFor("session-1"));
    const taken_first = titles.takeCompleted().?;
    defer taken_first.destroy();
    try std.testing.expect(taken_first.isCancelled());

    const second = try session_title_generation.Task.create(.{
        .session_id = "session-2",
        .model = "test/title",
        .prompt_excerpt = "first prompt",
        .stream_provider = .{ .stream_fn = CloseTestHold.heldTitleStream },
    });
    second.done.store(true, .release);
    titles.start(second);
    titles.markFirstTurnCompleted();
    titles.cancelForTurn();
    try std.testing.expect(!second.isCancelled());
    // Shutdown (`requestStop`) still cancels unconditionally (RULES.md D7).
    titles.requestStop();
    try std.testing.expect(second.isCancelled());
}
