const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const loop_trace = @import("../../core/shared/loop_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const ui_terminal = @import("../terminal/terminal.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const frame_cell_match = @import("frame_cell_match.zig");
const frame_scroll_plan = @import("frame_scroll_plan.zig");
const frame_surface = @import("frame_surface.zig");
const paint_plan = @import("paint_plan.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub const ShadowCommitState = enum {
    committed,
    terminal_partial_write,
    shadow_feed_failed,

    pub fn is_committed(self: ShadowCommitState) bool {
        return self == .committed;
    }
};

pub const FrameSinkWriteResult = union(enum) {
    complete,
    partial: struct {
        accepted_bytes: usize,
        /// `error.TerminalHungUp` when the sink found the terminal hung up,
        /// as `transcript/io.zig` writeFrameBytes does.
        err: anyerror,
    },
};

pub const FrameSink = struct {
    ctx: *anyopaque,
    write_frame: *const fn (ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) FrameSinkWriteResult,
    /// Owes a cut frame's cleanup that a busy terminal did not take: the sink
    /// writes it after the bytes it already owes and before any later byte,
    /// never in place of them (`transcript/io.zig` OwedBytes). False when the
    /// sink cannot keep it; null for a sink that never does.
    owe_bytes: ?*const fn (ctx: *anyopaque, bytes: []const u8) bool = null,
    /// Owes the exact unsent tail of a frame whose first bytes a non-blocking
    /// terminal already accepted before returning `error.WouldBlock`. The sink
    /// writes these bytes next, in order, before any control byte or later
    /// frame (`transcript/io.zig` OwedBytes.oweFrameTail). Null for sinks that
    /// fall back to `recoverPartialFrame`.
    owe_frame_bytes: ?*const fn (ctx: *anyopaque, alloc: Allocator, bytes: []const u8) bool = null,
    /// Called once `owe_frame_bytes` took a frame's tail, with the screen
    /// before the frame and the frame's bytes the terminal took, so the sink
    /// can keep what the terminal holds until the tail goes out
    /// (`heldScreen`). Null for sinks that keep nothing.
    hold_screen: ?*const fn (ctx: *anyopaque, before: *const vt_emulator.Grid, cols: u16, rows: u16, wire: []const u8, taken: usize) void = null,
};

/// What the terminal holds while a frame's tail is owed: the screen before
/// the frame, fed the frame's first bytes, which the terminal took.
pub const HeldScreen = struct {
    grid: vt_emulator.Grid,
    /// The rows the owed tail still scrolls once the terminal takes it. Each
    /// row the screen shows is that many rows lower than where the frame
    /// puts it.
    rest_scrolls: u16,

    pub fn deinit(self: *HeldScreen) void {
        self.grid.deinit();
        self.* = undefined;
    }
};

/// The screen a terminal holds after it took the first `taken` bytes of
/// `wire`, a frame planned from `before` at `cols` by `rows`. The caller
/// owns the result.
pub fn heldScreen(alloc: Allocator, before: *const vt_emulator.Grid, cols: u16, rows: u16, wire: []const u8, taken: usize) !HeldScreen {
    var grid = try cloneAuthoritativeShadow(alloc, before, cols, rows);
    errdefer grid.deinit();
    try grid.feed(wire[0..taken]);
    var rest = try grid.duplicate(alloc);
    defer rest.deinit();
    var stats: vt_emulator.FeedStats = .{};
    try rest.feedWithStats(wire[taken..], &stats);
    return .{ .grid = grid, .rest_scrolls = stats.scroll_rows };
}

pub const FrameTerminalTransition = union(enum) {
    none,
    restore_normal_screen: struct {
        mouse_tracking_active: bool,
        kitty_keyboard_active: bool = false,
    },

    fn sequence(self: FrameTerminalTransition) []const u8 {
        return switch (self) {
            .none => "",
            .restore_normal_screen => |restore| ui_terminal.alternateScreenFrameRestoreSequence(
                restore.mouse_tracking_active,
                restore.kitty_keyboard_active,
            ),
        };
    }
};

pub const FrameReset = enum {
    none,
    clear,
    ris,
    ris_without_paste_events,

    pub fn fromPlanWithPasteEvents(
        reset_terminal: bool,
        history_reset_uses_ris: bool,
        paste_events_enabled: bool,
    ) FrameReset {
        if (!reset_terminal) return .none;
        if (!history_reset_uses_ris) return .clear;
        return if (paste_events_enabled) .ris else .ris_without_paste_events;
    }

    fn isRis(self: FrameReset) bool {
        return self == .ris or self == .ris_without_paste_events;
    }
};

const FrameCommitInput = struct {
    previous: *vt_emulator.Grid,
    /// Polled for input right before the frame is written: a frame that a
    /// key interrupts there has written nothing (`error.InputPending`).
    checkpoint: ?*build_checkpoint.BuildCheckpoint = null,
    surface: *const frame_surface.FrameSurface,
    repaint_window: paint_plan.FrameRepaintWindow,
    synchronized_update: bool,
    history_reset_uses_ris: bool = false,
    paste_events_enabled: bool = true,
    paste_events_transition: ui_terminal.PasteEventsTransition = .none,
    scroll_plan: frame_scroll_plan.FrameScrollPlan,
    document_append: frame_scroll_plan.FrameDocumentAppend = .{},
    terminal_transition: FrameTerminalTransition = .none,
    prepared_movement: ?*const PreparedTerminalMovement = null,
    /// How the document append's raw bytes are presented, as the surface's
    /// cells are (`frame_surface.writePresented`).
    presentation: frame_surface.FramePresentation = .styled,
    /// The frame keeps the background the terminal has, as the shadow records
    /// it, instead of giving it the theme's: a read of the terminal's own
    /// background waits to ask (`theme_monitor.Monitor.keepsTerminalBackground`).
    keep_terminal_background: bool = false,
    sink: FrameSink,
    metrics: *Metrics,
    /// The default text color and background of the theme the frame shows,
    /// when it is not the active theme, as while the `/theme` list previews
    /// one. Null takes the active theme's (`themeForeground`).
    screen_colors: ?ScreenColors = null,
    /// Active provisional cursor-relative launch band, when the terminal's
    /// launch cursor row is not yet known (`flushProvisionalRelativeFrame`).
    provisional_launch: ?*?ProvisionalRelativeState = null,

    fn foreground(self: FrameCommitInput) ?u24 {
        return if (self.screen_colors) |colors| colors.foreground else themeForeground();
    }

    /// The background the frame gives the terminal: the one it has while a
    /// read of the terminal's own waits (`keep_terminal_background`), even
    /// during a preview, else the shown theme's.
    fn background(self: FrameCommitInput) ?u24 {
        if (self.keep_terminal_background) return self.previous.default_background;
        return if (self.screen_colors) |colors| colors.background else themeBackground();
    }
};

/// A theme's default text color and background, as 0xRRGGBB, or null for
/// the terminal's own.
pub const ScreenColors = struct {
    foreground: ?u24,
    background: ?u24,

    /// `theme`'s, which a terminal without colors keeps as its own.
    pub fn of(theme: shared_theme.Theme) ScreenColors {
        return .{ .foreground = rgbValue(theme.foreground), .background = rgbValue(theme.background) };
    }
};

/// Where a busy terminal stopped taking a frame: before its document
/// append, in the append's leading move and clear (no document byte, so none
/// of its rows, but a band clear may have erased rows), inside its document,
/// in the scroll that moves the view after it, or in the paint. Every row the
/// document wrote before the cut is whole. The shadow holds what the terminal
/// took; which rows it holds as the frame meant them is the transcript's
/// screen proof (`src/ui/transcript/screen_proof.zig`).
pub const FrameCut = enum { before_document_append, document_clear, document_append, after_document_append, paint };

const TerminalMovementSegment = struct {
    start: usize = 0,
    end: usize = 0,
    /// A document append's first document byte. The bytes before it move the
    /// cursor and clear, and put none of the append's rows on screen.
    document_start: usize = 0,
    scroll_rows: u16 = 0,
    skip: ?WireSkip = null,

    pub fn hasBytes(self: TerminalMovementSegment) bool {
        return self.end > self.start;
    }

    fn absolute(self: TerminalMovementSegment, base: usize) TerminalMovementSegment {
        return .{
            .start = base + self.start,
            .end = base + self.end,
            .document_start = base + self.document_start,
            .scroll_rows = self.scroll_rows,
            .skip = if (self.skip) |gap| gap.absolute(base) else null,
        };
    }
};

/// Wire bytes `start..end`: the first `rows` row advances of a reset replay
/// document that ends at `document_end` (`frame_scroll_plan.DocumentSkip`).
const WireSkip = struct {
    start: usize,
    end: usize,
    document_end: usize,
    rows: u16,
    resume_bytes: []const u8,

    fn absolute(self: WireSkip, base: usize) WireSkip {
        return .{
            .start = base + self.start,
            .end = base + self.end,
            .document_end = base + self.document_end,
            .rows = self.rows,
            .resume_bytes = self.resume_bytes,
        };
    }
};

/// Feeds `bytes[start..end]` into `grid`, a grid with no scrollback, and
/// leaves it as feeding every byte would. When the range holds the whole
/// document of `skip`, the skipped rows are not fed: the grid makes their
/// row advances without writing them (`Grid.skipRowAdvances`) and takes the
/// presentation after them from `resume_bytes`. Only the cells of the rows
/// up to the cursor then differ from a full feed, and the document's rows
/// after the skip scroll all of them off: there are at least a screen of
/// them (`documentWireSkip`), and a cut-off range never skips. Test builds
/// also feed every byte into a copy and fail when the two differ.
fn feedWithSkip(
    grid: *vt_emulator.Grid,
    bytes: []const u8,
    start: usize,
    end: usize,
    skip: ?WireSkip,
    stats: *vt_emulator.FeedStats,
) !void {
    const gap = skip orelse return grid.feedWithStats(bytes[start..end], stats);
    if (gap.start < start or gap.document_end > end) return grid.feedWithStats(bytes[start..end], stats);

    var oracle: ?vt_emulator.Grid = if (builtin.is_test) try grid.duplicate(grid.alloc) else null;
    defer if (oracle) |*copy| copy.deinit();
    var oracle_stats = stats.*;
    if (oracle) |*copy| {
        const counted = vt_emulator.test_fed_bytes;
        defer vt_emulator.test_fed_bytes = counted;
        try copy.feedWithStats(bytes[start..end], &oracle_stats);
    }

    try grid.feedWithStats(bytes[start..gap.start], stats);
    if (canSkipDocumentRows(grid.*)) {
        grid.skipRowAdvances(gap.rows, stats);
        try grid.feedWithStats(gap.resume_bytes, stats);
        try grid.feedWithStats(bytes[gap.end..end], stats);
    } else {
        try grid.feedWithStats(bytes[gap.start..end], stats);
    }

    if (oracle) |copy| {
        if (!grid.sameVisibleState(copy) or !std.meta.eql(stats.*, oracle_stats)) return error.DocumentSkipMismatch;
    }
}

/// Whether `grid` stands where a `DocumentSkip` starts: between sequences,
/// at column 1 with the default presentation, wrapping as the document's
/// rows were counted, in a scroll region that is the whole screen, so every
/// row it leaves behind scrolls off.
fn canSkipDocumentRows(grid: vt_emulator.Grid) bool {
    return grid.appliesNextByteAtOnce() and grid.cursor_col == 1 and !grid.pending_wrap and
        grid.autowrap and grid.current_style.eql(.{}) and
        grid.scroll_top == 1 and grid.scroll_bottom == grid.rows;
}

const TerminalMovementSegments = struct {
    terminal_transition: TerminalMovementSegment = .{},
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},
};

const FrameScrollAttribution = struct {
    control_prefix_scroll_rows: u16 = 0,
    document_append_scroll_rows: u16 = 0,
    alignment_scroll_rows: u16 = 0,
    movement_gap_scroll_rows: u16 = 0,
    paint_tail_scroll_rows: u16 = 0,

    fn movementScrollRows(self: FrameScrollAttribution) u16 {
        return self.document_append_scroll_rows +| self.alignment_scroll_rows;
    }

    fn neutralScrollRows(self: FrameScrollAttribution) u16 {
        return self.control_prefix_scroll_rows +|
            self.movement_gap_scroll_rows +|
            self.paint_tail_scroll_rows;
    }

    fn totalScrollRows(self: FrameScrollAttribution) u16 {
        return self.movementScrollRows() +| self.neutralScrollRows();
    }
};

pub const PreparedTerminalMovement = struct {
    bytes: []u8,
    post_movement: vt_emulator.Grid,
    document_append_start: usize = 0,
    document_append_end: usize = 0,
    segments: TerminalMovementSegments = .{},
    /// No default: the movement states the rows it plans to scroll.
    scroll_rows: frame_scroll_plan.TerminalMovementRows,
    terminal_transition: FrameTerminalTransition = .none,
    reset: FrameReset = .none,
    sync_prefix_offset: usize = 0,
    reset_replay: bool = false,
    source_rows: u16,
    source_cols: u16,
    target_rows: u16,
    target_cols: u16,
    presentation: frame_surface.FramePresentation,
    /// The document skip's resume bytes as `presentation` writes them; the
    /// document append's skip points into them.
    presented_resume_bytes: []u8 = &.{},

    pub fn deinit(self: *PreparedTerminalMovement, alloc: Allocator) void {
        if (self.bytes.len > 0) alloc.free(self.bytes);
        if (self.presented_resume_bytes.len > 0) alloc.free(self.presented_resume_bytes);
        self.post_movement.deinit();
        self.* = undefined;
    }

    fn hasDocumentAppend(self: PreparedTerminalMovement) bool {
        return self.segments.document_append.hasBytes();
    }

    fn validateForCommit(
        self: *const PreparedTerminalMovement,
        source: *const vt_emulator.Grid,
        target_cols: u16,
        target_rows: u16,
        planned_scroll_rows: u16,
        non_deferable_scroll_rows: u16,
        terminal_transition: FrameTerminalTransition,
        reset: FrameReset,
        reset_replay: bool,
        presentation: frame_surface.FramePresentation,
    ) !void {
        const expected_rows = try resolveTerminalMovementRows(
            planned_scroll_rows,
            self.scroll_rows.materialized_scroll_rows,
            non_deferable_scroll_rows,
            reset_replay,
            source.cols,
            source.rows,
            target_cols,
            target_rows,
        );
        if (self.source_rows != source.rows or
            self.source_cols != source.cols or
            self.target_rows != target_rows or
            self.target_cols != target_cols or
            !std.meta.eql(self.scroll_rows, expected_rows) or
            !std.meta.eql(self.terminal_transition, terminal_transition) or
            self.reset != reset or
            self.presentation != presentation or
            self.reset.isRis() != (self.sync_prefix_offset > 0) or
            self.sync_prefix_offset > self.bytes.len or
            (self.hasDocumentAppend() and self.sync_prefix_offset > self.document_append_start) or
            self.reset_replay != reset_replay or
            self.segments.terminal_transition.scroll_rows != 0 or
            self.segments.document_append.scroll_rows != self.scroll_rows.materialized_scroll_rows or
            self.segments.alignment_scroll.scroll_rows != self.scroll_rows.alignment_scroll_rows)
        {
            return error.InvalidFrameScrollPlan;
        }
    }

    fn validateCompleteWrite(
        self: *const PreparedTerminalMovement,
        accepted_bytes: usize,
        frame_bytes: usize,
        scroll_attribution: FrameScrollAttribution,
    ) !void {
        if (accepted_bytes != frame_bytes) return;
        if (scroll_attribution.neutralScrollRows() != 0 or
            scroll_attribution.document_append_scroll_rows != self.scroll_rows.materialized_scroll_rows or
            scroll_attribution.alignment_scroll_rows != self.scroll_rows.alignment_scroll_rows or
            scroll_attribution.totalScrollRows() != self.scroll_rows.emittedScrollRows())
        {
            return error.InvalidFrameScrollPlan;
        }
    }

    fn documentAppendWireRange(self: *const PreparedTerminalMovement, prefix_len: usize) DocumentAppendWireRange {
        if (!self.hasDocumentAppend()) return .{};
        return .{
            .start = prefix_len + self.document_append_start,
            .end = prefix_len + self.document_append_end,
        };
    }
};

pub const FrameCommitResult = struct {
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    /// No default: every result states the rows the terminal scrolled, so
    /// none counts rows it took as still owed.
    terminal_scroll_rows_committed: u16,
    scroll_commit_receipt: ?frame_scroll_plan.FrameScrollCommit = null,
    document_append_committed: bool = false,
    committed_cursor_row: u16,
    committed_cursor_col: u16,
    shadow_state: ShadowCommitState,
    next_invalidation: paint_plan.FrameInvalidationSet,
    /// Where a busy terminal's bytes stopped; null for a frame that was not
    /// cut.
    cut: ?FrameCut = null,

    pub fn state(self: FrameCommitResult) ShadowCommitState {
        return self.shadow_state;
    }

    pub fn is_committed(self: FrameCommitResult) bool {
        return self.state().is_committed();
    }

    pub fn terminal_scroll_rows_applied(self: FrameCommitResult) u16 {
        return self.terminal_scroll_rows_committed;
    }

    pub fn document_append_applied(self: FrameCommitResult) bool {
        return self.document_append_committed;
    }

    pub fn retry_invalidation(self: FrameCommitResult) ?paint_plan.FrameInvalidationRange {
        if (self.is_committed()) return null;
        std.debug.assert(self.next_invalidation.len <= 1);
        if (self.next_invalidation.isEmpty()) return null;
        return self.next_invalidation.ranges()[0];
    }

    pub fn scrollCommit(
        self: FrameCommitResult,
        scroll_plan: frame_scroll_plan.FrameScrollPlan,
    ) frame_scroll_plan.FrameScrollCommit {
        if (self.scroll_commit_receipt) |receipt| {
            std.debug.assert(receipt.matchesPlan(scroll_plan));
            return receipt;
        }
        std.debug.assert(builtin.is_test);
        return scroll_plan.commit(self.terminal_scroll_rows_committed);
    }
};

const CleanupState = enum {
    none,
    complete,
    /// The sink keeps the part the terminal did not take, and writes it first.
    owed,
    failed,
};

const DocumentAppendWireRange = struct {
    start: usize = 0,
    end: usize = 0,

    fn isEmpty(self: DocumentAppendWireRange) bool {
        return self.end == 0;
    }

    fn committed(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes >= self.end;
    }

    fn interrupted(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes > self.start and !self.committed(accepted_bytes);
    }
};

const AcceptedFrameWrite = struct {
    accepted_bytes: usize,
    applied_scroll_rows: u16,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    document_append_interrupted: bool,
};

const DocumentAppendMovement = struct {
    segment: TerminalMovementSegment = .{},
    /// Owned by the caller: the skip's resume bytes as presented.
    presented_resume_bytes: []u8 = &.{},
};

const FrameMovementSegments = struct {
    movement_start: usize = 0,
    movement_end: usize = 0,
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},

    fn fromPreparedMovement(prefix_len: usize, movement: PreparedTerminalMovement) FrameMovementSegments {
        return .{
            .movement_start = if (movement.sync_prefix_offset == 0) prefix_len else 0,
            .movement_end = prefix_len + movement.bytes.len,
            .document_append = movement.segments.document_append.absolute(prefix_len),
            .alignment_scroll = movement.segments.alignment_scroll.absolute(prefix_len),
        };
    }
};

const ScrollAttributionBucket = enum {
    control_prefix,
    document_append,
    alignment_scroll,
    movement_gap,
    paint_tail,
};

const ShadowTestFault = enum {
    none,
    normal_clone_feed,
    normal_clone_invalid,
    repair_resize,
    repair_canonical_feed,
    cut_feed,
};

var shadow_test_fault: if (builtin.is_test) ShadowTestFault else void = if (builtin.is_test) .none else {};

/// Test builds only: the next frame the terminal takes whole fails to feed
/// its shadow, as running out of memory there does.
pub fn failNextShadowFeedForTest() void {
    if (builtin.is_test) shadow_test_fault = .normal_clone_feed;
}

/// Cursor-relative band tracking while fx draws provisionally before the
/// terminal's launch cursor reply arrives (or before the band fills the full
/// screen and proves `owned_top_row == 1`).
pub const ProvisionalRelativeState = struct {
    /// Rows currently painted in our relative band on the physical terminal
    /// (0 before Frame 1, 1..layout.rows once painted).
    band_rows: u16 = 0,
    /// Maximum `band_rows` painted while provisional, which determines how
    /// many shell rows scrolled if the shell cursor was near the bottom.
    max_band_rows: u16 = 0,
    /// 0-based row inside our relative band where the physical cursor rests.
    cursor_rel_row: u16 = 0,
    /// Set after any alternate-screen transition (`screenChanged`) so the next
    /// primary-screen frame repaints the entire provisional band relative to
    /// the restored cursor instead of diffing against pre-alt-screen state.
    force_full_repaint: bool = false,
    /// Launch cursor row received while an alternate screen owned the terminal;
    /// adopted as soon as the primary screen returns (`adoptPendingLaunchCursor`).
    pending_start_row: ?u16 = null,
};

fn writeVerticalRelative(
    writer: *std.Io.Writer,
    from_rel_row: u16,
    to_rel_row: u16,
) std.Io.Writer.Error!void {
    if (from_rel_row > to_rel_row) {
        try writer.print("\x1b[{d}A", .{from_rel_row - to_rel_row});
    } else if (to_rel_row > from_rel_row) {
        try writer.print("\x1b[{d}B", .{to_rel_row - from_rel_row});
    }
}

/// Flushes a frame relative to the physical cursor without emitting any
/// absolute row address (`CUP`), so pre-fx shell rows above the cursor are
/// never overwritten regardless of where the shell left the cursor. Once the
/// frame fills all `target.rows` or scrolls naturally, `owned_top_row == 1` is
/// proved and `state_slot.*` clears to `null` for standard absolute diffing.
fn flushProvisionalRelativeFrame(
    input: FrameCommitInput,
    state_slot: *?ProvisionalRelativeState,
) !FrameCommitResult {
    const state = &(state_slot.* orelse unreachable);

    try input.surface.plan.validate();
    try input.surface.validate();

    const alloc = input.surface.alloc;
    var target = try input.surface.copyToTargetGrid(alloc);
    defer target.deinit();
    try input.scroll_plan.validate(target.rows);
    try input.repaint_window.validate(input.surface.plan);

    const terminal_scroll_rows = input.scroll_plan.terminal_scroll_rows;
    var occupied_bottom: u16 = @max(@as(u16, 1), target.cursor_row);
    var scan_row: u16 = target.rows;
    while (scan_row > occupied_bottom) : (scan_row -= 1) {
        if (target.rowHasContent(scan_row)) {
            occupied_bottom = scan_row;
            break;
        }
    }
    const new_band_rows: u16 = @min(target.rows, occupied_bottom);
    const old_band_rows = state.band_rows;
    const graduates_full_screen = terminal_scroll_rows > 0 or new_band_rows >= target.rows;
    const transition_seq = input.terminal_transition.sequence();
    const force_full_band = transition_seq.len > 0 or state.force_full_repaint;
    const foreground = input.foreground();
    const background = input.background();
    const colors_changed = foreground != input.previous.default_foreground or
        background != input.previous.default_background;

    // When the provisional band already painted at the same height and no
    // screen transition, rows, cursor state, or theme defaults changed, emit nothing.
    if (old_band_rows > 0 and !force_full_band and !graduates_full_screen and old_band_rows == new_band_rows and
        !colors_changed and input.paste_events_transition == .none and cursorMatches(input.previous.*, target))
    {
        var any_row_changed = false;
        var check_row: u16 = 1;
        while (check_row <= new_band_rows) : (check_row += 1) {
            if (rowChanged(input.previous.*, target, check_row)) {
                any_row_changed = true;
                break;
            }
        }
        if (!any_row_changed) {
            return committed_result(0, 0, false, input.scroll_plan.commit(0), false, &target);
        }
    }

    var wire_frame: std.Io.Writer.Allocating = .init(alloc);
    defer wire_frame.deinit();

    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026h");
    try wire_frame.writer.writeAll("\x1b[?25l");
    // Leave any alternate screen (e.g. file approval) first so the terminal
    // restores the primary screen and primary cursor at `band_top + state.cursor_rel_row`.
    if (transition_seq.len > 0) try wire_frame.writer.writeAll(transition_seq);
    if (input.paste_events_transition == .disable) {
        try wire_frame.writer.writeAll(ui_terminal.paste_events_disable_with_fence_sequence);
    } else if (input.paste_events_transition == .fence_only) {
        try wire_frame.writer.writeAll(ui_terminal.theme_response_fence_query);
    }

    const primary_autowrap = if (input.prepared_movement) |m| m.post_movement.autowrap else input.previous.autowrap;
    var current_rel_row: u16 = if (old_band_rows > 0) state.cursor_rel_row else 0;
    if (terminal_scroll_rows > 0) {
        const movement = input.prepared_movement orelse return error.InvalidFrameScrollPlan;
        if (input.document_append.bytes.len > 0) {
            const start_col = try input.document_append.validatedStartCol(target.cols, target.rows);
            const start_rel: u16 = input.document_append.start_row -| 1;
            if (old_band_rows > 0) {
                try writeVerticalRelative(&wire_frame.writer, state.cursor_rel_row, start_rel);
            }
            try wire_frame.writer.print("\x1b[{d}G\x1b[J", .{start_col});

            const autowrap_was_enabled = primary_autowrap;
            if (!autowrap_was_enabled) try wire_frame.writer.writeAll("\x1b[?7h");
            if (input.document_append.start_pending_wrap) {
                try movement.post_movement.writePendingWrapRestore(input.document_append.start_row, &wire_frame.writer);
            }
            const skip_len = if (input.document_append.skip) |skip| skip.len else 0;
            const doc_start = wire_frame.written().len;
            _ = try frame_surface.writePresented(&wire_frame.writer, input.presentation, input.document_append.bytes, skip_len);
            const doc_end = wire_frame.written().len;
            if (!autowrap_was_enabled) try wire_frame.writer.writeAll("\x1b[?7l");

            // Find the virtual row after `document_append` (before alignment scrolls).
            // Re-slice from `wire_frame.written()` after the `\x1b[?7l` write
            // above, which may have reallocated the writer's backing buffer.
            var after_append_row: u16 = target.rows;
            if (movement.scroll_rows.materialized_scroll_rows == 0) {
                var probe = try cloneAuthoritativeShadow(alloc, &movement.post_movement, target.cols, target.rows);
                defer probe.deinit();
                probe.cursor_row = input.document_append.start_row;
                probe.cursor_col = start_col;
                probe.autowrap = true;
                try probe.feed(wire_frame.written()[doc_start..doc_end]);
                after_append_row = probe.cursor_row;
            }
            const reach_bottom: u16 = target.rows -| after_append_row;
            const total_extra: u32 = @as(u32, reach_bottom) + movement.scroll_rows.alignment_scroll_rows;
            var i: u32 = 0;
            while (i < total_extra) : (i += 1) {
                try wire_frame.writer.writeAll("\r\n");
            }
        } else {
            if (old_band_rows > 0) {
                try writeVerticalRelative(&wire_frame.writer, state.cursor_rel_row, old_band_rows - 1);
            }
            const reach_bottom: u16 = target.rows -| @max(@as(u16, 1), old_band_rows);
            const total_extra: u32 = @as(u32, reach_bottom) + terminal_scroll_rows;
            var i: u32 = 0;
            while (i < total_extra) : (i += 1) {
                try wire_frame.writer.writeAll("\r\n");
            }
        }
        // Physical rows 1..target.rows are now owned by fx (`owned_top_row == 1`).
        var row: u16 = 1;
        while (row <= target.rows) : (row += 1) {
            try wire_frame.writer.print("\x1b[{d};1H", .{row});
            try target.writeRowRelative(row, &wire_frame.writer);
        }
    } else if (old_band_rows == 0 or force_full_band) {
        if (old_band_rows > 0) {
            try writeVerticalRelative(&wire_frame.writer, state.cursor_rel_row, 0);
        }
        try wire_frame.writer.writeByte('\r');
        const paint_rows = @max(new_band_rows, old_band_rows);
        var row: u16 = 1;
        while (row <= paint_rows) : (row += 1) {
            if (row <= new_band_rows) {
                try target.writeRowRelative(row, &wire_frame.writer);
            } else {
                try wire_frame.writer.writeAll("\r\x1b[0m\x1b[K");
            }
            if (row < paint_rows) try wire_frame.writer.writeAll("\r\n");
        }
        current_rel_row = paint_rows -| 1;
    } else {
        // Diff against `input.previous` so typing and shimmer animation ticks
        // only repaint changed rows instead of rewriting the whole band.
        const shared_rows = @min(old_band_rows, new_band_rows);
        var row: u16 = 1;
        while (row <= shared_rows) : (row += 1) {
            if (!rowChanged(input.previous.*, target, row)) continue;
            try writeVerticalRelative(&wire_frame.writer, current_rel_row, row - 1);
            current_rel_row = row - 1;
            try target.writeRowRelative(row, &wire_frame.writer);
        }
        if (new_band_rows > old_band_rows) {
            // Append new rows below the old band with `\r\n` so rows near the
            // bottom of the terminal scroll shell output into scrollback.
            try writeVerticalRelative(&wire_frame.writer, current_rel_row, old_band_rows - 1);
            current_rel_row = old_band_rows - 1;
            row = old_band_rows + 1;
            while (row <= new_band_rows) : (row += 1) {
                try wire_frame.writer.writeAll("\r\n");
                try target.writeRowRelative(row, &wire_frame.writer);
                current_rel_row = row - 1;
            }
        } else if (old_band_rows > new_band_rows) {
            row = new_band_rows + 1;
            while (row <= old_band_rows) : (row += 1) {
                try writeVerticalRelative(&wire_frame.writer, current_rel_row, row - 1);
                current_rel_row = row - 1;
                try wire_frame.writer.writeAll("\r\x1b[0m\x1b[K");
            }
        }
    }

    try writeThemeForeground(&wire_frame.writer, foreground, input.previous.default_foreground);
    try writeThemeBackground(&wire_frame.writer, background, input.previous.default_background);

    const target_rel_row: u16 = target.cursor_row -| 1;
    const target_col: u16 = @max(@as(u16, 1), target.cursor_col);
    if (graduates_full_screen) {
        try writeCursorPosition(&wire_frame.writer, target);
    } else {
        try writeVerticalRelative(&wire_frame.writer, current_rel_row, target_rel_row);
        try wire_frame.writer.print("\x1b[{d}G", .{target_col});
    }
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026l");
    if (target.cursor_visible) try wire_frame.writer.writeAll("\x1b[?25h");
    if (input.paste_events_transition == .enable) {
        try wire_frame.writer.writeAll(ui_terminal.paste_events_enable_sequence);
    }

    const wire_frame_bytes = wire_frame.written();
    try build_checkpoint.poll(input.checkpoint);
    const sink_result = input.sink.write_frame(input.sink.ctx, input.metrics, wire_frame_bytes);
    const frame_owed_tail = switch (sink_result) {
        .complete => false,
        .partial => |partial| owed_tail: {
            const sink_accepted = try acceptedBytesForSinkResult(wire_frame_bytes, sink_result);
            if (partial.err == error.WouldBlock) {
                if (input.sink.owe_frame_bytes) |owe_frame| {
                    if (sink_accepted == 0) {
                        debug_trace.logf(
                            "frame_commit",
                            "wire_frame bytes={d} accepted_bytes=0 applied_scroll_rows=0 cleanup={s} err=WouldBlock reset=none",
                            .{ wire_frame_bytes.len, @tagName(CleanupState.none) },
                        );
                        return retry_result(
                            .terminal_partial_write,
                            input.surface.plan,
                            input.scroll_plan.commit(0),
                            input.repaint_window,
                            .partial_write,
                            @as(usize, new_band_rows) * target.cols,
                            true,
                            0,
                            false,
                            null,
                        );
                    }
                    if (sink_accepted == wire_frame_bytes.len) break :owed_tail false;
                    if (owe_frame(input.sink.ctx, alloc, wire_frame_bytes[sink_accepted..])) {
                        if (input.sink.hold_screen) |hold| hold(input.sink.ctx, input.previous, target.cols, target.rows, wire_frame_bytes, sink_accepted);
                        debug_trace.logf(
                            "frame_commit",
                            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} err=WouldBlock owed_bytes={d} reset=none",
                            .{
                                wire_frame_bytes.len,
                                sink_accepted,
                                terminal_scroll_rows,
                                @tagName(CleanupState.none),
                                wire_frame_bytes.len - sink_accepted,
                            },
                        );
                        break :owed_tail true;
                    }
                    debug_trace.logf(
                        "frame_commit",
                        "owed frame tail refused bytes={d} accepted_bytes={d}: falling back to cut recovery",
                        .{ wire_frame_bytes.len, sink_accepted },
                    );
                }
            }
            debug_trace.logf(
                "frame_commit",
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows=0 cleanup={s} err={t} reset=none",
                .{ wire_frame_bytes.len, sink_accepted, @tagName(CleanupState.none), partial.err },
            );
            return retry_result(
                .terminal_partial_write,
                input.surface.plan,
                input.scroll_plan.commit(0),
                input.repaint_window,
                .partial_write,
                @as(usize, new_band_rows) * target.cols,
                true,
                0,
                false,
                null,
            );
        },
    };

    var next_shadow = try cloneAuthoritativeShadow(alloc, &target, target.cols, target.rows);
    errdefer next_shadow.deinit();
    next_shadow.default_foreground = foreground;
    next_shadow.default_background = background;
    next_shadow.autowrap = primary_autowrap;
    next_shadow.over_limit = input.previous.over_limit;
    input.previous.deinit();
    input.previous.* = next_shadow;

    if (graduates_full_screen) {
        state_slot.* = null;
    } else {
        state.band_rows = new_band_rows;
        state.max_band_rows = @max(state.max_band_rows, new_band_rows);
        state.cursor_rel_row = target_rel_row;
        state.force_full_repaint = false;
    }

    if (!frame_owed_tail) {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} reset=none",
            .{ wire_frame_bytes.len, wire_frame_bytes.len, terminal_scroll_rows, @tagName(CleanupState.none) },
        );
    }

    const reported_bytes = if (frame_owed_tail) switch (sink_result) {
        .partial => |partial| partial.accepted_bytes,
        .complete => wire_frame_bytes.len,
    } else wire_frame_bytes.len;
    return committed_result(
        reported_bytes,
        @as(usize, new_band_rows) * target.cols,
        true,
        input.scroll_plan.commit(terminal_scroll_rows),
        false,
        &target,
    );
}

pub fn flushFrame(input: FrameCommitInput) !FrameCommitResult {
    if (comptime builtin.target.os.tag != .wasi) {
        if (input.provisional_launch) |state_slot| {
            if (state_slot.* != null) return flushProvisionalRelativeFrame(input, state_slot);
        }
    }
    const validate = loop_trace.span(.validate);
    try input.surface.plan.validate();
    try input.surface.validate();
    validate.end();

    const alloc = input.surface.alloc;
    var target = try input.surface.copyToTargetGrid(alloc);
    defer target.deinit();
    try input.scroll_plan.validate(target.rows);
    try input.repaint_window.validate(input.surface.plan);

    const repaint_window = input.repaint_window;
    const terminal_scroll_rows = input.scroll_plan.terminal_scroll_rows;
    if (input.document_append.reset_replay and !input.surface.plan.reset_terminal) {
        return error.InvalidFrameScrollPlan;
    }
    const reset = FrameReset.fromPlanWithPasteEvents(
        input.surface.plan.reset_terminal,
        input.history_reset_uses_ris,
        input.paste_events_enabled,
    );
    var local_movement: ?PreparedTerminalMovement = null;
    defer if (local_movement) |*movement| movement.deinit(alloc);
    const movement = if (input.prepared_movement) |prepared|
        prepared
    else blk: {
        local_movement = try prepareTerminalMovementForFrame(
            alloc,
            input.previous,
            input.document_append,
            terminal_scroll_rows,
            input.scroll_plan.preserved_release_rows,
            target.cols,
            target.rows,
            0,
            input.terminal_transition,
            reset,
            input.presentation,
        );
        break :blk &local_movement.?;
    };
    try movement.validateForCommit(
        input.previous,
        target.cols,
        target.rows,
        terminal_scroll_rows,
        input.scroll_plan.preserved_release_rows,
        input.terminal_transition,
        reset,
        input.document_append.reset_replay,
        input.presentation,
    );
    const terminal_scroll_bytes = movement.bytes;
    if (terminal_scroll_rows > 0 or movement.hasDocumentAppend()) {
        debug_trace.logf(
            "frame_commit",
            "terminal_movement planned_rows={d} materialized_rows={d} alignment_rows={d} append_bytes={d} append_wire_bytes={d}",
            .{
                terminal_scroll_rows,
                movement.scroll_rows.materialized_scroll_rows,
                movement.scroll_rows.alignment_scroll_rows,
                input.document_append.bytes.len,
                movement.document_append_end -| movement.document_append_start,
            },
        );
    }

    const dimensions_changed = input.previous.rows != target.rows or input.previous.cols != target.cols;
    const previous_for_diff = movement.post_movement;
    const changed_cells = countChangedCells(previous_for_diff, target, repaint_window);
    const full_repaint = input.surface.plan.reset_terminal or dimensions_changed or invalidationRequiresFullRepaint(input.surface.plan.invalidation);
    // A frame whose only change is the theme's default text color or
    // background still goes out, so the terminal gets OSC 10 or 11, or
    // OSC 110 or 111.
    if (terminal_scroll_bytes.len == 0 and
        terminal_scroll_rows == 0 and
        !full_repaint and
        changed_cells == 0 and
        cursorMatches(previous_for_diff, target) and
        input.foreground() == input.previous.default_foreground and
        input.background() == input.previous.default_background and
        input.paste_events_transition == .none)
    {
        debug_trace.logf(
            "frame_commit",
            "skipped_noop bytes=0 changed_cells=0 band={d}..{d} cursor={d},{d}",
            .{ firstRepaintRow(repaint_window), lastRepaintRow(repaint_window), target.cursor_row, target.cursor_col },
        );
        return committed_result(
            0,
            0,
            false,
            input.scroll_plan.commit(0),
            false,
            &target,
        );
    }

    var wire_frame: std.Io.Writer.Allocating = .init(alloc);
    defer wire_frame.deinit();
    const prefix_len = try composeWireFrame(
        &wire_frame,
        input,
        &previous_for_diff,
        &target,
        repaint_window,
        full_repaint,
        movement,
    );
    const wire_frame_bytes = wire_frame.written();
    const document_append_range = movement.documentAppendWireRange(prefix_len);
    const frame_movement_segments = FrameMovementSegments.fromPreparedMovement(prefix_len, movement.*);
    const complete_scroll_attribution = try validateFrameScrollAttribution(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        frame_movement_segments,
        movement.scroll_rows,
    );

    try build_checkpoint.poll(input.checkpoint);
    const sink_result = input.sink.write_frame(input.sink.ctx, input.metrics, wire_frame_bytes);
    const frame_owed_tail = switch (sink_result) {
        .complete => false,
        .partial => |partial| owed_tail: {
            if (partial.err == error.WouldBlock) {
                if (input.sink.owe_frame_bytes) |owe_frame| {
                    const sink_accepted = try acceptedBytesForSinkResult(wire_frame_bytes, sink_result);
                    if (sink_accepted == 0) {
                        debug_trace.logf(
                            "frame_commit",
                            "wire_frame bytes={d} accepted_bytes=0 applied_scroll_rows=0 cleanup={s} err=WouldBlock reset={s}",
                            .{ wire_frame_bytes.len, @tagName(CleanupState.none), @tagName(movement.reset) },
                        );
                        return retry_result(
                            .terminal_partial_write,
                            input.surface.plan,
                            input.scroll_plan.commitWithExpectedRows(0, movement.scroll_rows.expected_scroll_rows),
                            input.repaint_window,
                            .partial_write,
                            changed_cells,
                            full_repaint,
                            0,
                            false,
                            null,
                        );
                    }
                    if (sink_accepted == wire_frame_bytes.len) break :owed_tail false;
                    if (owe_frame(input.sink.ctx, alloc, wire_frame_bytes[sink_accepted..])) {
                        if (input.sink.hold_screen) |hold| hold(input.sink.ctx, input.previous, target.cols, target.rows, wire_frame_bytes, sink_accepted);
                        debug_trace.logf(
                            "frame_commit",
                            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} err=WouldBlock owed_bytes={d} reset={s}",
                            .{
                                wire_frame_bytes.len,
                                sink_accepted,
                                complete_scroll_attribution.totalScrollRows(),
                                @tagName(CleanupState.none),
                                wire_frame_bytes.len - sink_accepted,
                                @tagName(movement.reset),
                            },
                        );
                        break :owed_tail true;
                    }
                    debug_trace.logf(
                        "frame_commit",
                        "owed frame tail refused bytes={d} accepted_bytes={d}: falling back to cut recovery",
                        .{ wire_frame_bytes.len, sink_accepted },
                    );
                }
            }
            break :owed_tail false;
        },
    };
    const effective_sink_result: FrameSinkWriteResult = if (frame_owed_tail) .complete else sink_result;
    var cleanup_buf: CutCleanupBuffer = undefined;
    const cut_write: CutWrite = switch (effective_sink_result) {
        .complete => undefined,
        .partial => |partial| cutWrite(&cleanup_buf, wire_frame_bytes, partial.accepted_bytes, partial.err, input.synchronized_update, input.previous.autowrap),
    };
    const terminal_result: FrameSinkWriteResult = switch (effective_sink_result) {
        .complete => .complete,
        .partial => |partial| .{ .partial = .{
            .accepted_bytes = cut_write.frame_taken,
            .err = partial.err,
        } },
    };
    const accepted_write = try acceptedFrameWrite(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        terminal_result,
        document_append_range,
        frame_movement_segments,
        complete_scroll_attribution,
    );
    try movement.validateCompleteWrite(
        accepted_write.accepted_bytes,
        wire_frame_bytes.len,
        accepted_write.scroll_attribution,
    );
    const scroll_commit = input.scroll_plan.commitWithExpectedRows(
        accepted_write.applied_scroll_rows,
        movement.scroll_rows.expected_scroll_rows,
    );
    switch (effective_sink_result) {
        .complete => input.metrics.footer_line_updates += footerRowsWritten(
            previous_for_diff,
            target,
            input.surface.plan.footer_band,
            repaint_window,
            full_repaint,
        ),
        .partial => |partial| {
            debug_trace.logf(
                "frame_commit",
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} err={t} reset={s}",
                .{ wire_frame_bytes.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.none), partial.err, @tagName(movement.reset) },
            );
            return recoverPartialFrame(
                input,
                changed_cells,
                full_repaint,
                wire_frame_bytes,
                partial.accepted_bytes,
                cut_write,
                accepted_write,
                scroll_commit,
                frame_movement_segments,
                &target,
            );
        },
    }

    var fed_shadow = cloneAuthoritativeShadow(alloc, input.previous, target.cols, target.rows) catch |err| {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, accepted_write.accepted_bytes, scroll_commit, accepted_write.document_append_committed, err);
    };
    var fed_shadow_initialized = true;
    defer if (fed_shadow_initialized) fed_shadow.deinit();
    if (consumeShadowTestFault(.normal_clone_feed)) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.document_append_committed,
            error.TestShadowFeedFailure,
        );
    }
    var shadow_stats: vt_emulator.FeedStats = .{};
    feedWithSkip(&fed_shadow, wire_frame_bytes, 0, wire_frame_bytes.len, frame_movement_segments.document_append.skip, &shadow_stats) catch |err| {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, accepted_write.accepted_bytes, scroll_commit, accepted_write.document_append_committed, err);
    };
    if (consumeShadowTestFault(.normal_clone_invalid)) fed_shadow.defer_sync_updates = true;

    if (!authoritativeShadowHasSteadyState(
        fed_shadow,
        previous_for_diff.autowrap,
        target.cursor_visible,
    )) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.document_append_committed,
            error.InvalidAuthoritativeShadowState,
        );
    }

    if (!targetMatches(fed_shadow, target, repaint_window)) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.document_append_committed,
            error.ShadowCrossCheckFailed,
        );
    }

    input.previous.deinit();
    input.previous.* = fed_shadow;
    fed_shadow_initialized = false;

    if (!frame_owed_tail) {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} reset={s}",
            .{ wire_frame_bytes.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.none), @tagName(movement.reset) },
        );
    }

    const reported_bytes = if (frame_owed_tail) switch (sink_result) {
        .partial => |partial| partial.accepted_bytes,
        .complete => accepted_write.accepted_bytes,
    } else accepted_write.accepted_bytes;
    return committed_result(
        reported_bytes,
        changed_cells,
        full_repaint,
        scroll_commit,
        accepted_write.document_append_committed,
        &target,
    );
}

fn committed_result(
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    document_append_committed: bool,
    target: *const vt_emulator.Grid,
) FrameCommitResult {
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .terminal_scroll_rows_committed = scroll_commit.physical_terminal_scroll_rows,
        .scroll_commit_receipt = scroll_commit,
        .document_append_committed = document_append_committed,
        .committed_cursor_row = target.cursor_row,
        .committed_cursor_col = target.cursor_col,
        .shadow_state = .committed,
        .next_invalidation = paint_plan.FrameInvalidationSet.empty(),
    };
}

fn composeWireFrame(
    wire_frame: *std.Io.Writer.Allocating,
    input: FrameCommitInput,
    previous_for_diff: *const vt_emulator.Grid,
    target: *const vt_emulator.Grid,
    repaint_window: paint_plan.FrameRepaintWindow,
    full_repaint: bool,
    movement: *const PreparedTerminalMovement,
) !usize {
    // RIS and startup modes precede synchronization; document bytes follow it.
    try wire_frame.writer.writeAll(movement.bytes[0..movement.sync_prefix_offset]);
    const prefix_start = wire_frame.written().len;
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026h");
    try wire_frame.writer.writeAll("\x1b[?25l");
    if (input.paste_events_transition == .disable) {
        try wire_frame.writer.writeAll(ui_terminal.paste_events_disable_with_fence_sequence);
    } else if (input.paste_events_transition == .fence_only) {
        try wire_frame.writer.writeAll(ui_terminal.theme_response_fence_query);
    }
    const prefix_len = wire_frame.written().len - prefix_start;
    try wire_frame.writer.writeAll(movement.bytes[movement.sync_prefix_offset..]);

    if (!repaint_window.isEmpty()) {
        // The pen and link the terminal holds: the model's until the first
        // band, which resets SGR and closes any link, and default after that.
        // Neither model takes the band bytes, so each band gets the terminal's
        // actual held style from here.
        var held_style = previous_for_diff.current_style;
        if (full_repaint) {
            var clear_baseline = try cloneAuthoritativeShadow(
                input.surface.alloc,
                previous_for_diff,
                target.cols,
                target.rows,
            );
            defer clear_baseline.deinit();

            // Each row is cleared and drawn before the next one, so a cut
            // leaves every row above the one it fell in whole, which the
            // frame after it trusts (`recoverPartialFrame`).
            for (repaint_window.ranges()) |range| {
                var row = range.top;
                while (row <= range.bottom) : (row += 1) {
                    const clear_start = wire_frame.written().len;
                    try writeBandClears(&wire_frame.writer, row, row);
                    try clear_baseline.feed(wire_frame.written()[clear_start..]);
                    // `writeBandClears` always starts with `\x1b[0m`, which
                    // resets SGR while leaving any active OSC 8 hyperlink open.
                    try vt_emulator.Grid.diffBandHoldingStyle(clear_baseline, target.*, row, row, .{ .hyperlink_id = held_style.hyperlink_id }, &wire_frame.writer);
                    held_style = .{};
                }
            }
        } else {
            for (repaint_window.ranges()) |range| {
                try vt_emulator.Grid.diffBandHoldingStyle(previous_for_diff.*, target.*, range.top, range.bottom, held_style, &wire_frame.writer);
                held_style = .{};
            }
        }
    }

    const foreground = input.foreground();
    try writeThemeForeground(&wire_frame.writer, foreground, colorAfterReset(movement.reset, foreground, input.previous.default_foreground));
    const background = input.background();
    try writeThemeBackground(&wire_frame.writer, background, colorAfterReset(movement.reset, background, input.previous.default_background));
    try writeCursorPosition(&wire_frame.writer, target.*);
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026l");
    if (target.cursor_visible) try wire_frame.writer.writeAll("\x1b[?25h");
    if (input.paste_events_transition == .enable) {
        try wire_frame.writer.writeAll(ui_terminal.paste_events_enable_sequence);
    }
    return prefix_len;
}

/// The default text color or background a frame takes the terminal to hold
/// before it writes the theme's: `recorded`, the one the committed shadow
/// says it has. After RIS that is unknown, since xterm, tmux, VTE, and kitty
/// keep an OSC 10 or 11 color over RIS and others drop it, so the frame sets
/// the theme's color again, or gives back the one fx set
/// (`tests/tla/theme/TerminalColors.tla` Ris, GivesBack, Shows).
fn colorAfterReset(reset: FrameReset, wanted: ?u24, recorded: ?u24) ?u24 {
    if (!reset.isRis() or wanted == null) return recorded;
    return null;
}

/// The default text color the active theme gives the terminal. A terminal
/// without colors, as under NO_COLOR, keeps its own.
pub fn themeForeground() ?u24 {
    return rgbValue(shared_theme.current().foreground);
}

/// The background the active theme gives the terminal, which a terminal
/// without colors keeps as its own.
pub fn themeBackground() ?u24 {
    return rgbValue(shared_theme.current().background);
}

fn rgbValue(color: anytype) ?u24 {
    if (!vt_emulator.colors_enabled) return null;
    const rgb = color orelse return null;
    return (@as(u24, rgb.r) << 16) | (@as(u24, rgb.g) << 8) | rgb.b;
}

/// Gives the terminal the theme's background when it differs from the one
/// the committed shadow says it has, as `writeThemeForeground` does for the
/// text color (`tests/tla/theme/TerminalColors.tla` Shows, GivesBack).
fn writeThemeBackground(writer: *std.Io.Writer, wanted: ?u24, terminal_has: ?u24) std.Io.Writer.Error!void {
    if (wanted == terminal_has) return;
    const color = wanted orelse return writer.writeAll(ui_terminal.background_reset_sequence);
    try ui_terminal.writeBackground(writer, .{ .r = @truncate(color >> 16), .g = @truncate(color >> 8), .b = @truncate(color) });
}

/// Gives the terminal the theme's default text color when it differs from
/// `terminal_has`, the color the committed shadow says the terminal has. The
/// shadow takes the color from these bytes only when the whole frame is
/// written, so a cut write sends it again. A theme without one writes
/// nothing, so its frames stay byte for byte what they were.
fn writeThemeForeground(writer: *std.Io.Writer, wanted: ?u24, terminal_has: ?u24) std.Io.Writer.Error!void {
    if (wanted == terminal_has) return;
    const color = wanted orelse return writer.writeAll(ui_terminal.foreground_reset_sequence);
    try ui_terminal.writeForeground(writer, .{ .r = @truncate(color >> 16), .g = @truncate(color >> 8), .b = @truncate(color) });
}

test "frames give the terminal a theme's foreground only when it has another" {
    const moon: u24 = 0xc8d3f5;
    var buf: [64]u8 = undefined;

    var writer: std.Io.Writer = .fixed(&buf);
    try writeThemeForeground(&writer, null, null);
    try writeThemeForeground(&writer, moon, moon);
    try std.testing.expectEqualStrings("", writer.buffered());

    try writeThemeForeground(&writer, moon, null);
    try std.testing.expectEqualStrings("\x1b]10;#c8d3f5\x1b\\", writer.buffered());

    writer = .fixed(&buf);
    try writeThemeForeground(&writer, null, moon);
    try std.testing.expectEqualStrings(ui_terminal.foreground_reset_sequence, writer.buffered());
}

test "a key that waits stops a frame before its write, which leaves the terminal and shadow as they were" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("new");
    var sink = TestSink{};
    defer sink.deinit(alloc);
    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);

    try std.testing.expectError(
        error.InputPending,
        flush_test_frame(&shadow, &sink, .{ .surface_shadow = target, .checkpoint = &checkpoint }),
    );
    try std.testing.expectEqual(@as(usize, 0), sink.write_calls);
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);
    try std.testing.expectEqual(@as(u21, ' '), shadow.cells[0].codepoint);

    // With no key waiting the same frame is written.
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(sink.bytes.items.len > 0);
}

test "a theme's foreground is sent until a whole frame commits it, never without colors, and again after RIS" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var themed = saved;
    themed.foreground = .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 };
    shared_theme.activate(themed);
    const osc10 = "\x1b]10;#c80df5\x1b\\";

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    const texts = [_][]const u8{ "one", "two", "three", "four", "five" };
    var targets: [texts.len]vt_emulator.Grid = undefined;
    for (&targets, texts) |*target, text| {
        target.* = try vt_emulator.Grid.init(alloc, 8, 4);
        try target.feed(text);
    }
    defer for (&targets) |*target| target.deinit();

    // A write cut before its color leaves the shadow without it, so the
    // next frame sends it again.
    var cut_sink = TestSink{ .fail_after_prefix = 4 };
    defer cut_sink.deinit(alloc);
    const cut = try flush_test_frame(&shadow, &cut_sink, .{ .surface_shadow = targets[0] });
    try std.testing.expect(!cut.is_committed());
    try std.testing.expectEqual(@as(?u24, null), shadow.default_foreground);

    var sink = TestSink{};
    defer sink.deinit(alloc);
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = targets[1] })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, osc10) != null);
    try std.testing.expectEqual(@as(?u24, 0xc80df5), shadow.default_foreground);

    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = targets[2] })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]10;") == null);

    // A terminal may drop the color at RIS, so a RIS frame sends it again,
    // with or without paste events.
    var reset_plan = testPlan();
    reset_plan.reset_terminal = true;
    for ([_]bool{ true, false }) |paste_events| {
        sink.bytes.clearRetainingCapacity();
        try std.testing.expect((try flush_test_frame(&shadow, &sink, .{
            .plan = reset_plan,
            .surface_shadow = targets[3],
            .history_reset_uses_ris = true,
            .paste_events_enabled = paste_events,
        })).is_committed());
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, osc10) != null);
        try std.testing.expectEqual(@as(?u24, 0xc80df5), shadow.default_foreground);
    }

    // Without colors the terminal keeps its own text color.
    defer vt_emulator.colors_enabled = true;
    vt_emulator.colors_enabled = false;
    var plain = try vt_emulator.Grid.init(alloc, 8, 4);
    defer plain.deinit();
    var plain_sink = TestSink{};
    defer plain_sink.deinit(alloc);
    try std.testing.expect((try flush_test_frame(&plain, &plain_sink, .{ .surface_shadow = targets[4] })).is_committed());
    try std.testing.expect(std.mem.find(u8, plain_sink.bytes.items, "\x1b]10;") == null);
}

test "a frame that shows another theme gives the terminal that theme's background, and the next one gives its own back" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var plain = saved;
    plain.background = null;
    plain.foreground = null;
    shared_theme.activate(plain);

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("same");

    var sink = TestSink{};
    defer sink.deinit(alloc);
    const previewed: ScreenColors = .{ .foreground = 0x102030, .background = 0x0b3d0b };
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target, .screen_colors = previewed })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]11;#0b3d0b\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]10;#102030\x1b\\") != null);
    try std.testing.expectEqual(@as(?u24, 0x0b3d0b), shadow.default_background);

    // The same cells without the preview still go out, to give the
    // terminal its own colors back.
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, ui_terminal.background_reset_sequence) != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, ui_terminal.foreground_reset_sequence) != null);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_background);
}

test "a frame whose only change is the theme's text color still sends it" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var plain = saved;
    plain.foreground = null;
    shared_theme.activate(plain);

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("same");
    var sink = TestSink{};
    defer sink.deinit(alloc);
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());

    // The same cells in a theme with a text color: the color goes out.
    var themed = plain;
    themed.foreground = .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 };
    shared_theme.activate(themed);
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]10;#c80df5\x1b\\") != null);
    try std.testing.expectEqual(@as(?u24, 0xc80df5), shadow.default_foreground);

    // Back to a theme without one: the terminal gets its own color back.
    shared_theme.activate(plain);
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, ui_terminal.foreground_reset_sequence) != null);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_foreground);

    // With nothing changed, the frame is still skipped.
    sink.bytes.clearRetainingCapacity();
    _ = try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target });
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);
}

test "a frame with a background theme sets the terminal's background, and a theme without one gives it back" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const holly = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{});
    const plain = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\" }", .{});
    const osc11 = "\x1b]11;#0b3d0b\x1b\\";
    const osc111 = "\x1b]111\x1b\\";

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("holly");
    var sink = TestSink{};
    defer sink.deinit(alloc);

    shared_theme.activate(holly);
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, osc11) != null);
    try std.testing.expectEqual(@as(?u24, 0x0b3d0b), shadow.default_background);

    // The terminal has it now, so the next frame sends nothing.
    sink.bytes.clearRetainingCapacity();
    _ = try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target });
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);

    shared_theme.activate(plain);
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, osc111) != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]11;") == null);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_background);

    // A terminal may drop the background at RIS, as the fx app's reattach
    // does, so a RIS frame sets the theme's again.
    shared_theme.activate(holly);
    _ = try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target });
    var reset_plan = testPlan();
    reset_plan.reset_terminal = true;
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .plan = reset_plan, .surface_shadow = target, .history_reset_uses_ris = true })).is_committed());
    const ris = std.mem.find(u8, sink.bytes.items, "\x1bc") orelse return error.TestExpectedRis;
    const set = std.mem.find(u8, sink.bytes.items, osc11) orelse return error.TestExpectedBackground;
    try std.testing.expect(set > ris);

    // Without colors the terminal keeps its own background.
    defer vt_emulator.colors_enabled = true;
    vt_emulator.colors_enabled = false;
    var plain_shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer plain_shadow.deinit();
    sink.bytes.clearRetainingCapacity();
    _ = try flush_test_frame(&plain_shadow, &sink, .{ .surface_shadow = target });
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]11;") == null);
}

test "a frame that keeps the terminal's background draws its cells and sets no background" {
    // A read of the terminal's own background waits to ask, so the frame
    // leaves the terminal its color (`theme_monitor.Monitor.keepsTerminalBackground`).
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const holly = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{});
    const osc11 = "\x1b]11;#0b3d0b\x1b\\";

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("holly");
    var sink = TestSink{};
    defer sink.deinit(alloc);

    shared_theme.activate(holly);
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target, .keep_terminal_background = true })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "hi") != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]11") == null);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_background);

    // With no cell to change, a frame that still keeps it sends nothing.
    sink.bytes.clearRetainingCapacity();
    _ = try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target, .keep_terminal_background = true });
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);

    // Once the read's query is out, a frame gives the terminal the theme's
    // background, also with no cell to change.
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, osc11) != null);
    try std.testing.expectEqual(@as(?u24, 0x0b3d0b), shadow.default_background);
}

test "a RIS frame to a theme without colors gives back the background and text color fx set" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer shared_theme.activate(saved);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const holly = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\", \"colors\": { \"foreground\": \"#f4f0e0\" } }", .{});
    const plain = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\" }", .{});

    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("holly");
    var sink = TestSink{};
    defer sink.deinit(alloc);
    shared_theme.activate(holly);
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .surface_shadow = target })).is_committed());

    // xterm, tmux, VTE, and kitty keep OSC 10 and 11 colors over RIS.
    shared_theme.activate(plain);
    var reset_plan = testPlan();
    reset_plan.reset_terminal = true;
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .plan = reset_plan, .surface_shadow = target, .history_reset_uses_ris = true })).is_committed());
    const ris = std.mem.find(u8, sink.bytes.items, "\x1bc") orelse return error.TestExpectedRis;
    const background = std.mem.find(u8, sink.bytes.items, ui_terminal.background_reset_sequence) orelse return error.TestExpectedBackgroundReset;
    const foreground = std.mem.find(u8, sink.bytes.items, ui_terminal.foreground_reset_sequence) orelse return error.TestExpectedForegroundReset;
    try std.testing.expect(background > ris);
    try std.testing.expect(foreground > ris);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_background);
    try std.testing.expectEqual(@as(?u24, null), shadow.default_foreground);

    // A terminal that never had fx's colors gets no reset after RIS.
    sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flush_test_frame(&shadow, &sink, .{ .plan = reset_plan, .surface_shadow = target, .history_reset_uses_ris = true })).is_committed());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, ui_terminal.background_reset_sequence) == null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, ui_terminal.foreground_reset_sequence) == null);
}

fn recoverPartialFrame(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    wire_frame: []const u8,
    sink_accepted: usize,
    cut_write: CutWrite,
    accepted_write: AcceptedFrameWrite,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    frame_movement_segments: FrameMovementSegments,
    target: *const vt_emulator.Grid,
) !FrameCommitResult {
    const nothing_to_clean = cut_write.cleanup == null;
    const cleanup = cut_write.cleanup orelse &.{};
    const cleanup_result: FrameSinkWriteResult = if (nothing_to_clean)
        .complete
    else
        input.sink.write_frame(input.sink.ctx, input.metrics, cleanup);
    const cleanup_accepted = if (nothing_to_clean) 0 else acceptedBytesForSinkResult(cleanup, cleanup_result) catch {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s}",
            .{ wire_frame.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.failed) },
        );
        return error.TerminalSyncRecoveryFailed;
    };
    switch (cleanup_result) {
        .complete => {},
        .partial => |partial| owed: {
            // A busy terminal takes the rest later: the sink writes it before
            // any later byte (the commit below traces `cleanup=owed`).
            if (partial.err == error.WouldBlock) {
                if (input.sink.owe_bytes) |owe| {
                    if (owe(input.sink.ctx, cleanup[cleanup_accepted..])) break :owed;
                }
            }
            debug_trace.logf(
                "frame_commit",
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} cleanup_accepted={d} err={t}",
                .{ wire_frame.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.failed), cleanup_accepted, partial.err },
            );
            // The window is gone, so nothing can repair the frame: fx closes
            // as a hang-up does.
            if (partial.err == error.TerminalHungUp) {
                debug_trace.logf(
                    "frame_commit",
                    "frame dropped: the terminal hung up during its write accepted_bytes={d} bytes={d}",
                    .{ accepted_write.accepted_bytes, wire_frame.len },
                );
                return error.TerminalHungUp;
            }
            // Any other failure leaves the terminal in a state nothing can
            // repair.
            return error.TerminalSyncRecoveryFailed;
        },
    }
    // A frame that resets the terminal replays the whole flow, and while the
    // reset is pending every next frame replays it all again from the start:
    // on a terminal that cannot take it in one write that never ends. A
    // terminal that would block keeps a cut redraw's unsent tail owed
    // instead, so the redraw lands whole (`owe_frame_bytes` above;
    // `tests/tla/flow_ledger/FlowLedger.tla` ResizeCut, RedrawDrain). fx gets
    // here only when it cannot keep that tail, and then a cut redraw ends
    // fx, after its cleanup went out or is owed; only fill and live frames
    // recover from a cut.
    if (input.surface.plan.reset_terminal) {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} reset_cut=true",
            .{ wire_frame.len, accepted_write.accepted_bytes },
        );
        return error.TerminalRedrawCut;
    }
    // The shadow becomes what the terminal holds: the bytes it took, then
    // the cleanup. The next frame is a diff against it, so it sends only
    // what the terminal did not take, and a frame larger than one write
    // still reaches the terminal, a part each time it reads
    // (`tests/tla/flow_ledger/FlowLedger.tla` BusyFrame, CutRepaired).
    shadowAfterCut(
        input.surface.alloc,
        input.previous,
        target,
        wire_frame,
        cut_write,
        frame_movement_segments.document_append.skip,
    ) catch |err| {
        // Only running out of memory, or bytes fx itself got wrong, stop the
        // shadow from following what the terminal took. Without the shadow
        // nothing can tell which rows the terminal holds, and repainting
        // them all on a terminal this busy is cut again without end, so fx
        // ends as a cut redraw does.
        debug_trace.logf(
            "frame_commit",
            "cut shadow feed failed err={t} accepted_bytes={d} bytes={d}: fx stops",
            .{ err, accepted_write.accepted_bytes, wire_frame.len },
        );
        return error.TerminalCutShadowLost;
    };
    const append = frame_movement_segments.document_append;
    const accepted_bytes = accepted_write.accepted_bytes;
    const cut: FrameCut = if (append.hasBytes() and accepted_bytes <= append.start)
        .before_document_append
    else if (append.hasBytes() and accepted_bytes <= append.document_start)
        .document_clear
    else if (append.hasBytes() and accepted_bytes < append.end)
        .document_append
    else if (accepted_bytes < frame_movement_segments.movement_end)
        .after_document_append
    else
        .paint;
    // A cut inside the history append is a partial write like any other:
    // the rows that scrolled are counted from the bytes the terminal took
    // (`attributeAcceptedTerminalScrollRows`), always a prefix of the
    // history, and the rows after them stay owed
    // (`tests/tla/flow_ledger/FlowLedger.tla` FramePartial).
    debug_trace.logf(
        "frame_commit",
        "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} append_interrupted={s} cleanup={s}",
        .{
            wire_frame.len,
            accepted_write.accepted_bytes,
            accepted_write.applied_scroll_rows,
            if (accepted_write.document_append_interrupted) "true" else "false",
            @tagName(if (nothing_to_clean) CleanupState.none else if (cleanup_accepted == cleanup.len) CleanupState.complete else CleanupState.owed),
        },
    );
    return retry_result(
        .terminal_partial_write,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .partial_write,
        changed_cells,
        full_repaint,
        sink_accepted + cleanup_accepted,
        accepted_write.document_append_committed,
        cut,
    );
}

/// What the terminal got from a cut frame: its first `frame_taken` bytes,
/// and then `cleanup`, if fx writes one. The sink writes exactly `cleanup`
/// and the shadow takes exactly these bytes, so the shadow holds what the
/// terminal holds.
const CutWrite = struct {
    /// The frame's bytes the terminal holds. A cut never splits a character:
    /// the cleanup sends the rest of the one the cut fell inside first, so
    /// the terminal shows the character the frame meant, and the frame
    /// counts those bytes as taken.
    frame_taken: usize,
    /// The rest of that character, then the recovery bytes. A busy terminal
    /// that took none of the frame gets none.
    cleanup: ?[]const u8,
    character_rest_len: usize,

    /// The cleanup's bytes after the rest of the cut character.
    fn recovery(self: CutWrite) []const u8 {
        const cleanup = self.cleanup orelse return &.{};
        return cleanup[self.character_rest_len..];
    }
};

fn cutWrite(
    buf: *CutCleanupBuffer,
    wire: []const u8,
    sink_accepted: usize,
    sink_err: anyerror,
    synchronized_update: bool,
    expected_autowrap: bool,
) CutWrite {
    // A busy terminal that took none of the frame is as the bytes before it
    // left it: there is nothing to clean up, and its cleanup would only go
    // out after bytes it still owes. Any other failure still writes the
    // cleanup, whose own failure ends fx.
    if (sink_accepted == 0 and sink_err == error.WouldBlock) {
        return .{ .frame_taken = 0, .cleanup = null, .character_rest_len = 0 };
    }
    const character_rest = cutCharacterRest(wire, sink_accepted);
    return .{
        .frame_taken = sink_accepted + character_rest.len,
        .cleanup = cutCleanupWith(buf, character_rest, synchronized_update, expected_autowrap),
        .character_rest_len = character_rest.len,
    };
}

/// Makes the shadow what the terminal got from a cut frame (`CutWrite`):
/// the frame's first bytes, fed to a clone at `target`'s size, then the
/// recovery bytes of its cleanup. A terminal that took none of the frame
/// holds what it held, at its old size, so only a cleanup reaches the shadow.
fn shadowAfterCut(
    alloc: Allocator,
    authoritative: *vt_emulator.Grid,
    target: *const vt_emulator.Grid,
    wire: []const u8,
    cut_write: CutWrite,
    skip: ?WireSkip,
) !void {
    if (consumeShadowTestFault(.cut_feed)) return error.OutOfMemory;
    if (cut_write.frame_taken == 0) {
        try authoritative.feed(cut_write.recovery());
        return;
    }
    var fed = try cloneAuthoritativeShadow(alloc, authoritative, target.cols, target.rows);
    errdefer fed.deinit();
    var stats: vt_emulator.FeedStats = .{};
    try feedWithSkip(&fed, wire, 0, cut_write.frame_taken, skip, &stats);
    try fed.feed(cut_write.recovery());
    authoritative.deinit();
    authoritative.* = fed;
}

fn retry_result(
    state: ShadowCommitState,
    plan: paint_plan.PaintPlan,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    repaint_window: paint_plan.FrameRepaintWindow,
    reason: paint_plan.FrameInvalidationReason,
    changed_cells: usize,
    full_repaint: bool,
    bytes_written: usize,
    document_append_applied: bool,
    cut: ?FrameCut,
) FrameCommitResult {
    std.debug.assert(!state.is_committed());
    var next_invalidation = repaint_window.retryInvalidations(reason);
    if (next_invalidation.isEmpty()) {
        const band = paint_plan.paintedContentBand(plan);
        std.debug.assert(!band.isEmpty());
        next_invalidation.replaceWith(.{
            .reason = reason,
            .top = band.top,
            .bottom = band.bottom,
        });
    }
    std.debug.assert(next_invalidation.len == 1);
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .terminal_scroll_rows_committed = scroll_commit.physical_terminal_scroll_rows,
        .scroll_commit_receipt = scroll_commit,
        .document_append_committed = document_append_applied,
        .committed_cursor_row = 0,
        .committed_cursor_col = 0,
        .shadow_state = state,
        .next_invalidation = next_invalidation,
        .cut = cut,
    };
}

/// A UTF-8 character is at most 4 bytes, so a cut leaves at most 3 of it.
const max_character_rest_bytes = 3;
/// The longest `recoveryBytes`.
const max_recovery_bytes = 32;

comptime {
    for ([_]bool{ true, false }) |sync| for ([_]bool{ true, false }) |autowrap| {
        if (recoveryBytes(sync, autowrap).len > max_recovery_bytes) @compileError("raise max_recovery_bytes");
    };
}

/// The bytes of `wire` after `accepted` that finish the UTF-8 character the
/// cut at `accepted` fell inside, or none when the cut fell between
/// characters.
fn cutCharacterRest(wire: []const u8, accepted: usize) []const u8 {
    if (accepted == 0 or accepted >= wire.len) return wire[0..0];
    var start = accepted;
    while (start > 0 and accepted - start < max_character_rest_bytes and wire[start - 1] & 0xc0 == 0x80) start -= 1;
    if (start == 0) return wire[0..0];
    const length = std.unicode.utf8ByteSequenceLength(wire[start - 1]) catch return wire[0..0];
    const end = @min(start - 1 + length, wire.len);
    // Only continuation bytes finish it: a lead byte followed by anything
    // else, such as `\xe2\r\n`, is a broken character, not a split one.
    var rest_end = accepted;
    while (rest_end < end and wire[rest_end] & 0xc0 == 0x80) rest_end += 1;
    return wire[accepted..rest_end];
}

test "cutCharacterRest finishes only a character the cut split" {
    try std.testing.expectEqualStrings("", cutCharacterRest("abc", 1));
    try std.testing.expectEqualStrings("\x81", cutCharacterRest("e\xcc\x81x", 2));
    try std.testing.expectEqualStrings("\x95\x8c", cutCharacterRest("\xe7\x95\x8cx", 1));
    try std.testing.expectEqualStrings("\x8c", cutCharacterRest("\xe7\x95\x8cx", 2));
    try std.testing.expectEqualStrings("", cutCharacterRest("\xe7\x95\x8cx", 3));
    try std.testing.expectEqualStrings("", cutCharacterRest("\x1b[0m", 2));
    try std.testing.expectEqualStrings("\x81", cutCharacterRest("\xc3\x81x", 1));
    try std.testing.expectEqualStrings("\x9f\x98\x80", cutCharacterRest("\xf0\x9f\x98\x80x", 1));
    try std.testing.expectEqualStrings("\x80", cutCharacterRest("\xf0\x9f\x98\x80x", 3));
}

test "cutCharacterRest takes no byte after a lead byte that is not a continuation byte" {
    // A broken character before a line end: the cleanup must not carry the
    // line end, which the frame did not write yet.
    try std.testing.expectEqualStrings("", cutCharacterRest("ab\xe2\r\ncd", 3));
    try std.testing.expectEqualStrings("\x83", cutCharacterRest("\xe2\x83\r\n", 1));
    try std.testing.expectEqualStrings("", cutCharacterRest("\xf0\x9f\x1b[0m", 2));
}

pub const CutCleanupBuffer = [max_character_rest_bytes + max_recovery_bytes]u8;

/// The bytes that end a write a busy terminal cut, so the next bytes find it
/// in its ground state: the rest of the character the cut split, if any,
/// then CAN and the resets (`recoveryBytes`). A frame commit sends them
/// after a cut frame (`recoverPartialFrame`); so does a full-screen paint
/// written outside it, such as the approval screen.
pub fn cutCleanup(buf: *CutCleanupBuffer, wire: []const u8, accepted: usize, synchronized_update: bool, expected_autowrap: bool) []const u8 {
    return cutCleanupWith(buf, cutCharacterRest(wire, accepted), synchronized_update, expected_autowrap);
}

fn cutCleanupWith(buf: *CutCleanupBuffer, character_rest: []const u8, synchronized_update: bool, expected_autowrap: bool) []const u8 {
    const recovery = recoveryBytes(synchronized_update, expected_autowrap);
    @memcpy(buf[0..character_rest.len], character_rest);
    @memcpy(buf[character_rest.len..][0..recovery.len], recovery);
    return buf[0 .. character_rest.len + recovery.len];
}

fn recoveryBytes(synchronized_update: bool, expected_autowrap: bool) []const u8 {
    if (synchronized_update) {
        return if (expected_autowrap)
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?25h"
        else
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?7l\x1b[?25h";
    }
    return if (expected_autowrap)
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?25h"
    else
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?7l\x1b[?25h";
}

fn acceptedBytesForSinkResult(bytes: []const u8, result: FrameSinkWriteResult) !usize {
    return switch (result) {
        .complete => bytes.len,
        .partial => |partial| if (partial.accepted_bytes <= bytes.len)
            partial.accepted_bytes
        else
            error.InvalidFrameSinkProgress,
    };
}

fn acceptedFrameWrite(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    sink_result: FrameSinkWriteResult,
    document_append_range: DocumentAppendWireRange,
    frame_movement_segments: FrameMovementSegments,
    complete_scroll_attribution: ?FrameScrollAttribution,
) !AcceptedFrameWrite {
    const accepted_bytes = try acceptedBytesForSinkResult(wire_frame, sink_result);
    const scroll_attribution = if (complete_scroll_attribution != null and accepted_bytes == wire_frame.len)
        complete_scroll_attribution.?
    else
        try attributeAcceptedTerminalScrollRows(
            alloc,
            authoritative,
            target_cols,
            target_rows,
            wire_frame,
            accepted_bytes,
            frame_movement_segments,
        );
    return .{
        .accepted_bytes = accepted_bytes,
        .applied_scroll_rows = scroll_attribution.totalScrollRows(),
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_range.committed(accepted_bytes),
        .document_append_interrupted = document_append_range.interrupted(accepted_bytes),
    };
}

fn validateFrameScrollAttribution(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    frame_movement_segments: FrameMovementSegments,
    movement_rows: frame_scroll_plan.TerminalMovementRows,
) !FrameScrollAttribution {
    const attribution = try attributeAcceptedTerminalScrollRows(
        alloc,
        authoritative,
        target_cols,
        target_rows,
        wire_frame,
        wire_frame.len,
        frame_movement_segments,
    );
    if (attribution.neutralScrollRows() != 0 or
        attribution.document_append_scroll_rows != movement_rows.materialized_scroll_rows or
        attribution.alignment_scroll_rows != movement_rows.alignment_scroll_rows or
        attribution.totalScrollRows() != movement_rows.emittedScrollRows())
    {
        return error.InvalidFrameScrollPlan;
    }
    return attribution;
}

fn attributeAcceptedTerminalScrollRows(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    accepted_bytes: usize,
    frame_movement_segments: FrameMovementSegments,
) !FrameScrollAttribution {
    const accepted_len = @min(accepted_bytes, wire_frame.len);
    if (accepted_len == 0) return .{};
    var simulated = try cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows);
    defer simulated.deinit();
    var attribution: FrameScrollAttribution = .{};
    var cursor: usize = 0;

    const document_append = frame_movement_segments.document_append;
    if (document_append.hasBytes()) {
        const segment_start = @min(document_append.start, accepted_len);
        try feedNeutralAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_start,
            frame_movement_segments,
            &attribution,
        );
        cursor = segment_start;
        const segment_end = @min(document_append.end, accepted_len);
        try feedAttributionRangeSkipping(
            &simulated,
            wire_frame,
            cursor,
            segment_end,
            .document_append,
            document_append.skip,
            &attribution,
        );
        cursor = segment_end;
    }

    const alignment_scroll = frame_movement_segments.alignment_scroll;
    if (alignment_scroll.hasBytes()) {
        const segment_start = @min(alignment_scroll.start, accepted_len);
        try feedNeutralAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_start,
            frame_movement_segments,
            &attribution,
        );
        cursor = segment_start;
        const segment_end = @min(alignment_scroll.end, accepted_len);
        try feedAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_end,
            .alignment_scroll,
            &attribution,
        );
        cursor = segment_end;
    }

    try feedNeutralAttributionRange(
        &simulated,
        wire_frame,
        cursor,
        accepted_len,
        frame_movement_segments,
        &attribution,
    );
    return attribution;
}

fn feedNeutralAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    frame_movement_segments: FrameMovementSegments,
    attribution: *FrameScrollAttribution,
) !void {
    var cursor = start;
    if (cursor < @min(end, frame_movement_segments.movement_start)) {
        const control_end = @min(end, frame_movement_segments.movement_start);
        try feedAttributionRange(simulated, wire_frame, cursor, control_end, .control_prefix, attribution);
        cursor = control_end;
    }
    if (cursor < @min(end, frame_movement_segments.movement_end)) {
        const movement_gap_end = @min(end, frame_movement_segments.movement_end);
        try feedAttributionRange(simulated, wire_frame, cursor, movement_gap_end, .movement_gap, attribution);
        cursor = movement_gap_end;
    }
    if (cursor < end) {
        try feedAttributionRange(simulated, wire_frame, cursor, end, .paint_tail, attribution);
    }
}

fn feedAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    bucket: ScrollAttributionBucket,
    attribution: *FrameScrollAttribution,
) !void {
    return feedAttributionRangeSkipping(simulated, wire_frame, start, end, bucket, null, attribution);
}

fn feedAttributionRangeSkipping(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    bucket: ScrollAttributionBucket,
    skip: ?WireSkip,
    attribution: *FrameScrollAttribution,
) !void {
    if (end <= start) return;
    var stats: vt_emulator.FeedStats = .{};
    try feedWithSkip(simulated, wire_frame, start, end, skip, &stats);
    switch (bucket) {
        .control_prefix => attribution.control_prefix_scroll_rows +|= stats.scroll_rows,
        .document_append => attribution.document_append_scroll_rows +|= stats.scroll_rows,
        .alignment_scroll => attribution.alignment_scroll_rows +|= stats.scroll_rows,
        .movement_gap => attribution.movement_gap_scroll_rows +|= stats.scroll_rows,
        .paint_tail => attribution.paint_tail_scroll_rows +|= stats.scroll_rows,
    }
}

/// Whether `shadow` holds none of the state that a frame, or a write cut
/// inside one, can leave and that the next frame's `cloneAuthoritativeShadow`
/// does not carry: a parser inside a sequence or a character, an open
/// synchronized update, a changed autowrap or cursor mode, or a presentation.
fn authoritativeShadowHasSteadyState(
    shadow: vt_emulator.Grid,
    expected_autowrap: bool,
    expected_cursor_visible: bool,
) bool {
    return !shadow.defer_sync_updates and
        shadow.atControlSequenceBoundary() and
        shadow.autowrap == expected_autowrap and
        shadow.cursor_visible == expected_cursor_visible and
        shadow.current_style.eql(.{});
}

pub fn cloneAuthoritativeShadow(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
) !vt_emulator.Grid {
    var next = try authoritative.clone(alloc);
    errdefer next.deinit();
    try next.copySavedNormalScreenFrom(authoritative.*);
    try next.resize(target_cols, target_rows);
    next.defer_sync_updates = false;
    next.autowrap = authoritative.autowrap;
    next.cursor_row = @min(@max(authoritative.cursor_row, 1), target_rows);
    next.cursor_col = @min(@max(authoritative.cursor_col, 1), target_cols);
    next.cursor_visible = authoritative.cursor_visible;
    next.pending_wrap = authoritative.pending_wrap;
    try next.copyPresentationStateFrom(authoritative.*);
    return next;
}

test "authoritative shadow clone retains the normal buffer during an alternate screen" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 12, 3);
    defer previous.deinit();

    try previous.feed("normal");
    try previous.feed("\x1b[?1049h");
    try previous.feed("alternate");

    var cloned = try cloneAuthoritativeShadow(std.testing.allocator, &previous, 12, 3);
    defer cloned.deinit();
    try cloned.feed("\x1b[?1049l");

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    try cloned.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("normal", row.items);
}

test "normal-screen transition precedes document movement in the prepared shadow" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("normal");
    try previous.feed("\x1b[?1049h");
    try previous.feed("alternate");

    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "doc",
        .start_row = 2,
        .start_col = 1,
    };
    const transition: FrameTerminalTransition = .{
        .restore_normal_screen = .{ .mouse_tracking_active = true },
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        document_append,
        0,
        0,
        8,
        4,
        0,
        transition,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    const restore = ui_terminal.alternateScreenFrameRestoreSequence(true, false);
    try std.testing.expectEqualStrings(
        restore,
        movement.bytes[movement.segments.terminal_transition.start..movement.segments.terminal_transition.end],
    );
    try std.testing.expectEqual(
        movement.segments.terminal_transition.end,
        movement.segments.document_append.start,
    );

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    try movement.post_movement.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("normal", row.items);
    row.clearRetainingCapacity();
    try movement.post_movement.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("doc", row.items);
}

fn feedCanonicalScroll(shadow: *vt_emulator.Grid, target_rows: u16, accepted_scroll_rows: u16) !void {
    var scroll: std.Io.Writer.Allocating = .init(shadow.alloc);
    defer scroll.deinit();
    try writeTerminalScroll(&scroll.writer, accepted_scroll_rows, target_rows);
    try shadow.feed(scroll.written());
}

fn repairAcceptedScroll(
    alloc: Allocator,
    authoritative: *vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    accepted_scroll_rows: u16,
) !void {
    if (accepted_scroll_rows == 0) return;
    if (consumeShadowTestFault(.repair_resize)) return error.ShadowScrollRepairFailed;

    var repaired = cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows) catch
        return error.ShadowScrollRepairFailed;
    errdefer repaired.deinit();
    repaired.cursor_visible = true;
    repaired.sync_active = false;
    if (consumeShadowTestFault(.repair_canonical_feed)) return error.ShadowScrollRepairFailed;
    feedCanonicalScroll(&repaired, target_rows, accepted_scroll_rows) catch
        return error.ShadowScrollRepairFailed;
    if (!authoritativeShadowHasSteadyState(repaired, authoritative.autowrap, true)) {
        return error.ShadowScrollRepairFailed;
    }

    authoritative.deinit();
    authoritative.* = repaired;
}

fn shadowFeedFailedWithRepair(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    bytes_written: usize,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    document_append_committed: bool,
    err: anyerror,
) !FrameCommitResult {
    debug_trace.logf(
        "frame_commit",
        "shadow_feed_failed bytes={d} changed_cells={d} full_repaint={s} err={t}",
        .{ bytes_written, changed_cells, if (full_repaint) "true" else "false", err },
    );
    try repairAcceptedScroll(
        input.surface.alloc,
        input.previous,
        input.surface.plan.layout.cols,
        input.surface.plan.layout.rows,
        scroll_commit.physical_terminal_scroll_rows,
    );
    return retry_result(
        .shadow_feed_failed,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .shadow_feed_failure,
        changed_cells,
        full_repaint,
        bytes_written,
        document_append_committed,
        null,
    );
}

fn consumeShadowTestFault(fault: ShadowTestFault) bool {
    if (!builtin.is_test) return false;
    if (shadow_test_fault != fault) return false;
    shadow_test_fault = .none;
    return true;
}

fn invalidationRequiresFullRepaint(set: paint_plan.FrameInvalidationSet) bool {
    for (set.ranges()) |range| {
        switch (range.reason) {
            // A cut's retry is a diff because the shadow holds what the terminal
            // took (`recoverPartialFrame`), and a scroll is a diff because
            // `movement.post_movement` holds the shifted screen.
            .reserved_gap_clear, .owned_band_change, .partial_write, .screen_recolor, .terminal_scroll => {},
            .resize,
            .viewport_reanchor,
            .external_clear,
            .shadow_feed_failure,
            => return true,
        }
    }
    return false;
}

fn writeBandClears(out: *std.Io.Writer, top: u16, bottom: u16) !void {
    try out.writeAll("\x1b[0m");
    var row = top;
    while (row <= bottom) : (row += 1) {
        try out.print("\x1b[{d};1H\x1b[2K", .{row});
    }
}

fn writeTerminalScroll(out: *std.Io.Writer, scroll_rows: u16, bottom_row: u16) !void {
    if (scroll_rows == 0 or bottom_row == 0) return;
    try out.print("\x1b[{d};1H", .{bottom_row});
    var row: u16 = 0;
    while (row < scroll_rows) : (row += 1) {
        try out.writeByte('\n');
    }
}

fn writeDocumentAppendClear(
    out: *std.Io.Writer,
    start_row: u16,
    start_col: u16,
    target_cols: u16,
    target_rows: u16,
) !void {
    try out.writeAll("\x1b[0m");
    if (start_row == 1 and start_col == 1) {
        // Never issue ED 0 (`ESC[0J`) at row 1, col 1: tmux treats
        // `(1, 1) + ESC[0J` as `ESC[2J` and pushes visible rows into
        // scrollback. Erase row 1 with EL 0, then rows 2..bottom with ED 0.
        try out.writeAll("\x1b[K");
        if (target_rows > 1) {
            try out.writeAll("\x1b[2;1H\x1b[0J\x1b[1;1H");
        }
        return;
    }
    if (start_col < target_cols) {
        try out.writeAll("\x1b[0J");
        return;
    }
    if (start_row == target_rows) return;
    try out.print(
        "\x1b[{d};1H\x1b[0J\x1b[{d};{d}H",
        .{ start_row + 1, start_row, start_col },
    );
}

pub fn prepareTerminalMovementForFrame(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
    alignment_clear_start_row: u16,
    terminal_transition: FrameTerminalTransition,
    reset: FrameReset,
    presentation: frame_surface.FramePresentation,
) !PreparedTerminalMovement {
    if (document_append.reset_replay and (planned_scroll_rows != 0 or reset == .none)) {
        return error.InvalidFrameScrollPlan;
    }
    var post_movement = try cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows);
    errdefer post_movement.deinit();

    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();

    const transition_segment = try appendTerminalTransition(
        &bytes,
        &post_movement,
        terminal_transition,
    );
    const sync_prefix_offset = try appendFrameReset(&bytes, &post_movement, reset);

    const document_movement = try appendDocumentMovement(
        &bytes,
        &post_movement,
        document_append,
        target_cols,
        target_rows,
        presentation,
    );
    errdefer if (document_movement.presented_resume_bytes.len > 0) alloc.free(document_movement.presented_resume_bytes);

    const movement_rows = try resolveTerminalMovementRows(
        planned_scroll_rows,
        document_movement.segment.scroll_rows,
        non_deferable_scroll_rows,
        document_append.reset_replay,
        authoritative.cols,
        authoritative.rows,
        target_cols,
        target_rows,
    );
    const requested_alignment_rows =
        planned_scroll_rows -| document_movement.segment.scroll_rows;
    const deferred_alignment_rows =
        requested_alignment_rows -| movement_rows.alignment_scroll_rows;
    if (deferred_alignment_rows > 0) {
        debug_trace.logf(
            "frame_commit",
            "alignment_scroll_deferred rows={d} source={d}x{d} target={d}x{d}",
            .{
                deferred_alignment_rows,
                authoritative.cols,
                authoritative.rows,
                target_cols,
                target_rows,
            },
        );
    }
    const alignment_segment = try appendAlignmentScroll(
        &bytes,
        &post_movement,
        movement_rows.alignment_scroll_rows,
        target_rows,
        if (document_movement.segment.hasBytes()) 0 else alignment_clear_start_row,
    );

    return .{
        .bytes = try bytes.toOwnedSlice(),
        .post_movement = post_movement,
        .document_append_start = document_movement.segment.start,
        .document_append_end = document_movement.segment.end,
        .segments = .{
            .terminal_transition = transition_segment,
            .document_append = document_movement.segment,
            .alignment_scroll = alignment_segment,
        },
        .scroll_rows = movement_rows,
        .terminal_transition = terminal_transition,
        .reset = reset,
        .sync_prefix_offset = sync_prefix_offset,
        .reset_replay = document_append.reset_replay,
        .source_rows = authoritative.rows,
        .source_cols = authoritative.cols,
        .target_rows = target_rows,
        .target_cols = target_cols,
        .presentation = presentation,
        .presented_resume_bytes = document_movement.presented_resume_bytes,
    };
}

fn appendFrameReset(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    reset: FrameReset,
) !usize {
    if (reset == .none) return 0;
    const start = bytes.written().len;
    var sync_prefix_offset: usize = 0;
    if (reset.isRis()) {
        try bytes.writer.writeAll("\x1bc");
        try bytes.writer.writeAll(ui_terminal.interactiveModeEnableSequenceWithPasteEvents(
            null,
            reset == .ris,
        ));
        sync_prefix_offset = bytes.written().len;
    }
    // The only history clear fx sends, in tmux too. 2J comes first because
    // tmux with scroll-on-clear moves the cleared screen into its history,
    // and 3J then drops it. Inside the frame's bytes, the clear lands before
    // the rows the frame draws, however slowly the terminal reads them
    // (`tests/e2e/tui-resize.test.ts` "a tmux that does not answer holds
    // neither typed text nor the resize and Ctrl+L repaints, which still
    // clear the scrollback").
    try bytes.writer.writeAll("\x1b[0m\x1b[2J\x1b[3J\x1b[H");
    const segment = try feedMovementSegment(bytes, post_movement, start, null);
    if (segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return sync_prefix_offset;
}

fn appendTerminalTransition(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    transition: FrameTerminalTransition,
) !TerminalMovementSegment {
    const transition_start = bytes.written().len;
    try bytes.writer.writeAll(transition.sequence());
    const transition_segment = try feedMovementSegment(bytes, post_movement, transition_start, null);
    if (transition_segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return transition_segment;
}

fn resolveTerminalMovementRows(
    planned_scroll_rows: u16,
    materialized_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    reset_replay: bool,
    source_cols: u16,
    source_rows: u16,
    target_cols: u16,
    target_rows: u16,
) !frame_scroll_plan.TerminalMovementRows {
    if (non_deferable_scroll_rows > planned_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
    var rows = try frame_scroll_plan.TerminalMovementRows.resolve(
        planned_scroll_rows,
        materialized_scroll_rows,
        reset_replay,
    );
    if (!reset_replay and
        (source_cols != target_cols or source_rows != target_rows))
    {
        rows.alignment_scroll_rows =
            non_deferable_scroll_rows -| materialized_scroll_rows;
    }
    return rows;
}

fn appendDocumentMovement(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    target_cols: u16,
    target_rows: u16,
    presentation: frame_surface.FramePresentation,
) !DocumentAppendMovement {
    if (document_append.isEmpty()) return .{};
    for (document_append.bytes, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or document_append.bytes[index - 1] != '\r'))
            return error.InvalidFrameScrollPlan;
    }

    const append_start = bytes.written().len;
    const start_col = try document_append.validatedStartCol(target_cols, target_rows);
    if (document_append.start_pending_wrap and
        (start_col != target_cols or document_append.clear != .remainder or document_append.reset_replay))
    {
        return error.InvalidFrameScrollPlan;
    }
    const rewrite_uncertain_prefix = start_col > 1 and
        start_col < target_cols and
        !document_append.start_pending_wrap and
        document_append.clear == .remainder and
        post_movement.hasDisputedSequenceInPrefix(document_append.start_row, start_col - 1);
    if (rewrite_uncertain_prefix) {
        // A row prefix with a disputed-width cluster (ZWJ emoji, variation
        // selector sequence, or flag) may end at a different column on the
        // real terminal than in the shadow; erase and rewrite its prefix from
        // column 1 so the appended bytes flow contiguously. Never issue ED 0
        // (`ESC[0J`) at row 1, col 1: tmux treats `(1, 1) + ESC[0J` as a full
        // screen clear (`ESC[2J`) and pushes the visible screen (including
        // composer preview rows) into scrollback.
        if (document_append.start_row == 1) {
            try bytes.writer.writeAll("\x1b[1;1H\x1b[0m\x1b[K");
            if (target_rows > 1) {
                try bytes.writer.writeAll("\x1b[2;1H\x1b[0J\x1b[1;1H");
            }
        } else {
            try bytes.writer.print("\x1b[{d};1H\x1b[0m\x1b[0J", .{document_append.start_row});
        }
    } else {
        try bytes.writer.print(
            "\x1b[{d};{d}H",
            .{ document_append.start_row, start_col },
        );
        switch (document_append.clear) {
            .remainder => {
                // Ordinary appends replace everything after the transcript endpoint.
                // Clear it before append rows can promote footer cells into scrollback.
                try writeDocumentAppendClear(
                    &bytes.writer,
                    document_append.start_row,
                    start_col,
                    target_cols,
                    target_rows,
                );
            },
            .rows => {
                const clear_bottom = (try document_append.validatedClearBottom(target_rows)).?;
                try writeBandClears(&bytes.writer, document_append.start_row, clear_bottom);
                try bytes.writer.print(
                    "\x1b[{d};{d}H",
                    .{ document_append.start_row, start_col },
                );
            },
        }
    }
    const autowrap_was_enabled = post_movement.autowrap;
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7h");
    if (rewrite_uncertain_prefix) {
        try post_movement.writeRowPrefix(document_append.start_row, start_col - 1, &bytes.writer);
    } else if (document_append.start_pending_wrap) {
        try post_movement.writePendingWrapRestore(document_append.start_row, &bytes.writer);
    }
    const document_start = bytes.written().len;
    // The skip's bounds split the written document where they split the raw one.
    var wire_skip_start: usize = 0;
    var wire_skip_end: usize = 0;
    if (document_append.skip) |skip| {
        if (skip.start > 0 and skip.start < skip.len and skip.len <= document_append.bytes.len) {
            wire_skip_start = try frame_surface.writePresented(&bytes.writer, presentation, document_append.bytes[0..skip.start], skip.start);
            wire_skip_end = wire_skip_start + try frame_surface.writePresented(&bytes.writer, presentation, document_append.bytes[skip.start..], skip.len - skip.start);
        } else {
            wire_skip_end = try frame_surface.writePresented(&bytes.writer, presentation, document_append.bytes, skip.len);
        }
    } else {
        wire_skip_end = try frame_surface.writePresented(&bytes.writer, presentation, document_append.bytes, 0);
    }
    const document_end = bytes.written().len;
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7l");

    // The rows after the skip resume from the presentation the skipped rows
    // leave, presented as the document is.
    var presented_resume: std.Io.Writer.Allocating = .init(bytes.allocator);
    defer presented_resume.deinit();
    var wire_skip = documentWireSkip(document_append, document_start, wire_skip_start, wire_skip_end, document_end, start_col, target_cols, target_rows);
    if (wire_skip) |*gap| {
        const resume_len = gap.resume_bytes.len;
        _ = try frame_surface.writePresented(&presented_resume.writer, presentation, gap.resume_bytes, resume_len);
        gap.resume_bytes = presented_resume.written();
    }

    var append_segment = try feedMovementSegment(bytes, post_movement, append_start, wire_skip);
    append_segment.document_start = document_start;
    const owned_resume: []u8 = if (presented_resume.written().len > 0) try presented_resume.toOwnedSlice() else &.{};
    if (append_segment.skip) |*gap| gap.resume_bytes = owned_resume;
    return .{
        .segment = append_segment,
        .presented_resume_bytes = owned_resume,
    };
}

/// The wire bytes of a document's `DocumentSkip`, when the document is fed
/// where the skip holds: at the skip's width, on a screen that the rows after
/// it fill, and at column 1 when the skip starts at byte 0 (`canSkipDocumentRows`
/// verifies the grid state right before `gap.start` when `skip.start > 0`).
fn documentWireSkip(
    document_append: frame_scroll_plan.FrameDocumentAppend,
    document_start: usize,
    wire_skip_start: usize,
    wire_skip_end: usize,
    document_end: usize,
    start_col: u16,
    target_cols: u16,
    target_rows: u16,
) ?WireSkip {
    const skip = document_append.skip orelse return null;
    if (skip.cols != target_cols or skip.rows_after < target_rows or
        skip.start >= skip.len or skip.len > document_append.bytes.len)
    {
        return null;
    }
    if (skip.start == 0 and (document_append.start_pending_wrap or start_col != 1)) {
        return null;
    }
    return .{
        .start = document_start + wire_skip_start,
        .end = document_start + wire_skip_end,
        .document_end = document_end,
        .rows = skip.rows,
        .resume_bytes = skip.resume_bytes,
    };
}

fn appendAlignmentScroll(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    alignment_scroll_rows: u16,
    target_rows: u16,
    clear_start_row: u16,
) !TerminalMovementSegment {
    const alignment_start = bytes.written().len;
    if (alignment_scroll_rows > 0) {
        if (clear_start_row > 0) {
            if (clear_start_row > target_rows) return error.InvalidFrameScrollPlan;
            try writeBandClears(&bytes.writer, clear_start_row, target_rows);
        } else if (!post_movement.current_style.bg.eql(.default)) {
            // Reset non-default background before `\n` scrolls so BCE and
            // non-BCE terminals agree that newly exposed rows are default-blank.
            try bytes.writer.writeAll("\x1b[0m");
        }
    }
    try writeTerminalScroll(&bytes.writer, alignment_scroll_rows, target_rows);
    const alignment_segment = try feedMovementSegment(bytes, post_movement, alignment_start, null);
    if (!alignment_segment.hasBytes()) return alignment_segment;

    try validateAlignmentScrollRows(alignment_segment.scroll_rows, alignment_scroll_rows);
    return alignment_segment;
}

fn feedMovementSegment(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    start: usize,
    skip: ?WireSkip,
) !TerminalMovementSegment {
    const end = bytes.written().len;
    if (end == start) return .{
        .start = start,
        .end = end,
        .scroll_rows = 0,
    };
    var stats: vt_emulator.FeedStats = .{};
    try feedWithSkip(post_movement, bytes.written(), start, end, skip, &stats);
    return .{
        .start = start,
        .end = end,
        .scroll_rows = stats.scroll_rows,
        .skip = skip,
    };
}

fn validateAlignmentScrollRows(
    applied_scroll_rows: u16,
    requested_scroll_rows: u16,
) !void {
    if (applied_scroll_rows != requested_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
}

fn writeCursorPosition(out: *std.Io.Writer, target: vt_emulator.Grid) !void {
    var buf: [32]u8 = undefined;
    const seq = try ui_terminal.moveCursorSequence(&buf, target.cursor_row, target.cursor_col);
    try out.writeAll(seq);
}

fn firstRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[0].top;
}

fn lastRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[repaint_window.ranges().len - 1].bottom;
}

fn countChangedCells(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) usize {
    if (repaint_window.isEmpty()) return 0;
    var changed: usize = 0;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col) orelse continue;
                const n = target.cellAt(row, col) orelse continue;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) changed += 1;
            }
        }
    }
    return changed;
}

/// The footer rows a frame writes (`types.Metrics.footer_line_updates`): on a full repaint every row of the footer
/// band, and otherwise each footer row in the repaint window whose cells differ from the terminal's.
fn footerRowsWritten(
    prev: vt_emulator.Grid,
    target: vt_emulator.Grid,
    band: paint_plan.FrameBand,
    repaint_window: paint_plan.FrameRepaintWindow,
    full_repaint: bool,
) usize {
    if (band.isEmpty()) return 0;
    const bottom = @min(band.bottom, target.rows);
    if (band.top > bottom) return 0;
    if (full_repaint) return bottom - band.top + 1;
    var rows: usize = 0;
    for (repaint_window.ranges()) |range| {
        var row = @max(range.top, band.top);
        while (row <= @min(range.bottom, bottom)) : (row += 1) {
            if (rowChanged(prev, target, row)) rows += 1;
        }
    }
    return rows;
}

fn rowChanged(prev: vt_emulator.Grid, target: vt_emulator.Grid, row: u16) bool {
    var col: u16 = 1;
    while (col <= target.cols) : (col += 1) {
        const p = prev.cellAt(row, col) orelse return true;
        const n = target.cellAt(row, col) orelse return true;
        if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) return true;
    }
    return false;
}

fn targetMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) bool {
    if (prev.rows != target.rows or prev.cols != target.cols) return false;
    if (!cursorMatches(prev, target)) return false;
    if (repaint_window.isEmpty()) return true;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col) orelse return false;
                const n = target.cellAt(row, col) orelse return false;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) return false;
            }
        }
    }
    return true;
}

fn cursorMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid) bool {
    return prev.cursor_row == target.cursor_row and
        prev.cursor_col == target.cursor_col and
        prev.cursor_visible == target.cursor_visible;
}

fn testPlan() paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = 4,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 3,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = 2,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 2,
        },
        .footer = .{
            .top = 3,
            .top_divider = 3,
            .banner = 3,
            .banner_active = false,
            .input_base = 3,
            .picker_divider = 3,
            .picker_start = 4,
            .bottom_divider = 3,
            .hint = 4,
            .total_rows = 2,
        },
        .activity = null,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 2, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 3, .bottom = 4, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 3, .col = 1, .visible = true },
    };
}

const TestSink = struct {
    bytes: std.ArrayList(u8) = .empty,
    fail: bool = false,
    fail_after_prefix: ?usize = null,
    fail_after_scroll_rows: ?u16 = null,
    fail_on_call: ?usize = null,
    /// Every write fails as a hung-up terminal's does.
    hung_up: bool = false,
    invalid_progress: bool = false,
    write_calls: usize = 0,
    /// The error of the first write's cut.
    cut_err: anyerror = error.TestFrameWriteFailure,
    /// The second write, the cleanup after a cut, takes this many bytes and
    /// then fails with `second_err`.
    second_accept: ?usize = null,
    second_err: anyerror = error.WouldBlock,
    /// The sink keeps bytes it is told it owes, as the terminal's does.
    keeps_owed: bool = false,
    owed: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestSink, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.owed.deinit(alloc);
    }

    fn frameSink(self: *TestSink) FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = if (self.keeps_owed) oweBytes else null };
    }

    fn oweBytes(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.owed.clearRetainingCapacity();
        self.owed.appendSlice(std.testing.allocator, bytes) catch return false;
        return true;
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.write_calls += 1;
        if (self.hung_up) {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TerminalHungUp } };
        }
        if (self.write_calls == 2) if (self.second_accept) |taken| {
            const accepted = @min(taken, bytes.len);
            self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
            };
            return .{ .partial = .{ .accepted_bytes = accepted, .err = self.second_err } };
        };
        if (self.fail_on_call == self.write_calls) {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1 and self.invalid_progress) {
            return .{ .partial = .{ .accepted_bytes = bytes.len + 1, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1) {
            if (self.fail_after_scroll_rows) |rows| {
                const start = std.mem.find(u8, bytes, "\x1b[4;1H") orelse 0;
                const accepted = @min(start + "\x1b[4;1H".len + rows, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestFrameWriteFailure } };
            }
            if (self.fail_after_prefix) |prefix| {
                const accepted = @min(prefix, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = self.cut_err } };
            }
            if (self.fail) return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        self.bytes.appendSlice(std.testing.allocator, bytes) catch |err| {
            return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        };
        return .complete;
    }
};

fn testScrollPlan(rows: u16) frame_scroll_plan.FrameScrollPlan {
    return frame_scroll_plan.merge(4, 1, 0, rows);
}

fn makeSurface(alloc: Allocator, previous: vt_emulator.Grid, plan: paint_plan.PaintPlan) !frame_surface.FrameSurface {
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    errdefer surface.deinit();
    _ = try surface.writeAnsiBand(plan.transcript_band.top, 1, "hi", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(plan.footer_band.top, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = plan.footer_band.top, .col = 2, .visible = true };
    return surface;
}

const TestFrameCommitOptions = struct {
    plan: ?paint_plan.PaintPlan = null,
    surface_shadow: ?vt_emulator.Grid = null,
    scroll_rows: u16 = 0,
    document_append: frame_scroll_plan.FrameDocumentAppend = .{},
    terminal_transition: FrameTerminalTransition = .none,
    prepared_movement: ?*const PreparedTerminalMovement = null,
    synchronized_update: ?bool = null,
    history_reset_uses_ris: bool = false,
    paste_events_enabled: bool = true,
    paste_events_transition: ui_terminal.PasteEventsTransition = .none,
    screen_colors: ?ScreenColors = null,
    keep_terminal_background: bool = false,
    checkpoint: ?*build_checkpoint.BuildCheckpoint = null,
};

fn flush_test_frame(
    authoritative: *vt_emulator.Grid,
    sink: *TestSink,
    options: TestFrameCommitOptions,
) !FrameCommitResult {
    const plan = options.plan orelse testPlan();
    const surface_shadow = options.surface_shadow orelse authoritative.*;
    var surface = try makeSurface(std.testing.allocator, surface_shadow, plan);
    defer surface.deinit();
    var metrics: Metrics = .{};

    return flushFrame(.{
        .previous = authoritative,
        .checkpoint = options.checkpoint,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(
            surface.plan,
            .{ .include_transcript = true },
        ),
        .synchronized_update = options.synchronized_update orelse true,
        .history_reset_uses_ris = options.history_reset_uses_ris,
        .paste_events_enabled = options.paste_events_enabled,
        .paste_events_transition = options.paste_events_transition,
        .scroll_plan = frame_scroll_plan.merge(
            plan.layout.rows,
            1,
            0,
            options.scroll_rows,
        ),
        .document_append = options.document_append,
        .terminal_transition = options.terminal_transition,
        .prepared_movement = options.prepared_movement,
        .keep_terminal_background = options.keep_terminal_background,
        .sink = sink.frameSink(),
        .metrics = &metrics,
        .screen_colors = options.screen_colors,
    });
}

test "append pending wrap real sink preserves occupied last cell in history" {
    const alloc = std.testing.allocator;
    const raw = "A\nB\nC\n12345678X\nY\nZ\nW\n";
    const seed = "A\r\nB\r\nC\r\n12345678";
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    var prepared = try prepareTranscriptDocumentAppendForTest(alloc, raw, 8, 14, raw.len, true);
    defer prepared.deinit(alloc);
    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = prepared.bytes, .start_row = 4, .start_col = 8, .start_pending_wrap = prepared.start_pending_wrap };
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 5, 5, 8, 4, 0, .none, .none, .styled);
    defer movement.deinit(alloc);
    var sink = TestSink{};
    defer sink.deinit(alloc);
    const result = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = 5, .prepared_movement = &movement });
    try std.testing.expect(result.is_committed());
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(sink.bytes.items);
    try std.testing.expectEqualStrings("A\nB\nC\n12345678\nX\n", physical.history.items);
}

test "an append after a full row writes no link close while no link is open" {
    // Restoring the occupied last cell before the append closes no link
    // while none is open, after any number of appends after a full row.
    const alloc = std.testing.allocator;
    const raw = "A\nB\nC\n12345678X\nY\nZ\nW\n";
    const seed = "A\r\nB\r\nC\r\n12345678";
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    var prepared = try prepareTranscriptDocumentAppendForTest(alloc, raw, 8, 14, raw.len, true);
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.start_pending_wrap);
    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = prepared.bytes, .start_row = 4, .start_col = 8, .start_pending_wrap = prepared.start_pending_wrap };
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 5, 5, 8, 4, 0, .none, .none, .styled);
    defer movement.deinit(alloc);
    var sink = TestSink{};
    defer sink.deinit(alloc);
    const result = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = 5, .prepared_movement = &movement });
    try std.testing.expect(result.is_committed());
    // Neither the screen nor the append holds a link.
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]8;") == null);
}

/// The OSC 8 closes and the closes written with no link open in `bytes`,
/// for a terminal that holds a link before them when `link_open`. Each
/// sequence is read by the one OSC 8 parser (RULES A4), so a BEL ends it as ESC \
/// does, and one with no second `;` is no link at all.
fn countLinkCloses(bytes: []const u8, link_open: bool) struct { all: usize, lone: usize } {
    const display_width = @import("../../core/shared/display_width.zig");
    const link_rows = @import("../../core/shared/link_rows.zig");
    var open = link_open;
    var all: usize = 0;
    var lone: usize = 0;
    var offset: usize = 0;
    while (std.mem.findPos(u8, bytes, offset, link_rows.osc8_prefix)) |start| {
        const end = display_width.ansiSequenceEnd(bytes, start);
        if (end <= start) break;
        offset = end;
        switch (link_rows.linkSequence(bytes[start..end]) orelse continue) {
            .close => {
                all += 1;
                if (!open) lone += 1;
                open = false;
            },
            .open => open = true,
        }
    }
    return .{ .all = all, .lone = lone };
}

test "countLinkCloses reads OSC 8 as the terminal does" {
    // The count takes a close ended by BEL as well as by ESC \, and no OSC 8
    // with no second `;`, which opens and closes nothing, as a close.
    const Case = struct { bytes: []const u8, link_open: bool, all: usize, lone: usize };
    for ([_]Case{
        .{ .bytes = "A\x1b]8;;\x07B", .link_open = false, .all = 1, .lone = 1 },
        .{ .bytes = "\x1b]8;;https://example.com\x07A\x1b]8;;\x07", .link_open = false, .all = 1, .lone = 0 },
        .{ .bytes = "\x1b]8;id=7;\x1b\\A", .link_open = true, .all = 1, .lone = 0 },
        .{ .bytes = "\x1b]8;id=7;https://example.com\x1b\\A\x1b]8;id=7;\x1b\\", .link_open = false, .all = 1, .lone = 0 },
        .{ .bytes = "\x1b]8;https://example.com\x1b\\A", .link_open = false, .all = 0, .lone = 0 },
        .{ .bytes = "\x1b]8;https://example.com\x07A\x1b]8;;\x1b\\", .link_open = false, .all = 1, .lone = 1 },
    }) |case| {
        errdefer std.debug.print("bytes {f}\n", .{std.zig.fmtString(case.bytes)});
        const counted = countLinkCloses(case.bytes, case.link_open);
        try std.testing.expectEqual(case.all, counted.all);
        try std.testing.expectEqual(case.lone, counted.lone);
    }
}

test "a full repaint closes a link the terminal holds once, before its first row" {
    // Only the first row of a full repaint starts from the link the terminal
    // held before the frame, so no row after it closes the link again with
    // no link open.
    const alloc = std.testing.allocator;
    const open = "\x1b]8;;https://example.com\x1b\\";
    for ([_][]const u8{ "X", "\x1b[32mX\x1b[0m" }) |suffix| {
        errdefer std.debug.print("suffix {any}\n", .{suffix});
        // A row one column short of the edge, so the append needs no wrap
        // restore, and the screen ends in an open link.
        const seed = "A\r\nB\r\nC\r\n123456" ++ open;
        const prefix = "A\nB\nC\n123456";
        const raw = try std.mem.concat(alloc, u8, &.{ prefix, suffix, "\nY\nZ\nW\n" });
        defer alloc.free(raw);
        var previous = try vt_emulator.Grid.init(alloc, 8, 4);
        defer previous.deinit();
        try previous.feed(seed);
        var prepared = try prepareTranscriptDocumentAppendForTest(alloc, raw, 8, prefix.len, raw.len, true);
        defer prepared.deinit(alloc);
        try std.testing.expect(!prepared.start_pending_wrap);
        const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = prepared.bytes, .start_row = 4, .start_col = previous.cursor_col, .start_pending_wrap = prepared.start_pending_wrap };
        var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 5, 5, 8, 4, 0, .none, .none, .styled);
        defer movement.deinit(alloc);
        var plan = testPlan();
        try plan.invalidation.append(.{ .reason = .external_clear, .top = 2, .bottom = 4 });
        plan.footer_clean_allowed = false;
        var sink = TestSink{};
        defer sink.deinit(alloc);
        const result = try flush_test_frame(&previous, &sink, .{ .plan = plan, .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = 5, .prepared_movement = &movement });
        try std.testing.expect(result.is_committed());
        try std.testing.expect(result.full_repaint);
        const closes = countLinkCloses(sink.bytes.items, true);
        try std.testing.expectEqual(@as(usize, 1), closes.all);
        try std.testing.expectEqual(@as(usize, 0), closes.lone);
        // The terminal shows what the model says, links too.
        var physical = try vt_emulator.Grid.init(alloc, 8, 4);
        defer physical.deinit();
        try physical.feed(seed);
        try physical.feed(sink.bytes.items);
        try std.testing.expect(physical.sameVisibleState(previous));
    }
}

test "a diff frame of two bands closes a link the terminal holds once" {
    // The second band does not start from the link the terminal held before
    // the frame, which the first band closes.
    const alloc = std.testing.allocator;
    const open = "\x1b]8;;https://example.com\x1b\\";
    const seed = "r1\r\nr2\r\nr3\r\nr4" ++ open;
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    const plan = testPlan();
    var surface = try makeSurface(alloc, previous, plan);
    defer surface.deinit();
    // The rows between the two bands keep what they show, as a kept band
    // in the middle of a frame does.
    var window = paint_plan.FrameRepaintWindow{};
    try window.set.append(.{ .reason = .owned_band_change, .top = 2, .bottom = 2 });
    try window.set.append(.{ .reason = .owned_band_change, .top = 4, .bottom = 4 });
    var metrics: Metrics = .{};
    var sink = TestSink{};
    defer sink.deinit(alloc);
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = window,
        .synchronized_update = true,
        .history_reset_uses_ris = false,
        .paste_events_enabled = true,
        .scroll_plan = frame_scroll_plan.merge(plan.layout.rows, 1, 0, 0),
        .document_append = .{},
        .terminal_transition = .none,
        .prepared_movement = null,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    const closes = countLinkCloses(sink.bytes.items, true);
    try std.testing.expectEqual(@as(usize, 1), closes.all);
    try std.testing.expectEqual(@as(usize, 0), closes.lone);
    var physical = try vt_emulator.Grid.init(alloc, 8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(sink.bytes.items);
    try std.testing.expect(physical.sameVisibleState(previous));
}

test "a diff frame of two bands keeps a held style on its later band while it closes a held link once" {
    // The first band resets the terminal's style, so the later band does not
    // take the frame's held bold as its pen once its link is 0, and its first
    // bold cell writes its SGR.
    const alloc = std.testing.allocator;
    const open = "\x1b]8;;https://example.com\x1b\\";
    const seed = "r1\r\nr2\r\nr3\r\nr4\x1b[1m" ++ open;
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    const plan = testPlan();
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(plan.transcript_band.top, 1, "hi", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, "\x1b[1mYG", .footer, .same_owner);
    surface.cursor_target = .{ .row = plan.footer_band.top, .col = 1, .visible = true };
    var window = paint_plan.FrameRepaintWindow{};
    try window.set.append(.{ .reason = .owned_band_change, .top = 2, .bottom = 2 });
    try window.set.append(.{ .reason = .owned_band_change, .top = 4, .bottom = 4 });
    var metrics: Metrics = .{};
    var sink = TestSink{};
    defer sink.deinit(alloc);
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = window,
        .synchronized_update = true,
        .history_reset_uses_ris = false,
        .paste_events_enabled = true,
        .scroll_plan = frame_scroll_plan.merge(plan.layout.rows, 1, 0, 0),
        .document_append = .{},
        .terminal_transition = .none,
        .prepared_movement = null,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    errdefer std.debug.print("frame {f}\n", .{std.zig.fmtString(sink.bytes.items)});
    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    const closes = countLinkCloses(sink.bytes.items, true);
    try std.testing.expectEqual(@as(usize, 1), closes.all);
    try std.testing.expectEqual(@as(usize, 0), closes.lone);
    var physical = try vt_emulator.Grid.init(alloc, 8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(sink.bytes.items);
    for ([_]u16{ 1, 2 }) |col| {
        const cell = physical.cellAt(4, col).?;
        try std.testing.expect(previous.cellAt(4, col).?.style.flags.bold);
        try std.testing.expect(cell.style.flags.bold);
        try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
    }
    try std.testing.expect(physical.sameVisibleState(previous));
}

test "append pending wrap sink boundary controls and accepted prefixes" {
    const alloc = std.testing.allocator;
    const open = "\x1b]8;id=margin;https://example.com\x1b\\";
    const cases = [_]struct { cols: u16 = 8, old: []const u8, suffix: []const u8, history: []const u8, scroll: u16 = 5 }{
        .{ .old = "123456", .suffix = "X", .history = "123456X", .scroll = 4 },
        .{ .old = "1234567", .suffix = "X", .history = "1234567X", .scroll = 4 },
        .{ .old = "12345678", .suffix = "X", .history = "12345678\nX" },
        .{ .old = "12345678", .suffix = "\nX", .history = "12345678\nX" },
        .{ .old = "12345678", .suffix = "\r\nX", .history = "12345678\nX" },
        .{ .old = "12345678", .suffix = "\rX", .history = "X2345678", .scroll = 4 },
        .{ .old = "12345678", .suffix = "\n\nX", .history = "12345678\n\nX", .scroll = 6 },
        .{ .old = "12345678", .suffix = "\x1b[32mX", .history = "12345678\nX" },
        .{ .old = "12345678", .suffix = open ++ "X", .history = "12345678\nX" },
        .{ .old = "\x1b[31m" ++ open ++ "12345678", .suffix = "X", .history = "12345678\nX" },
        .{ .old = "1234567e\u{301}", .suffix = "X", .history = "1234567e\u{301}\nX" },
        .{ .old = "12345678", .suffix = "\u{301}X", .history = "12345678\u{301}\nX" },
        .{ .old = "123456界", .suffix = "X", .history = "123456界\nX" },
        .{ .old = "12345678", .suffix = "界", .history = "12345678\n界" },
        .{ .old = "", .suffix = "X", .history = "X", .scroll = 4 },
        .{ .cols = 1, .old = "8", .suffix = "X", .history = "8\nX" },
    };
    for (cases) |case| {
        const seed = try std.mem.concat(alloc, u8, &.{ "A\r\nB\r\nC\r\n", case.old, "\x1b]8;;\x1b\\\x1b[0m" });
        defer alloc.free(seed);
        const prefix = try std.mem.concat(alloc, u8, &.{ "A\nB\nC\n", case.old });
        defer alloc.free(prefix);
        const raw = try std.mem.concat(alloc, u8, &.{ prefix, case.suffix, "\nY\nZ\nW\n" });
        defer alloc.free(raw);
        const expected = try std.mem.concat(alloc, u8, &.{ "A\nB\nC\n", case.history, "\n" });
        defer alloc.free(expected);
        var original = try vt_emulator.Grid.init(alloc, case.cols, 4);
        defer original.deinit();
        try original.feed(seed);
        var prepared = try prepareTranscriptDocumentAppendForTest(alloc, raw, case.cols, prefix.len, raw.len, true);
        defer prepared.deinit(alloc);
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = prepared.bytes,
            .start_row = 4,
            .start_col = original.cursor_col,
            .start_pending_wrap = prepared.start_pending_wrap,
        };
        var movement = try prepareTerminalMovementForFrame(alloc, &original, append, case.scroll, case.scroll, case.cols, 4, 0, .none, .none, .styled);
        defer movement.deinit(alloc);
        if (case.cols == 1) {
            var narrow = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(1, 4);
            defer narrow.deinit();
            try narrow.feed(seed);
            try narrow.feed(movement.bytes);
            try std.testing.expectEqualStrings(expected, narrow.history.items);
            continue;
        }
        var previous = try cloneAuthoritativeShadow(alloc, &original, case.cols, 4);
        defer previous.deinit();
        var sink = TestSink{};
        defer sink.deinit(alloc);
        var plan = testPlan();
        plan.layout.cols = case.cols;
        const result = try flush_test_frame(&previous, &sink, .{ .plan = plan, .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = case.scroll, .prepared_movement = &movement });
        try std.testing.expect(result.is_committed());
        var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(case.cols, 4);
        defer physical.deinit();
        try physical.feed(seed);
        try physical.feed(sink.bytes.items);
        try std.testing.expectEqualStrings(expected, physical.history.items);

        // A cut anywhere in the append segment is a partial write, as a cut
        // elsewhere is: its receipt counts exactly the rows that reached
        // scrollback, so the rest stay owed. After the segment, the receipt
        // must prevent a second publication.
        var seeded = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(case.cols, 4);
        defer seeded.deinit();
        try seeded.feed(seed);
        const seed_rows = std.mem.count(u8, seeded.history.items, "\n");
        const prefix_len = "\x1b[?2026h\x1b[?25l".len;
        const range = movement.documentAppendWireRange(prefix_len);
        for (range.start + 1..range.end + 1) |cut| {
            var partial_previous = try cloneAuthoritativeShadow(alloc, &original, case.cols, 4);
            defer partial_previous.deinit();
            var partial_sink = TestSink{ .fail_after_prefix = cut };
            defer partial_sink.deinit(alloc);
            const receipt = try flush_test_frame(&partial_previous, &partial_sink, .{ .plan = plan, .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = case.scroll, .prepared_movement = &movement });
            try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, receipt.state());
            try std.testing.expectEqual(cut >= range.end, receipt.document_append_committed);
            var accepted = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(case.cols, 4);
            defer accepted.deinit();
            try accepted.feed(seed);
            try accepted.feed(partial_sink.bytes.items);
            try std.testing.expect(std.mem.startsWith(u8, expected, accepted.history.items));
            try std.testing.expect(!accepted.grid.sync_active);
            try std.testing.expectEqual(
                std.mem.count(u8, accepted.history.items, "\n") - seed_rows,
                receipt.terminal_scroll_rows_applied(),
            );
            if (cut >= range.end) try std.testing.expectEqual(case.scroll, receipt.terminal_scroll_rows_applied());
        }
    }
}

test "a cleanup a busy terminal does not take is owed to it, not fatal" {
    const alloc = std.testing.allocator;
    const Case = struct { taken: usize, err: anyerror, keeps_owed: bool, expect: ?anyerror };
    for ([_]Case{
        // The terminal is busy: what it did not take goes out before the next frame.
        .{ .taken = 0, .err = error.WouldBlock, .keeps_owed = true, .expect = null },
        .{ .taken = 5, .err = error.WouldBlock, .keeps_owed = true, .expect = null },
        // A sink that cannot keep them, or a real write error, still ends fx.
        .{ .taken = 0, .err = error.WouldBlock, .keeps_owed = false, .expect = error.TerminalSyncRecoveryFailed },
        .{ .taken = 0, .err = error.InputOutput, .keeps_owed = true, .expect = error.TerminalSyncRecoveryFailed },
        .{ .taken = 0, .err = error.TerminalHungUp, .keeps_owed = true, .expect = error.TerminalHungUp },
    }) |case| {
        var previous = try vt_emulator.Grid.init(alloc, 8, 4);
        defer previous.deinit();
        const cleanup = recoveryBytes(true, previous.autowrap);
        var sink = TestSink{
            .fail_after_prefix = 10,
            .cut_err = error.WouldBlock,
            .second_accept = case.taken,
            .second_err = case.err,
            .keeps_owed = case.keeps_owed,
        };
        defer sink.deinit(alloc);
        const result = flush_test_frame(&previous, &sink, .{});
        if (case.expect) |expected| {
            try std.testing.expectError(expected, result);
            continue;
        }
        const receipt = try result;
        try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, receipt.state());
        try std.testing.expectEqualStrings(cleanup[case.taken..], sink.owed.items);
        try std.testing.expectEqual(@as(usize, 10 + case.taken), receipt.bytes_written);
    }
}

test "append pending wrap committed receipt prevents duplicate publication on retry" {
    const alloc = std.testing.allocator;
    const seed = "A\r\nB\r\nC\r\n12345678";
    const raw = "A\nB\nC\n12345678X\nY\nZ\nW\n";
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    var prepared = try prepareTranscriptDocumentAppendForTest(alloc, raw, 8, 14, raw.len, true);
    defer prepared.deinit(alloc);
    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = prepared.bytes, .start_row = 4, .start_col = 8, .start_pending_wrap = prepared.start_pending_wrap };
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 5, 5, 8, 4, 0, .none, .none, .styled);
    defer movement.deinit(alloc);
    var sink = TestSink{ .fail_after_prefix = "\x1b[?2026h\x1b[?25l".len + movement.document_append_end };
    defer sink.deinit(alloc);
    const receipt = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = 5, .prepared_movement = &movement });
    try std.testing.expect(receipt.document_append_committed);
    try std.testing.expect(!receipt.is_committed());
    const retry = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement });
    try std.testing.expect(retry.is_committed());
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(sink.bytes.items);
    try std.testing.expectEqualStrings("A\nB\nC\n12345678\nX\n", physical.history.items);
}

test "normal-screen restore and inline repaint commit in one sink write" {
    inline for ([_]bool{ false, true }) |synchronized_update| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try previous.feed("normal");
        try previous.feed("\x1b[?1049h");
        try previous.feed("alternate");

        const transition: FrameTerminalTransition = .{
            .restore_normal_screen = .{ .mouse_tracking_active = true },
        };
        var movement = try prepareTerminalMovementForFrame(
            std.testing.allocator,
            &previous,
            .{},
            0,
            0,
            8,
            4,
            0,
            transition,
            .none,
            .styled,
        );
        defer movement.deinit(std.testing.allocator);

        var plan = testPlan();
        plan.synchronized_update = synchronized_update;
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);
        const result = try flush_test_frame(
            &previous,
            &sink,
            .{
                .plan = plan,
                .surface_shadow = movement.post_movement,
                .terminal_transition = transition,
                .prepared_movement = &movement,
                .synchronized_update = synchronized_update,
            },
        );

        try std.testing.expect(result.is_committed());
        try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
        const restore_start = std.mem.find(
            u8,
            sink.bytes.items,
            ui_terminal.alternateScreenFrameRestoreSequence(true, false),
        ) orelse return error.TestExpectedNormalScreenRestore;
        if (synchronized_update) {
            const sync_start = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse
                return error.TestExpectedSyncStart;
            const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse
                return error.TestExpectedSyncEnd;
            try std.testing.expect(sync_start < restore_start);
            try std.testing.expect(restore_start < sync_end);
        } else {
            try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") == null);
            try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") == null);
        }

        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(std.testing.allocator);
        try previous.rowTextTrimmed(1, &row);
        try std.testing.expectEqualStrings("normal", row.items);
    }
}

test "normal-screen restore preserves saved modes through reset replay" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.autowrap = false;
    try previous.feed("normal");
    try previous.feed("\x1b[?1049h");
    try previous.feed("alternate");

    const transition: FrameTerminalTransition = .{
        .restore_normal_screen = .{ .mouse_tracking_active = true },
    };
    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "result\r\n",
        .start_row = 1,
        .start_col = 1,
        .reset_replay = true,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        document_append,
        0,
        0,
        8,
        4,
        0,
        transition,
        .clear,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expect(!movement.post_movement.autowrap);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[?7l") != null);

    var plan = testPlan();
    plan.reset_terminal = true;
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    const result = try flush_test_frame(
        &previous,
        &sink,
        .{
            .plan = plan,
            .surface_shadow = movement.post_movement,
            .document_append = document_append,
            .terminal_transition = transition,
            .prepared_movement = &movement,
        },
    );

    try std.testing.expect(result.is_committed());
    try std.testing.expect(!previous.autowrap);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, sink.bytes.items, ui_terminal.alternate_screen_leave_sequence),
    );
    const sync_start = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse
        return error.TestExpectedSyncStart;
    const reset_clear = std.mem.find(u8, sink.bytes.items, "\x1b[0m\x1b[2J\x1b[3J\x1b[H") orelse
        return error.TestExpectedResetClear;
    const cursor_hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse
        return error.TestExpectedCursorHide;
    const restore = std.mem.find(
        u8,
        sink.bytes.items,
        ui_terminal.alternateScreenFrameRestoreSequence(true, false),
    ) orelse return error.TestExpectedNormalScreenRestore;
    try std.testing.expect(sync_start < cursor_hide);
    try std.testing.expect(cursor_hide < reset_clear);
    try std.testing.expect(restore < reset_clear);
}

test "normal-screen restore partial write retries to the committed frame" {
    const transition: FrameTerminalTransition = .{
        .restore_normal_screen = .{ .mouse_tracking_active = true },
    };

    var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted.deinit();
    try uninterrupted.feed("normal");
    try uninterrupted.feed("\x1b[?1049h");
    try uninterrupted.feed("alternate");
    var uninterrupted_movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &uninterrupted,
        .{},
        0,
        0,
        8,
        4,
        0,
        transition,
        .none,
        .styled,
    );
    defer uninterrupted_movement.deinit(std.testing.allocator);
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(std.testing.allocator);
    const uninterrupted_result = try flush_test_frame(
        &uninterrupted,
        &uninterrupted_sink,
        .{
            .surface_shadow = uninterrupted_movement.post_movement,
            .terminal_transition = transition,
            .prepared_movement = &uninterrupted_movement,
        },
    );
    try std.testing.expect(uninterrupted_result.is_committed());

    var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer authoritative.deinit();
    try authoritative.feed("normal");
    try authoritative.feed("\x1b[?1049h");
    try authoritative.feed("alternate");
    var physical = try authoritative.duplicate(std.testing.allocator);
    defer physical.deinit();
    try expectSameFrameStart(authoritative, physical);

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &authoritative,
        .{},
        0,
        0,
        8,
        4,
        0,
        transition,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    const cut = "\x1b[?2026h".len + "\x1b[?25l".len +
        ui_terminal.alternateScreenFrameRestoreSequence(true, false).len + 3;
    var failing_sink = TestSink{ .fail_after_prefix = cut };
    defer failing_sink.deinit(std.testing.allocator);
    const failed = try flush_test_frame(
        &authoritative,
        &failing_sink,
        .{
            .surface_shadow = movement.post_movement,
            .terminal_transition = transition,
            .prepared_movement = &movement,
        },
    );
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, failed.shadow_state);
    try physical.feed(failing_sink.bytes.items);

    var retry_plan = testPlan();
    try retry_plan.invalidation.append(failed.retry_invalidation().?);
    retry_plan.footer_clean_allowed = false;
    var retry_movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &authoritative,
        .{},
        0,
        0,
        8,
        4,
        0,
        transition,
        .none,
        .styled,
    );
    defer retry_movement.deinit(std.testing.allocator);
    var retry_sink = TestSink{};
    defer retry_sink.deinit(std.testing.allocator);
    const retry = try flush_test_frame(
        &authoritative,
        &retry_sink,
        .{
            .plan = retry_plan,
            .surface_shadow = retry_movement.post_movement,
            .terminal_transition = transition,
            .prepared_movement = &retry_movement,
        },
    );
    try std.testing.expect(retry.is_committed());
    try physical.feed(retry_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, authoritative);
    try expect_grid_and_cursor_equal(uninterrupted, physical);
}

test "a cut anywhere in a normal-screen reset replay ends fx, after its cleanup" {
    const alloc = std.testing.allocator;
    const transition: FrameTerminalTransition = .{
        .restore_normal_screen = .{ .mouse_tracking_active = true },
    };
    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix\r\n",
        .start_row = 1,
        .start_col = 1,
        .reset_replay = true,
    };
    const reset_sequence = "\x1b[0m\x1b[2J\x1b[3J\x1b[H";
    var seed = try vt_emulator.Grid.init(alloc, 8, 4);
    defer seed.deinit();
    seed.autowrap = false;
    try seed.feed("normal\x1b[?1049happroval");

    for ([_]FrameReset{ .clear, .ris }) |reset| {
        var plan = testPlan();
        plan.reset_terminal = true;
        var uninterrupted = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
        defer uninterrupted.deinit();
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &uninterrupted,
            document_append,
            0,
            0,
            8,
            4,
            0,
            transition,
            reset,
            .styled,
        );
        defer movement.deinit(alloc);
        var sink = TestSink{};
        defer sink.deinit(alloc);
        const complete = try flush_test_frame(&uninterrupted, &sink, .{
            .plan = plan,
            .surface_shadow = movement.post_movement,
            .document_append = document_append,
            .terminal_transition = transition,
            .prepared_movement = &movement,
            .history_reset_uses_ris = reset == .ris,
        });
        try std.testing.expect(complete.is_committed());
        const restore = std.mem.find(u8, sink.bytes.items, ui_terminal.alternate_screen_leave_sequence).?;
        const clear = std.mem.find(u8, sink.bytes.items, reset_sequence).?;
        const document = std.mem.find(u8, sink.bytes.items, document_append.bytes).?;
        const content_end = document + document_append.bytes.len;
        try std.testing.expect(std.mem.startsWith(u8, sink.bytes.items[content_end..], "\x1b[?7l"));
        const append_end = content_end + "\x1b[?7l".len;
        try std.testing.expect(restore < clear and clear < document);
        if (reset == .ris) {
            const ris = std.mem.find(u8, sink.bytes.items, "\x1bc").?;
            const sync = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h").?;
            try std.testing.expect(restore < ris and ris < sync and sync < clear);
        }
        try std.testing.expect(!uninterrupted.autowrap);

        const ris = std.mem.find(u8, sink.bytes.items, "\x1bc");
        const cuts = [_]?usize{
            restore,
            restore + ui_terminal.alternate_screen_leave_sequence.len - 1,
            clear + reset_sequence.len - 1,
            document + 3,
            append_end,
            if (ris) |offset| offset + 1 else null,
            if (ris) |offset| offset + 2 else null,
        };
        for (cuts) |maybe_cut| {
            const cut = maybe_cut orelse continue;
            var authoritative = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
            defer authoritative.deinit();
            var physical = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
            defer physical.deinit();
            var failing_sink = TestSink{ .fail_after_prefix = cut };
            defer failing_sink.deinit(alloc);
            const failure = flush_test_frame(&authoritative, &failing_sink, .{
                .plan = plan,
                .surface_shadow = movement.post_movement,
                .document_append = document_append,
                .terminal_transition = transition,
                .prepared_movement = &movement,
                .history_reset_uses_ris = reset == .ris,
            });
            // This sink cannot keep the cut frame's tail, and the next frame
            // would replay the whole flow again, so a cut redraw ends fx; the
            // cleanup still leaves the terminal out of synchronized output.
            try std.testing.expectError(error.TerminalRedrawCut, failure);
            try physical.feed(failing_sink.bytes.items);
            try std.testing.expect(!physical.sync_active);
        }
    }
}

fn expect_grid_and_cursor_equal(expected: vt_emulator.Grid, actual: vt_emulator.Grid) !void {
    try std.testing.expectEqual(expected.cols, actual.cols);
    try std.testing.expectEqual(expected.rows, actual.rows);
    try std.testing.expectEqual(expected.cursor_row, actual.cursor_row);
    try std.testing.expectEqual(expected.cursor_col, actual.cursor_col);
    try std.testing.expectEqual(expected.cursor_visible, actual.cursor_visible);
    try std.testing.expectEqual(expected.autowrap, actual.autowrap);
    try std.testing.expectEqual(expected.pending_wrap, actual.pending_wrap);
    try std.testing.expectEqual(expected.sync_active, actual.sync_active);
    try std.testing.expect(expected.current_style.eql(actual.current_style));

    var row: u16 = 1;
    while (row <= expected.rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= expected.cols) : (col += 1) {
            const expected_cell = expected.cellAt(row, col).?;
            const actual_cell = actual.cellAt(row, col).?;
            try std.testing.expect(frame_cell_match.gridCellsEqual(
                expected,
                expected_cell,
                actual,
                actual_cell,
            ));
        }
    }
}

const RecoveryScenario = enum {
    resize,
    external_clear,
    reset,
};

fn recovery_scenario_plan(scenario: RecoveryScenario) !paint_plan.PaintPlan {
    var plan = testPlan();
    switch (scenario) {
        .resize => {
            plan.layout.rows = 5;
            plan.layout.content_bottom = 3;
            plan.layout.divider_top_row = 4;
            plan.layout.input_row = 4;
            plan.viewport.bottom_row = 3;
            plan.viewport.last_visible_row = 3;
            plan.transcript_band.bottom = 3;
            plan.footer.top = 4;
            plan.footer.top_divider = 4;
            plan.footer.banner = 4;
            plan.footer.input_base = 4;
            plan.footer.picker_divider = 4;
            plan.footer.picker_start = 5;
            plan.footer.bottom_divider = 4;
            plan.footer.hint = 5;
            plan.footer_band = .{ .top = 4, .bottom = 5, .owner = .footer };
            plan.cursor_target = .{ .row = 4, .col = 2, .visible = true };
        },
        .external_clear => {
            try plan.invalidation.append(.{
                .reason = .external_clear,
                .top = 2,
                .bottom = 4,
            });
            plan.footer_clean_allowed = false;
        },
        .reset => plan.reset_terminal = true,
    }
    try plan.validate();
    return plan;
}

fn prepare_physical_grid_for_scenario(grid: *vt_emulator.Grid, scenario: RecoveryScenario) !void {
    try grid.feed("\x1b[1;1Hold\x1b[2;1Hstate");
    switch (scenario) {
        .resize => try grid.resize(8, 5),
        .external_clear => try grid.feed("\x1b[2;1H\x1b[2K\x1b[3;1H\x1b[2K\x1b[4;1H\x1b[2K"),
        .reset => {},
    }
}

fn makeCombiningSurface(alloc: Allocator, previous: vt_emulator.Grid, plan: paint_plan.PaintPlan) !frame_surface.FrameSurface {
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    errdefer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "e\u{0301}", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 3, .col = 2, .visible = true };
    return surface;
}

test "flushFrame writes one normal diff and feeds shadow after sink success" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(result.is_committed());
    try std.testing.expectEqual(@as(u16, 3), result.committed_cursor_row);
    try std.testing.expectEqual(@as(u16, 2), result.committed_cursor_col);
    try std.testing.expect(previous.cursor_visible);
    try std.testing.expect(result.bytes_written > 0);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "hi") != null);
    try std.testing.expectEqual(@as(u21, 'h'), previous.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u16, 3), previous.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), previous.cursor_col);
    const cursor_hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
    const final_cursor = std.mem.findLast(u8, sink.bytes.items, "\x1b[3;2H") orelse return error.TestExpectedFinalCursor;
    const cursor_show = std.mem.find(u8, sink.bytes.items, "\x1b[?25h") orelse return error.TestExpectedCursorShow;
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") == null);
    try std.testing.expect(cursor_hide < final_cursor);
    try std.testing.expect(final_cursor < cursor_show);
    try std.testing.expect(std.mem.endsWith(u8, sink.bytes.items, "\x1b[?25h"));
}

test "flushFrame commits hidden cursor coordinates after sink success" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var plan = testPlan();
    plan.cursor_target = .{ .row = 4, .col = 8, .visible = false };
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();
    surface.cursor_target = plan.cursor_target;

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 4), previous.cursor_row);
    try std.testing.expectEqual(@as(u16, 8), previous.cursor_col);
    try std.testing.expect(!previous.cursor_visible);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?25h") == null);
    try std.testing.expect(std.mem.endsWith(u8, sink.bytes.items, "\x1b[?2026l"));
}

test "flushFrame skips no-op frames without toggling cursor visibility" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var first_surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer first_surface.deinit();

    var first_sink = TestSink{};
    defer first_sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    _ = try flushFrame(.{
        .previous = &previous,
        .surface = &first_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(first_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = first_sink.frameSink(),
        .metrics = &metrics,
    });

    var no_op_surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer no_op_surface.deinit();

    var no_op_sink = TestSink{};
    defer no_op_sink.deinit(std.testing.allocator);
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &no_op_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(no_op_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = no_op_sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expectEqual(@as(usize, 0), result.bytes_written);
    try std.testing.expectEqual(@as(usize, 0), result.changed_cells);
    try std.testing.expectEqual(@as(usize, 0), no_op_sink.write_calls);
    try std.testing.expectEqual(@as(usize, 0), no_op_sink.bytes.items.len);
    try std.testing.expectEqual(@as(u16, 3), previous.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), previous.cursor_col);
    try std.testing.expect(previous.cursor_visible);
}

test "flushFrame full repaint preserves combining suffix bytes" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .external_clear, .top = 2, .bottom = 2 });
    plan.footer_clean_allowed = false;
    var surface = try makeCombiningSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "e\u{0301}") != null);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(std.testing.allocator);
    try previous.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings("e\u{0301}", row_text.items);
}

test "flushFrame skips unchanged combining suffix frame" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var first_surface = try makeCombiningSurface(std.testing.allocator, previous, testPlan());
    defer first_surface.deinit();
    var first_sink = TestSink{};
    defer first_sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    _ = try flushFrame(.{
        .previous = &previous,
        .surface = &first_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(first_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = first_sink.frameSink(),
        .metrics = &metrics,
    });

    var second_surface = try makeCombiningSurface(std.testing.allocator, previous, testPlan());
    defer second_surface.deinit();
    var second_sink = TestSink{};
    defer second_sink.deinit(std.testing.allocator);
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &second_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(second_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = second_sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(@as(usize, 0), result.bytes_written);
    try std.testing.expectEqual(@as(usize, 0), result.changed_cells);
    try std.testing.expectEqual(@as(usize, 0), second_sink.write_calls);
}

test "flushFrame writes nonempty zero-scroll document append even when target already matches" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.cursor_row = 3;
    previous.cursor_col = 1;

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\x1b]8;;https://append.example\x1b\\\x1b]8;;\x1b\\",
        .start_row = 3,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        0,
        0,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    try std.testing.expect(movement.bytes.len > 0);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.materialized_scroll_rows);

    var plan = testPlan();
    plan.cursor_target = .{ .row = 3, .col = 1, .visible = true };
    var surface = try frame_surface.FrameSurface.initFromShadow(
        std.testing.allocator,
        plan,
        movement.post_movement,
    );
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(result.document_append_committed);
    try std.testing.expect(result.bytes_written > 0);
    try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
    try std.testing.expect(
        std.mem.find(u8, sink.bytes.items, "https://append.example") != null,
    );
    try std.testing.expectEqualStrings(
        "https://append.example",
        previous.hyperlinkUrl(1).?,
    );
}

test "terminal movement clears only bounded history rows before alignment" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree\x1b[4;1Hfour");

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\r\n",
        .start_row = 1,
        .start_col = 1,
        .clear = .{ .rows = 1 },
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expect(movement.hasDocumentAppend());
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[0J") == null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[1;1H\x1b[2K") != null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[2;1H\x1b[2K") == null);
}

test "flushFrame restores visible cursor after synchronized update" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
    const cursor_hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
    const final_cursor = std.mem.findLast(u8, sink.bytes.items, "\x1b[3;2H") orelse return error.TestExpectedFinalCursor;
    const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
    const cursor_show = std.mem.find(u8, sink.bytes.items, "\x1b[?25h") orelse return error.TestExpectedCursorShow;
    try std.testing.expect(sync_begin < cursor_hide);
    try std.testing.expect(cursor_hide < final_cursor);
    try std.testing.expect(final_cursor < sync_end);
    try std.testing.expect(sync_end < cursor_show);
    try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
    try std.testing.expect(std.mem.endsWith(u8, sink.bytes.items, "\x1b[?25h"));
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[3J") == null);
}

test "flushFrame clears display before scrollback inside synchronized repaint" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hshell");

    var plan = testPlan();
    plan.reset_terminal = true;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
    const cursor_hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
    const reset_style = std.mem.find(u8, sink.bytes.items, "\x1b[0m") orelse return error.TestExpectedResetStyle;
    const clear_scrollback = std.mem.find(u8, sink.bytes.items, "\x1b[3J") orelse return error.TestExpectedScrollbackClear;
    const clear_display = std.mem.find(u8, sink.bytes.items, "\x1b[2J") orelse return error.TestExpectedDisplayClear;
    const home = std.mem.find(u8, sink.bytes.items, "\x1b[H") orelse return error.TestExpectedHome;
    try std.testing.expect(sync_begin < cursor_hide);
    try std.testing.expect(cursor_hide < reset_style);
    try std.testing.expect(reset_style < clear_display);
    try std.testing.expect(clear_display < clear_scrollback);
    try std.testing.expect(clear_scrollback < home);
    try std.testing.expect(result.full_repaint);
    const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
    const cursor_show = std.mem.find(u8, sink.bytes.items, "\x1b[?25h") orelse return error.TestExpectedCursorShow;
    try std.testing.expect(sync_end < cursor_show);
    try std.testing.expect(std.mem.endsWith(u8, sink.bytes.items, "\x1b[?25h"));
}

test "flushFrame uses RIS before a terminal history reset" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.autowrap = false;
    try previous.feed("\x1b[1;1Hshell");

    var plan = testPlan();
    plan.reset_terminal = true;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    _ = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .history_reset_uses_ris = true,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    const ris = std.mem.find(u8, sink.bytes.items, "\x1bc") orelse return error.TestExpectedRis;
    const interactive_modes = std.mem.find(
        u8,
        sink.bytes.items,
        ui_terminal.interactive_mode_enable_sequence,
    ) orelse return error.TestExpectedInteractiveModes;
    const paste_events_on = std.mem.find(u8, sink.bytes.items, "\x1b[?5522h") orelse return error.TestExpectedPasteEventsOn;
    const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
    const cursor_hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
    const clear_scrollback = std.mem.find(u8, sink.bytes.items, "\x1b[3J") orelse return error.TestExpectedScrollbackClear;
    try std.testing.expect(ris < sync_begin);
    try std.testing.expect(ris < interactive_modes);
    try std.testing.expect(ris < paste_events_on);
    try std.testing.expect(paste_events_on < sync_begin);
    try std.testing.expect(interactive_modes < sync_begin);
    try std.testing.expect(sync_begin < cursor_hide);
    try std.testing.expect(cursor_hide < clear_scrollback);
}

/// A busy terminal for one write: it takes `take` bytes of the first, then
/// would block, and with `owes` keeps the rest as owed (`owe_frame_bytes`).
const OwingSink = struct {
    take: usize,
    owes: bool,
    writes: usize = 0,

    fn frameSink(self: *OwingSink) FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_frame_bytes = if (self.owes) oweFrameBytes else null };
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
        const self: *OwingSink = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        const take = if (self.writes == 1) @min(self.take, bytes.len) else bytes.len;
        if (take < bytes.len) return .{ .partial = .{ .accepted_bytes = take, .err = error.WouldBlock } };
        return .complete;
    }

    fn oweFrameBytes(_: *anyopaque, _: Allocator, _: []const u8) bool {
        return true;
    }
};

test "a reset frame that a busy terminal owes or cuts says in its trace that it carried the clear" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(tmp_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    const reset_field = "reset=" ++ comptime @tagName(FrameReset.fromPlanWithPasteEvents(true, false, true));
    // Owed after part of it, owed before any of it, and cut with no way to
    // owe it.
    const cases = [_]struct { take: usize, owes: bool, line: []const u8 }{
        .{ .take = 5, .owes = true, .line = "err=WouldBlock owed_bytes=" },
        .{ .take = 0, .owes = true, .line = "accepted_bytes=0 applied_scroll_rows=0 cleanup=none err=WouldBlock" },
        .{ .take = 5, .owes = false, .line = "err=WouldBlock" },
    };
    for (cases, 0..) |case, index| {
        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "trace-{d}.log", .{index});
        const trace_file = try std.Io.Dir.path.join(std.testing.allocator, &.{ tmp_path, name });
        defer std.testing.allocator.free(trace_file);
        try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_file, "frame_commit");

        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try previous.feed("\x1b[1;1Hshell");
        var plan = testPlan();
        plan.reset_terminal = true;
        var surface = try makeSurface(std.testing.allocator, previous, plan);
        defer surface.deinit();
        var sink: OwingSink = .{ .take = case.take, .owes = case.owes };
        var metrics: Metrics = .{};
        const flushed = flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = testScrollPlan(0),
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });
        // An owed redraw lands whole later; a cut one that nothing owes ends fx.
        if (case.owes) _ = try flushed else try std.testing.expectError(error.TerminalRedrawCut, flushed);
        debug_trace.shutdown();

        const trace = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(trace);
        // The frame's own line names the reset; a cut that nothing owes then
        // ends the redraw, on a line that says so (`reset_cut=true`).
        var wire_lines: usize = 0;
        var lines = std.mem.splitScalar(u8, trace, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "wire_frame bytes=") == null) continue;
            wire_lines += 1;
            const named = if (wire_lines == 1)
                std.mem.find(u8, line, case.line) != null and std.mem.find(u8, line, reset_field) != null
            else
                std.mem.find(u8, line, "reset_cut=true") != null;
            if (!named) {
                std.debug.print("case {d}: wire_frame line {d} of a reset frame does not name the reset: {s}\n", .{ index, wire_lines, line });
                return error.TestExpectedResetField;
            }
        }
        if (wire_lines == 0) std.debug.print("case {d}: no wire_frame line in:\n{s}\n", .{ index, trace });
        try std.testing.expect(wire_lines > 0);
    }
}

test "flushFrame RIS omits paste events when disabled" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hshell");

    var plan = testPlan();
    plan.reset_terminal = true;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    _ = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .history_reset_uses_ris = true,
        .paste_events_enabled = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(std.mem.find(
        u8,
        sink.bytes.items,
        ui_terminal.interactiveModeEnableSequenceWithPasteEvents(null, false),
    ) != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?5522h") == null);
}

test "flushFrame emits terminal scroll inside synchronized frame bytes" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hold");

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 2, .bottom = 4 });
    plan.footer_clean_allowed = false;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(!result.full_repaint);
    const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
    const hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
    const scroll = std.mem.find(u8, sink.bytes.items, "\x1b[4;1H\n") orelse return error.TestExpectedScroll;
    const paint = std.mem.findPos(u8, sink.bytes.items, scroll, "\x1b[2;1Hhi") orelse return error.TestExpectedPaint;
    const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2K") == null);
    try std.testing.expect(sync_begin < hide);
    try std.testing.expect(hide < scroll);
    try std.testing.expect(scroll < paint);
    try std.testing.expect(paint < sync_end);
    try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
}

test "flushFrame attributes movement scroll and keeps repaint tail scroll neutral" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Ha\x1b[2;1Hb\x1b[3;1Hc\x1b[4;1Hd");

    const scroll_plan = testScrollPlan(2);
    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "x\r\n",
        .start_row = 4,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.terminal_scroll_rows,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);
    var before = try previous.duplicate(std.testing.allocator);
    defer before.deinit();
    try expectSameFrameStart(previous, before);

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 2, .bottom = 4 });
    plan.footer_clean_allowed = false;
    var surface = try makeSurface(std.testing.allocator, movement.post_movement, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_committed);
    // The frame's rows, attributed from the bytes it wrote, as the commit
    // attributes them.
    const prefix_len = std.mem.find(u8, sink.bytes.items, movement.bytes) orelse return error.TestMovementNotFound;
    const attribution = try attributeAcceptedTerminalScrollRows(
        std.testing.allocator,
        &before,
        8,
        4,
        sink.bytes.items,
        sink.bytes.items.len,
        FrameMovementSegments.fromPreparedMovement(prefix_len, movement),
    );
    try std.testing.expectEqual(@as(u16, 1), attribution.document_append_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), attribution.alignment_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), attribution.paint_tail_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), attribution.neutralScrollRows());
    try std.testing.expectEqual(result.terminal_scroll_rows_committed, attribution.totalScrollRows());
}

test "flushFrame reports document movement beyond terminal height as committed" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 2, .bottom = 4 });
    plan.footer_clean_allowed = false;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(99),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 99), result.terminal_scroll_rows_committed);
}

test "flushFrame full repaints invalidated owned band" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .external_clear, .top = 2, .bottom = 2 });
    plan.footer_clean_allowed = false;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2;1H\x1b[2K") != null);
}

test "flushFrame diffs reserved gap clears without full repaint wipe" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1Hstale");

    var plan = testPlan();
    plan.footer = .{
        .top = 4,
        .top_divider = 4,
        .banner = 4,
        .banner_active = false,
        .input_base = 4,
        .picker_divider = 4,
        .picker_start = 4,
        .bottom_divider = 4,
        .hint = 4,
        .total_rows = 1,
    };
    plan.footer_band = .{ .top = 4, .bottom = 4, .owner = .footer };
    try plan.invalidation.append(.{ .reason = .reserved_gap_clear, .top = 3, .bottom = 3 });
    plan.footer_clean_allowed = false;

    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "hi", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 4, .col = 2, .visible = true };

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(!result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[3;1H\x1b[2K") == null);
    try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(3, 1).?.codepoint);
}

test "flushFrame diffs owned band growth without full repaint wipe" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[4;1Hshell");

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .owned_band_change, .top = 2, .bottom = 4 });
    plan.footer_clean_allowed = false;

    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "hi", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 4, .col = 2, .visible = true };

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(!result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2J") == null);
}

test "flushFrame does not feed shadow after sink failure" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();

    var sink = TestSink{ .fail = true };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expect(!result.is_committed());
    try std.testing.expect(result.retry_invalidation() != null);
    try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
    try std.testing.expectEqual(paint_plan.FrameInvalidationReason.partial_write, result.next_invalidation.ranges()[0].reason);
    try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqualStrings(recoveryBytes(false, true), sink.bytes.items);
}

test "flushFrame treats accepted byte prefix as partial write recovery" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();

    var sink = TestSink{ .fail_after_prefix = 4 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expect(sink.bytes.items.len > 0);
    try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
    try std.testing.expectEqual(paint_plan.FrameInvalidationReason.partial_write, result.next_invalidation.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 2), result.next_invalidation.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 4), result.next_invalidation.ranges()[0].bottom);
}

test "a cut whose bytes the shadow cannot follow ends fx instead of repainting without end" {
    // Without the shadow nothing tells which rows the busy terminal holds,
    // and a frame that repaints them all is cut again on every write,
    // so the frame ends fx with its own error.
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .fail_after_prefix = 4 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    shadow_test_fault = .cut_feed;
    defer shadow_test_fault = .none;
    try std.testing.expectError(error.TerminalCutShadowLost, flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    }));
}

test "flushFrame retries terminal sequence boundary cuts to the uninterrupted grid and cursor" {
    var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted.deinit();
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(std.testing.allocator);
    const uninterrupted_result = try flush_test_frame(&uninterrupted, &uninterrupted_sink, .{});
    try std.testing.expect(uninterrupted_result.is_committed());

    const sync_enable_end = "\x1b[?2026h".len;
    const cursor_hide_end = sync_enable_end + "\x1b[?25l".len;
    const paint_cut = (std.mem.find(u8, uninterrupted_sink.bytes.items, "hi") orelse return error.TestUnexpectedResult) + 1;
    const sync_disable_start = std.mem.find(u8, uninterrupted_sink.bytes.items, "\x1b[?2026l") orelse return error.TestUnexpectedResult;
    const cuts = [_]usize{
        2,
        sync_enable_end,
        cursor_hide_end,
        paint_cut,
        sync_disable_start + 2,
        sync_disable_start + "\x1b[?2026l".len,
    };

    for (cuts) |cut| {
        var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer authoritative.deinit();
        var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer physical.deinit();
        var failing_sink = TestSink{ .fail_after_prefix = cut };
        defer failing_sink.deinit(std.testing.allocator);

        const failed = try flush_test_frame(&authoritative, &failing_sink, .{});
        try std.testing.expect(!failed.is_committed());
        try std.testing.expect(failed.retry_invalidation() != null);
        try std.testing.expect(std.mem.endsWith(u8, failing_sink.bytes.items, recoveryBytes(true, true)));
        try physical.feed(failing_sink.bytes.items);
        try std.testing.expect(!physical.sync_active);
        try std.testing.expect(physical.cursor_visible);
        try std.testing.expect(physical.current_style.eql(.{}));

        var retry_plan = testPlan();
        try retry_plan.invalidation.append(failed.retry_invalidation().?);
        retry_plan.footer_clean_allowed = false;
        var retry_sink = TestSink{};
        defer retry_sink.deinit(std.testing.allocator);
        const retry = try flush_test_frame(&authoritative, &retry_sink, .{ .plan = retry_plan });
        try std.testing.expect(retry.is_committed());
        try physical.feed(retry_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, authoritative);
        try expect_grid_and_cursor_equal(uninterrupted, physical);
    }
}

test "flushFrame shadow feed retry converges physical and authoritative grids" {
    var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted.deinit();
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(std.testing.allocator);
    _ = try flush_test_frame(&uninterrupted, &uninterrupted_sink, .{});

    var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer authoritative.deinit();
    var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer physical.deinit();
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    shadow_test_fault = .normal_clone_feed;
    defer shadow_test_fault = .none;

    const failed = try flush_test_frame(&authoritative, &sink, .{});
    try std.testing.expectEqual(ShadowCommitState.shadow_feed_failed, failed.state());
    try physical.feed(sink.bytes.items);

    var retry_plan = testPlan();
    try retry_plan.invalidation.append(failed.retry_invalidation().?);
    retry_plan.footer_clean_allowed = false;
    var retry_sink = TestSink{};
    defer retry_sink.deinit(std.testing.allocator);
    const retry = try flush_test_frame(&authoritative, &retry_sink, .{ .plan = retry_plan });
    try std.testing.expect(retry.is_committed());
    try physical.feed(retry_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, authoritative);
    try expect_grid_and_cursor_equal(uninterrupted, physical);
}

test "flushFrame retries a cut resize or external clear to uninterrupted state, and a cut reset ends fx" {
    for (std.meta.tags(RecoveryScenario)) |scenario| {
        const plan = try recovery_scenario_plan(scenario);

        var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer uninterrupted.deinit();
        try uninterrupted.feed("\x1b[1;1Hold\x1b[2;1Hstate");
        var uninterrupted_physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer uninterrupted_physical.deinit();
        try prepare_physical_grid_for_scenario(&uninterrupted_physical, scenario);
        var uninterrupted_movement = try prepareTerminalMovementForFrame(
            std.testing.allocator,
            &uninterrupted,
            .{},
            0,
            0,
            plan.layout.cols,
            plan.layout.rows,
            0,
            .none,
            FrameReset.fromPlanWithPasteEvents(plan.reset_terminal, false, true),
            .styled,
        );
        defer uninterrupted_movement.deinit(std.testing.allocator);
        var uninterrupted_sink = TestSink{};
        defer uninterrupted_sink.deinit(std.testing.allocator);
        const uninterrupted_result = try flush_test_frame(
            &uninterrupted,
            &uninterrupted_sink,
            .{
                .plan = plan,
                .surface_shadow = uninterrupted_movement.post_movement,
                .prepared_movement = &uninterrupted_movement,
            },
        );
        try std.testing.expect(uninterrupted_result.is_committed());
        try uninterrupted_physical.feed(uninterrupted_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, uninterrupted_physical);

        var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer authoritative.deinit();
        try authoritative.feed("\x1b[1;1Hold\x1b[2;1Hstate");
        var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer physical.deinit();
        try prepare_physical_grid_for_scenario(&physical, scenario);
        var movement = try prepareTerminalMovementForFrame(
            std.testing.allocator,
            &authoritative,
            .{},
            0,
            0,
            plan.layout.cols,
            plan.layout.rows,
            0,
            .none,
            FrameReset.fromPlanWithPasteEvents(plan.reset_terminal, false, true),
            .styled,
        );
        defer movement.deinit(std.testing.allocator);
        var failing_sink = TestSink{ .fail_after_prefix = 3 };
        defer failing_sink.deinit(std.testing.allocator);
        if (scenario == .reset) {
            // This sink cannot keep the cut frame's tail, and the next frame
            // would replay the reset again from the start, so a cut reset
            // ends fx (`recoverPartialFrame`).
            try std.testing.expectError(error.TerminalRedrawCut, flush_test_frame(
                &authoritative,
                &failing_sink,
                .{
                    .plan = plan,
                    .surface_shadow = movement.post_movement,
                    .prepared_movement = &movement,
                },
            ));
            continue;
        }
        const failed = try flush_test_frame(
            &authoritative,
            &failing_sink,
            .{
                .plan = plan,
                .surface_shadow = movement.post_movement,
                .prepared_movement = &movement,
            },
        );
        try std.testing.expect(!failed.is_committed());
        try physical.feed(failing_sink.bytes.items);

        var retry_plan = plan;
        try retry_plan.invalidation.append(failed.retry_invalidation().?);
        retry_plan.footer_clean_allowed = false;
        var retry_movement = try prepareTerminalMovementForFrame(
            std.testing.allocator,
            &authoritative,
            .{},
            0,
            0,
            retry_plan.layout.cols,
            retry_plan.layout.rows,
            0,
            .none,
            FrameReset.fromPlanWithPasteEvents(retry_plan.reset_terminal, false, true),
            .styled,
        );
        defer retry_movement.deinit(std.testing.allocator);
        var retry_sink = TestSink{};
        defer retry_sink.deinit(std.testing.allocator);
        const retry = try flush_test_frame(
            &authoritative,
            &retry_sink,
            .{
                .plan = retry_plan,
                .surface_shadow = retry_movement.post_movement,
                .prepared_movement = &retry_movement,
            },
        );
        try std.testing.expect(retry.is_committed());
        try physical.feed(retry_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, authoritative);
        try expect_grid_and_cursor_equal(uninterrupted, physical);
    }
}

test "flushFrame partial retry invalidation follows repaint window" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .external_clear, .top = 3, .bottom = 4 });
    plan.footer_clean_allowed = false;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{ .fail = true };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = false }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
    try std.testing.expectEqual(paint_plan.FrameInvalidationReason.partial_write, result.next_invalidation.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 3), result.next_invalidation.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 4), result.next_invalidation.ranges()[0].bottom);
}

test "flushFrame reports accepted scroll before later partial write" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const plan = testPlan();
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    var sink = TestSink{ .fail_after_scroll_rows = 1 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 1), result.terminal_scroll_rows_committed);
    try std.testing.expect(result.bytes_written > 0);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[4;1H\n") != null);
    try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(2, 1).?.codepoint);
}

test "flushFrame preserves OSC 8 hyperlink diff output" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 16, 4);
    defer previous.deinit();

    var plan = testPlan();
    plan.layout.cols = 16;
    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "\x1b]8;;https://example.com\x1b\\X\x1b]8;;\x1b\\", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 3, .col = 2, .visible = true };

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(surface.plan.layout.rows, 1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b]8;;https://example.com\x1b\\") != null);
    const cell = previous.cellAt(2, 1).?;
    try std.testing.expect(cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings("https://example.com", previous.hyperlinkUrl(cell.style.hyperlink_id).?);
}

test "recovery bytes restore disabled autowrap in unsynchronized steady state" {
    try std.testing.expectEqualStrings(
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?7l\x1b[?25h",
        recoveryBytes(false, false),
    );
}

test "recovery bytes restore disabled autowrap in synchronized steady state" {
    try std.testing.expectEqualStrings(
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?7l\x1b[?25h",
        recoveryBytes(true, false),
    );
}

test "recovery bytes preserve enabled autowrap" {
    try std.testing.expectEqualStrings(
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?25h",
        recoveryBytes(false, true),
    );
    try std.testing.expectEqualStrings(
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?25h",
        recoveryBytes(true, true),
    );
}

test "recovery bytes clear a stranded temporary autowrap mode" {
    var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shadow.deinit();
    shadow.autowrap = false;
    shadow.defer_sync_updates = false;
    try shadow.feed("\x1b[?7h");
    try std.testing.expect(shadow.autowrap);

    try shadow.feed(recoveryBytes(false, false));
    try std.testing.expect(authoritativeShadowHasSteadyState(shadow, false, true));
}

test "authoritative shadow steady state rejects mode presentation and cursor drift" {
    var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shadow.deinit();
    shadow.defer_sync_updates = false;
    shadow.autowrap = false;
    shadow.cursor_visible = true;

    try std.testing.expect(authoritativeShadowHasSteadyState(shadow, false, true));

    shadow.defer_sync_updates = true;
    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, false, true));
    shadow.defer_sync_updates = false;

    shadow.sync_active = true;
    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, false, true));
    shadow.sync_active = false;

    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, true, true));
    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, false, false));

    shadow.current_style.flags.bold = true;
    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, false, true));
    shadow.current_style.flags.bold = false;

    shadow.current_style.hyperlink_id = 1;
    try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, false, true));
}

test "authoritative shadow steady state rejects a parser left inside a sequence or a character" {
    // A write cut there leaves the parser mid-way, which the next frame's
    // clone (`cloneAuthoritativeShadow`) drops; the recovery bytes end it.
    for ([_][]const u8{ "\x1b[2;", "\x1b]8;;https://example.com", "\x1bPq#0", "ab\xe7\x95" }) |cut| {
        var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer shadow.deinit();
        shadow.defer_sync_updates = false;
        try shadow.feed(cut);
        try std.testing.expect(!authoritativeShadowHasSteadyState(shadow, true, true));
        try shadow.feed(recoveryBytes(false, true));
        try std.testing.expect(authoritativeShadowHasSteadyState(shadow, true, true));
    }
}

test "accepted scroll counting simulates the accepted wire prefix" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    const wire = "\x1b[4;1H\n\nbody";
    const move_len = "\x1b[4;1H".len;

    try std.testing.expectEqual(@as(u16, 0), (try attributeAcceptedTerminalScrollRows(std.testing.allocator, &previous, 8, 4, wire, move_len, .{})).totalScrollRows());
    try std.testing.expectEqual(@as(u16, 1), (try attributeAcceptedTerminalScrollRows(std.testing.allocator, &previous, 8, 4, wire, move_len + 1, .{})).totalScrollRows());
    try std.testing.expectEqual(@as(u16, 2), (try attributeAcceptedTerminalScrollRows(std.testing.allocator, &previous, 8, 4, wire, wire.len, .{})).totalScrollRows());
}

test "frame scroll attribution rejects repaint tail scroll rows" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        validateFrameScrollAttribution(
            std.testing.allocator,
            &previous,
            8,
            4,
            "\x1b[4;1H\n",
            .{},
            .{
                .planned_scroll_rows = 0,
                .materialized_scroll_rows = 0,
                .alignment_scroll_rows = 0,
                .expected_scroll_rows = 0,
            },
        ),
    );
}

test "terminal movement materializes appended document rows before alignment scroll" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[?7l\x1b[2;3H");

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{ .bytes = "new1\r\nnew2\r\nnew3\r\n", .start_row = 3, .start_col = 1 },
        3,
        3,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    var terminal = try previous.duplicate(std.testing.allocator);
    defer terminal.deinit();
    try expectSameFrameStart(previous, terminal);
    var stats: vt_emulator.FeedStats = .{};
    try terminal.feedWithStats(movement.bytes, &stats);
    try std.testing.expectEqual(@as(u16, 3), stats.scroll_rows);
    try std.testing.expect(movement.document_append_end > 0);
    try std.testing.expectEqual(@as(u16, 2), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "new1\r\nnew2\r\nnew3\r\n") != null);
}

test "terminal movement records document append range relative to frame prefix" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{ .bytes = "next\r\n", .start_row = 4, .start_col = 1 },
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    const frame_prefix_len: usize = 9;
    const range = movement.documentAppendWireRange(frame_prefix_len);
    try std.testing.expect(movement.document_append_end > movement.document_append_start);
    try std.testing.expectEqual(frame_prefix_len + movement.document_append_start, range.start);
    try std.testing.expectEqual(frame_prefix_len + movement.document_append_end, range.end);
    try std.testing.expect(!range.committed(range.start));
    try std.testing.expect(range.interrupted(range.start + 1));
    try std.testing.expect(range.committed(range.end));
    try std.testing.expect(!range.interrupted(range.end));
}

test "terminal movement rejects bare LF document bytes" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        prepareTerminalMovementForFrame(
            std.testing.allocator,
            &previous,
            .{ .bytes = "bad\n", .start_row = 4, .start_col = 1 },
            1,
            1,
            8,
            4,
            0,
            .none,
            .none,
            .styled,
        ),
    );
}

test "terminal movement plans decomposed text by display width" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 4, 4);
    defer previous.deinit();

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{
            .bytes = "e\u{0301}e\u{0301}e\u{0301}e\u{0301}e\u{0301}",
            .start_row = 4,
            .start_col = 1,
        },
        1,
        1,
        4,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);
}

test "terminal movement brackets document append with temporary autowrap restoration" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.autowrap = false;

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{
            .bytes = "wrapped\r\n",
            .start_row = 4,
            .start_col = 1,
        },
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    const enable = std.mem.find(u8, movement.bytes, "\x1b[?7h") orelse return error.TestExpectedAutowrapEnable;
    const append = std.mem.find(u8, movement.bytes, "wrapped\r\n") orelse return error.TestExpectedAppendBytes;
    const disable = std.mem.find(u8, movement.bytes, "\x1b[?7l") orelse return error.TestExpectedAutowrapDisable;
    try std.testing.expect(enable < append);
    try std.testing.expect(append < disable);
    try std.testing.expect(!movement.post_movement.autowrap);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);
}

test "terminal movement clears stale rows after the exact append cursor" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1Hprefix--\x1b[4;1Hfooter--");

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{ .bytes = "\r\nnext\r\n", .start_row = 3, .start_col = 7 },
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(std.testing.allocator);
    try movement.post_movement.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings("prefix", row_text.items);
    row_text.clearRetainingCapacity();
    try movement.post_movement.rowTextTrimmed(3, &row_text);
    try std.testing.expectEqualStrings("next", row_text.items);
}

test "terminal movement preserves an occupied exact-width append endpoint" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1H12345678\x1b[4;1Hfooter--");

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{ .bytes = "\r\nnext\r\n", .start_row = 3, .start_col = 8 },
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(std.testing.allocator);
    try movement.post_movement.rowTextTrimmed(2, &row_text);
    try std.testing.expectEqualStrings("12345678", row_text.items);
    row_text.clearRetainingCapacity();
    try movement.post_movement.rowTextTrimmed(3, &row_text);
    try std.testing.expectEqualStrings("next", row_text.items);
}

test "terminal movement rejects materialized rows beyond plan" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        prepareTerminalMovementForFrame(
            std.testing.allocator,
            &previous,
            .{
                .bytes = "one\r\ntwo\r\n",
                .start_row = 4,
                .start_col = 1,
            },
            1,
            1,
            8,
            4,
            0,
            .none,
            .none,
            .styled,
        ),
    );
}

test "flushFrame rejects stale prepared movement metadata" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{},
        0,
        0,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        movement.validateForCommit(&previous, 7, 4, 0, 0, .none, .none, false, .styled),
    );
    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        movement.validateForCommit(&previous, 8, 4, 0, 0, .none, .clear, false, .styled),
    );
    // A movement prepared styled cannot carry a neutral frame's append.
    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        movement.validateForCommit(&previous, 8, 4, 0, 0, .none, .none, false, .neutral),
    );
    try movement.validateForCommit(&previous, 8, 4, 0, 0, .none, .none, false, .styled);
}

test "flushFrame rejects complete write with wrong applied rows" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{},
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        movement.validateCompleteWrite(10, 10, .{}),
    );
}

test "reset replay uses materialized append rows as the complete write expectation" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1HSTALE");
    var plan = testPlan();
    plan.reset_terminal = true;
    var surface = try makeSurface(std.testing.allocator, previous, plan);
    defer surface.deinit();

    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "replay\r\n",
        .start_row = 4,
        .start_col = 1,
        .reset_replay = true,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        document_append,
        0,
        0,
        8,
        4,
        0,
        .none,
        .clear,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    var row_index: u16 = 1;
    while (row_index <= movement.post_movement.rows) : (row_index += 1) {
        row.clearRetainingCapacity();
        try movement.post_movement.rowTextTrimmed(row_index, &row);
        try std.testing.expect(std.mem.find(u8, row.items, "STALE") == null);
    }
    try std.testing.expect(movement.scroll_rows.materialized_scroll_rows > 0);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .document_append = document_append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(result.terminal_scroll_rows_committed > 0);
    const receipt = result.scroll_commit_receipt orelse return error.TestExpectedScrollCommitReceipt;
    try std.testing.expectEqual(@as(u16, 0), receipt.planned_terminal_scroll_rows);
    try std.testing.expectEqual(result.terminal_scroll_rows_committed, receipt.expected_terminal_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), receipt.accepted_terminal_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), receipt.unplanned_terminal_scroll_rows);
    try std.testing.expect(receipt.complete());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[3J") != null);
}

test "reset replay permits an empty document append" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1HSTALE");

    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        .{ .reset_replay = true },
        0,
        0,
        8,
        4,
        0,
        .none,
        .clear,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    var row_index: u16 = 1;
    while (row_index <= movement.post_movement.rows) : (row_index += 1) {
        row.clearRetainingCapacity();
        try movement.post_movement.rowTextTrimmed(row_index, &row);
        try std.testing.expect(std.mem.find(u8, row.items, "STALE") == null);
    }
}

/// A reset replay document for the 8x4 test screen and its `DocumentSkip`
/// over the first `skipped_rows` rows. With `open_background`, the last
/// skipped row turns a background color on, so the skip resumes with it.
/// The 5 + `extra_rows` row advances after the skip carry background colors
/// across row ends and wraps, so a row a scroll reveals is erased with a
/// color. Fewer than 7 of them leave rows on the screen that a full feed
/// reveals by scrolling and a cursor at the top would reveal by moving down.
const TestResetReplay = struct {
    bytes: []u8,
    resume_bytes: []u8,
    skip: frame_scroll_plan.DocumentSkip,

    fn init(alloc: Allocator, skipped_rows: u16, open_background: bool, extra_rows: u16) !TestResetReplay {
        var document: std.Io.Writer.Allocating = .init(alloc);
        defer document.deinit();
        var row: u16 = 0;
        while (row < skipped_rows) : (row += 1) {
            if (open_background and row + 1 == skipped_rows) try document.writer.writeAll("\x1b[48;5;236m");
            try document.writer.print("s{d}\r\n", .{row});
        }
        const skip_len = document.written().len;
        try document.writer.writeAll("gray\r\n\x1b[48;5;24mwraps past the edge\r\n\x1b[0mplain\r\n");
        row = 0;
        while (row < extra_rows) : (row += 1) try document.writer.writeAll("\x1b[41mred\r\n\x1b[0m");
        try document.writer.writeAll("tail");

        var presentation = try vt_emulator.Grid.init(alloc, 8, 1);
        defer presentation.deinit();
        var skipped_stats: vt_emulator.FeedStats = .{};
        try presentation.feedWithStats(document.written()[0..skip_len], &skipped_stats);
        var resume_bytes: std.Io.Writer.Allocating = .init(alloc);
        defer resume_bytes.deinit();
        try presentation.writePresentationResume(&resume_bytes.writer);
        var after_stats: vt_emulator.FeedStats = .{};
        try presentation.feedWithStats(document.written()[skip_len..], &after_stats);
        if (skipped_stats.scroll_rows != skipped_rows or after_stats.scroll_rows < 4) return error.TestUnexpectedResult;

        const owned_resume = try resume_bytes.toOwnedSlice();
        errdefer alloc.free(owned_resume);
        return .{
            .bytes = try document.toOwnedSlice(),
            .resume_bytes = owned_resume,
            .skip = .{
                .len = skip_len,
                .rows = skipped_rows,
                .rows_after = after_stats.scroll_rows,
                .cols = 8,
                .resume_bytes = owned_resume,
            },
        };
    }

    fn deinit(self: TestResetReplay, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.resume_bytes);
    }

    fn append(self: TestResetReplay, start_row: u16, with_skip: bool) frame_scroll_plan.FrameDocumentAppend {
        return .{
            .bytes = self.bytes,
            .start_row = start_row,
            .start_col = 1,
            .reset_replay = true,
            .skip = if (with_skip) self.skip else null,
        };
    }
};

test "a reset replay skip leaves the cells and scroll count of a full feed, background erase included" {
    const alloc = std.testing.allocator;
    defer vt_emulator.colors_enabled = true;
    const presentations = [_]struct { colors: bool, presentation: frame_surface.FramePresentation }{
        .{ .colors = true, .presentation = .styled },
        .{ .colors = false, .presentation = .styled },
        .{ .colors = true, .presentation = .neutral },
    };
    for (presentations) |case| for ([_]bool{ false, true }) |open_background| {
        vt_emulator.colors_enabled = case.colors;
        var skipped_rows: u16 = 1;
        while (skipped_rows <= 10) : (skipped_rows += 1) for (0..4) |extra_rows| {
            const replay = try TestResetReplay.init(alloc, skipped_rows, open_background, @intCast(extra_rows));
            defer replay.deinit(alloc);
            for ([_]u16{ 1, 3 }) |start_row| {
                var previous = try vt_emulator.Grid.init(alloc, 8, 4);
                defer previous.deinit();
                try previous.feed("old\r\nrows\r\nhere");

                var whole = try prepareTerminalMovementForFrame(alloc, &previous, replay.append(start_row, false), 0, 0, 8, 4, 0, .none, .clear, case.presentation);
                defer whole.deinit(alloc);
                // The skip resumes with the background its last row opened,
                // presented as the document is.
                var skipping = try prepareTerminalMovementForFrame(alloc, &previous, replay.append(start_row, true), 0, 0, 8, 4, 0, .none, .clear, case.presentation);
                defer skipping.deinit(alloc);

                try std.testing.expect(skipping.segments.document_append.skip != null);
                try std.testing.expectEqualStrings(whole.bytes, skipping.bytes);
                try std.testing.expect(whole.post_movement.sameVisibleState(skipping.post_movement));
                try std.testing.expect(std.meta.eql(whole.scroll_rows, skipping.scroll_rows));
                try std.testing.expectEqual(whole.segments.document_append.scroll_rows, skipping.segments.document_append.scroll_rows);
                if (case.presentation == .neutral) for (skipping.post_movement.cells) |cell| {
                    try std.testing.expect(cell.style.eql(.{}));
                };
            }
        };
    };
}

test "with colors off, a color sequence that a document skip cuts in two still loses its color" {
    // The painter ends a skip after a row's line end, between sequences
    // (`frame_scroll_plan.DocumentSkip`); the append's writer does not rely
    // on it, and filters the document in one pass.
    const alloc = std.testing.allocator;
    defer vt_emulator.colors_enabled = true;
    vt_emulator.colors_enabled = false;
    const document = "ab\x1b[38;5;196;1mred\x1b[0m\r\nplain";
    var skip_len: usize = 3;
    while (skip_len < std.mem.findScalar(u8, document, 'r').?) : (skip_len += 1) {
        var previous = try vt_emulator.Grid.init(alloc, 8, 4);
        defer previous.deinit();
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = document,
            .start_row = 1,
            .start_col = 1,
            .reset_replay = true,
            .skip = .{ .len = skip_len, .rows = 1, .rows_after = 1, .cols = 8, .resume_bytes = "" },
        };
        var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 0, 0, 8, 4, 0, .none, .clear, .styled);
        defer movement.deinit(alloc);
        const written = movement.bytes[movement.segments.document_append.document_start..movement.document_append_end];
        try std.testing.expect(std.mem.find(u8, written, "196") == null);
        try std.testing.expect(std.mem.find(u8, written, "\x1b[1m") != null);
        for (movement.post_movement.cells) |cell| try std.testing.expect(cell.style.fg.eql(.default));
    }
}

test "a write cut anywhere in a reset replay commits what a full feed commits" {
    defer vt_emulator.colors_enabled = true;
    for ([_]bool{ true, false }) |colors| {
        vt_emulator.colors_enabled = colors;
        try expectCutsCommitAsFullFeed(std.testing.allocator);
    }
}

fn expectCutsCommitAsFullFeed(alloc: Allocator) !void {
    const replay = try TestResetReplay.init(alloc, 9, true, 0);
    defer replay.deinit(alloc);
    var plan = testPlan();
    plan.reset_terminal = true;
    var seed = try vt_emulator.Grid.init(alloc, 8, 4);
    defer seed.deinit();
    try seed.feed("old\r\nrows");

    var whole_movement = try prepareTerminalMovementForFrame(alloc, &seed, replay.append(1, false), 0, 0, 8, 4, 0, .none, .clear, .styled);
    defer whole_movement.deinit(alloc);
    var skipping_movement = try prepareTerminalMovementForFrame(alloc, &seed, replay.append(1, true), 0, 0, 8, 4, 0, .none, .clear, .styled);
    defer skipping_movement.deinit(alloc);
    try std.testing.expect(skipping_movement.segments.document_append.skip != null);

    var complete_shadow = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
    defer complete_shadow.deinit();
    var complete_sink = TestSink{};
    defer complete_sink.deinit(alloc);
    const complete = try flush_test_frame(&complete_shadow, &complete_sink, .{
        .plan = plan,
        .surface_shadow = skipping_movement.post_movement,
        .document_append = replay.append(1, true),
        .prepared_movement = &skipping_movement,
    });
    try std.testing.expect(complete.is_committed());

    // Every cut, before, inside, and after the skipped rows, gives the same
    // result, bytes, and shadow as the same frame without a skip, and counts
    // the rows the cut-off terminal really scrolled.
    var cut: usize = 0;
    while (cut < complete_sink.bytes.items.len) : (cut += 1) {
        var whole_shadow = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
        defer whole_shadow.deinit();
        var whole_sink = TestSink{ .fail_after_prefix = cut };
        defer whole_sink.deinit(alloc);
        const whole = flush_test_frame(&whole_shadow, &whole_sink, .{
            .plan = plan,
            .surface_shadow = whole_movement.post_movement,
            .document_append = replay.append(1, false),
            .prepared_movement = &whole_movement,
        });

        var skipping_shadow = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
        defer skipping_shadow.deinit();
        var skipping_sink = TestSink{ .fail_after_prefix = cut };
        defer skipping_sink.deinit(alloc);
        const skipping = flush_test_frame(&skipping_shadow, &skipping_sink, .{
            .plan = plan,
            .surface_shadow = skipping_movement.post_movement,
            .document_append = replay.append(1, true),
            .prepared_movement = &skipping_movement,
        });

        try std.testing.expectEqualStrings(whole_sink.bytes.items, skipping_sink.bytes.items);
        try std.testing.expect(whole_shadow.sameVisibleState(skipping_shadow));
        if (whole) |whole_result| {
            const skipping_result = try skipping;
            try std.testing.expectEqual(whole_result.state(), skipping_result.state());
            try std.testing.expectEqual(whole_result.bytes_written, skipping_result.bytes_written);
            try std.testing.expectEqual(whole_result.document_append_applied(), skipping_result.document_append_applied());
            try std.testing.expectEqual(whole_result.terminal_scroll_rows_committed, skipping_result.terminal_scroll_rows_committed);
            try std.testing.expect(std.meta.eql(whole_result.scroll_commit_receipt, skipping_result.scroll_commit_receipt));

            var physical = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
            defer physical.deinit();
            var physical_stats: vt_emulator.FeedStats = .{};
            try physical.feedWithStats(skipping_sink.bytes.items, &physical_stats);
            try std.testing.expectEqual(physical_stats.scroll_rows, skipping_result.terminal_scroll_rows_applied());
        } else |whole_err| {
            try std.testing.expectError(whole_err, skipping);
        }
    }
}

test "terminal movement rejects append outside target geometry" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        prepareTerminalMovementForFrame(
            std.testing.allocator,
            &previous,
            .{ .bytes = "row\r\n", .start_row = 5, .start_col = 1 },
            0,
            0,
            8,
            4,
            0,
            .none,
            .none,
            .styled,
        ),
    );
}

test "terminal movement rejects alignment row mismatch" {
    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        validateAlignmentScrollRows(1, 2),
    );
}

test "prepared movement keeps scrolled-out and visible append links before painted links" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 16, 4);
    defer previous.deinit();
    try previous.feed("\x1b]8;;https://old.example\x1b\\\x1b]8;;\x1b\\");

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\x1b]8;;https://a.example\x1b\\a\x1b]8;;\x1b\\\r\n" ++
            "1\r\n2\r\n3\r\n4\r\n" ++
            "\x1b]8;;https://b.example\x1b\\b\x1b]8;;\x1b\\",
        .start_row = 4,
        .start_col = 1,
    };
    const scroll_plan = frame_scroll_plan.merge(4, 1, 0, 5);
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.terminal_scroll_rows,
        16,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 5), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqualStrings("https://old.example", movement.post_movement.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://a.example", movement.post_movement.hyperlinkUrl(2).?);
    try std.testing.expectEqualStrings("https://b.example", movement.post_movement.hyperlinkUrl(3).?);

    var plan = testPlan();
    plan.layout.cols = 16;
    var surface = try frame_surface.FrameSurface.initFromShadow(
        std.testing.allocator,
        plan,
        movement.post_movement,
    );
    defer surface.deinit();
    _ = try surface.writeAnsiBand(
        2,
        1,
        "\x1b]8;;https://b.example\x1b\\B\x1b]8;;\x1b\\",
        .transcript,
        .same_owner,
    );
    _ = try surface.writeAnsiBand(
        3,
        1,
        "\x1b]8;;https://c.example\x1b\\C\x1b]8;;\x1b\\",
        .footer,
        .same_owner,
    );
    surface.cursor_target = .{ .row = 3, .col = 2, .visible = true };
    try std.testing.expectEqualStrings("https://old.example", surface.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://a.example", surface.hyperlinkUrl(2).?);
    try std.testing.expectEqualStrings("https://b.example", surface.hyperlinkUrl(3).?);
    try std.testing.expectEqualStrings("https://c.example", surface.hyperlinkUrl(4).?);

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = scroll_plan,
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 5), result.terminal_scroll_rows_committed);
    try std.testing.expect(result.document_append_committed);
    try std.testing.expectEqualStrings("https://old.example", previous.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://a.example", previous.hyperlinkUrl(2).?);
    try std.testing.expectEqualStrings("https://b.example", previous.hyperlinkUrl(3).?);
    try std.testing.expectEqualStrings("https://c.example", previous.hyperlinkUrl(4).?);
}

test "flushFrame reports a write cut inside its document append as a partial write" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .fail_after_prefix = 10 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(1),
        .document_append = .{ .bytes = "x\r\n", .start_row = 4, .start_col = 1 },
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.state());
    try std.testing.expect(!result.document_append_applied());
    try std.testing.expectEqual(@as(u16, 0), result.terminal_scroll_rows_applied());
}

test "flushFrame acknowledges complete document append before later repaint failure" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "x\r\n",
        .start_row = 4,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        1,
        1,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    var sink = TestSink{
        .fail_after_prefix = "\x1b[?25l".len + movement.document_append_end,
    };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(1),
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expect(result.document_append_committed);
    try std.testing.expectEqual(@as(u16, 1), result.terminal_scroll_rows_committed);
}

test "flushFrame retry acknowledges document append and scroll exactly once" {
    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "x\r\n",
        .start_row = 4,
        .start_col = 1,
    };
    const scroll_plan = testScrollPlan(1);

    var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted.deinit();
    var uninterrupted_physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted_physical.deinit();
    var uninterrupted_movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &uninterrupted,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.terminal_scroll_rows,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer uninterrupted_movement.deinit(std.testing.allocator);
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(std.testing.allocator);
    const uninterrupted_result = try flush_test_frame(
        &uninterrupted,
        &uninterrupted_sink,
        .{
            .surface_shadow = uninterrupted_movement.post_movement,
            .scroll_rows = scroll_plan.terminal_scroll_rows,
            .document_append = append,
            .prepared_movement = &uninterrupted_movement,
        },
    );
    try std.testing.expect(uninterrupted_result.is_committed());
    try uninterrupted_physical.feed(uninterrupted_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, uninterrupted_physical);

    var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer authoritative.deinit();
    var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer physical.deinit();
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &authoritative,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.terminal_scroll_rows,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    const frame_prefix_len = "\x1b[?2026h".len + "\x1b[?25l".len;
    var failing_sink = TestSink{
        .fail_after_prefix = frame_prefix_len + movement.document_append_end,
    };
    defer failing_sink.deinit(std.testing.allocator);
    const failed = try flush_test_frame(
        &authoritative,
        &failing_sink,
        .{
            .surface_shadow = movement.post_movement,
            .scroll_rows = scroll_plan.terminal_scroll_rows,
            .document_append = append,
            .prepared_movement = &movement,
        },
    );
    try std.testing.expect(!failed.is_committed());
    try std.testing.expect(failed.document_append_applied());
    try std.testing.expectEqual(@as(u16, 1), failed.scrollCommit(scroll_plan).physical_terminal_scroll_rows);
    try physical.feed(failing_sink.bytes.items);

    var retry_plan = testPlan();
    try retry_plan.invalidation.append(failed.retry_invalidation().?);
    retry_plan.footer_clean_allowed = false;
    var retry_movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &authoritative,
        .{},
        0,
        0,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer retry_movement.deinit(std.testing.allocator);
    var retry_sink = TestSink{};
    defer retry_sink.deinit(std.testing.allocator);
    const retry = try flush_test_frame(
        &authoritative,
        &retry_sink,
        .{
            .plan = retry_plan,
            .surface_shadow = retry_movement.post_movement,
            .prepared_movement = &retry_movement,
        },
    );
    try std.testing.expect(retry.is_committed());
    try std.testing.expect(std.mem.find(u8, retry_sink.bytes.items, append.bytes) == null);
    try physical.feed(retry_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, authoritative);
    try expect_grid_and_cursor_equal(uninterrupted, physical);
}

test "sink progress validator rejects accepted bytes beyond supplied frame" {
    try std.testing.expectError(
        error.InvalidFrameSinkProgress,
        acceptedBytesForSinkResult("abc", .{ .partial = .{
            .accepted_bytes = 4,
            .err = error.TestFrameWriteFailure,
        } }),
    );
}

test "accepted frame write derives scroll and append state from accepted prefix" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const prefix = "\x1b[?25l";
    const append_scroll_prefix = "\x1b[4;1H\n";
    const wire = prefix ++ append_scroll_prefix ++ "append";
    const append_range = DocumentAppendWireRange{
        .start = prefix.len,
        .end = wire.len,
    };

    const before_append = try acceptedFrameWrite(
        std.testing.allocator,
        &previous,
        8,
        4,
        wire,
        .{ .partial = .{
            .accepted_bytes = prefix.len,
            .err = error.TestFrameWriteFailure,
        } },
        append_range,
        .{},
        null,
    );
    try std.testing.expectEqual(prefix.len, before_append.accepted_bytes);
    try std.testing.expectEqual(@as(u16, 0), before_append.applied_scroll_rows);
    try std.testing.expect(!before_append.document_append_committed);
    try std.testing.expect(!before_append.document_append_interrupted);

    const during_append = try acceptedFrameWrite(
        std.testing.allocator,
        &previous,
        8,
        4,
        wire,
        .{ .partial = .{
            .accepted_bytes = prefix.len + append_scroll_prefix.len,
            .err = error.TestFrameWriteFailure,
        } },
        append_range,
        .{},
        null,
    );
    try std.testing.expectEqual(@as(u16, 1), during_append.applied_scroll_rows);
    try std.testing.expect(!during_append.document_append_committed);
    try std.testing.expect(during_append.document_append_interrupted);

    const complete = try acceptedFrameWrite(
        std.testing.allocator,
        &previous,
        8,
        4,
        wire,
        .complete,
        append_range,
        .{},
        null,
    );
    try std.testing.expectEqual(wire.len, complete.accepted_bytes);
    try std.testing.expectEqual(@as(u16, 1), complete.applied_scroll_rows);
    try std.testing.expect(complete.document_append_committed);
    try std.testing.expect(!complete.document_append_interrupted);
}

test "accepted frame write attributes partial scroll to the accepted movement segment" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "doc\r\n",
        .start_row = 4,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovementForFrame(
        std.testing.allocator,
        &previous,
        append,
        2,
        2,
        8,
        4,
        0,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);

    const prefix = "\x1b[?25l";
    const tail = "\x1b[2;1H\x1b[2K";
    var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wire.deinit();
    try wire.writer.writeAll(prefix);
    try wire.writer.writeAll(movement.bytes);
    try wire.writer.writeAll(tail);
    const wire_bytes = wire.written();

    const frame_segments = FrameMovementSegments.fromPreparedMovement(prefix.len, movement);
    const append_range = movement.documentAppendWireRange(prefix.len);
    const after_document = try acceptedFrameWrite(
        std.testing.allocator,
        &previous,
        8,
        4,
        wire_bytes,
        .{ .partial = .{
            .accepted_bytes = prefix.len + movement.segments.document_append.end,
            .err = error.TestFrameWriteFailure,
        } },
        append_range,
        frame_segments,
        null,
    );
    try std.testing.expectEqual(@as(u16, 1), after_document.applied_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), after_document.scroll_attribution.document_append_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), after_document.scroll_attribution.alignment_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), after_document.scroll_attribution.paint_tail_scroll_rows);

    const after_alignment = try acceptedFrameWrite(
        std.testing.allocator,
        &previous,
        8,
        4,
        wire_bytes,
        .{ .partial = .{
            .accepted_bytes = prefix.len + movement.bytes.len,
            .err = error.TestFrameWriteFailure,
        } },
        append_range,
        frame_segments,
        null,
    );
    try std.testing.expectEqual(@as(u16, 2), after_alignment.applied_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), after_alignment.scroll_attribution.document_append_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), after_alignment.scroll_attribution.alignment_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), after_alignment.scroll_attribution.neutralScrollRows());
}

test "flushFrame partial write before scroll reports zero applied rows after cleanup" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo");

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .fail_after_prefix = 2 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 0), result.terminal_scroll_rows_committed);
    try std.testing.expectEqual(@as(usize, 2), sink.write_calls);
    try std.testing.expectEqual(@as(u21, 'o'), previous.cellAt(1, 1).?.codepoint);
}

test "flushFrame partial write after all scroll rows repairs accepted physical scroll" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .fail_after_scroll_rows = 2 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(2),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_committed);
    try std.testing.expectEqual(@as(u21, 't'), previous.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'h'), previous.cellAt(1, 2).?.codepoint);
}

test "flushFrame cloned shadow feed failure repairs accepted physical scroll only" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    previous.autowrap = false;
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");

    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    shadow_test_fault = .normal_clone_feed;
    defer shadow_test_fault = .none;

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(2),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expectEqual(ShadowCommitState.shadow_feed_failed, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_committed);
    try std.testing.expectEqual(@as(u21, 't'), previous.cellAt(1, 1).?.codepoint);
    try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));
}

test "flushFrame cleanup rejection stops retry and row acknowledgment" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .fail = true, .fail_on_call = 2 };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    try std.testing.expectError(error.TerminalSyncRecoveryFailed, flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    }));
    try std.testing.expectEqual(@as(usize, 2), sink.write_calls);
}

test "flushFrame closes as a hang-up when the terminal hung up during the write" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .hung_up = true };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    try std.testing.expectError(error.TerminalHungUp, flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    }));
    // The frame and its cleanup were each written once.
    try std.testing.expectEqual(@as(usize, 2), sink.write_calls);
}

test "flushFrame rejects impossible sink progress" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{ .invalid_progress = true };
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};

    try std.testing.expectError(error.InvalidFrameSinkProgress, flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    }));
}

test "flushFrame committed authoritative clone preserves immediate apply and DECAWM off" {
    inline for (.{ false, true }) |synchronized_update| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        previous.autowrap = false;

        var surface = try makeSurface(std.testing.allocator, previous, testPlan());
        defer surface.deinit();
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);
        var metrics: Metrics = .{};

        _ = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
            .synchronized_update = synchronized_update,
            .scroll_plan = testScrollPlan(0),
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });

        try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));
    }
}

test "flushFrame invalid authoritative clone returns retryable shadow recovery" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    var surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer surface.deinit();
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    shadow_test_fault = .normal_clone_invalid;
    defer shadow_test_fault = .none;

    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = false,
        .scroll_plan = testScrollPlan(0),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expectEqual(ShadowCommitState.shadow_feed_failed, result.shadow_state);
    try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
    try std.testing.expectEqual(
        paint_plan.FrameInvalidationReason.shadow_feed_failure,
        result.next_invalidation.ranges()[0].reason,
    );
    try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(2, 1).?.codepoint);
}

test "CAN prefixed cleanup recovers cuts inside CSI and OSC state" {
    var csi = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer csi.deinit();
    csi.defer_sync_updates = false;
    try csi.feed("\x1b[?2026h\x1b[2;");
    try csi.feed(recoveryBytes(true, true));
    try std.testing.expect(authoritativeShadowHasSteadyState(csi, true, true));

    var osc = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer osc.deinit();
    osc.defer_sync_updates = false;
    try osc.feed("\x1b]8;;https://bad.example");
    try osc.feed(recoveryBytes(false, true));
    try osc.feed("plain");
    try std.testing.expect(authoritativeShadowHasSteadyState(osc, true, true));
    try std.testing.expect(osc.cellAt(1, 1).?.style.eql(.{}));
}

test "checked cleanup closes active hyperlink and resets presentation before later text" {
    var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shadow.deinit();
    shadow.defer_sync_updates = false;
    try shadow.feed("\x1b]8;;https://example.com\x1b\\\x1b[31mlinked");
    try shadow.feed(recoveryBytes(false, true));
    try shadow.feed("\x1b[2;1Hplain");

    const plain = shadow.cellAt(2, 1).?;
    try std.testing.expect(plain.style.eql(.{}));
}

test "repairAcceptedScroll resizes atomically and preserves authoritative modes" {
    var shrink = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shrink.deinit();
    shrink.defer_sync_updates = false;
    shrink.autowrap = false;
    try shrink.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");
    try repairAcceptedScroll(std.testing.allocator, &shrink, 8, 3, 1);
    try std.testing.expectEqual(@as(u16, 3), shrink.rows);
    try std.testing.expectEqual(@as(u21, 't'), shrink.cellAt(1, 1).?.codepoint);
    try std.testing.expect(authoritativeShadowHasSteadyState(shrink, false, true));

    var grow = try vt_emulator.Grid.init(std.testing.allocator, 8, 3);
    defer grow.deinit();
    grow.defer_sync_updates = false;
    try grow.feed("\x1b[1;1Hone\x1b[2;1Htwo");
    try repairAcceptedScroll(std.testing.allocator, &grow, 8, 5, 1);
    try std.testing.expectEqual(@as(u16, 5), grow.rows);
    try std.testing.expect(authoritativeShadowHasSteadyState(grow, true, true));
}

test "repairAcceptedScroll deterministic failures leave authoritative shadow unchanged" {
    inline for (.{ ShadowTestFault.repair_resize, ShadowTestFault.repair_canonical_feed }) |fault| {
        var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer shadow.deinit();
        shadow.defer_sync_updates = false;
        try shadow.feed("\x1b[1;1Hone\x1b[2;1Htwo");
        shadow_test_fault = fault;
        defer shadow_test_fault = .none;

        try std.testing.expectError(
            error.ShadowScrollRepairFailed,
            repairAcceptedScroll(std.testing.allocator, &shadow, 8, 4, 1),
        );
        try std.testing.expectEqual(@as(u21, 'o'), shadow.cellAt(1, 1).?.codepoint);
    }
}

test "flushFrame accepted scroll repair preserves DECAWM off after successful commit" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    previous.autowrap = false;

    var first_surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer first_surface.deinit();
    var first_sink = TestSink{};
    defer first_sink.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    _ = try flushFrame(.{
        .previous = &previous,
        .surface = &first_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(first_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = first_sink.frameSink(),
        .metrics = &metrics,
    });

    var second_surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer second_surface.deinit();
    var second_sink = TestSink{ .fail_after_scroll_rows = 1 };
    defer second_sink.deinit(std.testing.allocator);
    const partial = try flushFrame(.{
        .previous = &previous,
        .surface = &second_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(second_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(1),
        .sink = second_sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, partial.shadow_state);
    try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));

    var retry_surface = try makeSurface(std.testing.allocator, previous, testPlan());
    defer retry_surface.deinit();
    var retry_sink = TestSink{};
    defer retry_sink.deinit(std.testing.allocator);
    const retry = try flushFrame(.{
        .previous = &previous,
        .surface = &retry_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(retry_surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = testScrollPlan(0),
        .sink = retry_sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expectEqual(ShadowCommitState.committed, retry.shadow_state);
    try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));
}

/// A terminal that takes the first `take` bytes of the first write and every
/// byte of the writes after it, and keeps what it took.
const CutAtSink = struct {
    take: usize,
    writes: usize = 0,
    taken: std.ArrayList(u8) = .empty,

    fn deinit(self: *CutAtSink) void {
        self.taken.deinit(std.testing.allocator);
    }

    fn frameSink(self: *CutAtSink) FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame };
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
        const self: *CutAtSink = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        const take = if (self.writes == 1) @min(self.take, bytes.len) else bytes.len;
        self.taken.appendSlice(std.testing.allocator, bytes[0..take]) catch |err| {
            return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        };
        if (take < bytes.len) return .{ .partial = .{ .accepted_bytes = take, .err = error.WouldBlock } };
        return .complete;
    }
};

/// A plan whose transcript band fills every row above a two-row footer.
fn cutTestPlan(cols: u16, rows: u16, cursor_visible: bool) paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = rows,
            .cols = cols,
            .content_bottom = rows - 2,
            .divider_top_row = rows - 1,
            .input_row = rows - 1,
        },
        .viewport = .{
            .top_row = 1,
            .bottom_row = rows - 2,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = rows - 2,
            .last_visible_row = rows - 2,
        },
        .footer = .{
            .top = rows - 1,
            .top_divider = rows - 1,
            .banner = rows - 1,
            .banner_active = false,
            .input_base = rows - 1,
            .picker_divider = rows - 1,
            .picker_start = rows,
            .bottom_divider = rows - 1,
            .hint = rows,
            .total_rows = 2,
        },
        .activity = null,
        .preserved_band = paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = rows - 2, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = rows - 1, .bottom = rows, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = rows - 1, .col = 1, .visible = cursor_visible },
    };
}

const CutFrame = struct {
    result: FrameCommitResult,
    /// The bytes the terminal took: the frame's first bytes, then any cleanup.
    taken: []u8,
};

/// Flushes one frame that appends `document_append` over `previous`, on a
/// terminal that takes `take` bytes of it. `previous` becomes the shadow.
fn flushCutFrame(
    alloc: Allocator,
    previous: *vt_emulator.Grid,
    plan: paint_plan.PaintPlan,
    scroll_plan: frame_scroll_plan.FrameScrollPlan,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    take: usize,
) !CutFrame {
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous.*);
    defer surface.deinit();
    var sink = CutAtSink{ .take = take };
    defer sink.deinit();
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .document_append = document_append,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    return .{ .result = result, .taken = try sink.taken.toOwnedSlice(alloc) };
}

/// Fails unless `copy`, a grid copied before a frame, reads the frame's bytes
/// from where `grid` stands: its cursor and modes. `Grid.clone` resets them.
fn expectSameFrameStart(grid: vt_emulator.Grid, copy: vt_emulator.Grid) !void {
    try std.testing.expectEqual(grid.cursor_row, copy.cursor_row);
    try std.testing.expectEqual(grid.cursor_col, copy.cursor_col);
    try std.testing.expectEqual(grid.pending_wrap, copy.pending_wrap);
    try std.testing.expectEqual(grid.autowrap, copy.autowrap);
    try std.testing.expectEqual(grid.defer_sync_updates, copy.defer_sync_updates);
}

fn expectGridsMatch(terminal: vt_emulator.Grid, shadow: vt_emulator.Grid) !void {
    var row: u16 = 1;
    while (row <= terminal.rows) : (row += 1) {
        if (!vt_emulator.Grid.rowsMatchAt(terminal, row, shadow, row)) {
            var want: std.ArrayList(u8) = .empty;
            defer want.deinit(std.testing.allocator);
            var got: std.ArrayList(u8) = .empty;
            defer got.deinit(std.testing.allocator);
            try terminal.rowTextTrimmed(row, &want);
            try shadow.rowTextTrimmed(row, &got);
            try std.testing.expectEqualStrings(want.items, got.items);
            return error.TestShadowRowCellsDiffer;
        }
    }
    try std.testing.expectEqual(terminal.cursor_row, shadow.cursor_row);
    try std.testing.expectEqual(terminal.cursor_col, shadow.cursor_col);
    try std.testing.expectEqual(terminal.cursor_visible, shadow.cursor_visible);
    try std.testing.expectEqual(terminal.autowrap, shadow.autowrap);
}

test "after a cut anywhere in a frame, even inside a wide character at the right margin, the shadow holds what the terminal took" {
    // The append ends its first row with a three-byte wide character in the
    // last two columns, so a cut inside it leaves the rest for the cleanup.
    // Whatever the cut, the shadow must hold what a terminal that took the
    // same bytes holds: the next frame is a diff against it.
    const alloc = std.testing.allocator;
    var base = try vt_emulator.Grid.init(alloc, 8, 4);
    defer base.deinit();
    base.defer_sync_updates = false;
    try base.feed("\x1b[1;1HROW1----\x1b[2;1HROW2----");
    const plan = cutTestPlan(8, 4, true);
    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "123456\xe6\x97\xa5\r\nnext\r\n",
        .start_row = 2,
        .start_col = 1,
    };
    var full = try base.duplicate(alloc);
    defer full.deinit();
    try expectSameFrameStart(base, full);
    const whole = try flushCutFrame(alloc, &full, plan, frame_scroll_plan.merge(4, 1, 0, 1), document_append, std.math.maxInt(usize));
    alloc.free(whole.taken);
    const wire_len = whole.result.bytes_written;
    var take: usize = 0;
    var cuts: usize = 0;
    while (take < wire_len) : (take += 1) {
        var shadow = try base.duplicate(alloc);
        defer shadow.deinit();
        try expectSameFrameStart(base, shadow);
        const frame = try flushCutFrame(alloc, &shadow, plan, frame_scroll_plan.merge(4, 1, 0, 1), document_append, take);
        defer alloc.free(frame.taken);
        if (frame.result.shadow_state != .terminal_partial_write) continue;
        cuts += 1;
        var terminal = try base.duplicate(alloc);
        defer terminal.deinit();
        try expectSameFrameStart(base, terminal);
        try terminal.feed(frame.taken);
        errdefer std.debug.print("cut after {d} of {d} bytes\n", .{ take, wire_len });
        try expectGridsMatch(terminal, shadow);
    }
    try std.testing.expect(cuts > 20);
}

test "a cut that took none of the frame leaves the shadow as it was, its cursor still hidden" {
    // A busy terminal that took nothing gets no cleanup, so the shadow must
    // not take the cleanup's cursor show either.
    const alloc = std.testing.allocator;
    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    shadow.cursor_visible = false;
    var target = try shadow.clone(alloc);
    defer target.deinit();
    try target.feed("\x1b[1;1Hhello");
    target.cursor_visible = false;
    const plan = cutTestPlan(8, 4, false);
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, target);
    defer surface.deinit();
    var sink = CutAtSink{ .take = 0 };
    defer sink.deinit();
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &shadow,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(4, 1),
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
    try std.testing.expectEqual(@as(usize, 0), sink.taken.items.len);
    try std.testing.expectEqual(@as(usize, 1), sink.writes);
    try std.testing.expect(!shadow.cursor_visible);
}

test "a cut in an append's leading move or clear is before its document, and a cut in its document leaves the cursor on the append's rows" {
    // Before the first document byte the terminal holds none of the append's
    // rows: the cursor is still where the frame before left it, or on a row
    // a band clear erased. Only the document's own bytes put rows on screen.
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, append: frame_scroll_plan.FrameDocumentAppend, scroll: u16 };
    const cases = [_]Case{
        .{ .name = "live append", .scroll = 0, .append = .{ .bytes = "row 04\r\nrow 05\r\nrow 06\r\n", .start_row = 4, .start_col = 1 } },
        .{ .name = "append from the last column", .scroll = 0, .append = .{ .bytes = "\r\nrow 05\r\nrow 06\r\n", .start_row = 4, .start_col = 20 } },
        .{ .name = "history replay slice", .scroll = 0, .append = .{ .bytes = "hist01\r\nhist02\r\nhist03\r\n", .start_row = 1, .start_col = 1, .clear = .{ .rows = 20 } } },
    };
    for (cases) |case| {
        var base = try vt_emulator.Grid.init(alloc, 20, 24);
        defer base.deinit();
        base.defer_sync_updates = false;
        try base.feed("\x1b[1;1Hold 01\x1b[2;1Hold 02\x1b[3;1Hold 03\x1b[4;1Hold 04\x1b[24;1H");
        const plan = cutTestPlan(20, 24, true);
        var full = try base.duplicate(alloc);
        defer full.deinit();
        try expectSameFrameStart(base, full);
        const whole = try flushCutFrame(alloc, &full, plan, frame_scroll_plan.FrameScrollPlan.none(24, 1), case.append, std.math.maxInt(usize));
        defer alloc.free(whole.taken);
        const document_start = std.mem.find(u8, whole.taken, case.append.bytes) orelse return error.TestDocumentNotFound;
        // The cut's part of the frame moves forward with the bytes taken, in
        // the frame's order, and a cut before the append's first byte is
        // before the append.
        var last_cut: ?FrameCut = null;
        var seen: std.EnumSet(FrameCut) = .empty;
        var take: usize = 0;
        while (take <= document_start + 16) : (take += 1) {
            var shadow = try base.duplicate(alloc);
            defer shadow.deinit();
            try expectSameFrameStart(base, shadow);
            const frame = try flushCutFrame(alloc, &shadow, plan, frame_scroll_plan.FrameScrollPlan.none(24, 1), case.append, take);
            defer alloc.free(frame.taken);
            const cut = frame.result.cut orelse continue;
            if (last_cut) |previous| try std.testing.expect(@backingInt(previous) <= @backingInt(cut));
            last_cut = cut;
            seen.insert(cut);
            // The cleanup moves no cursor, so the shadow's cursor is where
            // the terminal's bytes stopped.
            errdefer std.debug.print("{s}: cut after {d} bytes, document at {d}: cut={t} cursor_row={d}\n", .{ case.name, take, document_start, cut, shadow.cursor_row });
            if (take <= document_start) {
                try std.testing.expect(cut != .document_append and cut != .paint);
            } else {
                try std.testing.expectEqual(.document_append, cut);
                try std.testing.expect(shadow.cursor_row >= case.append.start_row);
            }
        }
        errdefer std.debug.print("{s}: a part of the frame no cut fell in\n", .{case.name});
        try std.testing.expect(seen.contains(.before_document_append));
        try std.testing.expect(seen.contains(.document_clear));
        try std.testing.expect(seen.contains(.document_append));
    }
}

fn scrollDiffTestPlan(cols: u16, rows: u16, transcript_bottom: u16) paint_plan.PaintPlan {
    const footer_top = transcript_bottom + 1;
    return .{
        .layout = .{
            .rows = rows,
            .cols = cols,
            .content_bottom = transcript_bottom,
            .divider_top_row = footer_top,
            .input_row = footer_top,
        },
        .viewport = .{
            .top_row = 1,
            .bottom_row = transcript_bottom,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = transcript_bottom,
            .last_visible_row = transcript_bottom,
        },
        .footer = .{
            .top = footer_top,
            .top_divider = footer_top,
            .banner = footer_top,
            .banner_active = false,
            .input_base = footer_top,
            .picker_divider = rows,
            .picker_start = rows,
            .bottom_divider = rows,
            .hint = rows,
            .total_rows = rows - footer_top + 1,
        },
        .activity = null,
        .preserved_band = paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = transcript_bottom, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = footer_top, .bottom = rows, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = false,
        .synchronized_update = true,
        .cursor_target = .{ .row = footer_top, .col = 3, .visible = true },
    };
}

test "scroll diff: scrolling by N rows and appending N new rows skips ESC[2K on unchanged rows and matches target" {
    const alloc = std.testing.allocator;
    const cols: u16 = 20;
    const rows: u16 = 6;
    // Case A: alignment scroll by 2 rows with 2 unchanged shifted rows and 2 new rows.
    {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> prompt\x1b[6;1Hhint");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();
        try expectSameFrameStart(previous, physical);

        var plan = scrollDiffTestPlan(cols, rows, 4);
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
        const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 2);
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &previous,
            .{},
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            cols,
            rows,
            5,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "row3", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(2, 1, "row4", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(3, 1, "row5", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, "row6", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "> prompt", .footer, .same_owner);
        _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics: Metrics = .{};
        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .prepared_movement = &movement,
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expect(!result.full_repaint);
        try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_committed);
        // Unchanged shifted rows 1 and 2 must not be cleared or rewritten.
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[1;1H\x1b[2K") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2;1H\x1b[2K") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row3") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row4") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row5") != null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row6") != null);
        // Synchronized update wrapper stays intact.
        try std.testing.expect(std.mem.startsWith(u8, sink.bytes.items, "\x1b[?2026h"));
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") != null);

        try physical.feed(sink.bytes.items);
        try expectGridsMatch(physical, target);
        try expectGridsMatch(physical, previous);
    }

    // Case B: document append + alignment scroll by 2 rows.
    {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> prompt\x1b[6;1Hhint");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();
        try expectSameFrameStart(previous, physical);

        var plan = scrollDiffTestPlan(cols, rows, 4);
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = "\r\nrow5\r\nrow6",
            .start_row = 4,
            .start_col = 5,
        };
        const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 2);
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &previous,
            append,
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            cols,
            rows,
            5,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "row3", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(2, 1, "row4", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(3, 1, "row5", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, "row6", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "> prompt", .footer, .same_owner);
        _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics: Metrics = .{};
        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .document_append = append,
            .prepared_movement = &movement,
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expect(!result.full_repaint);
        try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_committed);
        // No ESC[2K anywhere in a normal streaming document-append scroll frame.
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2K") == null);
        // Rows 1..4 already match post_movement, so neither old nor newly appended rows are repainted.
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row3") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "row4") == null);

        try physical.feed(sink.bytes.items);
        try expectGridsMatch(physical, target);
        try expectGridsMatch(physical, previous);
    }
}

test "scroll diff: styled backgrounds reset before alignment scroll so BCE and non-BCE terminals match" {
    const alloc = std.testing.allocator;
    const cols: u16 = 12;
    const rows: u16 = 5;
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1Hline1\x1b[2;1H\x1b[44mline2\x1b[0m\x1b[3;1Hline3\x1b[4;1H> in\x1b[5;1Hhint");
    var physical = try previous.duplicate(alloc);
    defer physical.deinit();

    var plan = scrollDiffTestPlan(cols, rows, 3);
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
    // Document append leaves a blue background open right before an alignment scroll.
    const append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "\r\n\x1b[44mblue-row",
        .start_row = 3,
        .start_col = 6,
    };
    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
    var movement = try prepareTerminalMovementForFrame(
        alloc,
        &previous,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.preserved_release_rows,
        cols,
        rows,
        4,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(alloc);

    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(1, 1, "\x1b[44mline2\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(2, 1, "line3", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, "\x1b[44mblue-row\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, "\x1b[42m> in\x1b[0m", .footer, .same_owner);
    _ = try surface.writeAnsiBand(5, 1, "hint", .footer, .same_owner);
    surface.cursor_target = .{ .row = 4, .col = 3, .visible = true };
    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();

    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    // SGR reset precedes the alignment scroll so newly scrolled-in rows are default-blank regardless of BCE.
    const blue_pos = std.mem.find(u8, sink.bytes.items, "blue-row") orelse return error.TestExpectedBlueRow;
    const scroll_pos = std.mem.findPos(u8, sink.bytes.items, blue_pos, "\x1b[5;1H\n") orelse return error.TestExpectedScroll;
    try std.testing.expect(std.mem.find(u8, sink.bytes.items[blue_pos..scroll_pos], "\x1b[0m") != null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[1;1H\x1b[2K") == null);

    try physical.feed(sink.bytes.items);
    try expectGridsMatch(physical, target);
    try expectGridsMatch(physical, previous);
    // Newly scrolled-in row 5 cells past "hint" have default background, not leaked blue.
    try std.testing.expectEqual(vt_emulator.Color.default, physical.cellAt(5, 10).?.style.bg);
}

test "scroll diff: wide chars at last column, combining marks, and shifted wide overlaps match target" {
    const alloc = std.testing.allocator;
    const cols: u16 = 8;
    const rows: u16 = 6;
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1Htop00001\x1b[2;1H123456界\x1b[3;1Habcde\u{0301}fg\x1b[4;1Ha界bc\x1b[5;1H> in\x1b[6;1Hhint");
    var physical = try previous.duplicate(alloc);
    defer physical.deinit();

    var plan = scrollDiffTestPlan(cols, rows, 4);
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
    var movement = try prepareTerminalMovementForFrame(
        alloc,
        &previous,
        .{},
        scroll_plan.terminal_scroll_rows,
        scroll_plan.preserved_release_rows,
        cols,
        rows,
        5,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(alloc);

    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
    defer surface.deinit();
    // Row 1 (wide char at last col) and row 2 (combining mark) shifted up unchanged.
    _ = try surface.writeAnsiBand(1, 1, "123456界", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(2, 1, "abcde\u{0301}fg", .transcript, .same_owner);
    // Row 3 changes with a shifted wide glyph overlap ("a界bc" -> "界abc").
    _ = try surface.writeAnsiBand(3, 1, "界abc", .transcript, .same_owner);
    // Row 4 is a new line with a wide char at the last column.
    _ = try surface.writeAnsiBand(4, 1, "987654界", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
    _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
    surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();

    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[1;1H\x1b[2K") == null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2;1H\x1b[2K") == null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "123456界") == null);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "abcde\u{0301}fg") == null);

    try physical.feed(sink.bytes.items);
    try expectGridsMatch(physical, target);
    try expectGridsMatch(physical, previous);
}

test "scroll diff: OSC 8 links crossing scroll and multi-band held bold SGR match target" {
    const alloc = std.testing.allocator;
    const cols: u16 = 16;
    const rows: u16 = 6;
    const open_a = "\x1b]8;;https://example.com/a\x1b\\";
    const open_b = "\x1b]8;;https://example.com/b\x1b\\";
    const close = "\x1b]8;;\x1b\\";

    // Subcase A: OSC 8 link spans across shifted rows and an open link ends document_append.
    {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("\x1b[1;1Hrow1\x1b[2;1H" ++ open_a ++ "linked-row2" ++ close ++ "\x1b[3;1H" ++ open_a ++ "linked-row3" ++ close ++ "\x1b[4;1Hrow4\x1b[5;1H> in\x1b[6;1Hhint");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();

        var plan = scrollDiffTestPlan(cols, rows, 4);
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = "\r\n" ++ open_b ++ "new-link",
            .start_row = 4,
            .start_col = 5,
        };
        const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &previous,
            append,
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            cols,
            rows,
            5,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, open_a ++ "linked-row2" ++ close, .transcript, .same_owner);
        _ = try surface.writeAnsiBand(2, 1, open_a ++ "linked-row3" ++ close, .transcript, .same_owner);
        _ = try surface.writeAnsiBand(3, 1, "row4", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, open_b ++ "new-link" ++ close, .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
        _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics: Metrics = .{};
        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .document_append = append,
            .prepared_movement = &movement,
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expect(!result.full_repaint);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "linked-row2") == null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "linked-row3") == null);
        const closes = countLinkCloses(sink.bytes.items, false);
        try std.testing.expectEqual(@as(usize, 0), closes.lone);

        try physical.feed(sink.bytes.items);
        try expectGridsMatch(physical, target);
        try expectGridsMatch(physical, previous);
        try std.testing.expectEqualStrings("https://example.com/a", physical.hyperlinkUrl(physical.cellAt(1, 1).?.style.hyperlink_id).?);
        try std.testing.expectEqualStrings("https://example.com/b", physical.hyperlinkUrl(physical.cellAt(4, 1).?.style.hyperlink_id).?);
    }

    // Subcase B: held bold SGR (with no hyperlink) across two repaint bands must preserve bold on band 2.
    {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("r1\r\nr2\r\nr3\r\nr4\r\nr5\r\nr6\x1b[1m");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();

        const plan = scrollDiffTestPlan(cols, rows, 4);
        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "plain", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "\x1b[1mBOLD", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        var window = paint_plan.FrameRepaintWindow{};
        try window.set.append(.{ .reason = .owned_band_change, .top = 1, .bottom = 1 });
        try window.set.append(.{ .reason = .owned_band_change, .top = 5, .bottom = 5 });

        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics: Metrics = .{};
        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = window,
            .synchronized_update = true,
            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(rows, 1),
            .sink = sink.frameSink(),
            .metrics = &metrics,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expect(!result.full_repaint);
        try physical.feed(sink.bytes.items);
        try expectGridsMatch(physical, previous);
        try std.testing.expect(vt_emulator.Grid.rowsMatchAt(physical, 1, target, 1));
        try std.testing.expect(vt_emulator.Grid.rowsMatchAt(physical, 5, target, 5));
        try std.testing.expect(physical.cellAt(5, 1).?.style.flags.bold);
    }
}

test "scroll diff: pending wrap after margin-filling append clears cleanly and footer rows stay intact" {
    const alloc = std.testing.allocator;
    const cols: u16 = 8;
    const rows: u16 = 6;
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> prompt\x1b[6;1Hhint");
    var physical = try previous.duplicate(alloc);
    defer physical.deinit();

    var plan = scrollDiffTestPlan(cols, rows, 4);
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
    // Appending exactly 8 columns on row 5 leaves post_movement.pending_wrap == true.
    const append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "\r\n12345678",
        .start_row = 4,
        .start_col = 5,
    };
    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
    var movement = try prepareTerminalMovementForFrame(
        alloc,
        &previous,
        append,
        scroll_plan.terminal_scroll_rows,
        scroll_plan.preserved_release_rows,
        cols,
        rows,
        5,
        .none,
        .none,
        .styled,
    );
    defer movement.deinit(alloc);

    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(1, 1, "row2", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(2, 1, "row3", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, "row4", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, "12345678", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(5, 1, "> prompt", .footer, .same_owner);
    _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
    surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();

    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .document_append = append,
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });

    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    try std.testing.expect(!previous.pending_wrap);
    try std.testing.expectEqual(@as(u16, 5), previous.cursor_row);
    try std.testing.expectEqual(@as(u16, 3), previous.cursor_col);

    try physical.feed(sink.bytes.items);
    try expectGridsMatch(physical, target);
    try expectGridsMatch(physical, previous);
    try std.testing.expect(!physical.pending_wrap);
}

test "scroll diff: partial write cuts and owed frame tails recover to target grid" {
    const alloc = std.testing.allocator;
    const cols: u16 = 16;
    const rows: u16 = 6;

    // Subcase A: non-owing cut mid-paint followed by diff retry.
    {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> in\x1b[6;1Hhint");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();

        var plan = scrollDiffTestPlan(cols, rows, 4);
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
        const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 2);
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &previous,
            .{},
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            cols,
            rows,
            5,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "row3", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(2, 1, "row4", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(3, 1, "row5", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, "row6", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
        _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        // Cut after movement + part of row 3 paint.
        var cut_sink = CutAtSink{ .take = movement.bytes.len + 20 };
        defer cut_sink.deinit();
        var metrics: Metrics = .{};
        const cut_result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .prepared_movement = &movement,
            .sink = cut_sink.frameSink(),
            .metrics = &metrics,
        });
        try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, cut_result.shadow_state);
        try std.testing.expect(!cut_result.full_repaint);
        try physical.feed(cut_sink.taken.items);
        try expectGridsMatch(physical, previous);

        // Retry with the retry invalidation completes as a diff and lands on target.
        var retry_plan = scrollDiffTestPlan(cols, rows, 4);
        retry_plan.invalidation = cut_result.next_invalidation;
        var retry_surface = try frame_surface.FrameSurface.initFromShadow(alloc, retry_plan, previous);
        defer retry_surface.deinit();
        _ = try retry_surface.writeAnsiBand(1, 1, "row3", .transcript, .same_owner);
        _ = try retry_surface.writeAnsiBand(2, 1, "row4", .transcript, .same_owner);
        _ = try retry_surface.writeAnsiBand(3, 1, "row5", .transcript, .same_owner);
        _ = try retry_surface.writeAnsiBand(4, 1, "row6", .transcript, .same_owner);
        _ = try retry_surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
        _ = try retry_surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        retry_surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };

        var retry_sink = TestSink{};
        defer retry_sink.deinit(alloc);
        const resumed_result = try flushFrame(.{
            .previous = &previous,
            .surface = &retry_surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(retry_plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(rows, 1),
            .sink = retry_sink.frameSink(),
            .metrics = &metrics,
        });
        try std.testing.expect(resumed_result.is_committed());
        try std.testing.expect(!resumed_result.full_repaint);
        try physical.feed(retry_sink.bytes.items);
        try expectGridsMatch(physical, target);
        try expectGridsMatch(physical, previous);
    }

    // Subcase B: non-blocking sink accepts 16 bytes and owes the rest.
    {
        const CapturingOwingSink = struct {
            take: usize,
            accepted: std.ArrayList(u8) = .empty,
            owed: std.ArrayList(u8) = .empty,

            fn deinit(self: *@This()) void {
                self.accepted.deinit(std.testing.allocator);
                self.owed.deinit(std.testing.allocator);
            }

            fn frameSink(self: *@This()) FrameSink {
                return .{ .ctx = self, .write_frame = writeFrame, .owe_frame_bytes = oweFrameBytes };
            }

            fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const take = @min(self.take, bytes.len);
                self.accepted.appendSlice(std.testing.allocator, bytes[0..take]) catch unreachable;
                if (take < bytes.len) return .{ .partial = .{ .accepted_bytes = take, .err = error.WouldBlock } };
                return .complete;
            }

            fn oweFrameBytes(ctx: *anyopaque, _: Allocator, tail: []const u8) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.owed.appendSlice(std.testing.allocator, tail) catch return false;
                return true;
            }
        };

        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> in\x1b[6;1Hhint");
        var physical = try previous.duplicate(alloc);
        defer physical.deinit();

        var plan = scrollDiffTestPlan(cols, rows, 4);
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });
        const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &previous,
            .{},
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            cols,
            rows,
            5,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, movement.post_movement);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "row2", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(2, 1, "row3", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(3, 1, "row4", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, "row5", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
        _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
        surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };
        var target = try surface.copyToTargetGrid(alloc);
        defer target.deinit();

        var owing = CapturingOwingSink{ .take = 16 };
        defer owing.deinit();
        var metrics: Metrics = .{};
        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .prepared_movement = &movement,
            .sink = owing.frameSink(),
            .metrics = &metrics,
        });
        try std.testing.expect(result.is_committed());
        try std.testing.expect(!result.full_repaint);
        try std.testing.expect(owing.owed.items.len > 0);
        try physical.feed(owing.accepted.items);
        try physical.feed(owing.owed.items);
        try expectGridsMatch(physical, target);
        try expectGridsMatch(physical, previous);
    }
}

test "scroll diff: scroll combined with external clear or collapsed invalidations still full-repaints" {
    const alloc = std.testing.allocator;
    const cols: u16 = 12;
    const rows: u16 = 6;
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1Hrow4\x1b[5;1H> in\x1b[6;1Hhint");

    var plan = scrollDiffTestPlan(cols, rows, 4);
    // Fill invalidation to capacity with .external_clear, then collapse with .terminal_scroll.
    for (0..paint_plan.max_frame_invalidation_ranges) |_| {
        try plan.invalidation.append(.{ .reason = .external_clear, .top = 1, .bottom = 4 });
    }
    _ = plan.invalidation.appendOrCollapse(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });

    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    defer surface.deinit();
    _ = try surface.writeAnsiBand(1, 1, "row2", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
    surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };

    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expect(result.is_committed());
    try std.testing.expect(result.full_repaint);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[1;1H\x1b[2K") != null);
}

test "scroll diff: mid-row document append on an uncertain-width row rewrites from column 1" {
    const alloc = std.testing.allocator;
    const cols: u16 = 32;
    const rows: u16 = 6;
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}";
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1H  hi " ++ family ++ " te\x1b[5;1H> in\x1b[6;1Hhint");

    const append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "st wrap\r\n  next line",
        .start_row = 4,
        .start_col = 11,
    };
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, append, 1, 1, cols, rows, 0, .none, .none, .styled);
    defer movement.deinit(alloc);

    // Must erase and rewrite row 4 from col 1 instead of jumping to col 11 past the ZWJ emoji.
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[4;1H\x1b[0m\x1b[0J") != null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[4;11H") == null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, family ++ " test wrap") != null);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    try movement.post_movement.rowTextTrimmed(3, &row_text);
    try std.testing.expectEqualStrings("  hi " ++ family ++ " test wrap", row_text.items);
    row_text.clearRetainingCapacity();
    try movement.post_movement.rowTextTrimmed(4, &row_text);
    try std.testing.expectEqualStrings("  next line", row_text.items);

    // Plain rows without uncertain-width cells still resume directly at start_col.
    var plain_prev = try vt_emulator.Grid.init(alloc, cols, rows);
    defer plain_prev.deinit();
    try plain_prev.feed("\x1b[1;1Hrow1\x1b[2;1Hrow2\x1b[3;1Hrow3\x1b[4;1H  hi plain te\x1b[5;1H> in\x1b[6;1Hhint");
    const plain_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "st wrap\r\n  next line",
        .start_row = 4,
        .start_col = 14,
    };
    var plain_movement = try prepareTerminalMovementForFrame(alloc, &plain_prev, plain_append, 1, 1, cols, rows, 0, .none, .none, .styled);
    defer plain_movement.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, plain_movement.bytes, "\x1b[4;14H") != null);

    // At row 1, rewriting an uncertain prefix must not emit ED 0 at (1, 1)
    // (which tmux treats as ESC[2J and pushes the visible screen to scrollback).
    var row1_prev = try vt_emulator.Grid.init(alloc, cols, rows);
    defer row1_prev.deinit();
    try row1_prev.feed("\x1b[1;1H  hi " ++ family ++ " te\x1b[2;1Hpreview row");
    const row1_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "st wrap\r\n  row2\r\n  row3\r\n  row4\r\n  row5\r\n  row6\r\n  row7",
        .start_row = 1,
        .start_col = 11,
    };
    var row1_movement = try prepareTerminalMovementForFrame(alloc, &row1_prev, row1_append, 1, 1, cols, rows, 0, .none, .none, .styled);
    defer row1_movement.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row1_movement.bytes, "\x1b[1;1H\x1b[0m\x1b[0J") == null);
    try std.testing.expect(std.mem.find(u8, row1_movement.bytes, "\x1b[1;1H\x1b[0m\x1b[K\x1b[2;1H\x1b[0J\x1b[1;1H") != null);
    try std.testing.expect(std.mem.find(u8, row1_movement.bytes, family ++ " test wrap") != null);
}

test "scroll diff: screen_recolor combined with scroll recolors every shifted visible row" {
    const alloc = std.testing.allocator;
    const cols: u16 = 16;
    const rows: u16 = 6;
    var previous = try vt_emulator.Grid.init(alloc, cols, rows);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    try previous.feed("\x1b[1;1H\x1b[38;5;250mrow1\x1b[2;1H\x1b[38;5;250mrow2\x1b[3;1H\x1b[38;5;250mrow3\x1b[4;1H\x1b[38;5;250mrow4\x1b[0m\x1b[5;1H> in\x1b[6;1Hhint");

    var physical = try previous.clone(alloc);
    defer physical.deinit();

    var plan = scrollDiffTestPlan(cols, rows, 4);
    try plan.invalidation.append(.{ .reason = .screen_recolor, .top = 1, .bottom = rows });
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 1, .bottom = rows });

    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, 1);
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    defer surface.deinit();
    // New theme color 38;5;75 on every visible transcript row after scrolling 1 row.
    _ = try surface.writeAnsiBand(1, 1, "\x1b[38;5;75mrow2\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(2, 1, "\x1b[38;5;75mrow3\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, "\x1b[38;5;75mrow4\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(4, 1, "\x1b[38;5;75mrow5\x1b[0m", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(5, 1, "> in", .footer, .same_owner);
    _ = try surface.writeAnsiBand(6, 1, "hint", .footer, .same_owner);
    surface.cursor_target = .{ .row = 5, .col = 3, .visible = true };

    var target = try surface.copyToTargetGrid(alloc);
    defer target.deinit();

    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const result = try flushFrame(.{
        .previous = &previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
    try std.testing.expect(result.is_committed());
    try std.testing.expect(!result.full_repaint);
    try physical.feed(sink.bytes.items);
    try expectGridsMatch(physical, target);
    for (1..5) |r| {
        const cell = physical.cellAt(@intCast(r), 1).?;
        try std.testing.expectEqual(vt_emulator.Color{ .indexed = 75 }, cell.style.fg);
    }
}

test "frame paste events transition writes ?5522l before painted text and ?5522h after it in one write" {
    const alloc = std.testing.allocator;
    var shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer shadow.deinit();
    var target = try vt_emulator.Grid.init(alloc, 8, 4);
    defer target.deinit();
    try target.feed("Allow?");

    var disable_sink = TestSink{};
    defer disable_sink.deinit(alloc);
    try std.testing.expect((try flush_test_frame(&shadow, &disable_sink, .{
        .surface_shadow = target,
        .paste_events_transition = .disable,
    })).is_committed());
    try std.testing.expectEqual(@as(usize, 1), disable_sink.write_calls);
    const disable_pos = std.mem.find(u8, disable_sink.bytes.items, ui_terminal.paste_events_disable_with_fence_sequence) orelse return error.TestExpectedDisable;
    const text_pos = std.mem.find(u8, disable_sink.bytes.items, "hi") orelse return error.TestExpectedText;
    try std.testing.expect(disable_pos < text_pos);

    var enable_sink = TestSink{};
    defer enable_sink.deinit(alloc);
    try std.testing.expect((try flush_test_frame(&shadow, &enable_sink, .{
        .surface_shadow = target,
        .paste_events_transition = .enable,
    })).is_committed());
    try std.testing.expectEqual(@as(usize, 1), enable_sink.write_calls);
    const enable_pos = std.mem.find(u8, enable_sink.bytes.items, ui_terminal.paste_events_enable_sequence) orelse return error.TestExpectedEnable;
    const sync_end = std.mem.find(u8, enable_sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
    try std.testing.expect(sync_end < enable_pos);

    // Provisional first frame (before launch cursor reply) also writes ?5522l+DECRQM+DA1 before text and ?5522h after it.
    var prov_shadow = try vt_emulator.Grid.init(alloc, 20, 4);
    defer prov_shadow.deinit();
    const prov_plan = cutTestPlan(20, 4, true);
    var prov_surface = try frame_surface.FrameSurface.initFromShadow(alloc, prov_plan, prov_shadow);
    defer prov_surface.deinit();
    _ = try prov_surface.writeAnsiBand(1, 1, "Auth?", .transcript, .same_owner);
    prov_surface.cursor_target = .{ .row = 2, .col = 1, .visible = true };
    var prov_sink = TestSink{};
    defer prov_sink.deinit(alloc);
    var prov_metrics: Metrics = .{};
    var provisional: ?ProvisionalRelativeState = .{};
    try std.testing.expect((try flushFrame(.{
        .previous = &prov_shadow,
        .surface = &prov_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(prov_plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .paste_events_transition = .disable,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(4, 1),
        .sink = prov_sink.frameSink(),
        .metrics = &prov_metrics,
        .provisional_launch = &provisional,
    })).is_committed());
    const prov_dis = std.mem.find(u8, prov_sink.bytes.items, ui_terminal.paste_events_disable_with_fence_sequence) orelse return error.TestExpectedDisable;
    const prov_txt = std.mem.find(u8, prov_sink.bytes.items, "Auth?") orelse return error.TestExpectedText;
    try std.testing.expect(prov_dis < prov_txt);

    prov_sink.bytes.clearRetainingCapacity();
    try std.testing.expect((try flushFrame(.{
        .previous = &prov_shadow,
        .surface = &prov_surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(prov_plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .paste_events_transition = .enable,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(4, 1),
        .sink = prov_sink.frameSink(),
        .metrics = &prov_metrics,
        .provisional_launch = &provisional,
    })).is_committed());
    const prov_en = std.mem.find(u8, prov_sink.bytes.items, ui_terminal.paste_events_enable_sequence) orelse return error.TestExpectedEnable;
    const prov_end = std.mem.find(u8, prov_sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
    try std.testing.expect(prov_end < prov_en);
}

test "provisional scroll rendering survives writer reallocation across autowrap reset" {
    const alloc = @import("../../core/shared/testing_allocator.zig").no_resize;

    // Sweep payload sizes across `std.Io.Writer.Allocating` capacity boundaries
    // so the `\x1b[?7l` write reallocates and frees the old buffer before
    // `probe.feed` computes the post-append row.
    var pad_len: usize = 1;
    while (pad_len <= 160) : (pad_len += 1) {
        var shadow = try vt_emulator.Grid.init(alloc, 40, 10);
        defer shadow.deinit();
        shadow.autowrap = false;
        try shadow.feed("\x1b[1;1Hwelcome\x1b[2;1H");

        var target = try vt_emulator.Grid.init(alloc, 40, 10);
        defer target.deinit();
        try target.feed("\x1b[1;1Hscrolled\x1b[9;1Hfooter\x1b[9;3H");

        // Build an append with 2 newlines starting at row 2 (reaches row 4 < 10,
        // so `materialized_scroll_rows == 0` and alignment scrolling runs `probe.feed`).
        var append_buf: std.ArrayList(u8) = .empty;
        defer append_buf.deinit(alloc);
        var i: usize = 0;
        while (i < pad_len) : (i += 1) {
            try append_buf.append(alloc, 'x');
            if ((i + 1) % 35 == 0) try append_buf.appendSlice(alloc, "\r\n");
        }
        try append_buf.appendSlice(alloc, "\r\nline-b\r\n");

        const plan = cutTestPlan(40, 10, true);
        const scroll_plan = frame_scroll_plan.merge(10, 1, 0, 2);
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = append_buf.items,
            .start_row = 2,
            .start_col = 1,
        };
        var movement = try prepareTerminalMovementForFrame(
            alloc,
            &shadow,
            append,
            scroll_plan.terminal_scroll_rows,
            scroll_plan.preserved_release_rows,
            40,
            10,
            0,
            .none,
            .none,
            .styled,
        );
        defer movement.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.materialized_scroll_rows);

        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, target);
        defer surface.deinit();
        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics = Metrics{};
        var provisional: ?ProvisionalRelativeState = .{
            .band_rows = 4,
            .max_band_rows = 4,
            .cursor_rel_row = 1,
        };

        // Replay emitted bytes against a physical VT that had 3 shell lines above fx.
        var physical = try vt_emulator.Grid.init(alloc, 40, 10);
        defer physical.deinit();
        physical.defer_sync_updates = false;
        try physical.feed("S1\r\nS2\r\nS3\r\nwelcome\r\n\r\n");
        physical.cursor_row = 5;
        physical.cursor_col = 1;

        const result = try flushFrame(.{
            .previous = &shadow,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = scroll_plan,
            .document_append = append,
            .prepared_movement = &movement,
            .sink = sink.frameSink(),
            .metrics = &metrics,
            .provisional_launch = &provisional,
        });
        try std.testing.expect(result.is_committed());
        try std.testing.expect(provisional == null);

        var stats = vt_emulator.FeedStats{};
        try physical.feedWithStats(sink.bytes.items, &stats);
        // 3 shell rows + 2 virtual scroll rows = 5 physical scroll rows;
        // a UAF reading 0xaa poisoned bytes corrupts `after_append_row` and scroll count.
        try std.testing.expectEqual(@as(u16, 5), stats.scroll_rows);
    }
}

test "provisional relative frame diffs unchanged rows on animation ticks" {
    const alloc = std.testing.allocator;
    var shadow = try vt_emulator.Grid.init(alloc, 80, 14);
    defer shadow.deinit();
    const plan = cutTestPlan(80, 14, true);
    const paint = struct {
        fn build(a: std.mem.Allocator, p: paint_plan.PaintPlan, prev: vt_emulator.Grid, thinking: []const u8) !frame_surface.FrameSurface {
            var surface = try frame_surface.FrameSurface.initFromShadow(a, p, prev);
            errdefer surface.deinit();
            _ = try surface.writeAnsiBand(1, 1, "fx welcome line", .transcript, .same_owner);
            _ = try surface.writeAnsiBand(3, 1, "┃ Create big.ts", .transcript, .same_owner);
            _ = try surface.writeAnsiBand(5, 1, thinking, .transcript, .same_owner);
            _ = try surface.writeAnsiBand(8, 1, "────────", .transcript, .same_owner);
            _ = try surface.writeAnsiBand(9, 1, "┃ ", .transcript, .same_owner);
            _ = try surface.writeAnsiBand(10, 1, "auto · model", .transcript, .same_owner);
            surface.cursor_target = .{ .row = 9, .col = 3, .visible = true };
            return surface;
        }
    };

    var surface1 = try paint.build(alloc, plan, shadow, "• Thinking...");
    defer surface1.deinit();
    var sink1 = TestSink{};
    defer sink1.deinit(alloc);
    var metrics = Metrics{};
    var provisional: ?ProvisionalRelativeState = .{};

    // Frame 1 paints the full 10-row provisional band.
    const r1 = try flushFrame(.{
        .previous = &shadow,
        .surface = &surface1,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(14, 1),
        .sink = sink1.frameSink(),
        .metrics = &metrics,
        .provisional_launch = &provisional,
    });
    try std.testing.expect(r1.is_committed());

    // Frame 2 (no-op) writes zero bytes.
    var surface2 = try paint.build(alloc, plan, shadow, "• Thinking...");
    defer surface2.deinit();
    var sink2 = TestSink{};
    defer sink2.deinit(alloc);
    const r2 = try flushFrame(.{
        .previous = &shadow,
        .surface = &surface2,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(14, 1),
        .sink = sink2.frameSink(),
        .metrics = &metrics,
        .provisional_launch = &provisional,
    });
    try std.testing.expect(r2.is_committed());
    try std.testing.expectEqual(@as(usize, 0), sink2.bytes.items.len);

    // Frame 3 changes only row 5 (shimmer tick): unchanged rows are not rewritten.
    var surface3 = try paint.build(alloc, plan, shadow, "• Thinking..");
    defer surface3.deinit();
    var sink3 = TestSink{};
    defer sink3.deinit(alloc);
    const r3 = try flushFrame(.{
        .previous = &shadow,
        .surface = &surface3,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(14, 1),
        .sink = sink3.frameSink(),
        .metrics = &metrics,
        .provisional_launch = &provisional,
    });
    try std.testing.expect(r3.is_committed());
    try std.testing.expect(std.mem.find(u8, sink3.bytes.items, "Thinking..") != null);
    try std.testing.expect(std.mem.find(u8, sink3.bytes.items, "fx welcome line") == null);
    try std.testing.expect(std.mem.find(u8, sink3.bytes.items, "auto · model") == null);
    try std.testing.expect(sink3.bytes.items.len < sink1.bytes.items.len / 2);
}

test "provisional relative frame traces WouldBlock and owed tail on busy terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    const cases = [_]struct { take: usize, owes: bool, want: []const u8 }{
        .{ .take = 5, .owes = true, .want = "err=WouldBlock owed_bytes=" },
        .{ .take = 0, .owes = true, .want = "accepted_bytes=0 applied_scroll_rows=0 cleanup=none err=WouldBlock" },
        .{ .take = 5, .owes = false, .want = "err=WouldBlock" },
    };
    for (cases, 0..) |case, idx| {
        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "prov-wouldblock-{d}.log", .{idx});
        const trace_file = try std.Io.Dir.path.join(alloc, &.{ tmp_path, name });
        defer alloc.free(trace_file);
        try debug_trace.configureForTestWithScopes(alloc, trace_file, "frame_commit");

        var shadow = try vt_emulator.Grid.init(alloc, 80, 14);
        defer shadow.deinit();
        const plan = cutTestPlan(80, 14, true);
        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, shadow);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(1, 1, "fx welcome line", .transcript, .same_owner);
        surface.cursor_target = .{ .row = 3, .col = 1, .visible = true };

        var sink: OwingSink = .{ .take = case.take, .owes = case.owes };
        var metrics: Metrics = .{};
        var provisional: ?ProvisionalRelativeState = .{};
        const result = try flushFrame(.{
            .previous = &shadow,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = true,
            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(14, 1),
            .sink = sink.frameSink(),
            .metrics = &metrics,
            .provisional_launch = &provisional,
        });
        if (case.take > 0 and case.owes) {
            try std.testing.expect(result.is_committed());
            try std.testing.expectEqual(case.take, result.bytes_written);
        } else {
            try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
        }

        debug_trace.resetForTest();
        const trace_bytes = try tmp.dir.readFileAlloc(io_mod.getIo(), name, alloc, .limited(64 * 1024));
        defer alloc.free(trace_bytes);
        try std.testing.expect(std.mem.find(u8, trace_bytes, case.want) != null);
    }
}

test "long reply burst: document append clear at (1, 1) avoids tmux (1, 1) ED 0" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeDocumentAppendClear(&out.writer, 1, 1, 80, 20);
    const bytes = out.written();
    // tmux treats (1, 1) + ESC[0J as ESC[2J and pushes visible rows into
    // scrollback; row 1 must clear with ESC[K before erasing rows 2..bottom.
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[0m\x1b[0J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[0m\x1b[K") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[2;1H\x1b[0J\x1b[1;1H") != null);

    var grid = try vt_emulator.Grid.init(alloc, 80, 20);
    defer grid.deinit();
    try grid.feed("\x1b[1;1HROW_3981\r\nROW_3982");
    try grid.feed("\x1b[1;1H");
    try grid.feed(bytes);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), grid.cursor_col);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), grid.cellAt(2, 1).?.codepoint);
}

fn prepareTranscriptDocumentAppendForTest(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    cols: u16,
    raw_start: usize,
    raw_end: usize,
    close_endpoint: bool,
) !@import("../transcript/painter.zig").PreparedResumeDocumentAppend {
    const painter = @import("../transcript/painter.zig");
    var start = try painter.controlBoundaryAt(alloc, bytes, cols, raw_start, null);
    defer start.deinit(alloc);
    return painter.prepareResumeDocumentAppend(
        alloc,
        bytes,
        cols,
        raw_start,
        raw_end,
        close_endpoint,
        .{
            .resume_bytes = start.resume_bytes,
            .cursor_col = start.cursor_col,
            .pending_wrap = start.pending_wrap,
        },
        true,
    );
}

fn testAppendRepeated(alloc: Allocator, list: *std.ArrayList(u8), slice: []const u8, count: usize) !void {
    try list.ensureUnusedCapacity(alloc, slice.len * count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        list.appendSliceAssumeCapacity(slice);
    }
}

fn testBuildOverLimitPayload(alloc: Allocator, kind: enum { combining, zero_width, osc8, dcs }, repeat_count: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    switch (kind) {
        .combining => {
            try buf.append(alloc, 'e');
            try testAppendRepeated(alloc, &buf, "\u{0301}", repeat_count);
            try buf.appendSlice(alloc, "\r\n");
        },
        .zero_width => {
            try buf.append(alloc, 'a');
            try testAppendRepeated(alloc, &buf, "\u{200B}", repeat_count);
            try buf.appendSlice(alloc, "\r\n");
        },
        .osc8 => {
            try buf.appendSlice(alloc, "\x1b]8;;https://example.com/");
            try testAppendRepeated(alloc, &buf, "a", vt_emulator.max_string_bytes);
            try buf.appendSlice(alloc, "\x1b\\x\x1b]8;;\x1b\\\r\n");
        },
        .dcs => {
            try buf.appendSlice(alloc, "\x1bP");
            try testAppendRepeated(alloc, &buf, "x", vt_emulator.max_string_bytes + 1);
            try buf.appendSlice(alloc, "\x1b\\\r\n");
        },
    }
    return buf.toOwnedSlice(alloc);
}

fn testMakeBlankSurface(alloc: Allocator, cols: u16, rows: u16, line: []const u8, cursor_row: u16) !frame_surface.FrameSurface {
    var blank = try vt_emulator.Grid.init(alloc, cols, rows);
    defer blank.deinit();
    const plan = cutTestPlan(cols, rows, true);
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, blank);
    errdefer surface.deinit();
    if (line.len > 0) {
        _ = try surface.writeAnsiBand(1, 1, line, .transcript, .same_owner);
    }
    surface.cursor_target = .{ .row = cursor_row, .col = 1, .visible = true };
    return surface;
}

fn testFlushNormalDocumentAppend(
    alloc: Allocator,
    shadow: *vt_emulator.Grid,
    cols: u16,
    rows: u16,
    payload: []const u8,
    scroll_rows: u16,
) !FrameCommitResult {
    var surface = try testMakeBlankSurface(alloc, cols, rows, "ok", 2);
    defer surface.deinit();
    var sink = TestSink{};
    defer sink.deinit(alloc);
    var metrics: Metrics = .{};
    const scroll_plan = if (scroll_rows > 0)
        frame_scroll_plan.merge(rows, 1, 0, scroll_rows)
    else
        frame_scroll_plan.FrameScrollPlan.none(rows, 1);
    return flushFrame(.{
        .previous = shadow,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
        .synchronized_update = true,
        .scroll_plan = scroll_plan,
        .document_append = .{ .bytes = payload, .start_row = 1, .start_col = 1 },
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
}

test "provisional relative frame preserves shadow over_limit policy across commits and graduations" {
    const alloc = std.testing.allocator;
    const Policy = @FieldType(vt_emulator.Grid, "over_limit");

    const comb33 = try testBuildOverLimitPayload(alloc, .combining, 33);
    defer alloc.free(comb33);
    const zwsp22 = try testBuildOverLimitPayload(alloc, .zero_width, 22);
    defer alloc.free(zwsp22);
    const big_osc8 = try testBuildOverLimitPayload(alloc, .osc8, 0);
    defer alloc.free(big_osc8);
    const big_dcs = try testBuildOverLimitPayload(alloc, .dcs, 0);
    defer alloc.free(big_dcs);

    inline for ([_]Policy{ .drop, .fail }) |policy| {
        // Non-graduating, unchanged early-return, partial writes (retry and owed tail),
        // then height graduation.
        {
            var shadow = try vt_emulator.Grid.init(alloc, 40, 10);
            defer shadow.deinit();
            shadow.defer_sync_updates = false;
            shadow.autowrap = false;
            shadow.over_limit = policy;

            var provisional: ?ProvisionalRelativeState = .{};
            var metrics: Metrics = .{};

            var s1 = try testMakeBlankSurface(alloc, 40, 10, "welcome", 3);
            defer s1.deinit();
            var sink1 = TestSink{};
            defer sink1.deinit(alloc);
            const r1 = try flushFrame(.{
                .previous = &shadow,
                .surface = &s1,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s1.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(10, 1),
                .sink = sink1.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expect(r1.is_committed());
            try std.testing.expect(provisional != null);
            try std.testing.expectEqual(policy, shadow.over_limit);

            // Unchanged frame early return leaves `over_limit` intact.
            var sink_noop = TestSink{};
            defer sink_noop.deinit(alloc);
            const r_noop = try flushFrame(.{
                .previous = &shadow,
                .surface = &s1,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s1.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(10, 1),
                .sink = sink_noop.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expect(r_noop.is_committed());
            try std.testing.expectEqual(@as(usize, 0), sink_noop.bytes.items.len);
            try std.testing.expectEqual(policy, shadow.over_limit);

            // Partial writes: zero accepted, refused owed tail, accepted owed tail.
            const partial_cases = [_]struct { take: usize, owes: bool }{
                .{ .take = 0, .owes = true },
                .{ .take = 5, .owes = false },
                .{ .take = 5, .owes = true },
            };
            for (partial_cases) |pc| {
                var sp = try testMakeBlankSurface(alloc, 40, 10, "partial", 4);
                defer sp.deinit();
                var osink: OwingSink = .{ .take = pc.take, .owes = pc.owes };
                const rp = try flushFrame(.{
                    .previous = &shadow,
                    .surface = &sp,
                    .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(sp.plan, .{ .include_transcript = true }),
                    .synchronized_update = true,
                    .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(10, 1),
                    .sink = osink.frameSink(),
                    .metrics = &metrics,
                    .provisional_launch = &provisional,
                });
                if (pc.take > 0 and pc.owes) {
                    try std.testing.expect(rp.is_committed());
                } else {
                    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, rp.shadow_state);
                }
                try std.testing.expectEqual(policy, shadow.over_limit);
            }

            // Height graduation fills all rows and clears `provisional`.
            var s_grad = try testMakeBlankSurface(alloc, 40, 10, "full", 10);
            defer s_grad.deinit();
            var sink_grad = TestSink{};
            defer sink_grad.deinit(alloc);
            const r_grad = try flushFrame(.{
                .previous = &shadow,
                .surface = &s_grad,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s_grad.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(10, 1),
                .sink = sink_grad.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expect(r_grad.is_committed());
            try std.testing.expect(provisional == null);
            try std.testing.expectEqual(policy, shadow.over_limit);

            // Subsequent normal frames with over-limit document appends obey `policy`.
            const vectors = [_]struct { payload: []const u8, err: anyerror }{
                .{ .payload = comb33, .err = error.CombiningPoolCapacityExceeded },
                .{ .payload = zwsp22, .err = error.CombiningPoolCapacityExceeded },
                .{ .payload = big_osc8, .err = error.ControlStringTooLarge },
                .{ .payload = big_dcs, .err = error.ControlStringTooLarge },
            };
            for (vectors) |vec| {
                const res = testFlushNormalDocumentAppend(alloc, &shadow, 40, 10, vec.payload, 1);
                if (policy == .drop) {
                    try std.testing.expect((try res).is_committed());
                } else {
                    try std.testing.expectError(vec.err, res);
                }
                try std.testing.expectEqual(policy, shadow.over_limit);
            }
        }

        // Scroll graduation (after an initial non-graduating provisional frame),
        // exercising both empty append and an over-limit `probe.feed` append under `.drop`.
        inline for ([_]bool{ false, true }) |with_append| {
            var shadow = try vt_emulator.Grid.init(alloc, 40, 10);
            defer shadow.deinit();
            shadow.defer_sync_updates = false;
            shadow.autowrap = false;
            shadow.over_limit = policy;

            var provisional: ?ProvisionalRelativeState = .{};
            var metrics: Metrics = .{};

            var s1 = try testMakeBlankSurface(alloc, 40, 10, "boot", 3);
            defer s1.deinit();
            var sink1 = TestSink{};
            defer sink1.deinit(alloc);
            _ = try flushFrame(.{
                .previous = &shadow,
                .surface = &s1,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s1.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(10, 1),
                .sink = sink1.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expectEqual(policy, shadow.over_limit);

            const append_bytes: []const u8 = if (with_append and policy == .drop) comb33 else if (with_append) "line\r\n" else "";
            const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = append_bytes, .start_row = 2, .start_col = 1 };
            const scroll_plan = frame_scroll_plan.merge(10, 1, 0, 2);
            var movement = try prepareTerminalMovementForFrame(
                alloc,
                &shadow,
                append,
                scroll_plan.terminal_scroll_rows,
                scroll_plan.preserved_release_rows,
                40,
                10,
                0,
                .none,
                .none,
                .styled,
            );
            defer movement.deinit(alloc);

            var s2 = try testMakeBlankSurface(alloc, 40, 10, "scrolled", 5);
            defer s2.deinit();
            var sink2 = TestSink{};
            defer sink2.deinit(alloc);
            const r2 = try flushFrame(.{
                .previous = &shadow,
                .surface = &s2,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s2.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = scroll_plan,
                .document_append = append,
                .prepared_movement = &movement,
                .sink = sink2.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expect(r2.is_committed());
            try std.testing.expect(provisional == null);
            try std.testing.expectEqual(policy, shadow.over_limit);
        }

        // Hyperlink pool exhaustion after a provisional frame (1100 unique max-length
        // OSC 8 links occupying distinct cells exceed the 4 MiB pool cap).
        {
            var links_buf: std.ArrayList(u8) = .empty;
            defer links_buf.deinit(alloc);
            const pad_len = vt_emulator.max_string_bytes - "8;;https://example.com/00000/".len;
            var idx: usize = 0;
            while (idx < 1100) : (idx += 1) {
                var head_buf: [64]u8 = undefined;
                const head = try std.mem.print(&head_buf, "\x1b]8;;https://example.com/{d:0>5}/", .{idx});
                try links_buf.appendSlice(alloc, head);
                try testAppendRepeated(alloc, &links_buf, "u", pad_len);
                try links_buf.appendSlice(alloc, "\x1b\\X\x1b]8;;\x1b\\");
            }
            try links_buf.appendSlice(alloc, "\r\n");

            var shadow = try vt_emulator.Grid.init(alloc, 40, 30);
            defer shadow.deinit();
            shadow.defer_sync_updates = false;
            shadow.over_limit = policy;

            var provisional: ?ProvisionalRelativeState = .{};
            var metrics: Metrics = .{};
            var s1 = try testMakeBlankSurface(alloc, 40, 30, "boot", 3);
            defer s1.deinit();
            var sink1 = TestSink{};
            defer sink1.deinit(alloc);
            _ = try flushFrame(.{
                .previous = &shadow,
                .surface = &s1,
                .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(s1.plan, .{ .include_transcript = true }),
                .synchronized_update = true,
                .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(30, 1),
                .sink = sink1.frameSink(),
                .metrics = &metrics,
                .provisional_launch = &provisional,
            });
            try std.testing.expectEqual(policy, shadow.over_limit);

            const res = testFlushNormalDocumentAppend(alloc, &shadow, 40, 30, links_buf.items, 0);
            if (policy == .drop) {
                try std.testing.expect((try res).is_committed());
            } else {
                try std.testing.expectError(error.HyperlinkPoolCapacityExceeded, res);
            }
            try std.testing.expectEqual(policy, shadow.over_limit);
        }
    }
}

test "provisional relative frame fuzz preserves shadow over_limit across random sequences" {
    const alloc = std.testing.allocator;
    const Policy = @FieldType(vt_emulator.Grid, "over_limit");

    const comb33 = try testBuildOverLimitPayload(alloc, .combining, 33);
    defer alloc.free(comb33);
    const comb48 = try testBuildOverLimitPayload(alloc, .combining, 48);
    defer alloc.free(comb48);
    const zwsp22 = try testBuildOverLimitPayload(alloc, .zero_width, 22);
    defer alloc.free(zwsp22);
    const big_osc8 = try testBuildOverLimitPayload(alloc, .osc8, 0);
    defer alloc.free(big_osc8);
    const big_dcs = try testBuildOverLimitPayload(alloc, .dcs, 0);
    defer alloc.free(big_dcs);

    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(0x5072_6f76_0000_0000 + seed);
        const rand = prng.random();
        const initial_policy: Policy = if (seed % 2 == 0) .drop else .fail;
        var cols: u16 = rand.intRangeAtMost(u16, 12, 80);
        var rows: u16 = rand.intRangeAtMost(u16, 4, 16);

        var shadow = try vt_emulator.Grid.init(alloc, cols, rows);
        defer shadow.deinit();
        shadow.defer_sync_updates = false;
        shadow.autowrap = rand.boolean();
        shadow.over_limit = initial_policy;

        var provisional: ?ProvisionalRelativeState = .{};
        var metrics: Metrics = .{};

        var step: usize = 0;
        while (step < 14) : (step += 1) {
            if (rand.uintLessThan(u8, 4) == 0) {
                cols = rand.intRangeAtMost(u16, 12, 80);
                rows = rand.intRangeAtMost(u16, 4, 16);
                if (provisional != null and rand.boolean()) {
                    provisional = null;
                }
            }
            if (provisional != null and rand.uintLessThan(u8, 5) == 0) {
                provisional = null;
            }

            if (provisional != null) {
                const mode = rand.uintLessThan(u8, 5);
                if (mode == 4 and rows >= 5) {
                    const use_over = initial_policy == .drop and rand.boolean();
                    const append_bytes: []const u8 = if (use_over)
                        (if (rand.boolean()) comb33 else zwsp22)
                    else if (rand.boolean())
                        "doc\r\n"
                    else
                        "";
                    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = append_bytes, .start_row = 1, .start_col = 1 };
                    const scroll_plan = frame_scroll_plan.merge(rows, 1, 0, rand.intRangeAtMost(u16, 1, 2));
                    var movement = try prepareTerminalMovementForFrame(
                        alloc,
                        &shadow,
                        append,
                        scroll_plan.terminal_scroll_rows,
                        scroll_plan.preserved_release_rows,
                        cols,
                        rows,
                        0,
                        .none,
                        .none,
                        .styled,
                    );
                    defer movement.deinit(alloc);
                    var surface = try testMakeBlankSurface(alloc, cols, rows, "grad", rows - 1);
                    defer surface.deinit();
                    var sink = TestSink{};
                    defer sink.deinit(alloc);
                    const res = try flushFrame(.{
                        .previous = &shadow,
                        .surface = &surface,
                        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
                        .synchronized_update = rand.boolean(),
                        .scroll_plan = scroll_plan,
                        .document_append = append,
                        .prepared_movement = &movement,
                        .sink = sink.frameSink(),
                        .metrics = &metrics,
                        .provisional_launch = &provisional,
                    });
                    try std.testing.expect(res.is_committed());
                } else {
                    const cursor_row: u16 = if (mode == 3) rows else rand.intRangeAtMost(u16, 1, rows - 1);
                    var label_buf: [16]u8 = undefined;
                    const label = if (mode == 1) "same" else try std.mem.print(&label_buf, "s{d}", .{step});
                    var surface = try testMakeBlankSurface(alloc, cols, rows, label, cursor_row);
                    defer surface.deinit();
                    if (mode == 2) {
                        var osink: OwingSink = .{
                            .take = if (rand.boolean()) 0 else rand.intRangeAtMost(usize, 1, 16),
                            .owes = rand.boolean(),
                        };
                        _ = try flushFrame(.{
                            .previous = &shadow,
                            .surface = &surface,
                            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
                            .synchronized_update = rand.boolean(),
                            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(rows, 1),
                            .sink = osink.frameSink(),
                            .metrics = &metrics,
                            .provisional_launch = &provisional,
                        });
                    } else {
                        var sink = TestSink{};
                        defer sink.deinit(alloc);
                        _ = try flushFrame(.{
                            .previous = &shadow,
                            .surface = &surface,
                            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(surface.plan, .{ .include_transcript = true }),
                            .synchronized_update = rand.boolean(),
                            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(rows, 1),
                            .sink = sink.frameSink(),
                            .metrics = &metrics,
                            .provisional_launch = &provisional,
                        });
                    }
                }
            } else {
                const payload_pick = rand.uintLessThan(u8, 6);
                const payload: []const u8 = switch (payload_pick) {
                    0 => "plain\r\n",
                    1 => comb33,
                    2 => comb48,
                    3 => zwsp22,
                    4 => big_osc8,
                    else => big_dcs,
                };
                const is_over = payload_pick != 0;
                const scroll_rows: u16 = rand.intRangeAtMost(u16, 0, @min(@as(u16, 2), rows - 2));
                const res = testFlushNormalDocumentAppend(alloc, &shadow, cols, rows, payload, scroll_rows);
                if (initial_policy == .drop) {
                    try std.testing.expect((try res).is_committed());
                } else if (is_over) {
                    const expected_err: anyerror = if (payload_pick <= 3)
                        error.CombiningPoolCapacityExceeded
                    else
                        error.ControlStringTooLarge;
                    try std.testing.expectError(expected_err, res);
                } else {
                    try std.testing.expect((try res).is_committed());
                }
            }

            try std.testing.expectEqual(initial_policy, shadow.over_limit);
        }
    }
}
