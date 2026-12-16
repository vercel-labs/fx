const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const transcript_window_shell = @import("transcript_window_shell.zig");
const diagnostics = @import("../../core/workspace/diagnostics.zig");
const managed_execution = @import("../../core/execution/managed_execution.zig");
const agent_tool_presentation = @import("../../core/agent/runtime/tool_presentation.zig");
const tooling_presentation = @import("../../core/tooling/tool_presentation.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const file_mutation_execution = @import("../../core/tooling/file_mutation_execution.zig");
const tool_result_display = @import("../../core/tooling/tool_result_display.zig");
const display_width = @import("../../core/shared/display_width.zig");
const input_action = @import("../../core/input/input_action.zig");
const io_mod = @import("../../core/shared/io.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const transcript_release = @import("../../core/output/transcript_release.zig");
const transcript_presentation = @import("../../core/output/transcript_presentation.zig");
const full_transcript_page = @import("../../core/output/full_transcript_page.zig");
const diff_mod = @import("../../core/output/diff.zig");
const worker_status = @import("../../core/output/worker_status.zig");
const footer_viewport_runtime = @import("../footer/viewport.zig");
const render_request = @import("../render_request.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const input_visual_layout = @import("../input/visual_layout.zig");
const render_engine = @import("../render_engine.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const transcript_io = @import("io.zig");
const inline_images = @import("../terminal/inline_images.zig");
const transcript_painter = @import("painter.zig");
const source_preparation = @import("source_preparation.zig");
const screen_proof = @import("screen_proof.zig");
const frozen_prefix = @import("frozen_prefix.zig");
const derived = @import("derived/derived.zig");
const replaceable_line = @import("replaceable_line.zig");
const full_transcript_worker = @import("full_transcript_worker.zig");
const tool_group_projection = @import("tool_group_projection.zig");
const transcript_store = @import("store.zig");
const full_transcript_screen = @import("../full_transcript_screen.zig");
const transcript_viewport_runtime = @import("viewport_runtime.zig");
const transcript_writer = @import("writer.zig");
const ui_render = @import("../render.zig");
const types = @import("../../core/shared/types.zig");
const mcp_tool_words = @import("../../core/mcp/tool_words.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const command_output_content = @import("../../core/tooling/command_output_content.zig");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const captured_command = @import("../../core/tooling/captured_command.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const result_store = @import("../../core/session/result_store.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;
const viewport_selection = render_engine.viewport_selection;

pub const CommandOutputDisplayState = transcript_blocks.CommandOutputDisplayState;
pub const Styles = transcript_blocks.Styles;
pub const AssistantTurnSegments = transcript_blocks.AssistantTurnSegments;
pub const RawEntryClass = transcript_blocks.RawEntryClass;
pub const TranscriptEntry = transcript_blocks.TranscriptEntry;
pub const TranscriptPreparationSource = source_preparation.TranscriptPreparationSource;

pub const VisibleTranscriptSnapshot = struct {
    text: []u8,
    terminal_rows: u16,
    terminal_cols: u16,
    complete: bool,

    pub fn deinit(self: *VisibleTranscriptSnapshot, alloc: Allocator) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

pub const ResizeObservationPhase = enum {
    live,
    settle_pending,
    reset_queued,
};

pub const ResizeObservationResult = union(enum) {
    awaiting,
    measured: i32,
    unavailable,
};

pub const ResizeObservation = struct {
    layout: types.Layout,
    apply_after_ms: i64,
    expected_row: ?u32,
    result: ResizeObservationResult,
    phase: ResizeObservationPhase,
};

const ViewportSelection = viewport_selection.ViewportSelection;

pub const TranscriptCommitDiagnosticState = enum {
    invalid,
    stable,
    recovering,
};

pub const TranscriptCommitDiagnostic = struct {
    state: TranscriptCommitDiagnosticState,
    stable_start_line: ?usize = null,
    visual_offset: u32 = 0,
    history_visual_offset: u32 = 0,
    total_visual_rows: u32 = 0,
    source_bytes: usize = 0,
    layout_id: u64 = 0,
    remaining_inline_rows: u32 = 0,
    remaining_unplanned_scroll_rows: u16 = 0,
};

pub const StableTranscriptProjection = struct {
    selection: ViewportSelection,
    visual_offset: u32,
    history_visual_offset: u32,
    total_visual_rows: u32,
    flow_unchanged: bool,
    cursor_row: u16,
    cursor_col: u16,
    occupied_last_row: u16,
    occupied_last_row_blank: bool,
    layout_id: u64,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin = null,
};

pub const MeasuredResizeProjection = union(enum) {
    stable,
    recovering: struct {
        accepted_visual_offset: u32,
        source_cols: u16,
    },
};

/// Which entry of an older cycle Ctrl+O lands on when it pages into it.
pub const ArchiveLanding = enum { first, last };

/// The first entry id of an older cycle replayed for Ctrl+O, far above the
/// live ids so a page that joins it to the held entries keeps them apart.
pub fn archiveEntryIdBase(back: u32) u32 {
    return 0x8000_0000 +| (back *| 0x0010_0000);
}

/// What the newest Ctrl+O pages range over: the cycle before the held one
/// (from the session log) and then the held entries, as one view. Indexes
/// count the whole cycle, including the `trimmed` oldest entries that are
/// not in memory, so a page keeps its place when the whole cycle loads.
const JoinedPageStore = struct {
    /// The cycle's oldest entries let go while Ctrl+O was closed.
    trimmed: usize = 0,
    archived: []const TranscriptEntry,
    held: []const TranscriptEntry,

    pub fn len(self: JoinedPageStore) usize {
        return self.trimmed + self.archived.len + self.held.len;
    }

    /// Where the held entries start.
    fn heldStart(self: JoinedPageStore) usize {
        return self.trimmed + self.archived.len;
    }

    /// The entry at `index`, or null for one let go with the trimmed ones
    /// or past the end.
    fn entryId(self: JoinedPageStore, index: usize) ?u32 {
        if (index < self.trimmed or index >= self.len()) return null;
        if (index < self.heldStart()) return self.archived[index - self.trimmed].id();
        return self.held[index - self.heldStart()].id();
    }

    fn isEmptyTrimmedCommandOutput(entry: TranscriptEntry) bool {
        return entry == .raw_bytes and
            entry.raw_bytes.class == .command_output and
            entry.raw_bytes.tail_trimmed;
    }

    fn trimmedRowsCost(entry: TranscriptEntry) usize {
        if (!isEmptyTrimmedCommandOutput(entry)) return 1;
        return @max(entry.raw_bytes.trimmed_rows, 1);
    }

    fn countsTowardPage(self: JoinedPageStore, index: usize) bool {
        if (index < self.trimmed) return true;
        const entry = if (index < self.heldStart())
            self.archived[index - self.trimmed]
        else
            self.held[index - self.heldStart()];
        return !isEmptyTrimmedCommandOutput(entry);
    }

    fn entryAt(self: JoinedPageStore, index: usize) ?TranscriptEntry {
        if (index < self.trimmed) return null;
        if (index < self.heldStart()) return self.archived[index - self.trimmed];
        return self.held[index - self.heldStart()];
    }

    fn isEmptyTrimmedAt(self: JoinedPageStore, index: usize) bool {
        const entry = self.entryAt(index) orelse return false;
        return isEmptyTrimmedCommandOutput(entry);
    }

    fn isCommandOutputAt(self: JoinedPageStore, index: usize) bool {
        const entry = self.entryAt(index) orelse return false;
        return entry == .raw_bytes and entry.raw_bytes.class == .command_output;
    }

    fn isToolStatusAt(self: JoinedPageStore, index: usize) bool {
        const entry = self.entryAt(index) orelse return false;
        return entry == .raw_bytes and entry.raw_bytes.class == .tool_status;
    }

    /// What the entry adds to a page's render: an empty trimmed row stands
    /// for the rows compacted into it, which the page draws from the replay.
    pub fn cost(self: JoinedPageStore, index: usize) usize {
        return trimmedRowsCost(self.entryAt(index) orelse return 1);
    }

    fn sourceRange(self: JoinedPageStore, request: full_transcript_page.Request) full_transcript_page.SourceRange {
        const total = self.len();
        var range = full_transcript_page.weightedSourceRange(request, self);
        if (range.start > self.trimmed and range.start < total and self.isEmptyTrimmedAt(range.start)) {
            while (range.start > self.trimmed and self.isEmptyTrimmedAt(range.start - 1)) {
                range.start -= 1;
            }
            var head_left: usize = command_output_runtime.compact_output_row_limit;
            while (range.start > self.trimmed and head_left > 0 and self.isCommandOutputAt(range.start - 1)) {
                range.start -= 1;
                head_left -= 1;
            }
            if (range.start > self.trimmed and self.isToolStatusAt(range.start - 1)) {
                range.start -= 1;
            }
            // The entries before the command open its page too, while they
            // fit in half the budget. A page anchored among them takes the
            // entries before its anchor the same way
            // (`full_transcript_page.weightedSourceRange`), so both pages
            // stop at the same trimmed command and paging up shows each
            // command once.
            var lead_left: usize = @min(full_transcript_page.max_source_entries / 2, full_transcript_page.max_source_entries -| range.len());
            while (range.start > self.trimmed) {
                const lead_cost = self.cost(range.start - 1);
                if (lead_cost > lead_left) break;
                lead_left -= lead_cost;
                range.start -= 1;
            }
        }
        while (range.end < total and self.isEmptyTrimmedAt(range.end)) {
            range.end += 1;
        }
        return range;
    }
};

/// An older compaction cycle replayed from the session log for Ctrl+O.
pub const TranscriptArchive = struct {
    /// Cycles before the held entries: 1 is the newest older one.
    back: u32,
    /// Whether the session log holds a cycle before this one.
    has_older: bool,
    /// How many of the cycle's oldest entries were let go: while Ctrl+O is
    /// closed, the cycle the newest pages join keeps only what the newest
    /// page can show (`trimTranscriptArchiveToNewestPage`).
    trimmed: usize = 0,
    runtime: *TranscriptRuntime,
    alloc: Allocator,

    pub fn deinit(self: *TranscriptArchive) void {
        self.runtime.deinit(self.alloc);
        self.alloc.destroy(self.runtime);
    }
};

const CommittedTranscriptAnchor = struct {
    selection: ViewportSelection,
    visual_offset: u32,
    // Footer reflow can move the logical tail without advancing rows into
    // terminal history. The committed grid projection resumes from this offset.
    history_visual_offset: u32,
    total_visual_rows: u32,
    flow: []u8,
    flow_owner: FlowOwner = .owned,
    retention_identity: source_preparation.RetentionIdentity = .{},
    cursor_row: u16,
    cursor_col: u16,
    /// The cursor stands at the end of the last row's text and that row's
    /// line end, which the flow holds, is still owed
    /// (`ViewportCursorResult.line_end_owed`).
    cursor_line_end_owed: bool = false,
    occupied_last_row: u16,
    occupied_last_row_blank: bool,
    layout_id: u64,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin = null,
    row_provenance: []transcript_blocks.RowProvenance = &.{},
    normal_buffer_recovery_pending: bool,
    /// Stable-anchor settlement obligation. It is preserved while final rows
    /// remain ahead of history and cleared once history reaches the viewport.
    /// The offset gap alone is insufficient because footer displacement can
    /// create the same shape without content debt.
    history_catchup_pending: bool,
    /// The emulator's presentation states at prefixes of `flow`, so the
    /// next append resumes from one instead of feeding the whole flow
    /// through the emulator again. Set only from states computed for these
    /// bytes; cleared whenever `flow` is replaced.
    flow_boundaries: FlowBoundaries = .{},

    fn deinit(self: *CommittedTranscriptAnchor, alloc: Allocator) void {
        self.retention_identity.deinit(alloc);
        self.flow_owner.free(alloc, self.flow);
        if (self.row_provenance.len > 0) alloc.free(self.row_provenance);
        self.flow_boundaries.deinit(alloc);
        self.* = undefined;
    }
};

/// The presentation state after the first `offset` bytes of a flow at `cols`
/// columns, as `transcript_painter.KnownControlBoundary` takes it. Owns
/// `resume_bytes`.
const FlowBoundary = struct {
    offset: usize,
    cols: u16,
    resume_bytes: []u8 = &.{},
    cursor_col: u16,
    pending_wrap: bool,

    fn deinit(self: *FlowBoundary, alloc: Allocator) void {
        if (self.resume_bytes.len > 0) alloc.free(self.resume_bytes);
        self.* = undefined;
    }

    fn known(self: FlowBoundary) transcript_painter.KnownControlBoundary {
        return .{ .offset = self.offset, .boundary = .{
            .resume_bytes = self.resume_bytes,
            .cursor_col = self.cursor_col,
            .pending_wrap = self.pending_wrap,
        } };
    }

    fn presentation(self: FlowBoundary) transcript_painter.PresentationBoundary {
        return self.known().boundary;
    }
};

/// The presentation states appends computed in a flow. An append starts at
/// the previous end (`start`, `end`) or replays from the history boundary a
/// screen back (`replay`); frames alternate between the two, and both points
/// only move forward, so each frame resumes from the state its last kind
/// left. The screen proof starts at the row after the ledger (`proof`),
/// which moves forward with the ledger, so each frame's proof feeds only the
/// rows since the last one instead of the whole flow
/// (`TranscriptRuntime.screenProofRun`). Like the others, it is a state of
/// the flow's bytes alone, kept only while the bytes before it are the
/// same; in test builds `transcript_painter.controlBoundaryAt` checks each
/// resumed state against a feed of the whole flow
/// (`source_preparation.prefix_oracle`).
const FlowBoundaries = struct {
    replay: ?FlowBoundary = null,
    start: ?FlowBoundary = null,
    end: ?FlowBoundary = null,
    proof: ?FlowBoundary = null,

    pub fn deinit(self: *FlowBoundaries, alloc: Allocator) void {
        if (self.replay) |*boundary| boundary.deinit(alloc);
        if (self.start) |*boundary| boundary.deinit(alloc);
        if (self.end) |*boundary| boundary.deinit(alloc);
        if (self.proof) |*boundary| boundary.deinit(alloc);
        self.* = .{};
    }

    fn isEmpty(self: FlowBoundaries) bool {
        return self.replay == null and self.start == null and self.end == null and self.proof == null;
    }

    fn slots(self: FlowBoundaries) [4]?FlowBoundary {
        return .{ self.replay, self.start, self.end, self.proof };
    }

    /// The kept state latest in the flow at or before `offset`, at `cols`.
    fn latestAtOrBefore(self: FlowBoundaries, offset: usize, cols: u16) ?FlowBoundary {
        var best: ?FlowBoundary = null;
        for (self.slots()) |slot| {
            const boundary = slot orelse continue;
            if (boundary.cols != cols or boundary.offset > offset) continue;
            if (best == null or boundary.offset > best.?.offset) best = boundary;
        }
        return best;
    }

    /// The kept state latest in `flow` at or before `offset`, at `cols`,
    /// among those whose bytes before them `flow` shares with `kept_flow`,
    /// the flow they were computed from.
    fn heldAtOrBefore(self: *const FlowBoundaries, kept_flow: []const u8, flow: []const u8, offset: usize, cols: u16) ?FlowBoundary {
        var best: ?FlowBoundary = null;
        for (self.slots()) |slot| {
            const boundary = slot orelse continue;
            if (boundary.cols != cols or boundary.offset > offset) continue;
            if (best != null and boundary.offset <= best.?.offset) continue;
            const end = boundary.offset;
            if (end > flow.len or end > kept_flow.len) continue;
            if (flow.ptr != kept_flow.ptr and !std.mem.eql(u8, flow[0..end], kept_flow[0..end])) continue;
            best = boundary;
        }
        return best;
    }

    /// The kept state earliest in the flow.
    fn earliest(self: FlowBoundaries) ?FlowBoundary {
        var best: ?FlowBoundary = null;
        for (self.slots()) |slot| {
            const boundary = slot orelse continue;
            if (best == null or boundary.offset < best.?.offset) best = boundary;
        }
        return best;
    }

    /// The furthest offset any kept state covers.
    fn reach(self: FlowBoundaries) usize {
        var furthest: usize = 0;
        for (self.slots()) |slot| if (slot) |boundary| {
            furthest = @max(furthest, boundary.offset);
        };
        return furthest;
    }
};

/// Who frees the bytes of a flow that a transition, a stable anchor, a
/// recovery receipt, or a reset holds.
const FlowOwner = union(enum) {
    /// The holder allocated them.
    owned,
    /// Another holder frees them: the installed full transcript page.
    borrowed,
    /// They are a shared source's text, which each holder releases.
    shared: *source_preparation.SharedSource,

    fn free(owner: FlowOwner, alloc: Allocator, flow: []u8) void {
        switch (owner) {
            .owned => if (flow.len > 0) alloc.free(flow),
            .borrowed => {},
            .shared => |shared| shared.release(),
        }
    }
};

/// A stable anchor's flow and presentation states, set aside by a terminal
/// reset. A reset redraws the screen but leaves the flow's bytes as they
/// were, so the next stable commit keeps each state whose bytes still match
/// instead of feeding the whole flow through the terminal engine again
/// (`src/ui/resize_tests.zig` "a footer close reset keeps the presentation
/// states whose bytes are unchanged"). Every commit frees what is left.
const ResetKeptFlow = struct {
    flow: []u8,
    flow_owner: FlowOwner = .owned,
    boundaries: FlowBoundaries,

    fn deinit(self: *ResetKeptFlow, alloc: Allocator) void {
        self.boundaries.deinit(alloc);
        self.flow_owner.free(alloc, self.flow);
        self.* = undefined;
    }
};

/// Goes before the rest of a cut screen paint: a screen paint keeps the
/// cursor hidden from its first bytes on, and the cut frame's cleanup showed
/// it (`render_engine.terminal_diff.cutCleanup`).
const screen_paint_resume_prefix = "\x1b[?25l";

/// Where a screen paint starts writing after the kept start of a cut one
/// (`TranscriptRuntime.writeScreenFrame`): after those bytes when the paint
/// starts with exactly them, or 0 for the whole paint.
fn screenPaintResumeOffset(held: []const u8, bytes: []const u8) usize {
    if (held.len == 0 or !std.mem.startsWith(u8, bytes, held)) return 0;
    return held.len;
}

/// The last row start of `bytes` after `from` and at or before `reached`, or
/// `from` when the terminal took no row whole after it.
fn lastScreenPaintRowStart(bytes: []const u8, from: usize, reached: usize) usize {
    var index = reached;
    while (index > from) : (index -= 1) {
        if (isScreenPaintRowStart(bytes, index)) return index;
    }
    return from;
}

/// A screen paint writes each row from its first column, after the row
/// before it ended with the style reset (and maybe an erase to its end), as
/// `approval_screen.paint` does. There the terminal is in the state a cut
/// frame's cleanup leaves, so the rest of the paint can start there.
fn isScreenPaintRowStart(bytes: []const u8, index: usize) bool {
    const reset_style = "\x1b[0m";
    const before = bytes[0..index];
    if (!std.mem.endsWith(u8, before, reset_style) and
        !std.mem.endsWith(u8, before, reset_style ++ "\x1b[K"))
    {
        return false;
    }
    const rest = bytes[index..];
    if (!std.mem.startsWith(u8, rest, "\x1b[")) return false;
    var at: usize = 2;
    while (at < rest.len and std.ascii.isDigit(rest[at])) : (at += 1) {}
    return at > 2 and std.mem.startsWith(u8, rest[at..], ";1H");
}

/// The flow boundaries a new anchor or receipt over `flow` keeps, moved out
/// of their owner: this frame's own, the previous anchor's or receipt's, or
/// after a reset the ones it set aside, while `flow` still starts with the
/// bytes they were computed from.
fn takeCommittedFlowBoundaries(
    transition: *TranscriptTransition,
    previous: *TranscriptCommitState,
    reset_kept: *?ResetKeptFlow,
    flow: []const u8,
) FlowBoundaries {
    var kept: FlowBoundaries = .{};
    if (!transition.flow_boundaries.isEmpty() and transition.flow_boundaries.reach() <= flow.len) {
        kept = transition.flow_boundaries;
        transition.flow_boundaries = .{};
    }
    // The slots this frame did not fill keep the earlier states.
    switch (previous.*) {
        .stable => |*anchor| moveHeldFlowBoundaries(&anchor.flow_boundaries, anchor.flow, &kept, flow),
        .recovering => |*receipt| moveHeldFlowBoundaries(&receipt.flow_boundaries, receipt.flow, &kept, flow),
        .invalid => {},
    }
    if (reset_kept.*) |*set_aside| moveHeldFlowBoundaries(&set_aside.boundaries, set_aside.flow, &kept, flow);
    return kept;
}

/// The planted bug `TranscriptRuntime.test_plant_kept == .receipt_slot`:
/// every kept state gets a reverse-video mark its bytes never set.
fn plantWrongKeptStates(alloc: Allocator, boundaries: *FlowBoundaries) void {
    inline for (.{ "replay", "start", "end", "proof" }) |name| {
        if (@field(boundaries.*, name)) |*boundary| {
            const wrong = std.mem.concat(alloc, u8, &.{ boundary.resume_bytes, "\x1b[7m" }) catch return;
            if (boundary.resume_bytes.len > 0) alloc.free(boundary.resume_bytes);
            boundary.resume_bytes = wrong;
        }
    }
}

/// Moves the states in `old` into the slots of `kept` this frame left
/// empty, each while `flow` still starts with the bytes of `old_flow` it was
/// computed from.
fn moveHeldFlowBoundaries(old: *FlowBoundaries, old_flow: []const u8, kept: *FlowBoundaries, flow: []const u8) void {
    if (kept.replay == null) moveFlowBoundaryIfHeld(&old.replay, &kept.replay, flow, old_flow);
    if (kept.proof == null) moveFlowBoundaryIfHeld(&old.proof, &kept.proof, flow, old_flow);
    if (kept.start == null and kept.end == null) {
        moveFlowBoundaryIfHeld(&old.start, &kept.start, flow, old_flow);
        moveFlowBoundaryIfHeld(&old.end, &kept.end, flow, old_flow);
    }
}

/// Moves a kept state from `from` to `to` while `flow` still starts with the
/// bytes of `old_flow` it was computed from.
fn moveFlowBoundaryIfHeld(from: *?FlowBoundary, to: *?FlowBoundary, flow: []const u8, old_flow: []const u8) void {
    const boundary = from.* orelse return;
    const end = boundary.offset;
    if (end > flow.len or end > old_flow.len or !std.mem.eql(u8, flow[0..end], old_flow[0..end])) return;
    to.* = boundary;
    from.* = null;
}

/// Keeps each state in `boundaries` while `new_flow` still starts with the
/// bytes of `old_flow` it was computed from, and frees the others. A rewrite
/// that replaces only the tail, such as a replaced notice, keeps the states
/// before it, so the next append resumes there instead of feeding the whole
/// flow again (`retention rebase keeps the presentation states before a
/// rewritten tail`).
fn keepFlowBoundariesHeld(alloc: Allocator, boundaries: *FlowBoundaries, old_flow: []const u8, new_flow: []const u8) void {
    inline for (.{ "replay", "start", "end", "proof" }) |name| {
        if (@field(boundaries.*, name)) |*boundary| {
            const end = boundary.offset;
            const held = end <= new_flow.len and end <= old_flow.len and std.mem.eql(u8, new_flow[0..end], old_flow[0..end]);
            if (!held) {
                boundary.deinit(alloc);
                @field(boundaries.*, name) = null;
            }
        }
    }
}

fn committedProjectionVisualOffset(anchor: CommittedTranscriptAnchor) u32 {
    return if (anchor.normal_buffer_recovery_pending)
        anchor.history_visual_offset
    else
        anchor.visual_offset;
}

/// The screen shows the live view while rows above it are still owed to
/// scrollback; only the history replay writes those rows.
fn historyOwedBehindView(anchor: CommittedTranscriptAnchor) bool {
    return anchor.history_catchup_pending and
        !anchor.normal_buffer_recovery_pending and
        anchor.visual_offset > anchor.history_visual_offset;
}

/// Where scrollback ends once the terminal took `accepted_rows` more rows:
/// the record of what is written moves only by rows the terminal took, and
/// never past the flow (`tests/tla/flow_ledger/FlowLedger.tla` LedgerExact).
fn writtenAfterAcceptedRows(written: u32, accepted_rows: u32, total_visual_rows: u32) u32 {
    return @min(total_visual_rows, written +| accepted_rows);
}

/// Whether the rows between scrollback and the view are owed after a
/// recovery: the frame it recovers from owed them, or wrote behind the live
/// view. A recovery from such a frame moves no view by scrolling, so rows
/// the view moves past while fx recovers, as live rows land, never reach
/// scrollback (`tests/tla/flow_ledger/FlowLedger.tla` LedgerExact, Completes).
fn recoveryOwesRows(receipt: TranscriptRecoveryReceipt, history_visual_offset: u32, visual_offset: u32) bool {
    return (receipt.history_catchup_pending or receipt.history_behind_live_view) and
        history_visual_offset < visual_offset;
}

const TranscriptRecoveryReceipt = struct {
    accepted_visual_offset: u32 = 0,
    accepted_history_visual_offset: u32 = 0,
    attempt_visual_offset: u32 = 0,
    attempt_total_visual_rows: u32 = 0,
    /// The materialized endpoint (these four):
    /// where the frame's projection or progress ends, which the publication
    /// limit (`committedPublicationLimit`), the scroll cap
    /// (`materializedTranscriptProjection`), and the next frame's endpoint
    /// without an append (`materializedEndpointWithoutAppend`) read. It never
    /// says which rows the screen shows; the shadow does
    /// (`resolveRecoveryMaterializedEndpoint`; FXC-3541).
    materialized_visual_offset: u32 = 0,
    materialized_visual_rows: u16 = 0,
    materialized_flow_len: ?usize = null,
    /// See `MaterializedEndpoint.flow_at_visual_row`.
    materialized_flow_at_visual_row: bool = false,
    // The debt fields have no default: every receipt states them, so none
    // can drop a debt it was given.
    remaining_resize_reflow_rows: u16,
    remaining_semantic_rows: u32,
    // Only this remaining semantic suffix may advance the current projection.
    remaining_semantic_progress_rows: u32,
    // Semantic rows the receipt owed that no frame wrote. The store reconciles
    // a source rewrite into the receipt before the next frame and zeroes the
    // rows above, and a frame can accept fewer rows than are owed. The stable
    // anchor such a receipt commits needs a catch-up flag for them. The count
    // is in rows at `attempt_cols`, so a resize frame does not carry it.
    dropped_semantic_rows: u32,
    remaining_unplanned_scroll_rows: u16,
    attempt_cols: u16 = 0,
    attempt_resize_history_row_delta: ?i32 = null,
    attempt_resize_history_committed: bool = false,
    projection_rebase_pending: bool,
    tracks_semantic_progress: bool,
    flow: []u8 = &.{},
    flow_owner: FlowOwner = .owned,
    retention_identity: source_preparation.RetentionIdentity = .{},
    document_append_committed: bool = false,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin = null,
    row_provenance: []transcript_blocks.RowProvenance = &.{},
    normal_buffer_recovery_pending: bool,
    /// The rows from `accepted_history_visual_offset` up to the view are owed
    /// to scrollback, as on the stable anchor the frame started from. A frame
    /// the terminal took only part of leaves them owed
    /// (`tests/tla/flow_ledger/FlowLedger.tla` FramePartial).
    history_catchup_pending: bool,
    /// The recorded frame wrote owed rows behind the live view, or recovered
    /// from a frame that did. Rows it did not scroll out never reached the
    /// terminal, because only the frame's history append writes them, so
    /// the recovery does not scroll for them.
    history_behind_live_view: bool,
    /// The presentation states computed in `flow` (`FlowBoundaries`), kept
    /// from frame to frame of the recovery as a stable anchor keeps its own,
    /// so each frame's proof feeds only the rows since the last.
    flow_boundaries: FlowBoundaries = .{},

    fn deinit(self: *TranscriptRecoveryReceipt, alloc: Allocator) void {
        self.retention_identity.deinit(alloc);
        self.flow_boundaries.deinit(alloc);
        self.flow_owner.free(alloc, self.flow);
        if (self.row_provenance.len > 0) alloc.free(self.row_provenance);
        self.* = undefined;
    }
};

/// How a retention rebase moves one field of a recovery receipt. Every field
/// is listed once in `receipt_rebase`, so no field can be left out of the
/// rebase, and every visual row moves the same way.
const ReceiptRebase = union(enum) {
    /// A visual row of the flow, moved to the retained flow's row.
    visual_row,
    /// The history's visual row, moved as `retainedHistoryOffset` says.
    history_row,
    /// A count of rows from the field it names, measured again there.
    rows_from: []const u8,
    /// The measured history origin, moved by `rebaseRetentionHistoryOrigin`.
    history_origin,
    /// A byte length of the flow.
    flow_byte,
    /// The flow itself and what owns it, which the rebase replaces first.
    flow,
    /// Rows of the screen, which retention does not move.
    screen_row,
    /// Rows of the terminal, not of the flow, such as rows it scrolled that
    /// no plan asked for; retention does not move them.
    terminal_rows,
    /// Rows owed at the attempt's width with no visual row to start from;
    /// retention removes rows before the progress only, so it leaves them.
    unanchored_rows,
    /// Flags and facts that hold no row.
    kept,
};

const receipt_rebase = .{
    .accepted_visual_offset = ReceiptRebase.visual_row,
    .accepted_history_visual_offset = ReceiptRebase.history_row,
    .attempt_visual_offset = ReceiptRebase.visual_row,
    .attempt_total_visual_rows = ReceiptRebase.visual_row,
    .materialized_visual_offset = ReceiptRebase.visual_row,
    .materialized_visual_rows = ReceiptRebase{ .rows_from = "materialized_visual_offset" },
    .materialized_flow_len = ReceiptRebase.flow_byte,
    .materialized_flow_at_visual_row = ReceiptRebase.kept,
    .remaining_resize_reflow_rows = ReceiptRebase.unanchored_rows,
    .remaining_semantic_rows = ReceiptRebase{ .rows_from = "accepted_history_visual_offset" },
    .remaining_semantic_progress_rows = ReceiptRebase{ .rows_from = "accepted_visual_offset" },
    .dropped_semantic_rows = ReceiptRebase.unanchored_rows,
    .remaining_unplanned_scroll_rows = ReceiptRebase.terminal_rows,
    .attempt_cols = ReceiptRebase.kept,
    .attempt_resize_history_row_delta = ReceiptRebase.terminal_rows,
    .attempt_resize_history_committed = ReceiptRebase.kept,
    .projection_rebase_pending = ReceiptRebase.kept,
    .tracks_semantic_progress = ReceiptRebase.kept,
    .flow = ReceiptRebase.flow,
    .flow_owner = ReceiptRebase.flow,
    .retention_identity = ReceiptRebase.flow,
    .document_append_committed = ReceiptRebase.kept,
    .measured_history_origin = ReceiptRebase.history_origin,
    .row_provenance = ReceiptRebase.screen_row,
    .normal_buffer_recovery_pending = ReceiptRebase.kept,
    .history_catchup_pending = ReceiptRebase.kept,
    .history_behind_live_view = ReceiptRebase.kept,
    .flow_boundaries = ReceiptRebase.flow,
};

comptime {
    @setEvalBranchQuota(20_000);
    const receipt = @typeInfo(TranscriptRecoveryReceipt).@"struct";
    for (receipt.field_names, receipt.field_types) |name, T| {
        if (!@hasField(@TypeOf(receipt_rebase), name)) {
            @compileError("TranscriptRecoveryReceipt." ++ name ++ " needs a kind in receipt_rebase");
        }
        const kind: ReceiptRebase = @field(receipt_rebase, name);
        const names_rows = std.mem.find(u8, name, "visual") != null or std.mem.find(u8, name, "row") != null;
        const holds_number = switch (@typeInfo(T)) {
            .int => true,
            .optional => |optional| @typeInfo(optional.child) == .int,
            else => false,
        };
        if (kind == .kept and holds_number and names_rows) {
            @compileError("TranscriptRecoveryReceipt." ++ name ++ " holds rows, so the rebase must move it");
        }
        if (kind == .rows_from and !@hasField(TranscriptRecoveryReceipt, kind.rows_from)) {
            @compileError("receipt_rebase." ++ name ++ " counts from a field the receipt does not have");
        }
    }
    // Each field once: the loop found every field in the table, so a longer
    // table lists a name the receipt does not have, and a name twice does
    // not compile.
    if (@typeInfo(@TypeOf(receipt_rebase)).@"struct".field_names.len != receipt.field_names.len) {
        @compileError("receipt_rebase lists a field TranscriptRecoveryReceipt does not have");
    }
}

/// Moves every row of `receipt` to the retained flow, field by field as
/// `receipt_rebase` says. Reads the rows from before the rebase, so a count
/// is measured from where its row was. The flow fields are replaced first,
/// by the caller.
fn rebaseReceiptRows(
    receipt: *TranscriptRecoveryReceipt,
    mapping: source_preparation.RetentionRebase,
    retained_identity: source_preparation.RetentionIdentity,
) void {
    const before = receipt.*;
    inline for (comptime @typeInfo(TranscriptRecoveryReceipt).@"struct".field_names) |name| {
        const value = @field(before, name);
        @field(receipt, name) = switch (comptime @as(ReceiptRebase, @field(receipt_rebase, name))) {
            .visual_row => rebaseVisualRow(mapping, value),
            .history_row => TranscriptRuntime.retainedHistoryOffset(mapping, retained_identity, value),
            .rows_from => |from| rows: {
                const start = @field(before, from);
                break :rows @intCast(mapping.visual(start +| value) -| mapping.visual(start));
            },
            .history_origin => TranscriptRuntime.rebaseRetentionHistoryOrigin(value, mapping),
            .flow_byte => if (value) |len| mapping.byte(len) else null,
            .flow, .screen_row, .terminal_rows, .unanchored_rows, .kept => @field(receipt, name),
        };
    }
}

fn rebaseVisualRow(mapping: source_preparation.RetentionRebase, value: anytype) @TypeOf(value) {
    return switch (@TypeOf(value)) {
        u32 => mapping.visual(value),
        else => @compileError("no visual row rebase for " ++ @typeName(@TypeOf(value))),
    };
}

const TranscriptCommitState = union(enum) {
    invalid,
    stable: CommittedTranscriptAnchor,
    recovering: TranscriptRecoveryReceipt,

    fn deinit(self: *TranscriptCommitState, alloc: Allocator) void {
        switch (self.*) {
            .invalid => {},
            .stable => |*anchor| anchor.deinit(alloc),
            .recovering => |*receipt| receipt.deinit(alloc),
        }
        self.* = .invalid;
    }
};

test "kept presentation states are refused once the bytes before them change" {
    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{ .detached_commit_alloc = alloc };
    defer runtime.deinit(alloc);
    runtime.layout.cols = 40;
    const flow = "one\ntwo\nthree\nfour\n";
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, flow),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 4,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 4, .partial_skip_rows = 0, .line_count = 4 },
        .cursor_row = 5,
        .cursor_col = 1,
        .occupied_last_row = 4,
        .occupied_last_row_blank = false,
        .layout_id = 1,
        .flow_boundaries = .{ .replay = .{ .offset = 8, .cols = 40, .cursor_col = 1, .pending_wrap = false } },
    } };
    const replay_base: TranscriptRuntime.TransitionAppendBase = .{
        .flow_len = 14,
        .history_replay = .{ .flow_start = 14, .flow_end = 19, .clear_rows = 0 },
        .visual_offset = 2,
        .visual_rows = 2,
        .cursor_row = 1,
        .cursor_col = 1,
    };
    const same = flow ++ "five\n";
    const changed = "ONE\ntwo\nthree\nfour\nfive\n";
    try std.testing.expectEqual(@as(?usize, 8), if (runtime.keptAppendBoundary(same, replay_base)) |kept| kept.offset else null);
    try std.testing.expect(runtime.keptAppendBoundary(changed, replay_base) == null);
    try std.testing.expectEqual(@as(?usize, 8), if (runtime.keptProjectionSeed(same)) |kept| kept.offset else null);
    try std.testing.expect(runtime.keptProjectionSeed(changed) == null);
    // Another width is another state.
    runtime.layout.cols = 41;
    try std.testing.expect(runtime.keptAppendBoundary(same, replay_base) == null);
    try std.testing.expect(runtime.keptProjectionSeed(same) == null);
}

test "a recovery's append resumes from the receipt's kept state while the bytes before it are the same" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .detached_commit_alloc = alloc };
    defer runtime.deinit(alloc);
    runtime.layout.cols = 40;
    const flow = "one\ntwo\nthree\nfour\n";
    runtime.transcript_commit_state = .{ .recovering = .{
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, flow),
        .remaining_resize_reflow_rows = 0,
        .remaining_semantic_rows = 0,
        .remaining_semantic_progress_rows = 0,
        .dropped_semantic_rows = 0,
        .remaining_unplanned_scroll_rows = 0,
        .projection_rebase_pending = false,
        .tracks_semantic_progress = true,
        .history_catchup_pending = false,
        .history_behind_live_view = false,
        .flow_boundaries = .{ .proof = .{ .offset = 8, .cols = 40, .cursor_col = 1, .pending_wrap = false } },
    } };
    const base: TranscriptRuntime.TransitionAppendBase = .{
        .flow_len = 14,
        .visual_offset = 3,
        .visual_rows = 0,
        .cursor_row = 1,
        .cursor_col = 1,
    };
    try std.testing.expectEqual(@as(?usize, 8), if (runtime.keptAppendBoundary(flow ++ "five\n", base)) |kept| kept.offset else null);
    try std.testing.expect(runtime.keptAppendBoundary("ONE\ntwo\nthree\nfour\nfive\n", base) == null);
    runtime.layout.cols = 41;
    try std.testing.expect(runtime.keptAppendBoundary(flow ++ "five\n", base) == null);
}

test "retention rebase carries stable and recovering source boundaries" {
    const alloc = testing_allocator.no_resize;
    var before = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "a\nb\nc\nd\ne\nf"), 80, null);
    defer before.deinit(alloc);
    var after = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "c\nd\ne\nf"), 80, null);
    defer after.deinit(alloc);
    var provenance: [6]transcript_blocks.LineProvenance = undefined;
    for (&provenance, 0..) |*line, index| line.* = .{ .entry = .{ .entry_id = @intCast(index + 1), .entry_class = .unknown_raw } };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &provenance);
    after.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, provenance[2..]);
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    for ([_]bool{ false, true }) |recovering| {
        var runtime = TranscriptRuntime{ .detached_commit_alloc = alloc };
        defer runtime.deinit(alloc);
        const flow = try alloc.dupe(u8, before.bytes);
        runtime.transcript_commit_state = if (recovering) .{ .recovering = .{
            .normal_buffer_recovery_pending = false,
            .flow = flow,
            .accepted_visual_offset = 4,
            .accepted_history_visual_offset = 3,
            .attempt_visual_offset = 5,
            .attempt_total_visual_rows = 6,
            .materialized_visual_offset = 4,
            .materialized_visual_rows = 2,
            .materialized_flow_len = before.bytes.len,
            .attempt_cols = 80,
            .remaining_semantic_rows = 2,
            .remaining_semantic_progress_rows = 1,
            .remaining_resize_reflow_rows = 0,
            .dropped_semantic_rows = 0,
            .remaining_unplanned_scroll_rows = 0,
            .projection_rebase_pending = false,
            .tracks_semantic_progress = false,
            .history_catchup_pending = false,
            .history_behind_live_view = false,
        } } else .{ .stable = .{
            .history_catchup_pending = false,
            .normal_buffer_recovery_pending = false,
            .flow = flow,
            .visual_offset = 4,
            .history_visual_offset = 3,
            .total_visual_rows = 6,
            .selection = .{ .start_line = 4, .top_row = 1, .bottom_row = 2, .partial_skip_rows = 0, .line_count = 2 },
            .cursor_row = 3,
            .cursor_col = 1,
            .occupied_last_row = 2,
            .occupied_last_row_blank = false,
            .layout_id = 1,
            .flow_boundaries = .{ .end = .{ .offset = 2, .cols = 80, .resume_bytes = try alloc.dupe(u8, "\x1b[1m"), .cursor_col = 1, .pending_wrap = false } },
        } };
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, runtime.rebaseRetainedTranscript(failing.allocator(), mapping, .{}));
        try std.testing.expectEqual(@as(u32, 3), runtime.transcriptCommitDiagnostic().history_visual_offset);
        if (!recovering) try std.testing.expect(!runtime.transcript_commit_state.stable.flow_boundaries.isEmpty());
        try runtime.rebaseRetainedTranscript(alloc, mapping, .{});
        const diagnostic = runtime.transcriptCommitDiagnostic();
        try std.testing.expectEqual(@as(u32, 1), diagnostic.history_visual_offset);
        try std.testing.expectEqual(@as(u32, 2), diagnostic.visual_offset);
        try std.testing.expectEqual(@as(u32, 4), diagnostic.total_visual_rows);
        switch (runtime.transcript_commit_state) {
            .invalid => return error.TestUnexpectedResult,
            .stable => |anchor| {
                try std.testing.expectEqualStrings(after.bytes, anchor.flow);
                try std.testing.expectEqual(@as(usize, 2), anchor.selection.start_line);
                // The kept presentation state described the old flow.
                try std.testing.expect(anchor.flow_boundaries.isEmpty());
            },
            .recovering => |receipt| {
                try std.testing.expectEqualStrings(after.bytes, receipt.flow);
                try std.testing.expectEqual(@as(u32, 2), receipt.materialized_visual_offset);
                try std.testing.expectEqual(@as(u16, 2), receipt.materialized_visual_rows);
                try std.testing.expectEqual(after.bytes.len, receipt.materialized_flow_len.?);
                try std.testing.expectEqual(@as(u32, 3), receipt.attempt_visual_offset);
                try std.testing.expectEqual(@as(u32, 2), receipt.remaining_semantic_rows);
                try std.testing.expectEqual(@as(u32, 1), receipt.remaining_semantic_progress_rows);
            },
        }
    }
}

test "retention rebase keeps the presentation states before a rewritten tail" {
    // A rewrite that replaces only the last entry, as replacing a notice
    // does, leaves the bytes before it unchanged, so the states computed
    // there still hold and the next append resumes from one of them.
    const alloc = testing_allocator.no_resize;
    var before = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "a\nb\nc\nnotice one"), 80, null);
    defer before.deinit(alloc);
    var after = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "a\nb\nc\nnotice two, longer"), 80, null);
    defer after.deinit(alloc);
    var provenance: [4]transcript_blocks.LineProvenance = undefined;
    for (&provenance, 0..) |*line, index| line.* = .{ .entry = .{ .entry_id = @intCast(index + 1), .entry_class = .unknown_raw } };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &provenance);
    after.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &provenance);
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    var runtime = TranscriptRuntime{ .detached_commit_alloc = alloc };
    defer runtime.deinit(alloc);
    runtime.layout.cols = 80;
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, before.bytes),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 4,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 4, .partial_skip_rows = 0, .line_count = 4 },
        .cursor_row = 4,
        .cursor_col = 11,
        .occupied_last_row = 4,
        .occupied_last_row_blank = false,
        .layout_id = 1,
        .flow_boundaries = .{
            .start = .{ .offset = 6, .cols = 80, .resume_bytes = try alloc.dupe(u8, "\x1b[1m"), .cursor_col = 1, .pending_wrap = false },
            .end = .{ .offset = before.bytes.len, .cols = 80, .resume_bytes = try alloc.dupe(u8, "\x1b[1m"), .cursor_col = 11, .pending_wrap = false },
        },
    } };
    try runtime.rebaseRetainedTranscript(alloc, mapping, .{});
    const anchor = runtime.transcript_commit_state.stable;
    try std.testing.expectEqualStrings(after.bytes, anchor.flow);
    try std.testing.expectEqual(@as(?usize, 6), if (anchor.flow_boundaries.start) |kept| kept.offset else null);
    try std.testing.expectEqualStrings("\x1b[1m", anchor.flow_boundaries.start.?.resume_bytes);
    // The state at the old end described bytes the rewrite replaced.
    try std.testing.expect(anchor.flow_boundaries.end == null);
}

test "retention rebase recovery rejects the removed entry partial-row endpoint" {
    const alloc = std.testing.allocator;
    var before = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "abcdefghi\njklmnopqr"), 3, null);
    defer before.deinit(alloc);
    var after = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, "jklmnopqr"), 3, null);
    defer after.deinit(alloc);
    const lines = [_]transcript_blocks.LineProvenance{
        .{ .entry = .{ .entry_id = 1, .entry_class = .unknown_raw } },
        .{ .entry = .{ .entry_id = 2, .entry_class = .unknown_raw } },
    };
    before.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, &lines);
    after.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, lines[1..]);
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after);
    defer mapping.deinit(alloc);
    var runtime = TranscriptRuntime{ .detached_commit_alloc = alloc, .transcript_commit_state = .{ .recovering = .{
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, before.bytes),
        .accepted_visual_offset = 2,
        .accepted_history_visual_offset = 2,
        .materialized_visual_offset = 2,
        .materialized_visual_rows = 4,
        .materialized_flow_len = before.bytes.len,
        .attempt_cols = 3,
        .attempt_visual_offset = 2,
        .attempt_total_visual_rows = 6,
        .remaining_resize_reflow_rows = 0,
        .remaining_semantic_rows = 0,
        .remaining_semantic_progress_rows = 0,
        .dropped_semantic_rows = 0,
        .remaining_unplanned_scroll_rows = 0,
        .projection_rebase_pending = false,
        .tracks_semantic_progress = false,
        .history_catchup_pending = false,
        .history_behind_live_view = false,
    } } };
    defer runtime.deinit(alloc);
    try runtime.rebaseRetainedTranscript(alloc, mapping, .{});
    const receipt = runtime.transcript_commit_state.recovering;
    try std.testing.expectEqual(@as(u32, 0), receipt.accepted_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), receipt.accepted_history_visual_offset);
    try std.testing.expectEqual(@as(u32, 0), receipt.materialized_visual_offset);
    try std.testing.expectEqual(@as(u16, 3), receipt.materialized_visual_rows);
    try std.testing.expectEqual(@as(?usize, null), receipt.materialized_flow_len);
}

pub const TranscriptScrollFacts = struct {
    // The hold and the row counts have no default: every plan states them,
    // so none can drop a hold or rows it owes.
    publication_hold: enum { none, restore, finality },
    source_visual_offset: u32 = 0,
    target_visual_offset: u32 = 0,
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_progress_rows: u32,
    planned_rows: u16,
    source_compatible: bool = false,
    geometry_rebase: bool = false,
    recovery_rebase: bool = false,
    recovery_progress_compatible: bool = false,
    // The debt fields have no default: every plan states them, so none can
    // drop a debt the frame it recovers from owed.
    recovery_tracks_semantic_progress: bool,
    recovery_projection_deferred: bool,
    /// The frame writes owed history rows behind the live view, or recovers
    /// from a frame that did: they reach scrollback only through a history
    /// append, never by scrolling the rows on screen.
    history_behind_live_view: bool,
    /// The finality floor withheld release this frame (mutable rows above
    /// the viewport top), or final rows remain to settle beyond what this
    /// frame planned. Routes into history_catchup_pending at commit so the
    /// existing catch-up machinery settles the debt; footer displacement
    /// (visual ahead of history with nothing to settle) stays unflagged.
    finality_hold: bool,
    /// A recovery planned a scroll from its progress of more rows than the
    /// flow has after it. Only test builds plan one, to fail the frame;
    /// other builds keep those rows owed instead.
    scroll_past_flow: bool = false,
};

pub const RetainedTranscriptBody = render_engine.frame_retention.RetainedTranscriptBody;

pub const TranscriptBodyDisposition = union(enum) {
    paint,
    retain_committed: RetainedTranscriptBody,
};

const MaterializedEndpoint = struct {
    visual_offset: u32 = 0,
    visual_rows: u16 = 0,
    flow_len: ?usize = null,
    /// The endpoint is the start of the row `visual_rows` below the
    /// projection's top row `visual_offset`, and the next frame reads its
    /// flow offset from its own prepared flow (`resolveTransitionAppendBase`).
    flow_at_visual_row: bool = false,
};

pub const TranscriptTransition = struct {
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    document_append: render_engine.frame_scroll_plan.FrameDocumentAppend,
    /// Final rows exist beyond materialized history that this frame could
    /// not release; consuming the transition requests a follow-up frame so
    /// the debt settles promptly instead of waiting for outside activity.
    history_settle_pending: bool,
    /// Owns `document_append.bytes` when append preparation allocates wire bytes.
    document_append_bytes: []u8 = &.{},
    // The row counts the receipt's remaining rows are derived from have no
    // default: every transition states them.
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_progress_rows: u32,
    recovery_rebase: bool = false,
    recovery_progress_compatible: bool = false,
    recovery_tracks_semantic_progress: bool,
    recovery_projection_deferred: bool,
    history_behind_live_view: bool,
    body_disposition: TranscriptBodyDisposition = .paint,
    target_flow: []u8,
    // Painter borrows outlive sealing when the receipt keeps only a prefix.
    presentation_flow: []u8 = &.{},
    presentation_flow_owner: FlowOwner = .owned,
    target_flow_owner: FlowOwner = .owned,
    retention_identity: source_preparation.RetentionIdentity = .{},
    borrows_full_page: bool = false,
    /// The emulator states where this frame's append started and ended in
    /// `target_flow`; a stable commit keeps them on the anchor.
    flow_boundaries: FlowBoundaries = .{},
    /// The first row a clear before this frame's scroll may erase: the row
    /// under the run the shadow proved when the frame started, or 0
    /// (`FrameProof.clearFloor`).
    clear_floor: u16 = 0,
    target_cache: std.ArrayList(u8),
    target_cache_unchanged: bool = false,
    target_cache_origin_untrimmed: bool = false,
    folded_summary_indices: []usize,
    target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    selection: ViewportSelection,
    visual_offset: u32,
    history_visual_offset: u32,
    source_endpoint_visual_offset: u32 = 0,
    total_visual_rows: u32,
    materialized: MaterializedEndpoint = .{},
    // The exact transcript endpoint if this frame appends no transcript bytes.
    materialized_without_append: MaterializedEndpoint,
    cursor_row: u16,
    cursor_col: u16,
    cursor_line_end_owed: bool = false,
    replaceable_last_line: bool,
    replaceable_start: usize,
    replaceable_row: u16,
    trace_transcript_frame: bool,
    trace_visible_rows: u16,
    measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin = null,
    row_provenance: []transcript_blocks.RowProvenance = &.{},
    normal_buffer_recovery_pending: bool,
    history_catchup_pending: bool,
    consumed: bool = false,

    pub fn deinit(self: *TranscriptTransition, alloc: Allocator) void {
        self.retention_identity.deinit(alloc);
        self.target_flow_owner.free(alloc, self.target_flow);
        self.presentation_flow_owner.free(alloc, self.presentation_flow);
        self.flow_boundaries.deinit(alloc);
        if (self.document_append_bytes.len > 0) {
            alloc.free(self.document_append_bytes);
        }
        self.target_cache.deinit(alloc);
        if (self.folded_summary_indices.len > 0) alloc.free(self.folded_summary_indices);
        if (self.row_provenance.len > 0) alloc.free(self.row_provenance);
        self.* = undefined;
    }
};

const MaterializedTranscriptProjection = struct {
    raw_flow_exact: bool = false,
    visual_rows: u16 = 0,
};

const TranscriptBlockKind = transcript_blocks.TranscriptBlockKind;
const WalkResult = transcript_blocks.WalkResult;
const walkText = transcript_blocks.walkText;

fn formatDurationCompact(buf: []u8, duration_ms: u64) []const u8 {
    const total_seconds = duration_ms / std.time.ms_per_s;
    if (total_seconds < 60) {
        return std.mem.print(buf, "{d}s", .{total_seconds}) catch "0s";
    }
    if (total_seconds < 60 * 60) {
        const minutes = total_seconds / 60;
        const seconds = total_seconds % 60;
        return std.mem.print(buf, "{d}m {d}s", .{ minutes, seconds }) catch "1m 0s";
    }
    const hours = total_seconds / (60 * 60);
    const minutes = (total_seconds % (60 * 60)) / 60;
    return std.mem.print(buf, "{d}h {d:0>2}m", .{ hours, minutes }) catch "1h 00m";
}

fn formatTurnSummaryLine(buf: []u8, summary: types.TurnSummary) []const u8 {
    var turn_buf: [24]u8 = undefined;
    const turn = formatDurationCompact(&turn_buf, summary.turn_duration_ms);
    var out: std.Io.Writer = .fixed(buf);
    out.print("  {s}", .{turn}) catch return "  ";
    activity_status.appendTokenProgressSuffix(&out, summary.token_progress) catch return out.buffered();
    return out.buffered();
}

fn lifecycleEventTurnId(event: types.ToolLifecycleEvent) u64 {
    return switch (event) {
        .provisional => |payload| payload.id.turn_id,
        .authoritative_started => |payload| payload.id.turn_id,
        .progress => |payload| payload.id.turn_id,
        .terminal => |payload| payload.id.turn_id,
        .turn_finished => |payload| payload.turn_id,
    };
}

fn admitLifecycleStart(
    state: *const activity_runtime.ToolActivityState,
    id: types.ToolLifecycleId,
) bool {
    return switch (state.admitStart(id)) {
        .accepted => true,
        .invalid_identity => false,
        .finalized => |fence| blk: {
            debug_trace.logf(
                "ui_activity",
                "lifecycle rejected by finalized fence turn_id={d} fence={d} kind=start",
                .{ id.turn_id, fence },
            );
            break :blk false;
        },
    };
}

fn traceLateLifecycleEvent(id: types.ToolLifecycleId, event_kind: []const u8) void {
    debug_trace.logf(
        "ui_activity",
        "late lifecycle event ignored turn_id={d} kind={s}",
        .{ id.turn_id, event_kind },
    );
}

/// A call's line until core's own line arrives, which can wait on an
/// approval. An MCP tool's call names it in words: from `mcp_tool`, the names
/// a host gave the start, which say it runs an MCP tool, so its alias never
/// shows (`tool_words.words`). With no names the name is only what the model
/// sent, which may be no tool fx has, so one that reads as no alias shows as
/// typed (`tool_words.guess`). The activity kind can't tell them apart: any
/// `mcp_` name fx doesn't hold has the MCP kind.
fn lifecycleStartLine(
    alloc: Allocator,
    tool_name: ?[]const u8,
    mcp_tool: ?types.McpToolName,
) ![]u8 {
    if (tool_name) |name| if (types.isMcpToolName(name)) {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const shown = if (mcp_tool != null)
            try mcp_tool_words.words(scratch.allocator(), name, mcp_tool, "")
        else
            try mcp_tool_words.guess(scratch.allocator(), name, "");
        if (shown) |words| {
            return alloc.print("● {s} {s}{s}\n", .{ tooling_presentation.mcp_using_label, words, ui_render.reset_style });
        }
    };
    var label_buf: [512]u8 = undefined;
    const label = std.mem.print(
        &label_buf,
        "● {s}",
        .{tool_name orelse "tool"},
    ) catch "● tool";
    return alloc.print(
        "{s}{s}\n",
        .{ label, ui_render.reset_style },
    );
}

test "an MCP call's line names its tool in words before core's line arrives" {
    const alloc = std.testing.allocator;
    const mcp = try lifecycleStartLine(alloc, "mcp_fixture_echo", null);
    defer alloc.free(mcp);
    try std.testing.expect(std.mem.startsWith(u8, mcp, "● Using Fixture to echo"));
    // Names a host gave the start say it runs an MCP tool, so even an alias
    // that spells no server, as a unicode server's does, never shows.
    const named = try lifecycleStartLine(alloc, "mcp___n___echo", .{ .server = "ünï", .tool = "echo" });
    defer alloc.free(named);
    try std.testing.expect(std.mem.startsWith(u8, named, "● Using ünï to echo"));
    const unsure = try lifecycleStartLine(alloc, "mcp___n___echo", .{ .server = "", .tool = "echo" });
    defer alloc.free(unsure);
    try std.testing.expect(std.mem.startsWith(u8, unsure, "● Using an MCP tool"));
    // With no names the name is only what the model sent: one that reads as
    // no alias, as another program's mcp__server__tool, may be no tool fx
    // has, so it shows as typed until core's line, which knows, arrives.
    const unknown = try lifecycleStartLine(alloc, "mcp__x__y", null);
    defer alloc.free(unknown);
    try std.testing.expect(std.mem.startsWith(u8, unknown, "● mcp__x__y"));
    const builtin_line = try lifecycleStartLine(alloc, "read_file", null);
    defer alloc.free(builtin_line);
    try std.testing.expect(std.mem.startsWith(u8, builtin_line, "● read_file"));
}

test "a direct MCP call's start names its tool by the names its event carries, and keeps a name fx doesn't know" {
    const alloc = std.testing.allocator;
    const Case = struct { provisional: bool, tool: []const u8, mcp_tool: ?types.McpToolName, line: []const u8 };
    const cases = [_]Case{
        .{ .provisional = false, .tool = "mcp___n___echo", .mcp_tool = .{ .server = "ünï", .tool = "echo" }, .line = "● Using ünï to echo" },
        .{ .provisional = true, .tool = "mcp___n___echo", .mcp_tool = .{ .server = "ünï", .tool = "echo" }, .line = "● Using ünï to echo" },
        // Any mcp_ name fx doesn't hold has the MCP kind, so only names say
        // fx knows the tool.
        .{ .provisional = false, .tool = "mcp__x__y", .mcp_tool = null, .line = "● mcp__x__y" },
    };
    for (cases) |case| {
        errdefer std.debug.print("tool: {s} provisional: {}\n", .{ case.tool, case.provisional });
        var runtime = TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "mcp-1" };
        if (case.provisional) {
            _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{ .id = id, .tool_name = case.tool, .activity_kind = .mcp, .mcp_tool = case.mcp_tool } });
        } else {
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = case.tool,
                .activity_kind = .mcp,
                .arguments_json = "{}",
                .mcp_tool = case.mcp_tool,
            } });
        }
        const entries = runtime.notebook.entries.items;
        const line = entries[entries.len - 1].raw_bytes.bytes;
        try std.testing.expect(std.mem.startsWith(u8, line, case.line));
        if (case.mcp_tool != null) try std.testing.expect(std.mem.find(u8, line, case.tool) == null);
    }
}

fn lifecycleLine(alloc: Allocator, text: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, text, "\n")) return alloc.dupe(u8, text);
    return alloc.print("{s}\n", .{text});
}

/// Ensures a progress line carries a canonical status marker (`●`) so
/// compact projection (`entryStatus`) reads plain progress text before
/// paint, including `fx ask`'s `Running ...` lines.
fn lifecycleProgressLine(alloc: Allocator, text: []const u8) ![]u8 {
    const prefix_end = leadingSgrPrefixEnd(text);
    for ([_][]const u8{ "●", "▪", "■", "⊘", "↻" }) |marker| {
        if (std.mem.startsWith(u8, text[prefix_end..], marker)) return lifecycleLine(alloc, text);
    }
    const body = std.mem.trimStart(u8, text[prefix_end..], " ");
    const line = try alloc.print("{s}● {s}", .{ text[0..prefix_end], body });
    defer alloc.free(line);
    return lifecycleLine(alloc, line);
}

const LifecycleMarker = struct {
    style: []const u8,
    glyph: []const u8,
};

fn lifecycleMarker(kind: types.ToolOutcomeKind) LifecycleMarker {
    return switch (kind) {
        .completed => .{ .style = ui_render.system_notice_text_style, .glyph = "●" },
        .failed => .{ .style = ui_render.red_style, .glyph = "●" },
        .denied => .{ .style = ui_render.red_style, .glyph = "⊘" },
        .cancelled => .{ .style = ui_render.warning_style, .glyph = "▪" },
        .deferred => .{ .style = ui_render.warning_style, .glyph = "↻" },
    };
}

fn leadingSgrPrefixEnd(text: []const u8) usize {
    var index: usize = 0;
    while (index + 2 <= text.len and text[index] == 0x1b and text[index + 1] == '[') {
        var end = index + 2;
        while (end < text.len and (text[end] < 0x40 or text[end] > 0x7e)) : (end += 1) {}
        if (end == text.len or text[end] != 'm') break;
        index = end + 1;
    }
    return index;
}

fn lifecycleTerminalLine(
    alloc: Allocator,
    kind: types.ToolOutcomeKind,
    summary: []const u8,
) ![]u8 {
    return lifecycleTerminalLineAsking(alloc, kind, summary, kind == .cancelled);
}

/// `lifecycleTerminalLine`, with the cancel's follow-up question only when
/// `asks`. The caller owns the returned line.
fn lifecycleTerminalLineAsking(
    alloc: Allocator,
    kind: types.ToolOutcomeKind,
    summary: []const u8,
    asks: bool,
) ![]u8 {
    const marker = lifecycleMarker(kind);
    const prefix_end = leadingSgrPrefixEnd(summary);
    const has_marker = std.mem.startsWith(u8, summary[prefix_end..], "●");
    const cancelled = kind == .cancelled;
    const text_style = if (cancelled) ui_render.hint_style else "";
    const text_reset = if (cancelled) ui_render.reset_style else "";
    const follow_up = if (asks) " · What can fx do differently?" else "";
    const normalized = if (has_marker)
        try alloc.print(
            "{s}{s}{s}{s}{s}{s}{s}{s}",
            .{
                marker.style,
                marker.glyph,
                ui_render.reset_style,
                summary[0..prefix_end],
                text_style,
                summary[prefix_end + "●".len ..],
                text_reset,
                follow_up,
            },
        )
    else
        try alloc.print(
            "{s}{s}{s} {s}{s}{s}{s}",
            .{
                marker.style,
                marker.glyph,
                ui_render.reset_style,
                text_style,
                summary,
                text_reset,
                follow_up,
            },
        );
    defer alloc.free(normalized);
    return lifecycleLine(alloc, normalized);
}

/// Whether a turn's "Cancelled" line asks what fx can do differently.
pub const CancelQuestion = types.CancelQuestion;

/// The turn's "Cancelled" line, as a resume shows it. The caller owns the
/// returned line.
pub fn formatHistoricalTurnCancellation(alloc: Allocator, question: CancelQuestion) ![]u8 {
    return lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", question == .ask);
}

/// Pure formatter shared by live lifecycle presentation and detached resume
/// projection. The caller owns the returned line.
pub fn formatHistoricalToolStatusLine(
    alloc: Allocator,
    kind: types.ToolOutcomeKind,
    summary: []const u8,
) ![]u8 {
    return lifecycleTerminalLine(alloc, kind, summary);
}

fn lifecycleFallbackLine(
    alloc: Allocator,
    outcome: types.TurnPresentationOutcome,
    was_provisional: bool,
) ![]u8 {
    return switch (outcome) {
        .completed => lifecycleLine(alloc, if (was_provisional)
            "● Tool was not executed"
        else
            "● Tool completion was not reported"),
        .interrupted => lifecycleTerminalLine(alloc, .cancelled, "Tool cancelled"),
        .failed => lifecycleTerminalLine(alloc, .failed, "Tool failed"),
        .paused => lifecycleLine(alloc, "● Tool state preserved for recovery"),
    };
}

/// What a late end gives a row that keeps its cancelled end: only the
/// stored output that Ctrl+O opens. Every other part of the end, such as
/// its notice, exit status, or what it started or reopened, would change
/// what the row shows. Its images are such a part: a row that shows a
/// cancelled end shows none.
fn storedOutputOnly(memory: ?types.ToolResultMemory) ?types.ToolResultMemory {
    const value = memory orelse return null;
    return .{
        .output_handle = value.output_handle,
        .command_output_replay = value.command_output_replay,
    };
}

fn lifecycleFallbackDisposition(
    outcome: types.TurnPresentationOutcome,
    was_provisional: bool,
) ?transcript_blocks.ToolFallbackDisposition {
    if (outcome != .completed) return null;
    return if (was_provisional) .not_executed else .completion_unreported;
}

fn traceLifecycleFailure(
    event_kind: []const u8,
    turn_id: u64,
    err: anyerror,
) void {
    debug_trace.logf(
        "ui_activity",
        "lifecycle transaction failed kind={s} turn_id={d} err={s}",
        .{ event_kind, turn_id, @errorName(err) },
    );
}

test "formatTurnSummaryLine renders total duration and tokens" {
    var buf: [128]u8 = undefined;
    const line = formatTurnSummaryLine(&buf, .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    });
    try std.testing.expectEqualStrings("  2m 10s (↑10k ↓5k)", line);
}

test "formatTurnSummaryLine renders only total duration without token estimate" {
    var buf: [128]u8 = undefined;
    const line = formatTurnSummaryLine(&buf, .{
        .thinking_duration_ms = 3_000,
        .turn_duration_ms = 3_600_000,
    });
    try std.testing.expectEqualStrings("  1h 00m", line);
}

test "appendTurnSummaryEntry stores classified dim transcript row" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendTurnSummaryEntry(alloc, .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    });

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqual(RawEntryClass.turn_summary, runtime.notebook.entries.items[0].raw_bytes.class);
    try std.testing.expect(std.mem.find(u8, runtime.notebook.entries.items[0].raw_bytes.bytes, "  2m 10s (↑10k ↓5k)") != null);

    const rendered = try renderEntriesToBytes(alloc, runtime.notebook.entries.items, runtime.layout.cols, .{});
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.dim_style ++ "  2m 10s (↑10k ↓5k)\x1b[0m\n", rendered);
}

test "appendTurnSummaryEntry leaves terminal route status visible" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    runtime.notebook.worker_status.set_route_recovery(.{ .kind = .content_filter });
    _ = try runtime.appendTurnSummaryEntry(alloc, .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    });

    switch (runtime.activityProjection()) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings("⚠ blocked · content filter", thinking.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
    try std.testing.expect(std.mem.find(u8, runtime.notebook.entries.items[0].raw_bytes.bytes, "  2m 10s (↑10k ↓5k)") != null);
}

test "full transcript projection opens without folded command output" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    try std.testing.expect(try runtime.setTranscriptPresentationDepth(alloc, .full));
    try std.testing.expect(runtime.fullTranscriptActive());
}

test "closing the full transcript resets bounded paging to the tail" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    try std.testing.expect(try runtime.setTranscriptPresentationDepth(alloc, .full));
    runtime.full_transcript_page_anchor = .{ .entry_index = 17 };

    try std.testing.expect(try runtime.setTranscriptPresentationDepth(alloc, .inline_mode));
    try std.testing.expect(std.meta.eql(
        @as(full_transcript_page.Anchor, .tail),
        runtime.full_transcript_page_anchor,
    ));
}

test "live command keeps the full transcript stable until completion" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .full_transcript = .{ .depth = .full },
        .full_transcript_installed_page = .{
            .source = .{
                .request = .{
                    .content_revision = 40,
                    .cols = 80,
                    .anchor = .tail,
                },
                .range = .{ .start = 0, .end = 0 },
            },
            .projection = .{ .styles = .{} },
        },
        .notebook = .{ .full_transcript_content_revision = 40, .command_output_display = .{ .open_command_block = 0 } },
    };
    defer runtime.deinit(alloc);

    for (0..32) |_| {
        runtime.markTranscriptContentDirty();
        try std.testing.expect(!runtime.render_requests.hasReason(.transcript));
    }
    runtime.notebook.command_output_display.open_command_block = null;
    runtime.markTranscriptContentDirty();
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));

    runtime.notebook.command_output_display.open_command_block = 0;
    runtime.full_transcript_open_request = runtime.desiredFullTranscriptPageRequest();
    try runtime.prewarmFullTranscriptPage(null, null);
    try std.testing.expect(runtime.full_transcript_page_load.busy());
}

test "installed full transcript stays stable only while its command is active" {
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .full_transcript_installed_page = .{
            .source = .{
                .request = .{
                    .content_revision = 40,
                    .cols = 80,
                    .anchor = .tail,
                },
                .range = .{ .start = 0, .end = 0 },
            },
            .projection = .{ .styles = .{} },
        },
        .notebook = .{ .full_transcript_content_revision = 41 },
    };
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expect(runtime.installedFullTranscriptPageProjection() == null);
    runtime.full_transcript_prepared_page_visible = true;
    try std.testing.expect(runtime.installedFullTranscriptPageProjection() != null);
    runtime.full_transcript_prepared_page_visible = false;
    runtime.notebook.command_output_display.open_command_block = 0;
    try std.testing.expect(runtime.installedFullTranscriptPageProjection() != null);
    runtime.notebook.full_transcript_content_revision = 48;
    try std.testing.expect(runtime.installedFullTranscriptPageProjection() != null);
    runtime.notebook.command_output_display.open_command_block = null;
    try std.testing.expect(runtime.installedFullTranscriptPageProjection() == null);
}

test "active full transcript keeps its installed page while replacement loads" {
    const alloc = std.testing.allocator;
    const page_alloc = std.heap.c_allocator;
    const prepared_source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
        page_alloc,
        try page_alloc.dupe(u8, "installed page\n"),
        80,
        null,
    );
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .full_transcript = .{ .depth = .full },
        .full_transcript_installed_page = .{
            .source = .{
                .request = .{
                    .content_revision = 40,
                    .cols = 80,
                    .anchor = .tail,
                },
                .range = .{ .start = 0, .end = 0 },
            },
            .projection = .{ .styles = .{} },
            .prepared_window = .{
                .source = prepared_source,
                .start_row = 0,
            },
        },
        .notebook = .{ .full_transcript_content_revision = 41 },
    };
    defer runtime.deinit(alloc);
    const installed = &runtime.full_transcript_installed_page.?.projection;
    const visible = try runtime.preparedFullTranscriptPageProjectionInterruptible(
        null,
        null,
        null,
    );
    try std.testing.expect(visible == installed);
    try std.testing.expect(runtime.full_transcript_page_load.busy());
}

test "active full transcript defers repaint while width replacement loads" {
    const alloc = std.testing.allocator;
    const page_alloc = std.heap.c_allocator;
    const prepared_source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
        page_alloc,
        try page_alloc.dupe(u8, "installed page\n"),
        80,
        null,
    );
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 100,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .full_transcript = .{ .depth = .full },
        .full_transcript_installed_page = .{
            .source = .{
                .request = .{
                    .content_revision = 40,
                    .cols = 80,
                    .anchor = .tail,
                },
                .range = .{ .start = 0, .end = 0 },
            },
            .projection = .{ .styles = .{} },
            .prepared_window = .{
                .source = prepared_source,
                .start_row = 0,
            },
        },
        .notebook = .{ .full_transcript_content_revision = 41 },
    };
    defer runtime.deinit(alloc);
    try std.testing.expectError(
        error.InputPending,
        runtime.preparedFullTranscriptPageProjectionInterruptible(
            null,
            null,
            null,
        ),
    );
    try std.testing.expect(runtime.full_transcript_page_load.busy());
}

test "cross-page replacement preserves its pending boundary until adoption" {
    const alloc = std.testing.allocator;
    const page_alloc = std.heap.c_allocator;
    const Case = struct {
        installed_anchor: full_transcript_page.Anchor,
        boundary_index: usize,
    };
    const cases = [_]Case{
        .{ .installed_anchor = .tail, .boundary_index = 743 },
        .{ .installed_anchor = .{ .entry_index = 743 }, .boundary_index = 871 },
    };

    for (cases) |case| {
        var runtime = TranscriptRuntime{
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
                .divider_bottom_row = 23,
                .hint_row = 24,
            },
            .owned_top_row = 1,
            .full_transcript = .{ .depth = .full, .follow_tail = false },
        };
        defer runtime.deinit(alloc);
        for (0..1_000) |_| {
            _ = try runtime.appendRawTranscriptEntryClassified(
                alloc,
                "row\n",
                .unknown_raw,
            );
        }

        const installed_request = full_transcript_page.Request{
            .content_revision = runtime.notebook.full_transcript_content_revision,
            .cols = runtime.layout.cols,
            .anchor = case.installed_anchor,
        };
        runtime.full_transcript_installed_page = .{
            .source = .{
                .request = installed_request,
                .range = full_transcript_page.sourceRange(
                    installed_request,
                    runtime.notebook.entries.items.len,
                ),
            },
            .projection = .{ .styles = .{} },
            .prepared_window = .{
                .source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
                    page_alloc,
                    try page_alloc.dupe(u8, "installed page\n"),
                    runtime.layout.cols,
                    null,
                ),
                .start_row = 0,
            },
        };
        runtime.full_transcript_page_anchor = .{ .entry_index = case.boundary_index };
        runtime.full_transcript = runtime.full_transcript.select_page_boundary(
            runtime.notebook.entries.items[case.boundary_index].id(),
        );
        const before = runtime.full_transcript.snapshot();

        try std.testing.expectError(
            error.InputPending,
            runtime.preparedFullTranscriptPageProjectionInterruptible(
                null,
                null,
                null,
            ),
        );
        try std.testing.expectEqualDeep(before, runtime.full_transcript.snapshot());
        try std.testing.expect(runtime.full_transcript_page_load.busy());
    }
}

test "restored full transcript opens without replacing its exact offset" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 60,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .full_transcript = .{
            .depth = .full,
            .scroll_rows = 47,
            .follow_tail = false,
        },
    };
    defer runtime.deinit(alloc);

    runtime.deferRestoredFullTranscriptOpen();
    try std.testing.expectEqual(
        transcript_presentation.Depth.inline_mode,
        runtime.full_transcript.depth,
    );
    try std.testing.expect(try runtime.setTranscriptPresentationDepth(alloc, .full));
    const selected = runtime.full_transcript.select_visual_offset(100, 8, &.{});
    try std.testing.expectEqual(@as(u32, 47), selected.offset);
}

test "full transcript viewport snapshot restores reading position" {
    var source = TranscriptRuntime{
        .full_transcript = .{
            .depth = .full,
            .scroll_rows = 37,
            .follow_tail = false,
            .anchor_entry_id = 19,
            .anchor_pending = true,
        },
        .full_transcript_page_anchor = .{ .entry_index = 17 },
    };
    defer source.deinit(std.testing.allocator);
    const snapshot = source.snapshotFullTranscriptViewport();

    var restored = TranscriptRuntime{};
    defer restored.deinit(std.testing.allocator);
    restored.restoreFullTranscriptViewport(snapshot);

    try std.testing.expect(std.meta.eql(
        snapshot,
        restored.snapshotFullTranscriptViewport(),
    ));
    try std.testing.expect(std.meta.eql(
        source.full_transcript_page_anchor,
        restored.full_transcript_page_anchor,
    ));
}

test "full transcript page snapshot retains active command records" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "│ compact output\n",
        .command_output,
    );
    var block = CommandOutputBlock{
        .entry_id = entry_id,
        .total_lines = 1,
        .retained_text_bytes = "ACTIVE_SNAPSHOT_RECORD\n".len,
    };
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "ACTIVE_SNAPSHOT_RECORD\n"),
        .entry_id = entry_id,
        .terminated = true,
    });
    try block.source_entry_ids.append(alloc, entry_id);
    try runtime.notebook.command_output_blocks.append(alloc, block);

    var source = try runtime.snapshotFullTranscriptPage(.{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = 80,
        .anchor = .tail,
    }, null, null);
    defer source.deinit(std.heap.c_allocator);

    try std.testing.expectEqual(@as(usize, 1), source.command_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), source.command_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings(
        "ACTIVE_SNAPSHOT_RECORD\n",
        source.command_blocks.items[0].lines.items[0].text,
    );
}

test "full transcript prewarm rejects an oversized main-thread snapshot" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const oversized = try alloc.alloc(
        u8,
        full_transcript_snapshot_clone_max_bytes + 1,
    );
    @memset(oversized, 'x');
    _ = try runtime.appendRawBytesEntryClassified(
        alloc,
        oversized,
        .unknown_raw,
    );

    try runtime.prewarmFullTranscriptPage(null, null);
    try std.testing.expect(!runtime.full_transcript_page_load.busy());
    try std.testing.expect(runtime.full_transcript_failed_request != null);
    try std.testing.expect(!runtime.requestFullTranscriptOpen());
    try std.testing.expect(runtime.takeFullTranscriptPreparationFailure());
    try std.testing.expect(!runtime.fullTranscriptPreparedForOpen());
}

test "full transcript page navigation preserves tail intent while the page loads" {
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 12,
            .cols = 60,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        },
        .full_transcript = .{ .depth = .full },
    };
    const task = try std.heap.c_allocator.create(full_transcript_worker.Task);
    task.* = .{ .source = .{
        .request = .{
            .content_revision = 0,
            .cols = 60,
            .anchor = .tail,
        },
        .range = .{ .start = 0, .end = 0 },
        .styles = .{},
    } };
    runtime.full_transcript_page_load.task = task;
    defer runtime.deinit(std.testing.allocator);

    runtime.scrollFullTranscript(.up, .page);

    try std.testing.expect(runtime.full_transcript.follow_tail);
    try std.testing.expectEqual(@as(u32, 0), runtime.full_transcript.scroll_rows);
}

test "stopping background loads joins a full transcript load still running" {
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(12) };
    runtime.layout.cols = 60;
    defer runtime.deinit(std.testing.allocator);
    try runtime.full_transcript_page_load.schedule(.{
        .request = .{
            .content_revision = 0,
            .cols = 60,
            .anchor = .tail,
        },
        .range = .{ .start = 0, .end = 0 },
        .styles = .{},
    });
    try std.testing.expect(runtime.full_transcript_page_load.busy());

    runtime.stopBackgroundLoads();
    try std.testing.expect(!runtime.full_transcript_page_load.busy());
    try std.testing.expect(!runtime.full_transcript_window_load.busy());
    // The later teardown finds nothing left to join.
    runtime.stopBackgroundLoads();
}

test "cancelled full transcript page completion is never installed" {
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(12) };
    runtime.layout.cols = 60;
    defer runtime.deinit(std.testing.allocator);

    const task = try std.heap.c_allocator.create(full_transcript_worker.Task);
    task.* = .{
        .source = .{
            .request = .{
                .content_revision = 0,
                .cols = 60,
                .anchor = .tail,
            },
            .range = .{ .start = 0, .end = 0 },
            .styles = .{},
        },
        .projection = .{ .styles = .{} },
    };
    task.cancel_requested.store(true, .release);
    task.done.store(true, .release);
    runtime.full_transcript_page_load.task = task;

    try std.testing.expect(!try runtime.pollFullTranscriptPageLoad());
    try std.testing.expect(runtime.full_transcript_installed_page == null);
}

test "full transcript page boundaries preserve monotonic navigation" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .full_transcript = .{ .depth = .full, .follow_tail = false },
    };
    defer runtime.deinit(alloc);

    for (0..1_000) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(
            alloc,
            "row\n",
            .unknown_raw,
        );
    }

    const PageWindow = struct {
        fn install(
            current: *TranscriptRuntime,
            request: full_transcript_page.Request,
        ) !*InstalledFullTranscriptPage {
            const range = full_transcript_page.sourceRange(
                request,
                current.notebook.entries.items.len,
            );
            if (current.full_transcript_installed_page == null) {
                current.full_transcript_installed_page = .{
                    .source = .{
                        .request = request,
                        .range = range,
                    },
                    .projection = .{ .styles = .{} },
                };
            }
            const page = &current.full_transcript_installed_page.?;
            page.source.request = request;
            page.source.range = range;
            page.projection.measured_item_rows.clearRetainingCapacity();
            for (range.start..range.end) |entry_index| {
                try page.projection.measured_item_rows.append(std.heap.c_allocator, .{
                    .entry_id = current.notebook.entries.items[entry_index].id(),
                    .row = @intCast(entry_index - range.start),
                });
            }
            page.projection.measured_total_rows = @intCast(range.len());
            return page;
        }
    };

    const tail_request = full_transcript_page.Request{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = runtime.layout.cols,
        .anchor = .tail,
    };
    var installed = try PageWindow.install(&runtime, tail_request);
    const tail_start = installed.source.range.start;

    runtime.scrollFullTranscript(.up, .page);
    const older_anchor = switch (runtime.full_transcript_page_anchor) {
        .entry_index => |index| index,
        .tail, .archive => return error.TestExpectedOlderPage,
    };
    try std.testing.expectEqual(@as(usize, 743), older_anchor);
    try std.testing.expect(runtime.full_transcript.bookmark_pending);
    try std.testing.expectEqual(
        @as(?u32, runtime.notebook.entries.items[older_anchor].id()),
        runtime.full_transcript.bookmark_entry_id,
    );

    var older_request = tail_request;
    older_request.anchor = .{ .entry_index = older_anchor };
    installed = try PageWindow.install(&runtime, older_request);
    var selected = runtime.full_transcript.select_visual_offset(
        installed.projection.measured_total_rows,
        20,
        installed.projection.measured_item_rows.items,
    );
    runtime.full_transcript = selected.state;
    const after_page_up = installed.source.range.start + @as(usize, @intCast(selected.offset));
    // The view ends on the anchor, right above where the page before started.
    try std.testing.expectEqual(@as(usize, 743 + 1 - 20), after_page_up);
    try std.testing.expectEqual(tail_start, after_page_up + 20);

    const max_offset = installed.projection.measured_total_rows - 20;
    runtime.full_transcript.scroll_rows = max_offset;
    runtime.full_transcript.follow_tail = true;
    const before_page_down = installed.source.range.start + @as(usize, max_offset);
    runtime.scrollFullTranscript(.down, .page);
    const newer_anchor = switch (runtime.full_transcript_page_anchor) {
        .entry_index => |index| index,
        .tail, .archive => return error.TestExpectedNewerPage,
    };
    try std.testing.expectEqual(@as(usize, 871), newer_anchor);
    try std.testing.expect(runtime.full_transcript.bookmark_pending);
    try std.testing.expectEqual(
        @as(?u32, runtime.notebook.entries.items[newer_anchor].id()),
        runtime.full_transcript.bookmark_entry_id,
    );

    var newer_request = older_request;
    newer_request.anchor = .{ .entry_index = newer_anchor };
    installed = try PageWindow.install(&runtime, newer_request);
    selected = runtime.full_transcript.select_visual_offset(
        installed.projection.measured_total_rows,
        20,
        installed.projection.measured_item_rows.items,
    );
    const after_page_down = installed.source.range.start + @as(usize, @intCast(selected.offset));
    try std.testing.expectEqual(@as(usize, 871), after_page_down);
    try std.testing.expect(after_page_down > before_page_down);
}

test "page down on tail full transcript keeps following tail when entries grow before rebuild" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .full_transcript = .{ .depth = .full, .follow_tail = true },
    };
    defer runtime.deinit(alloc);

    for (0..5) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row\n", .unknown_raw);
    }

    const visible_rows = runtime.fullTranscriptPageBottom();
    const initial_rows: u32 = 40;
    const initial_max = initial_rows - visible_rows;
    const installPage = struct {
        fn call(
            current: *TranscriptRuntime,
            range: full_transcript_page.SourceRange,
            total_rows: u32,
        ) !void {
            const request = full_transcript_page.Request{
                .content_revision = current.notebook.full_transcript_content_revision,
                .cols = current.layout.cols,
                .anchor = current.full_transcript_page_anchor,
            };
            if (current.full_transcript_installed_page == null) {
                current.full_transcript_installed_page = .{
                    .source = .{ .request = request, .range = range },
                    .projection = .{ .styles = .{} },
                };
            }
            const page = &current.full_transcript_installed_page.?;
            page.source.request = request;
            page.source.range = range;
            page.projection.measured_item_rows.clearRetainingCapacity();
            const rows_per_entry = total_rows / @as(u32, @intCast(range.len()));
            for (range.start..range.end) |entry_index| {
                try page.projection.measured_item_rows.append(std.heap.c_allocator, .{
                    .entry_id = current.notebook.entries.items[entry_index].id(),
                    .row = @as(u32, @intCast(entry_index - range.start)) * rows_per_entry,
                });
            }
            page.projection.measured_total_rows = total_rows;
        }
    }.call;

    try installPage(&runtime, .{ .start = 0, .end = 5 }, initial_rows);
    runtime.full_transcript.scroll_rows = initial_max;

    // Pacer appends entries while the older .tail snapshot (0..5) is still installed.
    for (0..2) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row\n", .unknown_raw);
    }

    for (0..5) |_| {
        runtime.scrollFullTranscript(.down, .page);
    }

    try std.testing.expect(runtime.full_transcript_page_anchor == .tail);
    try std.testing.expect(runtime.full_transcript.follow_tail);
    try std.testing.expect(!runtime.full_transcript.bookmark_pending);

    // A rebuild completing right after PageDown from below the bottom must also
    // keep follow_tail instead of pinning a reading-position bookmark to the old page.
    runtime.full_transcript.scroll_rows = initial_max -| 5;
    runtime.full_transcript.follow_tail = false;
    runtime.scrollFullTranscript(.down, .page);
    try std.testing.expect(runtime.full_transcript.follow_tail);

    runtime.full_transcript = runtime.presentationForRebuiltPage();
    try installPage(&runtime, .{ .start = 0, .end = 7 }, 80);
    const installed = &runtime.full_transcript_installed_page.?;
    const selected = runtime.full_transcript.select_visual_offset(
        installed.projection.measured_total_rows,
        visible_rows,
        installed.projection.measured_item_rows.items,
    );
    try std.testing.expect(selected.state.follow_tail);
    try std.testing.expectEqual(@as(u32, 80 - visible_rows), selected.offset);
}

test "rebuilt full transcript page keeps the entry the viewer was reading" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = testLayoutWithRows(24),
        .full_transcript = .{ .depth = .full, .follow_tail = false, .scroll_rows = 30 },
    };
    defer runtime.deinit(alloc);
    for (0..60) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row\n", .unknown_raw);
    }

    // The first entry stands in for a running command's wrapped header: it
    // takes 2 rows on the installed page and 6 once the page is rebuilt.
    const Rows = struct {
        fn measure(
            current: *const TranscriptRuntime,
            first_entry_rows: u32,
        ) ![]transcript_presentation.ItemRow {
            const rows = try std.heap.c_allocator.alloc(
                transcript_presentation.ItemRow,
                current.notebook.entries.items.len,
            );
            for (current.notebook.entries.items, 0..) |entry, index| {
                const offset: u32 = @intCast(index);
                rows[index] = .{
                    .entry_id = entry.id(),
                    .row = if (index == 0) 0 else offset + first_entry_rows - 1,
                };
            }
            return rows;
        }
    };

    const installed_request = full_transcript_page.Request{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = runtime.layout.cols,
        .anchor = .tail,
    };
    const range = full_transcript_page.sourceRange(installed_request, runtime.notebook.entries.items.len);
    runtime.full_transcript_installed_page = .{
        .source = .{ .request = installed_request, .range = range },
        .projection = .{ .styles = .{} },
        .measured_total_rows = 61,
        .measured_item_rows = try Rows.measure(&runtime, 2),
        .measurement_snapshot_ready = true,
    };
    // A paint records the entry at row 30, then the reader scrolls up three
    // rows before the rebuilt page arrives: entry index 26 is at the top.
    const installed = &runtime.full_transcript_installed_page.?;
    runtime.full_transcript = runtime.full_transcript.select_visual_offset(
        installed.measured_total_rows,
        20,
        installed.measured_item_rows,
    ).state;
    runtime.full_transcript = runtime.full_transcript.scroll(.up, 3);

    runtime.notebook.full_transcript_content_revision += 1;
    const rebuilt_request = full_transcript_page.Request{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = runtime.layout.cols,
        .anchor = .tail,
    };
    const rebuilt_rows = try Rows.measure(&runtime, 6);
    defer std.heap.c_allocator.free(rebuilt_rows);
    const expected_offset: u32 = 26 + 5;

    // The worker positions the rebuilt page from the snapshot it receives.
    var snapshot = try runtime.snapshotFullTranscriptPage(rebuilt_request, null, null);
    defer snapshot.deinit(std.heap.c_allocator);
    try std.testing.expectEqual(
        expected_offset,
        snapshot.presentation.select_visual_offset(65, 20, rebuilt_rows).offset,
    );

    const task = try std.heap.c_allocator.create(full_transcript_worker.Task);
    task.* = .{
        .source = .{ .request = rebuilt_request, .range = range, .styles = .{} },
        .projection = .{ .styles = .{}, .measured_total_rows = 65 },
        .prepared_window = .{
            .source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
                std.heap.c_allocator,
                try std.heap.c_allocator.dupe(u8, "rebuilt page\n"),
                runtime.layout.cols,
                null,
            ),
            .start_row = 0,
        },
    };
    try task.projection.?.measured_item_rows.appendSlice(std.heap.c_allocator, rebuilt_rows);
    task.done.store(true, .release);
    runtime.full_transcript_page_load.task = task;

    try std.testing.expect(try runtime.pollFullTranscriptPageLoad());
    const rebuilt = &runtime.full_transcript_installed_page.?;
    try std.testing.expectEqual(rebuilt_request.content_revision, rebuilt.source.request.content_revision);
    try std.testing.expectEqual(
        expected_offset,
        runtime.full_transcript.select_visual_offset(
            rebuilt.measured_total_rows,
            20,
            rebuilt.measured_item_rows,
        ).offset,
    );
}

test "a full transcript page prepared while the transcript is closed needs no frame" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(24) };
    defer runtime.deinit(alloc);
    for (0..3) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row\n", .unknown_raw);
    }

    const request = runtime.desiredFullTranscriptPageRequest();
    const task = try std.heap.c_allocator.create(full_transcript_worker.Task);
    task.* = .{
        .source = .{
            .request = request,
            .range = full_transcript_page.sourceRange(request, runtime.notebook.entries.items.len),
            .styles = .{},
        },
        .projection = .{ .styles = .{}, .measured_total_rows = 3 },
        .prepared_window = .{
            .source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
                std.heap.c_allocator,
                try std.heap.c_allocator.dupe(u8, "row\nrow\nrow\n"),
                runtime.layout.cols,
                null,
            ),
            .start_row = 0,
        },
    };
    task.done.store(true, .release);
    runtime.full_transcript_page_load.task = task;

    // The page is kept for the next Ctrl+O, but nothing on screen changed.
    try std.testing.expect(!try runtime.pollFullTranscriptPageLoad());
    try std.testing.expect(runtime.fullTranscriptPreparedForOpen());
}

// FXC-4420: a resize while Ctrl+O waited for its page kept the open on the
// old width. A page of that width is not the screen's, so it was dropped and
// built again at the same width, and Ctrl+O never opened.
test "a Ctrl+O open that waits for its page follows a resize and opens at the new width" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(24) };
    defer runtime.deinit(alloc);
    for (0..3) |_| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row\n", .unknown_raw);
    }
    try std.testing.expect(!runtime.requestFullTranscriptOpen());
    const old_width = runtime.desiredFullTranscriptPageRequest();

    // The page for the old width finishes after the resize.
    const task = try std.heap.c_allocator.create(full_transcript_worker.Task);
    task.* = .{
        .source = .{
            .request = old_width,
            .range = full_transcript_page.sourceRange(old_width, runtime.notebook.entries.items.len),
            .styles = .{},
        },
        .projection = .{ .styles = .{}, .measured_total_rows = 3 },
        .prepared_window = .{
            .source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
                std.heap.c_allocator,
                try std.heap.c_allocator.dupe(u8, "row\nrow\nrow\n"),
                old_width.cols,
                null,
            ),
            .start_row = 0,
        },
    };
    task.done.store(true, .release);
    runtime.full_transcript_page_load.task = task;
    runtime.layout.cols = 6;
    _ = try runtime.pollFullTranscriptPageLoad();
    try std.testing.expect(!runtime.takeReadyFullTranscriptOpen());

    // The next page is the screen's at its new width, and it opens Ctrl+O.
    try runtime.prewarmFullTranscriptPage(null, null);
    const next = runtime.full_transcript_page_load.task orelse return error.TestExpectedPageBuild;
    try std.testing.expectEqual(@as(u16, 6), next.source.request.cols);
    if (next.future) |*future| {
        future.await(io_mod.getIo());
        next.future = null;
    }
    _ = try runtime.pollFullTranscriptPageLoad();
    try std.testing.expect(runtime.takeReadyFullTranscriptOpen());
}

test "opening the full transcript leaves compact command projection unchanged" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "first\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "second\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);
    var compact_before = try runtime.prepareTranscriptSource(alloc, null);
    defer compact_before.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), compact_before.bytes.len);

    _ = try runtime.setTranscriptPresentationDepth(alloc, .full);
    var compact_after = try runtime.prepareTranscriptSource(alloc, null);
    defer compact_after.deinit(alloc);
    try std.testing.expectEqualStrings(compact_before.bytes, compact_after.bytes);
}

test "full transcript staging paints its selected wheel viewport without reselection" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .full_transcript = .{
            .depth = .full,
            .scroll_rows = 3,
            .follow_tail = false,
        },
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-0\nrow-1\nrow-2\nrow-3\nrow-4\nrow-5\nrow-6\nrow-7\n",
        .unknown_raw,
    );
    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    var metrics: Metrics = .{};
    var staged = try runtime.prepareFullTranscriptSurfacePaint(
        alloc,
        &metrics,
        &projection,
        null,
        .{ .top = 1, .bottom = 4 },
    );
    defer staged.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 3), runtime.full_transcript.scroll_rows);
    try std.testing.expect(!runtime.full_transcript.follow_tail);
    try std.testing.expectEqual(@as(usize, 0), staged.prepared.selection.start_line);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-3") != null);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-0") == null);
}

test "installed full transcript paints from the worker indexed source" {
    const alloc = std.testing.allocator;
    const page_alloc = std.heap.c_allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .full_transcript = .{
            .depth = .full,
            .scroll_rows = 3,
            .follow_tail = false,
        },
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\nrow-0\nrow-1\nrow-2\nrow-3\nrow-4\nrow-5\nrow-6\nrow-7\n",
        .unknown_raw,
    );
    var projection = try runtime.buildFullTranscriptProjection(page_alloc, null);
    const bytes = try full_transcript_screen.renderProjectionViewportSourceBoundedInterruptible(
        page_alloc,
        &projection,
        null,
        runtime.layout.cols,
        256,
        0,
        2 * 1024 * 1024,
        null,
    );
    const prepared_source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(
        page_alloc,
        bytes,
        runtime.layout.cols,
        null,
    );
    runtime.full_transcript_installed_page = .{
        .source = .{
            .request = runtime.desiredFullTranscriptPageRequest(),
            .range = .{ .start = 0, .end = runtime.notebook.entries.items.len },
        },
        .projection = projection,
        .prepared_window = .{
            .source = prepared_source,
            .start_row = 0,
        },
    };
    const installed = &runtime.full_transcript_installed_page.?;
    var metrics: Metrics = .{};
    var staged = try runtime.prepareFullTranscriptSurfacePaint(
        alloc,
        &metrics,
        &installed.projection,
        null,
        .{ .top = 1, .bottom = 4 },
    );
    defer staged.deinit(alloc);

    try std.testing.expect(staged.owned_source == null);
    try std.testing.expect(staged.borrowed_source == &installed.prepared_window.?.source);
    try std.testing.expectEqual(@as(?u16, 4), staged.prepared.projection_visual_rows);
    try std.testing.expect(staged.prepared.selection.last_visible_row <= 4);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-0") != null);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-7") != null);
}

test "clear retains installed full transcript page until window worker terminates" {
    const alloc = std.testing.allocator;
    const page_alloc = std.heap.c_allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 8,
        .cols = 40,
        .content_bottom = 4,
        .divider_top_row = 5,
        .input_row = 6,
        .divider_bottom_row = 7,
        .hint_row = 8,
    } };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-0\nrow-1\nrow-2\nrow-3\nrow-4\n",
        .unknown_raw,
    );
    runtime.full_transcript_installed_page = .{
        .source = .{
            .request = runtime.desiredFullTranscriptPageRequest(),
            .range = .{ .start = 0, .end = runtime.notebook.entries.items.len },
        },
        .projection = try runtime.buildFullTranscriptProjection(page_alloc, null),
    };
    const page = &runtime.full_transcript_installed_page.?;
    const task = try page_alloc.create(full_transcript_worker.WindowTask);
    task.* = .{
        .request = .{
            .page_request = page.source.request,
            .target_offset = 1,
            .start_row = 0,
            .row_count = 4,
        },
        .projection = &page.projection,
        .capability = null,
    };
    runtime.full_transcript_window_load.task = task;

    runtime.clearFullTranscriptDetails(alloc);
    try std.testing.expect(runtime.full_transcript_installed_page != null);
    try std.testing.expect(task.cancel_requested.load(.acquire));

    task.done.store(true, .release);
    try std.testing.expect(!try runtime.pollFullTranscriptPageLoad());
    try std.testing.expect(runtime.full_transcript_installed_page == null);
}

test "user prompt card commit caches the same source a frame would rebuild" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "WELCOME_ROW\n", .welcome);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 40), .unknown_raw);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "  6m 25s (↑14 ↓30k)", .turn_summary);
    const revision_before = runtime.notebook.full_transcript_content_revision;

    var seeded_text = "SEEDED_PROMPT".*;
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = &seeded_text }, true, &.{});
    try std.testing.expect(runtime.notebook.full_transcript_content_revision != revision_before);
    const seeded = runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ) orelse return error.CommittedSourceNotCached;

    var rebuilt = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
    defer rebuilt.deinit(alloc);
    try rebuilt.ensureLineIndex(alloc);
    try std.testing.expect(std.mem.find(u8, rebuilt.bytes, "SEEDED_PROMPT") != null);
    // The cache shares what it keeps; where the bytes live is no content.
    var expected = rebuilt;
    expected.shared = seeded.shared;
    try std.testing.expectEqualDeep(expected, seeded.*);

    // Before the first committed frame the frame-time source keeps the
    // welcome cut, so the commit's source is not reused.
    runtime.has_committed_frame = false;
    const unframed_revision = runtime.notebook.full_transcript_content_revision;
    var unframed_text = "UNFRAMED_PROMPT".*;
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = &unframed_text }, true, &.{});
    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        false,
    ) == null);
    try std.testing.expect(runtime.notebook.full_transcript_content_revision != unframed_revision);

    // With the full transcript open the commit prepares at full depth, which
    // the next inline frame must not reuse.
    runtime.has_committed_frame = true;
    runtime.full_transcript = .{ .depth = .full };
    const full_depth_revision = runtime.notebook.full_transcript_content_revision;
    var full_depth_text = "FULL_DEPTH_PROMPT".*;
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = &full_depth_text }, true, &.{});
    try std.testing.expect(runtime.notebook.full_transcript_content_revision != full_depth_revision);
    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        true,
    ) == null);
}

test "committed transcript source is not cached while released rows are still published" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{ .cols = 40, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 },
        .has_committed_frame = true,
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
    };
    defer runtime.deinit(alloc);
    const id = try runtime.appendRawTranscriptEntryClassified(alloc, "RELEASED_ROW", .unknown_raw);
    var flow = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer flow.deinit(alloc);
    var identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &flow);
    errdefer identity.deinit(alloc);
    identity.publication_entries = try alloc.dupe(u32, &.{id});
    identity.publication_release_floor = 1;
    runtime.transcript_commit_state = .{ .recovering = .{
        .normal_buffer_recovery_pending = false,
        .flow = try alloc.dupe(u8, flow.bytes),
        .retention_identity = identity,
        .attempt_cols = 40,
        .attempt_total_visual_rows = 1,
        .materialized_visual_rows = 1,
        .materialized_flow_len = flow.bytes.len,
        .remaining_resize_reflow_rows = 0,
        .remaining_semantic_rows = 0,
        .remaining_semantic_progress_rows = 0,
        .dropped_semantic_rows = 0,
        .remaining_unplanned_scroll_rows = 0,
        .projection_rebase_pending = false,
        .tracks_semantic_progress = true,
        .history_catchup_pending = false,
        .history_behind_live_view = false,
    } };
    identity = .{};

    for ([_]bool{ true, false }) |published| {
        if (!published) {
            const retention = &runtime.transcript_commit_state.recovering.retention_identity;
            alloc.free(retention.publication_entries);
            retention.publication_entries = &.{};
        }
        const previous_revision = runtime.notebook.full_transcript_content_revision;
        runtime.notebook.full_transcript_content_revision += 1;
        const committed = try source_preparation.prepareTranscriptSource(&runtime, alloc, null);
        runtime.adoptCommittedTranscriptSource(alloc, committed, previous_revision);
        const cached = runtime.notebook.compact_transcript_source_cache.find(
            runtime.notebook.full_transcript_content_revision,
            runtime.layout.cols,
            true,
        );
        try std.testing.expectEqual(!published, cached != null);
    }
}

test "a source cached for a new content revision drops the sources of older revisions" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    runtime.layout.cols = 40;
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row-0\n", .unknown_raw);
    // The same revision at two widths: both stay, as navigation needs.
    var narrow = try runtime.cachedTranscriptSource(alloc);
    narrow.deinit(alloc);
    runtime.layout.cols = 41;
    var wide = try runtime.cachedTranscriptSource(alloc);
    wide.deinit(alloc);
    const first_revision = runtime.notebook.full_transcript_content_revision;
    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(first_revision, 40, false) != null);
    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(first_revision, 41, false) != null);

    // A content change makes them unreachable: the revision only grows, so
    // keeping them would hold a full copy of the history each.
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row-1\n", .unknown_raw);
    try std.testing.expect(runtime.notebook.full_transcript_content_revision != first_revision);
    var next = try runtime.cachedTranscriptSource(alloc);
    next.deinit(alloc);
    var held: usize = 0;
    for (runtime.notebook.compact_transcript_source_cache.entries) |entry| {
        if (entry != null) held += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), held);
}

test "compact transcript cache survives navigation and invalidates on content change" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .full_transcript = .{ .depth = .full },
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-0\nrow-1\nrow-2\nrow-3\nrow-4\n",
        .unknown_raw,
    );

    var compact = try runtime.cachedTranscriptSource(alloc);
    defer compact.deinit(alloc);
    const cached_compact = runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ).?;
    const compact_bytes = cached_compact.bytes.ptr;
    try std.testing.expect(cached_compact.hard_line_starts.len > 0);
    try std.testing.expectEqual(
        cached_compact.hard_line_starts.len,
        cached_compact.transcript_visible_lines.len,
    );
    try std.testing.expectEqual(
        cached_compact.hard_line_starts.len,
        cached_compact.transcript_line_visual_rows.len,
    );
    try std.testing.expectEqual(
        cached_compact.transcript_visible_lines.len,
        compact.transcript_visible_lines.len,
    );
    runtime.markTranscriptDirty();
    var same_compact = try runtime.cachedTranscriptSource(alloc);
    defer same_compact.deinit(alloc);
    try std.testing.expectEqual(compact_bytes, runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ).?.bytes.ptr);
    runtime.has_committed_frame = true;
    try std.testing.expectEqual(@as(?*TranscriptPreparationSource, null), runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ));
    var committed_compact = try runtime.cachedTranscriptSource(alloc);
    committed_compact.deinit(alloc);
    runtime.has_committed_frame = false;

    runtime.markTranscriptContentDirty();
    var rebuilt_compact = try runtime.cachedTranscriptSource(alloc);
    defer rebuilt_compact.deinit(alloc);
    try std.testing.expect(compact_bytes != runtime.notebook.compact_transcript_source_cache.find(
        runtime.notebook.full_transcript_content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ).?.bytes.ptr);
}

test "a frame cache hit lends the cached text and line index instead of copying them" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    runtime.layout.cols = 40;
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row-0\nrow-1\nrow-2\n", .unknown_raw);

    var first = try runtime.cachedTranscriptSource(alloc);
    defer first.deinit(alloc);
    var second = try runtime.cachedTranscriptSource(alloc);
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings(first.bytes, second.bytes);
    try std.testing.expectEqual(first.bytes.ptr, second.bytes.ptr);
    try std.testing.expectEqual(first.hard_line_starts.ptr, second.hard_line_starts.ptr);
    try std.testing.expectEqual(first.transcript_visual_row_offsets.ptr, second.transcript_visual_row_offsets.ptr);

    // A content change gives the next frame new text, and the lent copies
    // stay readable until their holders free them.
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "row-3\n", .unknown_raw);
    var third = try runtime.cachedTranscriptSource(alloc);
    defer third.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, third.bytes, "row-3") != null);
    try std.testing.expect(std.mem.find(u8, first.bytes, "row-3") == null);
}

test "cached compact transcript refreshes after streamed assistant text" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "existing transcript\n",
        .unknown_raw,
    );

    var before = try runtime.cachedTranscriptSource(alloc);
    defer before.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, before.bytes, "streamed assistant") == null);

    var metrics = Metrics{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "streamed assistant\n");
    var after = try runtime.cachedTranscriptSource(alloc);
    defer after.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, after.bytes, "streamed assistant") != null);
}

test "clearing a transcript releases compact source and installed page" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .full_transcript = .{ .depth = .full },
    };
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "old session transcript\n",
        .unknown_raw,
    );

    var compact = try runtime.cachedTranscriptSource(alloc);
    compact.deinit(alloc);
    const content_revision = runtime.notebook.full_transcript_content_revision;
    runtime.full_transcript_installed_page = .{
        .source = .{
            .request = .{
                .content_revision = content_revision,
                .cols = runtime.layout.cols,
                .anchor = .tail,
            },
            .range = .{ .start = 0, .end = 0 },
        },
        .projection = .{ .styles = .{} },
    };
    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(
        content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ) != null);
    try std.testing.expect(runtime.full_transcript_installed_page != null);

    runtime.clearTranscript(alloc);

    try std.testing.expect(runtime.notebook.compact_transcript_source_cache.find(
        content_revision,
        runtime.layout.cols,
        runtime.has_committed_frame,
    ) == null);
    try std.testing.expect(runtime.full_transcript_installed_page == null);
}

test "an installed resume flow serves frames from the cache until its entries change" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    runtime.layout.cols = 40;
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "resumed row\n", .unknown_raw);

    // The projection prepares the history once; a marker flow shows that a
    // frame reads that source instead of preparing the entries again.
    var installed = try source_preparation.prepareFullTranscriptViewportSource(
        &runtime,
        alloc,
        try alloc.dupe(u8, "installed flow\n"),
    );
    try installed.ensureLineIndex(alloc);
    runtime.adoptInstalledFlowSource(alloc, installed);
    try std.testing.expect(runtime.flow_unwritten);

    {
        var source = try runtime.cachedTranscriptSource(alloc);
        defer source.deinit(alloc);
        try std.testing.expectEqualStrings("installed flow\n", source.bytes);
        try std.testing.expect(source.hard_line_starts.len > 0);
    }

    // A hidden transcript can get entries before its first show; the next
    // frame prepares from the entries, and every row is still owed.
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "later row\n", .unknown_raw);
    var source = try runtime.cachedTranscriptSource(alloc);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "installed flow") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "later row") != null);
    try std.testing.expect(runtime.flow_unwritten);
}

test "an installed resume flow prepared at another width still owes every row" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    runtime.layout.cols = 40;
    defer runtime.deinit(alloc);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "resumed row\n", .unknown_raw);
    runtime.layout.cols = 41;
    const installed = try source_preparation.prepareFullTranscriptViewportSource(
        &runtime,
        alloc,
        try alloc.dupe(u8, "installed flow\n"),
    );
    runtime.layout.cols = 40;
    runtime.adoptInstalledFlowSource(alloc, installed);
    try std.testing.expect(runtime.flow_unwritten);

    var source = try runtime.cachedTranscriptSource(alloc);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "resumed row") != null);
    try std.testing.expectEqual(@as(u16, 40), source.cols);
}

test "full transcript staging keeps its selected viewport visible during resize recovery" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
        .full_transcript = .{
            .depth = .full,
            .scroll_rows = 3,
            .follow_tail = false,
        },
        .resize_history_row_delta = 22,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-0\nrow-1\nrow-2\nrow-3\nrow-4\nrow-5\nrow-6\nrow-7\n",
        .unknown_raw,
    );
    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    var metrics: Metrics = .{};
    var staged = try runtime.prepareFullTranscriptSurfacePaint(
        alloc,
        &metrics,
        &projection,
        null,
        .{ .top = 1, .bottom = 4 },
    );
    defer staged.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-3") != null);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-0") == null);
    try std.testing.expectEqual(@as(?i32, 22), runtime.resize_history_row_delta);
    try std.testing.expectEqual(@as(usize, 0), staged.prepared.selection.start_line);
    try std.testing.expect(staged.prepared.selection.last_visible_row >= staged.prepared.selection.top_row);
}

test "auto permission notice is retained without changing compact transcript geometry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;
    const viewport_before = runtime.viewport_top_row;

    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "system",
        .tone = .information,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expect(runtime.notebook.entries.items[0] == .semantic_notice);
    try std.testing.expectEqualStrings("system", runtime.notebook.entries.items[0].semantic_notice.topic);
    try std.testing.expectEqual(types.NoticeTone.information, runtime.notebook.entries.items[0].semantic_notice.tone);
    try std.testing.expectEqualStrings(
        "Auto agent approved this request: Running command.",
        runtime.notebook.entries.items[0].semantic_notice.body,
    );
    try std.testing.expectEqual(types.NoticeVisibility.full_only, runtime.notebook.entries.items[0].semantic_notice.visibility);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.transcript.items.len);
    try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
    try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
    try std.testing.expectEqual(viewport_before, runtime.viewport_top_row);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "● Ran printf done\n",
        .tool_status,
    );
    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "Auto agent approved") == null);
    // The group's only row is its header.
    try std.testing.expect(std.mem.find(u8, compact.bytes, "●") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "Ran printf done") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "└") == null);

    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    const full = try full_transcript_screen.renderProjectionViewportSourceInterruptible(
        alloc,
        &projection,
        null,
        runtime.layout.cols,
        20,
        0,
        null,
    );
    defer alloc.free(full);
    const notice_index = std.mem.find(u8, full, "Auto agent approved") orelse
        return error.TestExpectedAutoPermissionNotice;
    const status_index = std.mem.find(u8, full, "Ran printf done") orelse
        return error.TestExpectedToolStatus;
    try std.testing.expect(notice_index < status_index);
}

fn checkAutoPermissionNoticeAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);
    const cursor_row_before = runtime.cursor_row;
    const cursor_col_before = runtime.cursor_col;

    _ = runtime.appendSemanticNotice(alloc, .{
        .topic = "system",
        .tone = .information,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    }) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), runtime.notebook.transcript.items.len);
        try std.testing.expectEqual(cursor_row_before, runtime.cursor_row);
        try std.testing.expectEqual(cursor_col_before, runtime.cursor_col);
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    };

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.transcript.items.len);
}

test "auto permission notice write is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkAutoPermissionNoticeAllocationFailures,
        .{},
    );
}

test "full transcript opening follows the tail instead of consuming its compact anchor" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-0\nrow-1\nrow-2\n",
        .unknown_raw,
    );
    const anchor_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "anchor\n",
        .unknown_raw,
    );
    runtime.full_transcript = runtime.full_transcript.capture_anchor(anchor_id).with_depth(.full);
    _ = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "row-4\nrow-5\nrow-6\nrow-7\n",
        .unknown_raw,
    );

    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    const measurement = try full_transcript_screen.measureProjectionInterruptible(
        alloc,
        &projection,
        null,
        runtime.layout.cols,
        null,
    );
    var metrics: Metrics = .{};
    var staged = try runtime.prepareFullTranscriptSurfacePaint(
        alloc,
        &metrics,
        &projection,
        null,
        .{ .top = 1, .bottom = 4 },
    );
    defer staged.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), staged.prepared.selection.start_line);
    try std.testing.expectEqual(
        measurement.total_rows -| 4,
        runtime.full_transcript.scroll_rows,
    );
    try std.testing.expect(runtime.full_transcript.follow_tail);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-7") != null);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "anchor") == null);
    try std.testing.expect(std.mem.find(u8, staged.source().bytes, "row-0") == null);
    try std.testing.expect(!runtime.full_transcript.anchor_pending);
}

test "synchronous full transcript paint keeps pinned command line past row cap" {
    const command_replay_store = @import("../../core/session/command_replay_store.zig");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var capture_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();

    const makeReplay = struct {
        fn build(
            cap_alloc: Allocator,
            cap: *session_child_store.SessionChildCapability,
            seed: u32,
            line_count: usize,
            prefix: []const u8,
        ) !types.CommandOutputReplay {
            const capture = try command_replay_store.Capture.create(cap_alloc, seed, cap);
            for (1..line_count + 1) |idx| {
                const line = try cap_alloc.print("{s} {d:0>5}\n", .{ prefix, idx });
                capture.appendAccepted(cap_alloc, .stdout, line);
            }
            return capture.retain(cap_alloc) orelse error.TestExpectedReplay;
        }
    }.build;

    const replay1 = try makeReplay(capture_alloc, &capability, 1, 20_000, "SYNC_C1");
    defer switch (replay1) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };
    const replay2 = try makeReplay(capture_alloc, &capability, 2, 20_000, "SYNC_C2");
    defer switch (replay2) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };
    const replay3 = try makeReplay(capture_alloc, &capability, 3, 40, "SYNC_C3");
    defer switch (replay3) {
        // Cleanup only: tmp.cleanup() removes the artifact if this delete fails.
        .available => |v| capability.delete(.command_artifacts, v.handle) catch {},
        .unavailable => {},
    };

    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 14,
            .cols = 80,
            .content_bottom = 10,
            .divider_top_row = 11,
            .input_row = 12,
            .divider_bottom_row = 13,
            .hint_row = 14,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const addCompletedCommand = struct {
        fn add(
            rt: *TranscriptRuntime,
            a: Allocator,
            turn_id: u64,
            call_id: []const u8,
            summary: []const u8,
            replay: types.CommandOutputReplay,
        ) !u32 {
            const id = types.ToolLifecycleId{ .turn_id = turn_id, .call_id = call_id };
            _ = try rt.applyToolLifecycle(a, .{ .authoritative_started = .{
                .id = id,
                .reconciles_provisional_call_id = null,
                .tool_name = "shell",
                .activity_kind = .command,
                .arguments_json = "{\"command\":\"seq\"}",
            } });
            _ = try rt.applyToolLifecycle(a, .{ .terminal = .{
                .id = id,
                .outcome = .{ .kind = .completed, .summary = summary },
                .result_memory = .{ .command_output_replay = replay },
            } });
            return rt.notebook.tool_details.items[rt.notebook.tool_details.items.len - 1].entry_id;
        }
    }.add;

    _ = try addCompletedCommand(&runtime, alloc, 1, "c1", "Ran c1", replay1);
    _ = try addCompletedCommand(&runtime, alloc, 2, "c2", "Ran c2", replay2);
    const c3_entry_id = try addCompletedCommand(&runtime, alloc, 3, "c3", "Ran c3", replay3);

    runtime.full_transcript = .{
        .depth = .full,
        .bookmark_entry_id = c3_entry_id,
        .bookmark_command_line = .{
            .owner_entry_id = c3_entry_id,
            .record_ordinal = 10,
        },
        .bookmark_pending = true,
        .follow_tail = false,
    };

    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    var metrics: Metrics = .{};
    var staged = try runtime.prepareFullTranscriptSurfacePaint(
        alloc,
        &metrics,
        &projection,
        &capability,
        .{ .top = 1, .bottom = 10 },
    );
    defer staged.deinit(alloc);

    var lines = std.mem.splitScalar(u8, staged.source().bytes, '\n');
    try std.testing.expect(std.mem.find(u8, lines.first(), "SYNC_C3 00011") != null);
}

test "full transcript primary restore repairs resize debt after geometry returns" {
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    runtime.full_transcript_open_content_revision = 7;
    runtime.notebook.full_transcript_content_revision = 7;
    runtime.full_transcript_open_cols = 80;
    runtime.full_transcript_open_rows = 24;

    try std.testing.expectEqual(FullTranscriptPrimaryRestore.exact, runtime.fullTranscriptPrimaryRestore());
    runtime.terminal_reset_pending = true;
    try std.testing.expectEqual(FullTranscriptPrimaryRestore.resized, runtime.fullTranscriptPrimaryRestore());
    runtime.notebook.full_transcript_content_revision = 8;
    try std.testing.expectEqual(FullTranscriptPrimaryRestore.resized, runtime.fullTranscriptPrimaryRestore());
}

test "full transcript resized close queues primary recovery" {
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    runtime.render_requests.completeResizeGeometry(true);
    runtime.pending_resize_observation = .{
        .layout = runtime.layout,
        .apply_after_ms = 17,
        .expected_row = null,
        .result = .unavailable,
        .phase = .settle_pending,
    };
    runtime.terminal_reset_pending = true;
    runtime.resize_history_row_delta = 4;
    runtime.owned_top_row = 5;

    runtime.repaintRestoredPrimaryTranscriptAfterResize();

    try std.testing.expect(!runtime.render_requests.pending_settled_width_reflow);
    try std.testing.expectEqual(@as(?ResizeObservation, null), runtime.pending_resize_observation);
    try std.testing.expect(runtime.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, null), runtime.resize_history_row_delta);
    const invalidations = runtime.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), invalidations.len);
    try std.testing.expectEqual(@as(u16, 5), invalidations.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 24), invalidations.ranges()[0].bottom);
    try std.testing.expect(runtime.render_requests.hasReason(.external_damage));
}

test "full transcript resized restore bounds invalidation to the current terminal" {
    for ([_]u16{ 0, 25 }) |owned_top| {
        var runtime = TranscriptRuntime{ .layout = std.mem.zeroes(Layout), .owned_top_row = owned_top };
        runtime.layout.rows = 24;
        runtime.repaintRestoredPrimaryTranscriptAfterResize();
        const invalidations = runtime.render_requests.pendingInvalidations();
        try std.testing.expectEqual(@as(u8, 1), invalidations.len);
        try std.testing.expectEqual(@as(u16, 1), invalidations.ranges()[0].top);
        try std.testing.expectEqual(@as(u16, 24), invalidations.ranges()[0].bottom);
    }
    var empty = TranscriptRuntime{ .layout = std.mem.zeroes(Layout) };
    empty.repaintRestoredPrimaryTranscriptAfterResize();
    try std.testing.expect(empty.render_requests.pendingInvalidations().isEmpty());
}

test "full transcript opening waits for primary damage and remains cancellable" {
    var runtime = TranscriptRuntime{ .layout = std.mem.zeroes(Layout) };
    runtime.layout.rows = 24;
    runtime.layout.cols = 80;
    try std.testing.expect(runtime.requestFullTranscriptOpen());

    runtime.repaintRestoredPrimaryTranscriptAfterResize();
    try std.testing.expect(!runtime.requestFullTranscriptOpen());
    try std.testing.expect(runtime.full_transcript_open_request != null);
    var interrupted = (try runtime.render_requests.beginAttempt()).?;
    interrupted.restore();
    try std.testing.expect(runtime.cancelPendingFullTranscriptOpen());
    try std.testing.expect(!runtime.requestFullTranscriptOpen());

    var committed = (try runtime.render_requests.beginAttempt()).?;
    committed.commit(0, 0, false);
    try std.testing.expect(runtime.requestFullTranscriptOpen());
    try std.testing.expect(runtime.full_transcript_open_request == null);
}

test "authoritative lifecycle detail is retained by its compact status entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "read-1" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 4 },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"README.md\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read README.md" },
        .result = "# README\nfull result",
    } });

    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqual(types.ToolActivityKind.read, detail.activity_kind.?);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", detail.arguments_json.?);
    try std.testing.expectEqualStrings("# README\nfull result", detail.result.?);
    try std.testing.expectEqual(@as(u64, 1), detail.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("read-1", detail.lifecycle_id.?.call_id);
    try std.testing.expect(detail.lifecycle_id.?.call_id.ptr != id.call_id.ptr);
    try std.testing.expectEqual(
        types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 4 },
        detail.presentation_group_id.?,
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Read README.md") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "input") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "full result") == null);
}

test "paused tool turn can resume the same lifecycle identity before finalization" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 41, .call_id = "resume-tool" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = id.turn_id,
        .outcome = .paused,
    } });
    try runtime.finishLifecycleBatch(alloc);

    try std.testing.expectEqual(@as(u64, 0), runtime.finalizedToolTurnWatermark());
    try std.testing.expect(runtime.toolActivityRecord(id) == null);
    var paused_source = try runtime.prepareTranscriptSource(alloc, null);
    defer paused_source.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        paused_source.bytes,
        "Tool state preserved for recovery",
    ) != null);

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(runtime.toolActivityRecord(id) != null);
    try std.testing.expectEqual(@as(usize, 1), runtime.activeToolActivityCount());

    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{
        .turn_id = id.turn_id,
        .outcome = .completed,
    } });
    try runtime.finishLifecycleBatch(alloc);
    try std.testing.expectEqual(id.turn_id, runtime.finalizedToolTurnWatermark());
}

test "provisional lifecycle owns semantic detail before authoritative reconciliation" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "provisional-command" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = null,
        .activity_kind = .command,
    } });

    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const initial_detail = runtime.toolDetailForEntry(entry_id);
    try std.testing.expect(initial_detail != null);
    try std.testing.expectEqualStrings("tool", initial_detail.?.tool_name);
    try std.testing.expectEqual(types.ToolActivityKind.command, initial_detail.?.activity_kind.?);
    try std.testing.expectEqual(@as(u64, 7), initial_detail.?.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("provisional-command", initial_detail.?.lifecycle_id.?.call_id);
    try std.testing.expect(initial_detail.?.lifecycle_id.?.call_id.ptr != id.call_id.ptr);

    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    const updated_detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("run_command", updated_detail.tool_name);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.tool_details.items.len);
}

test "a provisional row keeps its call's arguments once they are whole, while the call waits" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "saved-search" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "read_tool_result",
        .activity_kind = .read,
    } });
    const entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try std.testing.expect(runtime.toolDetailForEntry(entry_id).?.arguments_json == null);

    const arguments_json = "{\"handle\":\"result-1111.txt\",\"query\":\"npx\"}";
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .tool_name = "read_tool_result",
        .activity_kind = .read,
        .arguments_json = arguments_json,
    } });
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings(arguments_json, detail.arguments_json.?);
    try std.testing.expect(detail.arguments_json.?.ptr != arguments_json.ptr);
    try std.testing.expect(detail.streaming);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.tool_details.items.len);
}

test "a provider's search that streamed in and ran no longer streams, whether it completed or failed, and one cancelled while it streamed still does" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    const arguments_json = "{\"query\":\"zig 0.17\",\"include_domains\":[\"github.com\"]}";
    // A provider runs its own search, so the call goes from its streamed
    // arguments to its result with no start of fx's own.
    const done = types.ToolLifecycleId{ .turn_id = 7, .call_id = "provider-search" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{ .id = done, .tool_name = "exa_search", .activity_kind = .read, .arguments_json = arguments_json } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = done, .outcome = .{ .kind = .completed, .summary = "Searched zig 0.17" }, .result = "{\"results\":[]}" } });
    try std.testing.expect(!runtime.toolDetailForEntry(runtime.toolActivityRecord(done).?.entry_id).?.streaming);

    // A search the provider ran and that failed had its whole arguments too,
    // so Ctrl+O shows them live, as after a resume.
    const failed = types.ToolLifecycleId{ .turn_id = 7, .call_id = "provider-search-failed" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{ .id = failed, .tool_name = "exa_search", .activity_kind = .read, .arguments_json = arguments_json } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = failed, .outcome = .{ .kind = .failed, .summary = "Failed zig 0.17" }, .result = "{\"error\":{\"type\":\"tool_execution_failed\",\"message\":\"rate limit\"}}" } });
    try std.testing.expect(!runtime.toolDetailForEntry(runtime.toolActivityRecord(failed).?.entry_id).?.streaming);

    const cancelled = types.ToolLifecycleId{ .turn_id = 7, .call_id = "streaming-read" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{ .id = cancelled, .tool_name = "read_tool_result", .activity_kind = .read, .arguments_json = "{\"handle\":\"result-1111.txt\"}" } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = cancelled, .outcome = .{ .kind = .cancelled, .summary = "Cancelled" } } });
    try std.testing.expect(runtime.toolDetailForEntry(runtime.toolActivityRecord(cancelled).?.entry_id).?.streaming);
}

test "nonzero command remains Ran in the current compact projection" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "exit-7" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "terminal",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"exec\",\"command\":\"false\"}",
    } });
    try std.testing.expect(runtime.toolActivityRecord(id).?.captured_command);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran false" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 7 } },
    } });

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Ran " ++ shared_theme.fx_dark.statusline_style ++ shared_theme.fx_dark.syntax.function_style ++ "false\x1b[39m") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source.bytes, "│ exit code 7"));
    try std.testing.expect(std.mem.find(u8, source.bytes, "Failed") == null);
}

test "a command process entry preserves the shown assistant tail when it commits" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "exit-7" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "terminal",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"exec\",\"command\":\"false\"}",
    } });
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("streaming") }};
    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran false" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 7 } },
    } });
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
}

test "terminal lifecycle records distinguish captured exec from durable actions" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    const exec_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "exec" };
    const start_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "start" };

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = exec_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "terminal",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"exec\",\"command\":\"printf exec\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = start_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "terminal",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"start\",\"command\":\"printf start\"}",
    } });

    try std.testing.expect(runtime.toolActivityRecord(exec_id).?.captured_command);
    try std.testing.expect(!runtime.toolActivityRecord(start_id).?.captured_command);
}

test "nonzero streamed command reuses its active output block" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 2, .call_id = "streamed-exit-7" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "terminal",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"exec\",\"command\":\"printf lines; exit 7\"}",
    } });
    const started_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try std.testing.expect(runtime.toolDetailForEntry(started_entry_id).?.isCapturedCommand());
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        .stdout,
        "line-1\nline-2\nline-3\nline-4\nline-5\nline-6\n",
        true,
    );
    try std.testing.expect(runtime.toolDetailForEntry(started_entry_id).?.isCapturedCommand());
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf lines; exit 7" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 7 } },
    } });

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        true,
    );

    const block = runtime.notebook.command_output_blocks.items[0];
    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try std.testing.expect(runtime.toolDetailForEntry(status_entry_id).?.isCapturedCommand());
    try std.testing.expectEqual(
        block.entry_id,
        runtime.toolDetailForEntry(status_entry_id).?.command_output_entry_id,
    );
    try std.testing.expect(command_output_runtime.processPresentationForBlock(&runtime, block) != null);
    var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        .{ .styles = styles },
        80,
        command_output_runtime.processPresentationForBlock(&runtime, block),
    );
    defer projection.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, command_output_runtime.compact_output_row_limit + 1),
        std.mem.count(u8, projection.bytes.items, "\n") + 1,
    );
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-4") != null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-5") == null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ … 2 lines more (ctrl+o to view)") != null);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, projection.bytes.items, "│ exit code 7"),
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.function_style ++ "printf\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.operator_style ++ ";\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.function_style ++ "exit\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, shared_theme.fx_dark.syntax.number_style ++ "7\x1b[39m") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Failed") == null);
}

test "compact run command group stays width safe after resize" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 24,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 3, .call_id = "long-command-header" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf a deliberately long command preview\"}",
    } });
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        .stdout,
        "payload\n",
        true,
    );
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{
            .kind = .completed,
            .summary = "Ran printf a deliberately long command preview that exceeds both narrow and normal transcript widths without losing its typed command identity",
        },
    } });
    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        true,
    );

    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const output_entry_id = runtime.notebook.command_output_blocks.items[0].entry_id.?;
    for ([_]u16{ 24, 80 }) |cols| {
        runtime.layout.cols = cols;
        var source = try runtime.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);

        var status_line: ?usize = null;
        var output_line: ?usize = null;
        var status_line_count: usize = 0;
        for (source.line_provenance, 0..) |provenance, line_index| {
            switch (provenance) {
                .entry => |entry| {
                    if (entry.entry_id == status_entry_id) {
                        if (status_line == null) status_line = line_index;
                        status_line_count += 1;
                    }
                    if (entry.entry_id == output_entry_id and output_line == null) {
                        output_line = line_index;
                    }
                },
                else => {},
            }
        }
        // The group's only row is its header, one line long.
        try std.testing.expectEqual(@as(usize, 1), status_line_count);
        try std.testing.expect(output_line == null);

        try std.testing.expect(status_line != null);
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        try std.testing.expect(std.mem.find(u8, source.bytes, "…") != null);
    }
}

fn checkToolDetailResultReplacementAllocationFailures(alloc: Allocator) !void {
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var tool_name: ?[]u8 = try alloc.dupe(u8, "read_file");
    errdefer if (tool_name) |value| alloc.free(value);
    var previous_result: ?[]u8 = try alloc.dupe(u8, "previous result");
    errdefer if (previous_result) |value| alloc.free(value);
    var previous_artifact: ?[]u8 = try alloc.dupe(u8, "fx-command-previous.log");
    errdefer if (previous_artifact) |value| alloc.free(value);
    try runtime.notebook.tool_details.append(alloc, .{
        .entry_id = 1,
        .tool_name = tool_name.?,
        .result = previous_result.?,
        .command_artifact_handle = previous_artifact.?,
    });
    tool_name = null;
    previous_result = null;
    previous_artifact = null;

    runtime.updateToolDetailTerminal(
        alloc,
        1,
        null,
        "read_file",
        .read,
        .completed,
        "replacement result",
        null,
        "fx-command-replacement.log",
        null,
    ) catch |err| {
        try std.testing.expectEqualStrings(
            "previous result",
            runtime.toolDetailForEntry(1).?.result.?,
        );
        try std.testing.expectEqualStrings(
            "fx-command-previous.log",
            runtime.toolDetailForEntry(1).?.command_artifact_handle.?,
        );
        return err;
    };
    try std.testing.expectEqualStrings(
        "replacement result",
        runtime.toolDetailForEntry(1).?.result.?,
    );
    try std.testing.expectEqualStrings(
        "fx-command-replacement.log",
        runtime.toolDetailForEntry(1).?.command_artifact_handle.?,
    );
}

test "tool detail result replacement preserves the prior allocation on failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkToolDetailResultReplacementAllocationFailures,
        .{},
    );
}

test "historical tool detail attaches to the exact replayed status entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .completed,
        "Read README.md",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        entry_id,
        .{ .id = "replayed-read", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" },
        .read,
        .{
            .tool_call_id = @constCast("replayed-read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("# README\nfull replayed result"),
            .output_bytes = 29,
            .stored_output_bytes = 29,
            .created_at_ms = 123,
        },
    );

    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", detail.arguments_json.?);
    try std.testing.expectEqualStrings("# README\nfull replayed result", detail.result.?);
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, detail.outcome.?);
    try std.testing.expectEqual(@as(i64, 123), detail.created_at_ms);
}

test "only a subagent report's detail carries the report mark" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    // The call a report row shows as, and main's own call with the same
    // empty arguments.
    const call: types.ToolCall = .{ .id = "", .name = "subagent", .arguments_json = "{}" };
    const result: types.PersistedToolResult = .{
        .tool_call_id = @constCast(""),
        .tool_name = @constCast("subagent"),
        .status = .success,
        .output = @constCast("Reviewed."),
        .output_bytes = 9,
        .stored_output_bytes = 9,
    };
    const report_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "reviewer completed · Reviewed.", true);
    try runtime.attachSubagentReportDetail(alloc, report_id, call, result);
    const call_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .failed, "Failed subagent", true);
    try runtime.attachHistoricalToolDetail(alloc, call_id, call, .subagent, result);

    const report = runtime.toolDetailForEntry(report_id).?;
    try std.testing.expect(report.subagent_report);
    try std.testing.expectEqual(types.ToolActivityKind.subagent, report.activity_kind.?);
    try std.testing.expectEqualStrings("Reviewed.", report.result.?);
    try std.testing.expect(!runtime.toolDetailForEntry(call_id).?.subagent_report);
}

test "an MCP call's detail keeps the server and tool core named, live and after a resume" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    // Live: the names come with the call's start, while its arguments wait
    // and once it runs.
    const waiting = types.ToolLifecycleId{ .turn_id = 1, .call_id = "waiting" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = waiting,
        .tool_name = "toolbox",
        .activity_kind = .mcp,
        .arguments_json = "{\"run\":\"mcp_Team_notes_echo\"}",
        .mcp_tool = .{ .server = "Team notes", .tool = "echo" },
    } });
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "toolbox",
        .activity_kind = .mcp,
        .arguments_json = "{\"run\":\"mcp_my_srv_echo\"}",
        .mcp_tool = .{ .server = "my_srv", .tool = "echo" },
    } });
    const read = types.ToolLifecycleId{ .turn_id = 1, .call_id = "read" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = read,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"a\"}",
    } });
    const named = runtime.toolDetailForEntry(runtime.toolActivityRecord(running).?.entry_id).?;
    try std.testing.expectEqualStrings("my_srv", named.mcp_server.?);
    try std.testing.expectEqualStrings("echo", named.mcp_tool.?);
    const streaming = runtime.toolDetailForEntry(runtime.toolActivityRecord(waiting).?.entry_id).?;
    try std.testing.expectEqualStrings("Team notes", streaming.mcp_server.?);
    const plain = runtime.toolDetailForEntry(runtime.toolActivityRecord(read).?.entry_id).?;
    try std.testing.expect(plain.mcp_server == null and plain.mcp_tool == null);

    // After a resume: the names the session recorded for the saved call.
    var metrics: Metrics = .{};
    const held = "{\"error\":{\"type\":\"tool_review_held\",\"reason\":\"review_caution\"}}";
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .denied, "Safety caution mcp___n___echo", true);
    try runtime.attachHistoricalToolDetail(alloc, entry_id, .{ .id = "held", .name = "toolbox", .arguments_json = "{\"run\":\"mcp___n___echo\"}" }, .mcp, .{
        .tool_call_id = @constCast("held"),
        .tool_name = @constCast("toolbox"),
        .status = .failure,
        .output = @constCast(held),
        .output_bytes = held.len,
        .stored_output_bytes = held.len,
    });
    try runtime.attachHistoricalMcpToolName(alloc, entry_id, .{ .server = "ünï", .tool = "echo" });
    const resumed = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("ünï", resumed.mcp_server.?);
    try std.testing.expectEqualStrings("echo", resumed.mcp_tool.?);
}

test "a resumed shell check keeps whether it found its command ended" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const check: types.ToolCall = .{ .id = "check", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" };
    const outputs = [_]struct { output: []const u8, ended: bool }{
        .{ .output = "{\"state\":\"completed\",\"exit_code\":0,\"output_delta\":\"done\"}", .ended = true },
        .{ .output = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"output_delta\":\"\"}", .ended = false },
    };
    for (outputs) |case| {
        const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Observed sleep 30", true);
        try runtime.attachHistoricalToolDetail(alloc, entry_id, check, .command, .{
            .tool_call_id = @constCast("check"),
            .tool_name = @constCast("shell"),
            .status = .success,
            .output = @constCast(case.output),
            .output_bytes = case.output.len,
            .stored_output_bytes = case.output.len,
        });
        try std.testing.expectEqual(case.ended, runtime.toolDetailForEntry(entry_id).?.check_found_command_ended);
    }
}

test "a subagent message's start mark reaches its detail live and on resume" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const arguments = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"map it\"}";
    const call: types.ToolCall = .{ .id = "resumed-start", .name = "subagent", .arguments_json = arguments };
    for ([_]bool{ true, false }) |started| {
        const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "sent to scout · map it", true);
        try runtime.attachHistoricalToolDetail(alloc, entry_id, call, .subagent, .{
            .tool_call_id = @constCast("resumed-start"),
            .tool_name = @constCast("subagent"),
            .status = .success,
            .output = @constCast("{\"ok\":true}"),
            .output_bytes = 11,
            .stored_output_bytes = 11,
            .subagent_started = started,
        });
        try std.testing.expectEqual(started, runtime.toolDetailForEntry(entry_id).?.subagent_started);
    }

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "live-start" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "subagent",
        .activity_kind = .subagent,
        .arguments_json = arguments,
    } });
    try std.testing.expect(!runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.subagent_started);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "sent to scout · map it" },
        .result = "{\"ok\":true}",
        .result_memory = .{ .subagent_started = true },
    } });
    try std.testing.expect(runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.subagent_started);
}

test "what a reopened record's saved call did reaches its detail live and on resume (D105)" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const call: types.ToolCall = .{ .id = "resumed-open", .name = "read_tool_result", .arguments_json = "{\"handle\":\"T51\"}" };
    for ([_]?types.OpenedRecord{ .{ .kind = .read, .target = "src/client.rs" }, null }) |saved| {
        const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Opened earlier tool call T51", true);
        try runtime.attachHistoricalToolDetail(alloc, entry_id, call, .read, .{
            .tool_call_id = @constCast("resumed-open"),
            .tool_name = @constCast("read_tool_result"),
            .status = .success,
            .output = @constCast("T51 read_file: src/client.rs"),
            .output_bytes = 28,
            .stored_output_bytes = 28,
            .opened_record = saved,
        });
        const restored = runtime.toolDetailForEntry(entry_id).?.opened_record;
        if (saved) |value| {
            try std.testing.expectEqual(value.kind, restored.?.kind);
            try std.testing.expectEqualStrings(value.target, restored.?.target);
            // A copy, which the detail owns.
            try std.testing.expect(restored.?.target.ptr != value.target.ptr);
        } else try std.testing.expect(restored == null);
    }

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "live-open" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_tool_result",
        .activity_kind = .read,
        .arguments_json = "{\"handle\":\"T52\"}",
    } });
    try std.testing.expect(runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.opened_record == null);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Opened earlier tool call T52" },
        .result = "T52 shell: run git log",
        .result_memory = .{ .opened_record = .{ .kind = .run, .target = "git log" } },
    } });
    const live = runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.opened_record.?;
    try std.testing.expectEqual(types.OpenedRecord.Kind.run, live.kind);
    try std.testing.expectEqualStrings("git log", live.target);
}

/// The file a saved call read or changed, as its result names it with
/// symlinks followed: a committed change's (`changedPathOfResult`), or a
/// completed read_file's (`readPathOfResult`). Null for any other call. A
/// read's path is taken only from its whole saved text, as live.
fn savedResolvedPath(call: types.ToolCall, result: types.PersistedToolResult) ?[]const u8 {
    if (result.status != .success) return null;
    if (result.committed_file_presentation != null) {
        return file_mutation_execution.changedPathOfResult(if (result.output.len > 0) result.output else result.preview orelse "");
    }
    if (std.mem.eql(u8, call.name, "read_file")) return tool_result_display.readPathOfResult(result.output);
    return null;
}

/// An owned copy of `path`, made absolute in `root` when it is relative and
/// the root is known; else as it is.
fn resolvedPathIn(alloc: Allocator, path: []const u8, root: ?[]const u8) ![]u8 {
    const folder = root orelse return alloc.dupe(u8, path);
    if (std.Io.Dir.path.isAbsolute(path) or !std.Io.Dir.path.isAbsolute(folder)) return alloc.dupe(u8, path);
    return std.mem.concat(alloc, u8, &.{ std.mem.trimEnd(u8, folder, "/"), "/", path });
}

test "a call's resolved file reaches its detail live and on resume, absolute only where its folder is known" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .file_link_root = "/w" };
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const arguments = "{\"path\":\"/w/tsec/x.tse\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const call: types.ToolCall = .{ .id = "resumed-edit", .name = "edit_file", .arguments_json = arguments };
    const saved: types.PersistedToolResult = .{
        .tool_call_id = @constCast("resumed-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited tsec/x.tse (2 bytes)"),
        .output_bytes = 27,
        .stored_output_bytes = 27,
        .committed_file_presentation = .{ .path = "/w/tsec/x.tse", .kind = .edited, .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false },
    };
    // With no folder known for the replay, the path stays as saved: the
    // session may have run in another workspace.
    const elsewhere_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Edited /w/tsec/x.tse +1 / -1", true);
    try runtime.attachHistoricalToolDetail(alloc, elsewhere_id, call, .edit, saved);
    try std.testing.expectEqualStrings("tsec/x.tse", runtime.toolDetailForEntry(elsewhere_id).?.resolved_path.?);

    runtime.saved_calls_root = "/w";
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Edited /w/tsec/x.tse +1 / -1", true);
    try runtime.attachHistoricalToolDetail(alloc, entry_id, call, .edit, saved);
    try std.testing.expectEqualStrings("/w/tsec/x.tse", runtime.toolDetailForEntry(entry_id).?.resolved_path.?);
    // A saved result with no file change kept has none.
    var bare = saved;
    bare.committed_file_presentation = null;
    const bare_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Edited /w/tsec/x.tse +1 / -1", true);
    try runtime.attachHistoricalToolDetail(alloc, bare_id, call, .edit, bare);
    try std.testing.expect(runtime.toolDetailForEntry(bare_id).?.resolved_path == null);
    // A read names the file core read: the target of the symlink it named.
    const read_call: types.ToolCall = .{ .id = "resumed-read", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" };
    const read_saved: types.PersistedToolResult = .{
        .tool_call_id = @constCast("resumed-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("<path>real/real.md</path>\n<content>\n1\tok\n</content>"),
        .output_bytes = 48,
        .stored_output_bytes = 48,
    };
    const read_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .completed, "Read notes.md", true);
    try runtime.attachHistoricalToolDetail(alloc, read_id, read_call, .read, read_saved);
    try std.testing.expectEqualStrings("/w/real/real.md", runtime.toolDetailForEntry(read_id).?.resolved_path.?);
    // A failed read resolved no file.
    var failed = read_saved;
    failed.status = .failure;
    const failed_id = try runtime.writeCompletedToolStatusReturningEntryId(alloc, &metrics, .failed, "Couldn't read notes.md", true);
    try runtime.attachHistoricalToolDetail(alloc, failed_id, read_call, .read, failed);
    try std.testing.expect(runtime.toolDetailForEntry(failed_id).?.resolved_path == null);
    runtime.saved_calls_root = null;

    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "live-edit" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "edit_file",
        .activity_kind = .edit,
        .arguments_json = arguments,
    } });
    try std.testing.expect(runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.resolved_path == null);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Edited /w/tsec/x.tse +1 / -1" },
        .resolved_path = "/w/tsec/x.tse",
    } });
    try std.testing.expectEqualStrings("/w/tsec/x.tse", runtime.toolDetailForEntry(runtime.toolActivityRecord(id).?.entry_id).?.resolved_path.?);
    // A live read's path is in the folder its tools ran in.
    const read = types.ToolLifecycleId{ .turn_id = 1, .call_id = "live-read" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = read,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"notes.md\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = read,
        .outcome = .{ .kind = .completed, .summary = "Read notes.md" },
        .resolved_path = "real/real.md",
    } });
    try std.testing.expectEqualStrings("/w/real/real.md", runtime.toolDetailForEntry(runtime.toolActivityRecord(read).?.entry_id).?.resolved_path.?);
}

test "historical context-withheld tool detail keeps the call without result evidence" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .deferred,
        "Reading project instructions before continuing: Running cat nested/input.txt",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        entry_id,
        .{
            .id = "deferred-command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"cat nested/input.txt\"}",
        },
        .command,
        .{
            .tool_call_id = @constCast("deferred-command"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast(types.context_deferred_tool_result_output),
            .output_handle = @constCast("should-not-be-exposed.txt"),
            .preview = @constCast("should not be exposed"),
            .output_bytes = types.context_deferred_tool_result_output.len,
            .stored_output_bytes = types.context_deferred_tool_result_output.len,
            .truncated = true,
            .command_output_replay = .unavailable,
            .command_process_presentation = .{ .exit_code = 7 },
        },
    );

    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("run_command", detail.tool_name);
    try std.testing.expectEqualStrings("{\"command\":\"cat nested/input.txt\"}", detail.arguments_json.?);
    try std.testing.expectEqual(types.ToolOutcomeKind.deferred, detail.outcome.?);
    try std.testing.expect(detail.result == null);
    try std.testing.expect(detail.result_handle == null);
    try std.testing.expect(detail.command_artifact_handle == null);
    try std.testing.expect(detail.command_output_replay == null);
    try std.testing.expect(detail.command_process_presentation == null);
    try std.testing.expect(detail.command_output_entry_id == null);

    const legacy_entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .denied,
        "Not executed: Reading stale.txt",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        legacy_entry_id,
        .{
            .id = "legacy-deferred-read",
            .name = "read_file",
            .arguments_json = "{\"path\":\"stale.txt\"}",
        },
        .read,
        .{
            .tool_call_id = @constCast("legacy-deferred-read"),
            .tool_name = @constCast("read_file"),
            .status = .failure,
            .output = @constCast(types.deferred_tool_result_output),
            .output_bytes = types.deferred_tool_result_output.len,
            .stored_output_bytes = types.deferred_tool_result_output.len,
        },
    );
    const legacy_detail = runtime.toolDetailForEntry(legacy_entry_id).?;
    try std.testing.expectEqual(types.ToolOutcomeKind.denied, legacy_detail.outcome.?);
    try std.testing.expect(legacy_detail.result == null);

    const failed_entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .failed,
        "Failed printf failure",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        failed_entry_id,
        .{
            .id = "failed-command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"printf failure; exit 7\"}",
        },
        .command,
        .{
            .tool_call_id = @constCast("failed-command"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast("ordinary failure"),
            .output_handle = @constCast("ordinary-failure.txt"),
            .output_bytes = 16,
            .stored_output_bytes = 16,
        },
    );

    const failed_detail = runtime.toolDetailForEntry(failed_entry_id).?;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, failed_detail.outcome.?);
    try std.testing.expectEqualStrings("ordinary failure", failed_detail.result.?);
    try std.testing.expectEqualStrings("ordinary-failure.txt", failed_detail.result_handle.?);
}

test "historical permission denial keeps denied outcome without internal result detail" {
    const alloc = std.testing.allocator;
    const denial_output = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"auto_denied\"}}";
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .denied,
        "Denied by auto agent pwd",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        entry_id,
        .{
            .id = "denied-command",
            .name = "terminal",
            .arguments_json = "{\"action\":\"exec\",\"command\":\"pwd\"}",
        },
        .command,
        .{
            .tool_call_id = @constCast("denied-command"),
            .tool_name = @constCast("terminal"),
            .status = .failure,
            .output = @constCast(denial_output),
            .output_bytes = denial_output.len,
            .stored_output_bytes = denial_output.len,
        },
    );

    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqual(types.ToolOutcomeKind.denied, detail.outcome.?);
    try std.testing.expect(detail.result == null);
    try std.testing.expect(detail.result_handle == null);
    try std.testing.expect(detail.command_output_entry_id == null);
}

test "historical command detail keeps artifact handles after command block attaches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    const stored_result = "exit_code=0\n<stdout>\nRESUMED_EXACT_RESULT\n</stdout>\n";
    const result_handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "replayed-command",
        "run_command",
        stored_result,
    );
    defer alloc.free(result_handle);
    defer result_store.deleteManaged(&capability, result_handle) catch {};

    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const raw_preview = "exit_code=0\ntruncated=true\nstdout_bytes=21\nstderr_bytes=0\noutput_file=/tmp/fx-command-replayed.log\n<stdout>RESUMED_EXACT_RESULT\n</stdout>";
    const raw_result = try alloc.print(
        "<tool_result_preview handle=\"{s}\" stored_bytes=\"{d}\">\n{s}\n</tool_result_preview>\n" ++
            "<tool_result_handle>{s}</tool_result_handle>",
        .{ result_handle, stored_result.len, raw_preview, result_handle },
    );
    defer alloc.free(raw_result);
    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .completed,
        "Ran printf restored",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        entry_id,
        .{ .id = "replayed-command", .name = "run_command", .arguments_json = "{\"command\":\"printf restored\"}" },
        .command,
        .{
            .tool_call_id = @constCast("replayed-command"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast(raw_result),
            .output_handle = result_handle,
            .preview = @constCast(raw_preview),
            .output_bytes = stored_result.len,
            .stored_output_bytes = stored_result.len,
            .truncated = true,
        },
    );

    runtime.attachHistoricalCommandOutput(alloc, entry_id);

    const fallback_detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expect(fallback_detail.command_output_entry_id == null);
    try std.testing.expectEqualStrings(raw_result, fallback_detail.result.?);
    try std.testing.expectEqualStrings(result_handle, fallback_detail.result_handle.?);
    try std.testing.expectEqualStrings("fx-command-replayed.log", fallback_detail.command_artifact_handle.?);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "RESUMED_EXACT_RESULT\n",
        true,
    );
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    runtime.attachHistoricalCommandOutput(alloc, entry_id);

    const command_detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expect(command_detail.command_output_entry_id != null);
    try std.testing.expectEqualStrings(raw_result, command_detail.result.?);
    try std.testing.expectEqualStrings(result_handle, command_detail.result_handle.?);
    try std.testing.expectEqualStrings("fx-command-replayed.log", command_detail.command_artifact_handle.?);

    runtime.full_transcript.depth = .full;
    var projection = try runtime.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    const full_source = try full_transcript_screen.renderProjectionViewportSourceInterruptible(
        alloc,
        &projection,
        &capability,
        runtime.layout.cols,
        10,
        0,
        null,
    );
    defer alloc.free(full_source);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, full_source, "RESUMED_EXACT_RESULT"),
    );
    try std.testing.expect(std.mem.find(u8, full_source, "exit_code=0") == null);
    try std.testing.expect(std.mem.find(u8, full_source, "<stdout>") == null);
    try std.testing.expect(std.mem.find(u8, full_source, "</stdout>") == null);
}

test "historical nonzero command keeps replay ownership outside compact sidebands" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .completed,
        "Ran false",
        true,
    );
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "one\ntwo\nthree\nfour\nfive\nsix\n",
        true,
    );
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);
    const command_output_entry_id = runtime.latestCommandOutputEntryId().?;

    const replay_handle = "fx-command-replay-historical.bin";
    try runtime.attachHistoricalToolDetailAfterCommandOutput(
        alloc,
        entry_id,
        .{ .id = "historical-exit", .name = "run_command", .arguments_json = "{\"command\":\"false\"}" },
        .command,
        .{
            .tool_call_id = @constCast("historical-exit"),
            .tool_name = @constCast("run_command"),
            .status = .failure,
            .output = @constCast("exit_code=7\n(no output)\n"),
            .output_bytes = 24,
            .stored_output_bytes = 24,
            .command_output_replay = .{ .available = .{
                .handle = replay_handle,
                .framed_bytes = 123,
            } },
            .command_process_presentation = .{ .exit_code = 7 },
        },
    );
    runtime.attachHistoricalCommandOutput(alloc, entry_id);

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    const detail = runtime.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqual(types.ToolOutcomeKind.completed, detail.outcome.?);
    try std.testing.expectEqual(command_output_entry_id, detail.command_output_entry_id.?);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        detail.command_process_presentation.?,
    );
    const replay = detail.command_output_replay.?;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings(replay_handle, descriptor.handle);
    try std.testing.expect(descriptor.handle.ptr != replay_handle.ptr);

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, source.bytes, "│ "));
    try std.testing.expect(std.mem.find(u8, source.bytes, "Ran " ++ shared_theme.fx_dark.statusline_style ++ shared_theme.fx_dark.syntax.function_style ++ "false\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "│ exit code 7") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "│ … 2 lines more") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "│ five") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Failed") == null);
}

test "historical command detail ignores artifact-shaped command output" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);

    const raw_result = "exit_code=0\n<stdout>\noutput_file=/tmp/fx-command-other.log\n</stdout>\n";
    var metrics: Metrics = .{};
    const entry_id = try runtime.writeCompletedToolStatusReturningEntryId(
        alloc,
        &metrics,
        .completed,
        "Ran printf artifact-shaped-output",
        true,
    );
    try runtime.attachHistoricalToolDetail(
        alloc,
        entry_id,
        .{ .id = "replayed-command", .name = "run_command", .arguments_json = "{\"command\":\"printf artifact-shaped-output\"}" },
        .command,
        .{
            .tool_call_id = @constCast("replayed-command"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast(raw_result),
            .output_bytes = raw_result.len,
            .stored_output_bytes = raw_result.len,
        },
    );

    try std.testing.expect(runtime.toolDetailForEntry(entry_id).?.command_artifact_handle == null);
}

test "full transcript retains previews when stored result handles cannot be opened" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "results");
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .writable,
    );
    defer capability.deinit();
    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "detail",
        "read_file",
        "FULL_TRANSCRIPT_SIDECAR_BODY\n",
    );
    defer alloc.free(handle);
    defer result_store.deleteManaged(&capability, handle) catch {};

    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    try runtime.notebook.tool_details.append(alloc, .{
        .entry_id = 1,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .result = try alloc.dupe(u8, "preview"),
        .result_handle = try alloc.dupe(u8, handle),
    });
    try runtime.notebook.tool_details.append(alloc, .{
        .entry_id = 2,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .result_handle = try alloc.dupe(u8, "missing-result.txt"),
    });

    try std.testing.expect(runtime.hasStoredResultDetails());
    try std.testing.expectEqualStrings(
        "preview",
        runtime.toolDetailForEntry(1).?.result.?,
    );
    try std.testing.expect(runtime.toolDetailForEntry(2).?.result == null);
}

test "command terminal detail owns the consolidated command output entry" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-9" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf demo\"}",
    } });
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, "first\n", true);
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, "second\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        true,
    );
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf demo" },
        .command_artifact_handle = "fx-command-live.log",
    } });

    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const detail = runtime.toolDetailForEntry(status_entry_id).?;
    try std.testing.expectEqual(runtime.notebook.command_output_blocks.items[0].entry_id, detail.command_output_entry_id);
    try std.testing.expectEqualStrings("fx-command-live.log", detail.command_artifact_handle.?);
}

test "late command output reopens its completed lifecycle block" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "late-output" };

    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        .stdout,
        "one\ntwo\nthree\nfour\nfive\nsix\n",
        true,
    );
    try runtime.flushCommandOutputSummaryForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        true,
    );
    const entry_id = runtime.notebook.command_output_blocks.items[0].entry_id.?;

    try runtime.writeCommandOutputChunkForLifecycle(
        alloc,
        &metrics,
        styles,
        id,
        .stdout,
        "seven\neight\n",
        true,
    );

    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
    try std.testing.expectEqual(entry_id, runtime.notebook.command_output_blocks.items[0].entry_id.?);
    try std.testing.expectEqual(@as(usize, 8), runtime.notebook.command_output_blocks.items[0].total_lines);
    runtime.resetCommandOutputDisplay(alloc, "worker inactive");
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.command_output_blocks.items.len);
}

test "command terminal detail resolves split command output source rows" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-split" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf demo\"}",
    } });

    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, "first\n", true);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "intervening\n", .unknown_raw);
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, "second\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, id, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf demo" },
    } });

    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.source_entry_ids.items.len);
    try std.testing.expectEqual(status_entry_id, runtime.detailEntryIdForCommandOutputSource(block.source_entry_ids.items[0]).?);
    try std.testing.expectEqual(status_entry_id, runtime.detailEntryIdForCommandOutputSource(block.source_entry_ids.items[1]).?);
}

test "command output consolidation preserves current compact ownership" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 32,
        .cols = 100,
        .content_bottom = 28,
        .divider_top_row = 29,
        .input_row = 30,
        .divider_bottom_row = 31,
        .hint_row = 32,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "streaming-command" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"stream\"}",
    } });
    // Core names the call right after it starts; until then it has no row.
    _ = try runtime.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running stream" } });
    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;

    var metrics: Metrics = .{};
    for (0..80) |index| {
        var line: [32]u8 = undefined;
        const text = try std.mem.print(&line, "STREAM {d:0>3}\n", .{index + 1});
        try runtime.writeCommandOutputChunkForLifecycle(
            alloc,
            &metrics,
            styles,
            id,
            .stdout,
            text,
            true,
        );
    }

    var live = try runtime.prepareTranscriptSourceOmittingEntry(alloc, status_entry_id);
    defer live.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), live.bytes.len);

    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, id, true);

    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "STREAM 001") == null);
    // The running command is still its compact group's header.
    try std.testing.expect(std.mem.find(u8, compact.bytes, "●") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "Running") != null);

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran stream" },
    } });
    var completed = try runtime.prepareTranscriptSource(alloc, null);
    defer completed.deinit(alloc);

    const status_pos = std.mem.find(u8, completed.bytes, "stream") orelse
        return error.MissingCommandStatus;
    try std.testing.expect(std.mem.find(u8, completed.bytes, "STREAM 001") == null);
    try std.testing.expect(status_pos < completed.bytes.len);

    const output_entry_id = runtime.notebook.command_output_blocks.items[0].entry_id.?;
    const output_index = entryIndex(&runtime, output_entry_id).?;
    const status_index = entryIndex(&runtime, status_entry_id).?;
    try std.testing.expect(status_index < output_index);
}

fn entryIndex(runtime: *const TranscriptRuntime, entry_id: u32) ?usize {
    for (runtime.notebook.entries.items, 0..) |entry, index| {
        if (entry.id() == entry_id) return index;
    }
    return null;
}

test "command output records span callbacks and keep first-byte ownership" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 40,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "hel",
        true,
    );
    const first_entry_id = runtime.notebook.command_output_blocks.items[0].lines.items[0].entry_id.?;
    const intervening_entry_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "intervening\n",
        .unknown_raw,
    );
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "lo\nnext\n",
        true,
    );

    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.lines.items.len);
    try std.testing.expectEqualStrings("hello", block.lines.items[0].text);
    try std.testing.expectEqualStrings("next", block.lines.items[1].text);
    const second_entry_id = block.lines.items[1].entry_id.?;
    try std.testing.expect(entryIndex(&runtime, first_entry_id).? < entryIndex(&runtime, intervening_entry_id).?);
    try std.testing.expect(entryIndex(&runtime, intervening_entry_id).? < entryIndex(&runtime, second_entry_id).?);
}

test "split utf8 keeps cross-stream first-byte ownership and pure ansi is pruned" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 40,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};

    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "\xe2\x82", true);
    const stdout_entry_id = runtime.notebook.command_output_blocks.items[0].lines.items[0].entry_id.?;
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stderr, "err\n", true);
    const stderr_entry_id = runtime.notebook.command_output_blocks.items[0].lines.items[1].entry_id.?;
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "\xac\n", true);
    try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, "\x1b[31m", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.lines.items.len);
    try std.testing.expectEqualStrings("€", block.lines.items[0].text);
    try std.testing.expectEqualStrings("err", block.lines.items[1].text);
    try std.testing.expectEqual(@as(usize, 0), block.lines.items[0].record_ordinal);
    try std.testing.expectEqual(@as(usize, 1), block.lines.items[1].record_ordinal);
    try std.testing.expect(entryIndex(&runtime, stdout_entry_id).? < entryIndex(&runtime, stderr_entry_id).?);
}

// From #5611's gate (FXC-3895): the compact prefix's memory follows its rows
// only for text with no carriage return, escape, or control byte but a tab
// (`assistant_wrap.wrapLiteralCommandOutputPrefix`). The writer makes such
// records of raw output with long runs of them. From #5723's deep review
// (FXC-4042): an unfinished escape's C1 control in UTF-8 got into the record
// as it was, and on to the terminal.
test "compact command output memory follows its rows for raw carriage return, escape and control runs" {
    const alloc = std.testing.allocator;
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const units = [_][]const u8{ "\r", "50%\r", "\x1b[1m", "\x1b]8;;https://example.com\x1b\\", "\x07", "\x1b[\xc2\x9b?25\x01", "\x1b[\xc2\x9d0;1234\x01" };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    var buffer: [32 * 1024]u8 = undefined;
    for (units) |unit| {
        var runtime = TranscriptRuntime{ .layout = .{
            .rows = 24,
            .cols = 72,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        } };
        defer runtime.deinit(alloc);
        var metrics: Metrics = .{};
        raw.clearRetainingCapacity();
        try raw.append(alloc, 'x');
        while (raw.items.len < 64 * 1024) try raw.appendSlice(alloc, unit);
        try raw.appendSlice(alloc, "done\n");
        // Chunks of an odd size end inside a sequence and between a carriage
        // return and the byte after it.
        var start: usize = 0;
        while (start < raw.items.len) : (start += 4093) {
            const chunk = raw.items[start..@min(start + 4093, raw.items.len)];
            try runtime.writeCommandOutputChunk(alloc, &metrics, styles, .stdout, chunk, true);
        }
        try runtime.flushCommandOutputSummary(alloc, &metrics, styles, true);

        const block = runtime.notebook.command_output_blocks.items[0];
        for (block.lines.items) |line| {
            errdefer std.debug.print("{f}: record starts {f}\n", .{ std.zig.fmtString(unit), std.zig.fmtString(line.text[0..@min(line.text.len, 120)]) });
            try std.testing.expect(std.unicode.utf8ValidateSlice(line.text));
            var view = std.unicode.Utf8View.initUnchecked(line.text).iterator();
            while (view.nextCodepoint()) |codepoint| {
                try std.testing.expect(codepoint == '\t' or (codepoint >= 0x20 and codepoint != 0x7f and (codepoint < 0x80 or codepoint > 0x9f)));
            }
        }
        for ([_]u16{ 1, 3, 80 }) |cols| {
            errdefer std.debug.print("{f} at {d} columns\n", .{ std.zig.fmtString(unit), cols });
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            var projection = try command_output_runtime.renderCompactCommandOutput(fixed.allocator(), block, .{ .styles = styles }, cols);
            projection.deinit(fixed.allocator());
        }
    }
}

test "prepared canonical command mutation stays bounded across twenty four thousand records" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 72,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};
    for (0..24_000) |_| {
        try runtime.writeCommandOutputChunk(
            alloc,
            &metrics,
            styles,
            .stdout,
            "record\n",
            true,
        );
        try std.testing.expect(
            command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]) <=
                runtime.notebook.command_output_block_cap,
        );
    }
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 24_000), block.total_lines);
    try std.testing.expect(block.retention_overflow);
    try std.testing.expect(block.lines.items.len < block.total_lines);
    for (block.lines.items, 0..) |line, record_ordinal| {
        try std.testing.expectEqual(record_ordinal, line.record_ordinal);
    }
}

test "a command output batch that keeps no record leaves the replaceable line after it" {
    // #6343's deep review: a batch whose first record alone is over the
    // command's retention cap keeps no record and appends no entry, so the
    // tail does not change and its replaceable line stays.
    const alloc = testing_allocator.no_resize;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    runtime.notebook.command_output_block_cap = 4096;
    var metrics: Metrics = .{};
    // Past the compact rows, so the next whole record goes as a batch.
    for (0..command_output_runtime.compact_output_row_limit + 1) |_| {
        try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "r\n", true);
    }
    const line = try runtime.appendReplaceableTranscriptLine(alloc, &metrics, "STATUS_ONE\n");
    const entries_len = runtime.notebook.entries.items.len;
    const too_big = text_utils.repeat("x", 5000) ++ "\n";
    try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, too_big, true);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].retention_overflow);
    try std.testing.expectEqual(entries_len, runtime.notebook.entries.items.len);
    try std.testing.expectEqual(line, runtime.replaceableEntryId().?);
}

test "oversized open command record stops growing after overflow" {
    const alloc = testing_allocator.no_resize;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 72,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .notebook = .{ .command_output_block_cap = 8 * 1024 },
    };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};
    var fragment: [4096]u8 = undefined;
    @memset(&fragment, 'x');
    var retained_after_overflow: ?usize = null;
    var source_entry_id: ?u32 = null;
    for (0..256) |_| {
        try runtime.writeCommandOutputChunk(
            alloc,
            &metrics,
            styles,
            .stdout,
            &fragment,
            true,
        );
        const block = runtime.notebook.command_output_blocks.items[0];
        if (source_entry_id == null) source_entry_id = block.lines.items[0].entry_id;
        try std.testing.expectEqual(source_entry_id, block.lines.items[0].entry_id);
        try std.testing.expect(
            command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]) <=
                runtime.notebook.command_output_block_cap,
        );
        if (block.retention_overflow) {
            if (retained_after_overflow) |retained| {
                try std.testing.expectEqual(retained, block.retained_text_bytes);
            } else {
                retained_after_overflow = block.retained_text_bytes;
            }
        }
    }
    try std.testing.expect(retained_after_overflow != null);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try runtime.writeCommandOutputChunk(
        failing.allocator(),
        &metrics,
        styles,
        .stdout,
        &fragment,
        true,
    );
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "descriptor capped bare carriage return replaces one dropped record" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 72,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "kept\n",
        true,
    );
    const kept_entry_id = runtime.notebook.command_output_blocks.items[0].lines.items[0].entry_id.?;
    runtime.notebook.command_output_block_cap = command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "dropped\rreplacement",
        true,
    );
    var block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.total_lines);
    try std.testing.expectEqual(@as(usize, 1), block.lines.items.len);
    try std.testing.expectEqual(kept_entry_id, block.lines.items[0].entry_id.?);
    try std.testing.expect(block.overflow_open_records[0]);
    try std.testing.expect(block.overflow_record_visible[0]);

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "\n",
        true,
    );
    block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.total_lines);
    try std.testing.expectEqual(@as(usize, 1), block.lines.items.len);
    try std.testing.expectEqual(kept_entry_id, block.lines.items[0].entry_id.?);
    try std.testing.expect(!block.overflow_open_records[0]);

    // A split pipe read past the cap needs no transcript shadow.
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    for ([_][]const u8{ "one\ntw", "o\n\nthree", "\n" }) |part| {
        try runtime.writeCommandOutputChunk(failing.allocator(), &metrics, styles, .stdout, part, true);
    }
    try std.testing.expectEqual(0, failing.allocations);
    try std.testing.expectEqual(6, block.total_lines);
    try std.testing.expect(!block.overflow_open_records[0]);
}

test "descriptor capped ansi-only prefix keeps later visible overflow record" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 72,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "kept\n",
        true,
    );
    runtime.notebook.command_output_block_cap = command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "\x1b[31m",
        true,
    );
    var block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.total_lines);
    try std.testing.expect(block.overflow_open_records[0]);
    try std.testing.expect(!block.overflow_record_visible[0]);
    try std.testing.expect(block.decoders[0].isIdle());

    _ = try command_output_runtime.writeCommandOutputChunkUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        .stdout,
        "visible",
        true,
    );
    block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expect(block.overflow_record_visible[0]);
    runtime.notebook.command_output_block_cap = std.math.maxInt(usize);

    _ = try command_output_runtime.flushCommandOutputSummaryUncommitted(
        &runtime,
        alloc,
        &metrics,
        styles,
        null,
        true,
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        runtime.notebook.command_output_blocks.items[0].total_lines,
    );

    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), source.bytes.len);
}

test "descriptor capped split osc terminator preserves record boundaries" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 72,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    };
    defer runtime.deinit(alloc);
    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var metrics: Metrics = .{};

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "kept\n",
        true,
    );
    runtime.notebook.command_output_block_cap = command_output_runtime.commandOutputBlockRetainedBytes(runtime.notebook.command_output_blocks.items[0]);

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "\x1b]0;title",
        true,
    );
    var block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 2), block.total_lines);
    try std.testing.expect(block.overflow_open_records[0]);

    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "\x07",
        true,
    );
    try runtime.writeCommandOutputChunk(
        alloc,
        &metrics,
        styles,
        .stdout,
        "\nnext\n",
        true,
    );

    block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 3), block.total_lines);
    try std.testing.expect(!block.overflow_open_records[0]);
}

test "command terminal detail resolves its lifecycle output instead of the latest block" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const first = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-first" };
    const second = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-second" };
    for ([_]types.ToolLifecycleId{ first, second }) |id| {
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"printf demo\"}",
        } });
    }

    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, first, .stdout, "first\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, first, true);
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, second, .stdout, "second\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, second, true);

    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = first,
        .outcome = .{ .kind = .completed, .summary = "Ran first" },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = second,
        .outcome = .{ .kind = .completed, .summary = "Ran second" },
    } });

    const first_status = runtime.toolActivityRecord(first).?.entry_id;
    const second_status = runtime.toolActivityRecord(second).?.entry_id;
    try std.testing.expectEqual(runtime.notebook.command_output_blocks.items[0].entry_id, runtime.toolDetailForEntry(first_status).?.command_output_entry_id);
    try std.testing.expectEqual(runtime.notebook.command_output_blocks.items[1].entry_id, runtime.toolDetailForEntry(second_status).?.command_output_entry_id);
}

test "command output consolidation keeps compact tool order" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const first = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-first" };
    const second = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-second" };

    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = first,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf first\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = second,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf second\"}",
    } });

    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, first, .stdout, "FIRST_OUTPUT\n", true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = first,
        .outcome = .{ .kind = .completed, .summary = "Ran first" },
    } });
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, first, true);

    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, second, .stdout, "SECOND_OUTPUT\n", true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = second,
        .outcome = .{ .kind = .completed, .summary = "Ran second" },
    } });
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, second, true);

    var compact = try runtime.prepareTranscriptSource(alloc, null);
    defer compact.deinit(alloc);

    const first_status = std.mem.find(u8, compact.bytes, "first") orelse
        return error.MissingFirstStatus;
    const second_status = std.mem.find(u8, compact.bytes, "second") orelse
        return error.MissingSecondStatus;

    try std.testing.expect(first_status < second_status);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "FIRST_OUTPUT") == null);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "SECOND_OUTPUT") == null);

    const first_status_entry = runtime.toolActivityRecord(first).?.entry_id;
    const second_status_entry = runtime.toolActivityRecord(second).?.entry_id;
    try std.testing.expectEqual(runtime.notebook.command_output_blocks.items[0].entry_id, runtime.toolDetailForEntry(first_status_entry).?.command_output_entry_id);
    try std.testing.expectEqual(runtime.notebook.command_output_blocks.items[1].entry_id, runtime.toolDetailForEntry(second_status_entry).?.command_output_entry_id);
}

test "command output completion ignores mismatched lifecycle" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);

    const styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    const first = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-first" };
    const second = types.ToolLifecycleId{ .turn_id = 9, .call_id = "command-second" };

    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, first, .stdout, "first\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, null, true);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block != null);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, second, true);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block != null);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].entry_id == null);

    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, styles, first, true);
    try std.testing.expect(runtime.notebook.command_output_display.open_command_block == null);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].entry_id != null);
}

test "retintEntriesForTheme rewrites owned presentation without touching external raw bytes" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    const owned_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252m▪\x1b[38;5;255m cancelled\x1b[39m\n",
        .tool_status,
    );
    const command_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252mcommand\x1b[39m\n",
        .command_output,
    );
    const unknown_id = try runtime.appendRawTranscriptEntryClassified(
        alloc,
        "\x1b[38;5;252munknown\x1b[39m\n",
        .unknown_raw,
    );
    const assistant_id = try runtime.appendAssistantTurnEntry(alloc);
    const segments = runtime.lookupAssistantSegments(assistant_id).?;
    try segments.text.appendSlice(alloc, shared_theme.fx_dark.dim_style ++ "code\x1b[39m " ++ shared_theme.fx_dark.task_completed_open ++ "✓\x1b[39m\n");

    try runtime.retintEntriesForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light);

    try std.testing.expectEqual(owned_id, runtime.notebook.entries.items[0].id());
    try std.testing.expectEqual(command_id, runtime.notebook.entries.items[1].id());
    try std.testing.expectEqual(unknown_id, runtime.notebook.entries.items[2].id());
    try std.testing.expectEqual(assistant_id, runtime.notebook.entries.items[3].id());
    try std.testing.expectEqualStrings(
        "\x1b[38;5;238m▪\x1b[38;5;235m cancelled\x1b[39m\n",
        runtime.notebook.entries.items[0].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        "\x1b[38;5;252mcommand\x1b[39m\n",
        runtime.notebook.entries.items[1].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        "\x1b[38;5;252munknown\x1b[39m\n",
        runtime.notebook.entries.items[2].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        shared_theme.fx_light.dim_style ++ "code\x1b[39m " ++ shared_theme.fx_light.task_completed_open ++ "✓\x1b[39m\n",
        runtime.notebook.entries.items[3].assistant_turn.segments.text.items,
    );
}

pub fn wrapAssistantText(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    return transcript_blocks.wrapAssistantText(alloc, text, cols);
}

const default_command_output_block_cap: usize = 1024 * 1024;
const full_transcript_snapshot_clone_max_bytes: usize = 8 * 1024 * 1024;
/// The most history bytes one frame writes into scrollback while rows are
/// owed above the live view, so each such frame stays short
/// (`tests/tla/flow_ledger/FlowLedger.tla` FrameBudget). A key never waits
/// for one: it stops the frame before its write, and the frame that shows
/// it writes none (KeyBeforeSlices).
pub const history_bytes_per_frame: usize = 128 * 1024;
/// The most flow bytes a frame feeds to find where its screen proof starts
/// (`TranscriptRuntime.screenProofWire`): enough for any view a frame kept a
/// state near, far less than a long resumed part, whose feed would start
/// again in each frame a key stopped.
const proof_feed_bytes: usize = 1024 * 1024;
/// The same, for a frame that shows input.
const proof_feed_bytes_with_input: usize = 16 * 1024;
/// The smallest per-frame history budget `FX_TEST_HISTORY_SLICE_BYTES` may set.
pub const min_test_history_bytes_per_frame: usize = 256;
const history_slice_bytes_env = "FX_TEST_HISTORY_SLICE_BYTES";

/// Returns `history_bytes_per_frame`, or `value` parsed as base-10 bytes
/// and clamped to `[min_test_history_bytes_per_frame, history_bytes_per_frame]`.
/// Unset or non-integer values keep the default.
pub fn historySliceBytesFromValue(value: ?[]const u8) usize {
    const text = value orelse return history_bytes_per_frame;
    const parsed = std.fmt.parseInt(usize, text, 10) catch return history_bytes_per_frame;
    return std.math.clamp(parsed, min_test_history_bytes_per_frame, history_bytes_per_frame);
}

pub const PaintTraceState = struct {
    transcript_top: u16 = 0,
    transcript_bottom: u16 = 0,
    transcript_start_line: usize = 0,
    transcript_total_lines: usize = 0,
    transcript_visible_rows: u16 = 0,
    transcript_partial_skip_rows: u16 = 0,
    transcript_entries: usize = 0,
    transcript_initialized: bool = false,
    transcript_log_frame: bool = false,

    footer_top: u16 = 0,
    footer_input_base: u16 = 0,
    footer_hint: u16 = 0,
    footer_activity_row: ?u16 = null,
    footer_activity_reserved: u16 = 0,
    footer_activity_kind: u8 = 0,
    footer_initialized: bool = false,
};

const CommandOutputBlock = command_output_runtime.CommandOutputBlock;
const FoldedCommandBlock = command_output_runtime.FoldedCommandBlock;
const CommandOutputRenderPolicy = command_output_runtime.CommandOutputRenderPolicy;

pub const ToolDetailRecord = transcript_blocks.ToolDetailRecord;

const PendingToolDetailStart = struct {
    tool_name: ?[]u8 = null,
    captured_command: ?bool = null,
    activity_kind: ?types.ToolActivityKind = null,
    arguments_json: ?[]u8 = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    replace_lifecycle: bool = false,
    /// Set for a provisional start, whose arguments still stream in. Every
    /// other start clears it.
    streaming: bool = false,
    provider_executed: bool = false,
    step_order: ?types.ToolStepOrder = null,
    command_placement: ?types.CommandPlacement = null,

    fn deinit(self: *PendingToolDetailStart, alloc: Allocator) void {
        const tool_name = self.tool_name;
        const arguments_json = self.arguments_json;
        const lifecycle_id = self.lifecycle_id;
        self.* = .{};
        if (tool_name) |value| alloc.free(value);
        if (arguments_json) |value| alloc.free(value);
        if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    }
};

const PendingToolDetailTerminal = struct {
    result: ?[]u8 = null,
    notice: ?[]u8 = null,
    result_handle: ?[]u8 = null,
    command_artifact_handle: ?[]u8 = null,
    command_output_replay: ?types.CommandOutputReplay = null,
    command_process_presentation: ?types.CommandProcessPresentation = null,
    command_output_entry_id: ?u32 = null,
    command_process_entry: ?PendingCommandProcessEntry = null,
    subagent_started: bool = false,
    opened_record: ?types.OpenedRecord = null,
    command_placement: ?types.CommandPlacement = null,

    fn deinit(self: *PendingToolDetailTerminal, alloc: Allocator) void {
        if (self.result) |value| alloc.free(value);
        if (self.notice) |value| alloc.free(value);
        if (self.result_handle) |value| alloc.free(value);
        if (self.command_artifact_handle) |value| alloc.free(value);
        if (self.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (self.command_process_entry) |*entry| entry.deinit(alloc);
        types.freeOpenedRecord(alloc, self.opened_record);
        self.* = .{};
    }
};

const PendingCommandProcessEntry = struct {
    entry_id: u32,
    bytes: ?[]u8 = null,
    block: ?CommandOutputBlock = null,

    fn deinit(self: *PendingCommandProcessEntry, alloc: Allocator) void {
        if (self.bytes) |value| alloc.free(value);
        if (self.block) |*value| value.deinit(alloc);
        self.bytes = null;
        self.block = null;
    }
};

pub fn renderEntriesToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
) ![]u8 {
    return transcript_blocks.renderEntriesToBytes(alloc, entries, cols, styles);
}

pub const FullTranscriptPrimaryRestore = enum {
    changed,
    exact,
    resized,
};

const InstalledFullTranscriptPage = struct {
    source: full_transcript_worker.InstalledSource,
    projection: full_transcript_screen.Projection,
    prepared_window: ?full_transcript_worker.PreparedWindow = null,
    measured_total_rows: u32 = 0,
    measured_anchor_row: ?u32 = null,
    measured_item_rows: []transcript_presentation.ItemRow = &.{},
    measurement_snapshot_ready: bool = false,
    presented_offset: u32 = 0,

    fn deinit(self: *InstalledFullTranscriptPage) void {
        if (self.prepared_window) |*window| window.deinit(std.heap.c_allocator);
        if (self.measured_item_rows.len > 0) {
            std.heap.c_allocator.free(self.measured_item_rows);
        }
        self.projection.deinit(std.heap.c_allocator);
        self.source.deinit(std.heap.c_allocator);
        self.* = undefined;
    }
};

const CachedCompactTranscriptSource = struct {
    source: TranscriptPreparationSource,
    content_revision: u64,
    cols: u16,
    has_committed_frame: bool,
    omitted_entry_id: ?u32 = null,
};

const CompactTranscriptSourceCache = struct {
    const capacity = 4;

    entries: [capacity]?CachedCompactTranscriptSource = @splat(null),
    next_replacement: usize = 0,

    fn deinit(self: *CompactTranscriptSourceCache, alloc: Allocator) void {
        for (&self.entries) |*entry| {
            if (entry.*) |*cached| cached.source.deinit(alloc);
        }
        self.* = .{};
    }

    fn find(
        self: *CompactTranscriptSourceCache,
        content_revision: u64,
        cols: u16,
        has_committed_frame: bool,
    ) ?*TranscriptPreparationSource {
        return self.findWithOmitted(content_revision, cols, has_committed_frame, null);
    }

    fn findWithOmitted(
        self: *CompactTranscriptSourceCache,
        content_revision: u64,
        cols: u16,
        has_committed_frame: bool,
        omitted_entry_id: ?u32,
    ) ?*TranscriptPreparationSource {
        for (&self.entries) |*entry| {
            if (entry.*) |*cached| {
                if (cached.content_revision == content_revision and
                    cached.cols == cols and
                    cached.has_committed_frame == has_committed_frame and
                    cached.omitted_entry_id == omitted_entry_id)
                {
                    return &cached.source;
                }
            }
        }
        return null;
    }

    fn insert(
        self: *CompactTranscriptSourceCache,
        alloc: Allocator,
        replacement: CachedCompactTranscriptSource,
    ) *TranscriptPreparationSource {
        // The content revision only grows, so a source of another revision
        // is never found again; each holds a full copy of the history.
        for (&self.entries) |*entry| {
            if (entry.*) |*cached| if (cached.content_revision != replacement.content_revision) {
                cached.source.deinit(alloc);
                entry.* = null;
            };
        }
        var index = self.next_replacement;
        for (self.entries, 0..) |entry, candidate| {
            if (entry == null) {
                index = candidate;
                break;
            }
        } else {
            self.next_replacement = (self.next_replacement + 1) % capacity;
        }
        if (self.entries[index]) |*cached| cached.source.deinit(alloc);
        self.entries[index] = replacement;
        const source = &self.entries[index].?.source;
        // Out of memory here leaves the source unshared, and each frame's
        // clone copies it as before: slower, never wrong.
        source.share(alloc) catch {};
        return source;
    }
};

test "render diagnostic commit skips unchanged same-row paints" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const shell: TranscriptRuntime = .{ .layout = .{
        .rows = 4,
        .cols = 20,
        .content_bottom = 1,
        .divider_top_row = 2,
        .input_row = 3,
        .divider_bottom_row = 4,
        .hint_row = 4,
    } };
    const before = shell.transcriptCommitDiagnostic();
    const scroll_plan = render_engine.frame_scroll_plan.merge(4, 1, 0, 0);
    var result: render_engine.terminal_diff.FrameCommitResult = .{
        .bytes_written = 12,
        .changed_cells = 1,
        .full_repaint = false,
        .terminal_scroll_rows_committed = 0,
        .committed_cursor_row = 3,
        .committed_cursor_col = 1,
        .shadow_state = .committed,
        .next_invalidation = .{},
    };
    shell.recordRenderCommit(before, false, false, scroll_plan, result, false);
    var events: [2]diagnostics.RenderEvent = undefined;
    try std.testing.expectEqual(@as(usize, 0), diagnostics.snapshotRenderEvents(&events));
    result.full_repaint = true;
    shell.recordRenderCommit(before, false, false, scroll_plan, result, false);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotRenderEvents(&events));
    try std.testing.expectEqual(.commit, events[0].kind);
    try std.testing.expect(!events[0].truncated);
    try std.testing.expect(std.mem.find(u8, events[0].detail(), "repaint=true") != null);
}

/// Transcript content: entries, the cached text, tool details, command
/// output, and retention. It holds no drawing state; the runtime that
/// shows it owns the cursor, viewport, commit anchor, and paint state.
pub const TranscriptNotebook = struct {
    transcript: std.ArrayList(u8) = .empty,
    folded_command_blocks: std.ArrayList(FoldedCommandBlock) = .empty,
    command_output_blocks: std.ArrayList(CommandOutputBlock) = .empty,
    full_transcript_content_revision: u64 = 0,
    compact_transcript_source_cache: CompactTranscriptSourceCache = .{},
    /// Structured-entry store used to regenerate transcript bytes at the
    /// current width while retaining the raw byte buffer for append paths
    /// that still write pre-rendered transcript content.
    entries: std.ArrayList(TranscriptEntry) = .empty,
    lifecycle_state: activity_runtime.ToolActivityState = .{},
    worker_status: worker_status.State = .none,
    /// Core-owned producer state and policy for native-history release.
    transcript_release: transcript_release.State = .{},
    /// Sorted by entry id so exact lookup stays bounded as history grows.
    tool_details: std.ArrayList(ToolDetailRecord) = .empty,
    /// Monotonically increasing id stamped onto each new entry by the
    /// `append*Entry` helpers. Starts at 1 so 0 can be reserved as a
    /// sentinel. Never reset on `clearTranscript` — even after a wipe,
    /// subsequent ids remain unique within the session, which keeps
    /// debug traces unambiguous across transcript resets.
    next_entry_id: u32 = 1,
    /// The first entry id the current answer attempt can add, set when the
    /// attempt starts (`markAssistantAttemptStart`).
    assistant_attempt_first_entry_id: ?u32 = null,
    /// Cols at which the transcript byte buffer was last regenerated from
    /// entries. A cache-origin proof is valid only at this width.
    /// Zero before the first prepared transcript frame.
    last_rendered_cols: u16 = 0,
    /// True only when the visible cache was rebuilt from an untrimmed,
    /// canonical entry source at `last_rendered_cols`.
    transcript_cache_origin_untrimmed: bool = false,
    /// Visible byte-cache cap. This bounds `transcript.items`, which is
    /// the rendered tail used by viewport paint. Which structured entries
    /// are held is the transcript window's (`transcript_window`): the
    /// current compaction cycle.
    max_transcript_bytes: usize = 256 * 1024,
    /// The bytes one command's output keeps in memory; the rest of it is
    /// counted only, and its artifact holds it whole.
    command_output_block_cap: usize = default_command_output_block_cap,
    command_output_display: CommandOutputDisplayState = .{},
    replaceable_last_line: bool = false,
    replaceable_start: usize = 0,
    /// The tool-group projection its preparations keep, and the first entry
    /// a write changed since (`derived/derived.zig`).
    derived: derived.Derived = .{},
};

/// A hash of everything a tool detail holds, its text included.
fn toolDetailContent(detail: *const ToolDetailRecord) u64 {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hasher, detail.*, .Deep);
    return hasher.final();
}

/// The fields of `TranscriptRuntime` that belong to one transcript rather than
/// to the physical screen: its notebook, and how far that notebook has been
/// painted and committed. Each agent keeps one set, and the screen holds the
/// set of the agent on it (`TranscriptRuntime.swapSlot`).
const transcript_slot_fields = [_][:0]const u8{
    "staged_assistant_tails",
    "staged_assistant_tails_alloc",
    "staged_assistant_tail_id",
    "staged_tail_prefix",
    "assistant_tail",
    "tail_block_previews",
    "notebook",
    "cursor_row",
    "cursor_col",
    "transcript_commit_state",
    "reset_kept_flow",
    "publication_projection_invalid",
    "transcript_band_dirty",
    "has_painted_transcript",
    "flow_unwritten",
    "last_visible_transcript_top_row",
    "last_visible_transcript_start_line",
    "last_visible_transcript_partial_skip_rows",
    "last_visible_transcript_split_active",
    "last_visible_transcript_split_prefix_lines",
    "last_visible_transcript_split_suffix_start_line",
    "last_visible_transcript_last_row",
    "last_visible_transcript_last_row_blank",
    "last_visible_transcript_tail_kind",
    "last_viewport_selection",
    "replaceable_row",
    // The transcript window and the renderer state after finished turns
    // describe this transcript's entries, and whether older cycles exist
    // describes its session's log.
    "frozen_prefix",
    "frozen_prefix_source",
    "derived_source",
    "transcript_window",
    "transcript_archive_available",
    "transcript_archive_damaged",
    // The older cycle Ctrl+O read is this transcript's session's, and it
    // stays while Ctrl+O is closed, so it moves with the transcript.
    "transcript_archive",
    "transcript_archive_generation",
    "transcript_archive_prewarm_spent",
};

/// Every other field belongs to the physical screen and stays put when a slot
/// is swapped. Full-transcript state stays because its background loader
/// holds pointers into this struct.
const transcript_screen_fields = [_][:0]const u8{
    "stdout_file",
    "test_frame_sink",
    "test_plant_busy_flip",
    "test_plant_busy_phase",
    "test_plant_kept",
    "test_tty",
    "test_replays_ending_on_area_bottom",
    "test_append_bases_at_owed_line_end",
    "test_first_commits_owing_rows",
    "sync_updates_enabled",
    "history_reset_uses_ris",
    "frame_presentation",
    "layout",
    "viewport_top_row",
    "owned_top_row",
    "pending_scroll_compact",
    "min_visible_viewport_rows",
    "reflow_clear_guard_rows",
    "resize_history_row_delta",
    "pending_resize_observation",
    "viewport_clear_pending",
    "terminal_reset_pending",
    "render_requests",
    "frame_checkpoint",
    "has_committed_frame",
    "committed_frame_layout",
    "footer_close_reset_owed",
    "pending_session_scrollback_handoff",
    "terminal_dimensions_invalid",
    "full_transcript",
    "full_transcript_open_content_revision",
    "full_transcript_open_cols",
    "full_transcript_open_rows",
    "full_transcript_page_load",
    "full_transcript_window_load",
    "full_transcript_page_anchor",
    "full_transcript_installed_page",
    "full_transcript_installed_page_retired",
    "full_transcript_failed_request",
    "full_transcript_failure_pending",
    "full_transcript_open_request",
    "full_transcript_restore_open_pending",
    "full_transcript_prepared_page_visible",
    "transcript_archive_request",
    "transcript_archive_failed",
    "transcript_archive_unread_back",
    "transcript_archive_boundary",
    "transcript_archive_land_index",
    "collapse_tool_calls",
    "file_link_root",
    "saved_calls_root",
    "painting",
    "history_slice_bytes",
    "footer_viewport",
    "extra_input_rows",
    "footer_reserved_base_rows",
    "command_output_render",
    "shimmer_active",
    "shimmer_is_overlay",
    "loading_marker_active",
    "paint_trace",
    "tail_viewport_request",
    "tail_viewport_resolution",
    "last_paint_bottom_reserved_rows",
    "tail_preview_max_rows",
    "shadow_vt",
    "shadow_vt_alloc",
    "terminal_owed",
    "keeps_held_screen",
    "inline_images",
    "screen_paint_cut",
    "detached_commit_alloc",
    "ui_observer",
    "tail_last_line",
};

// A new `TranscriptRuntime` field fails to compile until it is placed in
// exactly one of the two lists, so a swap can never leave part of a
// transcript behind.
comptime {
    @setEvalBranchQuota(100_000);
    const names = @typeInfo(TranscriptRuntime).@"struct".field_names;
    if (names.len != transcript_slot_fields.len + transcript_screen_fields.len) {
        @compileError("classify every TranscriptRuntime field as slot or screen");
    }
    for (names) |name| {
        var count: usize = 0;
        for (transcript_slot_fields ++ transcript_screen_fields) |listed| {
            if (std.mem.eql(u8, listed, name)) count += 1;
        }
        if (count != 1) @compileError("classify TranscriptRuntime." ++ name ++ " as slot or screen exactly once");
    }
}

/// One transcript that is not on screen: the slot fields of
/// `TranscriptRuntime`, with the same types and defaults.
pub const TranscriptSlot = blk: {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(TranscriptRuntime).@"struct";
    var slot_types: [transcript_slot_fields.len]type = undefined;
    var slot_attrs: [transcript_slot_fields.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (transcript_slot_fields, 0..) |name, i| {
        const index = for (info.field_names, 0..) |field_name, j| {
            if (std.mem.eql(u8, field_name, name)) break j;
        } else unreachable;
        slot_types[i] = info.field_types[index];
        slot_attrs[i] = .{ .default_value_ptr = info.field_attrs[index].default_value_ptr };
    }
    break :blk @Struct(.auto, null, &transcript_slot_fields, &slot_types, &slot_attrs);
};

pub const max_staged_assistant_tails: usize = 4096;

const StagedTailPrefixState = struct {
    active: bool = false,
    capped_traced: bool = false,
};

/// The assistant tail the pacer has not reached yet. The runtime owns `prefix_delta` and `events`.
pub const StagedAssistantTail = struct {
    id: u64,
    mode: assistant_presentation.AssistantTailMode = .replace,
    prefix_delta: []u8 = &.{},
    events: []assistant_presentation.Event,
    alloc: Allocator,

    fn deinit(self: StagedAssistantTail) void {
        if (self.prefix_delta.len > 0) self.alloc.free(self.prefix_delta);
        assistant_presentation.freeEventSlice(self.alloc, self.events);
    }
};

pub const TranscriptRuntime = struct {
    staged_assistant_tails: std.ArrayList(StagedAssistantTail) = .empty,
    staged_assistant_tails_alloc: ?Allocator = null,
    staged_assistant_tail_id: u64 = 0,
    staged_tail_prefix: StagedTailPrefixState = .{},
    /// The unfinished assistant text and blocks, drawn after the committed rows.
    assistant_tail: std.ArrayList(render_engine.transcript_blocks.TranscriptEntry) = .empty,
    /// Per-block paused previews for oversized provisional tail tables and code blocks.
    tail_block_previews: render_engine.transcript_blocks.TailBlockPreviewState = .{},
    /// How the unfinished last line of `assistant_tail` wraps. The interactive
    /// TUI uses `.closed` so partial words and live rewrapping show immediately;
    /// `fx ask` uses `.open` to preserve its decided wrap hold.
    tail_last_line: render_engine.transcript_blocks.LastLine = .closed,
    stdout_file: std.Io.File = std.Io.File.stdout(),
    test_frame_sink: if (@import("builtin").is_test) ?render_engine.terminal_diff.FrameSink else void = if (@import("builtin").is_test) null else {},
    /// Plants the bug the resumed fill's busy-frame law must catch: every
    /// recovering frame defers, writes no row, flips a mark in the area's
    /// top row, and asks for another frame, so the screen changes on each
    /// frame and nothing moves (`src/ui/resize_tests.zig` "the resumed
    /// fill's busy-frame law catches frames that change the screen but make
    /// no progress"; `tests/tla/flow_ledger/FlowLedger.tla`
    /// mutant_defer_forever).
    test_plant_busy_flip: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
    test_plant_busy_phase: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) false else {},
    /// Planted bugs for the kept presentation states and the frame's kept
    /// proof, which only test-build checks catch (`src/ui/resize_tests.zig`
    /// "the prefix oracle catches a wrong kept presentation state …", "the
    /// test-build check catches a kept proof …"): `.proof_slot` saves a
    /// wrong state in `FlowBoundaries.proof`, `.receipt_slot` makes the
    /// receipt's copy wrong when a recovering commit takes it, and
    /// `.wrong_proof` makes the frame's kept proof answer one row off.
    test_plant_kept: if (@import("builtin").is_test) enum { none, proof_slot, receipt_slot, wrong_proof } else void = if (@import("builtin").is_test) .none else {},
    /// A busy terminal for tests (`transcript_io.TestTty`): the one tty
    /// writer writes to it instead of `stdout_file`.
    test_tty: if (@import("builtin").is_test) ?*transcript_io.TestTty else void = if (@import("builtin").is_test) null else {},
    /// The reset replays whose flow's last row lands on the transcript area's
    /// last row, with a line feed of its own after it, where the cursor stays
    /// on that row (FXC-3766): tests check that their chains reach the case.
    test_replays_ending_on_area_bottom: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    /// The frames that find their append base at a line end the stable
    /// anchor's cursor still owes (FXC-4077), whether or not they then
    /// append: tests check that their chains reach the case.
    test_append_bases_at_owed_line_end: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    /// The first stable commits after the flow was unwritten that leave rows
    /// above the view still owed (FXC-4058): tests check that their chains
    /// reach the case.
    test_first_commits_owing_rows: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    sync_updates_enabled: bool = true,
    history_reset_uses_ris: bool = false,
    /// How the frames show the cells fx owns. The frame builder and the
    /// screen proof's expected rows both read it, so the proof compares the
    /// shadow with what the frame writes (`frame_surface.presentedStyle`).
    frame_presentation: render_engine.frame_builder.FramePresentation = .styled,
    layout: Layout = undefined,
    cursor_row: u16 = 1,
    cursor_col: u16 = 1,
    /// Top terminal row owned by fx. Rows above this contain pre-fx scrollback
    /// and must not be touched by fx repaint logic.
    /// Initialized to the cursor row captured at `initViewport`, and
    /// decreased as the transcript scrolls until it reaches row 1.
    viewport_top_row: u16 = 1,
    /// First row fx is allowed to clear or repaint. This is set after
    /// launch-time reservation has created fx-owned rows. Rows above it
    /// belong to pre-fx terminal content and must not be touched by
    /// resize/layout repair.
    owned_top_row: u16 = 1,
    /// Set when a resize leaves no drawable rows below `owned_top_row`.
    /// The next successful repaint uses natural terminal scroll to
    /// compact older visible rows into scrollback before drawing the
    /// latest fx frame.
    pending_scroll_compact: bool = false,
    /// Minimum body rows fx should keep available for the visible
    /// viewport. Startup sets this to the welcome banner height so a
    /// later resize cannot leave the renderer with a partial banner
    /// band and stale resize-reflow cells above it.
    min_visible_viewport_rows: u16 = 0,
    /// Resize-only guard rows to clear above `viewport_top_row` on the
    /// next replay. Real terminals can reflow old fx cells just above
    /// the logical band during a drag; this lets the settled pass erase
    /// that residue without widening normal streaming paints.
    reflow_clear_guard_rows: u16 = 0,
    /// Signed cursor displacement measured across the current settled
    /// resize. Positive rows entered history; negative rows returned.
    resize_history_row_delta: ?i32 = null,
    /// Pre-paint cursor evidence retained from live geometry through the
    /// matching canonical reset commit.
    pending_resize_observation: ?ResizeObservation = null,
    /// Forces the next viewport diff paint to start from a real terminal
    /// clear. This is reserved for resize/reflow repair; normal streamed
    /// token paints must diff in place so cleared frames do not enter
    /// terminal scrollback.
    viewport_clear_pending: bool = false,
    /// A settled terminal resize needs a canonical repaint from row one.
    /// It remains pending until the reset frame commits successfully.
    terminal_reset_pending: bool = false,
    render_requests: render_request.RenderRequestState = .{},
    /// The input poll of the frame being built, for work a frame may give up
    /// when a key waits: a screen proof that feeds a long flow
    /// (`screenProofWire`). Null between frames.
    frame_checkpoint: ?*build_checkpoint.BuildCheckpoint = null,
    /// Set after the frame commit path has successfully written and fed
    /// a frame. Resize-time invalid terminal dimensions before this point
    /// still use the startup error path.
    has_committed_frame: bool = false,
    committed_frame_layout: render_engine.frame_layout.CommittedLayoutSnapshot = .{},
    /// A reprint skipped while a surface opens is owed to the next plain composer frame.
    footer_close_reset_owed: bool = false,
    transcript_commit_state: TranscriptCommitState = .invalid,
    /// What the last terminal reset set aside for the next commit.
    reset_kept_flow: ?ResetKeptFlow = null,
    /// A partial scroll may have moved rows into terminal history already.
    /// No ordinary repaint may run until the remaining rows are committed.
    pending_session_scrollback_handoff: ?struct {
        remaining_rows: u16,
        total_rows: u16,
        terminal_cols: u16,
        terminal_rows: u16,
    } = null,
    publication_projection_invalid: bool = false,
    /// True while the terminal reports zero, unreadable, or too-small
    /// dimensions after the first committed frame. Normal painters stay
    /// idle until a valid resize clears this flag.
    terminal_dimensions_invalid: bool = false,
    /// The transcript content this runtime shows. Drawing state stays on
    /// the runtime itself.
    notebook: TranscriptNotebook = .{},
    /// Viewer state used only while Ctrl-O owns the alternate screen.
    /// The compact transcript keeps its independent viewport selection.
    full_transcript: transcript_presentation.State = .{},
    full_transcript_open_content_revision: ?u64 = null,
    full_transcript_open_cols: u16 = 0,
    full_transcript_open_rows: u16 = 0,
    full_transcript_page_load: full_transcript_worker.Load = .{},
    full_transcript_window_load: full_transcript_worker.WindowLoad = .{},
    full_transcript_page_anchor: full_transcript_page.Anchor = .tail,
    /// The older compaction cycle Ctrl+O shows, replayed from the session
    /// log. One is held at a time. The cycle the newest pages join stays
    /// while Ctrl+O is closed, trimmed to what the newest page shows, so
    /// Ctrl+O opens without reading the log.
    transcript_archive: ?TranscriptArchive = null,
    /// Counts the changes that make a cycle read from the log stale: a
    /// compaction, a resume, a drop of the previous cycle, a clear. The app
    /// installs a background read only at the generation it started at.
    transcript_archive_generation: u64 = 0,
    /// The generation whose joined cycle could not stay trimmed, which the
    /// newest page then reads only while Ctrl+O is open.
    transcript_archive_prewarm_spent: ?u64 = null,
    /// Whether the session log holds compaction cycles older than these
    /// entries for Ctrl+O to page into. The app sets it.
    transcript_archive_available: bool = false,
    /// The cycle a Ctrl+O page needs (`Archive.back`), for the app to load.
    transcript_archive_request: ?u32 = null,
    /// The last older cycle Ctrl+O asked the log for could not be read. The
    /// footer says so until a cycle loads or the view resets.
    transcript_archive_failed: bool = false,
    /// The cycle whose read last ended with nothing to install, because it
    /// failed or a damaged line hid it. The newest pages show the held
    /// entries without it, so an opening Ctrl+O does not ask for it again
    /// and again; closing Ctrl+O, a change of the cycles, or the cycle
    /// loading clears it.
    transcript_archive_unread_back: ?u32 = null,
    /// A Ctrl+O read stopped at a damaged session log line, so some older
    /// turns are missing; the viewer footer says so. The line stays damaged,
    /// so this lasts until the transcript is cleared, not only while Ctrl+O
    /// is open: reopening it can reuse a page without reading the log.
    transcript_archive_damaged: bool = false,
    /// Which entry of the requested cycle Ctrl+O lands on once it loads.
    transcript_archive_boundary: ?ArchiveLanding = null,
    /// The page store index Ctrl+O lands on once the whole cycle loads, for
    /// a move into the part a trimmed cycle let go.
    transcript_archive_land_index: ?usize = null,
    full_transcript_installed_page: ?InstalledFullTranscriptPage = null,
    full_transcript_installed_page_retired: bool = false,
    full_transcript_failed_request: ?full_transcript_page.Request = null,
    full_transcript_failure_pending: bool = false,
    full_transcript_open_request: ?full_transcript_page.Request = null,
    full_transcript_restore_open_pending: bool = false,
    full_transcript_prepared_page_visible: bool = false,
    /// The renderer's state after the entries of finished turns, reused by
    /// the next preparation when those entries are unchanged
    /// (`frozen_prefix.zig`).
    frozen_prefix: frozen_prefix.FrozenPrefix = .{},
    /// Set on the mutation shadows cloned from a runtime: they read and fill
    /// the runtime's frozen prefix instead of their own.
    frozen_prefix_source: ?*frozen_prefix.FrozenPrefix = null,
    /// Set on the mutation shadows cloned from a runtime: they read the
    /// runtime's projection memo and never change it.
    derived_source: ?*derived.Derived = null,
    /// The transcript window, when it decides what the transcript holds
    /// (`transcript_window_shell.zig`). Mutation shadows never carry it.
    transcript_window: ?transcript_window_shell.Shell = null,
    /// When enabled, compact transcript tool groups render only their summary
    /// header while the full transcript retains every individual tool call.
    collapse_tool_calls: bool = false,
    /// The folder the session's tools resolve a relative path in, which a
    /// live call's relative resolved path (`ToolDetailRecord.resolved_path`)
    /// is in. The app owns it and keeps it while the transcript lives; null
    /// when it has none.
    file_link_root: ?[]const u8 = null,
    /// The folder a saved call's relative resolved path is in while a resumed
    /// session replays: the workspace, when every turn ran in it. Null when
    /// the turns may have run in another workspace, whose paths would name
    /// other files here, so the record keeps the path relative and its row
    /// has no link. The app owns it and sets it only for the replay.
    saved_calls_root: ?[]const u8 = null,
    painting: bool = false,
    /// Renderer-local cache state set by transcript mutations. The same
    /// mutation must request `.transcript`; this flag never authorizes a
    /// frame on its own.
    transcript_band_dirty: bool = false,
    /// False until the first non-empty viewport paint has established
    /// fx's transcript band. Before that point transcript writes are
    /// model updates only: emitting scroll newlines would move pre-fx
    /// shell rows before the renderer has had a chance to respect
    /// `viewport_top_row`.
    has_painted_transcript: bool = false,
    /// No row of the flow is on this terminal yet: the viewport just started
    /// on it (`initViewportWithReservedRows`, at launch), a resumed flow was
    /// installed (startup, the picker, a session switch, the relaunch after
    /// an update), since a switch's reset cleared the screen and its
    /// scrollback, or the transcript was cleared for a fresh session
    /// (`transcript_store.clearTranscript`, `/new`), whose old rows went to
    /// scrollback first. The flow's first frame paints the live view and owes every
    /// row above it; later frames write those rows a slice at a time
    /// (`tests/tla/flow_ledger/FlowLedger.tla` Init: `ledger = 0`;
    /// SessionSwitch).
    flow_unwritten: bool = false,
    /// The most history bytes one frame writes while rows are owed. Null uses
    /// `FX_TEST_HISTORY_SLICE_BYTES` (resolved once on viewport init) or
    /// `history_bytes_per_frame`. Tests may assign it directly so a short
    /// history takes many slices.
    history_slice_bytes: ?usize = null,
    footer_viewport: footer_viewport_runtime.FooterViewport = .{},
    extra_input_rows: u16 = 0,
    footer_reserved_base_rows: u16 = 3,
    command_output_render: CommandOutputRenderPolicy = .{},
    shimmer_active: bool = false,
    shimmer_is_overlay: bool = false,
    /// The last committed footer showed a loading marker, which needs frames.
    loading_marker_active: bool = false,
    paint_trace: PaintTraceState = .{},
    last_visible_transcript_top_row: u16 = 1,
    last_visible_transcript_start_line: usize = 0,
    last_visible_transcript_partial_skip_rows: u16 = 0,
    last_visible_transcript_split_active: bool = false,
    last_visible_transcript_split_prefix_lines: usize = 0,
    last_visible_transcript_split_suffix_start_line: usize = 0,
    last_visible_transcript_last_row: u16 = 0,
    last_visible_transcript_last_row_blank: bool = false,
    last_visible_transcript_tail_kind: ?TranscriptBlockKind = null,
    last_viewport_selection: ?ViewportSelection = null,
    /// Detached alternate-screen views may request the ordinary compact
    /// transcript at a stable distance from its tail. Inline chat leaves this
    /// unset and keeps the existing viewport policy.
    tail_viewport_request: ?viewport_selection.TailViewportPolicy = null,
    tail_viewport_resolution: ?viewport_selection.TailOffsetResolution = null,
    last_paint_bottom_reserved_rows: u16 = 0,
    /// Frame-scoped reply area height above the footer and active status rows,
    /// used to freeze oversized table/code previews (`tests/tla/assistant_stream/BlockHandoff.tla`).
    tail_preview_max_rows: ?u16 = null,
    replaceable_row: u16 = 1,
    /// In-process terminal shadow used as the previous state for cell diffs.
    /// Bootstrap enables it unconditionally; FX_TRACE dumps it at synchronized
    /// update boundaries.
    shadow_vt: ?*vt_emulator.Grid = null,
    shadow_vt_alloc: ?Allocator = null,
    /// Bytes the terminal must get before any other byte, such as the rest
    /// of a cut frame's cleanup a busy terminal did not take.
    terminal_owed: transcript_io.OwedBytes = .{},
    /// Keep what the terminal holds while a frame's tail is owed
    /// (`OwedBytes.held`), for fx ask, whose restart after a suspend reads
    /// it (`firstRowTerminalLacks`).
    keeps_held_screen: bool = false,
    /// The tool images the transcript shows, for the terminal to draw.
    inline_images: inline_images.Screen = .{},
    /// The first bytes of a full-screen paint a busy terminal cut, up to the
    /// last row it took whole; empty when no cut paint waits
    /// (`writeScreenFrame`).
    screen_paint_cut: std.ArrayList(u8) = .empty,
    /// Detached presentations share a physical terminal shadow with their
    /// owning surface, but retain independent transcript commit state.
    /// This allocator releases that commit state without claiming ownership
    /// of the shared shadow grid.
    detached_commit_alloc: ?Allocator = null,
    ui_observer: render_engine.ui_observer.UiObserver = .{},

    pub noinline fn init() TranscriptRuntime {
        var result: TranscriptRuntime = .{
            .notebook = .{ .compact_transcript_source_cache = undefined },
        };
        for (&result.notebook.compact_transcript_source_cache.entries) |*entry| {
            entry.* = null;
        }
        result.notebook.compact_transcript_source_cache.next_replacement = 0;
        return result;
    }

    pub fn enableShadowVt(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_io.enableShadowVt(self, alloc);
    }

    pub fn disableShadowVt(self: *TranscriptRuntime) void {
        return transcript_io.disableShadowVt(self);
    }

    pub fn bindDetachedCommitAllocator(
        self: *TranscriptRuntime,
        alloc: Allocator,
    ) void {
        std.debug.assert(self.shadow_vt == null);
        self.detached_commit_alloc = alloc;
    }

    /// Ends the full-detail loads and waits for their threads. They read
    /// saved results through the session store, so they must stop before a
    /// process exit closes it under them.
    pub fn stopBackgroundLoads(self: *TranscriptRuntime) void {
        self.full_transcript_window_load.cancelActive();
        self.full_transcript_page_load.cancelActive();
        self.full_transcript_window_load.deinit();
        self.full_transcript_page_load.deinit();
    }

    /// Puts `slot`'s transcript on the screen and keeps the one that was
    /// attached in `slot`. Never runs mid-paint or during a scrollback
    /// handoff. A caller that changes which agent is on screen requests a
    /// terminal reset before the next paint; a caller that swaps a hidden
    /// transcript in to handle its events swaps it back before painting.
    pub fn swapSlot(self: *TranscriptRuntime, slot: *TranscriptSlot) void {
        std.debug.assert(!self.painting);
        std.debug.assert(self.pending_session_scrollback_handoff == null);
        inline for (transcript_slot_fields) |name| {
            std.mem.swap(@FieldType(TranscriptRuntime, name), &@field(self, name), &@field(slot, name));
        }
    }

    /// Frees a transcript that is not on screen.
    pub fn deinitSlot(slot: *TranscriptSlot, alloc: Allocator) void {
        var holder: TranscriptRuntime = .{};
        holder.swapSlot(slot);
        holder.deinit(alloc);
    }

    /// Stages an assistant tail on an off-screen `TranscriptSlot`.
    pub fn stageSlotAssistantTail(slot: *TranscriptSlot, alloc: Allocator, events: []assistant_presentation.Event) u64 {
        var holder: TranscriptRuntime = .{};
        holder.swapSlot(slot);
        defer holder.swapSlot(slot);
        return holder.stageAssistantTail(alloc, events);
    }

    pub fn deinit(self: *TranscriptRuntime, alloc: Allocator) void {
        self.disableShadowVt();
        self.terminal_owed.deinit();
        self.inline_images.deinit(alloc);
        self.screen_paint_cut.deinit(alloc);
        self.full_transcript_window_load.deinit();
        self.full_transcript_page_load.deinit();
        self.discardInstalledFullTranscriptPage();
        self.notebook.compact_transcript_source_cache.deinit(alloc);
        self.frozen_prefix.deinit();
        self.notebook.derived.deinit();
        if (self.transcript_window) |*window| window.deinit(alloc);
        self.discardTranscriptArchive();
        self.notebook.lifecycle_state.deinit(alloc);
        for (self.notebook.tool_details.items) |*detail| detail.deinit(alloc);
        self.notebook.tool_details.deinit(alloc);
        self.notebook.transcript.deinit(alloc);
        for (self.notebook.folded_command_blocks.items) |*block| block.deinit(alloc);
        self.notebook.folded_command_blocks.deinit(alloc);
        for (self.notebook.command_output_blocks.items) |*block| block.deinit(alloc);
        self.notebook.command_output_blocks.deinit(alloc);
        for (self.notebook.entries.items) |*entry| entry.deinit(alloc);
        self.notebook.entries.deinit(alloc);
        self.transcript_commit_state.deinit(alloc);
        self.dropResetKeptFlow(alloc);
        self.footer_viewport.deinit(alloc);
        self.ui_observer.deinit(alloc);
        if (debug_trace.isScopeEnabled("transcript")) {
            const shown_entries = self.assistant_tail.items.len;
            var staged_events: usize = 0;
            for (self.staged_assistant_tails.items) |staged| staged_events += staged.events.len;
            if (shown_entries > 0 or staged_events > 0) {
                debug_trace.logf(
                    "transcript",
                    "assistant tail dropped kind=assistant_tail size={d} staged_events={d} reason=deinit",
                    .{ shown_entries, staged_events },
                );
            }
        }
        self.discardStagedAssistantTail();
        if (self.staged_assistant_tails_alloc) |list_alloc| {
            self.staged_assistant_tails.deinit(list_alloc);
            self.staged_assistant_tails_alloc = null;
        }
        transcript_store.freeAssistantTail(self, alloc);
    }

    /// Holds the assistant tail until the pacer reaches it, and returns its id.
    /// Takes ownership of `events`. Appends to a bounded FIFO, dropping the oldest on overflow.
    pub fn stageAssistantTail(self: *TranscriptRuntime, alloc: Allocator, events: []assistant_presentation.Event) u64 {
        return self.stageAssistantTailUpdate(alloc, .replace, &.{}, events);
    }

    /// Holds an assistant tail update (`.replace`, `.staged_start`, or
    /// `.staged_extend`) until the next frame applies it, returning its id.
    /// Takes ownership of `prefix_delta` and `events`.
    pub fn stageAssistantTailUpdate(
        self: *TranscriptRuntime,
        alloc: Allocator,
        mode: assistant_presentation.AssistantTailMode,
        prefix_delta: []u8,
        events: []assistant_presentation.Event,
    ) u64 {
        self.staged_assistant_tail_id += 1;
        const id = self.staged_assistant_tail_id;
        if (self.staged_assistant_tails.items.len >= max_staged_assistant_tails) {
            self.evictOldestStagedAssistantTail();
        }
        const list_alloc = self.staged_assistant_tails_alloc orelse alloc;
        self.staged_assistant_tails.append(list_alloc, .{
            .id = id,
            .mode = mode,
            .prefix_delta = prefix_delta,
            .events = events,
            .alloc = alloc,
        }) catch |err| {
            const events_len = events.len;
            if (prefix_delta.len > 0) alloc.free(prefix_delta);
            assistant_presentation.freeEventSlice(alloc, events);
            debug_trace.logf(
                "transcript",
                "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=append_failed err={s} tail_id={d}",
                .{ events_len, @errorName(err), id },
            );
            return id;
        };
        if (self.staged_assistant_tails_alloc == null) self.staged_assistant_tails_alloc = list_alloc;
        return id;
    }

    fn evictOldestStagedAssistantTail(self: *TranscriptRuntime) void {
        const oldest = self.staged_assistant_tails.orderedRemove(0);
        defer oldest.deinit();
        const oldest_len = oldest.events.len;
        if (self.staged_assistant_tails.items.len > 0 and
            self.staged_assistant_tails.items[0].mode == .staged_extend)
        {
            const next = &self.staged_assistant_tails.items[0];
            // Preserve a reset boundary even when the evicted `.staged_start`
            // (or `.replace`) carried no completed prefix bytes yet.
            if (oldest.mode == .staged_start or oldest.mode == .replace) {
                next.mode = .staged_start;
            }
            if (oldest.mode != .replace and oldest.prefix_delta.len > 0) {
                self.mergeEvictedStagedPrefix(oldest, next);
            }
        }
        debug_trace.logf(
            "transcript",
            "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=queue_full tail_id={d} cap={d}",
            .{ oldest_len, oldest.id, max_staged_assistant_tails },
        );
    }

    /// Merges `oldest.prefix_delta` ahead of `next.prefix_delta` while bounding
    /// the combined slice to `notebook.max_transcript_bytes` (`RULES.md` R3.7).
    /// Logs dropped bytes on cap trim or allocation failure (`RULES.md` R3.1, R3.8).
    fn mergeEvictedStagedPrefix(
        self: *TranscriptRuntime,
        oldest: StagedAssistantTail,
        next: *StagedAssistantTail,
    ) void {
        const cap = self.notebook.max_transcript_bytes;
        const older = oldest.prefix_delta;
        const newer = next.prefix_delta;
        if (cap > 0 and newer.len >= cap) {
            const cut = transcript_store.safePrefixTrimStart(newer, cap);
            if (cut > 0) {
                const kept = next.alloc.dupe(u8, newer[cut..]) catch |err| {
                    debug_trace.logf(
                        "transcript",
                        "staged assistant tail prefix dropped kind=staged_assistant_tail size={d} reason=overflow_merge_failed err={s} tail_id={d}",
                        .{ older.len, @errorName(err), oldest.id },
                    );
                    return;
                };
                next.alloc.free(newer);
                next.prefix_delta = kept;
            }
            debug_trace.logf(
                "transcript",
                "staged assistant tail prefix trimmed kind=staged_assistant_tail size={d} cap_bytes={d} reason=max_transcript_bytes tail_id={d}",
                .{ older.len +| cut, cap, oldest.id },
            );
            return;
        }

        const older_cut = if (cap > 0 and older.len +| newer.len > cap)
            transcript_store.safePrefixTrimStart(older, cap - newer.len)
        else
            0;
        const kept_older = older[older_cut..];
        const merged = next.alloc.alloc(u8, kept_older.len + newer.len) catch |err| {
            debug_trace.logf(
                "transcript",
                "staged assistant tail prefix dropped kind=staged_assistant_tail size={d} reason=overflow_merge_failed err={s} tail_id={d}",
                .{ older.len, @errorName(err), oldest.id },
            );
            return;
        };
        @memcpy(merged[0..kept_older.len], kept_older);
        @memcpy(merged[kept_older.len..], newer);
        if (newer.len > 0) next.alloc.free(newer);
        next.prefix_delta = merged;
        if (older_cut > 0) {
            debug_trace.logf(
                "transcript",
                "staged assistant tail prefix trimmed kind=staged_assistant_tail size={d} cap_bytes={d} reason=max_transcript_bytes tail_id={d}",
                .{ older_cut, cap, oldest.id },
            );
        }
    }

    fn foldSkippedStagedTails(self: *TranscriptRuntime, alloc: Allocator, count: usize) void {
        for (self.staged_assistant_tails.items[0..count]) |older| {
            defer older.deinit();
            transcript_store.applyStagedTailPrefixOnly(self, alloc, older.mode, older.prefix_delta) catch |err| {
                debug_trace.logf(
                    "transcript",
                    "staged assistant tail prefix dropped kind=staged_assistant_tail size={d} reason=fold_failed err={s} tail_id={d}",
                    .{ older.prefix_delta.len, @errorName(err), older.id },
                );
            };
        }
    }

    /// The pacer reports a due tail: its events become the transcript's tail,
    /// and any staged entries with a smaller id have their staged prefix deltas
    /// folded in order and are freed.
    pub fn applyStagedAssistantTail(self: *TranscriptRuntime, alloc: Allocator, id: u64) void {
        var match_idx: ?usize = null;
        var drop_count: usize = 0;
        for (self.staged_assistant_tails.items, 0..) |entry, idx| {
            if (entry.id < id) {
                drop_count = idx + 1;
            } else if (entry.id == id) {
                match_idx = idx;
                break;
            } else {
                break;
            }
        }

        if (match_idx) |idx| {
            const matched = self.staged_assistant_tails.items[idx];
            if (matched.mode == .staged_extend) {
                self.foldSkippedStagedTails(alloc, idx);
            } else {
                for (self.staged_assistant_tails.items[0..idx]) |older| older.deinit();
            }
            const remaining = self.staged_assistant_tails.items.len - (idx + 1);
            if (remaining > 0) {
                @memmove(
                    self.staged_assistant_tails.items[0..remaining],
                    self.staged_assistant_tails.items[idx + 1 ..],
                );
            }
            self.staged_assistant_tails.items.len = remaining;
            defer matched.deinit();
            self.applyStagedEntry(alloc, matched);
            return;
        }

        if (drop_count > 0) {
            for (self.staged_assistant_tails.items[0..drop_count]) |older| older.deinit();
            const remaining = self.staged_assistant_tails.items.len - drop_count;
            if (remaining > 0) {
                @memmove(
                    self.staged_assistant_tails.items[0..remaining],
                    self.staged_assistant_tails.items[drop_count..],
                );
            }
            self.staged_assistant_tails.items.len = remaining;
            debug_trace.logf(
                "transcript",
                "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=stale_id target_id={d}",
                .{ drop_count, id },
            );
        }
    }

    fn applyStagedEntry(self: *TranscriptRuntime, alloc: Allocator, staged: StagedAssistantTail) void {
        if (staged.mode == .replace) {
            self.applyStagedEvents(alloc, staged.events);
            return;
        }
        const entries = transcript_store.tailEntriesFromEvents(alloc, staged.events) catch |err| {
            debug_trace.logf(
                "transcript",
                "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=apply_failed err={s}",
                .{ staged.events.len, @errorName(err) },
            );
            transcript_store.clearAssistantTail(self, alloc);
            return;
        };
        transcript_store.applyStagedTailUpdate(self, alloc, staged.mode, staged.prefix_delta, entries) catch |err| {
            debug_trace.logf(
                "transcript",
                "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=prefix_apply_failed err={s}",
                .{ staged.prefix_delta.len, @errorName(err) },
            );
            transcript_store.clearAssistantTail(self, alloc);
            return;
        };
        debug_trace.logf("transcript", "assistant tail applied entries={d}", .{self.assistant_tail.items.len});
    }

    fn applyStagedEvents(self: *TranscriptRuntime, alloc: Allocator, events: []const assistant_presentation.Event) void {
        const entries = transcript_store.tailEntriesFromEvents(alloc, events) catch |err| {
            debug_trace.logf(
                "transcript",
                "staged assistant tail dropped kind=staged_assistant_tail size={d} reason=apply_failed err={s}",
                .{ events.len, @errorName(err) },
            );
            transcript_store.clearAssistantTail(self, alloc);
            return;
        };
        debug_trace.logf("transcript", "assistant tail applied entries={d}", .{entries.len});
        transcript_store.setAssistantTail(self, alloc, entries);
    }

    /// A committed append or a cancel drops the tail that showed before it.
    pub fn clearAssistantTail(self: *TranscriptRuntime, alloc: Allocator) void {
        transcript_store.clearAssistantTail(self, alloc);
    }

    /// A cancelled turn keeps the text and received block rows, as committed entries.
    pub fn freezeAssistantTail(self: *TranscriptRuntime, alloc: Allocator, reason: []const u8) !void {
        if (self.tail_block_previews.pausedBlock()) |paused| {
            if (self.staged_assistant_tails.items.len > 0) {
                const latest = self.staged_assistant_tails.items[self.staged_assistant_tails.items.len - 1];
                const prefix: usize = @intFromBool(self.staged_tail_prefix.active);
                if (latest.mode != .staged_start and latest.prefix_delta.len == 0 and paused.index >= prefix and
                    stagedMatchesPausedTail(self.assistant_tail.items[prefix..], latest.events, paused.index - prefix, paused.kind))
                {
                    self.applyStagedAssistantTail(alloc, latest.id);
                }
            }
        }
        try transcript_store.freezeAssistantTail(self, alloc, reason);
        self.discardStagedAssistantTail();
    }

    fn stagedMatchesPausedTail(
        current: []const render_engine.transcript_blocks.TranscriptEntry,
        candidate: []const assistant_presentation.Event,
        paused_index: usize,
        paused_kind: render_engine.transcript_blocks.TailBlockPreviewState.PreviewKind,
    ) bool {
        if (current.len != candidate.len or paused_index >= current.len) return false;
        for (current[0..paused_index], candidate[0..paused_index]) |lhs, rhs| {
            switch (lhs) {
                .assistant_turn => |turn| switch (rhs) {
                    .text => |text| if (!std.mem.eql(u8, turn.segments.text.items, text)) return false,
                    else => return false,
                },
                .assistant_thematic_rule => if (rhs != .thematic_rule) return false,
                .assistant_table => |tbl| switch (rhs) {
                    .table => |cand_tbl| if (tbl.table.column_count != cand_tbl.column_count or tbl.table.rows.len != cand_tbl.rows.len) return false,
                    else => return false,
                },
                .assistant_code_block => |cb| switch (rhs) {
                    .code_block => |cand_cb| if (!std.mem.eql(u8, cb.block.language, cand_cb.language) or !std.mem.eql(u8, cb.block.code, cand_cb.code)) return false,
                    else => return false,
                },
                else => return false,
            }
        }
        return switch (paused_kind) {
            .assistant_table => switch (current[paused_index]) {
                .assistant_table => |cur| switch (candidate[paused_index]) {
                    .table => |cand| blk: {
                        if (cur.table.column_count != cand.column_count) break :blk false;
                        if (cur.table.rows.len == 0 or cand.rows.len < cur.table.rows.len) break :blk false;
                        const cur_hdr = cur.table.rows[0].cells;
                        const cand_hdr = cand.rows[0].cells;
                        if (cur_hdr.len != cand_hdr.len) break :blk false;
                        for (cur_hdr, cand_hdr) |a, b| {
                            if (!std.mem.eql(u8, a, b)) break :blk false;
                        }
                        break :blk true;
                    },
                    else => false,
                },
                else => false,
            },
            .assistant_code_block => switch (current[paused_index]) {
                .assistant_code_block => |cur| switch (candidate[paused_index]) {
                    .code_block => |cand| std.mem.eql(u8, cur.block.language, cand.language) and
                        cand.code.len >= cur.block.code.len and
                        std.mem.startsWith(u8, cand.code, cur.block.code),
                    else => false,
                },
                else => false,
            },
        };
    }

    pub fn discardStagedAssistantTail(self: *TranscriptRuntime) void {
        for (self.staged_assistant_tails.items) |staged| staged.deinit();
        self.staged_assistant_tails.clearRetainingCapacity();
    }

    /// None of the flow is on this terminal yet: fx just started, a resumed
    /// flow was installed, a reset clears the terminal, or the terminal took
    /// only part of the flow's first frame, which writes no history row. Its
    /// rows reach the terminal with the first stable commit, which ends the
    /// fact; a stable anchor without a reset means they are there, so nothing
    /// is owed for them.
    fn flowStartsUnwritten(self: *const TranscriptRuntime) bool {
        if (!self.flow_unwritten) return false;
        return self.terminal_reset_pending or self.transcript_commit_state != .stable;
    }

    pub fn committedRowProvenance(
        self: *const TranscriptRuntime,
    ) []const transcript_blocks.RowProvenance {
        return switch (self.transcript_commit_state) {
            .invalid => &.{},
            .stable => |anchor| anchor.row_provenance,
            .recovering => |receipt| receipt.row_provenance,
        };
    }

    pub fn beginPaint(self: *TranscriptRuntime) usize {
        std.debug.assert(!self.painting);
        self.painting = true;
        return self.notebook.transcript.items.len;
    }

    pub fn endPaint(self: *TranscriptRuntime, entry_len: usize) void {
        self.painting = false;
        const exit_len = self.notebook.transcript.items.len;
        if (exit_len != entry_len) {
            debug_trace.logf("paint", "transcript mutated during paint: entry_len={d} exit_len={d}", .{ entry_len, exit_len });
        }
    }

    pub fn beginPaintSilent(self: *TranscriptRuntime) void {
        std.debug.assert(!self.painting);
        self.painting = true;
    }

    pub fn endPaintSilent(self: *TranscriptRuntime) void {
        self.painting = false;
    }

    pub fn assertCanMutateTranscript(self: *TranscriptRuntime) !void {
        if (@import("builtin").is_test and self.painting) return error.PaintGuardViolated;
        std.debug.assert(!self.painting);
    }

    /// Column width the transcript store wraps content to. The store reads the
    /// width only through this method, so the layout stays its single owner.
    pub fn transcriptWrapCols(self: *const TranscriptRuntime) u16 {
        return self.layout.cols;
    }

    /// Moves the cursor and viewport to the owned top row after the transcript
    /// store clears its content, and returns that row.
    pub fn resetTranscriptViewport(self: *TranscriptRuntime) u16 {
        const owned_top = self.owned_top_row;
        self.cursor_row = owned_top;
        self.cursor_col = 1;
        self.viewport_top_row = owned_top;
        self.pending_scroll_compact = false;
        return owned_top;
    }

    /// Forgets what was painted, so the next paint starts at `top_row`, or at
    /// the owned top row when `top_row` is null.
    pub fn resetPaintedTranscriptView(self: *TranscriptRuntime, top_row: ?u16) void {
        self.pending_scroll_compact = false;
        self.has_painted_transcript = false;
        self.last_visible_transcript_top_row = top_row orelse self.owned_top_row;
        self.last_visible_transcript_start_line = 0;
        self.last_visible_transcript_partial_skip_rows = 0;
        self.last_visible_transcript_split_active = false;
        self.last_visible_transcript_split_prefix_lines = 0;
        self.last_visible_transcript_split_suffix_start_line = 0;
        self.last_viewport_selection = null;
    }

    /// Copies the screen state a detached transcript build starts from.
    pub fn adoptTranscriptView(self: *TranscriptRuntime, source: *const TranscriptRuntime) void {
        self.layout = source.layout;
        self.cursor_row = source.cursor_row;
        self.cursor_col = source.cursor_col;
        self.owned_top_row = source.owned_top_row;
        self.viewport_top_row = source.viewport_top_row;
        self.replaceable_row = source.replaceable_row;
        self.command_output_render = source.command_output_render;
        self.collapse_tool_calls = source.collapse_tool_calls;
        self.tail_last_line = source.tail_last_line;
        self.file_link_root = source.file_link_root;
        self.saved_calls_root = source.saved_calls_root;
        self.full_transcript = source.full_transcript;
        self.transcript_band_dirty = source.transcript_band_dirty;
    }

    /// Takes the screen state a committed detached transcript build ended at.
    pub fn adoptCommittedTranscriptView(self: *TranscriptRuntime, source: *const TranscriptRuntime) void {
        self.command_output_render = source.command_output_render;
        self.full_transcript = source.full_transcript;
        self.replaceable_row = source.replaceable_row;
        self.cursor_row = source.cursor_row;
        self.cursor_col = source.cursor_col;
        self.transcript_band_dirty = source.transcript_band_dirty;
    }

    /// The flow committed to the terminal, or null when nothing is committed.
    pub fn committedTranscriptFlow(self: *const TranscriptRuntime) ?[]const u8 {
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => |anchor| anchor.flow,
            .recovering => |receipt| receipt.flow,
        };
    }

    /// The committed entries' prefix of the committed flow, stopping before
    /// any provisional tail so an append does not look like a rewrite.
    pub fn committedTranscriptFlowBeforeTail(self: *const TranscriptRuntime) ?[]const u8 {
        const flow = self.committedTranscriptFlow() orelse return null;
        const identity = self.committedRetentionIdentity() orelse return flow;
        return flowPrefixBeforeTail(flow, identity.lines);
    }

    /// How much of a recovering commit's flow is materialized, or null when
    /// no recovery is in progress.
    pub fn committedPublicationLimit(self: *const TranscriptRuntime) ?usize {
        return switch (self.transcript_commit_state) {
            .recovering => |receipt| receipt.materialized_flow_len,
            .stable, .invalid => null,
        };
    }

    pub fn commandOutputRender(self: *const TranscriptRuntime) CommandOutputRenderPolicy {
        return self.command_output_render;
    }

    pub fn transcriptCursorRow(self: *const TranscriptRuntime) u16 {
        return self.cursor_row;
    }

    pub fn transcriptCursorCol(self: *const TranscriptRuntime) u16 {
        return self.cursor_col;
    }

    /// Screen row where the replaceable last line starts.
    pub fn replaceableRow(self: *const TranscriptRuntime) u16 {
        return self.replaceable_row;
    }

    pub fn setReplaceableRow(self: *TranscriptRuntime, row: u16) void {
        self.replaceable_row = row;
    }

    pub fn initBacking(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_store.initBacking(self, alloc);
    }

    pub fn ensurePaintReservation(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_store.ensurePaintReservation(self, alloc);
    }

    pub fn rebuildTranscriptFromRendered(self: *TranscriptRuntime, alloc: Allocator, bytes: []const u8, label: []const u8) !void {
        return transcript_store.rebuildTranscriptFromRendered(self, alloc, bytes, label);
    }

    pub fn replaceableEntryId(self: *const TranscriptRuntime) ?u32 {
        return transcript_store.replaceableEntryId(self);
    }

    pub fn refreshFoldedCommandSummaryIndices(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_store.refreshFoldedCommandSummaryIndices(self, alloc);
    }

    pub fn rebuildTranscriptCacheFromEntries(self: *TranscriptRuntime, alloc: Allocator, label: []const u8) !void {
        return transcript_store.rebuildTranscriptCacheFromEntries(self, alloc, label);
    }

    pub fn rebuildTranscriptCacheAfterStructuredRewrite(self: *TranscriptRuntime, alloc: Allocator, label: []const u8) !void {
        return transcript_store.rebuildTranscriptCacheAfterStructuredRewrite(self, alloc, label);
    }

    pub fn reconcileDetachedInstallSource(
        self: *TranscriptRuntime,
        source: []const u8,
    ) void {
        transcript_store.reconcileDetachedInstallSource(self, source);
    }

    pub fn pruneOrphanedCommandState(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_store.pruneOrphanedCommandState(self, alloc);
    }

    pub fn pruneOrphanedCommandStateAndReport(self: *TranscriptRuntime, alloc: Allocator) !bool {
        return transcript_store.pruneOrphanedCommandStateAndReport(self, alloc);
    }

    pub fn lifecyclePinCount(self: *const TranscriptRuntime) usize {
        return transcript_store.lifecyclePinCount(self);
    }

    pub fn isLifecyclePinned(self: *const TranscriptRuntime, entry_id: u32) bool {
        return transcript_store.isLifecyclePinned(self, entry_id);
    }

    pub fn applyToolLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        return self.applyToolLifecycleWithAnchorPolicy(alloc, event, false);
    }

    pub fn applyToolLifecyclePreservingNormalBufferAnchor(
        self: *TranscriptRuntime,
        alloc: Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        return self.applyToolLifecycleWithAnchorPolicy(alloc, event, true);
    }

    fn applyToolLifecycleWithAnchorPolicy(
        self: *TranscriptRuntime,
        alloc: Allocator,
        event: types.ToolLifecycleEvent,
        preserve_normal_buffer_anchor: bool,
    ) !?types.ToolActivityKind {
        const result = switch (event) {
            .provisional => |provisional| self.applyProvisionalLifecycle(
                alloc,
                provisional.id,
                provisional.presentation_group_id,
                provisional.tool_name,
                provisional.activity_kind,
                provisional.arguments_json,
                provisional.mcp_tool,
                provisional.provider_executed,
                provisional.step_order,
            ),
            .authoritative_started => |started| self.applyAuthoritativeLifecycle(
                alloc,
                started.id,
                started.presentation_group_id,
                started.reconciles_provisional_call_id,
                started.tool_name,
                started.activity_kind,
                // The call's own arguments, as its provisional row and a
                // resumed session keep them, so the row reads the command
                // that core's status line names.
                started.own_arguments_json orelse started.arguments_json,
                started.place_after_current_transcript,
                started.command_placement,
                started.mcp_tool,
                started.step_order,
            ),
            .progress => |progress| self.applyProgressLifecycle(
                alloc,
                progress.id,
                progress.text,
            ),
            .terminal => |terminal| self.applyTerminalLifecycle(
                alloc,
                terminal.id,
                terminal.outcome,
                terminal.result,
                terminal.result_memory,
                terminal.command_artifact_handle,
                terminal.check_found_command_ended,
                terminal.resolved_path,
            ),
            .turn_finished => |finished| self.applyTurnFinishedLifecycle(
                alloc,
                finished,
                preserve_normal_buffer_anchor,
            ),
        } catch |err| {
            traceLifecycleFailure(
                @tagName(event),
                lifecycleEventTurnId(event),
                err,
            );
            return err;
        };
        switch (event) {
            .provisional => |provisional| {
                try self.nameMcpTool(alloc, provisional.id, provisional.mcp_tool);
                try self.keepCancelledSummary(alloc, provisional.id, provisional.cancelled_summary);
            },
            .authoritative_started => |started| {
                try self.nameMcpTool(alloc, started.id, started.mcp_tool);
                try self.keepCancelledSummary(alloc, started.id, started.cancelled_summary);
            },
            else => {},
        }
        debug_trace.eventf(
            "ui_activity",
            "lifecycle_reduced",
            .{},
            "kind={s} turn_id={d} records={d}",
            .{
                @tagName(event),
                lifecycleEventTurnId(event),
                self.notebook.lifecycle_state.recordCount(),
            },
        );
        return result;
    }

    pub fn finishLifecycleBatch(
        self: *TranscriptRuntime,
        alloc: Allocator,
    ) !void {
        const watermark = self.notebook.lifecycle_state.batch_finalized_turn_watermark orelse return;
        const entry_ids = try self.notebook.lifecycle_state.cleanupEntryIds(alloc, watermark);
        defer alloc.free(entry_ids);
        transcript_store.clearLifecyclePinsAtomic(self, alloc, entry_ids) catch |err| {
            traceLifecycleFailure("batch_cleanup", watermark, err);
            return err;
        };
        self.notebook.lifecycle_state.commitCleanup(alloc, watermark);
        try self.syncTranscriptWindow(alloc);
    }

    pub fn activityProjection(
        self: *const TranscriptRuntime,
    ) activity_runtime.ActivityProjection {
        if (self.notebook.worker_status.projection()) |projection| return projection;
        const record = self.notebook.lifecycle_state.focusedRecord() orelse {
            return .none;
        };
        const label = transcript_store.toolStatusEntryLabel(self, record.entry_id) orelse {
            debug_trace.logf(
                "ui_activity",
                "focused lifecycle missing transcript entry turn_id={d} entry_id={d}",
                .{ record.id.turn_id, record.entry_id },
            );
            return .none;
        };
        return .{ .tool_slot = .{
            .entry_id = record.entry_id,
            .fallback_label = label,
            .active = record.phase != .terminal,
            .kind = record.activity_kind,
        } };
    }

    pub fn worker_status_state(self: *TranscriptRuntime) *worker_status.State {
        return &self.notebook.worker_status;
    }

    pub fn focusedToolEntryId(self: *const TranscriptRuntime) ?u32 {
        const record = self.notebook.lifecycle_state.focusedRecord() orelse return null;
        return record.entry_id;
    }

    /// The live pending tool-status entry in the current turn currently
    /// awaiting a file approval for `tool_name` (`"write_file"` or
    /// `"edit_file"`) on `preview_path`. Bounded to active provisional records
    /// in `lifecycle_state`, using `tool_group_projection`'s parsed-argument
    /// path matcher with no fallback to an unrelated target.
    pub fn pendingFileToolEntryId(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        tool_name: []const u8,
        preview_path: []const u8,
    ) ?u32 {
        var matched_entry_id: ?u32 = null;
        var matched_focus_seq: u64 = std.math.maxInt(u64);
        var iterator = self.notebook.lifecycle_state.records.valueIterator();
        while (iterator.next()) |record| {
            if (record.phase != .provisional) continue;
            const detail = self.toolDetailForEntry(record.entry_id) orelse continue;
            if (detail.origin != .live or !detail.streaming or detail.outcome != null or detail.provider_executed) continue;
            if (!tool_group_projection.pendingFileChangeMatchesPreview(
                alloc,
                detail,
                tool_name,
                preview_path,
                self.file_link_root,
                diff_mod.max_encoded_path_bytes,
            )) continue;
            if (matched_entry_id == null or record.focus_seq < matched_focus_seq) {
                matched_entry_id = record.entry_id;
                matched_focus_seq = record.focus_seq;
            }
        }
        return matched_entry_id;
    }

    pub fn focusedToolActivityKind(
        self: *const TranscriptRuntime,
    ) ?types.ToolActivityKind {
        const record = self.notebook.lifecycle_state.focusedRecord() orelse return null;
        return record.activity_kind;
    }

    pub fn toolActivityRecord(
        self: *const TranscriptRuntime,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        return self.notebook.lifecycle_state.record(id);
    }

    pub fn attachCommandOutputEntryForLifecycle(
        self: *TranscriptRuntime,
        lifecycle_id: ?types.ToolLifecycleId,
        command_output_entry_id: u32,
    ) void {
        const id = lifecycle_id orelse return;
        for (self.notebook.tool_details.items) |*detail| {
            if (!command_output_runtime.sameLifecycleId(detail.lifecycle_id, id)) continue;
            if (detail.command_output_entry_id != command_output_entry_id) derived.noteEntryId(&self.notebook, detail.entry_id);
            detail.command_output_entry_id = command_output_entry_id;
            return;
        }
    }

    pub fn toolActivityRecordCount(self: *const TranscriptRuntime) usize {
        return self.notebook.lifecycle_state.recordCount();
    }

    pub fn activeToolActivityCount(self: *const TranscriptRuntime) usize {
        return self.notebook.lifecycle_state.activeCount();
    }

    /// Shows each running tool's final cancelled row at once, with the words
    /// its start sent, while the worker keeps the lifecycle until each tool
    /// settles. Nothing writes these rows again: a late end leaves them as
    /// they are (`applyTerminalLifecycle`, `applyTurnFinishedLifecycle`).
    pub fn presentActiveToolCancellation(
        self: *TranscriptRuntime,
        alloc: Allocator,
    ) !bool {
        const focused = self.notebook.lifecycle_state.focusedRecord() orelse return false;
        const active = try self.notebook.lifecycle_state.collectFallbackRecords(
            alloc,
            focused.id.turn_id,
        );
        defer alloc.free(active);
        if (active.len == 0) return false;

        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |line| alloc.free(line);
            lines.deinit(alloc);
        }
        try lines.ensureTotalCapacity(alloc, active.len);
        for (active) |entry| {
            lines.appendAssumeCapacity(try self.cancelledToolLine(alloc, entry.record.entry_id));
        }
        const updates = try alloc.alloc(transcript_store.LifecycleEntryUpdate, active.len);
        defer alloc.free(updates);
        var detail_starts: std.ArrayList(PendingToolDetailStart) = .empty;
        defer {
            for (detail_starts.items) |*detail_start| detail_start.deinit(alloc);
            detail_starts.deinit(alloc);
        }
        try detail_starts.ensureTotalCapacity(alloc, active.len);
        var missing_detail_count: usize = 0;
        for (active, 0..) |entry, index| {
            if (self.toolDetailForEntry(entry.record.entry_id) == null) {
                missing_detail_count += 1;
            }
            detail_starts.appendAssumeCapacity(try self.prepareToolDetailStart(
                alloc,
                entry.record.entry_id,
                entry.record.id,
                entry.record.tool_name orelse "tool",
                entry.record.activity_kind,
                null,
            ));
            updates[index] = .{
                .entry_id = entry.record.entry_id,
                .bytes = lines.items[index],
            };
        }
        try transcript_store.replacePinnedToolStatusesAtomic(
            self,
            alloc,
            updates,
            missing_detail_count,
            null,
        );
        self.notebook.lifecycle_state.markTurnCancellationPresented(focused.id.turn_id, true);
        self.notebook.lifecycle_state.noteCancelShown(focused.id.turn_id);
        for (active, detail_starts.items) |entry, *detail_start| {
            entry.record.cancellation_presentation = .tool_status;
            self.commitToolDetailStart(
                alloc,
                entry.record.entry_id,
                detail_start,
            );
            self.setToolDetailEnd(entry.record.entry_id, .cancelled, null);
        }
        return true;
    }

    pub fn finalizedToolTurnWatermark(self: *const TranscriptRuntime) u64 {
        return self.notebook.lifecycle_state.finalized_turn_watermark;
    }

    /// Publishes the committed visible transcript before its session state is discarded.
    /// A failed or partial frame leaves the old transcript owned by the caller.
    pub fn sessionScrollbackHandoffPending(self: *const TranscriptRuntime) bool {
        return self.pending_session_scrollback_handoff != null;
    }

    /// Gives up a handoff that still has rows to write, keeping the
    /// transcript, and redraws it. `reason` names why, for the trace.
    pub fn cancelSessionScrollbackHandoff(self: *TranscriptRuntime, reason: []const u8) void {
        const pending = self.pending_session_scrollback_handoff orelse return;
        self.pending_session_scrollback_handoff = null;
        self.resetTranscriptAnchor("session_scrollback_handoff_cancelled");
        self.markTranscriptDirty();
        self.render_requests.request(.footer);
        debug_trace.logf("scroll", "session_scrollback_handoff_cancel remaining_rows={d} reason={s}", .{ pending.remaining_rows, reason });
    }

    /// `keep_terminal_background` goes to the handoff's frame
    /// (`frame_builder.BuildFrameOptions.keep_terminal_background`), so the
    /// frame keeps the terminal's background while a read of it waits to
    /// ask, as the app's frames do.
    pub fn commitVisibleTranscriptBeforeFreshSession(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        keep_terminal_background: bool,
    ) !void {
        if (self.pending_session_scrollback_handoff == null) {
            if (!self.has_committed_frame) return;
            const anchor = switch (self.transcript_commit_state) {
                .stable => |value| value,
                .invalid, .recovering => return error.SessionScrollbackHandoffUnavailable,
            };
            if (anchor.occupied_last_row == 0) return;
            const shadow = self.shadow_vt orelse return error.SessionScrollbackHandoffUnavailable;
            const previous = self.committed_frame_layout;
            if (self.terminal_dimensions_invalid or self.terminal_reset_pending or
                self.pending_resize_observation != null or self.render_requests.resizeLifecyclePending() or
                self.render_requests.blocksFrameCommit() or self.fullTranscriptActive() or
                previous.layout_id == 0 or previous.layout_id != anchor.layout_id or
                previous.terminal_cols != self.layout.cols or previous.terminal_rows != self.layout.rows or
                shadow.cols != self.layout.cols or shadow.rows != self.layout.rows or
                self.owned_top_row == 0 or self.owned_top_row != previous.owned_top or
                previous.transcript_area.isEmpty() or
                anchor.occupied_last_row < self.owned_top_row or
                anchor.occupied_last_row > previous.transcript_area.bottom or
                anchor.occupied_last_row > self.layout.rows)
            {
                return error.SessionScrollbackHandoffUnavailable;
            }
            self.pending_session_scrollback_handoff = .{
                .remaining_rows = anchor.occupied_last_row,
                .total_rows = anchor.occupied_last_row,
                .terminal_cols = self.layout.cols,
                .terminal_rows = self.layout.rows,
            };
        }
        const pending = self.pending_session_scrollback_handoff.?;
        const shadow = self.shadow_vt orelse return error.SessionScrollbackHandoffUnavailable;
        if (pending.terminal_cols != self.layout.cols or pending.terminal_rows != self.layout.rows or
            shadow.cols != self.layout.cols or shadow.rows != self.layout.rows)
        {
            return error.SessionScrollbackHandoffGeometryChanged;
        }
        if (self.terminal_dimensions_invalid or self.terminal_reset_pending or
            self.render_requests.resizeLifecyclePending() or self.render_requests.blocksFrameCommit() or
            self.fullTranscriptActive() or self.owned_top_row == 0 or
            (pending.remaining_rows > 0 and pending.remaining_rows < self.owned_top_row))
        {
            return error.SessionScrollbackHandoffUnavailable;
        }
        const terminal_rows = self.layout.rows;
        const scroll_plan = if (pending.remaining_rows > 0)
            render_engine.frame_scroll_plan.merge(
                terminal_rows,
                self.owned_top_row,
                self.owned_top_row - 1,
                @as(u32, pending.remaining_rows - self.owned_top_row + 1),
            )
        else
            render_engine.frame_scroll_plan.FrameScrollPlan.none(terminal_rows, self.owned_top_row);
        const empty = render_engine.paint_plan.FrameBand.empty;
        const plan: render_engine.paint_plan.PaintPlan = .{
            .layout = self.layout,
            .viewport = .{ .top_row = 1, .bottom_row = terminal_rows, .start_line = 0, .partial_skip_rows = 0, .line_count = 0 },
            .footer = .{
                .top = terminal_rows,
                .top_divider = terminal_rows,
                .banner = terminal_rows,
                .input_base = terminal_rows,
                .picker_divider = terminal_rows,
                .picker_start = terminal_rows,
                .bottom_divider = terminal_rows,
                .hint = terminal_rows,
                .total_rows = 0,
            },
            .activity = .none,
            .preserved_band = empty(.preserved_shell),
            .transcript_band = empty(.transcript),
            .blank_band = .{ .top = 1, .bottom = terminal_rows, .owner = .gap },
            .activity_band = empty(.activity),
            .footer_band = empty(.footer),
            .invalidation = .empty(),
            .footer_clean_allowed = true,
            .synchronized_update = self.sync_updates_enabled,
            .cursor_target = .{ .row = 1, .col = 1, .visible = false },
            .bottom_reserved_rows = 0,
            .preserve_scrollback = true,
        };
        const result = try render_engine.frame_builder.buildAndFlushFrame(
            alloc,
            self,
            metrics,
            .{ .plan = plan, .body = .none, .scroll_plan = scroll_plan, .keep_terminal_background = keep_terminal_background },
        );
        const receipt = result.scrollCommit(scroll_plan);
        if (receipt.unplanned_terminal_scroll_rows != 0) return error.InvalidFrameScrollPlan;
        self.ackPreservedRowReleaseAssumeValid(scroll_plan, receipt.accepted_terminal_scroll_rows);
        self.pending_session_scrollback_handoff.?.remaining_rows -= receipt.accepted_terminal_scroll_rows;
        if (!result.is_committed() or !receipt.complete()) {
            return error.SessionScrollbackHandoffIncomplete;
        }
        self.pending_session_scrollback_handoff = null;
        self.committed_frame_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan);
        self.cursor_row = 1;
        self.cursor_col = 1;
        debug_trace.logf("scroll", "session_scrollback_handoff rows={d} owned_top={d}", .{ pending.total_rows, scroll_plan.prior_owned_top });
    }

    pub fn clearTranscript(self: *TranscriptRuntime, alloc: Allocator) void {
        if (self.pending_session_scrollback_handoff) |pending| {
            debug_trace.logf("scroll", "session_scrollback_handoff_discard remaining_rows={d} reason=transcript_clear", .{pending.remaining_rows});
            self.pending_session_scrollback_handoff = null;
        }
        self.notebook.lifecycle_state.deinit(alloc);
        self.notebook.worker_status.reset();
        self.clearToolDetails(alloc);
        return transcript_store.clearTranscript(self, alloc);
    }

    pub fn snapshotVisibleTranscriptText(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        max_bytes: usize,
    ) !?VisibleTranscriptSnapshot {
        const grid = self.shadow_vt orelse return null;
        if (!self.has_painted_transcript or
            self.last_visible_transcript_top_row == 0 or
            self.last_visible_transcript_last_row < self.last_visible_transcript_top_row)
        {
            return null;
        }
        const footer_gap_rows = if (!self.committed_frame_layout.footer_area.isEmpty() and
            self.committed_frame_layout.footer_area.top > self.last_visible_transcript_last_row)
            self.committed_frame_layout.footer_area.top - self.last_visible_transcript_last_row - 1
        else
            0;
        if (footer_gap_rows >= max_bytes) return null;
        const text_byte_limit = max_bytes - footer_gap_rows;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var start_row = self.last_visible_transcript_top_row;
        const leading_welcome_visible = if (self.notebook.entries.items.len > 0 and
            self.notebook.entries.items[0] == .raw_bytes and
            self.notebook.entries.items[0].raw_bytes.class == .welcome and
            self.last_viewport_selection != null)
            self.last_viewport_selection.?.start_line == 0 or
                (self.last_viewport_selection.?.split_active and
                    self.last_viewport_selection.?.split_prefix_lines > 0)
        else
            false;
        if (leading_welcome_visible) {
            var saw_welcome_text = false;
            while (start_row <= self.last_visible_transcript_last_row) : (start_row += 1) {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(grid.alloc);
                try grid.rowTextTrimmed(start_row, &line);
                if (line.items.len > 0) {
                    saw_welcome_text = true;
                } else if (saw_welcome_text) {
                    start_row += 1;
                    break;
                }
            }
            if (!saw_welcome_text or start_row > self.last_visible_transcript_last_row) return null;
        }
        var selected_start: ?u16 = null;
        var selected_bytes: usize = 0;
        var row = self.last_visible_transcript_last_row;
        while (true) {
            var line: std.Io.Writer.Allocating = .init(grid.alloc);
            defer line.deinit();
            try grid.rowStyledTextTrimmed(row, &line.writer);
            if (line.written().len >= text_byte_limit - selected_bytes) break;
            selected_bytes += line.written().len + 1;
            selected_start = row;
            if (row == start_row) break;
            row -= 1;
        }
        row = selected_start orelse return null;
        var has_content = false;
        while (row <= self.last_visible_transcript_last_row) : (row += 1) {
            var line: std.Io.Writer.Allocating = .init(grid.alloc);
            defer line.deinit();
            try grid.rowStyledTextTrimmed(row, &line.writer);
            has_content = has_content or line.written().len > 0;
            try out.appendSlice(alloc, line.written());
            try out.append(alloc, '\n');
        }
        if (!has_content) {
            out.deinit(alloc);
            return null;
        }
        try out.appendNTimes(alloc, '\n', footer_gap_rows);
        return .{
            .text = try out.toOwnedSlice(alloc),
            .terminal_rows = grid.rows,
            .terminal_cols = grid.cols,
            .complete = selected_start.? == start_row,
        };
    }

    pub fn resetVisualEpoch(self: *TranscriptRuntime, alloc: Allocator, welcome: []const u8) !void {
        return transcript_store.resetVisualEpoch(self, alloc, welcome);
    }

    /// Keep the streamed label until the first execution update replaces it.
    fn nextLifecycleStartLine(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        record: activity_runtime.ToolPresentationRecord,
        name: []const u8,
        mcp_tool: ?types.McpToolName,
    ) ![]u8 {
        if (record.phase == .provisional and std.mem.eql(u8, record.tool_name orelse "", name) and !types.isMcpToolName(name)) {
            return self.shownToolLine(alloc, record.entry_id);
        }
        return lifecycleStartLine(alloc, name, mcp_tool);
    }

    fn hasVisibleAssistantEntryAfter(self: *const TranscriptRuntime, entry_id: u32) bool {
        const entries = self.notebook.entries.items;
        var saw_visible_assistant = false;
        var index = entries.len;
        while (index > 0) {
            index -= 1;
            const entry = entries[index];
            if (entry.id() == entry_id) return saw_visible_assistant;
            switch (entry) {
                .user_turn => return false,
                .raw_bytes => |raw| if (raw.class == .turn_summary or raw.class == .turn_cancellation) return false,
                .assistant_turn => |turn| if (!turn.inline_hidden) {
                    saw_visible_assistant = true;
                },
                .assistant_table, .assistant_code_block, .assistant_thematic_rule => {
                    saw_visible_assistant = true;
                },
                else => {},
            }
        }
        return false;
    }

    fn replacePinnedLifecycleStatus(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        line: []const u8,
        place_after_current_transcript: bool,
        place_after_streamed_prose: bool,
    ) !bool {
        if (place_after_current_transcript) {
            return transcript_store.replacePinnedToolStatusAtEndAtomic(
                self,
                alloc,
                entry_id,
                line,
            );
        }
        if (place_after_streamed_prose) {
            return transcript_store.replacePinnedToolStatusAfterProseAtomic(
                self,
                alloc,
                entry_id,
                line,
            );
        }
        return transcript_store.replacePinnedToolStatusAtomic(
            self,
            alloc,
            entry_id,
            line,
        );
    }

    fn applyProvisionalLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        presentation_group_id: ?types.ToolPresentationGroupId,
        tool_name: ?[]const u8,
        activity_kind: types.ToolActivityKind,
        arguments_json: ?[]const u8,
        mcp_tool: ?types.McpToolName,
        provider_executed: bool,
        step_order: ?types.ToolStepOrder,
    ) !?types.ToolActivityKind {
        if (!admitLifecycleStart(&self.notebook.lifecycle_state, id)) return null;
        if (self.notebook.lifecycle_state.recordPtr(id)) |record| {
            if (record.showsEnd()) {
                traceLateLifecycleEvent(id, "provisional");
                return null;
            }
            const name = tool_name orelse return null;
            var detail_start = try self.prepareToolDetailStart(
                alloc,
                record.entry_id,
                id,
                name,
                activity_kind,
                arguments_json,
            );
            defer detail_start.deinit(alloc);
            detail_start.streaming = true;
            detail_start.provider_executed = provider_executed;
            detail_start.step_order = step_order;
            const owned_name = try alloc.dupe(u8, name);
            errdefer alloc.free(owned_name);
            const line = try self.nextLifecycleStartLine(alloc, record.*, name, mcp_tool);
            defer alloc.free(line);
            if (!try self.replacePinnedLifecycleStatus(
                alloc,
                record.entry_id,
                line,
                false,
                false,
            )) return error.MissingLifecycleTranscriptEntry;
            activity_runtime.replaceToolName(alloc, record, owned_name);
            record.activity_kind = activity_kind;
            self.commitLifecycleToolDetailStart(
                alloc,
                id,
                record.entry_id,
                &detail_start,
            );
            self.commitToolPresentationGroup(record.entry_id, id, presentation_group_id);
            return null;
        }
        var detail_start = try self.prepareToolDetailStart(
            alloc,
            null,
            id,
            tool_name orelse "tool",
            activity_kind,
            arguments_json,
        );
        defer detail_start.deinit(alloc);
        detail_start.streaming = true;
        detail_start.provider_executed = provider_executed;
        detail_start.step_order = step_order;
        const entry_id = try self.createToolActivity(
            alloc,
            id,
            tool_name,
            activity_kind,
            .provisional,
            mcp_tool,
        );
        self.commitLifecycleToolDetailStart(alloc, id, entry_id, &detail_start);
        self.commitToolPresentationGroup(entry_id, id, presentation_group_id);
        return null;
    }

    fn applyAuthoritativeLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        presentation_group_id: ?types.ToolPresentationGroupId,
        reconciliation_alias: ?[]const u8,
        tool_name: []const u8,
        activity_kind: types.ToolActivityKind,
        arguments_json: ?[]const u8,
        place_after_current_transcript: bool,
        command_placement: ?types.CommandPlacement,
        mcp_tool: ?types.McpToolName,
        step_order: ?types.ToolStepOrder,
    ) !?types.ToolActivityKind {
        if (!admitLifecycleStart(&self.notebook.lifecycle_state, id)) return null;

        const alias_id: ?types.ToolLifecycleId = if (reconciliation_alias) |call_id|
            if (call_id.len > 0)
                .{ .turn_id = id.turn_id, .call_id = call_id }
            else
                null
        else
            null;
        const alias_is_distinct = if (alias_id) |alias|
            alias.turn_id != id.turn_id or !std.mem.eql(u8, alias.call_id, id.call_id)
        else
            false;

        if (alias_is_distinct) {
            const alias = alias_id.?;
            if (self.notebook.lifecycle_state.record(alias)) |alias_record| {
                if (self.notebook.lifecycle_state.record(id) != null) {
                    debug_trace.logf(
                        "ui_activity",
                        "lifecycle identity collision turn_id={d} kind=authoritative_started",
                        .{id.turn_id},
                    );
                    return error.LifecycleReconciliationCollision;
                }
                if (alias_record.phase == .terminal) {
                    traceLateLifecycleEvent(alias, "authoritative_started");
                    return null;
                }
                var detail_start = try self.prepareToolDetailStart(
                    alloc,
                    alias_record.entry_id,
                    id,
                    tool_name,
                    activity_kind,
                    arguments_json,
                );
                defer detail_start.deinit(alloc);
                detail_start.command_placement = command_placement;
                detail_start.step_order = step_order;
                const keeps_row = alias_record.cancellation_presentation == .tool_status;
                if (keeps_row) try self.keepShownToolDetail(alloc, alias_record.entry_id, &detail_start);
                try self.notebook.lifecycle_state.ensureRecordCapacity(alloc);
                const owned_call_id = try alloc.dupe(u8, id.call_id);
                errdefer alloc.free(owned_call_id);
                const owned_tool_name = try alloc.dupe(u8, if (keeps_row) alias_record.tool_name orelse "tool" else tool_name);
                errdefer alloc.free(owned_tool_name);
                if (keeps_row) {
                    traceLateLifecycleEvent(alias, "authoritative_started");
                } else {
                    const line = try self.nextLifecycleStartLine(alloc, alias_record, tool_name, mcp_tool);
                    defer alloc.free(line);
                    if (!try self.replacePinnedLifecycleStatus(
                        alloc,
                        alias_record.entry_id,
                        line,
                        place_after_current_transcript,
                        alias_record.phase == .provisional and self.hasVisibleAssistantEntryAfter(alias_record.entry_id),
                    )) return error.MissingLifecycleTranscriptEntry;
                }
                self.notebook.lifecycle_state.rekeyOwned(
                    alloc,
                    alias,
                    .{ .turn_id = id.turn_id, .call_id = owned_call_id },
                    owned_tool_name,
                    if (keeps_row) alias_record.activity_kind else activity_kind,
                );
                self.commitLifecycleToolDetailStart(
                    alloc,
                    id,
                    alias_record.entry_id,
                    &detail_start,
                );
                if (keeps_row) return null;
                self.commitToolPresentationGroup(alias_record.entry_id, id, presentation_group_id);
                return activity_kind;
            }
        }

        if (self.notebook.lifecycle_state.recordPtr(id)) |record| {
            if (record.showsEnd()) {
                traceLateLifecycleEvent(id, "authoritative_started");
                return null;
            }
            var detail_start = try self.prepareToolDetailStart(
                alloc,
                record.entry_id,
                id,
                tool_name,
                activity_kind,
                arguments_json,
            );
            defer detail_start.deinit(alloc);
            detail_start.command_placement = command_placement;
            detail_start.step_order = step_order;
            const owned_tool_name = try alloc.dupe(u8, tool_name);
            errdefer alloc.free(owned_tool_name);
            const line = try self.nextLifecycleStartLine(alloc, record.*, tool_name, mcp_tool);
            defer alloc.free(line);
            if (!try self.replacePinnedLifecycleStatus(
                alloc,
                record.entry_id,
                line,
                place_after_current_transcript,
                record.phase == .provisional and self.hasVisibleAssistantEntryAfter(record.entry_id),
            )) return error.MissingLifecycleTranscriptEntry;
            const first_authoritative = self.notebook.lifecycle_state.promoteOwned(
                alloc,
                record,
                owned_tool_name,
                activity_kind,
            );
            self.commitLifecycleToolDetailStart(
                alloc,
                id,
                record.entry_id,
                &detail_start,
            );
            self.commitToolPresentationGroup(record.entry_id, id, presentation_group_id);
            return if (first_authoritative)
                activity_kind
            else
                null;
        }

        var detail_start = try self.prepareToolDetailStart(
            alloc,
            null,
            id,
            tool_name,
            activity_kind,
            arguments_json,
        );
        defer detail_start.deinit(alloc);
        detail_start.command_placement = command_placement;
        detail_start.step_order = step_order;
        const entry_id = try self.createToolActivity(
            alloc,
            id,
            tool_name,
            activity_kind,
            .authoritative,
            mcp_tool,
        );
        self.commitLifecycleToolDetailStart(alloc, id, entry_id, &detail_start);
        self.commitToolPresentationGroup(entry_id, id, presentation_group_id);
        return activity_kind;
    }

    fn applyProgressLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        text: []const u8,
    ) !?types.ToolActivityKind {
        const record = self.notebook.lifecycle_state.recordPtr(id) orelse {
            if (self.notebook.lifecycle_state.isFenced(id.turn_id)) {
                traceLateLifecycleEvent(id, "progress");
                return null;
            }
            debug_trace.logf(
                "ui_activity",
                "progress without lifecycle turn_id={d}",
                .{id.turn_id},
            );
            return error.UnknownToolLifecycleIdentity;
        };
        if (record.showsEnd()) {
            traceLateLifecycleEvent(id, "progress");
            return null;
        }
        const line = try lifecycleProgressLine(alloc, text);
        defer alloc.free(line);
        if (!try self.replacePinnedLifecycleStatus(
            alloc,
            record.entry_id,
            line,
            false,
            false,
        )) return error.MissingLifecycleTranscriptEntry;
        return null;
    }

    fn applyTerminalLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        outcome: types.ToolOutcome,
        result: ?[]const u8,
        result_memory: ?types.ToolResultMemory,
        command_artifact_handle: ?[]const u8,
        check_found_command_ended: bool,
        resolved_path: ?[]const u8,
    ) !?types.ToolActivityKind {
        const record = self.notebook.lifecycle_state.recordPtr(id) orelse {
            if (self.notebook.lifecycle_state.isFenced(id.turn_id)) {
                traceLateLifecycleEvent(id, "terminal");
                return null;
            }
            debug_trace.logf(
                "ui_activity",
                "terminal without lifecycle turn_id={d}",
                .{id.turn_id},
            );
            return error.UnknownToolLifecycleIdentity;
        };
        // A row that already shows its cancelled end, from the cancel key or
        // the turn's end, keeps it: a shown end never changes. The call's
        // own end still gives Ctrl+O its output, and the session keeps it.
        const keeps_cancelled_row = record.cancellation_presentation == .tool_status;
        if (keeps_cancelled_row) {
            debug_trace.logf(
                "ui_activity",
                "late terminal kept cancelled row turn_id={d} outcome={s}",
                .{ id.turn_id, @tagName(outcome.kind) },
            );
        }
        const shown_kind: types.ToolOutcomeKind = if (keeps_cancelled_row) .cancelled else outcome.kind;
        const line = if (keeps_cancelled_row)
            try self.shownToolLine(alloc, record.entry_id)
        else
            try lifecycleTerminalLine(alloc, outcome.kind, outcome.summary);
        defer alloc.free(line);
        const kept_memory = if (keeps_cancelled_row) storedOutputOnly(result_memory) else result_memory;
        const append_turn_cancellation = shown_kind != .cancelled and
            self.notebook.lifecycle_state.needsTurnCancellationNoticeAfterTerminal(id);
        const turn_cancellation_line = if (append_turn_cancellation)
            try lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", self.notebook.lifecycle_state.turnCancellationAsks(id.turn_id))
        else
            null;
        defer if (turn_cancellation_line) |value| alloc.free(value);
        var detail_start: ?PendingToolDetailStart = if (self.toolDetailForEntry(record.entry_id) == null)
            try self.prepareToolDetailStart(
                alloc,
                record.entry_id,
                id,
                record.tool_name orelse "tool",
                record.activity_kind,
                null,
            )
        else
            null;
        defer if (detail_start) |*pending| pending.deinit(alloc);
        var detail_update = try self.prepareToolDetailTerminal(
            alloc,
            id,
            record.activity_kind,
            if (keeps_cancelled_row) null else result,
            kept_memory,
            command_artifact_handle,
            null,
            @as(u32, @intFromBool(append_turn_cancellation)),
        );
        defer detail_update.deinit(alloc);
        const shown_path = if (keeps_cancelled_row) null else resolved_path;
        var owned_resolved_path = if (shown_path) |path| try resolvedPathIn(alloc, path, self.file_link_root) else null;
        defer if (owned_resolved_path) |path| alloc.free(path);
        if (!try transcript_store.replacePinnedToolStatusForTerminalAtomic(
            self,
            alloc,
            record.entry_id,
            line,
            @intFromBool(detail_start != null),
            @intFromBool(detail_update.command_process_entry != null),
            turn_cancellation_line,
        )) return error.MissingLifecycleTranscriptEntry;
        record.phase = .terminal;
        record.cancellation_presentation = if (shown_kind == .cancelled)
            .tool_status
        else if (record.cancellation_presentation == .pending)
            .replaced
        else
            .none;
        if (shown_kind == .cancelled) self.notebook.lifecycle_state.noteCancelShown(id.turn_id);
        if (append_turn_cancellation) {
            self.notebook.lifecycle_state.markTurnCancellationNoticePresented(id.turn_id);
        }
        if (detail_start) |*pending| {
            self.commitLifecycleToolDetailStart(
                alloc,
                id,
                record.entry_id,
                pending,
            );
        }
        self.commitToolDetailTerminal(
            alloc,
            record.entry_id,
            record.activity_kind,
            shown_kind,
            &detail_update,
        );
        self.settleToolDetailAfterTerminal(
            alloc,
            record.entry_id,
            id,
            record.activity_kind,
            if (keeps_cancelled_row) null else check_found_command_ended,
            &owned_resolved_path,
        );
        self.showToolImages(alloc, record.entry_id, kept_memory);
        return null;
    }

    /// What comes before each row of a call's images: they line up with the
    /// assistant's text, under the call's row.
    const tool_image_indent = "  ";

    /// Shows the images a call returned under its row, as rows of
    /// placeholder cells the terminal draws them over (`inline_images`).
    /// A call has views only on a terminal that draws them. An image wider
    /// than the screen is left out. The call's row is already shown, so a
    /// failure here is traced and leaves the call as any other terminal
    /// shows it.
    fn showToolImages(
        self: *TranscriptRuntime,
        alloc: Allocator,
        tool_entry_id: u32,
        result_memory: ?types.ToolResultMemory,
    ) void {
        const memory = result_memory orelse return;
        if (memory.tool_image_views.len == 0) return;
        const shown = self.insertToolImageRows(alloc, tool_entry_id, memory.tool_image_views) catch |err| {
            debug_trace.logf("ui_activity", "tool images not shown images={d} err={t}", .{ memory.tool_image_views.len, err });
            return;
        };
        if (!shown) debug_trace.logf("ui_activity", "tool images not shown images={d}: none fits or the call's row is gone", .{memory.tool_image_views.len});
    }

    /// Whether it added the rows of `views` after the entry `tool_entry_id`.
    fn insertToolImageRows(
        self: *TranscriptRuntime,
        alloc: Allocator,
        tool_entry_id: u32,
        views: []const types.ToolImageView,
    ) Allocator.Error!bool {
        // Before any image is kept for the terminal: one whose rows have no
        // place would be sent and never shown.
        const row_shown = for (self.notebook.entries.items) |entry| {
            if (entry == .raw_bytes and entry.raw_bytes.id == tool_entry_id) break true;
        } else false;
        if (!row_shown) return false;
        var rows: std.Io.Writer.Allocating = .init(alloc);
        defer rows.deinit();
        for (views) |view| {
            if (tool_image_indent.len + inline_images.placementFor(view).cols > self.layout.cols) continue;
            const placement = try self.inline_images.show(alloc, view);
            // Writing to memory fails only when memory runs out.
            inline_images.writePlaceholderRows(&rows.writer, tool_image_indent, placement) catch return error.OutOfMemory;
        }
        if (rows.written().len == 0) return false;
        const bytes = try rows.toOwnedSlice();
        const inserted = self.insertRawBytesEntryClassifiedAfter(alloc, tool_entry_id, bytes, .unknown_raw) catch |err| {
            alloc.free(bytes);
            return err;
        };
        if (inserted == null) alloc.free(bytes);
        return inserted != null;
    }

    /// The screen fx draws on changed: the terminal keeps each screen's
    /// images apart, so it is owed them again.
    pub fn screenChanged(self: *TranscriptRuntime) void {
        self.forgetScreenPaintCut(.alternate_screen_owner_change);
        self.inline_images.screenChanged();
    }

    /// Gives the terminal the images it is owed, before the frame whose
    /// cells show them, and says whether that frame may go now. Each escape
    /// goes whole, after the bytes the terminal still owes: what a busy
    /// terminal does not take waits in the owed queue, which every later
    /// byte follows (`transcript_io.writeControlBytes`). An escape that does
    /// not fit in the queue keeps the frame back, so no frame shows an
    /// image's cells before the image. Between a cut frame and its cleanup
    /// no image goes out, and the write that may go is the cleanup, which
    /// shows no image's cells (`terminal_diff` cutCleanup); the images wait
    /// for the frame the cut is retried with.
    fn writeOwedImages(self: *TranscriptRuntime, metrics: *Metrics) bool {
        if (!self.inline_images.hasOwed()) return true;
        if (self.terminal_owed.frame_cut_open) return true;
        var buf: [inline_images.max_transmit_bytes]u8 = undefined;
        for (self.inline_images.images.items) |*image| {
            if (!image.owed) continue;
            var writer: std.Io.Writer = .fixed(&buf);
            inline_images.writeTransmit(&writer, image.path, image.placement) catch {
                // A name longer than any file's: the terminal could not open it.
                debug_trace.logf("terminal", "image not sent: its file name is {d} bytes", .{image.path.len});
                image.owed = false;
                continue;
            };
            const result = transcript_io.writeControlBytes(self, metrics, .event, writer.buffered()) catch |err| {
                // The frame's own write meets the same terminal and reports it.
                debug_trace.logf("terminal", "image write failed bytes={d} err={t}", .{ writer.buffered().len, err });
                return true;
            };
            switch (result) {
                .written, .owed => image.owed = false,
                .dropped => {
                    debug_trace.logf("terminal", "image write held bytes={d} owed_total={d}: the queue is full, so the frame waits", .{ writer.buffered().len, self.terminal_owed.len });
                    return false;
                },
            }
        }
        return true;
    }

    /// Sets how the call of the tool detail at `entry_id` ended, as its row
    /// shows it.
    fn setToolDetailEnd(
        self: *TranscriptRuntime,
        entry_id: u32,
        outcome: @FieldType(ToolDetailRecord, "outcome"),
        fallback_disposition: @FieldType(ToolDetailRecord, "fallback_disposition"),
    ) void {
        const detail = self.toolDetailPtr(entry_id).?;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        detail.outcome = outcome;
        detail.fallback_disposition = fallback_disposition;
    }

    /// Keeps on the tool detail at `entry_id` what its call's terminal event
    /// decided: whether a check found its command ended (null keeps it, for
    /// a row that shows its cancelled end), the file the call resolved, which
    /// it takes from `owned_resolved_path`, its projection flags, and only the
    /// stored copy of a result that has one. A finished command's output
    /// block is trimmed then.
    fn settleToolDetailAfterTerminal(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        id: types.ToolLifecycleId,
        activity_kind: types.ToolActivityKind,
        check_found_command_ended: ?bool,
        owned_resolved_path: *?[]u8,
    ) void {
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        if (check_found_command_ended) |found| detail.check_found_command_ended = found;
        if (owned_resolved_path.*) |path| {
            if (detail.resolved_path) |old| alloc.free(old);
            detail.resolved_path = path;
            owned_resolved_path.* = null;
        }
        tool_group_projection.extractProjectionFlagsFromResult(alloc, detail);
        const can_read_stored = if (self.transcript_window) |window| window.state.config.saved else true;
        if (can_read_stored) {
            const has_stored_replay = if (detail.command_output_replay) |replay| replay == .available else false;
            const replay_unavailable = if (detail.command_output_replay) |replay| replay == .unavailable else false;
            const has_stored_copy = detail.result_handle != null or
                detail.command_artifact_handle != null or
                has_stored_replay;
            if (has_stored_copy and !replay_unavailable) {
                if (detail.result) |old| {
                    alloc.free(old);
                    detail.result = null;
                }
            }
            if (activity_kind == .command and
                (detail.command_artifact_handle != null or has_stored_replay))
            {
                for (self.notebook.command_output_blocks.items, 0..) |block, block_index| {
                    const same_entry = command_output_runtime.commandBlockOwnsDetailOutput(block, detail.*);
                    const same_lifecycle = command_output_runtime.sameLifecycleId(block.lifecycle_id, id);
                    if (same_entry or same_lifecycle) {
                        _ = command_output_runtime.trimFinishedCommandOutputBlock(self, alloc, block_index) catch |err| {
                            debug_trace.logf("command_output", "trim skipped err={s}", .{@errorName(err)});
                        };
                        break;
                    }
                }
            }
        }
    }

    fn applyTurnFinishedLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        finished: types.TurnFinished,
        preserve_normal_buffer_anchor: bool,
    ) !?types.ToolActivityKind {
        if (finished.turn_id == 0) return error.InvalidTurnId;
        if (!self.notebook.lifecycle_state.shouldApplyTurnFinished(finished.turn_id)) return null;
        if (finished.outcome == .interrupted or self.staged_assistant_tails.items.len == 0) {
            self.clearAssistantTail(alloc);
        }

        const unsettled = try self.notebook.lifecycle_state.collectFallbackRecords(
            alloc,
            finished.turn_id,
        );
        defer alloc.free(unsettled);
        // A row the cancel key already showed cancelled keeps what it shows;
        // the turn's end only closes it (`commitTurnFinished`).
        var fallback_count: usize = 0;
        for (unsettled, 0..) |fallback, index| {
            if (fallback.record.cancellation_presentation == .tool_status) continue;
            std.mem.swap(activity_runtime.FallbackRecord, &unsettled[fallback_count], &unsettled[index]);
            fallback_count += 1;
        }
        const fallbacks = unsettled[0..fallback_count];
        const updates = try alloc.alloc(
            transcript_store.LifecycleEntryUpdate,
            fallbacks.len,
        );
        defer alloc.free(updates);
        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |line| alloc.free(line);
            lines.deinit(alloc);
        }
        var detail_starts: std.ArrayList(PendingToolDetailStart) = .empty;
        defer {
            for (detail_starts.items) |*detail_start| detail_start.deinit(alloc);
            detail_starts.deinit(alloc);
        }
        var missing_detail_count: usize = 0;
        try lines.ensureTotalCapacity(alloc, fallbacks.len);
        try detail_starts.ensureTotalCapacity(alloc, fallbacks.len);
        for (fallbacks, 0..) |fallback, index| {
            if (self.toolDetailForEntry(fallback.record.entry_id) == null) {
                missing_detail_count += 1;
            }
            detail_starts.appendAssumeCapacity(try self.prepareToolDetailStart(
                alloc,
                fallback.record.entry_id,
                fallback.record.id,
                fallback.record.tool_name orelse "tool",
                fallback.record.activity_kind,
                null,
            ));
            // An interrupted call reads as the cancel key would show it,
            // with its own words when its start sent them.
            const own_cancelled_summary = if (finished.outcome == .interrupted)
                if (self.toolDetailForEntry(fallback.record.entry_id)) |detail| detail.cancelled_summary else null
            else
                null;
            const line = if (own_cancelled_summary) |summary|
                try lifecycleTerminalLine(alloc, .cancelled, summary)
            else
                try lifecycleFallbackLine(
                    alloc,
                    finished.outcome,
                    fallback.was_provisional,
                );
            lines.append(alloc, line) catch |err| {
                alloc.free(line);
                return err;
            };
            updates[index] = .{
                .entry_id = fallback.record.entry_id,
                .bytes = line,
            };
        }
        const fallback_outcome: ?types.ToolOutcomeKind = switch (finished.outcome) {
            .completed => .completed,
            .interrupted => .cancelled,
            .failed => .failed,
            .paused => null,
        };
        const append_turn_cancellation = finished.outcome == .interrupted and
            self.notebook.lifecycle_state.needsTurnCancellationNoticeAfterTurnFinished(
                finished.turn_id,
            );
        const turn_cancellation_line = if (append_turn_cancellation)
            try lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", self.notebook.lifecycle_state.turnCancellationAsks(finished.turn_id))
        else
            null;
        defer if (turn_cancellation_line) |value| alloc.free(value);
        const replace_result = if (preserve_normal_buffer_anchor)
            transcript_store.replacePinnedToolStatusesPreservingNormalBufferAnchorAtomic(
                self,
                alloc,
                updates,
                missing_detail_count,
                turn_cancellation_line,
            )
        else
            transcript_store.replacePinnedToolStatusesAtomic(
                self,
                alloc,
                updates,
                missing_detail_count,
                turn_cancellation_line,
            );
        replace_result catch |err| {
            traceLifecycleFailure("turn_finished", finished.turn_id, err);
            return err;
        };
        for (fallbacks, detail_starts.items) |fallback, *detail_start| {
            self.commitToolDetailStart(alloc, fallback.record.entry_id, detail_start);
            fallback.record.cancellation_presentation = if (fallback_outcome == .cancelled)
                .tool_status
            else
                .none;
            self.setToolDetailEnd(fallback.record.entry_id, fallback_outcome, lifecycleFallbackDisposition(
                finished.outcome,
                fallback.was_provisional,
            ));
        }
        if (fallback_outcome == .cancelled and fallbacks.len > 0) {
            self.notebook.lifecycle_state.noteCancelShown(finished.turn_id);
        }
        if (finished.outcome == .interrupted) {
            self.notebook.lifecycle_state.markTurnInterrupted(finished.turn_id);
            if (append_turn_cancellation) {
                self.notebook.lifecycle_state.markTurnCancellationNoticePresented(finished.turn_id);
            }
        }
        if (finished.outcome == .paused) {
            const entry_ids = try self.notebook.lifecycle_state.pausedTurnEntryIds(
                alloc,
                finished.turn_id,
            );
            defer alloc.free(entry_ids);
            transcript_store.clearLifecyclePinsAtomic(self, alloc, entry_ids) catch |err| {
                traceLifecycleFailure("turn_paused", finished.turn_id, err);
                return err;
            };
            self.notebook.lifecycle_state.releasePausedTurn(alloc, finished.turn_id);
            try self.syncTranscriptWindow(alloc);
        } else {
            self.notebook.lifecycle_state.commitTurnFinished(finished.turn_id, unsettled);
        }
        return null;
    }

    fn createToolActivity(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        tool_name: ?[]const u8,
        activity_kind: types.ToolActivityKind,
        phase: activity_runtime.ToolLifecyclePhase,
        mcp_tool: ?types.McpToolName,
    ) !u32 {
        try self.notebook.lifecycle_state.ensureRecordCapacity(alloc);
        const owned_call_id = try alloc.dupe(u8, id.call_id);
        errdefer alloc.free(owned_call_id);
        const owned_tool_name = if (tool_name) |name|
            try alloc.dupe(u8, name)
        else
            null;
        errdefer if (owned_tool_name) |name| alloc.free(name);
        const line = try lifecycleStartLine(alloc, tool_name, mcp_tool);
        defer alloc.free(line);
        const entry_id = try transcript_store.appendPinnedToolStatusAtomic(
            self,
            alloc,
            line,
        );
        self.notebook.lifecycle_state.putOwnedRecord(
            .{ .turn_id = id.turn_id, .call_id = owned_call_id },
            owned_tool_name,
            activity_kind,
            entry_id,
            phase,
        );
        return entry_id;
    }

    const ToolDetailSearch = struct {
        index: usize,
        found: bool,
    };

    fn toolDetailSearch(self: *const TranscriptRuntime, entry_id: u32) ToolDetailSearch {
        var low: usize = 0;
        var high = self.notebook.tool_details.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.notebook.tool_details.items[middle].entry_id < entry_id) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return .{
            .index = low,
            .found = low < self.notebook.tool_details.items.len and
                self.notebook.tool_details.items[low].entry_id == entry_id,
        };
    }

    pub fn toolDetailForEntry(self: *const TranscriptRuntime, entry_id: u32) ?*const ToolDetailRecord {
        const search = self.toolDetailSearch(entry_id);
        if (!search.found) return null;
        return &self.notebook.tool_details.items[search.index];
    }

    /// Names a started command call's row from the call's own arguments,
    /// or a call that acts on a terminal session from the command the
    /// session runs (`tooling_presentation.startedCommandRow`), as the TUI
    /// and `fx ask` both do.
    pub fn nameStartedCommand(
        self: *TranscriptRuntime,
        alloc: Allocator,
        registry: tool_dispatch.Registry,
        workspace_root: []const u8,
        sessions: ?tooling_presentation.LiveSessions,
        started: @FieldType(types.ToolLifecycleEvent, "authoritative_started"),
    ) void {
        const arguments_json = started.own_arguments_json orelse started.arguments_json orelse return;
        // A row that shows its end keeps the name it shows.
        if (self.notebook.lifecycle_state.record(started.id)) |record| {
            if (record.showsEnd()) return;
        }
        const call: types.ToolCall = .{ .id = started.id.call_id, .name = started.tool_name, .arguments_json = arguments_json };
        switch (tooling_presentation.startedCommandRow(alloc, registry, workspace_root, sessions, call)) {
            .none, .session, .unnamed => {},
            .named => |row| {
                defer alloc.free(row.display);
                self.setToolCommandMetadata(alloc, started.id, row.display, row.action_label) catch |err| debug_trace.logf(
                    "ui_activity",
                    "command metadata unavailable turn_id={d} err={s}",
                    .{ started.id.turn_id, @errorName(err) },
                );
            },
        }
    }

    pub fn setToolCommandMetadata(
        self: *TranscriptRuntime,
        alloc: Allocator,
        id: types.ToolLifecycleId,
        display: []const u8,
        action_label: []const u8,
    ) !void {
        const record = self.notebook.lifecycle_state.record(id) orelse return error.UnknownToolLifecycleIdentity;
        try self.setToolCommandMetadataForEntry(
            alloc,
            record.entry_id,
            display,
            action_label,
        );
    }

    pub fn setToolCommandMetadataForEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        display: []const u8,
        action_label: []const u8,
    ) !void {
        const detail = self.toolDetailPtr(entry_id) orelse return error.MissingToolDetail;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        const owned_display = try alloc.dupe(u8, display);
        errdefer alloc.free(owned_display);
        const owned_label = try alloc.dupe(u8, action_label);
        if (detail.command_display) |previous| alloc.free(previous);
        if (detail.command_action_label) |previous| alloc.free(previous);
        detail.command_display = owned_display;
        detail.command_action_label = owned_label;
        self.markTranscriptContentDirtyFrom(entry_id);
    }

    /// Notes the row of a detail a setter took when the setter changed it,
    /// so a write that changes nothing moves no floor (`derived/derived.zig`).
    fn noteToolDetailChange(self: *TranscriptRuntime, detail: *const ToolDetailRecord, before: u64) void {
        if (toolDetailContent(detail) != before) derived.noteEntryId(&self.notebook, detail.entry_id);
    }

    fn toolDetailPtr(self: *TranscriptRuntime, entry_id: u32) ?*ToolDetailRecord {
        const search = self.toolDetailSearch(entry_id);
        if (!search.found) return null;
        return &self.notebook.tool_details.items[search.index];
    }

    pub fn attachHistoricalToolDetail(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        return self.attachHistoricalToolDetailResolved(
            alloc,
            entry_id,
            call,
            activity_kind,
            result,
            null,
            null,
        );
    }

    /// Attaches the detail of a row that shows a subagent's report or
    /// message to main (src/core/subagent/reports.zig, Row), marked so the
    /// compact projection never takes it for a call main made.
    pub fn attachSubagentReportDetail(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        try self.attachHistoricalToolDetail(alloc, entry_id, call, .subagent, result);
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        detail.subagent_report = true;
        self.markTranscriptContentDirtyFrom(entry_id);
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
        lifecycle_id: ?types.ToolLifecycleId,
    ) !void {
        return self.attachHistoricalToolDetailResolved(
            alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
            null,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.attachHistoricalToolDetailResolved(
            alloc,
            entry_id,
            call,
            activity_kind,
            result,
            null,
            self.latestCommandOutputEntryId(),
        );
        if (try command_output_runtime.syncCommandOutputBlockEntries(self, alloc)) {
            try self.rebuildTranscriptCacheAfterStructuredRewrite(
                alloc,
                "historical command process presentation",
            );
            self.recomputeCursorFromTranscript();
            self.markTranscriptContentDirty();
        }
    }

    pub fn attachHistoricalToolDetailAfterCommandOutputDetached(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.attachHistoricalToolDetailResolved(
            alloc,
            entry_id,
            call,
            activity_kind,
            result,
            null,
            self.latestCommandOutputEntryId(),
        );
    }

    fn attachHistoricalToolDetailResolved(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
        lifecycle_id: ?types.ToolLifecycleId,
        command_output_entry_id: ?u32,
    ) !void {
        const context_deferred = types.isContextDeferredToolResult(result);
        const deferred = types.isDeferredToolResult(result);
        const permission_denied = tool_result_errors.toolPermissionDenialReason(result.output) != null;
        const shell_command = !deferred and
            !permission_denied and
            activity_kind == .command and
            std.mem.eql(u8, call.name, "shell");
        const projected_shell_result = if (shell_command)
            try managed_execution.modelOutputDelta(alloc, result.output)
        else
            null;
        defer if (projected_shell_result) |value| alloc.free(value);
        const presentation_result = projected_shell_result orelse (result.display_output orelse result.output);
        const check_found_command_ended = shell_command and
            try agent_tool_presentation.checkFoundCommandEnded(call, result.output);
        const command_artifact_handle = if (!deferred and
            !permission_denied and
            activity_kind == .command and
            !shell_command)
            command_output_runtime.commandArtifactHandleFromResult(result.output)
        else
            null;
        const has_plain_display = result.status == .failure and result.display_output != null;
        try self.upsertToolDetailStart(alloc, entry_id, lifecycle_id, call.name, activity_kind, call.arguments_json);
        try self.updateToolDetailTerminal(
            alloc,
            entry_id,
            lifecycle_id,
            call.name,
            activity_kind,
            if (context_deferred)
                .deferred
            else if (deferred or permission_denied)
                .denied
            else if (result.terminal_action_presentation) |presentation|
                presentation.outcomeKind()
            else if (result.status == .success or
                (activity_kind == .command and
                    result.command_process_presentation != null))
                .completed
            else
                .failed,
            if (deferred or permission_denied) null else presentation_result,
            if (deferred or permission_denied) null else .{
                .output_handle = if (shell_command or has_plain_display) null else result.output_handle,
                .preview = projected_shell_result orelse result.preview,
                .output_bytes = result.output_bytes,
                .stored_output_bytes = result.stored_output_bytes,
                .truncated = result.truncated,
                .command_output_replay = result.command_output_replay,
                .command_process_presentation = result.command_process_presentation,
                .terminal_action_presentation = result.terminal_action_presentation,
                .subagent_started = result.subagent_started,
                .opened_record = result.opened_record,
                .display_output = result.display_output,
            },
            command_artifact_handle,
            if (deferred or permission_denied) null else command_output_entry_id,
        );
        if (self.toolDetailPtr(entry_id)) |detail| {
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            detail.created_at_ms = result.created_at_ms;
            detail.origin = .recorded;
            detail.check_found_command_ended = check_found_command_ended;
            // The saved call keeps the path as the call named it; its result
            // names the file core resolved, as live.
            if (savedResolvedPath(call, result)) |path| {
                if (detail.resolved_path) |old| alloc.free(old);
                detail.resolved_path = try resolvedPathIn(alloc, path, self.saved_calls_root);
            }
        }
    }

    /// Gives a starting call's detail the MCP tool core named for it.
    fn nameMcpTool(self: *TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId, name: ?types.McpToolName) !void {
        const value = name orelse return;
        const record = self.notebook.lifecycle_state.recordPtr(id) orelse return;
        // A row that shows its end keeps the name it shows.
        if (record.showsEnd()) return;
        const detail = self.toolDetailPtr(record.entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        try setMcpToolName(alloc, detail, value);
    }

    /// Keeps the words a starting call's row reads if a cancel stops it,
    /// for `presentActiveToolCancellation`.
    fn keepCancelledSummary(self: *TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId, summary: ?[]const u8) !void {
        const value = summary orelse return;
        const record = self.notebook.lifecycle_state.recordPtr(id) orelse return;
        if (record.showsEnd()) return;
        const detail = self.toolDetailPtr(record.entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        const owned = try alloc.dupe(u8, value);
        if (detail.cancelled_summary) |old| alloc.free(old);
        detail.cancelled_summary = owned;
    }

    /// The row a cancelled call shows: its own words when its start sent
    /// them, else the plain label. The caller owns the line.
    fn cancelledToolLine(self: *TranscriptRuntime, alloc: Allocator, entry_id: u32) ![]u8 {
        const summary = if (self.toolDetailForEntry(entry_id)) |detail| detail.cancelled_summary else null;
        return lifecycleTerminalLine(alloc, .cancelled, summary orelse "Cancelled");
    }

    /// A late start of a call whose row already shows its cancelled end takes
    /// only the call's new identity, so the call's own end still finds the
    /// row: its name, kind, and arguments stay as the row shows them, since a
    /// shown end never changes.
    fn keepShownToolDetail(self: *TranscriptRuntime, alloc: Allocator, entry_id: u32, pending: *PendingToolDetailStart) !void {
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        const name = try alloc.dupe(u8, detail.tool_name);
        if (pending.tool_name) |old| alloc.free(old);
        pending.tool_name = name;
        if (pending.arguments_json) |old| alloc.free(old);
        pending.arguments_json = null;
        pending.activity_kind = detail.activity_kind;
        pending.captured_command = null;
        pending.streaming = detail.streaming;
        pending.command_placement = null;
    }

    /// A copy of the row a tool's entry shows now. The caller owns it.
    fn shownToolLine(self: *const TranscriptRuntime, alloc: Allocator, entry_id: u32) ![]u8 {
        for (self.notebook.entries.items) |entry| {
            if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return alloc.dupe(u8, entry.raw_bytes.bytes);
        }
        return error.MissingLifecycleTranscriptEntry;
    }

    /// Gives a resumed MCP call's detail the server and tool its session
    /// recorded for it, or the live catalog knows.
    pub fn attachHistoricalMcpToolName(self: *TranscriptRuntime, alloc: Allocator, entry_id: u32, name: types.McpToolName) !void {
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        try setMcpToolName(alloc, detail, name);
    }

    fn setMcpToolName(alloc: Allocator, detail: *ToolDetailRecord, name: types.McpToolName) Allocator.Error!void {
        const server = try alloc.dupe(u8, name.server);
        errdefer alloc.free(server);
        const tool = try alloc.dupe(u8, name.tool);
        if (detail.mcp_server) |old| alloc.free(old);
        if (detail.mcp_tool) |old| alloc.free(old);
        detail.mcp_server = server;
        detail.mcp_tool = tool;
    }

    /// Gives a resumed row of a call made through `fx mcp call` the detail
    /// its live row had once the call ended: the MCP tool and how the call
    /// ended. The session keeps neither its arguments nor its result, so
    /// Ctrl+O shows the row alone.
    pub fn attachHistoricalBridgeCall(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.upsertToolDetailStart(alloc, entry_id, null, tool, .mcp, null);
        try self.updateToolDetailTerminal(alloc, entry_id, null, tool, .mcp, outcome, null, null, null, null);
        if (self.toolDetailPtr(entry_id)) |detail| {
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            detail.origin = .recorded;
        }
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.upsertToolDetailStart(alloc, entry_id, null, call.name, null, call.arguments_json);
        if (self.toolDetailPtr(entry_id)) |detail| {
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            detail.outcome = .failed;
            detail.origin = .recorded;
        }
    }

    pub fn attachHistoricalCommandOutput(
        self: *TranscriptRuntime,
        _: Allocator,
        entry_id: u32,
    ) void {
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        const command_output_entry_id = self.latestCommandOutputEntryId() orelse return;
        detail.command_output_entry_id = command_output_entry_id;
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.upsertToolDetailStart(alloc, entry_id, null, call.name, .command, call.arguments_json);
        try self.updateToolDetailTerminal(
            alloc,
            entry_id,
            null,
            call.name,
            .command,
            .cancelled,
            null,
            null,
            command_artifact_handle,
            if (replayed_output) self.latestCommandOutputEntryId() else null,
        );
        if (self.toolDetailPtr(entry_id)) |detail| {
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            detail.origin = .recorded;
        }
    }

    /// The detail of a saved call, no command, that its turn cancelled
    /// while it ran, as live left it: the call and a cancelled outcome.
    pub fn attachHistoricalCancelledCallDetail(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
    ) !void {
        try self.upsertToolDetailStart(alloc, entry_id, null, call.name, activity_kind, call.arguments_json);
        try self.updateToolDetailTerminal(alloc, entry_id, null, call.name, activity_kind, .cancelled, null, null, null, null);
        if (self.toolDetailPtr(entry_id)) |detail| {
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            detail.origin = .recorded;
        }
    }

    fn upsertToolDetailStart(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        lifecycle_id: ?types.ToolLifecycleId,
        tool_name: []const u8,
        activity_kind: ?types.ToolActivityKind,
        arguments_json: ?[]const u8,
    ) !void {
        var detail_start = try self.prepareToolDetailStart(
            alloc,
            entry_id,
            lifecycle_id,
            tool_name,
            activity_kind,
            arguments_json,
        );
        defer detail_start.deinit(alloc);
        self.commitToolDetailStart(alloc, entry_id, &detail_start);
    }

    fn prepareToolDetailStart(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: ?u32,
        lifecycle_id: ?types.ToolLifecycleId,
        tool_name: []const u8,
        activity_kind: ?types.ToolActivityKind,
        arguments_json: ?[]const u8,
    ) !PendingToolDetailStart {
        const existing = if (entry_id) |id| self.toolDetailForEntry(id) else null;
        if (existing == null) try self.notebook.tool_details.ensureUnusedCapacity(alloc, 1);

        var pending: PendingToolDetailStart = .{};
        errdefer pending.deinit(alloc);
        pending.tool_name = try alloc.dupe(u8, tool_name);
        pending.activity_kind = activity_kind;
        if (arguments_json) |value| {
            pending.arguments_json = try alloc.dupe(u8, value);
            pending.captured_command = try captured_command.isToolCall(alloc, tool_name, value);
        } else if (std.mem.eql(u8, tool_name, "run_command")) {
            pending.captured_command = true;
        }
        if (lifecycle_id) |id| {
            if (existing == null or !command_output_runtime.sameLifecycleId(existing.?.lifecycle_id, id)) {
                const owned_call_id = try alloc.dupe(u8, id.call_id);
                pending.lifecycle_id = .{
                    .turn_id = id.turn_id,
                    .call_id = owned_call_id,
                };
                pending.replace_lifecycle = true;
            }
        }
        return pending;
    }

    fn commitToolDetailStart(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        pending: *PendingToolDetailStart,
    ) void {
        const search = self.toolDetailSearch(entry_id);
        if (search.found) {
            const detail = &self.notebook.tool_details.items[search.index];
            const detail_before = toolDetailContent(detail);
            defer self.noteToolDetailChange(detail, detail_before);
            alloc.free(detail.tool_name);
            detail.tool_name = pending.tool_name.?;
            pending.tool_name = null;
            if (pending.captured_command) |value| detail.captured_command = value;
            if (pending.activity_kind) |kind| detail.activity_kind = kind;
            if (pending.command_placement) |placement| detail.command_placement = placement;
            if (pending.step_order) |order| detail.step_order = order;
            detail.streaming = pending.streaming;
            detail.provider_executed = pending.provider_executed;
            if (pending.arguments_json) |arguments_json| {
                if (detail.arguments_json) |old| alloc.free(old);
                detail.arguments_json = arguments_json;
                pending.arguments_json = null;
            }
            if (pending.replace_lifecycle) {
                if (detail.lifecycle_id) |previous| alloc.free(@constCast(previous.call_id));
                detail.lifecycle_id = pending.lifecycle_id;
                pending.lifecycle_id = null;
            }
            self.markTranscriptContentDirtyFrom(entry_id);
            return;
        }

        const detail = ToolDetailRecord{
            .entry_id = entry_id,
            .tool_name = pending.tool_name.?,
            .captured_command = pending.captured_command orelse false,
            .activity_kind = pending.activity_kind,
            .arguments_json = pending.arguments_json,
            .lifecycle_id = pending.lifecycle_id,
            .streaming = pending.streaming,
            .provider_executed = pending.provider_executed,
            .step_order = pending.step_order,
            .command_placement = pending.command_placement,
        };
        derived.noteEntryId(&self.notebook, entry_id);
        if (search.index == self.notebook.tool_details.items.len) {
            self.notebook.tool_details.appendAssumeCapacity(detail);
        } else {
            self.notebook.tool_details.insertAssumeCapacity(search.index, detail);
        }
        pending.tool_name = null;
        pending.arguments_json = null;
        pending.lifecycle_id = null;
        self.markTranscriptContentDirtyFrom(entry_id);
    }

    fn commitLifecycleToolDetailStart(
        self: *TranscriptRuntime,
        alloc: Allocator,
        lifecycle_id: types.ToolLifecycleId,
        entry_id: u32,
        pending: *PendingToolDetailStart,
    ) void {
        const classified = pending.captured_command;
        self.commitToolDetailStart(alloc, entry_id, pending);
        if (classified) |captured| {
            if (self.notebook.lifecycle_state.recordPtr(lifecycle_id)) |record| {
                record.captured_command = captured;
            }
        }
    }

    fn commitToolPresentationGroup(
        self: *TranscriptRuntime,
        entry_id: u32,
        lifecycle_id: types.ToolLifecycleId,
        presentation_group_id: ?types.ToolPresentationGroupId,
    ) void {
        const incoming = presentation_group_id orelse return;
        if (incoming.turn_id == 0 or
            incoming.anchor_step_id == 0 or
            incoming.turn_id != lifecycle_id.turn_id)
        {
            debug_trace.logf(
                "ui_activity",
                "invalid tool presentation group ignored turn_id={d} group_turn_id={d} anchor_step_id={d}",
                .{ lifecycle_id.turn_id, incoming.turn_id, incoming.anchor_step_id },
            );
            return;
        }
        const detail = self.toolDetailPtr(entry_id) orelse return;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        if (detail.presentation_group_id) |existing| {
            if (existing.turn_id != incoming.turn_id or
                existing.anchor_step_id != incoming.anchor_step_id)
            {
                debug_trace.logf(
                    "ui_activity",
                    "tool presentation group change ignored turn_id={d} existing_anchor_step_id={d} incoming_anchor_step_id={d}",
                    .{
                        lifecycle_id.turn_id,
                        existing.anchor_step_id,
                        incoming.anchor_step_id,
                    },
                );
            }
            return;
        }
        detail.presentation_group_id = incoming;
        self.markTranscriptContentDirtyFrom(entry_id);
    }

    fn updateToolDetailTerminal(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        lifecycle_id: ?types.ToolLifecycleId,
        tool_name: []const u8,
        activity_kind: types.ToolActivityKind,
        outcome: types.ToolOutcomeKind,
        result: ?[]const u8,
        result_memory: ?types.ToolResultMemory,
        command_artifact_handle: ?[]const u8,
        command_output_entry_id_override: ?u32,
    ) !void {
        var pending = try self.prepareToolDetailTerminal(
            alloc,
            lifecycle_id,
            activity_kind,
            result,
            result_memory,
            command_artifact_handle,
            command_output_entry_id_override,
            0,
        );
        defer pending.deinit(alloc);
        if (self.toolDetailForEntry(entry_id) == null) {
            try self.upsertToolDetailStart(alloc, entry_id, lifecycle_id, tool_name, activity_kind, null);
        }
        self.commitToolDetailTerminal(alloc, entry_id, activity_kind, outcome, &pending);
    }

    fn prepareToolDetailTerminal(
        self: *TranscriptRuntime,
        alloc: Allocator,
        lifecycle_id: ?types.ToolLifecycleId,
        activity_kind: types.ToolActivityKind,
        result: ?[]const u8,
        result_memory: ?types.ToolResultMemory,
        command_artifact_handle: ?[]const u8,
        command_output_entry_id_override: ?u32,
        command_process_entry_offset: u32,
    ) !PendingToolDetailTerminal {
        var pending: PendingToolDetailTerminal = .{};
        errdefer pending.deinit(alloc);
        if (result) |value| pending.result = try alloc.dupe(u8, value);
        if (result_memory) |memory| {
            if (memory.notice) |text| pending.notice = try alloc.dupe(u8, text);
        }
        const result_handle = if (result_memory) |memory| memory.output_handle else null;
        if (result_handle) |handle| pending.result_handle = try alloc.dupe(u8, handle);
        if (command_artifact_handle) |handle| {
            pending.command_artifact_handle = try alloc.dupe(u8, handle);
        }
        if (result_memory) |memory| {
            if (memory.command_output_replay) |replay| {
                pending.command_output_replay = try types.dupeCommandOutputReplay(alloc, replay);
            }
        }
        pending.command_process_presentation = if (result_memory) |memory|
            memory.command_process_presentation
        else
            null;
        pending.subagent_started = if (result_memory) |memory| memory.subagent_started else false;
        pending.opened_record = try types.dupeOpenedRecord(alloc, if (result_memory) |memory| memory.opened_record else null);
        pending.command_placement = if (result_memory) |memory| memory.command_placement else null;
        pending.command_output_entry_id = if (activity_kind == .command)
            command_output_entry_id_override orelse
                self.commandOutputEntryIdForLifecycle(lifecycle_id)
        else
            null;
        if (activity_kind == .command and pending.command_process_presentation != null and
            pending.command_output_entry_id == null)
        {
            pending.command_process_entry = try self.prepareCommandProcessPresentationEntry(
                alloc,
                lifecycle_id,
                command_process_entry_offset,
            );
            pending.command_output_entry_id = pending.command_process_entry.?.entry_id;
        }
        return pending;
    }

    fn commitToolDetailTerminal(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        activity_kind: types.ToolActivityKind,
        outcome: types.ToolOutcomeKind,
        pending: *PendingToolDetailTerminal,
    ) void {
        if (pending.command_process_entry) |*entry| {
            self.commitCommandProcessPresentationEntry(entry);
            pending.command_process_entry = null;
        }
        const detail = self.toolDetailPtr(entry_id).?;
        const detail_before = toolDetailContent(detail);
        defer self.noteToolDetailChange(detail, detail_before);
        detail.activity_kind = activity_kind;
        detail.outcome = outcome;
        // A call that ran had its whole arguments: one that completed, or
        // one with a result, as a provider's own search that failed has. A
        // provider's search ends with no start of fx's own to say so. One
        // cancelled or refused while its arguments streamed in has no result
        // and keeps what came.
        if (outcome == .completed or pending.result != null or pending.result_handle != null) detail.streaming = false;
        detail.fallback_disposition = null;
        if (pending.result) |owned| {
            if (detail.result) |old| alloc.free(old);
            detail.result = owned;
            pending.result = null;
        }
        if (pending.notice) |owned| {
            if (detail.notice) |old| alloc.free(old);
            detail.notice = owned;
            pending.notice = null;
        }
        if (pending.result_handle) |owned| {
            if (detail.result_handle) |old| alloc.free(old);
            detail.result_handle = owned;
            pending.result_handle = null;
        }
        if (pending.command_artifact_handle) |owned| {
            if (detail.command_artifact_handle) |old| alloc.free(old);
            detail.command_artifact_handle = owned;
            pending.command_artifact_handle = null;
        }
        if (pending.command_output_replay) |owned| {
            if (detail.command_output_replay) |old| {
                types.freeCommandOutputReplay(alloc, old);
            }
            detail.command_output_replay = owned;
            pending.command_output_replay = null;
        }
        detail.command_process_presentation = pending.command_process_presentation;
        detail.subagent_started = pending.subagent_started;
        if (pending.opened_record) |owned| {
            types.freeOpenedRecord(alloc, detail.opened_record);
            detail.opened_record = owned;
            pending.opened_record = null;
        }
        if (pending.command_placement) |placement| detail.command_placement = placement;
        if (activity_kind == .command) {
            detail.command_output_entry_id = pending.command_output_entry_id;
        }
        self.markTranscriptContentDirtyFrom(entry_id);
    }

    pub fn hasStoredResultDetails(self: *const TranscriptRuntime) bool {
        for (self.notebook.tool_details.items) |detail| {
            if (detail.result_handle != null or
                detail.command_artifact_handle != null or
                detail.command_output_replay != null) return true;
        }
        return false;
    }

    fn commandOutputEntryIdForLifecycle(
        self: *const TranscriptRuntime,
        lifecycle_id: ?types.ToolLifecycleId,
    ) ?u32 {
        const id = lifecycle_id orelse return null;
        for (self.notebook.command_output_blocks.items) |block| {
            if (!command_output_runtime.sameLifecycleId(block.lifecycle_id, id)) continue;
            return command_output_runtime.commandBlockEntryId(block);
        }
        return null;
    }

    fn prepareCommandProcessPresentationEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        lifecycle_id: ?types.ToolLifecycleId,
        entry_id_offset: u32,
    ) !PendingCommandProcessEntry {
        var pending: PendingCommandProcessEntry = .{
            .entry_id = self.notebook.next_entry_id +% entry_id_offset,
        };
        errdefer pending.deinit(alloc);
        pending.bytes = try alloc.alloc(u8, 0);

        const line_text = try alloc.alloc(u8, 0);
        var line_text_owned = true;
        errdefer if (line_text_owned) alloc.free(line_text);
        pending.block = .{ .entry_id = pending.entry_id };
        const block = &pending.block.?;
        if (lifecycle_id) |id| {
            const call_id = try alloc.dupe(u8, id.call_id);
            block.lifecycle_id = .{
                .turn_id = id.turn_id,
                .call_id = call_id,
            };
        }
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = line_text,
            .entry_id = pending.entry_id,
            .visible = false,
        });
        line_text_owned = false;
        try block.source_entry_ids.append(alloc, pending.entry_id);
        try self.notebook.entries.ensureUnusedCapacity(alloc, 1);
        try self.notebook.command_output_blocks.ensureUnusedCapacity(alloc, 1);
        return pending;
    }

    fn commitCommandProcessPresentationEntry(
        self: *TranscriptRuntime,
        pending: *PendingCommandProcessEntry,
    ) void {
        std.debug.assert(self.notebook.next_entry_id == pending.entry_id);
        self.notebook.next_entry_id +%= 1;
        replaceable_line.end(&self.notebook);
        const entry: TranscriptEntry = .{ .raw_bytes = .{
            .id = pending.entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .bytes = pending.bytes.?,
            .class = .command_output,
        } };
        derived.noteAppend(&self.notebook, .command_output);
        self.notebook.entries.appendAssumeCapacity(entry);
        pending.bytes = null;
        self.notebook.command_output_blocks.appendAssumeCapacity(pending.block.?);
        pending.block = null;
        self.markTranscriptContentDirtyFrom(pending.entry_id);
    }

    fn latestCommandOutputEntryId(self: *const TranscriptRuntime) ?u32 {
        var index = self.notebook.command_output_blocks.items.len;
        while (index > 0) {
            index -= 1;
            if (command_output_runtime.commandBlockEntryId(self.notebook.command_output_blocks.items[index])) |entry_id| return entry_id;
        }
        return null;
    }

    pub fn detailEntryIdForCommandOutputSource(
        self: *const TranscriptRuntime,
        source_entry_id: u32,
    ) ?u32 {
        for (self.notebook.command_output_blocks.items) |block| {
            if (!command_output_runtime.commandBlockOwnsEntry(block, source_entry_id)) continue;
            const lifecycle_id = block.lifecycle_id orelse return null;
            for (self.notebook.tool_details.items) |detail| {
                if (command_output_runtime.sameLifecycleId(
                    detail.lifecycle_id,
                    lifecycle_id,
                )) return detail.entry_id;
            }
            return null;
        }
        return null;
    }

    fn clearToolDetails(self: *TranscriptRuntime, alloc: Allocator) void {
        if (self.notebook.tool_details.items.len > 0) derived.noteAt(&self.notebook, 0);
        for (self.notebook.tool_details.items) |*detail| detail.deinit(alloc);
        self.notebook.tool_details.clearRetainingCapacity();
    }

    pub fn pruneToolDetailsForRetainedEntries(
        self: *TranscriptRuntime,
        alloc: Allocator,
        retained_entry_ids: *const transcript_store.EntryIdSet,
    ) void {
        var write_index: usize = 0;
        for (self.notebook.tool_details.items, 0..) |detail, read_index| {
            if (!retained_entry_ids.contains(detail.entry_id)) {
                var removed = detail;
                removed.deinit(alloc);
                continue;
            }
            if (write_index != read_index) {
                self.notebook.tool_details.items[write_index] = detail;
            }
            write_index += 1;
        }
        if (write_index != self.notebook.tool_details.items.len) derived.noteAt(&self.notebook, 0);
        self.notebook.tool_details.items.len = write_index;
    }

    pub fn clearFullTranscriptDetails(self: *TranscriptRuntime, alloc: Allocator) void {
        self.notebook.compact_transcript_source_cache.deinit(alloc);
        self.invalidateTranscriptArchive("cleared");
        self.resetFullTranscriptPageNavigation();
        self.transcript_archive_damaged = false;
        if (self.full_transcript_window_load.busy()) {
            self.full_transcript_installed_page_retired =
                self.full_transcript_installed_page != null;
        } else {
            self.discardInstalledFullTranscriptPage();
        }
        self.clearToolDetails(alloc);
        self.full_transcript = self.full_transcript.closed();
    }

    fn discardInstalledFullTranscriptPage(self: *TranscriptRuntime) void {
        if (self.full_transcript_installed_page) |*page| page.deinit();
        self.full_transcript_installed_page = null;
        self.full_transcript_installed_page_retired = false;
    }

    pub fn resetCommandOutputDisplay(self: *TranscriptRuntime, alloc: Allocator, reason: []const u8) void {
        return command_output_runtime.resetCommandOutputDisplay(self, alloc, reason);
    }

    /// Append a raw-bytes entry. Takes ownership of `bytes` — the slice
    /// must have been allocated by `alloc` and must not be freed by the
    /// caller; the entry is freed on `clearTranscript` or `deinit`.
    /// Returns the stamped entry id.
    pub fn appendRawBytesEntry(self: *TranscriptRuntime, alloc: Allocator, bytes: []const u8) !u32 {
        return transcript_store.appendRawBytesEntry(self, alloc, bytes);
    }

    pub fn appendRawBytesEntryClassified(
        self: *TranscriptRuntime,
        alloc: Allocator,
        bytes: []const u8,
        class: RawEntryClass,
    ) !u32 {
        return transcript_store.appendRawBytesEntryClassified(self, alloc, bytes, class);
    }

    pub fn appendRawBytesEntryClassifiedAt(
        self: *TranscriptRuntime,
        alloc: Allocator,
        bytes: []const u8,
        class: RawEntryClass,
        created_at_ms: i64,
    ) !u32 {
        return transcript_store.appendRawBytesEntryClassifiedAt(
            self,
            alloc,
            bytes,
            class,
            created_at_ms,
        );
    }

    pub fn insertRawBytesEntryClassifiedAfter(
        self: *TranscriptRuntime,
        alloc: Allocator,
        after_entry_id: u32,
        bytes: []const u8,
        class: RawEntryClass,
    ) !?u32 {
        return transcript_store.insertRawBytesEntryClassifiedAfter(self, alloc, after_entry_id, bytes, class);
    }

    pub fn insertRawBytesEntryClassifiedAt(
        self: *TranscriptRuntime,
        alloc: Allocator,
        index: usize,
        bytes: []const u8,
        class: RawEntryClass,
    ) !u32 {
        return transcript_store.insertRawBytesEntryClassifiedAt(self, alloc, index, bytes, class);
    }

    pub fn rowForEntryId(self: *TranscriptRuntime, entry_id: u32) ?u16 {
        return transcript_viewport_runtime.rowForEntryId(self, entry_id);
    }

    pub fn toolStatusEntryLabel(self: *const TranscriptRuntime, entry_id: u32) ?[]const u8 {
        return transcript_store.toolStatusEntryLabel(self, entry_id);
    }

    pub fn transientAssistantGapRows(self: *const TranscriptRuntime) u16 {
        return transcript_viewport_runtime.transientAssistantGapRows(self);
    }

    pub fn needsIdleFooterBottomReservation(self: *const TranscriptRuntime) bool {
        return transcript_viewport_runtime.needsIdleFooterBottomReservation(self);
    }

    pub fn idleFooterGapOffset(self: *const TranscriptRuntime) u16 {
        return transcript_viewport_runtime.idleFooterGapOffset(self);
    }

    pub fn bannerFooterGapOffset(self: *const TranscriptRuntime) u16 {
        return transcript_viewport_runtime.bannerFooterGapOffset(self);
    }

    pub fn preservedBottomReservationRows(self: *const TranscriptRuntime) u16 {
        return transcript_viewport_runtime.preservedBottomReservationRows(self);
    }

    pub fn trimTrailingBlankLines(self: *TranscriptRuntime) void {
        return transcript_store.trimTrailingBlankLines(self);
    }

    pub fn appendRawTranscriptEntry(self: *TranscriptRuntime, alloc: Allocator, text: []const u8) !u32 {
        return transcript_store.appendRawTranscriptEntry(self, alloc, text);
    }

    pub fn appendRawTranscriptEntryClassified(
        self: *TranscriptRuntime,
        alloc: Allocator,
        text: []const u8,
        class: RawEntryClass,
    ) !u32 {
        return transcript_store.appendRawTranscriptEntryClassified(self, alloc, text, class);
    }

    pub fn appendTurnSummaryEntry(self: *TranscriptRuntime, alloc: Allocator, summary: types.TurnSummary) !u32 {
        var line_buf: [128]u8 = undefined;
        const line = formatTurnSummaryLine(&line_buf, summary);
        const entry = try alloc.print("{s}{s}{s}\n", .{ ui_render.dim_style, line, ui_render.reset_style });
        const turn_recap = tool_group_projection.computeTurnRecap(
            alloc,
            self.notebook.entries.items,
            self.notebook.tool_details.items,
        ) catch |err| {
            alloc.free(entry);
            return err;
        };
        // The notebook owns `entry` and `turn_recap` once the append succeeds,
        // so only a failed append frees them here.
        const entry_id = transcript_store.appendRawBytesEntryClassifiedAt(
            self,
            alloc,
            entry,
            .turn_summary,
            if (summary.completed_at_ms > 0) summary.completed_at_ms else io_mod.milliTimestamp(),
        ) catch |err| {
            switch (turn_recap) {
                .text => |text| alloc.free(text),
                .uncomputed, .empty => {},
            }
            alloc.free(entry);
            return err;
        };
        self.notebook.entries.items[self.notebook.entries.items.len - 1].raw_bytes.turn_recap = turn_recap;
        derived.noteAt(&self.notebook, self.notebook.entries.items.len - 1);
        self.shrinkSpareEntriesCapacity(alloc);
        self.markTranscriptContentDirtyFrom(entry_id);
        try self.syncTranscriptWindow(alloc);
        return entry_id;
    }

    fn shrinkSpareEntriesCapacity(self: *TranscriptRuntime, alloc: Allocator) void {
        if (self.notebook.entries.capacity > self.notebook.entries.items.len) {
            self.notebook.entries.shrinkAndFree(alloc, self.notebook.entries.items.len);
        }
    }

    /// Hands retention to the transcript window: entries leave only when the
    /// window drops them, so the byte cap no longer applies. `saved` is false
    /// for a session without a session log.
    pub fn enableTranscriptWindow(self: *TranscriptRuntime, alloc: Allocator, saved: bool) !void {
        if (self.transcript_window) |*window| window.deinit(alloc);
        self.transcript_window = transcript_window_shell.Shell.init(saved);
        // Each window's trace starts here (tests/tla/drivers/transcript_window/binary-to-spec.ts).
        debug_trace.logf("transcript_window", "window_enabled saved={}", .{saved});
        try self.syncTranscriptWindow(alloc);
    }

    /// Reports new entries and finished live ones to the transcript window
    /// and removes the entries it drops.
    pub fn syncTranscriptWindow(self: *TranscriptRuntime, alloc: Allocator) !void {
        const window = if (self.transcript_window) |*value| value else return;
        // The window lists its drops in its own pending list, so a later failure
        // loses none and the next sync tries them again.
        const held = window.pending_drops.items.len;
        try window.sync(alloc, self.notebook.entries.items, &window.pending_drops);
        try self.applyTranscriptWindowDrops(alloc, window, window.pending_drops.items.len > held, "sync");
    }

    /// Sets whether the session writes a session log, enabling the window
    /// when it is not running yet.
    pub fn setTranscriptWindowSaved(self: *TranscriptRuntime, alloc: Allocator, saved: bool) !void {
        if (self.transcript_window) |*window| {
            window.state.config.saved = saved;
            return;
        }
        try self.enableTranscriptWindow(alloc, saved);
    }

    /// The entries were rebuilt from the session log on resume;
    /// `holds_previous_cycle` when they are the cycle before the newest
    /// compaction, which had no turn since (`Session.visitHistorySinceCompaction`).
    /// Then the window applies that compaction as it applies a live one: the
    /// entries stay on screen, a resize before the next turn end reprints
    /// them, and after it they leave memory as they scroll off.
    pub fn transcriptWindowResumed(self: *TranscriptRuntime, alloc: Allocator, holds_previous_cycle: bool) !void {
        // Which cycle is "one back" changed with the session.
        self.invalidateTranscriptArchive("resumed");
        const window = if (self.transcript_window) |*value| value else return;
        try window.resumed(alloc, self.notebook.entries.items);
        if (holds_previous_cycle) try self.transcriptWindowCompacted(alloc);
    }

    /// The session compacted its context, after the session log committed it.
    pub fn transcriptWindowCompacted(self: *TranscriptRuntime, alloc: Allocator) !void {
        self.invalidateTranscriptArchive("compacted");
        self.shrinkSpareEntriesCapacity(alloc);
        const window = if (self.transcript_window) |*value| value else return;
        const held = window.pending_drops.items.len;
        try window.compacted(alloc, self.notebook.entries.items, &window.pending_drops);
        try self.applyTranscriptWindowDrops(alloc, window, window.pending_drops.items.len > held, "compacted");
    }

    /// Removes the dropped entries that are off screen. The main screen
    /// repaints its live area from the entries every frame, so an entry with a
    /// row below the rows released into terminal history stays until it
    /// scrolls off; the next sync tries it again.
    fn applyTranscriptWindowDrops(
        self: *TranscriptRuntime,
        alloc: Allocator,
        window: *transcript_window_shell.Shell,
        dropped: bool,
        kind: []const u8,
    ) !void {
        // The previous cycle left memory: "one back" now means it, not the
        // cycle before it.
        if (dropped) self.invalidateTranscriptArchive("previous_cycle_dropped");
        if (window.pending_drops.items.len == 0) return;
        var hold = try self.transcriptWindowDropHold(alloc);
        defer hold.deinit(alloc);
        _ = try self.dropPendingEntries(alloc, window, &hold, kind);
    }

    /// Drops the pending entries that `hold` does not hold. Every step that can
    /// fail runs before `pending_drops` changes, and a failed drop puts back the
    /// entries still in the notebook.
    fn dropPendingEntries(
        self: *TranscriptRuntime,
        alloc: Allocator,
        window: *transcript_window_shell.Shell,
        hold: *const TranscriptWindowDropHold,
        kind: []const u8,
    ) !usize {
        var ready: std.ArrayList(u32) = .empty;
        defer ready.deinit(alloc);
        for (window.pending_drops.items) |id| {
            if (!hold.holds(id)) try ready.append(alloc, id);
        }
        const kept = window.pending_drops.items.len - ready.items.len;
        if (kept > 0) debug_trace.logf("transcript_window", "drop held entries={d} on screen", .{kept});
        if (ready.items.len == 0) return 0;

        var going: transcript_store.EntryIdSet = .empty;
        defer going.deinit(alloc);
        try going.ensureTotalCapacity(alloc, @intCast(ready.items.len));
        for (ready.items) |id| going.putAssumeCapacity(id, {});

        var still_pending: usize = 0;
        for (window.pending_drops.items) |id| {
            if (going.contains(id)) continue;
            window.pending_drops.items[still_pending] = id;
            still_pending += 1;
        }
        window.pending_drops.shrinkRetainingCapacity(still_pending);

        _ = transcript_store.dropEntriesAtomic(self, alloc, ready.items) catch |err| {
            // Only ids still in the notebook go back, and since a failed drop leaves the notebook as it was, that is every id that left the list.
            var restored: usize = 0;
            for (self.notebook.entries.items) |entry| {
                if (!going.contains(entry.id())) continue;
                window.pending_drops.appendAssumeCapacity(entry.id());
                restored += 1;
            }
            debug_trace.logf("transcript_window", "drop failed: kind={s} kept entries={d} pending reason={s}", .{ kind, restored, @errorName(err) });
            return err;
        };
        return ready.items.len;
    }

    /// The screen is about to be cleared and replayed from the entries: the
    /// drops held for rows on screen can go, so the replay starts at the
    /// held cycle. A flow with none of its rows written yet is the
    /// exception: its first frame writes no replay and owes every row, which
    /// still shows the cycle before the newest compaction, so those entries
    /// stay until the history replay has written them.
    pub fn transcriptWindowScreenCleared(self: *TranscriptRuntime, alloc: Allocator) !void {
        const window = if (self.transcript_window) |*value| value else return;
        if (window.pending_drops.items.len == 0) return;
        if (self.flow_unwritten) {
            debug_trace.logf("transcript_window", "screen cleared: keeping held drops entries={d} reason=flow_unwritten", .{window.pending_drops.items.len});
            return;
        }
        const hold: TranscriptWindowDropHold = .none;
        const released = try self.dropPendingEntries(alloc, window, &hold, "screen_cleared");
        debug_trace.logf("transcript_window", "screen cleared: releasing held drops entries={d}", .{released});
    }

    const TranscriptWindowDropHold = union(enum) {
        /// Nothing is on screen: no frame is committed.
        none,
        /// The screen is in a state the drop must not disturb.
        all,
        entries: std.AutoHashMapUnmanaged(u32, void),

        fn holds(self: *const TranscriptWindowDropHold, id: u32) bool {
            return switch (self.*) {
                .none => false,
                .all => true,
                .entries => |set| set.contains(id),
            };
        }

        fn deinit(self: *TranscriptWindowDropHold, alloc: Allocator) void {
            if (self.* == .entries) self.entries.deinit(alloc);
        }
    };

    /// The entries with a row in the committed frame's live area, below the
    /// rows released into terminal history.
    fn transcriptWindowDropHold(self: *TranscriptRuntime, alloc: Allocator) !TranscriptWindowDropHold {
        if (self.fullTranscriptActive()) return .all;
        // A flow with none of its rows written yet owes all of them;
        // after its first frame the history offset says which rows are
        // written.
        if (self.flow_unwritten) return .all;
        const history = switch (self.transcript_commit_state) {
            .invalid => return .none,
            .stable => |anchor| anchor.history_visual_offset,
            .recovering => return .all,
        };
        var committed = (try self.prepareCommittedRetentionSource(alloc)) orelse return .all;
        defer committed.deinit(alloc);
        if (committed.bytes.len == 0) return .none;
        try committed.ensureLineIndex(alloc);
        if (committed.line_provenance.len + 1 != committed.transcript_visual_row_offsets.len) return .all;
        var set: std.AutoHashMapUnmanaged(u32, void) = .empty;
        errdefer set.deinit(alloc);
        var owner: ?u32 = null;
        for (committed.line_provenance, 0..) |line, index| {
            owner = source_preparation.publication_owner(owner, line);
            if (committed.transcript_visual_row_offsets[index + 1] <= history) continue;
            if (owner) |id| try set.put(alloc, id, {});
        }
        return .{ .entries = set };
    }

    /// Swap the bytes of the `raw_bytes` entry with `entry_id` to a dup of
    /// `new_bytes` and regenerate the transcript byte buffer. Returns false
    /// when no such entry exists (e.g. cleared by `clearTranscript`).
    pub fn updateRawBytesEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        entry_id: u32,
        new_bytes: []const u8,
    ) !bool {
        return transcript_store.updateRawBytesEntry(self, alloc, entry_id, new_bytes);
    }

    pub fn setRawEntryClass(self: *TranscriptRuntime, entry_id: u32, class: RawEntryClass) bool {
        return transcript_store.setRawEntryClass(self, entry_id, class);
    }

    pub fn rawEntryClass(self: *const TranscriptRuntime, entry_id: u32) ?RawEntryClass {
        return transcript_store.rawEntryClass(self, entry_id);
    }

    /// Renders and records one borrowed user turn as a single transcript
    /// mutation. The caller retains ownership of `user` and `skill_tokens`
    /// on success and error.
    pub fn writeUserPromptCard(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        user: types.UserTurn,
        has_prior_turns: bool,
        skill_tokens: []const input_visual_layout.SkillTokenSpan,
    ) !u32 {
        return transcript_store.writeUserPromptCard(
            self,
            alloc,
            metrics,
            user,
            has_prior_turns,
            skill_tokens,
        );
    }

    /// Consumes `turn` regardless of outcome. All owned slices must use `alloc`;
    /// the entry owns them on success and this method frees them on failure.
    /// Returns the stamped entry id.
    pub fn appendUserTurnOwned(self: *TranscriptRuntime, alloc: Allocator, turn: types.UserTurn) !u32 {
        return transcript_store.appendUserTurnOwned(self, alloc, turn);
    }

    pub fn appendUserTurnOwnedWithSkillTokens(
        self: *TranscriptRuntime,
        alloc: Allocator,
        turn: types.UserTurn,
        skill_tokens: []const input_visual_layout.SkillTokenSpan,
    ) !u32 {
        return transcript_store.appendUserTurnOwnedWithSkillTokens(self, alloc, turn, skill_tokens);
    }

    /// Open a new assistant-turn entry and return its id. Callers that
    /// need to extend the segments text should re-resolve the pointer
    /// with `lookupAssistantSegments(id)` immediately before each use;
    /// a raw segments pointer held across any subsequent `entries`
    /// append is invalidated by ArrayList realloc.
    pub fn appendAssistantTurnEntry(self: *TranscriptRuntime, alloc: Allocator) !u32 {
        return transcript_store.appendAssistantTurnEntry(self, alloc);
    }

    /// Takes ownership of `table` only when it returns successfully.
    pub fn appendAssistantTableOwned(
        self: *TranscriptRuntime,
        alloc: Allocator,
        table: @import("../../core/agent/assistant_presentation.zig").TablePayload,
    ) !u32 {
        return transcript_store.appendAssistantTableOwned(self, alloc, table);
    }

    /// Takes ownership of `block` only when it returns successfully.
    pub fn appendAssistantCodeBlockOwned(
        self: *TranscriptRuntime,
        alloc: Allocator,
        block: @import("../../core/agent/assistant_presentation.zig").CodeBlockPayload,
    ) !u32 {
        return transcript_store.appendAssistantCodeBlockOwned(self, alloc, block);
    }

    pub fn appendAssistantThematicRule(self: *TranscriptRuntime, alloc: Allocator) !u32 {
        return transcript_store.appendAssistantThematicRule(self, alloc);
    }

    /// Copies `answers`; the caller keeps its own.
    pub fn appendQuestionAnswers(self: *TranscriptRuntime, alloc: Allocator, answers: []const types.QuestionAnswer) !u32 {
        return transcript_store.appendQuestionAnswers(self, alloc, answers);
    }

    /// Marks open provisional `ask_user_question` rows as superseded once the
    /// interactive question prompt opens on screen, so `● Pending question`
    /// clears when the prompt takes over instead of displacing rows above it.
    pub fn supersedePendingAskStatuses(self: *TranscriptRuntime) void {
        transcript_store.supersedePendingAskStatuses(self);
    }

    /// Walk `entries` and return a pointer to the segments of the
    /// assistant-turn entry with `id`, or null if no such entry exists
    /// (including when `id` belongs to a `raw_bytes` or `user_turn`
    /// entry). The returned pointer is stable only until the next
    /// `entries` append; resolve immediately before use.
    pub fn lookupAssistantSegments(self: *TranscriptRuntime, id: u32) ?*AssistantTurnSegments {
        return transcript_store.lookupAssistantSegments(self, id);
    }

    /// Return a pointer to the trailing entry's segments if that entry
    /// is an assistant turn; otherwise null. Used by the pacer to
    /// append to the in-progress response instead of opening a new
    /// turn when mid-stream.
    /// An answer attempt starts. Earlier text has shown, so entries from
    /// `next_entry_id` on belong to this attempt.
    pub fn markAssistantAttemptStart(self: *TranscriptRuntime) void {
        self.notebook.assistant_attempt_first_entry_id = self.notebook.next_entry_id;
    }

    /// The text just shown is a line fx wrote between steps. Marks the text
    /// entry that holds it, so the main screen draws the calls after it below
    /// it, as it does after a notice.
    pub fn markOperationalText(self: *TranscriptRuntime) void {
        switch (transcript_store.markTrailingTextOperational(self)) {
            .marked => |entry_id| self.markTranscriptContentDirtyFrom(entry_id),
            .unchanged => {},
            .no_trailing_text => debug_trace.logf(
                "transcript",
                "operational_text_unmarked reason=no_trailing_text entries={d}",
                .{self.notebook.entries.items.len},
            ),
        }
    }

    pub fn hideEntryInline(self: *TranscriptRuntime, entry_id: u32) bool {
        return transcript_store.hideEntryInline(self, entry_id);
    }

    /// Removes what the current answer attempt added, so a restarted answer
    /// streams in its place. That works only while none of it is final: the
    /// attempt added at most the writable assistant entry at the tail, and
    /// no row of it entered terminal history. A finished table or code block
    /// is final at once, and a resize can push writable rows into history.
    /// Returns false, changing nothing, when the attempt's output must stay.
    pub fn discardAssistantAttempt(self: *TranscriptRuntime, alloc: Allocator) !bool {
        const first = self.notebook.assistant_attempt_first_entry_id orelse return false;
        const entries = self.notebook.entries.items;
        var added: usize = 0;
        while (added < entries.len and entries[entries.len - 1 - added].id() >= first) added += 1;
        // Everything the attempt produced is still unshown or live tail text.
        if (added == 0) {
            self.discardStagedAssistantTail();
            self.clearAssistantTail(alloc);
            return true;
        }
        if (added > 1 or entries[entries.len - 1] != .assistant_turn) return false;
        const tail_id = entries[entries.len - 1].id();
        if (try self.entryReachedHistory(alloc, tail_id)) return false;

        try self.assertCanMutateTranscript();
        self.discardStagedAssistantTail();
        self.clearAssistantTail(alloc);
        derived.noteMoved(&self.notebook, self.notebook.entries.items.len - 1);
        var removed = self.notebook.entries.orderedRemove(self.notebook.entries.items.len - 1);
        removed.deinit(alloc);
        try self.rebuildTranscriptCacheAfterStructuredRewrite(alloc, "restarted answer");
        self.recomputeCursorFromTranscript();
        self.forgetShimmer();
        self.markTranscriptStructureDirty();
        debug_trace.logf("transcript", "restarted answer removed entry_id={d}", .{tail_id});
        return true;
    }

    /// Whether any row of entry `id` has entered terminal history, where fx
    /// can no longer change it.
    fn entryReachedHistory(self: *const TranscriptRuntime, alloc: Allocator, id: u32) !bool {
        var source = (try self.prepareCommittedRetentionSourceInterruptible(alloc, null)) orelse return false;
        defer source.deinit(alloc);
        const history = self.transcriptCommitDiagnostic().history_visual_offset;
        var owner: ?u32 = null;
        for (source.line_provenance, 0..) |line, index| {
            owner = source_preparation.publication_owner(owner, line);
            const owned = if (owner) |entry_id| entry_id == id else false;
            if (owned and source.transcript_visual_row_offsets[index] < history) return true;
        }
        return false;
    }

    /// Appends paced text to the trailing assistant entry, creating one if needed,
    /// and mirrors it into the transcript buffer. Using `writeTranscript` here
    /// would also create raw entries and double-count content during reflow.
    pub fn streamAssistantChunk(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        text: []const u8,
    ) !u32 {
        const transcript_was_pending = self.render_requests.hasReason(.transcript);
        const entry_id = try transcript_store.streamAssistantChunk(self, alloc, metrics, text);
        if (!transcript_was_pending and
            self.nativeHistoryActive() and
            std.mem.findScalar(u8, text, '\n') == null)
        {
            self.render_requests.clearReason(.transcript);
            debug_trace.logf(
                "scroll",
                "assistant_partial_paint_deferred bytes={d} entry_id={d}",
                .{ text.len, entry_id },
            );
        }
        return entry_id;
    }

    pub fn retintEntriesForTheme(
        self: *TranscriptRuntime,
        alloc: Allocator,
        from: shared_theme.Theme,
        to: shared_theme.Theme,
    ) !void {
        return transcript_store.retintEntriesForTheme(self, alloc, from, to);
    }

    pub fn redrawEntriesInActiveStyles(self: *TranscriptRuntime, alloc: Allocator) !void {
        return transcript_store.redrawEntriesInActiveStyles(self, alloc);
    }

    pub fn setTranscriptPresentationDepth(
        self: *TranscriptRuntime,
        alloc: Allocator,
        depth: transcript_presentation.Depth,
    ) !bool {
        const current = self.full_transcript.depth;
        if (current == depth) {
            if (depth == .inline_mode) {
                self.full_transcript_restore_open_pending = false;
            }
            return false;
        }
        const restored_open = current == .inline_mode and
            depth != .inline_mode and
            self.full_transcript_restore_open_pending;
        if (current == .inline_mode and depth != .inline_mode) {
            self.full_transcript_prepared_page_visible = false;
            self.full_transcript_open_content_revision = self.notebook.full_transcript_content_revision;
            self.full_transcript_open_cols = self.layout.cols;
            self.full_transcript_open_rows = self.layout.rows;
            if (!restored_open) try self.captureFullTranscriptAnchor(alloc);
        }
        self.full_transcript = self.full_transcript.with_depth(depth);
        if (depth != .inline_mode) self.full_transcript_restore_open_pending = false;
        if (depth == .inline_mode) {
            self.full_transcript_restore_open_pending = false;
            self.full_transcript_open_content_revision = null;
            self.full_transcript_open_cols = 0;
            self.full_transcript_open_rows = 0;
            self.resetFullTranscriptPageNavigation();
        }
        self.markTranscriptDirty();
        return true;
    }

    pub fn fullTranscriptPrimaryRestore(self: *const TranscriptRuntime) FullTranscriptPrimaryRestore {
        const open_revision = self.full_transcript_open_content_revision orelse return .changed;
        const same_geometry = self.full_transcript_open_cols == self.layout.cols and
            self.full_transcript_open_rows == self.layout.rows;
        const needs_repair = !same_geometry or
            self.terminal_reset_pending or
            self.resize_history_row_delta != null;
        if (needs_repair) return .resized;
        return if (open_revision != self.notebook.full_transcript_content_revision) .changed else .exact;
    }

    pub fn retainRestoredPrimaryTranscript(self: *TranscriptRuntime) void {
        self.transcript_band_dirty = false;
        self.render_requests.clearReason(.transcript);
        self.render_requests.request(.footer);
        debug_trace.logf(
            "full_transcript_cache",
            "close reused restored primary transcript revision={d}",
            .{self.notebook.full_transcript_content_revision},
        );
    }

    pub fn repaintRestoredPrimaryTranscriptAfterResize(self: *TranscriptRuntime) void {
        self.terminal_reset_pending = true;
        self.resize_history_row_delta = null;
        self.pending_resize_observation = null;
        self.render_requests.acknowledgeSettledResizeCommit();
        self.invalidateTranscriptAnchor("full transcript restored resized primary");
        // A visible-band repaint can discard rows displaced by terminal reflow.
        // Rebuild them through normal resize recovery after restoring the primary screen.
        if (self.layout.rows > 0) {
            self.render_requests.requestInvalidation(.{
                .reason = .external_clear,
                .top = if (self.owned_top_row == 0 or self.owned_top_row > self.layout.rows) 1 else self.owned_top_row,
                .bottom = self.layout.rows,
            });
        }
        debug_trace.logf(
            "full_transcript_cache",
            "close repaints restored resized primary revision={d} layout={d}x{d}",
            .{ self.notebook.full_transcript_content_revision, self.layout.cols, self.layout.rows },
        );
    }

    fn captureFullTranscriptAnchor(self: *TranscriptRuntime, alloc: Allocator) !void {
        _ = alloc;
        self.full_transcript = self.full_transcript.clear_anchor();
        const selection = self.last_viewport_selection orelse return;
        const provenance = self.committedRowProvenance();
        var source: ?transcript_blocks.LineProvenance = null;
        for (provenance) |row| {
            if (row.row < selection.top_row) continue;
            source = row.source;
            break;
        }
        const source_entry_id = switch (source orelse return) {
            .entry => |entry| entry.entry_id,
            .folded_command_output => |output| output.entry_id,
            else => null,
        };
        const anchor_entry_id = if (source_entry_id) |entry_id|
            self.detailEntryIdForCommandOutputSource(entry_id) orelse entry_id
        else
            null;
        self.full_transcript = self.full_transcript.capture_anchor(anchor_entry_id);
    }

    pub fn fullTranscriptActive(self: *const TranscriptRuntime) bool {
        return self.full_transcript.depth.active();
    }

    pub fn fullTranscriptFocusedWorkActive(self: *const TranscriptRuntime) bool {
        return self.full_transcript_window_load.busy() or
            (self.full_transcript_page_load.busy() and
                self.full_transcript_open_request != null);
    }

    pub fn transcriptPresentationDepth(
        self: *const TranscriptRuntime,
    ) transcript_presentation.Depth {
        return self.full_transcript.depth;
    }

    pub const FullTranscriptViewportSnapshot = struct {
        presentation: transcript_presentation.Snapshot,
        page_anchor: full_transcript_page.Anchor,
    };

    pub fn snapshotFullTranscriptViewport(
        self: *const TranscriptRuntime,
    ) FullTranscriptViewportSnapshot {
        return .{
            .presentation = self.full_transcript.snapshot(),
            .page_anchor = self.full_transcript_page_anchor,
        };
    }

    pub fn restoreFullTranscriptViewport(
        self: *TranscriptRuntime,
        snapshot: FullTranscriptViewportSnapshot,
    ) void {
        self.full_transcript = .from_snapshot(snapshot.presentation);
        self.full_transcript_page_anchor = snapshot.page_anchor;
        self.markTranscriptDirty();
    }

    pub fn requestTailViewport(
        self: *TranscriptRuntime,
        request: viewport_selection.TailViewportPolicy,
    ) void {
        const changed = if (self.tail_viewport_request) |current|
            !std.meta.eql(current, request)
        else
            true;
        self.tail_viewport_request = request;
        self.tail_viewport_resolution = null;
        const has_committed_anchor = switch (self.transcript_commit_state) {
            .invalid => false,
            .stable, .recovering => true,
        };
        if (changed and has_committed_anchor) {
            self.invalidateTranscriptAnchor("tail viewport changed");
        }
    }

    pub fn resolvedTailViewport(
        self: *const TranscriptRuntime,
    ) ?viewport_selection.TailOffsetResolution {
        return self.tail_viewport_resolution;
    }

    pub fn closeFullTranscriptState(self: *TranscriptRuntime) void {
        self.full_transcript = self.full_transcript.closed();
        self.resetFullTranscriptPageNavigation();
    }

    /// Whether the newest Ctrl+O pages join an older cycle from the session
    /// log (`transcript_archive_available` is set only when resume left older
    /// cycles unloaded).
    pub fn ctrlOJoinsPreviousCycle(self: *const TranscriptRuntime) bool {
        return self.transcript_archive_available;
    }

    /// The newest older cycle Ctrl+O shows on pages of its own.
    fn firstPagedBack(self: *const TranscriptRuntime) u32 {
        return if (self.ctrlOJoinsPreviousCycle()) 2 else 1;
    }

    /// The newest pages' entries, or null while the cycle they join is not
    /// loaded.
    fn joinedPageStore(self: *const TranscriptRuntime) ?JoinedPageStore {
        const held_only: JoinedPageStore = .{ .archived = &.{}, .held = self.notebook.entries.items };
        if (!self.ctrlOJoinsPreviousCycle()) return held_only;
        const previous = self.archiveFor(1) orelse {
            // Its read ended with nothing to install: the newest pages go
            // on without it, and the footer says why.
            if (self.transcript_archive_unread_back == 1) return held_only;
            return null;
        };
        return .{ .trimmed = previous.trimmed, .archived = previous.runtime.notebook.entries.items, .held = self.notebook.entries.items };
    }

    /// The page above the one at `anchor` over `range`: the previous page of
    /// the same entries, else the newest older cycle in the session log,
    /// else none.
    pub fn olderPageAnchor(self: *const TranscriptRuntime, anchor: full_transcript_page.Anchor, range: full_transcript_page.SourceRange) ?full_transcript_page.Anchor {
        if (full_transcript_page.previousAnchor(range)) |previous| return pageAnchorInStore(anchor, previous.entry_index);
        return switch (anchor) {
            .tail, .entry_index => if (!self.transcript_archive_available)
                null
            else if (!self.ctrlOJoinsPreviousCycle())
                .{ .archive = .{ .back = 1, .entry_index = std.math.maxInt(usize) } }
            else if (self.archiveFor(1)) |previous|
                if (previous.has_older) .{ .archive = .{ .back = 2, .entry_index = std.math.maxInt(usize) } } else null
            else
                null,
            .archive => |archive| if (self.archiveFor(archive.back)) |held|
                if (held.has_older) .{ .archive = .{ .back = archive.back + 1, .entry_index = std.math.maxInt(usize) } } else null
            else
                null,
        };
    }

    /// The page below the one at `anchor` over `range`: the next page of the
    /// same entries, else the next newer cycle, else the held entries.
    pub fn newerPageAnchor(self: *const TranscriptRuntime, anchor: full_transcript_page.Anchor, range: full_transcript_page.SourceRange) ?full_transcript_page.Anchor {
        if (anchor == .tail) return null;
        const total = self.pageStoreLen(anchor) orelse return null;
        if (full_transcript_page.nextAnchor(range, total)) |next| return pageAnchorInStore(anchor, next.entry_index);
        return switch (anchor) {
            .tail, .entry_index => null,
            .archive => |archive| if (archive.back > self.firstPagedBack())
                .{ .archive = .{ .back = archive.back - 1, .entry_index = 0 } }
            else
                .{ .entry_index = 0 },
        };
    }

    fn pageAnchorInStore(anchor: full_transcript_page.Anchor, index: usize) full_transcript_page.Anchor {
        return switch (anchor) {
            .tail, .entry_index => .{ .entry_index = index },
            .archive => |archive| .{ .archive = .{ .back = archive.back, .entry_index = index } },
        };
    }

    /// How many entries a page anchor ranges over, or null for a cycle not
    /// loaded.
    fn pageStoreLen(self: *const TranscriptRuntime, anchor: full_transcript_page.Anchor) ?usize {
        return switch (anchor) {
            .tail, .entry_index => if (self.joinedPageStore()) |store| store.len() else null,
            .archive => |archive| if (self.archiveFor(archive.back)) |held| held.runtime.notebook.entries.items.len else null,
        };
    }

    fn pageStoreEntryId(self: *const TranscriptRuntime, anchor: full_transcript_page.Anchor, index: usize) ?u32 {
        return switch (anchor) {
            .tail, .entry_index => if (self.joinedPageStore()) |store| store.entryId(index) else null,
            .archive => |archive| {
                const held = self.archiveFor(archive.back) orelse return null;
                const entries = held.runtime.notebook.entries.items;
                return if (index < entries.len) entries[index].id() else null;
            },
        };
    }

    /// The cycle a page anchor needs loaded, or null for none.
    fn pageStoreArchiveBack(self: *const TranscriptRuntime, anchor: full_transcript_page.Anchor) ?u32 {
        return switch (anchor) {
            .archive => |archive| archive.back,
            .tail, .entry_index => if (self.ctrlOJoinsPreviousCycle()) 1 else null,
        };
    }

    fn archiveFor(self: *const TranscriptRuntime, back: u32) ?*const TranscriptArchive {
        const held = if (self.transcript_archive) |*value| value else return null;
        return if (held.back == back) held else null;
    }

    /// Moves Ctrl+O to the page at `anchor`, landing on its `land` entry; a
    /// cycle not loaded yet is requested from the app and landed on once it
    /// is installed.
    pub fn moveToFullTranscriptPage(self: *TranscriptRuntime, anchor: full_transcript_page.Anchor, land: ArchiveLanding) void {
        self.full_transcript_page_anchor = anchor;
        const total = self.pageStoreLen(anchor) orelse {
            const back = self.pageStoreArchiveBack(anchor) orelse return;
            self.transcript_archive_request = back;
            self.transcript_archive_boundary = land;
            debug_trace.logf("full_transcript_cache", "archive_requested back={d} land={s}", .{ back, @tagName(land) });
            return;
        };
        if (total == 0) return;
        const index = switch (anchor) {
            .tail => return,
            .entry_index => |value| value,
            .archive => |archive| archive.entry_index,
        };
        const land_index = @min(index, total - 1);
        const entry_id = self.pageStoreEntryId(anchor, land_index) orelse {
            // An entry the trimmed cycle let go: the whole cycle loads, and
            // Ctrl+O lands on that entry, whose index the load keeps.
            const back = self.pageStoreArchiveBack(anchor) orelse return;
            self.transcript_archive_request = back;
            self.transcript_archive_boundary = null;
            self.transcript_archive_land_index = land_index;
            debug_trace.logf("full_transcript_cache", "archive_requested back={d} land_index={d} reason=trimmed", .{ back, land_index });
            return;
        };
        self.landOnPageEntry(entry_id, land);
    }

    /// A page down shows the entry from its start, a page up up to its end.
    fn landOnPageEntry(self: *TranscriptRuntime, entry_id: u32, land: ArchiveLanding) void {
        self.full_transcript = switch (land) {
            .first => self.full_transcript.select_page_boundary(entry_id),
            .last => self.full_transcript.select_page_end(entry_id),
        };
    }

    /// Installs a cycle the app replayed from the session log for Ctrl+O,
    /// replacing the one held, and lands on it when a page was waiting for
    /// it. Takes ownership of `archived`, allocated with `alloc`.
    pub fn installTranscriptArchive(
        self: *TranscriptRuntime,
        alloc: Allocator,
        back: u32,
        has_older: bool,
        archived: TranscriptRuntime,
        /// Reading the cycle, or finding where it starts, stopped at a
        /// damaged log line.
        damaged: bool,
    ) !void {
        // Its ids are apart from the live ones (`archiveEntryIdBase`), so a
        // page can join it to the held entries.
        std.debug.assert(archived.notebook.entries.items.len == 0 or archived.notebook.entries.items[0].id() >= archiveEntryIdBase(0));
        if (!self.fullTranscriptOpenOrOpening() and (back != 1 or !self.ctrlOJoinsPreviousCycle())) {
            // Read for a Ctrl+O that closed since: only the cycle the newest
            // pages join stays while it is closed, and the one held stays.
            var dropped = archived;
            dropped.deinit(alloc);
            if (self.transcript_archive_request == back) self.transcript_archive_request = null;
            debug_trace.logf("full_transcript_cache", "archive_dropped back={d} reason=closed_not_joined", .{back});
            return;
        }
        const owned = try alloc.create(TranscriptRuntime);
        owned.* = archived;
        self.discardTranscriptArchive();
        self.transcript_archive = .{ .back = back, .has_older = has_older, .runtime = owned, .alloc = alloc };
        debug_trace.logf("full_transcript_cache", "archive_installed back={d} entries={d} has_older={} damaged={}", .{ back, owned.notebook.entries.items.len, has_older, damaged });
        self.transcript_archive_failed = false;
        if (self.transcript_archive_unread_back == back) self.transcript_archive_unread_back = null;
        if (damaged) self.transcript_archive_damaged = true;
        if (self.transcript_archive_request == back) self.transcript_archive_request = null;
        // Read while Ctrl+O was closed: keep only what the newest page shows.
        if (!self.fullTranscriptOpenOrOpening()) {
            self.keepTranscriptArchiveForNewestPage();
            return;
        }
        if (self.transcript_archive_land_index) |land_index| {
            self.transcript_archive_land_index = null;
            self.transcript_archive_boundary = null;
            const anchor = self.full_transcript_page_anchor;
            if (self.pageStoreArchiveBack(anchor) != back) return;
            // A damaged line can end the read before the entry the page
            // asked for: it lands on the last entry there is.
            const total = self.pageStoreLen(anchor) orelse return;
            if (total == 0) return;
            const index = @min(land_index, total - 1);
            self.full_transcript_page_anchor = switch (anchor) {
                .tail => .tail,
                .entry_index => .{ .entry_index = index },
                .archive => |archive| .{ .archive = .{ .back = archive.back, .entry_index = index } },
            };
            const entry_id = self.pageStoreEntryId(anchor, index) orelse return;
            self.full_transcript = self.full_transcript.select_page_boundary(entry_id);
            return;
        }
        const land = self.transcript_archive_boundary orelse return;
        self.transcript_archive_boundary = null;
        const anchor = self.full_transcript_page_anchor;
        if (self.pageStoreArchiveBack(anchor) != back) return;
        const total = self.pageStoreLen(anchor) orelse return;
        if (total == 0) return;
        const index: usize = switch (land) {
            .first => 0,
            .last => total - 1,
        };
        self.full_transcript_page_anchor = switch (anchor) {
            .archive => .{ .archive = .{ .back = back, .entry_index = index } },
            .tail, .entry_index => .{ .entry_index = index },
        };
        const entry_id = self.pageStoreEntryId(anchor, index) orelse return;
        self.landOnPageEntry(entry_id, land);
    }

    /// The app could not load the requested cycle: Ctrl+O stays on the held
    /// entries, and its footer says the older history could not load. A read
    /// for a closed Ctrl+O says nothing; the next open reads again.
    pub fn failTranscriptArchive(self: *TranscriptRuntime) void {
        if (self.fullTranscriptOpenOrOpening()) {
            self.transcript_archive_failed = true;
            self.holdUnreadCycle();
        } else {
            self.transcript_archive_prewarm_spent = self.transcript_archive_generation;
        }
        self.endTranscriptArchiveRequest();
    }

    /// A damaged log line hides the cycle Ctrl+O asked for: it stays on the
    /// entries it has, and its footer says older history couldn't be read.
    /// Asking again reads the same damage, so it does not offer a retry.
    pub fn damageTranscriptArchive(self: *TranscriptRuntime) void {
        self.holdUnreadCycle();
        self.transcript_archive_damaged = true;
        self.endTranscriptArchiveRequest();
    }

    /// Notes that the requested cycle could not be read. A page above the
    /// newest one asked for the entries a trimmed joined cycle let go, and
    /// asking again reads the same log: the trimmed cycle goes, and the
    /// newest pages show the held entries alone from their top.
    fn holdUnreadCycle(self: *TranscriptRuntime) void {
        self.transcript_archive_unread_back = self.transcript_archive_request;
        if (self.transcript_archive_unread_back != 1) return;
        const held = self.archiveFor(1) orelse return;
        if (held.trimmed == 0) return;
        debug_trace.logf("full_transcript_cache", "archive_dropped back=1 reason=trimmed_unread", .{});
        self.discardTranscriptArchive();
        if (self.full_transcript_page_anchor == .entry_index) self.full_transcript_page_anchor = .{ .entry_index = 0 };
    }

    fn endTranscriptArchiveRequest(self: *TranscriptRuntime) void {
        self.transcript_archive_request = null;
        self.transcript_archive_boundary = null;
        self.transcript_archive_land_index = null;
        if (self.full_transcript_page_anchor == .archive) self.full_transcript_page_anchor = .{ .entry_index = 0 };
    }

    pub fn fullTranscriptOpenOrOpening(self: *const TranscriptRuntime) bool {
        return self.full_transcript.depth == .full or
            self.full_transcript_open_request != null or
            self.full_transcript_restore_open_pending;
    }

    pub fn discardTranscriptArchive(self: *TranscriptRuntime) void {
        if (self.transcript_archive) |*held| held.deinit();
        self.transcript_archive = null;
    }

    /// The cycle read from the log no longer matches this transcript: drops
    /// it, and makes a read already started stale.
    fn invalidateTranscriptArchive(self: *TranscriptRuntime, reason: []const u8) void {
        if (self.transcript_archive) |held| debug_trace.logf("full_transcript_cache", "archive_dropped back={d} reason={s}", .{ held.back, reason });
        self.discardTranscriptArchive();
        self.transcript_archive_unread_back = null;
        self.transcript_archive_generation +%= 1;
    }

    /// While Ctrl+O is closed, keeps only the cycle the newest pages join,
    /// trimmed to what the newest page shows, so the next open reads
    /// nothing from the log and memory holds at most one page of it.
    fn keepTranscriptArchiveForNewestPage(self: *TranscriptRuntime) void {
        const held = if (self.transcript_archive) |*value| value else return;
        if (held.back != 1 or !self.ctrlOJoinsPreviousCycle()) {
            debug_trace.logf("full_transcript_cache", "archive_dropped back={d} reason=not_joined", .{held.back});
            self.discardTranscriptArchive();
            return;
        }
        self.trimTranscriptArchiveToNewestPage() catch |err| {
            debug_trace.logf("full_transcript_cache", "archive_dropped back=1 reason=trim_failed err={s}", .{@errorName(err)});
            self.discardTranscriptArchive();
            // Reading it again would trim it the same way: until the cycle
            // changes, Ctrl+O reads it when it opens, as it did before.
            self.transcript_archive_prewarm_spent = self.transcript_archive_generation;
        };
    }

    /// Lets go of the joined cycle's oldest entries that the newest page
    /// cannot reach: a page holds `max_source_entries`, the held entries
    /// fill its end, and they only grow until the cycle goes stale.
    fn trimTranscriptArchiveToNewestPage(self: *TranscriptRuntime) !void {
        const held = &self.transcript_archive.?;
        const entries = held.runtime.notebook.entries.items;
        const keep = full_transcript_page.max_source_entries -| self.notebook.entries.items.len;
        if (entries.len <= keep) return;
        const drop_count = entries.len - keep;
        const first_kept: ?u32 = if (keep > 0) entries[drop_count].id() else null;
        const ids = try held.alloc.alloc(u32, drop_count);
        defer held.alloc.free(ids);
        for (entries[0..drop_count], ids) |entry, *id| id.* = entry.id();
        // The caller discards the archive when the trim fails, so the drop needs no copy.
        _ = try transcript_store.dropEntries(held.runtime, held.alloc, ids);
        // Indexes count the whole cycle, so what stays must be its newest
        // entries; a kept pin would leave a gap.
        const after = held.runtime.notebook.entries.items;
        if (after.len != keep) return error.TranscriptArchiveTrimKeptEntries;
        if (first_kept) |id| if (after[0].id() != id) return error.TranscriptArchiveTrimKeptEntries;
        if (after.len == 0) {
            held.runtime.notebook.entries.shrinkAndFree(held.alloc, 0);
            held.runtime.notebook.transcript.shrinkAndFree(held.alloc, 0);
            held.runtime.notebook.tool_details.shrinkAndFree(held.alloc, 0);
            held.runtime.notebook.command_output_blocks.shrinkAndFree(held.alloc, 0);
            held.runtime.notebook.folded_command_blocks.shrinkAndFree(held.alloc, 0);
        }
        held.trimmed += drop_count;
        debug_trace.logf("full_transcript_cache", "archive_trimmed back=1 dropped={d} kept={d} trimmed={d}", .{ drop_count, keep, held.trimmed });
    }

    /// Whether the newest page may read the cycle it joins while Ctrl+O is
    /// closed: between turns, once per cycle, so the next Ctrl+O opens
    /// without reading the log.
    fn transcriptArchivePrewarmAllowed(self: *const TranscriptRuntime) bool {
        if (self.transcript_archive_failed or self.transcript_archive_damaged) return false;
        if (self.transcript_archive_prewarm_spent == self.transcript_archive_generation) return false;
        const window = if (self.transcript_window) |*value| value else return false;
        return !window.state.turn_open;
    }

    /// The current session always keeps all held blocks, so no previous cycle
    /// waits to be dropped at turn end.
    pub fn transcriptWindowHoldsPreviousCycle(self: *const TranscriptRuntime) bool {
        _ = self;
        return false;
    }

    fn resetFullTranscriptPageNavigation(self: *TranscriptRuntime) void {
        self.full_transcript_page_anchor = .tail;
        self.keepTranscriptArchiveForNewestPage();
        self.transcript_archive_request = null;
        self.transcript_archive_boundary = null;
        self.transcript_archive_land_index = null;
        self.transcript_archive_failed = false;
        if (self.transcript_archive_unread_back != null) {
            // The page shown without the cycle that could not be read: the
            // next open builds its page again and reads the cycle once more.
            self.transcript_archive_unread_back = null;
            if (self.full_transcript_window_load.busy()) {
                self.full_transcript_installed_page_retired = self.full_transcript_installed_page != null;
            } else {
                self.discardInstalledFullTranscriptPage();
            }
        }
        self.full_transcript_prepared_page_visible = false;
        self.full_transcript_open_request = null;
        self.full_transcript_restore_open_pending = false;
        self.full_transcript_window_load.cancelActive();
        self.full_transcript_page_load.cancelActive();
    }

    pub fn fullTranscriptAnchorEntryId(self: *const TranscriptRuntime) ?u32 {
        return self.full_transcript.anchor_entry_id;
    }

    pub fn retargetFullTranscriptAnchor(self: *TranscriptRuntime, entry_id: u32) void {
        self.full_transcript = self.full_transcript.retarget_anchor(entry_id);
    }

    pub fn scrollFullTranscript(
        self: *TranscriptRuntime,
        direction: input_action.MouseWheel,
        unit: FullTranscriptScrollUnit,
    ) void {
        if (self.full_transcript_page_load.busy() and
            self.installedFullTranscriptPageProjection() == null)
        {
            debug_trace.logf(
                "full_transcript_cache",
                "scroll_ignored reason=page_loading direction={s} unit={s}",
                .{ @tagName(direction), @tagName(unit) },
            );
            return;
        }
        const rows = switch (unit) {
            .wheel => full_transcript_wheel_rows,
            .page => self.fullTranscriptPageRows(),
        };
        const before = self.full_transcript.scroll_rows;
        self.full_transcript = self.full_transcript.scroll(switch (direction) {
            .up => .up,
            .down => .down,
        }, rows);
        const local_visible_rows = @max(@as(u32, 1), self.fullTranscriptPageBottom());
        const local_total_rows = if (self.full_transcript_installed_page) |*page|
            self.installedPageMeasurement(page).total_rows
        else
            0;
        const local_max_offset = local_total_rows -| local_visible_rows;
        const adjacent_anchor: ?full_transcript_page.Anchor = switch (direction) {
            .up => if (before == 0 and self.full_transcript.scroll_rows == 0)
                if (self.full_transcript_installed_page) |*page|
                    self.olderPageAnchor(page.source.request.anchor, page.source.range)
                else
                    null
            else
                null,
            .down => if (before >= local_max_offset and
                self.full_transcript_installed_page != null)
                self.newerPageAnchor(
                    self.full_transcript_installed_page.?.source.request.anchor,
                    self.full_transcript_installed_page.?.source.range,
                )
            else
                null,
        };
        if (adjacent_anchor) |anchor| {
            self.moveToFullTranscriptPage(anchor, if (direction == .up) .last else .first);
        } else if (direction == .down and
            self.full_transcript_installed_page != null and
            self.full_transcript.scroll_rows >= local_max_offset)
        {
            self.full_transcript.scroll_rows = local_max_offset;
            self.full_transcript.follow_tail = true;
        }
        debug_trace.logf(
            "full_transcript_cache",
            "scroll depth={s} direction={s} unit={s} rows={d} before={d} after={d}",
            .{
                @tagName(self.full_transcript.depth),
                @tagName(direction),
                @tagName(unit),
                rows,
                before,
                self.full_transcript.scroll_rows,
            },
        );
    }

    pub const FullTranscriptScrollUnit = enum {
        wheel,
        page,
    };

    const full_transcript_wheel_rows: u32 = 3;

    fn fullTranscriptPageRows(self: *const TranscriptRuntime) u32 {
        const first_row = if (self.owned_top_row == 0) 1 else self.owned_top_row;
        const bottom = self.fullTranscriptPageBottom();
        if (bottom >= first_row) {
            return @max(@as(u32, 1), @as(u32, bottom - first_row + 1));
        }
        return 1;
    }

    /// The last row Ctrl+O's page fills: above its one-row key footer and
    /// the blank row over it, whatever the composer would take.
    pub fn fullTranscriptPageBottom(self: *const TranscriptRuntime) u16 {
        const footer_layout = render_engine.footer_layout;
        return self.layout.rows -| (footer_layout.transcript_viewer_rows + footer_layout.transcript_viewer_gap_rows);
    }

    pub fn initViewport(self: *TranscriptRuntime, metrics: *Metrics, requested_start_row: u16) !void {
        return transcript_viewport_runtime.initViewport(self, metrics, requested_start_row);
    }

    pub fn initViewportWithReservedRows(self: *TranscriptRuntime, metrics: *Metrics, requested_start_row: u16, min_body_rows: u16) !void {
        if (self.history_slice_bytes == null) {
            self.history_slice_bytes = historySliceBytesFromValue(io_mod.getenv(history_slice_bytes_env));
        }
        // A viewport that starts on this terminal has written none of the flow.
        self.flow_unwritten = true;
        return transcript_viewport_runtime.initViewportWithReservedRows(self, metrics, requested_start_row, min_body_rows);
    }

    /// Starts the viewport at `start_row` as a committed view of no rows, so
    /// the next frame writes the flow from there top down, as each frame of
    /// a growing transcript appends it. A viewport that starts with no
    /// committed view paints its last rows first and owes the rows above
    /// them (`flow_unwritten`), and a busy terminal can then take a row of
    /// that first paint into scrollback before the rows it owes. For fx
    /// ask's restarts at the screen's top (FXC-3850).
    pub fn startEmptyCommittedView(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, start_row: u16) !void {
        try self.initViewport(metrics, start_row);
        self.flow_unwritten = false;
        self.transcript_commit_state.deinit(alloc);
        const empty_view_layout_id: u64 = 0;
        self.committed_frame_layout = .{
            .layout_id = empty_view_layout_id,
            .owned_top = start_row,
            .terminal_rows = self.layout.rows,
            .terminal_cols = self.layout.cols,
        };
        self.transcript_commit_state = .{ .stable = .{
            .selection = .{ .top_row = start_row, .bottom_row = start_row, .start_line = 0, .partial_skip_rows = 0, .line_count = 0 },
            .visual_offset = 0,
            .history_visual_offset = 0,
            .total_visual_rows = 0,
            .flow = &.{},
            .cursor_row = start_row,
            .cursor_col = 1,
            .occupied_last_row = 0,
            .occupied_last_row_blank = true,
            .layout_id = empty_view_layout_id,
            .normal_buffer_recovery_pending = false,
            .history_catchup_pending = false,
        } };
        self.has_committed_frame = true;
    }

    pub fn requestTerminalReset(self: *TranscriptRuntime, metrics: *Metrics) !void {
        const before = self.transcriptCommitDiagnostic();
        diagnostics.recordRenderEvent(
            .reset,
            "state={s} view={d} history={d} terminal={d}x{d} owned_top={d} cursor={d},{d}",
            .{ @tagName(before.state), before.visual_offset, before.history_visual_offset, self.layout.cols, self.layout.rows, self.owned_top_row, self.cursor_row, self.cursor_col },
        );
        self.forgetScreenPaintCut(.terminal_reset);
        self.terminal_reset_pending = true;
        try self.anchorViewportForReset(metrics);
    }

    /// The viewport a reset paints from, at the current layout.
    fn anchorViewportForReset(self: *TranscriptRuntime, metrics: *Metrics) !void {
        const min_body_rows = self.min_visible_viewport_rows;
        self.reflow_clear_guard_rows = 0;
        self.resize_history_row_delta = null;
        self.viewport_clear_pending = false;
        // Job-control resume (and other full resets) reanchor at row 1. Drop
        // pending clears recorded against the pre-reset footer geometry —
        // e.g. eraseCurrentFrame at owned_top mid-scrollback — or the first
        // post-reset plan validates them against the new compact bands and
        // aborts with InvalidInvalidationRange.
        self.render_requests.clearPendingInvalidations();
        self.footer_viewport.has_frame = false;
        self.footer_viewport.clearExternalInvalidation();
        // A reset replays the whole flow itself, so it does not start the
        // viewport afresh (`flow_unwritten`).
        try transcript_viewport_runtime.initViewportWithReservedRows(self, metrics, 1, min_body_rows);
    }

    fn footerCloseStrandsTranscript(
        self: *const TranscriptRuntime,
        footer_shrank: bool,
        footer: render_engine.frame_layout.FooterMeasurement,
        footer_area: render_engine.frame_layout.FrameRect,
        selection: ?ViewportSelection,
        source_visual_rows: u32,
    ) bool {
        const shown = selection orelse return false;
        const rows_above_viewport = shown.start_line > 0 or shown.partial_skip_rows > 0;
        const rows_above_footer = @as(u32, self.layout.rows) -| @as(u32, footer_area.height());
        const plain_composer = footer.picker_rows == 0 and footer.banner_rows == 0;
        return footer_shrank and
            plain_composer and
            self.has_committed_frame and
            self.committed_frame_layout.terminal_cols == self.layout.cols and
            self.resize_history_row_delta == null and
            self.pending_resize_observation == null and
            footer_area.bottom < self.layout.rows and
            rows_above_viewport and
            source_visual_rows >= rows_above_footer;
    }

    fn footerShrank(self: *const TranscriptRuntime, footer_area: render_engine.frame_layout.FrameRect) bool {
        return footer_area.height() < self.committed_frame_layout.footer_area.height();
    }

    fn footerCloseResetDecision(
        self: *TranscriptRuntime,
        footer: render_engine.frame_layout.FooterMeasurement,
        footer_area: render_engine.frame_layout.FrameRect,
        footer_surface_opening: bool,
        selection: ?ViewportSelection,
        source_visual_rows: u32,
    ) bool {
        const footer_settled = footer.picker_rows > 0 or footer.banner_rows > 0 or footer_area.bottom >= self.layout.rows;
        if (footer_settled) self.footer_close_reset_owed = false;
        const shrink_due = self.footerShrank(footer_area) or self.footer_close_reset_owed;
        if (!self.footerCloseStrandsTranscript(shrink_due, footer, footer_area, selection, source_visual_rows)) return false;
        if (footer_surface_opening) {
            self.footer_close_reset_owed = true;
            return false;
        }
        self.footer_close_reset_owed = false;
        return true;
    }

    pub fn solveFrameWithFooterCloseReset(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        comptime Context: type,
        ctx: *Context,
        input: render_engine.frame_layout.SolveInput,
        prepare_candidate: *const fn (*Context, render_engine.frame_layout.FrameLayout) anyerror!render_engine.frame_fixed_point.CandidatePreparation,
        resolve_candidate: *const fn (*Context, render_engine.frame_layout.FrameLayout, render_engine.frame_scroll_plan.FrameScrollPlan) anyerror!render_engine.frame_fixed_point.CandidateResolution,
        footer_surface_opening: bool,
        prepared: *const ?transcript_painter.PreparedTranscriptSurfacePaint,
    ) !render_engine.frame_fixed_point.FramePlan {
        const plan = try render_engine.frame_fixed_point.solve(Context, ctx, input, prepare_candidate, resolve_candidate);
        const selection = if (prepared.*) |*paint| paint.selection else null;
        const source_rows = if (prepared.*) |*paint| paint.sourceTotalVisualRows() else 0;
        if (!self.footerCloseResetDecision(input.footer, plan.layout.footer_area, footer_surface_opening, selection, source_rows)) return plan;
        debug_trace.logf("scroll", "footer_close_reset footer_bottom={d} terminal_rows={d} source_visual_rows={d} committed_footer_rows={d} footer_picker_rows={d} footer_banner_rows={d} footer_surface_opening={any}", .{ plan.layout.footer_area.bottom, self.layout.rows, source_rows, self.committed_frame_layout.footer_area.height(), input.footer.picker_rows, input.footer.banner_rows, footer_surface_opening });
        // Pinned by resize_tests.zig "a footer surface closed after transcript growth leaves the composer on the bottom row".
        const reasons_before_reset = self.render_requests.pendingReasons();
        try self.requestTerminalReset(metrics);
        // This frame paints the reset from the viewport it just anchored, so
        // the work that anchor asked for is this frame's. Left pending, its
        // invalidation would refuse the next frame's append (FXC-4207), and
        // its reasons would draw one more frame that changes nothing
        // (resize_tests.zig "a frame that paints a footer-close reset leaves
        // no work for the next frame").
        self.render_requests.consumeResetWork(reasons_before_reset);
        var reset_input = input;
        reset_input.owned_top = self.owned_top_row;
        return render_engine.frame_fixed_point.solve(Context, ctx, reset_input, prepare_candidate, resolve_candidate);
    }

    test "a footer close strands the transcript only when every condition holds" {
        const above: ViewportSelection = .{
            .top_row = 1,
            .bottom_row = 8,
            .start_line = 16,
            .partial_skip_rows = 0,
            .line_count = 8,
        };
        const footer: render_engine.frame_layout.FrameRect = .{ .top = 9, .bottom = 11 };
        const bottom_footer: render_engine.frame_layout.FrameRect = .{ .top = 18, .bottom = 20 };
        const fills_gap: u32 = 24;
        const plain: render_engine.frame_layout.FooterMeasurement = .{ .natural_rows = 3, .min_rows = 1, .max_rows = 3 };
        const picker: render_engine.frame_layout.FooterMeasurement = .{ .natural_rows = 12, .min_rows = 1, .max_rows = 12, .picker_rows = 8 };
        const notice: render_engine.frame_layout.FooterMeasurement = .{ .natural_rows = 4, .min_rows = 1, .max_rows = 4, .banner_rows = 1 };
        var shell = TranscriptRuntime{
            .layout = .{
                .rows = 20,
                .cols = 100,
                .content_bottom = 16,
                .divider_top_row = 17,
                .input_row = 18,
                .divider_bottom_row = 19,
                .hint_row = 20,
            },
            .has_committed_frame = true,
            .committed_frame_layout = .{ .terminal_cols = 100 },
        };
        try std.testing.expect(shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));

        try std.testing.expect(!shell.footerCloseStrandsTranscript(false, plain, footer, above, fills_gap));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, null, fills_gap));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, bottom_footer, above, fills_gap));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, picker, footer, above, fills_gap));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, notice, footer, above, fills_gap));
        var at_top = above;
        at_top.start_line = 0;
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, at_top, fills_gap));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, 10));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, 16));
        try std.testing.expect(shell.footerCloseStrandsTranscript(true, plain, footer, above, 17));

        shell.has_committed_frame = false;
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));
        shell.has_committed_frame = true;

        shell.committed_frame_layout.terminal_cols = 80;
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));
        shell.committed_frame_layout.terminal_cols = 100;

        shell.resize_history_row_delta = 3;
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));
        shell.resize_history_row_delta = null;

        shell.pending_resize_observation = .{
            .layout = shell.layout,
            .apply_after_ms = 0,
            .expected_row = null,
            .result = .unavailable,
            .phase = .live,
        };
        try std.testing.expect(!shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));
        shell.pending_resize_observation = null;

        const grown: render_engine.frame_layout.FrameRect = .{ .top = 7, .bottom = 11 };
        shell.committed_frame_layout.footer_area = footer;
        try std.testing.expect(!shell.footerShrank(grown));
        try std.testing.expect(!shell.footerCloseStrandsTranscript(shell.footerShrank(grown), plain, grown, above, fills_gap));
        shell.committed_frame_layout.footer_area = grown;
        try std.testing.expect(shell.footerShrank(footer));

        try std.testing.expect(shell.footerCloseStrandsTranscript(true, plain, footer, above, fills_gap));

        shell.committed_frame_layout.footer_area = .{ .top = 9, .bottom = 20 };
        try std.testing.expect(!shell.footerCloseResetDecision(plain, footer, true, above, fills_gap));
        try std.testing.expect(shell.footer_close_reset_owed);
        shell.committed_frame_layout.footer_area = footer;
        try std.testing.expect(shell.footerCloseResetDecision(plain, footer, false, above, fills_gap));
        try std.testing.expect(!shell.footer_close_reset_owed);
        shell.footer_close_reset_owed = true;
        try std.testing.expect(!shell.footerCloseResetDecision(picker, footer, false, above, fills_gap));
        try std.testing.expect(!shell.footer_close_reset_owed);

        shell.footer_close_reset_owed = true;
        try std.testing.expect(shell.footerCloseResetDecision(plain, footer, false, above, fills_gap));
        try std.testing.expect(!shell.footer_close_reset_owed);

        shell.footer_close_reset_owed = true;
        try std.testing.expect(!shell.footerCloseResetDecision(notice, footer, false, above, fills_gap));
        try std.testing.expect(!shell.footer_close_reset_owed);

        shell.footer_close_reset_owed = true;
        try std.testing.expect(!shell.footerCloseResetDecision(plain, bottom_footer, false, above, fills_gap));
        try std.testing.expect(!shell.footer_close_reset_owed);
    }

    pub fn requestTerminalResetAfterResize(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        history_row_delta: ?i32,
    ) !void {
        try self.requestTerminalReset(metrics);
        self.resize_history_row_delta = history_row_delta;
    }

    /// Moves the reset a settled resize queued, which has not committed
    /// yet, to the current layout and `history_row_delta`. It stays the one
    /// reset that resize requested, so it commits once (FXC-3360). The resize
    /// signal that led here already dropped any kept paint
    /// (`resize_runtime.admitResizeSignal`).
    pub fn rebaseTerminalResetAfterResize(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        history_row_delta: ?i32,
    ) !void {
        std.debug.assert(self.terminal_reset_pending);
        try self.anchorViewportForReset(metrics);
        self.resize_history_row_delta = history_row_delta;
    }

    pub fn reserveVisibleViewportRows(self: *TranscriptRuntime, min_body_rows: u16) void {
        return transcript_viewport_runtime.reserveVisibleViewportRows(self, min_body_rows);
    }

    pub fn reanchorTop(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics) !void {
        return transcript_viewport_runtime.reanchorTop(self, alloc, metrics);
    }

    pub fn footerTopRowForExtra(self: TranscriptRuntime, extra: u16) u16 {
        return transcript_viewport_runtime.footerTopRowForExtra(self, extra);
    }

    pub fn forgetShimmer(self: *TranscriptRuntime) void {
        self.shimmer_active = false;
        self.shimmer_is_overlay = false;
    }

    pub fn transcriptCommitDiagnostic(self: *const TranscriptRuntime) TranscriptCommitDiagnostic {
        return switch (self.transcript_commit_state) {
            .invalid => .{ .state = .invalid },
            .stable => |anchor| .{
                .state = .stable,
                .stable_start_line = anchor.selection.start_line,
                .visual_offset = anchor.visual_offset,
                .history_visual_offset = anchor.history_visual_offset,
                .total_visual_rows = anchor.total_visual_rows,
                .source_bytes = anchor.flow.len,
                .layout_id = anchor.layout_id,
            },
            .recovering => |receipt| .{
                .state = .recovering,
                .visual_offset = receipt.accepted_visual_offset,
                .history_visual_offset = receipt.accepted_history_visual_offset,
                .total_visual_rows = receipt.attempt_total_visual_rows,
                .source_bytes = receipt.flow.len,
                .remaining_inline_rows = @as(u32, receipt.remaining_resize_reflow_rows) +
                    receipt.remaining_semantic_rows,
                .remaining_unplanned_scroll_rows = receipt.remaining_unplanned_scroll_rows,
            },
        };
    }

    pub fn normalBufferRecoveryPending(self: *const TranscriptRuntime) bool {
        return switch (self.transcript_commit_state) {
            .invalid => false,
            .stable => |anchor| anchor.normal_buffer_recovery_pending,
            .recovering => |receipt| receipt.normal_buffer_recovery_pending,
        };
    }

    pub fn historyCatchupPending(self: *const TranscriptRuntime) bool {
        return switch (self.transcript_commit_state) {
            .invalid => false,
            .stable => |anchor| anchor.history_catchup_pending,
            .recovering => |receipt| recoveryOwesRows(
                receipt,
                receipt.accepted_history_visual_offset,
                receipt.accepted_visual_offset,
            ),
        };
    }

    pub fn stableTranscriptProjectionForFlow(
        self: *const TranscriptRuntime,
        rendered_flow: []const u8,
    ) ?StableTranscriptProjection {
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .invalid, .recovering => return null,
        };
        // A split view is not the flow's rows in order, so its commit makes
        // no anchor (`consumeTranscriptTransition`, FXC-4206): readers of a
        // stable anchor's selection rely on it.
        if (@import("builtin").optimize == .debug) std.debug.assert(!anchor.selection.split_active);
        if (!std.mem.startsWith(u8, rendered_flow, anchor.flow)) return null;
        return .{
            .selection = anchor.selection,
            .visual_offset = committedProjectionVisualOffset(anchor),
            .history_visual_offset = anchor.history_visual_offset,
            .total_visual_rows = anchor.total_visual_rows,
            .flow_unchanged = rendered_flow.len == anchor.flow.len,
            .cursor_row = anchor.cursor_row,
            .cursor_col = anchor.cursor_col,
            .occupied_last_row = anchor.occupied_last_row,
            .occupied_last_row_blank = anchor.occupied_last_row_blank,
            .layout_id = anchor.layout_id,
            .measured_history_origin = anchor.measured_history_origin,
        };
    }

    pub fn measuredResizeProjectionForFlow(
        self: *const TranscriptRuntime,
        rendered_flow: []const u8,
    ) ?MeasuredResizeProjection {
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => if (self.stableTranscriptProjectionForFlow(rendered_flow) != null)
                .stable
            else
                null,
            .recovering => |receipt| blk: {
                if (receipt.attempt_cols == 0 or
                    !std.mem.startsWith(u8, rendered_flow, receipt.flow))
                {
                    break :blk null;
                }
                break :blk .{ .recovering = .{
                    .accepted_visual_offset = receipt.accepted_visual_offset,
                    .source_cols = receipt.attempt_cols,
                } };
            },
        };
    }

    pub fn measuredHistoryOriginForFlow(
        self: *const TranscriptRuntime,
        rendered_flow: []const u8,
    ) ?transcript_painter.MeasuredHistoryOriginProjection {
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => |anchor| blk: {
                if (!std.mem.startsWith(u8, rendered_flow, anchor.flow)) {
                    break :blk null;
                }
                const origin = anchor.measured_history_origin orelse
                    break :blk null;
                break :blk .{
                    .origin = origin,
                    .current_cols = self.committed_frame_layout.terminal_cols,
                };
            },
            .recovering => |receipt| blk: {
                if (!std.mem.startsWith(u8, rendered_flow, receipt.flow)) {
                    break :blk null;
                }
                const origin = receipt.measured_history_origin orelse
                    break :blk null;
                break :blk .{
                    .origin = origin,
                    .current_cols = receipt.attempt_cols,
                };
            },
        };
    }

    pub fn invalidateTranscriptAnchor(self: *TranscriptRuntime, reason: []const u8) void {
        if (self.committedRetentionIdentity()) |identity| {
            if (identity.publication_entries.len > 0 or (self.fullTranscriptActive() and identity.lines.len > 0)) {
                switch (self.transcript_commit_state) {
                    .stable => |*anchor| {
                        // Rows owed behind the live view are on no screen,
                        // and the history replay writes them from the
                        // current flow, so only the live view repaints; a
                        // recovery would paint old history over it once the
                        // full transcript closes (`tests/tla/flow_ledger/FlowLedger.tla`
                        // LiveShown).
                        if (!historyOwedBehindView(anchor.*)) anchor.normal_buffer_recovery_pending = true;
                        anchor.history_catchup_pending = true;
                    },
                    .recovering => |*receipt| {
                        receipt.projection_rebase_pending = true;
                        receipt.materialized_flow_len = null;
                        receipt.materialized_flow_at_visual_row = false;
                    },
                    .invalid => unreachable,
                }
                self.publication_projection_invalid = true;
                debug_trace.logf("scroll", "transcript_publication_invalidation_deferred reason={s}", .{reason});
                self.markTranscriptDirty();
                return;
            }
        }
        self.resetTranscriptAnchor(reason);
    }

    pub fn resetTranscriptAnchor(self: *TranscriptRuntime, reason: []const u8) void {
        self.publication_projection_invalid = false;
        const diagnostic = self.transcriptCommitDiagnostic();
        if (diagnostic.state != .invalid) {
            diagnostics.recordRenderEvent(
                .source_invalidated,
                "reason={s} state={s} view={d} history={d} rows={d} source_bytes={d} recovery={} catchup={}",
                .{ reason, @tagName(diagnostic.state), diagnostic.visual_offset, diagnostic.history_visual_offset, diagnostic.total_visual_rows, diagnostic.source_bytes, self.normalBufferRecoveryPending(), self.historyCatchupPending() },
            );
            debug_trace.logf(
                "scroll",
                "transcript_anchor_invalidate state={s} stable_start={d} visual_offset={d} reason={s}",
                .{
                    @tagName(diagnostic.state),
                    diagnostic.stable_start_line orelse 0,
                    diagnostic.visual_offset,
                    reason,
                },
            );
        }
        const alloc = self.shadow_vt_alloc orelse self.detached_commit_alloc orelse {
            std.debug.assert(self.transcript_commit_state == .invalid);
            return;
        };
        self.dropResetKeptFlow(alloc);
        switch (self.transcript_commit_state) {
            .stable => |*anchor| if (!anchor.flow_boundaries.isEmpty()) {
                self.reset_kept_flow = .{ .flow = anchor.flow, .flow_owner = anchor.flow_owner, .boundaries = anchor.flow_boundaries };
                anchor.flow = &.{};
                anchor.flow_owner = .owned;
                anchor.flow_boundaries = .{};
            },
            .invalid, .recovering => {},
        }
        self.transcript_commit_state.deinit(alloc);
    }

    fn dropResetKeptFlow(self: *TranscriptRuntime, alloc: Allocator) void {
        if (self.reset_kept_flow) |*set_aside| set_aside.deinit(alloc);
        self.reset_kept_flow = null;
    }

    pub fn committedRetentionIdentity(self: *const TranscriptRuntime) ?source_preparation.RetentionIdentity {
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => |anchor| anchor.retention_identity,
            .recovering => |receipt| receipt.retention_identity,
        };
    }

    pub fn prepareCommittedRetentionSource(self: *const TranscriptRuntime, alloc: Allocator) !?TranscriptPreparationSource {
        return self.prepareCommittedRetentionSourceInterruptible(alloc, null);
    }

    pub fn prepareCommittedRetentionSourceInterruptible(self: *const TranscriptRuntime, alloc: Allocator, checkpoint: ?*build_checkpoint.BuildCheckpoint) !?TranscriptPreparationSource {
        try build_checkpoint.poll(checkpoint);
        const cols = self.retentionSourceCols() orelse return null;
        const flow = switch (self.transcript_commit_state) {
            .invalid => return null,
            .stable => |anchor| anchor.flow,
            .recovering => |receipt| receipt.flow,
        };
        const identity = self.committedRetentionIdentity().?;
        var source = try source_preparation.prepareIndexedFullTranscriptWindowSourceInterruptible(alloc, try alloc.dupe(u8, flow), cols, checkpoint);
        errdefer source.deinit(alloc);
        source.line_provenance = try alloc.dupe(transcript_blocks.LineProvenance, identity.lines);
        source.publication_entries = try alloc.dupe(u32, identity.publication_entries);
        return source;
    }

    pub fn retentionSourceCols(self: *const TranscriptRuntime) ?u16 {
        const cols = switch (self.transcript_commit_state) {
            .invalid => return null,
            .stable => if (self.fullTranscriptActive() and self.full_transcript_open_cols > 0) self.full_transcript_open_cols else self.committed_frame_layout.terminal_cols,
            .recovering => |receipt| receipt.attempt_cols,
        };
        return if (cols == 0) null else cols;
    }

    fn retainedHistoryOffset(mapping: source_preparation.RetentionRebase, identity: source_preparation.RetentionIdentity, history: u32) u32 {
        var result = mapping.visual(history);
        if (identity.publication_entries.len == 0) return result;
        var owner: ?u32 = null;
        for (mapping.before.line_provenance, 0..) |line, index| {
            owner = source_preparation.publication_owner(owner, line);
            if (mapping.before.transcript_visual_row_offsets[index + 1] <= history) continue;
            if (owner) |id| {
                if (std.mem.findScalar(u32, identity.publication_entries, id) != null) result = @min(result, mapping.visual(@max(history, mapping.before.transcript_visual_row_offsets[index])));
            }
        }
        return result;
    }

    /// Rebase source-relative state before publishing a retention mutation.
    /// Allocation completes before any live boundary or owned flow is changed.
    pub fn rebaseRetainedTranscript(
        self: *TranscriptRuntime,
        alloc: Allocator,
        mapping: source_preparation.RetentionRebase,
        retained_identity: source_preparation.RetentionIdentity,
    ) !void {
        const flow = switch (self.transcript_commit_state) {
            .invalid => return,
            .stable => |anchor| anchor.flow,
            .recovering => |receipt| receipt.flow,
        };
        var identity = try retained_identity.clone(alloc);
        errdefer identity.deinit(alloc);
        const retained_flow = try alloc.dupe(u8, mapping.retained.bytes[0..mapping.byte(flow.len)]);
        const diagnostic = self.transcriptCommitDiagnostic();
        switch (self.transcript_commit_state) {
            .invalid => unreachable,
            .stable => |*anchor| {
                const old_start = mapping.before.byteAtVisualOffset(anchor.history_visual_offset);
                const mapped_history = retainedHistoryOffset(mapping, retained_identity, anchor.history_visual_offset);
                const new_start = mapping.retained.byteAtVisualOffset(mapped_history);
                const rewrote_after_history = !std.mem.eql(u8, mapping.before.bytes[old_start..], mapping.retained.bytes[new_start..]);
                // Rows owed behind the live view are written by the history
                // replay from the retained flow, so a change there or in the
                // live view needs no recovery from the history offset.
                if (rewrote_after_history and !historyOwedBehindView(anchor.*)) {
                    anchor.normal_buffer_recovery_pending = true;
                }
                keepFlowBoundariesHeld(alloc, &anchor.flow_boundaries, anchor.flow, retained_flow);
                anchor.flow_owner.free(alloc, anchor.flow);
                anchor.flow = retained_flow;
                anchor.flow_owner = .owned;
                anchor.retention_identity.deinit(alloc);
                anchor.retention_identity = identity;
                anchor.visual_offset = mapping.visual(anchor.visual_offset);
                anchor.history_visual_offset = mapped_history;
                anchor.total_visual_rows = mapping.visual(anchor.total_visual_rows);
                anchor.selection = rebaseRetentionSelection(anchor.selection, mapping);
                anchor.measured_history_origin = rebaseRetentionHistoryOrigin(anchor.measured_history_origin, mapping);
            },
            .recovering => |*receipt| {
                if (receipt.materialized_flow_len) |end| {
                    const old_start = mapping.before.byteAtVisualOffset(receipt.materialized_visual_offset);
                    const new_start = mapping.retained.byteAtVisualOffset(mapping.visual(receipt.materialized_visual_offset));
                    const new_end = mapping.byte(end);
                    if (old_start > end or new_start > new_end or !std.mem.eql(u8, mapping.before.bytes[old_start..end], mapping.retained.bytes[new_start..new_end])) {
                        debug_trace.logf("scroll", "retention invalidated materialized endpoint after projection change", .{});
                        receipt.materialized_flow_len = null;
                    }
                }
                keepFlowBoundariesHeld(alloc, &receipt.flow_boundaries, receipt.flow, retained_flow);
                receipt.flow_owner.free(alloc, receipt.flow);
                receipt.flow = retained_flow;
                receipt.flow_owner = .owned;
                receipt.retention_identity.deinit(alloc);
                receipt.retention_identity = identity;
                rebaseReceiptRows(receipt, mapping, retained_identity);
            },
        }
        if (self.last_viewport_selection) |*selection| {
            selection.* = rebaseRetentionSelection(selection.*, mapping);
            self.last_visible_transcript_partial_skip_rows = selection.partial_skip_rows;
            self.last_visible_transcript_split_prefix_lines = selection.split_prefix_lines;
        }
        self.last_visible_transcript_start_line = mapping.line(self.last_visible_transcript_start_line);
        if (self.last_visible_transcript_split_active) self.last_visible_transcript_split_suffix_start_line = mapping.line(self.last_visible_transcript_split_suffix_start_line);
        debug_trace.logf("scroll", "transcript_retention_rebase state={s} history={d}->{d} view={d}->{d}", .{
            @tagName(diagnostic.state), diagnostic.history_visual_offset,         mapping.visual(diagnostic.history_visual_offset),
            diagnostic.visual_offset,   mapping.visual(diagnostic.visual_offset),
        });
    }

    fn rebaseRetentionSelection(value: ViewportSelection, mapping: source_preparation.RetentionRebase) ViewportSelection {
        var selection = value;
        selection.start_line = mapping.line(value.start_line);
        selection.line_count = mapping.line(value.start_line +| value.line_count) -| selection.start_line;
        if (value.split_active) {
            selection.split_prefix_lines = mapping.line(value.split_prefix_lines);
            selection.split_suffix_start_line = mapping.line(value.split_suffix_start_line);
        }
        const old_offsets = mapping.before.transcript_visual_row_offsets;
        const new_offsets = mapping.retained.transcript_visual_row_offsets;
        selection.partial_skip_rows = if (value.start_line < old_offsets.len and selection.start_line < new_offsets.len)
            @intCast(mapping.visual(old_offsets[value.start_line] +| value.partial_skip_rows) -| new_offsets[selection.start_line])
        else
            0;
        return selection;
    }

    fn rebaseRetentionHistoryOrigin(
        value: ?transcript_painter.MeasuredHistoryOrigin,
        mapping: source_preparation.RetentionRebase,
    ) ?transcript_painter.MeasuredHistoryOrigin {
        var origin = value orelse return null;
        if (origin.source_cols != mapping.before.cols) {
            debug_trace.logf("scroll", "retention dropped measured history origin source_cols={d} retained_cols={d}", .{ origin.source_cols, mapping.before.cols });
            return null;
        }
        origin.source_visual_offset = mapping.visual(origin.source_visual_offset);
        if (origin.endpoint) |*endpoint| {
            endpoint.span_start_flow_offset = mapping.byte(endpoint.span_start_flow_offset);
            endpoint.flow_offset = mapping.byte(endpoint.flow_offset);
        }
        return origin;
    }

    pub fn reconcileTranscriptCommitSource(
        self: *TranscriptRuntime,
        rendered_flow: []const u8,
        force_rebase: bool,
        reason: []const u8,
    ) void {
        self.reconcileTranscriptCommitSourceWithRewriteMode(
            rendered_flow,
            force_rebase,
            reason,
            .strict,
        );
    }

    pub fn reconcileTranscriptCommitSourceWithRewriteMode(
        self: *TranscriptRuntime,
        rendered_flow: []const u8,
        force_rebase: bool,
        reason: []const u8,
        mode: transcript_store.TranscriptSourceRewriteMode,
    ) void {
        if (!force_rebase and mode == .preserve_same_epoch) {
            if (self.committedRetentionIdentity()) |identity| {
                // Source preparation includes these already-published projections
                // until a receipt releases them; the recorded store does not.
                if (identity.publication_entries.len > 0) return;
            }
        }
        switch (self.transcript_commit_state) {
            .invalid => {},
            .stable => |*anchor| {
                const source_compatible = std.mem.startsWith(u8, rendered_flow, anchor.flow);
                if (force_rebase or !source_compatible) {
                    if (!force_rebase and mode == .preserve_same_epoch) {
                        if (self.structuredRewritePreserveBlocker(anchor.*, rendered_flow)) |blocker| {
                            debug_trace.logf(
                                "scroll",
                                "transcript_anchor_structured_rewrite_fallback blocker={s} reason={s}",
                                .{ blocker, reason },
                            );
                        } else {
                            debug_trace.logf(
                                "scroll",
                                "transcript_anchor_structured_rewrite_preserve stable_start={d} visual_offset={d} reason={s}",
                                .{
                                    anchor.selection.start_line,
                                    anchor.visual_offset,
                                    reason,
                                },
                            );
                            diagnostics.recordRenderEvent(
                                .source_rewrite,
                                "action=preserve reason={s} old_bytes={d} new_bytes={d} view={d} history={d} rows={d} start={d} layout={x} recovery={}->true catchup={}",
                                .{ reason, anchor.flow.len, rendered_flow.len, anchor.visual_offset, anchor.history_visual_offset, anchor.total_visual_rows, anchor.selection.start_line, anchor.layout_id, anchor.normal_buffer_recovery_pending, anchor.history_catchup_pending },
                            );
                            // Rows owed behind the live view are on no
                            // screen, and the history replay writes them from
                            // the current flow, so the rewrite only repaints
                            // the live view (`tests/tla/flow_ledger/FlowLedger.tla`
                            // LiveShown).
                            if (!historyOwedBehindView(anchor.*)) {
                                anchor.normal_buffer_recovery_pending = true;
                            }
                            return;
                        }
                    }
                    if (force_rebase and historyOwedBehindView(anchor.*) and
                        self.keepOwedRowsThroughRewrite(anchor, rendered_flow, reason))
                    {
                        return;
                    }
                    self.invalidateTranscriptAnchor(reason);
                }
            },
            .recovering => |*receipt| {
                if (!force_rebase and
                    std.mem.startsWith(u8, rendered_flow, receipt.flow))
                {
                    return;
                }
                receipt.measured_history_origin = null;
                if (receipt.projection_rebase_pending and
                    !receipt.tracks_semantic_progress and
                    receipt.remaining_semantic_rows == 0 and
                    receipt.remaining_semantic_progress_rows == 0 and
                    !receipt.document_append_committed)
                {
                    return;
                }
                debug_trace.logf(
                    "scroll",
                    "transcript_recovery_source_rebase remaining_resize_reflow_rows={d} dropped_semantic_rows={d} append_committed={s} reason={s}",
                    .{
                        receipt.remaining_resize_reflow_rows,
                        receipt.remaining_semantic_rows,
                        if (receipt.document_append_committed) "true" else "false",
                        reason,
                    },
                );
                diagnostics.recordRenderEvent(
                    .source_rewrite,
                    "action=rebase_recovery reason={s} old_bytes={d} new_bytes={d} view={d} history={d} dropped_rows={d} append_committed={}",
                    .{ reason, receipt.flow.len, rendered_flow.len, receipt.accepted_visual_offset, receipt.accepted_history_visual_offset, receipt.remaining_semantic_rows, receipt.document_append_committed },
                );
                receipt.dropped_semantic_rows +|= receipt.remaining_semantic_rows;
                receipt.remaining_semantic_rows = 0;
                receipt.remaining_semantic_progress_rows = 0;
                receipt.projection_rebase_pending = true;
                receipt.tracks_semantic_progress = false;
                receipt.document_append_committed = false;
            },
        }
    }

    /// Keeps `anchor` and the rows it owes behind its view through a forced
    /// rewrite of an entry, as when Esc's "Cancelled" replaces "Cancelling…"
    /// during a resumed fill, and returns true; returns false when
    /// `owedRowsRewriteBlocker` refuses. A reset would count every row above
    /// the view as written.
    fn keepOwedRowsThroughRewrite(
        self: *const TranscriptRuntime,
        anchor: *CommittedTranscriptAnchor,
        rendered_flow: []const u8,
        reason: []const u8,
    ) bool {
        const owed_rows = anchor.visual_offset - anchor.history_visual_offset;
        if (self.owedRowsRewriteBlocker(anchor.*, rendered_flow)) |blocker| {
            debug_trace.logf(
                "scroll",
                "transcript_anchor_rewrite_cannot_keep_owed_rows owed_rows={d} history_visual_offset={d} blocker={s} reason={s}",
                .{ owed_rows, anchor.history_visual_offset, blocker, reason },
            );
            return false;
        }
        debug_trace.logf(
            "scroll",
            "transcript_anchor_live_rewrite_keeps_owed_rows stable_start={d} visual_offset={d} history_visual_offset={d} reason={s}",
            .{ anchor.selection.start_line, anchor.visual_offset, anchor.history_visual_offset, reason },
        );
        // The `/trace` report shows each outcome of a rewrite: a preserve and
        // a reset record theirs too.
        diagnostics.recordRenderEvent(
            .source_rewrite,
            "action=keep_owed reason={s} old_bytes={d} new_bytes={d} view={d} history={d} owed={d} start={d}",
            .{ reason, anchor.flow.len, rendered_flow.len, anchor.visual_offset, anchor.history_visual_offset, owed_rows, anchor.selection.start_line },
        );
        // The rewritten entry's rows on screen are no longer the flow's, even
        // when the new flow starts with the old one: the next frame's screen
        // proof sees that from the shadow, so no frame appends to them.
        return true;
    }

    /// Why a forced rewrite cannot keep the rows `anchor` owes behind its
    /// view, or null when it can. Written rows are final, so the rewrite
    /// changes only owed rows or the live view: the next frame repaints the
    /// view, also after the full transcript closes, and the history replay
    /// writes owed rows only once every byte before them is as the anchor
    /// committed (`compatibleCommittedHistoryReplayRange`;
    /// `tests/tla/flow_ledger/FlowLedger.tla` LiveReplace). A published
    /// projection refuses, so `invalidateTranscriptAnchor` defers the
    /// invalidation and restores the projection.
    fn owedRowsRewriteBlocker(
        self: *const TranscriptRuntime,
        anchor: CommittedTranscriptAnchor,
        rendered_flow: []const u8,
    ) ?[]const u8 {
        if (anchor.retention_identity.publication_entries.len > 0) return "publication";
        return self.structuredRewritePreserveBlocker(anchor, rendered_flow);
    }

    fn structuredRewritePreserveBlocker(
        self: *const TranscriptRuntime,
        anchor: CommittedTranscriptAnchor,
        rendered_flow: []const u8,
    ) ?[]const u8 {
        if (anchor.flow.len == 0) return "empty_anchor";
        if (rendered_flow.len == 0) return "empty_rendered_flow";
        if (self.resize_history_row_delta != null) return "resize_history_pending";
        if (self.layout.cols == 0 or self.layout.rows == 0) return "empty_runtime_layout";

        const committed = self.committed_frame_layout;
        if (anchor.layout_id != committed.layout_id) return "layout_epoch_mismatch";
        if (committed.terminal_cols == 0 or committed.terminal_rows == 0) {
            return "empty_committed_geometry";
        }
        if (committed.terminal_cols != self.layout.cols or
            committed.terminal_rows != self.layout.rows)
        {
            return "geometry_changed";
        }
        if (committed.transcript_area.isEmpty()) return "empty_transcript_area";
        if (anchor.visual_offset > anchor.total_visual_rows) return "invalid_visual_offset";
        if (anchor.history_visual_offset > anchor.total_visual_rows) {
            return "invalid_history_visual_offset";
        }

        return null;
    }

    fn materializedTranscriptProjection(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        source_visual_offset: u32,
        area: render_engine.frame_layout.FrameRect,
    ) ?MaterializedTranscriptProjection {
        const area_rows = if (area.isEmpty()) 0 else area.height();
        return switch (self.transcript_commit_state) {
            .invalid => null,
            .stable => |anchor| if (committedProjectionVisualOffset(anchor) != source_visual_offset)
                null
            else
                .{
                    .raw_flow_exact = self.stableViewShown(prepared, anchor),
                    .visual_rows = projectionVisualRowsInArea(
                        anchor.total_visual_rows,
                        committedProjectionVisualOffset(anchor),
                        area,
                    ),
                },
            .recovering => |receipt| if (receipt.materialized_visual_offset !=
                source_visual_offset)
                null
            else
                .{
                    .raw_flow_exact = receipt.materialized_flow_len != null or receipt.materialized_flow_at_visual_row,
                    .visual_rows = @min(
                        receipt.materialized_visual_rows,
                        area_rows,
                    ),
                },
        };
    }

    fn plannedTranscriptRows(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        source_visual_offset: u32,
        resize_reflow_rows: u16,
        semantic_rows: u32,
        semantic_progress_rows: u32,
    ) u16 {
        const planned = frameInlineScrollBudget(resize_reflow_rows, semantic_rows);
        if (semantic_rows == 0) return planned;

        const materialized = self.materializedTranscriptProjection(
            prepared,
            source_visual_offset,
            prepared.projectionArea(),
        );
        if (materialized) |projection| {
            if (!projection.raw_flow_exact) {
                return frameInlineScrollBudgetCapped(
                    resize_reflow_rows,
                    semantic_rows,
                    projection.visual_rows,
                );
            }
        }

        const accepted = acceptedTranscriptRowsForInlineRows(
            planned,
            resize_reflow_rows,
            semantic_rows,
            semantic_progress_rows,
        );
        if (accepted.semantic_progress_rows == 0) return planned;

        const accepts_all_semantic_rows =
            accepted.semantic_rows == semantic_rows and
            accepted.semantic_progress_rows == semantic_progress_rows;
        if (accepts_all_semantic_rows) return planned;
        const exactness =
            transcript_painter.preparedTranscriptStagedFlowEndExactness(
                prepared,
                self.layout.cols,
                prepared.projectionArea(),
                source_visual_offset + accepted.semantic_progress_rows,
            );
        if (exactness == null or exactness.?) return planned;

        const projection = materialized orelse return planned;
        return frameInlineScrollBudgetCapped(
            resize_reflow_rows,
            semantic_rows,
            projection.visual_rows,
        );
    }

    pub fn planTranscriptScroll(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    ) TranscriptScrollFacts {
        return self.planTranscriptScrollForFrame(prepared, false, false);
    }

    /// Selects the finality floor in flow bytes at or after
    /// `committed_history_visual_offset` from the prepared paint's
    /// activity-independent candidates plus the frame-fresh producer facts
    /// (lifecycle watermark, assistant-tail writability, replaceable tail).
    /// Null means the whole flow is final. Pure over its inputs, so repeated
    /// calls within one frame agree.
    fn finalityFloorBytesForHistory(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        committed_history_visual_offset: u32,
    ) ?usize {
        const min_non_tail_byte = flowOffsetForVisualRowsFloor(
            prepared,
            committed_history_visual_offset,
        );
        return self.notebook.transcript_release.finality_floor_at_or_after(
            prepared.finality_candidates,
            self.finalizedToolTurnWatermark(),
            if (prepared.replaceable_last_line) prepared.replaceable_start else null,
            min_non_tail_byte,
        );
    }

    fn flowOffsetForVisualRowsFloor(
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        visual_offset: u32,
    ) usize {
        if (visual_offset == 0) return 0;
        const lines = prepared.sourceVisibleLines();
        const visual_rows = prepared.sourceVisualRows();
        var rows: u32 = 0;
        for (lines, 0..) |line, index| {
            if (rows >= visual_offset) switch (line) {
                .transcript => |t| return t.ref.ref.start,
                .folded_line => {},
            };
            if (index < visual_rows.len) rows += visual_rows[index];
        }
        return prepared.bytes.len;
    }

    /// Visual rows contributed by the flow prefix [0..flow_offset). The
    /// prefix boundary always lands on an entry start, which is a hard-line
    /// start; a mid-line offset rounds down to its line, the safe direction.
    fn preparedVisualRowsForFlowOffset(
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        flow_offset: usize,
    ) u32 {
        if (flow_offset == 0) return 0;
        if (flow_offset >= prepared.bytes.len) return prepared.sourceTotalVisualRows();
        const lines = prepared.sourceVisibleLines();
        const visual_rows = prepared.sourceVisualRows();
        var rows: u32 = 0;
        for (lines, 0..) |line, index| {
            switch (line) {
                .transcript => |t| if (t.ref.ref.start >= flow_offset) return rows,
                .folded_line => {},
            }
            if (index < visual_rows.len) rows += visual_rows[index];
        }
        return rows;
    }

    /// The largest visual offset whose rows are all backed by final entries,
    /// clamped to the frame's target offset. Release permission never
    /// extends past this value.
    fn finalityReleasableOffset(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        committed_history_visual_offset: u32,
        target_offset: u32,
    ) u32 {
        const floor_bytes = self.finalityFloorBytesForHistory(
            prepared,
            committed_history_visual_offset,
        ) orelse return target_offset;
        const floor_rows = preparedVisualRowsForFlowOffset(prepared, floor_bytes);
        return @min(target_offset, floor_rows);
    }

    pub fn planTranscriptScrollForFrame(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        footer_reservation_changed: bool,
        replay_displaced_footer_history: bool,
    ) TranscriptScrollFacts {
        var facts = self.planTranscriptScrollForFrameUnfiltered(prepared, footer_reservation_changed, replay_displaced_footer_history);
        if (self.committedRetentionIdentity()) |identity| {
            const restore_projection = self.publication_projection_invalid or self.committed_frame_layout.terminal_cols != self.layout.cols or
                self.committed_frame_layout.terminal_rows != self.layout.rows or facts.recovery_rebase or facts.recovery_projection_deferred;
            if (identity.publication_entries.len > 0 and (restore_projection or facts.finality_hold) and !self.terminal_reset_pending) {
                facts.publication_hold = if (restore_projection) .restore else .finality;
                if (restore_projection) {
                    facts.semantic_rows = 0;
                    facts.semantic_progress_rows = 0;
                    facts.planned_rows = self.plannedTranscriptRows(prepared, facts.source_visual_offset, facts.resize_reflow_rows, 0, 0);
                }
            }
        }
        return facts;
    }

    fn planTranscriptScrollForFrameUnfiltered(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        footer_reservation_changed: bool,
        replay_displaced_footer_history: bool,
    ) TranscriptScrollFacts {
        const target_offset = prepared.sourceVisualOffset();
        const target_total_visual_rows = prepared.sourceTotalVisualRows();
        if (self.terminal_reset_pending) {
            debug_trace.logf(
                "scroll",
                "transcript_transition_plan source_state=reset target_visual_offset={d} target_total_visual_rows={d} planned_rows=0",
                .{ target_offset, target_total_visual_rows },
            );
            // A reset replays every row, so it owes none behind the view and
            // defers no projection.
            return .{
                .target_visual_offset = target_offset,
                .recovery_rebase = true,
                .recovery_tracks_semantic_progress = false,
                .recovery_projection_deferred = false,
                .history_behind_live_view = false,
                .finality_hold = false,
                .publication_hold = .none,
                .resize_reflow_rows = 0,
                .semantic_rows = 0,
                .semantic_progress_rows = 0,
                .planned_rows = 0,
            };
        }
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .recovering => |receipt| {
                const source_equal = std.mem.eql(u8, prepared.bytes, receipt.flow);
                const source_prefix_growth = prepared.bytes.len > receipt.flow.len and
                    std.mem.startsWith(u8, prepared.bytes, receipt.flow);
                const source_compatible = source_equal or source_prefix_growth;
                const source_visual_compatible = if (source_equal)
                    target_total_visual_rows == receipt.attempt_total_visual_rows
                else if (source_prefix_growth)
                    target_total_visual_rows >= receipt.attempt_total_visual_rows
                else
                    false;
                const resize_history_compatible = self.resize_history_row_delta == null or
                    (!receipt.attempt_resize_history_committed and
                        self.resize_history_row_delta == receipt.attempt_resize_history_row_delta);
                const recovery_progress_compatible = source_compatible and
                    source_visual_compatible and
                    receipt.attempt_cols == self.layout.cols and
                    resize_history_compatible;
                const recovery_rebase =
                    receipt.projection_rebase_pending or !recovery_progress_compatible;
                const recovery_tracks_semantic_progress =
                    receipt.tracks_semantic_progress and source_compatible;
                const retained_semantic_progress_rows =
                    if (recovery_progress_compatible and
                    recovery_tracks_semantic_progress)
                        receipt.remaining_semantic_progress_rows
                    else
                        0;
                // New rows push rows off the top only past the view the
                // recovery scrolls from once it pays what it owes, as a
                // stable frame counts from its view; a row that lands in a
                // free row scrolls nothing (FXC-3851). That view comes from
                // the progress, not from the attempt's offset, which can be a
                // history floor or a view painted at another area height.
                const growth_rows: u32 = if (recovery_progress_compatible and
                    recovery_tracks_semantic_progress and
                    source_prefix_growth)
                    @min(
                        target_total_visual_rows - receipt.attempt_total_visual_rows,
                        target_offset -| (receipt.accepted_visual_offset +| retained_semantic_progress_rows),
                    )
                else
                    0;
                const measured_resize_rebase =
                    self.resize_history_row_delta != null and
                    prepared.measured_resize_target_provenance == .recovering;
                const resize_reflow_rows = if (measured_resize_rebase)
                    0
                else
                    receipt.remaining_resize_reflow_rows;
                const retained_semantic_rows = if (source_compatible)
                    receipt.remaining_semantic_rows
                else
                    0;
                const candidate_semantic_rows = retained_semantic_rows + growth_rows;
                const candidate_semantic_progress_rows =
                    retained_semantic_progress_rows + growth_rows;
                // Retained debt repairs the attempted frame. Only source
                // growth is a new content release that needs finality.
                // A rebase receipt that does not track semantic progress owes
                // no rows: its frame has no append base
                // (`resolveTransitionAppendBase`), so planning them would
                // scroll the terminal without writing them, which leaves
                // blank rows in native scrollback and scrolls the same rows
                // again once history catches up. A source rewrite already
                // drops that debt (`reconcileTranscriptCommitSourceWithRewriteMode`); the history debt
                // the stable anchor derives settles through replay on a later
                // frame.
                // Rows a frame owed behind the live view are on no screen,
                // so scrolling cannot write them either: the commit keeps
                // them owed, and the next frame writes them as a slice
                // (`tests/tla/flow_ledger/FlowLedger.tla` FramePartial).
                const rebase_owes_nothing = (receipt.projection_rebase_pending and
                    !receipt.tracks_semantic_progress) or receipt.history_behind_live_view;
                if (rebase_owes_nothing and candidate_semantic_rows > 0) {
                    debug_trace.logf(
                        "scroll",
                        "transcript_recovery_debt_deferred semantic_rows={d} reason={s}",
                        .{
                            candidate_semantic_rows,
                            if (receipt.history_behind_live_view) "history_behind_live_view" else "projection_rebase_untracked",
                        },
                    );
                }
                const planned_semantic_rows, const planned_semantic_progress_rows = if (rebase_owes_nothing)
                    .{ @as(u32, 0), @as(u32, 0) }
                else if (self.finalityFloorBytesForHistory(
                    prepared,
                    receipt.accepted_history_visual_offset,
                ) != null) bounded: {
                    const releasable_offset = self.finalityReleasableOffset(
                        prepared,
                        receipt.accepted_history_visual_offset,
                        target_offset,
                    );
                    const bounded_growth_rows = @min(
                        growth_rows,
                        releasable_offset -| (receipt.accepted_history_visual_offset +
                            retained_semantic_rows),
                    );
                    const bounded_rows = retained_semantic_rows + bounded_growth_rows;
                    const bounded_progress_growth_rows = @min(
                        growth_rows,
                        releasable_offset -| (receipt.accepted_visual_offset +
                            retained_semantic_progress_rows),
                    );
                    break :bounded .{
                        bounded_rows,
                        @min(
                            retained_semantic_progress_rows + bounded_progress_growth_rows,
                            bounded_rows,
                        ),
                    };
                } else .{
                    candidate_semantic_rows,
                    candidate_semantic_progress_rows,
                };
                const acknowledged_visual_offset = writtenAfterAcceptedRows(
                    receipt.accepted_visual_offset,
                    planned_semantic_progress_rows,
                    target_total_visual_rows,
                );
                // Rows behind the live view are the stable anchor's to write
                // as slices; no scroll of this recovery writes them, so it
                // has nothing to wait for, and waiting would frame forever
                // with nothing changed (`tests/tla/flow_ledger/FlowLedger.tla`
                // NoBusyFrames, mutant_recover_holds).
                const projection_exceeds_area = recovery_progress_compatible and
                    recovery_tracks_semantic_progress and
                    !receipt.history_behind_live_view and
                    transcript_painter.preparedTranscriptProjectionExceedsArea(
                        prepared,
                        prepared.projectionArea(),
                        acknowledged_visual_offset,
                    );
                // A shorter transcript area, as a taller footer or a gap row
                // above it makes, moves the view past rows that no progress
                // counts, and the recovery defers its projection while a
                // later frame can still move it to the view by scrolling. A
                // deferred frame paints the view at its target without the
                // rows between the recovery's progress and that view, and a
                // cut in its paint leaves some of its rows on screen, so the
                // screen no longer shows the rows after the progress. A
                // scroll from the progress may push only rows the shadow
                // proves, so the screen follows the progress only while the
                // proof holds its next row and every row the scroll would
                // push (`tests/tla/screen_proof/ScreenProof.tla` FrameOps).
                // Whatever view comes next, even one above the painted view
                // once the area grows back, no scroll can write rows the
                // screen does not show: they are owed behind the live view,
                // and the stable anchor writes them as history slices
                // (`tests/tla/flow_ledger/FlowLedger.tla` AreaShrink,
                // GrowBack, CutDeferPaint, NoBusyFrames, ScrollbackOrdered).
                const proven_run = self.recoveryRunProven(prepared, receipt);
                const committed_area = self.committed_frame_layout.transcript_area;
                const screen_follows_progress = screen_proof.screenFollowsProgress(.{
                    .owes_rows_behind_view = recoveryOwesRows(receipt, receipt.accepted_history_visual_offset, receipt.accepted_visual_offset),
                    .proven_run = proven_run,
                    .planned_rows = planned_semantic_progress_rows,
                    .rows_after_progress = receipt.accepted_visual_offset < target_total_visual_rows,
                    .append_writes_unproven_rows = recovery_progress_compatible and
                        recovery_tracks_semantic_progress and
                        !recovery_rebase and
                        self.committed_frame_layout.terminal_cols == self.layout.cols and
                        self.committed_frame_layout.terminal_rows == self.layout.rows,
                    .area_rows = if (committed_area.isEmpty()) 0 else committed_area.height(),
                    .unwritten_under_run = proven_run > 0 and self.shadowRowsBlank(committed_area.top +| proven_run, committed_area.bottom),
                });
                const plant_busy_flip = @import("builtin").is_test and self.test_plant_busy_flip;
                // A scroll from the progress pushes the rows on screen there,
                // which are the flow's rows after the progress at most, so it
                // can push no more rows than the flow has after it
                // (`tests/tla/screen_proof/ScreenProof.tla` FrameOps). A
                // receipt that counts more would push rows of no flow row
                // into scrollback. Test builds plan the scroll and fail the
                // frame; other builds keep the rows owed behind the view, as
                // for a screen off the progress.
                const scrolls_from_progress = screen_follows_progress and
                    !plant_busy_flip and
                    recovery_progress_compatible and
                    recovery_tracks_semantic_progress and
                    !receipt.history_behind_live_view and
                    !projection_exceeds_area;
                const flow_rows_after_progress = target_total_visual_rows -| receipt.accepted_visual_offset;
                const plant_scroll_past_flow = @import("builtin").is_test and
                    screen_proof.test_plant_follows == .scroll_past_flow and
                    scrolls_from_progress;
                const scrolled_progress_rows = if (plant_scroll_past_flow)
                    flow_rows_after_progress + 1
                else
                    planned_semantic_progress_rows;
                const scroll_past_flow = scrolls_from_progress and
                    scrolled_progress_rows > flow_rows_after_progress;
                const hold_past_flow = scroll_past_flow and !@import("builtin").is_test;
                if (hold_past_flow) debug_trace.logf(
                    "scroll",
                    "transcript_recovery_debt_held semantic_rows={d} progress_rows={d} flow_rows_after_progress={d} reason=scroll_past_flow",
                    .{ planned_semantic_rows, scrolled_progress_rows, flow_rows_after_progress },
                );
                const screen_off_progress = !plant_busy_flip and
                    (!screen_follows_progress or hold_past_flow) and
                    recovery_progress_compatible and
                    recovery_tracks_semantic_progress and
                    !receipt.history_behind_live_view;
                const recovery_projection_deferred = plant_busy_flip or
                    (projection_exceeds_area and !screen_off_progress);
                const semantic_rows: u32 = if (screen_off_progress) 0 else @max(planned_semantic_rows, scrolled_progress_rows);
                const semantic_progress_rows: u32 = if (screen_off_progress) 0 else scrolled_progress_rows;
                if (screen_off_progress) debug_trace.logf(
                    "scroll",
                    "transcript_recovery_debt_deferred semantic_rows={d} reason=screen_off_progress",
                    .{planned_semantic_rows},
                );
                // Rows owed behind the live view are on no screen and no
                // scroll writes them, so the view stays at this frame's
                // target: after a screen top off the progress, as a
                // deferred frame paints it, and while the frame recovered
                // from owed rows behind its view. Its progress need not fit
                // the area; the view does.
                const source_visual_offset = if (screen_off_progress or receipt.history_behind_live_view)
                    target_offset
                else
                    receipt.accepted_visual_offset;
                const planned_rows = if (recovery_projection_deferred)
                    0
                else
                    self.plannedTranscriptRows(
                        prepared,
                        source_visual_offset,
                        resize_reflow_rows,
                        semantic_rows,
                        semantic_progress_rows,
                    );
                debug_trace.logf(
                    "scroll",
                    "transcript_transition_plan source_state=recovering source_visual_offset={d} attempt_visual_offset={d} target_visual_offset={d} attempt_total_visual_rows={d} target_total_visual_rows={d} remaining_resize_reflow_rows={d} remaining_semantic_rows={d} remaining_semantic_progress_rows={d} growth_rows={d} semantic_progress_rows={d} planned_rows={d} source_compatible={s} recovery_progress_compatible={s} recovery_rebase={s} recovery_projection_deferred={s}",
                    .{
                        receipt.accepted_visual_offset,
                        receipt.attempt_visual_offset,
                        target_offset,
                        receipt.attempt_total_visual_rows,
                        target_total_visual_rows,
                        receipt.remaining_resize_reflow_rows,
                        receipt.remaining_semantic_rows,
                        receipt.remaining_semantic_progress_rows,
                        growth_rows,
                        semantic_progress_rows,
                        planned_rows,
                        if (source_compatible) "true" else "false",
                        if (recovery_progress_compatible) "true" else "false",
                        if (recovery_rebase) "true" else "false",
                        if (recovery_projection_deferred) "true" else "false",
                    },
                );
                return .{
                    .source_visual_offset = source_visual_offset,
                    .target_visual_offset = target_offset,
                    .resize_reflow_rows = resize_reflow_rows,
                    .semantic_rows = semantic_rows,
                    .semantic_progress_rows = semantic_progress_rows,
                    .planned_rows = planned_rows,
                    .source_compatible = source_compatible,
                    .recovery_rebase = recovery_rebase,
                    .recovery_progress_compatible = recovery_progress_compatible,
                    .recovery_tracks_semantic_progress = recovery_tracks_semantic_progress,
                    .recovery_projection_deferred = recovery_projection_deferred,
                    // A recovery owes what the frame it recovers from owed,
                    // through any number of further cuts. At another width
                    // the rows count differently, and the resize's replay
                    // writes every row (`tests/tla/flow_ledger/FlowLedger.tla`
                    // FramePartial, Completes).
                    .history_behind_live_view = (receipt.history_behind_live_view or screen_off_progress) and
                        receipt.attempt_cols == self.layout.cols and
                        self.resize_history_row_delta == null,
                    .finality_hold = false,
                    .publication_hold = .none,
                    .scroll_past_flow = scroll_past_flow and !hold_past_flow,
                };
            },
            .invalid => {
                return .{
                    .target_visual_offset = target_offset,
                    .recovery_rebase = true,
                    .recovery_projection_deferred = false,
                    .recovery_tracks_semantic_progress = false,
                    .history_behind_live_view = false,
                    .finality_hold = false,
                    .publication_hold = .none,
                    .resize_reflow_rows = 0,
                    .semantic_rows = 0,
                    .semantic_progress_rows = 0,
                    .planned_rows = 0,
                };
            },
        };
        const source_equal = std.mem.eql(u8, prepared.bytes, anchor.flow);
        const source_prefix_growth = prepared.bytes.len > anchor.flow.len and
            std.mem.startsWith(u8, prepared.bytes, anchor.flow);
        const source_compatible = source_equal or source_prefix_growth;
        const source_visual_growth = source_prefix_growth and
            target_total_visual_rows > anchor.total_visual_rows;
        const width_stable = self.committed_frame_layout.terminal_cols == 0 or
            self.committed_frame_layout.terminal_cols == self.layout.cols;
        const geometry_rebase = footer_reservation_changed and
            width_stable and
            self.resize_history_row_delta == null;
        const committed_projection_offset = committedProjectionVisualOffset(anchor);
        // Rows between history and the viewport are on no screen, so only a
        // history replay can write them; rows already on screen scroll out
        // as they are.
        const history_behind_viewport = committed_projection_offset > anchor.history_visual_offset;
        // While rows are owed, a frame writes at most one byte budget of
        // them, the oldest first, so each frame stays short however much is
        // owed (`tests/tla/flow_ledger/FlowLedger.tla` FrameBudget). Rows a taller footer displaces join the debt in
        // flow order.
        // While a Ctrl+O open waits for its page, a frame writes none of
        // them: the full transcript takes the screen next, and rows written
        // meanwhile only hold it back (RULES.md R2.1). The fill goes on once
        // the open ends (`endFullTranscriptOpenRequest`). A recovery still
        // restores the rows a frame the terminal took part of displaced.
        const fill_paused_for_open = history_behind_viewport and
            !anchor.normal_buffer_recovery_pending and
            self.full_transcript_open_request != null and
            !self.fullTranscriptActive();
        // A frame that shows input fx just read writes none of them either,
        // so a key never waits behind a slice; the next frame goes on with
        // the fill (`tests/tla/flow_ledger/FlowLedger.tla` KeyBeforeSlices).
        const fill_yields_to_input = history_behind_viewport and
            !anchor.normal_buffer_recovery_pending and
            self.render_requests.input_awaits_frame;
        const tail_commit_replay = anchorHasProvisionalBlockTail(anchor);
        const owed_slice_end: u32 = if (fill_paused_for_open or fill_yields_to_input)
            anchor.history_visual_offset
        else if (history_behind_viewport or anchor.normal_buffer_recovery_pending or tail_commit_replay)
            anchor.history_visual_offset +| historySliceRows(prepared, self.layout.cols, anchor.history_visual_offset, self.history_slice_bytes orelse history_bytes_per_frame)
        else
            std.math.maxInt(u32);
        const geometry_history_end = @min(target_offset, owed_slice_end);
        const displaced_history_replay = if (geometry_rebase and
            replay_displaced_footer_history)
            compatibleHistoryReplayRange(
                prepared,
                self.layout.cols,
                prepared.bytes,
                anchor.flow,
                anchor.history_visual_offset,
                geometry_history_end,
            )
        else
            null;
        const recovery_rebase = (!source_compatible and !geometry_rebase) or
            !width_stable or
            self.resize_history_row_delta != null;
        // Release requires two independent facts: permission (the rows are
        // final, expressed by the finality floor) and ability (this frame
        // materializes their exact bytes, which an incompatible frame
        // cannot). Either fact missing forces zero release; the frame
        // re-anchors on the new flow and the derived history debt settles
        // on the next compatible frame through the existing replay.
        const releasable_offset = self.finalityReleasableOffset(
            prepared,
            anchor.history_visual_offset,
            target_offset,
        );
        const releasable_advance = releasable_offset -| anchor.history_visual_offset;
        const replay_end = @min(releasable_offset, owed_slice_end);
        const replay_advance = replay_end -| anchor.history_visual_offset;
        const history_beyond_screen = releasable_offset > anchor.total_visual_rows;
        const geometry_catchup_replay = geometry_rebase and
            history_behind_viewport and
            anchor.history_catchup_pending and
            self.compatibleCommittedHistoryReplayRange(
                prepared,
                anchor,
                prepared.bytes,
                replay_end,
            ) != null;
        const geometry_history_rows: u32 = if (geometry_rebase and
            ((source_compatible and source_visual_growth) or
                displaced_history_replay != null))
            geometry_history_end -| anchor.history_visual_offset
        else if (geometry_catchup_replay)
            replay_advance
        else
            0;
        // Geometry displacement (footer growth over transcript rows) keeps
        // its pre-existing semantics: displaced rows are preserved into
        // history even when mutable, because inline rendering has nowhere
        // else to keep them. The finality clamp governs content-driven
        // release only.
        const semantic_rows: u32 = if (geometry_rebase)
            geometry_history_rows
        else if (!recovery_rebase)
            // Normal-buffer recovery restores rows the takeover already
            // displaced into scrollback; that restore is display repair,
            // not a content release, so the finality clamp does not apply.
            if (anchor.normal_buffer_recovery_pending)
                @min(target_offset, owed_slice_end) -| anchor.history_visual_offset
            else if (anchor.history_catchup_pending)
                // The owed rows sit above the viewport; without a replay
                // range nothing can write them, so they stay owed.
                if (!history_behind_viewport or
                    self.compatibleCommittedHistoryReplayRange(
                        prepared,
                        anchor,
                        prepared.bytes,
                        replay_end,
                    ) != null)
                    replay_advance
                else
                    0
            else
                // Rows leaving the screen top are [visual..visual+scroll);
                // the floor clamps that range, so the budget is measured
                // from the committed viewport, not from history.
                releasable_offset -| anchor.visual_offset
        else if (((!history_behind_viewport and !history_beyond_screen) or
            stableHistoryReplayWanted(anchor, false, releasable_offset)) and
            self.compatibleCommittedHistoryReplayRange(
                prepared,
                anchor,
                prepared.bytes,
                replay_end,
            ) != null)
            replay_advance
        else
            0;
        // A finality hold is either the floor sitting below the viewport
        // (mutable rows above the top) or a same-geometry incompatible frame
        // that had permission to release but no ability to materialize;
        // geometry-driven recovery (resize, reflow) owns its own debt.
        const finality_hold = releasable_offset < target_offset or
            (recovery_rebase and
                width_stable and
                self.committed_frame_layout.terminal_rows == self.layout.rows and
                self.resize_history_row_delta == null and
                releasable_offset > anchor.history_visual_offset +| semantic_rows);
        const resize_reflow_candidate =
            self.calculateAnchorResizeReflowScrollRows(prepared.selection);
        const measured_boundary_row_pending =
            self.resize_history_row_delta != null and
            self.fullTranscriptActive() and
            resize_reflow_candidate == 1;
        const resize_reflow_rows = if (self.resize_history_row_delta == null or
            measured_boundary_row_pending)
            resize_reflow_candidate
        else
            0;
        // Owed rows behind the live view come from the flow bytes the replay
        // range checked, not from rows leaving the screen, so the live view's
        // projection does not bound them (`tests/tla/flow_ledger/FlowLedger.tla`
        // FrameBudget).
        const replay_behind_live_view = history_behind_viewport and
            anchor.history_catchup_pending and
            !geometry_rebase and
            resize_reflow_rows == 0;
        // A footer change while rows are owed behind the view replays the
        // owed rows with the rows it displaces. The owed rows are on no
        // screen either, so a frame the terminal took part of keeps them
        // owed behind the view: no later scroll can write them, and one
        // that counted them would push screen rows into scrollback in their
        // place.
        const geometry_replay_behind_live_view = history_behind_viewport and
            anchor.history_catchup_pending and
            geometry_rebase and
            semantic_rows > 0;
        const tail_replay_behind_live_view = tail_commit_replay and
            recovery_rebase and
            !geometry_rebase and
            resize_reflow_rows == 0 and
            semantic_rows > 0;
        const writes_behind_live_view = replay_behind_live_view or geometry_replay_behind_live_view or tail_replay_behind_live_view;
        // Owed rows written behind the live view leave the view where it is,
        // so they count as written rows only, never as rows the view moved;
        // a frame the terminal took part of then cannot move the view past
        // the flow (`tests/tla/flow_ledger/FlowLedger.tla` FramePartial).
        const semantic_progress_rows: u32 = if (writes_behind_live_view)
            0
        else if (source_compatible or geometry_rebase)
            semantic_rows
        else
            0;
        const planned = if (writes_behind_live_view)
            frameInlineScrollBudget(resize_reflow_rows, semantic_rows)
        else
            self.plannedTranscriptRows(
                prepared,
                committed_projection_offset,
                resize_reflow_rows,
                semantic_rows,
                semantic_rows,
            );
        if ((history_behind_viewport or history_beyond_screen) and !geometry_rebase and
            semantic_rows == 0 and releasable_advance > 0 and
            (recovery_rebase or anchor.history_catchup_pending))
        {
            debug_trace.logf(
                "scroll",
                "transcript_history_debt_held owed_rows={d} history={d} viewport={d} source_compatible={s} catchup={s} restore={s} reason=no_history_replay",
                .{
                    releasable_advance,
                    anchor.history_visual_offset,
                    committed_projection_offset,
                    if (source_compatible) "true" else "false",
                    if (anchor.history_catchup_pending) "true" else "false",
                    if (anchor.normal_buffer_recovery_pending) "true" else "false",
                },
            );
        }
        if (semantic_rows > releasable_advance) {
            diagnostics.recordRenderEvent(
                .transition,
                "release_past_finality view={d}->{d} history={d} releasable={d} semantic={d} planned={d} compatible={} geometry={} recovery_rebase={} restore={} catchup={}",
                .{ committed_projection_offset, target_offset, anchor.history_visual_offset, releasable_offset, semantic_rows, planned, source_compatible, geometry_rebase, recovery_rebase, anchor.normal_buffer_recovery_pending, anchor.history_catchup_pending },
            );
        }
        debug_trace.logf(
            "scroll",
            "transcript_transition_plan source_state=stable source_start={d} target_start={d} source_visual_offset={d} source_history_visual_offset={d} target_visual_offset={d} releasable_visual_offset={d} source_total_visual_rows={d} target_total_visual_rows={d} resize_reflow_candidate={d} resize_reflow_rows={d} semantic_rows={d} planned_rows={d} width_stable={s} source_compatible={s} footer_reservation_changed={s} replay_displaced_footer_history={s} geometry_rebase={s} recovery_rebase={s}",
            .{
                anchor.selection.start_line,
                prepared.selection.start_line,
                anchor.visual_offset,
                anchor.history_visual_offset,
                target_offset,
                releasable_offset,
                anchor.total_visual_rows,
                target_total_visual_rows,
                resize_reflow_candidate,
                resize_reflow_rows,
                semantic_rows,
                planned,
                if (width_stable) "true" else "false",
                if (source_compatible) "true" else "false",
                if (footer_reservation_changed) "true" else "false",
                if (replay_displaced_footer_history) "true" else "false",
                if (geometry_rebase) "true" else "false",
                if (recovery_rebase) "true" else "false",
            },
        );
        return .{
            .source_visual_offset = committed_projection_offset,
            .target_visual_offset = target_offset,
            .resize_reflow_rows = resize_reflow_rows,
            .semantic_rows = semantic_rows,
            .semantic_progress_rows = semantic_progress_rows,
            .planned_rows = planned,
            .source_compatible = source_compatible,
            .geometry_rebase = geometry_rebase,
            .recovery_rebase = recovery_rebase,
            .finality_hold = finality_hold,
            .publication_hold = .none,
            .recovery_progress_compatible = !recovery_rebase,
            // Only a frame whose view moves tracks view progress. Rows written
            // behind the live view move no view (`semantic_progress_rows` is
            // 0), also when a footer change replays them with the rows it
            // displaces, so a recovery from such a frame has no view to catch up:
            // live rows that land meanwhile grow the debt, never a scroll
            // (`tests/tla/flow_ledger/FlowLedger.tla` Recover).
            .recovery_tracks_semantic_progress = !writes_behind_live_view and (source_compatible or geometry_rebase),
            .recovery_projection_deferred = false,
            .history_behind_live_view = writes_behind_live_view and semantic_rows > 0,
        };
    }

    fn calculateAnchorResizeReflowScrollRows(
        self: *const TranscriptRuntime,
        next_selection: ViewportSelection,
    ) u16 {
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .invalid, .recovering => return 0,
        };
        const committed = self.committed_frame_layout;
        if (anchor.layout_id != committed.layout_id or
            !self.viewport_clear_pending or
            self.owned_top_row != 1 or
            committed.transcript_area.top != 1 or
            next_selection.top_row != 1 or
            next_selection.bottom_row < next_selection.top_row or
            self.layout.cols == 0 or
            self.layout.rows == 0 or
            committed.terminal_cols == 0 or
            committed.terminal_rows == 0 or
            self.layout.cols >= committed.terminal_cols)
        {
            return 0;
        }

        const shadow = self.shadow_vt orelse return 0;
        if (shadow.cols != committed.terminal_cols or
            shadow.rows != committed.terminal_rows or
            committed.transcript_area.isEmpty() or
            shadow.cursor_row <= committed.transcript_area.bottom)
        {
            return 0;
        }

        const cursor_reflowed_row = reflowedRows(
            shadow,
            1,
            shadow.cursor_row,
            self.layout.cols,
            true,
        );
        if (cursor_reflowed_row <= self.layout.rows) return 0;

        const chrome_rows = reflowedRows(
            shadow,
            committed.transcript_area.bottom + 1,
            shadow.cursor_row,
            self.layout.cols,
            true,
        );
        const physical_transcript_rows = @as(u32, self.layout.rows) -| chrome_rows;
        const target_transcript_rows =
            @as(u32, next_selection.bottom_row) - next_selection.top_row + 1;
        return @intCast(@min(
            physical_transcript_rows -| target_transcript_rows,
            @as(u32, std.math.maxInt(u16)),
        ));
    }

    fn layoutForTranscriptProjection(
        layout: Layout,
        target_area: render_engine.frame_layout.FrameRect,
    ) !Layout {
        if (target_area.bottom > layout.rows) {
            return error.InvalidTranscriptTransition;
        }
        var projection_layout = layout;
        projection_layout.content_bottom = @max(
            projection_layout.content_bottom,
            target_area.bottom,
        );
        return projection_layout;
    }

    const TransitionTarget = struct {
        body_disposition: TranscriptBodyDisposition = .paint,
        selection: ViewportSelection,
        visual_offset: u32,
        history_visual_offset: u32,
        source_endpoint_visual_offset: u32,
        total_visual_rows: u32,
        cursor_row: u16,
        cursor_col: u16,
        cursor_line_end_owed: bool = false,
        measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin,
        // The debt flags have no default, as on the transition it becomes.
        normal_buffer_recovery_pending: bool,
        history_catchup_pending: bool,
        staged_flow_end: ?usize = null,
        projection_staged: bool = false,
        // The frame slides the viewport past withheld release with an
        // in-place repaint. Any document append is bounded separately to
        // the rows the frame may release.
        hold_staged: bool = false,

        fn init(
            prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
            scroll_facts: TranscriptScrollFacts,
        ) TransitionTarget {
            return .{
                .selection = prepared.selection,
                .visual_offset = scroll_facts.target_visual_offset,
                .history_visual_offset = scroll_facts.target_visual_offset,
                .source_endpoint_visual_offset = scroll_facts.target_visual_offset,
                .total_visual_rows = prepared.sourceTotalVisualRows(),
                .cursor_row = prepared.cursor.cursor_row,
                .cursor_col = prepared.cursor.cursor_col,
                .cursor_line_end_owed = prepared.cursor.line_end_owed,
                .measured_history_origin = prepared.measured_history_origin,
                // A new target owes nothing until the resolver finds a debt.
                .normal_buffer_recovery_pending = false,
                .history_catchup_pending = false,
            };
        }

        fn retainCommittedAnchor(
            self: *TransitionTarget,
            anchor: CommittedTranscriptAnchor,
            retained: RetainedTranscriptBody,
        ) void {
            self.body_disposition = .{ .retain_committed = retained };
            self.selection = anchor.selection;
            self.visual_offset = anchor.visual_offset;
            self.history_visual_offset = anchor.history_visual_offset;
            self.normal_buffer_recovery_pending = anchor.normal_buffer_recovery_pending;
            self.total_visual_rows = anchor.total_visual_rows;
            self.cursor_row = anchor.cursor_row;
            self.cursor_col = anchor.cursor_col;
            self.cursor_line_end_owed = anchor.cursor_line_end_owed;
        }

        fn usePreparedProjection(
            self: *TransitionTarget,
            prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        ) void {
            self.selection = prepared.selection;
            self.cursor_row = prepared.cursor.cursor_row;
            self.cursor_col = prepared.cursor.cursor_col;
            self.cursor_line_end_owed = prepared.cursor.line_end_owed;
        }

        fn stagePreparedProjection(
            self: *TransitionTarget,
            alloc: Allocator,
            layout: Layout,
            prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
            target_area: render_engine.frame_layout.FrameRect,
            visual_offset: u32,
        ) !void {
            const projection_layout = try layoutForTranscriptProjection(layout, target_area);
            self.visual_offset = visual_offset;
            if (visual_offset == self.total_visual_rows) {
                try transcript_painter.reprojectPreparedTranscriptForVisualOffset(
                    alloc,
                    projection_layout,
                    prepared,
                    target_area,
                    visual_offset,
                );
                self.staged_flow_end =
                    transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
                        prepared,
                        layout.cols,
                        visual_offset,
                    );
            } else {
                const staged = try transcript_painter.stagePreparedTranscriptForVisualOffset(
                    alloc,
                    projection_layout,
                    prepared,
                    target_area,
                    visual_offset,
                );
                self.staged_flow_end = staged.flow_end;
            }
            self.projection_staged = true;
            self.usePreparedProjection(prepared);
        }

        fn stagePreparedHistoryProjection(
            self: *TransitionTarget,
            alloc: Allocator,
            layout: Layout,
            prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
            target_area: render_engine.frame_layout.FrameRect,
        ) !void {
            const logical_visual_offset = self.visual_offset;
            const previous_start_line = self.selection.start_line;
            try self.stagePreparedProjection(
                alloc,
                layout,
                prepared,
                target_area,
                self.history_visual_offset,
            );
            self.visual_offset = logical_visual_offset;
            self.source_endpoint_visual_offset = self.history_visual_offset;
            diagnostics.recordRenderEvent(
                .history_projection,
                "logical_view={d} history={d} start={d}->{d} endpoint={d} cursor={d},{d} terminal={d}x{d} area={d}..{d}",
                .{ logical_visual_offset, self.history_visual_offset, previous_start_line, self.selection.start_line, self.source_endpoint_visual_offset, self.cursor_row, self.cursor_col, layout.cols, layout.rows, target_area.top, target_area.bottom },
            );
        }
    };

    pub const ResolvedTranscriptTarget = struct {
        target: TransitionTarget,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        scroll_facts: TranscriptScrollFacts,
        accepted: AcceptedTranscriptRows,
        destructive_invalidation: bool,
        activity_overlay_active: bool,

        pub fn selection(self: ResolvedTranscriptTarget) ViewportSelection {
            return self.target.selection;
        }

        pub fn cursorRow(self: ResolvedTranscriptTarget) u16 {
            return self.target.cursor_row;
        }

        pub fn cursorCol(self: ResolvedTranscriptTarget) u16 {
            return self.target.cursor_col;
        }

        pub fn bodyDisposition(self: ResolvedTranscriptTarget) TranscriptBodyDisposition {
            return self.target.body_disposition;
        }

        pub fn occupiedTranscriptRows(self: ResolvedTranscriptTarget) u16 {
            const area = self.target_layout.transcript_area;
            if (area.isEmpty() or self.target.selection.last_visible_row < area.top) return 0;
            return self.target.selection.last_visible_row - area.top + 1;
        }

        pub fn applyToPaintPlan(
            self: ResolvedTranscriptTarget,
            plan: *render_engine.paint_plan.PaintPlan,
        ) void {
            plan.viewport = self.target.selection;
            if (plan.cursor_target) |*cursor| {
                cursor.row = self.target.cursor_row;
                cursor.col = self.target.cursor_col;
            }
        }
    };

    fn stableRetainedTransitionBody(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        anchor: CommittedTranscriptAnchor,
        source_bytes: []const u8,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        destructive_invalidation: bool,
        activity_overlay_active: bool,
    ) ?RetainedTranscriptBody {
        if (!self.stableViewShown(prepared, anchor)) return null;
        return render_engine.frame_retention.stableRetainedTranscriptBody(.{
            .full_transcript_active = self.fullTranscriptActive(),
            .committed_layout_id = anchor.layout_id,
            .committed_flow = anchor.flow,
            .committed_occupied_last_row = anchor.occupied_last_row,
            .source_layout = self.committed_frame_layout,
            .source_bytes = source_bytes,
            .target_layout = target_layout,
            .scroll_plan = scroll_plan,
            .destructive_invalidation = destructive_invalidation,
            .activity_overlay_active = activity_overlay_active,
        });
    }

    fn paintedStableTargetWouldRewind(
        self: *const TranscriptRuntime,
        target: TransitionTarget,
        anchor: CommittedTranscriptAnchor,
        scroll_facts: TranscriptScrollFacts,
        destructive_invalidation: bool,
    ) bool {
        const same_width = self.committed_frame_layout.terminal_cols == self.layout.cols;
        return !self.fullTranscriptActive() and
            target.body_disposition == .paint and
            scroll_facts.source_compatible and
            !scroll_facts.geometry_rebase and
            same_width and
            self.resize_history_row_delta == null and
            !destructive_invalidation and
            target.visual_offset >= target.history_visual_offset and
            // Rows between the history offset and the logical offset are on no
            // screen, so a target at or after the history offset does not rewind
            // what the terminal shows. Rows owed behind the live view are never
            // in scrollback, so only a view above the written rows rewinds.
            scroll_facts.target_visual_offset < if (historyOwedBehindView(anchor))
                anchor.history_visual_offset
            else
                committedProjectionVisualOffset(anchor);
    }

    fn semanticProgressNeedsStaging(
        target: TransitionTarget,
        scroll_facts: TranscriptScrollFacts,
        accepted_semantic_progress_rows: u32,
    ) bool {
        return target.body_disposition == .paint and
            !scroll_facts.recovery_rebase and
            scroll_facts.recovery_tracks_semantic_progress and
            accepted_semantic_progress_rows < scroll_facts.semantic_progress_rows;
    }

    /// Whether a painted frame's view may be held at a floor: on the same
    /// terminal geometry, outside the full transcript and a resize, whose
    /// replay owns its own rows.
    fn historyFloorApplies(self: *const TranscriptRuntime, target: TransitionTarget) bool {
        return !self.fullTranscriptActive() and
            target.body_disposition == .paint and
            self.committed_frame_layout.terminal_cols == self.layout.cols and
            self.committed_frame_layout.terminal_rows == self.layout.rows and
            self.resize_history_row_delta == null;
    }

    /// The visual row a view that starts above the rows scrollback holds
    /// must start at instead: from such a view a later scroll would write
    /// its top rows to scrollback again (`tests/tla/flow_ledger/FlowLedger.tla`
    /// ScrollbackOrdered).
    fn viewHistoryFloor(self: *const TranscriptRuntime, target: TransitionTarget) ?u32 {
        if (!self.historyFloorApplies(target)) return null;
        return if (target.visual_offset < target.history_visual_offset) target.history_visual_offset else null;
    }

    fn stableHistoryFloor(
        self: *const TranscriptRuntime,
        target: TransitionTarget,
        anchor: CommittedTranscriptAnchor,
        scroll_facts: TranscriptScrollFacts,
    ) ?u32 {
        if (!self.historyFloorApplies(target)) return null;
        if (target.visual_offset < target.history_visual_offset) {
            return target.history_visual_offset;
        }
        // Rows owed behind the live view are on no screen, so the view may
        // move up to the rows scrollback holds, as `paintedStableTargetWouldRewind`
        // counts them (`tests/tla/flow_ledger/FlowLedger.tla` LiveShown).
        const committed_offset = if (historyOwedBehindView(anchor))
            anchor.history_visual_offset
        else
            committedProjectionVisualOffset(anchor);
        if (!scroll_facts.source_compatible and
            target.visual_offset < committed_offset and
            target.total_visual_rows > committed_offset)
        {
            return committed_offset;
        }
        return null;
    }

    /// Whether a commit from `receipt` owes the rows from `history_visual_offset`
    /// to `visual_offset`: the receipt's scrollback had reached its own view,
    /// so every row a later view passes is one fx wrote or owes, however the
    /// view got there (a scroll, a rebase, a deferral, rows landing). Rows
    /// above an invalid origin's view never were fx's, a resize owns its own
    /// debt (its reflow rows, and every row at another width), and a pending
    /// restore of the normal buffer writes its own rows
    /// (`tests/tla/flow_ledger/FlowLedger.tla` SourceRewrite,
    /// mutant_rebase_drops_passed).
    fn recoveryPassesOwnRows(
        self: *const TranscriptRuntime,
        receipt: TranscriptRecoveryReceipt,
        history_visual_offset: u32,
        visual_offset: u32,
    ) bool {
        return receipt.accepted_history_visual_offset >= receipt.accepted_visual_offset and
            !receipt.normal_buffer_recovery_pending and
            receipt.remaining_resize_reflow_rows == 0 and
            receipt.attempt_cols == self.layout.cols and
            self.resize_history_row_delta == null and
            history_visual_offset < visual_offset;
    }

    fn recoveringCanAdvanceSemanticProgress(scroll_facts: TranscriptScrollFacts) bool {
        return scroll_facts.recovery_progress_compatible and
            scroll_facts.recovery_tracks_semantic_progress and
            !scroll_facts.recovery_projection_deferred;
    }

    fn resolveTransitionTarget(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        source_bytes: []const u8,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        projection_area: render_engine.frame_layout.FrameRect,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        scroll_facts: TranscriptScrollFacts,
        accepted_semantic_rows: u32,
        accepted_semantic_progress_rows: u32,
        destructive_invalidation: bool,
        activity_overlay_active: bool,
    ) !TransitionTarget {
        var target = TransitionTarget.init(prepared, scroll_facts);
        // A frame that resets the terminal writes the whole retained flow,
        // so its own target owns the history and the debts: the anchor's or
        // a receipt's count rows the terminal held before the reset, also
        // when an earlier try of the reset got no byte and left a receipt
        // (`tests/tla/flow_ledger/FlowLedger.tla` Replay, ReplayRefused).
        if (!self.terminal_reset_pending) switch (self.transcript_commit_state) {
            .stable => |anchor| {
                target.history_visual_offset = writtenAfterAcceptedRows(
                    anchor.history_visual_offset,
                    accepted_semantic_rows,
                    target.total_visual_rows,
                );
                target.normal_buffer_recovery_pending =
                    anchor.normal_buffer_recovery_pending;
                target.history_catchup_pending = anchor.history_catchup_pending;
                // A retained body advances only by the released rows. When
                // the finality clamp withholds release from the plan itself
                // (as opposed to a partial acceptance, which the recovery
                // debt machinery owns), the viewport must still follow the
                // flow, so the frame repaints instead of retaining.
                const plan_covers_advance =
                    scroll_facts.target_visual_offset -|
                    committedProjectionVisualOffset(anchor) <=
                    scroll_facts.semantic_rows;
                if (!scroll_facts.geometry_rebase and plan_covers_advance) {
                    if (self.stableRetainedTransitionBody(
                        prepared,
                        anchor,
                        source_bytes,
                        target_layout,
                        scroll_plan,
                        destructive_invalidation,
                        activity_overlay_active,
                    )) |retained| {
                        target.retainCommittedAnchor(anchor, retained);
                    }
                }
                if (self.paintedStableTargetWouldRewind(
                    target,
                    anchor,
                    scroll_facts,
                    destructive_invalidation,
                )) {
                    diagnostics.recordRenderEvent(
                        .transition,
                        "rejected=rewind view={d}->{d} history={d}->{d} requested_view={d} compatible={} geometry={} restore={} catchup={}",
                        .{ anchor.visual_offset, target.visual_offset, anchor.history_visual_offset, target.history_visual_offset, scroll_facts.target_visual_offset, scroll_facts.source_compatible, scroll_facts.geometry_rebase, target.normal_buffer_recovery_pending, target.history_catchup_pending },
                    );
                    return error.InvalidTranscriptTransition;
                }
                if (semanticProgressNeedsStaging(
                    target,
                    scroll_facts,
                    accepted_semantic_progress_rows,
                )) {
                    try target.stagePreparedProjection(
                        alloc,
                        self.layout,
                        prepared,
                        projection_area,
                        writtenAfterAcceptedRows(
                            scroll_facts.source_visual_offset,
                            accepted_semantic_progress_rows,
                            target.total_visual_rows,
                        ),
                    );
                }
                if (target.body_disposition == .paint and
                    target.normal_buffer_recovery_pending and
                    scroll_facts.source_compatible and
                    target.visual_offset > target.history_visual_offset)
                {
                    try target.stagePreparedHistoryProjection(
                        alloc,
                        self.layout,
                        prepared,
                        projection_area,
                    );
                }
                if (target.normal_buffer_recovery_pending and
                    scroll_facts.geometry_rebase and
                    target.history_visual_offset >= target.visual_offset)
                {
                    target.normal_buffer_recovery_pending = false;
                }
                if (!target.projection_staged and
                    target.body_disposition == .paint and
                    !scroll_facts.geometry_rebase and
                    !scroll_facts.recovery_rebase and
                    !self.fullTranscriptActive() and
                    !prepared.selection.split_active and
                    !projection_area.isEmpty() and
                    scroll_facts.target_visual_offset -|
                        committedProjectionVisualOffset(anchor) >
                        scroll_facts.semantic_rows and
                    scroll_facts.target_visual_offset >= target.history_visual_offset)
                {
                    // The viewport advanced further than the plan may
                    // release: slide the window with an in-place repaint at
                    // the target offset. The rows passed over stay
                    // unreleased and settle later through the replay.
                    try target.stagePreparedProjection(
                        alloc,
                        self.layout,
                        prepared,
                        projection_area,
                        scroll_facts.target_visual_offset,
                    );
                    target.hold_staged = true;
                    debug_trace.logf(
                        "scroll",
                        "transcript_transition_hold_release target_visual_offset={d} history_visual_offset={d} semantic_rows={d}",
                        .{
                            scroll_facts.target_visual_offset,
                            target.history_visual_offset,
                            scroll_facts.semantic_rows,
                        },
                    );
                }
                if (self.stableHistoryFloor(target, anchor, scroll_facts)) |history_floor| {
                    try target.stagePreparedProjection(
                        alloc,
                        self.layout,
                        prepared,
                        projection_area,
                        history_floor,
                    );
                    target.source_endpoint_visual_offset = history_floor;
                    debug_trace.logf(
                        "scroll",
                        "transcript_transition_hold_history_floor source_visual_offset={d} target_visual_offset={d}",
                        .{ history_floor, scroll_facts.target_visual_offset },
                    );
                }
                if (scroll_facts.geometry_rebase) {
                    target.history_catchup_pending =
                        target.visual_offset > target.history_visual_offset;
                } else if (target.history_visual_offset >= target.visual_offset) {
                    target.history_catchup_pending = false;
                } else if (scroll_facts.finality_hold) {
                    // Finality withheld release. Preserve the obligation on
                    // stable anchors until history catches the viewport;
                    // footer displacement alone never creates one.
                    target.history_catchup_pending = true;
                }
            },
            .recovering => |receipt| {
                target.history_visual_offset = writtenAfterAcceptedRows(
                    receipt.accepted_history_visual_offset,
                    accepted_semantic_rows,
                    target.total_visual_rows,
                );
                target.normal_buffer_recovery_pending =
                    receipt.normal_buffer_recovery_pending;
                if (scroll_facts.publication_hold == .none and recoveringCanAdvanceSemanticProgress(scroll_facts)) {
                    target.visual_offset = writtenAfterAcceptedRows(
                        scroll_facts.source_visual_offset,
                        accepted_semantic_progress_rows,
                        target.total_visual_rows,
                    );
                    if (accepted_semantic_progress_rows <
                        scroll_facts.semantic_progress_rows)
                    {
                        try target.stagePreparedProjection(
                            alloc,
                            self.layout,
                            prepared,
                            projection_area,
                            target.visual_offset,
                        );
                    } else {
                        const projection_layout = try layoutForTranscriptProjection(
                            self.layout,
                            projection_area,
                        );
                        try transcript_painter.reprojectPreparedTranscriptForVisualOffset(
                            alloc,
                            projection_layout,
                            prepared,
                            projection_area,
                            target.visual_offset,
                        );
                        target.usePreparedProjection(prepared);
                    }
                }
                // A receipt that does not move its view, such as one from a
                // replay of rows owed behind the view, keeps the view where
                // the source puts it, which can be above the rows the replay
                // already wrote to scrollback.
                if (self.viewHistoryFloor(target)) |history_floor| {
                    try target.stagePreparedProjection(
                        alloc,
                        self.layout,
                        prepared,
                        projection_area,
                        history_floor,
                    );
                    target.source_endpoint_visual_offset = history_floor;
                    debug_trace.logf(
                        "scroll",
                        "transcript_recovery_hold_history_floor history_visual_offset={d} target_visual_offset={d}",
                        .{ history_floor, scroll_facts.target_visual_offset },
                    );
                }
                // A receipt can commit stable with rows it owed still unwritten:
                // a source rewrite zeroed its debt before this frame
                // (`dropped_semantic_rows`), or the frame accepts fewer rows than
                // are owed. The anchor must say so, because a frame that releases
                // only the rows leaving the screen top never replays them and they
                // stay missing from native scrollback. A resize owns its own debt,
                // and its history offsets count rows at another width, so only a
                // same-geometry receipt without reflow debt counts. A receipt that
                // never owed rows (an invalid origin) has nothing to flag.
                // Rows the frame the receipt records owed above the view stay
                // owed until scrollback reaches the view.
                // A source rewrite while fx recovers rebases the projection,
                // and rows that land then move the view without scrolling:
                // the rows it passes are the stable anchor's to write
                // (`tests/tla/flow_ledger/FlowLedger.tla` SourceRewrite). A
                // resize owns its own debt, at another width.
                const rebase_passes_rows = (receipt.projection_rebase_pending or scroll_facts.recovery_rebase) and
                    receipt.tracks_semantic_progress and
                    receipt.attempt_cols == self.layout.cols and
                    self.resize_history_row_delta == null and
                    target.visual_offset > receipt.accepted_visual_offset and
                    target.history_visual_offset < target.visual_offset;
                target.history_catchup_pending = recoveryOwesRows(
                    receipt,
                    target.history_visual_offset,
                    target.visual_offset,
                ) or rebase_passes_rows or
                    (scroll_facts.history_behind_live_view and
                        target.history_visual_offset < target.visual_offset) or
                    self.recoveryPassesOwnRows(receipt, target.history_visual_offset, target.visual_offset);
                if (receipt.remaining_semantic_rows +| receipt.dropped_semantic_rows >
                    accepted_semantic_rows and
                    receipt.remaining_resize_reflow_rows == 0 and
                    receipt.attempt_cols == self.layout.cols and
                    self.resize_history_row_delta == null and
                    !target.normal_buffer_recovery_pending and
                    target.history_visual_offset < target.visual_offset)
                {
                    target.history_catchup_pending = true;
                    debug_trace.logf(
                        "scroll",
                        "transcript_history_debt_flagged owed_rows={d} history={d} viewport={d} receipt_remaining_rows={d} receipt_dropped_rows={d}",
                        .{
                            target.visual_offset - target.history_visual_offset,
                            target.history_visual_offset,
                            target.visual_offset,
                            receipt.remaining_semantic_rows,
                            receipt.dropped_semantic_rows,
                        },
                    );
                }
            },
            .invalid => if (semanticProgressNeedsStaging(
                target,
                scroll_facts,
                accepted_semantic_progress_rows,
            )) {
                try target.stagePreparedProjection(
                    alloc,
                    self.layout,
                    prepared,
                    projection_area,
                    accepted_semantic_progress_rows,
                );
            },
        };
        if (self.flowStartsUnwritten()) {
            target.history_visual_offset = 0;
            target.history_catchup_pending = target.visual_offset > 0;
            target.normal_buffer_recovery_pending = false;
        }
        if (scroll_facts.publication_hold != .none) {
            if (target.history_catchup_pending) {
                // Rows are owed above the live view: the screen keeps showing
                // the live view, and only the replay writes the owed rows,
                // oldest first (`tests/tla/flow_ledger/FlowLedger.tla`
                // LiveShown).
                target.normal_buffer_recovery_pending = false;
            } else {
                try target.stagePreparedProjection(alloc, self.layout, prepared, projection_area, target.history_visual_offset);
                target.source_endpoint_visual_offset = target.history_visual_offset;
                target.history_catchup_pending = scroll_facts.target_visual_offset > target.history_visual_offset;
                target.normal_buffer_recovery_pending = scroll_facts.publication_hold == .restore and target.history_catchup_pending;
            }
        }
        if (target.measured_history_origin == null and
            !prepared.measured_history_origin_consumed and
            scroll_facts.source_compatible and
            !destructive_invalidation)
        {
            target.measured_history_origin = switch (self.transcript_commit_state) {
                .invalid => null,
                .stable => |anchor| anchor.measured_history_origin,
                .recovering => |receipt| receipt.measured_history_origin,
            };
        }
        if (!scroll_facts.source_compatible) {
            target.measured_history_origin = null;
        }
        return target;
    }

    const TransitionHistoryReplay = struct {
        flow_start: usize,
        flow_end: usize,
        clear_rows: u16,
    };

    fn committedLayoutMatches(
        self: *const TranscriptRuntime,
        anchor: CommittedTranscriptAnchor,
    ) bool {
        return anchor.layout_id == self.committed_frame_layout.layout_id and
            self.committed_frame_layout.terminal_cols == self.layout.cols and
            self.committed_frame_layout.terminal_rows == self.layout.rows;
    }

    fn compatibleHistoryReplayRange(
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        cols: u16,
        target_flow: []const u8,
        committed_flow: []const u8,
        source_history_visual_offset: u32,
        target_history_visual_offset: u32,
    ) ?TransitionHistoryReplay {
        if (target_history_visual_offset <= source_history_visual_offset) return null;
        const flow_start = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
            prepared,
            cols,
            source_history_visual_offset,
        ) orelse return null;
        const flow_end = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
            prepared,
            cols,
            target_history_visual_offset,
        ) orelse return null;
        const committed_end_matches = flow_start <= committed_flow.len or
            (flow_start == committed_flow.len + 1 and
                committed_flow.len < target_flow.len and
                target_flow[committed_flow.len] == '\n');
        if (flow_end <= flow_start or !committed_end_matches) return null;
        const overlap_end = @min(flow_end, committed_flow.len);
        if (overlap_end > target_flow.len or
            !std.mem.eql(
                u8,
                target_flow[0..overlap_end],
                committed_flow[0..overlap_end],
            ))
        {
            return null;
        }
        const clear_rows = std.math.cast(
            u16,
            target_history_visual_offset - source_history_visual_offset,
        ) orelse return null;
        return .{
            .flow_start = flow_start,
            .flow_end = flow_end,
            .clear_rows = clear_rows,
        };
    }

    fn flowPrefixBeforeTail(
        flow: []const u8,
        lines: []const transcript_blocks.LineProvenance,
    ) []const u8 {
        var committed_lines: usize = 0;
        while (committed_lines < lines.len) : (committed_lines += 1) {
            if (lines[committed_lines] == .entry and
                lines[committed_lines].entry.entry_id == transcript_store.tail_entry_id) break;
        } else return flow;
        while (committed_lines > 0 and lines[committed_lines - 1] == .block_separator) {
            committed_lines -= 1;
        }
        if (committed_lines == 0) return flow[0..0];
        var pos: usize = 0;
        var count: usize = 0;
        while (pos < flow.len) : (pos += 1) {
            if (flow[pos] == '\n') {
                count += 1;
                if (count == committed_lines) return flow[0 .. pos + 1];
            }
        }
        return flow;
    }

    fn compatibleCommittedHistoryReplayRange(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        anchor: CommittedTranscriptAnchor,
        target_flow: []const u8,
        target_history_visual_offset: u32,
    ) ?TransitionHistoryReplay {
        if (!self.committedLayoutMatches(anchor)) return null;
        if (self.resize_history_row_delta != null) return null;
        // Every byte up to the slice's end must be what the last frame
        // committed, owed rows included: scrollback cannot change a row once
        // it is written, so a row that is still changing, such as a tool
        // group's count, waits until a frame shows it unchanged. Saved rows
        // owed behind the live view do not change, so they wait for nothing
        // (`tests/tla/flow_ledger/FlowLedger.tla` Completes).
        const committed_flow = flowPrefixBeforeTail(anchor.flow, anchor.retention_identity.lines);
        return compatibleHistoryReplayRange(
            prepared,
            self.layout.cols,
            target_flow,
            committed_flow,
            anchor.history_visual_offset,
            target_history_visual_offset,
        );
    }

    const TransitionAppendBase = struct {
        flow_len: usize,
        history_replay: ?TransitionHistoryReplay = null,
        visual_offset: u32,
        visual_rows: u16,
        cursor_row: u16,
        cursor_col: u16,
        /// The base is the end of the run the shadow proves, laid out on the
        /// frame's own flow, so an append from it ends where that flow ends.
        proven: bool = false,
    };

    /// The kept presentation state the append at `base` can resume from: the
    /// stable anchor's or the recovery receipt's latest one at or before it,
    /// while `target_flow` still holds the bytes it was computed from. A
    /// plain stable base already checked that `target_flow` starts with the
    /// anchor's flow (`resolveTransitionAppendBase`); any other base is
    /// compared here. Without one the append feeds the flow from its start.
    fn keptAppendBoundary(
        self: *const TranscriptRuntime,
        target_flow: []const u8,
        base: TransitionAppendBase,
    ) ?FlowBoundary {
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .recovering => |*receipt| return receipt.flow_boundaries.heldAtOrBefore(receipt.flow, target_flow, base.flow_len, self.layout.cols),
            .invalid => return null,
        };
        const kept = anchor.flow_boundaries.latestAtOrBefore(base.flow_len, self.layout.cols) orelse {
            if (debug_trace.isScopeEnabled("render")) debug_trace.logf("render", "kept boundary none at or before base={d} start={?d} end={?d} anchor_flow={d}", .{
                base.flow_len,
                if (anchor.flow_boundaries.start) |value| value.offset else null,
                if (anchor.flow_boundaries.end) |value| value.offset else null,
                anchor.flow.len,
            });
            return null;
        };
        if (kept.offset > anchor.flow.len or kept.offset > target_flow.len) return null;
        if (!isPlainStableAppendBase(anchor, base) and !std.mem.eql(u8, target_flow[0..kept.offset], anchor.flow[0..kept.offset])) {
            if (debug_trace.isScopeEnabled("render")) debug_trace.logf("render", "kept boundary prefix changed base={d} kept={d} target_flow={d} anchor_flow={d} first_diff={?d}", .{
                base.flow_len,
                kept.offset,
                target_flow.len,
                anchor.flow.len,
                std.mem.findDiff(u8, target_flow[0..kept.offset], anchor.flow[0..kept.offset]),
            });
            return null;
        }
        return kept;
    }

    /// Whether `base` is the stable anchor's own append base, which starts
    /// where the anchor's cursor stands in its flow (`anchorCursorFlowOffset`)
    /// and replays no history: `resolveTransitionAppendBase` already checked
    /// that the target flow starts with the anchor's flow.
    fn isPlainStableAppendBase(anchor: CommittedTranscriptAnchor, base: TransitionAppendBase) bool {
        if (base.history_replay != null) return false;
        const cursor_offset = anchorCursorFlowOffset(anchor) orelse return false;
        return base.flow_len == cursor_offset;
    }

    /// The kept presentation state the projection resume can advance from:
    /// the stable anchor's earliest, while `bytes` still holds the bytes it
    /// was computed from.
    fn keptProjectionSeed(self: *const TranscriptRuntime, bytes: []const u8) ?FlowBoundary {
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .invalid, .recovering => return null,
        };
        // Only the append's own states seed the projection resume, as before
        // the proof kept one. The proof's state is at any visual row, also
        // inside a wrapped line, and a paint resumed from there carries that
        // row's style onto the rows after it (`tests/e2e/ask-presentation.test.ts`
        // "TTY tables on a four-column pane keep their styles and links out
        // of the text after them").
        var append_states = anchor.flow_boundaries;
        append_states.proof = null;
        const kept = append_states.earliest() orelse return null;
        if (kept.cols != self.layout.cols or kept.offset > anchor.flow.len or kept.offset > bytes.len) return null;
        if (!std.mem.eql(u8, bytes[0..kept.offset], anchor.flow[0..kept.offset])) return null;
        return kept;
    }

    /// Inspects only the contiguous trailing provisional tail lines so
    /// frames never scan committed history.
    fn anchorHasProvisionalBlockTail(anchor: CommittedTranscriptAnchor) bool {
        const lines = anchor.retention_identity.lines;
        var i = lines.len;
        while (i > 0) {
            i -= 1;
            switch (lines[i]) {
                .block_separator, .boundary_blank => continue,
                .entry => |entry| {
                    if (entry.entry_id != transcript_store.tail_entry_id) return false;
                    if (entry.entry_class == .assistant_table or entry.entry_class == .assistant_code_block) {
                        return true;
                    }
                },
                else => return false,
            }
        }
        return false;
    }

    /// Whether a stable frame replays history to reach `target_history_visual_offset`.
    /// The plan grants rows past the viewport only when this holds, and the
    /// append base replays them under the same rule, so no frame scrolls rows
    /// that nothing writes.
    fn stableHistoryReplayWanted(
        anchor: CommittedTranscriptAnchor,
        geometry_rebase: bool,
        target_history_visual_offset: u32,
    ) bool {
        return target_history_visual_offset > anchor.history_visual_offset and
            (geometry_rebase or
                anchor.normal_buffer_recovery_pending or
                anchor.history_catchup_pending or
                anchorHasProvisionalBlockTail(anchor));
    }

    /// Whether the shadow shows no character from row `top` to `bottom`.
    fn shadowRowsBlank(self: *const TranscriptRuntime, top: u16, bottom: u16) bool {
        const shadow = self.shadow_vt orelse return false;
        var row = top;
        while (row <= @min(bottom, shadow.rows)) : (row += 1) {
            var col: u16 = 1;
            while (col <= shadow.cols) : (col += 1) {
                const cell = shadow.cellAt(row, col) orelse return false;
                if (cell.codepoint != ' ' and cell.codepoint != 0) return false;
            }
        }
        return true;
    }

    /// The run the shadow proves from `receipt`'s accepted progress, for the
    /// scroll plan, at the transcript area's top. Proves nothing when it
    /// cannot read the shadow.
    fn recoveryRunProven(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        receipt: TranscriptRecoveryReceipt,
    ) u16 {
        const alloc = self.shadow_vt_alloc orelse return 0;
        return self.screenProofRun(alloc, prepared, prepared.bytes, prepared.sourceTotalVisualRows(), receipt.accepted_visual_offset, self.committed_frame_layout.transcript_area.top, std.math.maxInt(u16), receiptKeptStates(&receipt), null) catch 0;
    }

    /// The run the shadow proves from the recovery's accepted progress, as a
    /// frame over `source` in `area` reads it (`recoveryRunProven`); 0 when
    /// the transcript is not recovering. For tests.
    pub fn recoveryRunProvenForTest(
        self: *TranscriptRuntime,
        alloc: Allocator,
        source: *const TranscriptPreparationSource,
        area: render_engine.frame_layout.FrameRect,
    ) !u16 {
        const receipt = switch (self.transcript_commit_state) {
            .recovering => |value| value,
            .invalid, .stable => return 0,
        };
        var metrics: Metrics = .{};
        var prepared = try self.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, source, area);
        defer prepared.deinit(alloc);
        return self.recoveryRunProven(&prepared, receipt);
    }

    /// Whether the shadow shows every row of the stable anchor's committed
    /// view (`stableViewShown`), measured on the anchor's own flow; false
    /// when the transcript is not stable. For tests.
    pub fn stableViewShownForTest(self: *TranscriptRuntime, alloc: Allocator) !bool {
        const anchor = switch (self.transcript_commit_state) {
            .stable => |value| value,
            .invalid, .recovering => return false,
        };
        var source = try self.prepareFullTranscriptViewportSource(alloc, try alloc.dupe(u8, anchor.flow));
        defer source.deinit(alloc);
        var metrics: Metrics = .{};
        var prepared = try self.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, self.committed_frame_layout.transcript_area);
        defer prepared.deinit(alloc);
        return self.stableViewShown(&prepared, anchor);
    }

    /// What the shadow proves when a frame starts, as the plan that seals the
    /// frame reads it: the run of the flow's rows from `first_row` at the
    /// transcript area's top (`screenProofRun`). A value of this one frame;
    /// nothing about the screen is kept for the next.
    const FrameProof = struct {
        first_row: u32 = 0,
        run: u16 = 0,
        area_top: u16 = 0,
        /// The run covers the whole view the stable anchor committed.
        view_shown: bool = false,

        /// The first row a clear before the frame's scroll may erase: the
        /// row under the run, or 0 when nothing is proven
        /// (`tests/tla/screen_proof/ScreenProof.tla` Clears).
        fn clearFloor(self: FrameProof) u16 {
            return if (self.area_top == 0 or self.run == 0) 0 else self.area_top + self.run;
        }
    };

    /// The proof for the frame that `prepared` plans, from the rows after
    /// the ledger: a stable anchor's committed view in its committed area,
    /// or a recovery's accepted progress in `area`, the frame's own. The run
    /// ends at the area's bottom: rows the shadow shows under it are where
    /// the frame may put its footer, so no append may start under them. A
    /// reset frame replays every row and proves none. The presentation state
    /// at the run's first row is saved to `save`, for the next frame's proof.
    fn frameProof(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        target_flow: []const u8,
        area: render_engine.frame_layout.FrameRect,
        save: *?FlowBoundary,
    ) !FrameProof {
        if (self.terminal_reset_pending) return .{};
        switch (self.transcript_commit_state) {
            .invalid => return .{},
            .stable => |anchor| {
                const committed = self.committed_frame_layout.transcript_area;
                // An empty area shows a view of no rows.
                if (committed.isEmpty()) return .{ .view_shown = true };
                const first = committedProjectionVisualOffset(anchor);
                const extends = std.mem.startsWith(u8, target_flow, anchor.flow);
                const flow = if (extends) anchor.flow else target_flow;
                const total = if (extends) anchor.total_visual_rows else prepared.sourceTotalVisualRows();
                const run = try self.screenProofRun(alloc, prepared, flow, total, first, committed.top, committed.height(), anchorKeptStates(&anchor), save);
                return .{
                    .first_row = first,
                    .run = run,
                    .area_top = committed.top,
                    .view_shown = run >= projectionVisualRowsInArea(total, first, committed),
                };
            },
            .recovering => |receipt| {
                if (area.isEmpty()) return .{};
                const first = receipt.accepted_visual_offset;
                const run = try self.screenProofRun(alloc, prepared, target_flow, prepared.sourceTotalVisualRows(), first, area.top, area.height(), receiptKeptStates(&receipt), save);
                return .{ .first_row = first, .run = run, .area_top = area.top };
            },
        }
    }

    /// Whether the shadow, when the frame starts, shows every row of
    /// `anchor`'s view, as the flow the anchor committed lays them out, in the
    /// area of the frame that committed it. While `prepared` extends the
    /// anchor's flow the view is measured on the anchor's own bytes, whose
    /// last row a growing tail continues; after a rewrite, on `prepared`'s.
    fn stableViewShown(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        anchor: CommittedTranscriptAnchor,
    ) bool {
        const alloc = self.shadow_vt_alloc orelse return false;
        const area = self.committed_frame_layout.transcript_area;
        const first = committedProjectionVisualOffset(anchor);
        const extends = std.mem.startsWith(u8, prepared.bytes, anchor.flow);
        const flow = if (extends) anchor.flow else prepared.bytes;
        const total = if (extends) anchor.total_visual_rows else prepared.sourceTotalVisualRows();
        const rows = projectionVisualRowsInArea(total, first, area);
        if (rows == 0) return true;
        const run = self.screenProofRun(alloc, prepared, flow, total, first, area.top, rows, anchorKeptStates(&anchor), null) catch return false;
        return run >= rows;
    }

    /// How many rows of the screen, from `area_top` down and at most
    /// `max_rows`, hold the flow's visual rows from `first_row` on, as `flow` lays them out at the
    /// current width: what the shadow proves when this frame starts
    /// (`screen_proof.run`; `tests/tla/screen_proof/ScreenProof.tla` Trust).
    /// `flow` is the bytes the screen should show, `total_visual_rows` its
    /// rows. The presentation state at `first_row` resumes from the latest
    /// state in `boundaries` at or before it, so the cost follows the rows
    /// since then, not the whole flow; when `save` is given, the state at
    /// `first_row` is saved there for the next frame (`FlowBoundaries.proof`).
    fn screenProofRun(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        flow: []const u8,
        total_visual_rows: u32,
        first_row: u32,
        area_top: u16,
        max_rows: u16,
        kept: ?ProofKeptStates,
        save: ?*?FlowBoundary,
    ) !u16 {
        const cell = prepared.frame_proof orelse
            return self.measureScreenProofRun(alloc, prepared, flow, total_visual_rows, first_row, area_top, max_rows, kept, save);
        if (!cell.measured) try self.measureFrameProof(prepared, cell);
        const measured = cell.proof orelse
            return self.measureScreenProofRun(alloc, prepared, flow, total_visual_rows, first_row, area_top, max_rows, kept, save);
        const kept_run = measured.runFor(flow, first_row, area_top, max_rows, self.layout.cols) orelse
            return self.measureScreenProofRun(alloc, prepared, flow, total_visual_rows, first_row, area_top, max_rows, kept, save);
        const plant_wrong = @import("builtin").is_test and self.test_plant_kept == .wrong_proof;
        const run = if (plant_wrong) (if (kept_run > 0) kept_run - 1 else 1) else kept_run;
        if (save) |slot| if (measured.state) |state| {
            const resume_bytes = try alloc.dupe(u8, state.boundary.resume_bytes);
            if (slot.*) |*old| old.deinit(alloc);
            slot.* = .{ .offset = state.offset, .cols = measured.cols, .resume_bytes = resume_bytes, .cursor_col = state.boundary.cursor_col, .pending_wrap = state.boundary.pending_wrap };
        };
        if (@import("builtin").is_test) {
            // The proof kept for the frame is the one the shadow gives now:
            // nothing wrote to the screen since it was measured. Test builds
            // only, as `source_preparation.prefix_oracle`: the check measures
            // again on every read.
            var again_state: ?FlowBoundary = null;
            defer if (again_state) |*state| state.deinit(alloc);
            const again = try self.measureScreenProofRun(alloc, prepared, flow, total_visual_rows, first_row, area_top, max_rows, kept, &again_state);
            if (again != run) return error.FrameProofKeptStale;
            if (save) |slot| if (again_state) |state| {
                const kept_state = slot.* orelse return error.FrameProofKeptStale;
                if (state.offset != kept_state.offset or state.cursor_col != kept_state.cursor_col or
                    state.pending_wrap != kept_state.pending_wrap or !std.mem.eql(u8, state.resume_bytes, kept_state.resume_bytes))
                {
                    return error.FrameProofKeptStale;
                }
            };
        }
        return run;
    }

    /// `screenProofRun`, measured from the shadow.
    fn measureScreenProofRun(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        flow: []const u8,
        total_visual_rows: u32,
        first_row: u32,
        area_top: u16,
        max_rows: u16,
        kept: ?ProofKeptStates,
        save: ?*?FlowBoundary,
    ) !u16 {
        const shadow = self.shadow_vt orelse return 0;
        var proof_wire = (try self.screenProofWire(alloc, prepared, flow, total_visual_rows, first_row, area_top, max_rows, kept, save)) orelse return 0;
        defer proof_wire.deinit(alloc);
        return screen_proof.run(alloc, shadow, proof_wire.expected(self.frame_presentation), area_top, self.render_requests.shadowStaleFrom());
    }

    /// Measures the screen proof of the frame `prepared` paints into `cell`,
    /// once, for its first reader, so the planner (`stableViewShown`,
    /// `recoveryRunProven`), the retained body and seal (`frameProof`) read
    /// one proof instead of measuring it each. A stable anchor's proof is
    /// its committed view; a recovery's is the run from its accepted
    /// progress down to the screen's last row, which every shorter run
    /// starts with. Measures nothing for a reset frame, which replays every
    /// row and proves none.
    fn measureFrameProof(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        cell: *transcript_painter.FrameProofCell,
    ) !void {
        const alloc = cell.alloc;
        cell.clear();
        cell.measured = true;
        if (self.terminal_reset_pending or self.shadow_vt == null) return;
        const committed = self.committed_frame_layout.transcript_area;
        if (committed.isEmpty()) return;
        var flow: []const u8 = prepared.bytes;
        var total = prepared.sourceTotalVisualRows();
        var first: u32 = 0;
        var max_rows: u16 = std.math.maxInt(u16);
        var kept: ProofKeptStates = undefined;
        switch (self.transcript_commit_state) {
            .invalid => return,
            .stable => |*anchor| {
                first = committedProjectionVisualOffset(anchor.*);
                if (std.mem.startsWith(u8, prepared.bytes, anchor.flow)) {
                    flow = anchor.flow;
                    total = anchor.total_visual_rows;
                }
                max_rows = committed.height();
                kept = anchorKeptStates(anchor);
            },
            .recovering => |*receipt| {
                first = receipt.accepted_visual_offset;
                kept = receiptKeptStates(receipt);
            },
        }
        var state: ?FlowBoundary = null;
        defer if (state) |*value| value.deinit(alloc);
        const run = try self.measureScreenProofRun(alloc, prepared, flow, total, first, committed.top, max_rows, kept, &state);
        cell.proof = .{
            .flow = flow,
            .first_row = first,
            .area_top = committed.top,
            .max_rows = max_rows,
            .cols = self.layout.cols,
            .run = run,
        };
        if (state) |*value| {
            cell.proof.?.state = .{ .offset = value.offset, .boundary = .{
                .resume_bytes = value.resume_bytes,
                .cursor_col = value.cursor_col,
                .pending_wrap = value.pending_wrap,
            } };
            value.resume_bytes = &.{};
        }
    }

    /// The bytes an append writes for the flow's visual rows from
    /// `first_row`, at most `max_rows` and down to the screen's last row:
    /// what the screen shows there if the proof holds (`screenProofRun`).
    /// Null when the shadow cannot be read at this frame's size.
    fn screenProofWire(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        flow: []const u8,
        total_visual_rows: u32,
        first_row: u32,
        area_top: u16,
        max_rows: u16,
        kept: ?ProofKeptStates,
        save: ?*?FlowBoundary,
    ) !?ScreenProofWire {
        const shadow = self.shadow_vt orelse return null;
        const cols = self.layout.cols;
        if (shadow.cols != cols or shadow.rows != self.layout.rows or area_top == 0 or area_top > shadow.rows) return null;
        const rows: u16 = @intCast(@min(@as(u32, @min(max_rows, shadow.rows - area_top + 1)), total_visual_rows -| first_row));
        if (rows == 0) return null;
        const start = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, cols, first_row) orelse return null;
        if (start > flow.len) return null;
        const end = @min(flow.len, transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, cols, first_row + rows) orelse flow.len);
        const cached: ?transcript_painter.KnownControlBoundary = if (kept) |states|
            if (states.boundaries.heldAtOrBefore(states.flow, flow, start, cols)) |boundary| boundary.known() else null
        else
            null;
        // The state at `start` comes from a feed of the flow since the last
        // kept state: all of it right after a resume, until the history
        // catch-up reaches the view and keeps a state there. A frame feeds
        // at most `proof_feed_bytes`, a catch-up frame one slice budget, so
        // it stays short, and a frame that shows input less; a key that
        // comes stops the feed. A frame that does not feed proves
        // nothing and paints the view (`tests/tla/screen_proof/ScreenProof.tla`
        // Trust), as a catch-up frame does anyway.
        const feed_bytes = start - if (cached) |boundary| boundary.offset else 0;
        const feed_budget = if (self.render_requests.input_awaits_frame)
            proof_feed_bytes_with_input
        else if (self.historyCatchupPending())
            history_bytes_per_frame
        else
            proof_feed_bytes;
        if (feed_bytes > feed_budget) return null;
        var at_start = transcript_painter.controlBoundaryAtInterruptible(alloc, flow, cols, start, cached, self.frame_checkpoint) catch |err| switch (err) {
            error.InputPending => return null,
            else => |other| return other,
        };
        defer at_start.deinit(alloc);
        const append = try transcript_painter.prepareResumeDocumentAppend(alloc, flow, cols, start, end, false, .{
            .resume_bytes = at_start.resume_bytes,
            .cursor_col = at_start.cursor_col,
            .pending_wrap = at_start.pending_wrap,
        }, true);
        if (save) |slot| {
            const plant_wrong = @import("builtin").is_test and self.test_plant_kept == .proof_slot;
            const resume_bytes = (if (plant_wrong) std.mem.concat(alloc, u8, &.{ at_start.resume_bytes, "\x1b[7m" }) else alloc.dupe(u8, at_start.resume_bytes)) catch |err| {
                var owned = append;
                owned.deinit(alloc);
                return err;
            };
            if (slot.*) |*old| old.deinit(alloc);
            slot.* = .{ .offset = start, .cols = cols, .resume_bytes = resume_bytes, .cursor_col = at_start.cursor_col, .pending_wrap = at_start.pending_wrap };
        }
        return .{ .append = append, .plain = flow[start..end], .rows = rows };
    }

    /// The presentation states a proof may resume from, with the flow they
    /// were computed in (`FlowBoundaries.heldAtOrBefore`).
    const ProofKeptStates = struct {
        boundaries: *const FlowBoundaries,
        flow: []const u8,
    };

    fn anchorKeptStates(anchor: *const CommittedTranscriptAnchor) ProofKeptStates {
        return .{ .boundaries = &anchor.flow_boundaries, .flow = anchor.flow };
    }

    fn receiptKeptStates(receipt: *const TranscriptRecoveryReceipt) ProofKeptStates {
        return .{ .boundaries = &receipt.flow_boundaries, .flow = receipt.flow };
    }

    /// The rows a screen proof expects (`screenProofWire`).
    const ScreenProofWire = struct {
        append: transcript_painter.PreparedResumeDocumentAppend,
        plain: []const u8,
        rows: u16,

        fn expected(self: *const ScreenProofWire, presentation: render_engine.frame_builder.FramePresentation) screen_proof.Expected {
            return .{ .wire = if (self.append.bytes.len > 0) self.append.bytes else self.plain, .rows = self.rows, .presentation = presentation };
        }

        fn deinit(self: *ScreenProofWire, alloc: Allocator) void {
            self.append.deinit(alloc);
        }
    };

    /// The rows the proof from the recovery's accepted progress expects at
    /// `area`'s top, as a frame over `source` reads them, fed to a grid as
    /// the proof feeds them; null when nothing can be proven. For tests.
    pub fn recoveryProofExpectedForTest(
        self: *TranscriptRuntime,
        alloc: Allocator,
        source: *const TranscriptPreparationSource,
        area: render_engine.frame_layout.FrameRect,
    ) !?vt_emulator.Grid {
        const receipt = switch (self.transcript_commit_state) {
            .recovering => |value| value,
            .invalid, .stable => return null,
        };
        var metrics: Metrics = .{};
        var prepared = try self.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, source, area);
        defer prepared.deinit(alloc);
        var proof_wire = (try self.screenProofWire(alloc, &prepared, prepared.bytes, prepared.sourceTotalVisualRows(), receipt.accepted_visual_offset, area.top, std.math.maxInt(u16), null, null)) orelse return null;
        defer proof_wire.deinit(alloc);
        return try screen_proof.expectedGrid(alloc, self.layout.cols, proof_wire.expected(self.frame_presentation));
    }

    /// The flow's final rows from the first one the terminal does not hold
    /// whole (`firstRowTerminalLacks`), for fx ask's restart after a suspend,
    /// which writes them from the screen's top (FXC-3850).
    pub const LackedRows = struct {
        /// Transcript bytes of the rows, after the presentation state the
        /// first of them starts in. The caller owns them; empty when the
        /// terminal holds every final row.
        bytes: []u8,
        first_row: u32,
    };

    /// The rows the terminal lacks (`LackedRows`). A provisional assistant
    /// tail is never among them: its next update shows it again.
    pub fn lackedRows(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics) !LackedRows {
        var source = try self.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        const final_end = source.finality.assistant_tail_start orelse source.bytes.len;
        const screen: render_engine.frame_layout.FrameRect = .{ .top = 1, .bottom = self.layout.rows };
        var prepared = try self.prepareTranscriptSurfacePaintFromSourceForArea(alloc, metrics, &source, screen);
        defer prepared.deinit(alloc);
        const flow = prepared.bytes;
        const first_row = try self.firstRowTerminalLacks(alloc, &prepared);
        const start = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, self.layout.cols, first_row) orelse flow.len;
        const end = @min(flow.len, final_end);
        if (start >= end) return .{ .bytes = &.{}, .first_row = first_row };
        var at_start = try transcript_painter.controlBoundaryAt(alloc, flow, self.layout.cols, start, null);
        defer at_start.deinit(alloc);
        const bytes = try std.mem.concat(alloc, u8, &.{ at_start.resume_bytes, flow[start..end] });
        return .{ .bytes = bytes, .first_row = first_row };
    }

    /// The first visual row of the flow `prepared` lays out that the
    /// terminal does not hold whole. The rows above it scrolled off the
    /// screen, or show on it cell for cell at or above the cursor, which
    /// nothing written after fx stopped reaches. The screen is the shadow,
    /// or the held screen while a frame's tail is owed (`OwedBytes.held`).
    /// Rows owed behind the view never reached the terminal.
    fn firstRowTerminalLacks(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    ) !u32 {
        const view: struct { first: u32, written: u32 } = switch (self.transcript_commit_state) {
            .invalid => return 0,
            .stable => |anchor| view: {
                const first = committedProjectionVisualOffset(anchor);
                const owed_behind = anchor.history_catchup_pending and anchor.history_visual_offset < first;
                break :view .{ .first = first, .written = if (owed_behind) anchor.history_visual_offset else std.math.maxInt(u32) };
            },
            .recovering => |receipt| .{
                .first = receipt.accepted_visual_offset,
                .written = if (recoveryOwesRows(receipt, receipt.accepted_history_visual_offset, receipt.accepted_visual_offset))
                    receipt.accepted_history_visual_offset
                else
                    std.math.maxInt(u32),
            },
        };
        const held = self.terminal_owed.heldScreen();
        if (held == null and self.terminal_owed.hasOwedFrame()) {
            debug_trace.logf("terminal", "first row the terminal lacks unknown: no held screen for the owed frame; replaying from the view row={d}", .{view.first});
            return @min(view.first, view.written);
        }
        const screen = if (held) |value| &value.grid else self.shadow_vt orelse return 0;
        const behind: u32 = if (held) |value| value.rest_scrolls else 0;
        const stale_from = if (held != null) std.math.maxInt(u16) else self.render_requests.shadowStaleFrom();
        const start = heldViewStart(self.committed_frame_layout.transcript_area.top, view.first, behind, screen.rows) orelse return 0;
        // What fx writes when it stops, an echoed ^Z, and the shell write
        // from the cursor on, so its row counts only when the cursor stands
        // after the row's last character.
        const cursor_row_kept = screen.cursor_col > lastCharacterCol(screen, screen.cursor_row);
        const rows_to_cursor = (screen.cursor_row + @intFromBool(cursor_row_kept)) -| start.screen_row;
        if (rows_to_cursor == 0) return @min(start.flow_row, view.written);
        var wire = (try self.screenProofWire(alloc, prepared, prepared.bytes, prepared.sourceTotalVisualRows(), start.flow_row, start.screen_row, rows_to_cursor, null, null)) orelse
            return @min(start.flow_row, view.written);
        defer wire.deinit(alloc);
        const run = try screen_proof.run(alloc, screen, wire.expected(self.frame_presentation), start.screen_row, stale_from);
        debug_trace.logf("terminal", "first row the terminal lacks row={d} from={d} at_screen_row={d} run={d} behind={d} held={}", .{ @min(start.flow_row + run, view.written), start.flow_row, start.screen_row, run, behind, held != null });
        return @min(start.flow_row + run, view.written);
    }

    /// The column of the last character on `row` of `screen`, or 0 when the
    /// row shows none.
    fn lastCharacterCol(screen: *const vt_emulator.Grid, row: u16) u16 {
        var col = screen.cols;
        while (col > 0) : (col -= 1) {
            const cell = screen.cellAt(row, col) orelse continue;
            if (cell.codepoint != ' ') return col;
        }
        return 0;
    }

    /// Where the flow's rows sit on the terminal's screen, for
    /// `firstRowTerminalLacks`: the top screen row that shows a flow row, and
    /// that row. The frame puts flow row `first` at `area_top`, and the
    /// screen shows each row `behind` rows lower. Null when the screen shows
    /// no flow row yet.
    fn heldViewStart(area_top: u16, first: u32, behind: u32, screen_rows: u16) ?struct { screen_row: u16, flow_row: u32 } {
        const flow_start_row = @as(i64, area_top) + behind - first;
        const screen_row = @max(1, flow_start_row);
        if (screen_row > screen_rows) return null;
        return .{ .screen_row = @intCast(screen_row), .flow_row = @intCast(screen_row - flow_start_row) };
    }

    test "the held screen's flow rows start lower by the rows the owed tail still scrolls" {
        // A full screen whose view starts at row 100 shows it at the top.
        try std.testing.expectEqual(@as(u32, 100), heldViewStart(1, 100, 0, 20).?.flow_row);
        // Five scrolls still owed: the top row shows row 95.
        const behind = heldViewStart(1, 100, 5, 20).?;
        try std.testing.expectEqual(@as(u16, 1), behind.screen_row);
        try std.testing.expectEqual(@as(u32, 95), behind.flow_row);
        // An area under the shell's rows starts where the flow does.
        const below = heldViewStart(3, 0, 2, 20).?;
        try std.testing.expectEqual(@as(u16, 5), below.screen_row);
        try std.testing.expectEqual(@as(u32, 0), below.flow_row);
        // A flow that has not reached the screen shows on no row.
        try std.testing.expectEqual(null, heldViewStart(18, 0, 5, 20));
    }

    /// Where in its flow the stable anchor's cursor stands: the flow's end,
    /// or the line feed before it when the cursor still owes that line end
    /// (`cursor_line_end_owed`). Null when an owed line end has no line feed
    /// in the flow to start before, such as a folded last row.
    fn anchorCursorFlowOffset(anchor: CommittedTranscriptAnchor) ?usize {
        if (!anchor.cursor_line_end_owed) return anchor.flow.len;
        if (anchor.flow.len == 0 or anchor.flow[anchor.flow.len - 1] != '\n') return null;
        return anchor.flow.len - 1;
    }

    fn resolveTransitionAppendBase(
        self: *const TranscriptRuntime,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        scroll_facts: TranscriptScrollFacts,
        target_flow: []const u8,
        target_history_visual_offset: u32,
        proof: FrameProof,
    ) !?TransitionAppendBase {
        // A frame that resets the terminal writes the whole retained flow
        // from the screen's top, so no row the terminal held before the reset
        // is a base for it, from an anchor or a receipt alike
        // (`resolveTransitionTarget`; `tests/tla/flow_ledger/FlowLedger.tla`
        // Replay).
        if (self.terminal_reset_pending) return null;
        switch (self.transcript_commit_state) {
            .stable => |anchor| {
                const replay_from_history = stableHistoryReplayWanted(
                    anchor,
                    scroll_facts.geometry_rebase,
                    target_history_visual_offset,
                );
                // A history replay writes its rows from the transcript top
                // and needs nothing from the screen.
                if (replay_from_history) {
                    const replay = self.compatibleCommittedHistoryReplayRange(
                        prepared,
                        anchor,
                        target_flow,
                        target_history_visual_offset,
                    );
                    if (replay) |history_replay| {
                        return .{
                            .flow_len = history_replay.flow_start,
                            .history_replay = history_replay,
                            .visual_offset = anchor.history_visual_offset,
                            .visual_rows = projectionVisualRowsInArea(
                                anchor.total_visual_rows,
                                anchor.history_visual_offset,
                                self.committed_frame_layout.transcript_area,
                            ),
                            .cursor_row = self.committed_frame_layout.transcript_area.top,
                            .cursor_col = 1,
                        };
                    }
                }
                // The screen proof says whether the screen still holds the
                // anchor's view; it already stops at rows the shadow does
                // not follow (`screen_proof.run`, `shadowStaleFrom`), so no
                // pending invalidation decides it a second time: the plan
                // has granted the rows this append writes (FXC-4207).
                // Never append at `anchor.cursor_row, anchor.cursor_col` while
                // normal-buffer recovery is pending or when the anchor has zero
                // visible rows on screen: after a tail rewrite or shrink, the
                // stored cursor can point into removed rows and cause an invalid
                // scroll plan (`InvalidFrameScrollPlan`).
                const anchor_view_rows = projectionVisualRowsInArea(
                    anchor.total_visual_rows,
                    committedProjectionVisualOffset(anchor),
                    self.committed_frame_layout.transcript_area,
                );
                if (!anchor.normal_buffer_recovery_pending and
                    (anchor_view_rows > 0 or anchor.flow.len == 0) and
                    proof.view_shown and self.committedLayoutMatches(anchor) and
                    target_flow.len >= anchor.flow.len and
                    std.mem.startsWith(u8, target_flow, anchor.flow))
                {
                    // The append starts where the cursor stands in the
                    // flow: before a line end the cursor still owes.
                    const flow_len = anchorCursorFlowOffset(anchor) orelse return null;
                    return .{
                        .flow_len = flow_len,
                        .visual_offset = committedProjectionVisualOffset(anchor),
                        .visual_rows = projectionVisualRowsInArea(
                            anchor.total_visual_rows,
                            committedProjectionVisualOffset(anchor),
                            self.committed_frame_layout.transcript_area,
                        ),
                        .cursor_row = anchor.cursor_row,
                        .cursor_col = anchor.cursor_col,
                    };
                }
            },
            .recovering => |receipt| {
                if (receipt.retention_identity.publication_entries.len > 0 and
                    self.committed_frame_layout.terminal_cols == self.layout.cols and
                    self.committed_frame_layout.terminal_rows == self.layout.rows)
                {
                    const committed_flow = flowPrefixBeforeTail(receipt.flow, receipt.retention_identity.lines);
                    if (compatibleHistoryReplayRange(prepared, self.layout.cols, target_flow, committed_flow, receipt.accepted_history_visual_offset, target_history_visual_offset)) |replay| {
                        return .{
                            .flow_len = replay.flow_start,
                            .history_replay = replay,
                            .visual_offset = receipt.accepted_history_visual_offset,
                            .visual_rows = projectionVisualRowsInArea(receipt.attempt_total_visual_rows, receipt.accepted_history_visual_offset, self.committed_frame_layout.transcript_area),
                            .cursor_row = self.committed_frame_layout.transcript_area.top,
                            .cursor_col = 1,
                        };
                    }
                }
                // The append starts under the run the shadow proves, at the
                // first column of the first row it does not: a scroll then
                // pushes only proven rows, then rows the append itself
                // writes (`tests/tla/screen_proof/ScreenProof.tla` FrameOps).
                // Rows owed behind the view are on no screen, so no append
                // from the progress writes them.
                if (endpointResumable(scroll_facts) and
                    !recoveryOwesRows(receipt, receipt.accepted_history_visual_offset, receipt.accepted_visual_offset) and
                    proof.first_row == receipt.accepted_visual_offset and proof.area_top > 0 and
                    self.committed_frame_layout.terminal_cols == self.layout.cols and
                    self.committed_frame_layout.terminal_rows == self.layout.rows)
                {
                    // The append starts on a screen row. When the run reaches
                    // the screen's last row, as it can with no footer under
                    // the area (fx ask), the append starts at that row and
                    // writes its cells again, and its next line feed scrolls
                    // the screen before any new row lands.
                    if (proof.area_top > self.layout.rows) return null;
                    const run = @min(proof.run, self.layout.rows - proof.area_top);
                    const flow_len = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, self.layout.cols, proof.first_row + run) orelse return null;
                    return .{
                        .flow_len = flow_len,
                        .visual_offset = proof.first_row,
                        .visual_rows = run,
                        .cursor_row = proof.area_top + run,
                        .cursor_col = 1,
                        .proven = true,
                    };
                }
            },
            .invalid => {},
        }
        return null;
    }

    const PlannedHistoryMaterialization = struct {
        visual_offset: u32,
        normal_buffer_recovery_pending: bool,
    };

    fn resolvePlannedHistoryMaterialization(
        source_visual_offset: u32,
        target_visual_offset: u32,
        target_projection_offset: u32,
        document_append_planned: bool,
        recovery_pending: bool,
    ) PlannedHistoryMaterialization {
        if (!recovery_pending) {
            return .{
                .visual_offset = target_visual_offset,
                .normal_buffer_recovery_pending = false,
            };
        }
        if (target_visual_offset <= source_visual_offset) {
            return .{
                .visual_offset = target_visual_offset,
                .normal_buffer_recovery_pending = recovery_pending,
            };
        }
        if (document_append_planned) {
            return .{
                .visual_offset = target_visual_offset,
                .normal_buffer_recovery_pending = recovery_pending and
                    target_visual_offset < target_projection_offset,
            };
        }
        return .{
            .visual_offset = source_visual_offset,
            .normal_buffer_recovery_pending = true,
        };
    }

    test "history offset advances only when transcript bytes are materialized" {
        const deferred = resolvePlannedHistoryMaterialization(
            4,
            12,
            12,
            false,
            true,
        );
        try std.testing.expectEqual(@as(u32, 4), deferred.visual_offset);
        try std.testing.expect(deferred.normal_buffer_recovery_pending);

        const caught_up = resolvePlannedHistoryMaterialization(
            4,
            12,
            12,
            true,
            true,
        );
        try std.testing.expectEqual(@as(u32, 12), caught_up.visual_offset);
        try std.testing.expect(!caught_up.normal_buffer_recovery_pending);

        const bounded = resolvePlannedHistoryMaterialization(
            4,
            8,
            12,
            true,
            true,
        );
        try std.testing.expectEqual(@as(u32, 8), bounded.visual_offset);
        try std.testing.expect(bounded.normal_buffer_recovery_pending);
    }

    fn resolveMaterializedEndpoint(
        target: TransitionTarget,
        append_base: ?TransitionAppendBase,
        projected_flow_end: ?usize,
        target_flow_len: usize,
        transcript_area: render_engine.frame_layout.FrameRect,
    ) MaterializedEndpoint {
        var endpoint: MaterializedEndpoint = .{
            .visual_offset = target.history_visual_offset,
            .visual_rows = projectionVisualRowsInArea(
                target.total_visual_rows,
                target.history_visual_offset,
                transcript_area,
            ),
            .flow_len = projected_flow_end,
        };
        const base = append_base orelse return endpoint;
        const flow_end = projected_flow_end orelse return endpoint;
        if (base.flow_len < flow_end) return endpoint;

        endpoint.flow_len = base.flow_len;
        if (base.flow_len == target_flow_len) {
            endpoint.visual_offset = target.source_endpoint_visual_offset;
            endpoint.visual_rows = projectionVisualRowsInArea(
                target.total_visual_rows,
                target.source_endpoint_visual_offset,
                transcript_area,
            );
        } else {
            endpoint.visual_offset = base.visual_offset;
            endpoint.visual_rows = base.visual_rows;
        }
        return endpoint;
    }

    /// `view_shown` is the frame's `FrameProof.view_shown`: whether the
    /// shadow shows the stable anchor's whole view when the frame starts.
    fn materializedEndpointWithoutAppend(
        self: *const TranscriptRuntime,
        view_shown: bool,
        document_append: render_engine.frame_scroll_plan.FrameDocumentAppend,
        planned: MaterializedEndpoint,
    ) MaterializedEndpoint {
        return switch (self.transcript_commit_state) {
            .stable => |anchor| .{
                .visual_offset = committedProjectionVisualOffset(anchor),
                .visual_rows = projectionVisualRowsInArea(
                    anchor.total_visual_rows,
                    committedProjectionVisualOffset(anchor),
                    self.committed_frame_layout.transcript_area,
                ),
                .flow_len = if (view_shown) anchor.flow.len else null,
            },
            .recovering => |receipt| .{
                .visual_offset = receipt.materialized_visual_offset,
                .visual_rows = receipt.materialized_visual_rows,
                .flow_len = receipt.materialized_flow_len,
            },
            .invalid => if (document_append.isEmpty()) planned else .{
                .visual_offset = 0,
                .visual_rows = 0,
                .flow_len = 0,
            },
        };
    }

    pub fn prepareTranscriptScrollFactsForFrame(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        footer_reservation_changed: bool,
        replay_displaced_footer_history: bool,
    ) !TranscriptScrollFacts {
        switch (self.transcript_commit_state) {
            // Seed the kept state where the last append started, so a
            // projection resume at or after it advances from there instead
            // of feeding the flow from 0.
            .stable => if (prepared.projection_seed == null) {
                if (self.keptProjectionSeed(prepared.bytes)) |kept| {
                    try transcript_painter.seedPreparedPresentationBoundary(alloc, prepared, kept.offset, kept.presentation());
                }
            },
            .invalid, .recovering => {},
        }
        if (prepared.frame_proof) |cell| cell.clear() else prepared.frame_proof = try transcript_painter.FrameProofCell.create(alloc);
        return self.planTranscriptScrollForFrame(
            prepared,
            footer_reservation_changed,
            replay_displaced_footer_history,
        );
    }

    pub fn resolveTranscriptTransitionTargetForFrame(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        source: *const TranscriptPreparationSource,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        scroll_facts: TranscriptScrollFacts,
        destructive_invalidation: bool,
        activity_overlay_active: bool,
    ) !ResolvedTranscriptTarget {
        return self.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            source,
            prepared,
            target_layout,
            target_layout.transcript_area,
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            activity_overlay_active,
        );
    }

    pub fn resolveTranscriptTransitionTargetForFrameInArea(
        self: *const TranscriptRuntime,
        alloc: Allocator,
        source: *const TranscriptPreparationSource,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        projection_area: render_engine.frame_layout.FrameRect,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        scroll_facts: TranscriptScrollFacts,
        destructive_invalidation: bool,
        activity_overlay_active: bool,
    ) !ResolvedTranscriptTarget {
        const target_area = target_layout.transcript_area;
        if (target_area.isEmpty() != projection_area.isEmpty() or
            (!target_area.isEmpty() and
                (projection_area.top != target_area.top or
                    projection_area.bottom > target_area.bottom)))
        {
            return error.InvalidTranscriptTransition;
        }
        try scroll_plan.validate(self.layout.rows);
        if (scroll_plan.requested_inline_advance_rows != scroll_facts.planned_rows) {
            return error.InvalidFrameScrollPlan;
        }
        if (@import("builtin").is_test and scroll_facts.scroll_past_flow) return error.FrameScrollPastFlow;
        const accepted = acceptedTranscriptRows(
            scroll_plan,
            scroll_plan.terminal_scroll_rows,
            scroll_facts.resize_reflow_rows,
            scroll_facts.semantic_rows,
            scroll_facts.semantic_progress_rows,
        );
        const target = self.resolveTransitionTarget(
            alloc,
            source.bytes,
            prepared,
            target_layout,
            projection_area,
            scroll_plan,
            scroll_facts,
            accepted.semantic_rows,
            accepted.semantic_progress_rows,
            destructive_invalidation,
            activity_overlay_active,
        ) catch |err| {
            const normal_buffer_recovery_pending = switch (self.transcript_commit_state) {
                .stable => |anchor| anchor.normal_buffer_recovery_pending,
                .recovering => |receipt| receipt.normal_buffer_recovery_pending,
                .invalid => false,
            };
            debug_trace.logf(
                "scroll",
                "transcript_target_resolution_failed err={s} source_compatible={s} geometry_rebase={s} recovery_rebase={s} normal_buffer_recovery_pending={s} target_visual_offset={d}",
                .{
                    @errorName(err),
                    if (scroll_facts.source_compatible) "true" else "false",
                    if (scroll_facts.geometry_rebase) "true" else "false",
                    if (scroll_facts.recovery_rebase) "true" else "false",
                    if (normal_buffer_recovery_pending) "true" else "false",
                    scroll_facts.target_visual_offset,
                },
            );
            diagnostics.recordRenderEvent(
                .transition,
                "target_failed err={s} compatible={} geometry={} recovery={} restore={} target={d}",
                .{
                    @errorName(err),
                    scroll_facts.source_compatible,
                    scroll_facts.geometry_rebase,
                    scroll_facts.recovery_rebase,
                    normal_buffer_recovery_pending,
                    scroll_facts.target_visual_offset,
                },
            );
            return err;
        };
        if (!projection_area.isEmpty() and
            target.selection.last_visible_row > projection_area.bottom)
        {
            debug_trace.logf(
                "scroll",
                "transcript_target_outside_candidate last_visible={d} target_area={d}..{d} body_disposition={s}",
                .{
                    target.selection.last_visible_row,
                    projection_area.top,
                    projection_area.bottom,
                    @tagName(target.body_disposition),
                },
            );
            return error.InvalidTranscriptTransition;
        }
        return .{
            .target = target,
            .target_layout = target_layout,
            .scroll_plan = scroll_plan,
            .scroll_facts = scroll_facts,
            .accepted = accepted,
            .destructive_invalidation = destructive_invalidation,
            .activity_overlay_active = activity_overlay_active,
        };
    }

    pub fn finalizeTranscriptTransitionForFrame(
        self: *TranscriptRuntime,
        alloc: Allocator,
        source: *TranscriptPreparationSource,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
        plan: *render_engine.paint_plan.PaintPlan,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        footer_reservation_changed: bool,
        replay_displaced_footer_history: bool,
    ) !TranscriptTransition {
        const scroll_facts = try self.prepareTranscriptScrollFactsForFrame(
            alloc,
            prepared,
            footer_reservation_changed,
            replay_displaced_footer_history,
        );
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.committed_frame_layout.transcript_area,
            plan.invalidation,
        );
        const resolved = try self.resolveTranscriptTransitionTargetForFrame(
            alloc,
            source,
            prepared,
            target_layout,
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            plan.activity == .overlay_entry,
        );
        resolved.applyToPaintPlan(plan);
        return self.sealTranscriptTransition(
            alloc,
            source,
            prepared,
            plan,
            resolved,
        );
    }

    pub fn sealTranscriptTransition(
        self: *TranscriptRuntime,
        alloc: Allocator,
        source: *TranscriptPreparationSource,
        prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
        plan: *const render_engine.paint_plan.PaintPlan,
        resolved: ResolvedTranscriptTarget,
    ) !TranscriptTransition {
        try resolved.scroll_plan.validate(self.layout.rows);
        const plan_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan.*);
        if (!std.meta.eql(plan_layout, resolved.target_layout) or
            !std.meta.eql(plan.viewport, resolved.target.selection) or
            (plan.activity == .overlay_entry) != resolved.activity_overlay_active)
        {
            return error.InvalidTranscriptTransition;
        }
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.committed_frame_layout.transcript_area,
            plan.invalidation,
        );
        if (destructive_invalidation != resolved.destructive_invalidation) {
            return error.InvalidTranscriptTransition;
        }
        switch (resolved.target.body_disposition) {
            .paint => if (!std.meta.eql(prepared.selection, resolved.target.selection) or
                prepared.cursor.cursor_row != resolved.target.cursor_row or
                prepared.cursor.cursor_col != resolved.target.cursor_col)
            {
                return error.InvalidTranscriptTransition;
            },
            .retain_committed => |retained| {
                const anchor = switch (self.transcript_commit_state) {
                    .stable => |value| value,
                    .invalid, .recovering => return error.InvalidTranscriptTransition,
                };
                if (!std.meta.eql(anchor.selection, resolved.target.selection) or
                    anchor.cursor_row != resolved.target.cursor_row or
                    anchor.cursor_col != resolved.target.cursor_col or
                    anchor.occupied_last_row != retained.occupied_last_row)
                {
                    return error.InvalidTranscriptTransition;
                }
            },
        }
        const borrows_full_page = self.borrowsInstalledFullTranscriptSource(source);
        const borrows_source = borrows_full_page;
        const scroll_plan = resolved.scroll_plan;
        const scroll_facts = resolved.scroll_facts;
        const accepted = resolved.accepted;
        const target_layout = resolved.target_layout;
        var target = resolved.target;
        const source_diagnostic = self.transcriptCommitDiagnostic();
        debug_trace.logf(
            "scroll",
            "transcript_transition_finalize source_state={s} body_disposition={s} source_start={d} target_start={d} source_visual_offset={d} target_visual_offset={d} target_history_visual_offset={d} target_cursor={d},{d} source_layout_id={x} target_layout_id={x}",
            .{
                @tagName(source_diagnostic.state),
                @tagName(target.body_disposition),
                source_diagnostic.stable_start_line orelse 0,
                target.selection.start_line,
                source_diagnostic.visual_offset,
                target.visual_offset,
                target.history_visual_offset,
                target.cursor_row,
                target.cursor_col,
                source_diagnostic.layout_id,
                target_layout.layout_id,
            },
        );

        var target_cache: std.ArrayList(u8) = .empty;
        errdefer target_cache.deinit(alloc);
        const target_cache_start =
            transcript_store.cappedTailStart(source.bytes, self.notebook.max_transcript_bytes);
        const target_cache_bytes = source.bytes[target_cache_start..];
        const target_cache_origin_untrimmed =
            source.cache_origin_untrimmed and target_cache_start == 0;
        // A frame whose transcript did not change copies none of it.
        const target_cache_unchanged = borrows_source or
            (self.notebook.transcript_cache_origin_untrimmed == target_cache_origin_untrimmed and
                std.mem.eql(u8, self.notebook.transcript.items, target_cache_bytes));
        if (!target_cache_unchanged) {
            try target_cache.ensureTotalCapacityPrecise(
                alloc,
                @max(target_cache_bytes.len, self.notebook.transcript.capacity),
            );
            try target_cache.appendSlice(alloc, target_cache_bytes);
        }
        var transition_replaceable_last_line = prepared.replaceable_last_line;
        var transition_replaceable_start = prepared.replaceable_start;
        if (transition_replaceable_last_line) {
            if (target_cache_bytes.len == 0 or
                prepared.replaceable_start >= source.bytes.len)
            {
                transition_replaceable_last_line = false;
                transition_replaceable_start = 0;
            } else if (prepared.replaceable_start > target_cache_start) {
                transition_replaceable_start =
                    prepared.replaceable_start - target_cache_start;
            } else {
                transition_replaceable_start = 0;
            }
        }

        var retention_identity = try source_preparation.RetentionIdentity.capture(self, alloc, source);
        errdefer retention_identity.deinit(alloc);

        // A shared source lends its text to the committed flow, so the next
        // frame's prefix checks compare the same memory.
        var target_flow = source.bytes;
        var target_flow_owner: FlowOwner = if (borrows_source)
            .borrowed
        else if (source.shared) |shared|
            .{ .shared = shared.retain() }
        else
            .owned;
        errdefer target_flow_owner.free(alloc, target_flow);
        if (target_flow_owner == .owned) source.bytes = &.{};
        var presentation_flow: []u8 = &.{};
        var presentation_flow_owner: FlowOwner = .owned;
        errdefer presentation_flow_owner.free(alloc, presentation_flow);

        const folded_summary_indices = if (!borrows_source and source.shared != null)
            try alloc.dupe(usize, source.folded_summary_indices)
        else
            source.folded_summary_indices;
        if (!borrows_source and source.shared == null) source.folded_summary_indices = &.{};
        errdefer if (!borrows_source and folded_summary_indices.len > 0) {
            alloc.free(folded_summary_indices);
        };
        const source_row_provenance: []const transcript_blocks.RowProvenance =
            switch (target.body_disposition) {
                .paint => prepared.row_provenance.items,
                .retain_committed => switch (self.transcript_commit_state) {
                    .invalid => &.{},
                    .stable => |anchor| anchor.row_provenance,
                    .recovering => |receipt| receipt.row_provenance,
                },
            };
        const row_provenance = try alloc.dupe(
            transcript_blocks.RowProvenance,
            source_row_provenance,
        );
        errdefer if (row_provenance.len > 0) alloc.free(row_provenance);

        var proof_boundary: ?FlowBoundary = null;
        errdefer if (proof_boundary) |*boundary| boundary.deinit(alloc);
        const proof = try self.frameProof(alloc, prepared, target_flow, target_layout.transcript_area, &proof_boundary);
        const append_base = try self.resolveTransitionAppendBase(
            prepared,
            scroll_facts,
            target_flow,
            target.history_visual_offset,
            proof,
        );
        const append_is_history_replay = if (append_base) |base|
            base.history_replay != null
        else
            false;
        if (comptime @import("builtin").is_test) if (append_base) |base| switch (self.transcript_commit_state) {
            .stable => |anchor| if (base.history_replay == null and anchor.cursor_line_end_owed and base.flow_len + 1 == anchor.flow.len) {
                self.test_append_bases_at_owed_line_end += 1;
            },
            .invalid, .recovering => {},
        };

        const base_proven = if (append_base) |base| base.proven else false;
        const source_flow_end_exact = switch (self.transcript_commit_state) {
            .recovering => |receipt| base_proven or receipt.materialized_flow_len != null or receipt.materialized_flow_at_visual_row,
            .invalid, .stable => true,
        };
        const natural_projected_flow_end: ?usize = if (target.projection_staged)
            target.staged_flow_end
        else if (source_flow_end_exact)
            target_flow.len
        else
            null;
        const held_projected_flow_end: ?usize = if (target.hold_staged)
            if (append_base) |base| held: {
                const base_visual_end = base.visual_offset + base.visual_rows;
                const target_base_flow_end =
                    transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
                        prepared,
                        self.layout.cols,
                        base_visual_end,
                    ) orelse break :held null;
                if (target_base_flow_end < base.flow_len) break :held null;
                // Target growth can terminate the committed line at its byte
                // endpoint. Charge that cursor movement before advancing into
                // the final rows this frame may release.
                const drift = walkText(
                    1,
                    base.cursor_col,
                    target_flow[base.flow_len..target_base_flow_end],
                    self.layout.cols,
                ).end_row - 1;
                if (drift > accepted.semantic_progress_rows) break :held base.flow_len;
                break :held transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(
                    prepared,
                    self.layout.cols,
                    base_visual_end + accepted.semantic_progress_rows - drift,
                );
            } else null
        else
            null;
        const projected_flow_end: ?usize = if (append_base) |base|
            if (base.history_replay) |replay|
                replay.flow_end
            else
                held_projected_flow_end orelse natural_projected_flow_end
        else
            natural_projected_flow_end;
        var document_append = render_engine.frame_scroll_plan.FrameDocumentAppend{};
        var document_append_bytes: []u8 = &.{};
        var append_pending_wrap = false;
        var flow_boundaries: FlowBoundaries = .{ .proof = proof_boundary };
        proof_boundary = null;
        errdefer flow_boundaries.deinit(alloc);
        errdefer if (document_append_bytes.len > 0) {
            alloc.free(document_append_bytes);
        };
        if (plan.reset_terminal and !self.flowStartsUnwritten()) {
            // The replay's last row lands where the frame paints the view's
            // last row; the cursor may stay on that row (the area's last), so
            // it does not say how far the replay moves down (FXC-3766).
            const replay = try transcript_painter.prepareResetReplayDocumentWithSkip(
                self,
                alloc,
                target_flow,
                prepared.sourceVisibleLines(),
                prepared.sourceVisualRows(),
                prepared.cursor.last_row_ended,
                target_layout.terminal_rows -| target.selection.last_visible_row,
                target_layout.terminal_rows,
            );
            if (comptime @import("builtin").is_test) {
                if (replay.ends_last_line and target.cursor_row == target.selection.last_visible_row) self.test_replays_ending_on_area_bottom += 1;
            }
            document_append_bytes = replay.bytes;
            document_append = .{
                .bytes = replay.document(),
                .start_row = 1,
                .start_col = 1,
                .reset_replay = true,
                .skip = replay.skip,
            };
            debug_trace.logf(
                "scroll",
                "document_append_plan raw_bytes={d} wire_bytes={d} start={d},{d} source_visual_offset={d} target_visual_offset={d} planned_scroll_rows={d}",
                .{
                    target_flow.len,
                    document_append.bytes.len,
                    document_append.start_row,
                    document_append.start_col,
                    0,
                    target.visual_offset,
                    scroll_plan.terminal_scroll_rows,
                },
            );
        } else if (append_base != null and
            (!scroll_facts.recovery_rebase or append_is_history_replay) and
            !scroll_facts.recovery_projection_deferred and
            (if (append_is_history_replay)
                accepted.semantic_rows > 0
            else
                accepted.semantic_progress_rows > 0) and
            projected_flow_end != null and
            projected_flow_end.? > append_base.?.flow_len and
            scroll_plan.terminal_scroll_rows > 0)
        {
            const base = append_base.?;
            const raw_append =
                target_flow[base.flow_len..projected_flow_end.?];
            const known = self.keptAppendBoundary(target_flow, base);
            if (known == null and debug_trace.isScopeEnabled("render")) debug_trace.logf("render", "append boundary fed from start state={s} kept={} base={d} replay={}", .{
                @tagName(self.transcript_commit_state),
                switch (self.transcript_commit_state) {
                    .stable => |anchor| !anchor.flow_boundaries.isEmpty(),
                    .recovering => |receipt| !receipt.flow_boundaries.isEmpty(),
                    .invalid => false,
                },
                base.flow_len,
                base.history_replay != null,
            });
            var start = try transcript_painter.controlBoundaryAt(
                alloc,
                target_flow,
                self.layout.cols,
                base.flow_len,
                if (known) |value| value.known() else null,
            );
            defer start.deinit(alloc);
            var prepared_append = try transcript_painter.prepareResumeDocumentAppend(
                alloc,
                target_flow,
                self.layout.cols,
                base.flow_len,
                projected_flow_end.?,
                target.projection_staged,
                .{
                    .resume_bytes = start.resume_bytes,
                    .cursor_col = start.cursor_col,
                    .pending_wrap = start.pending_wrap,
                },
                true,
            );
            defer prepared_append.deinit(alloc);
            append_pending_wrap = prepared_append.start_pending_wrap;
            document_append_bytes = prepared_append.bytes;
            prepared_append.bytes = &.{};
            const start_kept: FlowBoundary = .{
                .offset = base.flow_len,
                .cols = self.layout.cols,
                .resume_bytes = start.resume_bytes,
                .cursor_col = start.cursor_col,
                .pending_wrap = start.pending_wrap,
            };
            if (base.history_replay != null) flow_boundaries.replay = start_kept else flow_boundaries.start = start_kept;
            start.resume_bytes = &.{};
            flow_boundaries.end = .{
                .offset = projected_flow_end.?,
                .cols = self.layout.cols,
                .resume_bytes = prepared_append.endpoint_resume_bytes,
                .cursor_col = prepared_append.endpoint_cursor_col,
                .pending_wrap = prepared_append.endpoint_pending_wrap,
            };
            prepared_append.endpoint_resume_bytes = &.{};
            document_append = .{
                .bytes = if (document_append_bytes.len > 0)
                    document_append_bytes
                else
                    raw_append,
                .start_row = base.cursor_row,
                .start_col = base.cursor_col,
                // A staged projection may already place the endpoint on the next row.
                .start_pending_wrap = base.history_replay == null and
                    base.cursor_col == self.layout.cols and append_pending_wrap,
                .clear = if (base.history_replay) |replay|
                    .{ .rows = replay.clear_rows }
                else
                    .remainder,
            };
            debug_trace.logf(
                "scroll",
                "document_append_plan raw_bytes={d} wire_bytes={d} start={d},{d} source_visual_offset={d} target_visual_offset={d} planned_scroll_rows={d}",
                .{
                    raw_append.len,
                    document_append.bytes.len,
                    document_append.start_row,
                    document_append.start_col,
                    base.visual_offset,
                    target.visual_offset,
                    scroll_plan.terminal_scroll_rows,
                },
            );
        }
        const source_history_visual_offset = switch (self.transcript_commit_state) {
            .invalid => 0,
            .stable => |anchor| anchor.history_visual_offset,
            .recovering => |receipt| receipt.accepted_history_visual_offset,
        };
        const planned_history = resolvePlannedHistoryMaterialization(
            source_history_visual_offset,
            target.history_visual_offset,
            target.visual_offset,
            plan.reset_terminal or !document_append.isEmpty(),
            target.normal_buffer_recovery_pending,
        );
        if (planned_history.visual_offset != target.history_visual_offset) {
            debug_trace.logf(
                "scroll",
                "transcript_history_materialization_deferred source_visual_offset={d} target_visual_offset={d}",
                .{ source_history_visual_offset, target.history_visual_offset },
            );
        }
        target.history_visual_offset = planned_history.visual_offset;
        target.normal_buffer_recovery_pending =
            planned_history.normal_buffer_recovery_pending;
        var materialized = resolveMaterializedEndpoint(
            target,
            append_base,
            if (append_is_history_replay) natural_projected_flow_end else projected_flow_end,
            target_flow.len,
            target_layout.transcript_area,
        );
        if (!borrows_source and target.projection_staged and retention_identity.publication_entries.len > 0) {
            const prefix_end = @max(target.staged_flow_end orelse target_flow.len, source.publication_owned_end);
            if (prefix_end < target_flow.len) {
                const prefix = try alloc.dupe(u8, target_flow[0..prefix_end]);
                errdefer alloc.free(prefix);
                target.total_visual_rows = try retention_identity.retainPrefix(alloc, self.notebook.entries.items, prefix, self.layout.cols);
                presentation_flow = target_flow;
                presentation_flow_owner = target_flow_owner;
                target_flow = prefix;
                target_flow_owner = .owned;
                if (materialized.flow_len) |len| materialized.flow_len = @min(len, prefix_end);
                materialized.visual_rows = @intCast(@min(materialized.visual_rows, target.total_visual_rows -| materialized.visual_offset));
            }
        }
        if (!scroll_facts.source_compatible or scroll_facts.geometry_rebase or
            scroll_facts.recovery_rebase or scroll_plan.terminal_scroll_rows > 0 or plan.reset_terminal)
        {
            const before = self.transcriptCommitDiagnostic();
            diagnostics.recordRenderEvent(
                .transition,
                "prepared view={d}->{d} history={d}->{d} start={d}->{d} rows={d}->{d} bytes={d}->{d} compatible={} geometry={} rebase={} hold={} restore={} catchup={} append={d}@{d},{d} scroll={d} reset={} body={d}..{d} footer={d}..{d}",
                .{ before.visual_offset, target.visual_offset, before.history_visual_offset, target.history_visual_offset, before.stable_start_line orelse 0, target.selection.start_line, before.total_visual_rows, target.total_visual_rows, before.source_bytes, target_flow.len, scroll_facts.source_compatible, scroll_facts.geometry_rebase, scroll_facts.recovery_rebase, target.hold_staged, target.normal_buffer_recovery_pending, target.history_catchup_pending, document_append.bytes.len, document_append.start_row, document_append.start_col, scroll_plan.terminal_scroll_rows, plan.reset_terminal, target_layout.transcript_area.top, target_layout.transcript_area.bottom, target_layout.footer_area.top, target_layout.footer_area.bottom },
            );
        }
        return .{
            .scroll_plan = scroll_plan,
            .document_append = document_append,
            .document_append_bytes = document_append_bytes,
            .history_settle_pending = !self.fullTranscriptActive() and
                ((scroll_facts.recovery_rebase and
                    self.finalityReleasableOffset(
                        prepared,
                        target.history_visual_offset,
                        scroll_facts.target_visual_offset,
                    ) > target.history_visual_offset) or
                    // Rows are still owed above the live view: the next frame
                    // writes the next slice. Only a frame that moved history,
                    // or one that recovers from a frame the terminal took
                    // part of, asks, so a debt no frame can move waits for a
                    // change (`tests/tla/flow_ledger/FlowLedger.tla`
                    // NoBusyFrames, Completes).
                    // A frame that held them back for input asks too, so the
                    // fill goes on without another key (KeyBeforeSlices).
                    (target.history_catchup_pending and
                        (scroll_facts.semantic_rows > 0 or
                            self.transcript_commit_state == .recovering or
                            self.render_requests.input_awaits_frame))),
            .resize_reflow_rows = scroll_facts.resize_reflow_rows,
            .semantic_rows = scroll_facts.semantic_rows,
            .semantic_progress_rows = scroll_facts.semantic_progress_rows,
            .recovery_rebase = scroll_facts.recovery_rebase,
            .recovery_progress_compatible = scroll_facts.recovery_progress_compatible,
            .recovery_tracks_semantic_progress = scroll_facts.recovery_tracks_semantic_progress,
            .recovery_projection_deferred = scroll_facts.recovery_projection_deferred,
            .history_behind_live_view = scroll_facts.history_behind_live_view,
            .body_disposition = target.body_disposition,
            .target_flow = target_flow,
            .presentation_flow = presentation_flow,
            .presentation_flow_owner = presentation_flow_owner,
            .retention_identity = retention_identity,
            .target_flow_owner = target_flow_owner,
            .borrows_full_page = borrows_full_page,
            .flow_boundaries = flow_boundaries,
            .clear_floor = proof.clearFloor(),
            .target_cache = target_cache,
            .target_cache_unchanged = target_cache_unchanged,
            .target_cache_origin_untrimmed = target_cache_origin_untrimmed,
            .folded_summary_indices = folded_summary_indices,
            .target_layout = target_layout,
            .selection = target.selection,
            .visual_offset = target.visual_offset,
            .history_visual_offset = target.history_visual_offset,
            .source_endpoint_visual_offset = target.source_endpoint_visual_offset,
            .total_visual_rows = target.total_visual_rows,
            .materialized = materialized,
            .materialized_without_append = self.materializedEndpointWithoutAppend(
                proof.view_shown,
                document_append,
                materialized,
            ),
            .cursor_row = target.cursor_row,
            .cursor_col = target.cursor_col,
            .cursor_line_end_owed = target.cursor_line_end_owed,
            .replaceable_last_line = transition_replaceable_last_line,
            .replaceable_start = transition_replaceable_start,
            .replaceable_row = prepared.cursor.replaceable_row,
            .trace_transcript_frame = prepared.trace_transcript_frame,
            .trace_visible_rows = prepared.trace_visible_rows,
            .measured_history_origin = target.measured_history_origin,
            .row_provenance = row_provenance,
            .normal_buffer_recovery_pending = target.normal_buffer_recovery_pending,
            .history_catchup_pending = target.history_catchup_pending,
        };
    }

    pub fn consumeTranscriptTransition(
        self: *TranscriptRuntime,
        alloc: Allocator,
        transition: *TranscriptTransition,
        result: render_engine.terminal_diff.FrameCommitResult,
    ) void {
        const scroll_commit = result.scrollCommit(transition.scroll_plan);
        self.consumeTranscriptTransitionWithCommit(alloc, transition, result, scroll_commit);
    }

    pub fn consumeFrameScrollCommit(
        self: *TranscriptRuntime,
        alloc: Allocator,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        result: render_engine.terminal_diff.FrameCommitResult,
        transition: ?*TranscriptTransition,
    ) void {
        const before = self.transcriptCommitDiagnostic();
        const before_recovery_pending = self.normalBufferRecoveryPending();
        const before_history_catchup_pending = self.historyCatchupPending();
        const terminal_reset_commit =
            result.is_committed() and self.terminal_reset_pending;
        const scroll_commit = result.scrollCommit(scroll_plan);
        self.ackPreservedRowReleaseCommit(scroll_plan, scroll_commit);
        if (transition) |value| {
            std.debug.assert(std.meta.eql(scroll_plan, value.scroll_plan));
            self.consumeTranscriptTransitionWithCommit(alloc, value, result, scroll_commit);
        }
        self.recordRenderCommit(
            before,
            before_recovery_pending,
            before_history_catchup_pending,
            scroll_plan,
            result,
            terminal_reset_commit,
        );
    }

    fn commitCompactToolRows(self: *TranscriptRuntime, rows: []const transcript_blocks.RowProvenance) void {
        for (rows) |row| {
            if (row.source != .entry or row.source.entry.projection_part != .group_child) continue;
            const detail = self.toolDetailPtr(row.source.entry.entry_id) orelse continue;
            // A pending local tool request (`streaming` before execution) stays
            // separate only while pending; do not pin `compact_row_shown` until
            // execution starts so completed calls keep final compact grouping.
            if (detail.origin != .live or detail.compact_row_shown or (detail.streaming and detail.outcome == null and !detail.provider_executed)) continue;
            detail.compact_row_shown = true;
            derived.noteEntryId(&self.notebook, detail.entry_id);
        }
    }

    fn recordRenderCommit(
        self: *const TranscriptRuntime,
        before: TranscriptCommitDiagnostic,
        before_recovery_pending: bool,
        before_history_catchup_pending: bool,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        result: render_engine.terminal_diff.FrameCommitResult,
        reset: bool,
    ) void {
        const after = self.transcriptCommitDiagnostic();
        // Idle animation and same-row token paints must not evict the transitions
        // that explain a jump before the user can request a trace.
        if (result.is_committed() and !result.full_repaint and !reset and
            scroll_plan.terminal_scroll_rows == 0 and
            before.state == after.state and
            before.visual_offset == after.visual_offset and
            before.history_visual_offset == after.history_visual_offset and
            before.total_visual_rows == after.total_visual_rows and
            before.layout_id == after.layout_id and
            before_recovery_pending == self.normalBufferRecoveryPending() and
            before_history_catchup_pending == self.historyCatchupPending()) return;

        diagnostics.recordRenderEvent(
            .commit,
            "state={s}->{s} result={s} view={d}->{d} history={d}->{d} rows={d}->{d} layout={x}->{x} terminal={d}x{d} cursor={d},{d} planned_scroll={d} accepted_scroll={d} bytes={d} repaint={} reset={} recovery={}->{} catchup={}->{}",
            .{ @tagName(before.state), @tagName(after.state), @tagName(result.state()), before.visual_offset, after.visual_offset, before.history_visual_offset, after.history_visual_offset, before.total_visual_rows, after.total_visual_rows, before.layout_id, after.layout_id, self.layout.cols, self.layout.rows, result.committed_cursor_row, result.committed_cursor_col, scroll_plan.terminal_scroll_rows, result.terminal_scroll_rows_applied(), result.bytes_written, result.full_repaint, reset, before_recovery_pending, self.normalBufferRecoveryPending(), before_history_catchup_pending, self.historyCatchupPending() },
        );
    }

    fn consumeTranscriptTransitionWithCommit(
        self: *TranscriptRuntime,
        alloc: Allocator,
        transition: *TranscriptTransition,
        result: render_engine.terminal_diff.FrameCommitResult,
        scroll_commit: render_engine.frame_scroll_plan.FrameScrollCommit,
    ) void {
        std.debug.assert(!transition.consumed);
        const commit = resolveTranscriptTransitionCommit(transition, result, scroll_commit);
        if (commit.accepted.resize_reflow_rows > 0 and transition.measured_history_origin != null) {
            debug_trace.logf(
                "resize",
                "measured_history_endpoint_commit rows={d} before={s} after={s}",
                .{
                    commit.accepted.resize_reflow_rows,
                    if (transition.measured_history_origin.?.endpoint != null) "exact" else "unavailable",
                    if (commit.committed_measured_history_origin.?.endpoint != null) "exact" else "unavailable",
                },
            );
        }

        if (result.is_committed()) {
            self.committed_frame_layout = transition.target_layout;
        }

        if (transition.borrows_full_page) {
            transition.target_flow = &.{};
            transition.folded_summary_indices = &.{};
            transition.consumed = true;
            debug_trace.logf(
                "scroll",
                "transcript_transition_commit state=full_page_borrowed",
                .{},
            );
            return;
        }

        self.publication_projection_invalid = !result.is_committed() and transition.retention_identity.publication_entries.len > 0;
        std.debug.assert(transition.target_flow_owner != .borrowed);
        if (commit.stable) {
            if (transition.body_disposition == .paint and !self.fullTranscriptActive()) {
                self.commitCompactToolRows(transition.row_provenance);
            }
            var previous_cache: std.ArrayList(u8) = .empty;
            if (!transition.target_cache_unchanged) {
                previous_cache = self.notebook.transcript;
                self.notebook.transcript = transition.target_cache;
                transition.target_cache = .empty;
                self.notebook.transcript_cache_origin_untrimmed =
                    transition.target_cache_origin_untrimmed;
            }
            const target_has_content = transition.target_flow.len > 0;
            const retained_body = transition.body_disposition == .retain_committed;

            const summary_count = @min(
                self.notebook.folded_command_blocks.items.len,
                transition.folded_summary_indices.len,
            );
            for (self.notebook.folded_command_blocks.items[0..summary_count], 0..) |*block, index| {
                block.summary_transcript_index = transition.folded_summary_indices[index];
            }

            const stable_flow = transition.target_flow;
            const stable_flow_owner = transition.target_flow_owner;
            transition.target_flow = &.{};
            transition.target_flow_owner = .owned;

            var previous_state = self.transcript_commit_state;
            if (@import("builtin").optimize == .debug) switch (previous_state) {
                .recovering => |receipt| std.debug.assert(transition.history_catchup_pending or
                    !self.recoveryPassesOwnRows(receipt, transition.history_visual_offset, transition.visual_offset)),
                .stable, .invalid => {},
            };
            // A restore with nothing owed has nothing left to write, and
            // would only ask for frame after frame
            // (`tests/tla/flow_ledger/FlowLedger.tla` NoBusyFrames).
            const restore_pending = transition.normal_buffer_recovery_pending and
                transition.history_visual_offset < transition.visual_offset;
            self.transcript_commit_state = .{ .stable = .{
                .selection = transition.selection,
                .visual_offset = transition.visual_offset,
                .history_visual_offset = transition.history_visual_offset,
                .total_visual_rows = transition.total_visual_rows,
                .flow = stable_flow,
                .flow_owner = stable_flow_owner,
                .retention_identity = transition.retention_identity,
                .cursor_row = transition.cursor_row,
                .cursor_col = transition.cursor_col,
                .cursor_line_end_owed = transition.cursor_line_end_owed,
                .occupied_last_row = transition.selection.last_visible_row,
                .occupied_last_row_blank = transition.selection.last_visible_row_blank,
                .layout_id = transition.target_layout.layout_id,
                .measured_history_origin = commit.committed_measured_history_origin,
                .row_provenance = transition.row_provenance,
                .normal_buffer_recovery_pending = restore_pending,
                .history_catchup_pending = transition.history_catchup_pending,
                .flow_boundaries = takeCommittedFlowBoundaries(transition, &previous_state, &self.reset_kept_flow, stable_flow),
            } };
            transition.row_provenance = &.{};
            transition.retention_identity = .{};

            self.notebook.last_rendered_cols = transition.target_layout.terminal_cols;
            const screen_in_flow_order = !transition.selection.split_active;
            if (!screen_in_flow_order) {
                // A split selection shows rows that do not follow each other
                // in the flow, so the screen is not the flow's rows from an
                // offset, in order, and is not a stable screen. None of the
                // flow is on the terminal in order yet: the next frame paints
                // its view in place and owes every row above it (FXC-4206).
                self.transcript_commit_state.deinit(alloc);
                self.flow_unwritten = true;
            } else if (self.flow_unwritten) {
                self.flow_unwritten = false;
                if (comptime @import("builtin").is_test) {
                    if (transition.visual_offset > transition.history_visual_offset) self.test_first_commits_owing_rows += 1;
                }
                debug_trace.logf(
                    "session",
                    "unwritten flow owed rows={d} viewport={d}",
                    .{ transition.visual_offset -| transition.history_visual_offset, transition.visual_offset },
                );
            }
            if (!retained_body and !self.fullTranscriptActive()) {
                self.last_visible_transcript_top_row = transition.selection.top_row;
                self.last_visible_transcript_start_line = transition.selection.start_line;
                self.last_visible_transcript_partial_skip_rows = transition.selection.partial_skip_rows;
                self.last_visible_transcript_split_active = transition.selection.split_active;
                self.last_visible_transcript_split_prefix_lines = transition.selection.split_prefix_lines;
                self.last_visible_transcript_split_suffix_start_line = transition.selection.split_suffix_start_line;
                self.last_visible_transcript_last_row = transition.selection.last_visible_row;
                self.last_visible_transcript_last_row_blank = transition.selection.last_visible_row_blank;
                self.last_visible_transcript_tail_kind = transition.selection.tail_kind;
                self.last_viewport_selection = transition.selection;
                self.cursor_row = transition.cursor_row;
                self.cursor_col = transition.cursor_col;
                self.notebook.replaceable_last_line = transition.replaceable_last_line;
                self.notebook.replaceable_start = transition.replaceable_start;
                self.replaceable_row = transition.replaceable_row;
                self.paint_trace.transcript_initialized = true;
                self.paint_trace.transcript_top = transition.selection.top_row;
                self.paint_trace.transcript_bottom = transition.selection.bottom_row;
                self.paint_trace.transcript_start_line = transition.selection.start_line;
                self.paint_trace.transcript_total_lines = transition.selection.line_count;
                self.paint_trace.transcript_visible_rows = transition.trace_visible_rows;
                self.paint_trace.transcript_partial_skip_rows = transition.selection.partial_skip_rows;
                self.paint_trace.transcript_entries = self.notebook.entries.items.len;
                self.paint_trace.transcript_log_frame = transition.trace_transcript_frame;
            }
            if (target_has_content and !self.has_painted_transcript) {
                self.has_painted_transcript = true;
            }

            previous_state.deinit(alloc);
            self.dropResetKeptFlow(alloc);
            previous_cache.deinit(alloc);
            debug_trace.logf(
                "scroll",
                "transcript_transition_commit state={s} start={d} visual_offset={d} history_visual_offset={d} layout_id={x} cursor={d},{d}",
                .{
                    if (screen_in_flow_order) "stable" else "invalid_split",
                    transition.selection.start_line,
                    transition.visual_offset,
                    transition.history_visual_offset,
                    transition.target_layout.layout_id,
                    transition.cursor_row,
                    transition.cursor_col,
                },
            );
            if (restore_pending or
                (commit.accepted.semantic_rows > 0 and if (self.committedRetentionIdentity()) |identity| identity.publication_entries.len > 0 else false))
            {
                self.markTranscriptDirty();
            }
        } else {
            const recovery = resolveTranscriptRecoveryCommit(self, transition, result, commit);
            var previous_state = self.transcript_commit_state;
            // Rows the previous receipt owed that this frame neither accepted nor
            // still owes were dropped; the next receipt keeps count of them. The
            // count is in rows at the receipt's width. A frame at another width,
            // or one that still measures a resize, belongs to the resize: the
            // terminal reflowed those rows and the resize recovery owns the
            // debt, so replaying the old-width rows would write them twice.
            const dropped_semantic_rows: u32 = switch (previous_state) {
                .recovering => |receipt| carried: {
                    const unwritten = receipt.dropped_semantic_rows +|
                        (receipt.remaining_semantic_rows -|
                            commit.accepted.semantic_rows -|
                            commit.remaining_semantic_rows);
                    if (receipt.attempt_cols == transition.target_layout.terminal_cols and
                        self.resize_history_row_delta == null)
                    {
                        break :carried unwritten;
                    }
                    if (unwritten > 0) {
                        debug_trace.logf(
                            "scroll",
                            "transcript_history_debt_dropped rows={d} reason=resize receipt_cols={d} frame_cols={d} resize_delta_pending={s}",
                            .{
                                unwritten,
                                receipt.attempt_cols,
                                transition.target_layout.terminal_cols,
                                if (self.resize_history_row_delta != null) "true" else "false",
                            },
                        );
                    }
                    break :carried 0;
                },
                .invalid, .stable => 0,
            };
            self.transcript_commit_state = .{
                .recovering = .{
                    .accepted_visual_offset = recovery.accepted_visual_offset,
                    .accepted_history_visual_offset = recovery.accepted_history_visual_offset,
                    .attempt_visual_offset = transition.source_endpoint_visual_offset,
                    .attempt_total_visual_rows = transition.total_visual_rows,
                    .materialized_visual_offset = recovery.materialized_visual_offset,
                    .materialized_visual_rows = recovery.materialized_visual_rows,
                    .materialized_flow_len = recovery.materialized_flow_len,
                    .materialized_flow_at_visual_row = recovery.materialized_flow_at_visual_row,
                    .remaining_resize_reflow_rows = commit.remaining_resize_reflow_rows,
                    .remaining_semantic_rows = commit.remaining_semantic_rows,
                    .remaining_semantic_progress_rows = commit.remaining_semantic_progress_rows,
                    .dropped_semantic_rows = dropped_semantic_rows,
                    .remaining_unplanned_scroll_rows = commit.remaining_unplanned_scroll_rows,
                    .attempt_cols = transition.target_layout.terminal_cols,
                    .attempt_resize_history_row_delta = self.resize_history_row_delta,
                    .attempt_resize_history_committed = result.is_committed(),
                    .projection_rebase_pending = transition.recovery_rebase,
                    .tracks_semantic_progress = transition.recovery_tracks_semantic_progress,
                    .flow = transition.target_flow,
                    .retention_identity = transition.retention_identity,
                    .flow_owner = transition.target_flow_owner,
                    .document_append_committed = recovery.document_append_committed,
                    .measured_history_origin = commit.committed_measured_history_origin,
                    .row_provenance = transition.row_provenance,
                    .normal_buffer_recovery_pending = transition.normal_buffer_recovery_pending,
                    .history_catchup_pending = transition.history_catchup_pending,
                    .history_behind_live_view = transition.history_behind_live_view,
                    .flow_boundaries = takeCommittedFlowBoundaries(transition, &previous_state, &self.reset_kept_flow, transition.target_flow),
                },
            };
            if (@import("builtin").is_test and self.test_plant_kept == .receipt_slot) {
                plantWrongKeptStates(alloc, &self.transcript_commit_state.recovering.flow_boundaries);
            }
            if (@import("builtin").is_test and self.test_plant_busy_flip) {
                self.test_plant_busy_phase = !self.test_plant_busy_phase;
                self.render_requests.request(.transcript);
            }
            transition.target_flow = &.{};
            transition.target_flow_owner = .owned;
            transition.row_provenance = &.{};
            transition.retention_identity = .{};
            previous_state.deinit(alloc);
            self.dropResetKeptFlow(alloc);
            if (commit.complete and
                !transition.recovery_projection_deferred and
                (commit.remaining_resize_reflow_rows > 0 or commit.remaining_semantic_rows > 0))
            {
                self.markTranscriptDirty();
            }
            debug_trace.logf(
                "scroll",
                "transcript_transition_commit state=recovering accepted_resize_reflow_rows={d} accepted_semantic_rows={d} accepted_semantic_progress_rows={d} remaining_resize_reflow_rows={d} remaining_semantic_rows={d} remaining_semantic_progress_rows={d} remaining_unplanned_scroll_rows={d} recovery_rebase={s} recovery_projection_deferred={s} append_committed={s} shadow_state={s}",
                .{
                    commit.accepted.resize_reflow_rows,
                    commit.accepted.semantic_rows,
                    commit.accepted.semantic_progress_rows,
                    commit.remaining_resize_reflow_rows,
                    commit.remaining_semantic_rows,
                    commit.remaining_semantic_progress_rows,
                    commit.remaining_unplanned_scroll_rows,
                    if (transition.recovery_rebase) "true" else "false",
                    if (transition.recovery_projection_deferred) "true" else "false",
                    if (recovery.document_append_committed) "true" else "false",
                    @tagName(result.state()),
                },
            );
        }

        if (transition.folded_summary_indices.len > 0) {
            alloc.free(transition.folded_summary_indices);
            transition.folded_summary_indices = &.{};
        }
        if (transition.history_settle_pending) {
            // Final rows remain unmaterialized past this commit; guarantee a
            // follow-up frame so the debt settles without external activity.
            self.render_requests.request(.transcript);
        }
        transition.consumed = true;
    }

    /// Writes only to the byte buffer for callers that separately append a
    /// structured entry. Use `writeTranscript` when raw-entry mirroring is needed.
    pub fn writeTranscriptBytes(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, text: []const u8, record: bool) !void {
        return transcript_writer.writeTranscriptBytes(self, alloc, metrics, text, record);
    }

    pub fn estimatedReflowedCursorRow(self: *const TranscriptRuntime, target_cols: u16) ?u32 {
        const shadow = self.shadow_vt orelse return null;
        if (target_cols == 0 or shadow.cursor_row == 0) return null;
        return reflowedRows(shadow, 1, shadow.cursor_row, target_cols, true);
    }

    pub fn ackPreservedRowRelease(
        self: *TranscriptRuntime,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        committed_terminal_scroll_rows: u16,
    ) !void {
        try scroll_plan.validate(self.layout.rows);
        self.ackPreservedRowReleaseAssumeValid(scroll_plan, committed_terminal_scroll_rows);
    }

    pub fn ackPreservedRowReleaseAssumeValid(
        self: *TranscriptRuntime,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        committed_terminal_scroll_rows: u16,
    ) void {
        const scroll_commit = scroll_plan.commit(committed_terminal_scroll_rows);
        self.ackPreservedRowReleaseCommit(scroll_plan, scroll_commit);
    }

    fn ackPreservedRowReleaseCommit(
        self: *TranscriptRuntime,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
        scroll_commit: render_engine.frame_scroll_plan.FrameScrollCommit,
    ) void {
        const accepted = scroll_commit.accepted_rows;
        const raw_owned_top = self.owned_top_row;
        const raw_viewport_top = self.viewport_top_row;
        const normalized_viewport_top = render_engine.frame_scroll_plan.normalizeOwnedTop(
            self.viewport_top_row,
            self.layout.rows,
        );

        self.owned_top_row = scroll_plan.prior_owned_top -| accepted.preserved_release_rows;
        self.viewport_top_row = @max(
            self.owned_top_row,
            normalized_viewport_top -| accepted.preserved_release_rows,
        );
        debug_trace.logf(
            "scroll",
            "preserved_row_release requested={d} planned={d} committed_terminal={d} accepted_terminal={d} unplanned_terminal={d} accepted={d} raw_owned_top={d} raw_viewport_top={d} normalized_owned_top={d} normalized_viewport_top={d} owned_top={d} viewport_top={d}",
            .{
                scroll_plan.requested_release_rows,
                scroll_plan.preserved_release_rows,
                scroll_commit.physical_terminal_scroll_rows,
                scroll_commit.accepted_terminal_scroll_rows,
                scroll_commit.unplanned_terminal_scroll_rows,
                accepted.preserved_release_rows,
                raw_owned_top,
                raw_viewport_top,
                scroll_plan.prior_owned_top,
                normalized_viewport_top,
                self.owned_top_row,
                self.viewport_top_row,
            },
        );
    }

    /// Writes to the byte buffer and mirrors the content as a raw entry.
    /// Structured writers must use `writeTranscriptBytes` to avoid duplication.
    pub fn writeTranscript(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, text: []const u8, record: bool) !void {
        return transcript_writer.writeTranscript(self, alloc, metrics, text, record);
    }

    pub fn writeTranscriptClassified(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        text: []const u8,
        record: bool,
        class: RawEntryClass,
    ) !void {
        try transcript_writer.writeTranscriptClassified(self, alloc, metrics, text, record, class);
        if (class == .turn_cancellation) try self.syncTranscriptWindow(alloc);
    }

    pub fn writeTranscriptBytesFrom(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        text: []const u8,
        record: bool,
        entry_id: u32,
    ) !void {
        return transcript_writer.writeTranscriptBytesFrom(
            self,
            alloc,
            metrics,
            text,
            record,
            entry_id,
        );
    }

    pub fn writeCompletedToolStatus(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        kind: types.ToolOutcomeKind,
        summary: []const u8,
        record: bool,
    ) !void {
        _ = try self.writeCompletedToolStatusReturningEntryId(
            alloc,
            metrics,
            kind,
            summary,
            record,
        );
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        kind: types.ToolOutcomeKind,
        summary: []const u8,
        record: bool,
    ) !u32 {
        const line = try lifecycleTerminalLine(alloc, kind, summary);
        defer alloc.free(line);
        return transcript_writer.writeTranscriptReturningEntryIdClassified(
            self,
            alloc,
            metrics,
            line,
            record,
            .tool_status,
        );
    }

    /// Writes "Cancelling…" as a pinned line of its own, for a turn whose
    /// cancel's durable mark is not synced yet, and returns its entry id;
    /// `finishTurnCancelling` then says "Cancelled" on that line
    /// (`tests/tla/recovery/Resume.tla` ShownCancelKept).
    pub fn writeTurnCancelling(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, question: CancelQuestion) !u32 {
        _ = metrics;
        const line = try lifecycleTerminalLineAsking(alloc, .cancelled, cancelling_label, question == .ask);
        defer alloc.free(line);
        return transcript_store.appendPinnedLineAtomic(self, alloc, line, .turn_cancellation);
    }

    /// Changes `writeTurnCancelling`'s line `line_entry` to "Cancelled" in
    /// place, wherever later lines put it, and writes "Cancelled" below
    /// only when that line is gone, as after a transcript clear. One cancel
    /// asks what fx can do differently once: below, the "Cancelling…" line
    /// above already asked.
    pub fn finishTurnCancelling(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, line_entry: u32, question: CancelQuestion) !void {
        const line = try lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", question == .ask);
        defer alloc.free(line);
        if (try self.settlePinnedLine(alloc, line_entry, line)) return;
        try self.writeCancelledBelow(alloc, metrics);
    }

    /// Appends `text` as a pinned line of `class` and returns its entry id
    /// (`transcript_store.appendPinnedLineAtomic`).
    pub fn appendPinnedLine(self: *TranscriptRuntime, alloc: Allocator, text: []const u8, class: RawEntryClass) !u32 {
        return transcript_store.appendPinnedLineAtomic(self, alloc, text, class);
    }

    /// Changes the pinned line `entry_id` to `text` in place and releases its
    /// pin. False when the line is gone or no longer pinned.
    pub fn settlePinnedLine(self: *TranscriptRuntime, alloc: Allocator, entry_id: u32, text: []const u8) !bool {
        if (entry_id == 0) return false;
        if (!try transcript_store.settlePinnedLineAtomic(self, alloc, entry_id, text)) return false;
        try self.syncTranscriptWindow(alloc);
        return true;
    }

    /// Releases the pin of line `entry_id`, for a notice that will never
    /// settle it, and keeps its text.
    pub fn releasePinnedLine(self: *TranscriptRuntime, alloc: Allocator, entry_id: u32) !void {
        if (entry_id == 0) return;
        if (try transcript_store.releasePinnedLineAtomic(self, alloc, entry_id)) try self.syncTranscriptWindow(alloc);
    }

    /// Writes "Cancelled" below the transcript's last line, and replaces no
    /// line: for an earlier turn's cancel, whose "Cancelling…" line a later
    /// turn's lines follow, and whose question that line already asked.
    pub fn writeCancelledBelow(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics) !void {
        const below = try lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", false);
        defer alloc.free(below);
        try transcript_writer.writeTranscriptClassified(self, alloc, metrics, below, true, .turn_cancellation);
    }

    /// Shows "Cancelling…" on the running tools' rows while the cancel's
    /// mark is not synced yet. It marks nothing presented, so
    /// `presentActiveToolCancellation` still shows "Cancelled" on them.
    pub fn presentActiveToolCancelling(self: *TranscriptRuntime, alloc: Allocator) !bool {
        const focused = self.notebook.lifecycle_state.focusedRecord() orelse return false;
        const active = try self.notebook.lifecycle_state.collectFallbackRecords(alloc, focused.id.turn_id);
        defer alloc.free(active);
        if (active.len == 0) return false;
        const line = try lifecycleTerminalLine(alloc, .cancelled, cancelling_label);
        defer alloc.free(line);
        const updates = try alloc.alloc(transcript_store.LifecycleEntryUpdate, active.len);
        defer alloc.free(updates);
        for (active, updates) |entry, *update| update.* = .{ .entry_id = entry.record.entry_id, .bytes = line };
        try transcript_store.replacePinnedToolStatusesAtomic(self, alloc, updates, 0, null);
        return true;
    }

    pub const cancelling_label = "Cancelling\u{2026}";

    /// Says "Cancelled" for a cancel whose turn's running rows said
    /// "Cancelling…", once the cancel is kept: on each row that still runs,
    /// or, when each ended on its own first, on the turn's own line after
    /// its rows, which the turn's end writes when it is still to come. A
    /// turn that already shows its cancel gets nothing more
    /// (`tests/tla/cancel_notice/CancelNotice.tla` ShownAfterEnd,
    /// NoDoubleNotice, LineLast).
    pub fn finishToolCancelling(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, turn_id: u64, question: CancelQuestion) !void {
        if (try self.presentActiveToolCancellation(alloc)) return;
        const state = &self.notebook.lifecycle_state;
        if (state.cancelShown(turn_id)) return;
        // A cancel that names no turn cannot tell whether the turn's end is
        // still to come, so it writes no line rather than one above the
        // turn's later rows (`tests/tla/cancel_notice/CancelNotice.tla`
        // LineLast, race-unknown-turn.cfg).
        if (turn_id == 0) return;
        if (state.shouldApplyTurnFinished(turn_id)) {
            state.markTurnCancellationPresented(turn_id, question == .ask);
            return;
        }
        try self.writeTurnCancellation(alloc, metrics, true, question);
        state.noteCancelShown(turn_id);
    }

    pub fn writeTurnCancellation(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        record: bool,
        question: CancelQuestion,
    ) !void {
        const line = try lifecycleTerminalLineAsking(alloc, .cancelled, "Cancelled", question == .ask);
        defer alloc.free(line);
        try transcript_writer.writeTranscriptClassified(
            self,
            alloc,
            metrics,
            line,
            record,
            .turn_cancellation,
        );
    }

    /// Rebuild the transcript cache at the current width and request a
    /// diagnostic full-frame repaint. Terminal mutation remains owned
    /// by the frame commit path.
    pub fn reconstructivePaint(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics) !void {
        return transcript_writer.reconstructivePaint(self, alloc, metrics);
    }

    pub fn appendReplaceableTranscriptLine(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, text: []const u8) !u32 {
        return transcript_store.appendReplaceableTranscriptLine(self, alloc, metrics, text);
    }

    pub fn appendReplaceableTranscriptLineClassified(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        text: []const u8,
        class: RawEntryClass,
    ) !u32 {
        return transcript_store.appendReplaceableTranscriptLineClassified(self, alloc, metrics, text, class);
    }

    pub fn replaceTrailingTranscriptLine(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, text: []const u8) !bool {
        return transcript_store.replaceTrailingTranscriptLine(self, alloc, metrics, text);
    }

    /// Returns the id of the mirrored `raw_bytes` entry, or `0` when
    /// `text` is empty (sentinel: `next_entry_id` starts at 1).
    pub fn appendReplaceableTranscriptLineSilent(self: *TranscriptRuntime, alloc: Allocator, text: []const u8) !u32 {
        return transcript_store.appendReplaceableTranscriptLineSilent(self, alloc, text);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *TranscriptRuntime, alloc: Allocator, text: []const u8, class: RawEntryClass) !u32 {
        return transcript_store.appendReplaceableTranscriptLineSilentClassified(self, alloc, text, class);
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *TranscriptRuntime, alloc: Allocator, text: []const u8) !bool {
        return transcript_store.replaceTrailingTranscriptLineSilent(self, alloc, text);
    }

    pub fn writeNotice(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        notice: types.SemanticNotice,
        record: bool,
    ) !void {
        return transcript_store.writeNotice(self, alloc, metrics, notice, record) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
    }

    pub fn appendSemanticNotice(
        self: *TranscriptRuntime,
        alloc: Allocator,
        notice: types.SemanticNotice,
    ) !u32 {
        return transcript_store.appendSemanticNoticeAtomic(self, alloc, notice);
    }

    pub fn setCommandOutputRenderPolicy(self: *TranscriptRuntime, styles: Styles) void {
        return command_output_runtime.setCommandOutputRenderPolicy(self, styles);
    }

    pub fn retainedTranscriptStyles(self: *const TranscriptRuntime) Styles {
        return self.command_output_render.styles;
    }

    pub fn writeRecordedCommandOutputChunkAtomic(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        styles: Styles,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
    ) !?u32 {
        return transcript_store.writeRecordedCommandOutputChunkAtomic(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
        );
    }

    pub fn flushRecordedCommandOutputSummaryAtomic(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        styles: Styles,
        lifecycle_id: ?types.ToolLifecycleId,
    ) !void {
        return transcript_store.flushRecordedCommandOutputSummaryAtomic(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
        );
    }

    pub fn writeCommandOutputChunk(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, styles: Styles, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        return command_output_runtime.writeCommandOutputChunk(self, alloc, metrics, styles, stream, text, record);
    }

    pub fn writeCommandOutputChunkForLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        styles: Styles,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
        record: bool,
    ) !void {
        return command_output_runtime.writeCommandOutputChunkForLifecycle(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            record,
        );
    }

    pub fn flushCommandOutputSummary(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, styles: Styles, record: bool) !void {
        return command_output_runtime.flushCommandOutputSummary(self, alloc, metrics, styles, record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        styles: Styles,
        lifecycle_id: ?types.ToolLifecycleId,
        record: bool,
    ) !void {
        return command_output_runtime.flushCommandOutputSummaryForLifecycle(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            record,
        );
    }

    pub fn openCommandOutputLifecycleId(
        self: *const TranscriptRuntime,
    ) ?types.ToolLifecycleId {
        return command_output_runtime.openCommandOutputLifecycleId(self);
    }

    pub fn frameSink(self: *TranscriptRuntime) render_engine.terminal_diff.FrameSink {
        if (comptime @import("builtin").is_test) {
            if (self.test_frame_sink) |sink| return sink;
        }
        return .{
            .ctx = @ptrCast(self),
            .write_frame = writeFrameSink,
            .owe_bytes = oweFrameSink,
            .owe_frame_bytes = oweFrameTailSink,
            .hold_screen = if (self.keeps_held_screen) holdScreenSink else null,
        };
    }

    /// Writes a whole control sequence to the terminal after the bytes it
    /// still owes (`transcript_io.writeControlBytes`). What a busy terminal
    /// does not take stays owed and goes out first; a sequence that does not
    /// fit in the queue fails with `error.TerminalOwedBytesFull`.
    pub fn writeTerminalBytes(self: *TranscriptRuntime, metrics: *Metrics, bytes: []const u8) !void {
        switch (try transcript_io.writeControlBytes(self, metrics, .event, bytes)) {
            .written, .owed => {},
            .dropped => {
                debug_trace.logf("terminal", "control write dropped bytes={d} owed={d}: the queue is full", .{ bytes.len, self.terminal_owed.len });
                return error.TerminalOwedBytesFull;
            },
        }
    }

    /// What became of a full-screen paint (`writeScreenFrame`).
    pub const ScreenWrite = enum {
        /// The terminal took all of it.
        complete,
        /// A busy terminal took only part of it. Its cleanup is owed, and
        /// the next paint of the same screen writes only the rows the
        /// terminal did not take whole. A paint whose owed images could
        /// not go first is not written at all and ends here too.
        cut,
    };

    /// Writes a full-screen paint, such as the approval screen, as a frame:
    /// after the bytes the terminal still owes, never through the bounded
    /// control queue, so a paint of any size goes out. A busy terminal that
    /// takes only part of it is owed the same cleanup a cut frame is
    /// (`render_engine.terminal_diff.cutCleanup`), and the paint's first
    /// bytes up to the last row the terminal took whole are kept
    /// (`screen_paint_cut`). The next paint whose bytes start with those same
    /// bytes writes only the rest, so a screen larger than one write of a
    /// busy terminal still reaches it whole, a part each time it reads. A
    /// paint that starts with other bytes, because the screen changed, is
    /// written from its first byte. A hang-up or another write error is
    /// returned.
    pub fn writeScreenFrame(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, bytes: []const u8) !ScreenWrite {
        // The approval screen can show the transcript, and its images with
        // it: a paint whose images cannot go first waits, as a busy terminal
        // that took none of it would make it.
        if (!self.writeOwedImages(metrics)) return .cut;
        const resume_at = screenPaintResumeOffset(self.screen_paint_cut.items, bytes);
        // A paint that does not start with the kept bytes is of a changed
        // screen: the kept start of the old one is dropped here, however
        // this paint ends.
        if (resume_at == 0) self.forgetScreenPaintCut(.screen_changed);
        const resumed: ?[]u8 = if (resume_at == 0) null else try std.mem.concat(alloc, u8, &.{ screen_paint_resume_prefix, bytes[resume_at..] });
        defer if (resumed) |wire| alloc.free(wire);
        const wire = resumed orelse bytes;
        const partial = switch (transcript_io.writeFrameBytes(self, metrics, wire)) {
            .complete => {
                self.forgetScreenPaintCut(.painted);
                return .complete;
            },
            .partial => |partial| partial,
        };
        if (partial.err != error.WouldBlock) return partial.err;
        if (partial.accepted_bytes > 0) {
            var cleanup_buf: render_engine.terminal_diff.CutCleanupBuffer = undefined;
            const autowrap = if (self.shadow_vt) |grid| grid.autowrap else false;
            const cleanup = render_engine.terminal_diff.cutCleanup(&cleanup_buf, wire, partial.accepted_bytes, false, autowrap);
            if (!transcript_io.oweFrameBytes(self, cleanup)) return error.TerminalSyncRecoveryFailed;
        }
        const prefix_len = if (resume_at > 0) screen_paint_resume_prefix.len else 0;
        const reached = @min(bytes.len, resume_at + (partial.accepted_bytes -| prefix_len));
        const held = lastScreenPaintRowStart(bytes, resume_at, reached);
        // Only rows of this same paint replace what is kept.
        if (held > resume_at) {
            // What is kept is `bytes[0..resume_at]` already, so only the new
            // rows are added, and an allocation failure leaves it whole.
            try self.screen_paint_cut.appendSlice(alloc, bytes[resume_at..held]);
        }
        debug_trace.logf("terminal", "screen paint cut bytes={d} resumed_at={d} accepted_bytes={d} held={d} owed={d}", .{ bytes.len, resume_at, partial.accepted_bytes, held, self.terminal_owed.len });
        return .cut;
    }

    /// Why the kept start of a cut screen paint ends (`forgetScreenPaintCut`).
    pub const ScreenPaintCutEnd = enum {
        /// The paint reached the terminal whole: nothing is dropped.
        painted,
        /// A paint of a changed screen replaced it (`writeScreenFrame`).
        screen_changed,
        /// The alternate screen opened, closed, or changed hands.
        alternate_screen_owner_change,
        /// The terminal was reset.
        terminal_reset,
        /// The terminal was resized: it reflowed or cut what the kept bytes
        /// painted, even when it is back at the size they were painted at
        /// (`tests/tla/resize_runtime/ResizeLifecycle.tla` CutValid).
        resize,
    };

    /// Ends the kept start of a cut screen paint. Every end but a whole paint
    /// drops bytes the terminal was owed, so it is traced with its reason.
    pub fn forgetScreenPaintCut(self: *TranscriptRuntime, why: ScreenPaintCutEnd) void {
        const kept = self.screen_paint_cut.items.len;
        if (kept > 0 and why != .painted) debug_trace.logf("terminal", "screen paint cut dropped bytes={d} reason={t}", .{ kept, why });
        self.screen_paint_cut.clearRetainingCapacity();
    }

    /// Writes what a busy terminal is owed once it takes bytes again, with or
    /// without a frame (`transcript_io.drainOwedBytes`).
    pub fn drainOwedBytes(self: *TranscriptRuntime, metrics: *Metrics) !void {
        try transcript_io.drainOwedBytes(self, metrics);
    }

    pub fn hasOwedBytes(self: *const TranscriptRuntime) bool {
        return transcript_io.hasOwedBytes(self);
    }

    /// Whether a frame may go out now, after what the terminal is owed went
    /// out (`transcript_io.frameMayGoOut`).
    pub fn frameMayGoOut(self: *TranscriptRuntime, metrics: *Metrics) !bool {
        return transcript_io.frameMayGoOut(self, metrics);
    }

    /// Whether the terminal takes a byte now (`transcript_io.terminalHasRoom`).
    pub fn terminalHasRoom(self: *TranscriptRuntime) bool {
        return transcript_io.terminalHasRoom(self);
    }

    pub fn hasOwedFrameBytes(self: *const TranscriptRuntime) bool {
        return transcript_io.hasOwedFrameBytes(self);
    }

    /// The terminal the loop watches for room while it holds back owed bytes
    /// (`transcript_io.owedOutputHandle`).
    pub fn owedOutputHandle(self: *const TranscriptRuntime) ?std.posix.fd_t {
        return transcript_io.owedOutputHandle(self);
    }

    /// The terminal holds the last frame fx committed, whole: no frame a busy
    /// terminal cut is being recovered from, and no byte is owed to it. Only
    /// then does its cursor stand where the committed footer says, so only
    /// then can a cursor report tell that the screen was cleared outside fx.
    pub fn terminalHoldsCommittedFrame(self: *const TranscriptRuntime) bool {
        return self.transcript_commit_state != .recovering and !self.terminal_owed.hasOwed();
    }

    fn oweFrameSink(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *TranscriptRuntime = @ptrCast(@alignCast(ctx));
        return transcript_io.oweFrameBytes(self, bytes);
    }

    fn oweFrameTailSink(ctx: *anyopaque, alloc: Allocator, bytes: []const u8) bool {
        const self: *TranscriptRuntime = @ptrCast(@alignCast(ctx));
        return transcript_io.oweFrameTail(self, self.shadow_vt_alloc orelse alloc, bytes);
    }

    fn holdScreenSink(ctx: *anyopaque, before: *const vt_emulator.Grid, cols: u16, rows: u16, wire: []const u8, taken: usize) void {
        const self: *TranscriptRuntime = @ptrCast(@alignCast(ctx));
        const alloc = self.shadow_vt_alloc orelse return;
        // Without it fx cannot tell which rows the terminal holds, and a
        // restart replays the rows the frame's view shows (`firstRowTerminalLacks`).
        const held = render_engine.terminal_diff.heldScreen(alloc, before, cols, rows, wire, taken) catch |err| {
            debug_trace.logf("terminal", "held screen not kept err={s}", .{@errorName(err)});
            return;
        };
        self.terminal_owed.holdScreen(held);
    }

    pub fn writeNotificationBell(
        self: *TranscriptRuntime,
        metrics: *Metrics,
    ) void {
        self.writeControlReport(metrics, .event, "\x07", "notifications", "terminal bell");
    }

    /// Writes a report between frames, whole, after the bytes the terminal
    /// still owes. A busy terminal takes it later; a report that does not fit
    /// in the queue is not written at all, and the trace says so.
    fn writeControlReport(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        kind: transcript_io.OwedKind,
        report: []const u8,
        comptime scope: []const u8,
        comptime label: []const u8,
    ) void {
        const result = transcript_io.writeControlBytes(self, metrics, kind, report) catch |err| {
            debug_trace.logf(scope, label ++ " write failed bytes={d} err={s}", .{ report.len, @errorName(err) });
            return;
        };
        switch (result) {
            .written => {},
            .owed => debug_trace.logf(scope, label ++ " owed bytes={d} owed_total={d} owed_progress={d} owed_titles={d}", .{ report.len, self.terminal_owed.len, self.terminal_owed.count(.terminal_progress), self.terminal_owed.count(.terminal_title) }),
            .dropped => debug_trace.logf(scope, label ++ " dropped bytes={d} owed_total={d}: the queue is full", .{ report.len, self.terminal_owed.len }),
        }
    }

    /// Writes an OSC 7501 report between frames, like the notification bell.
    pub fn writeProgramStatus(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        report: []const u8,
    ) void {
        self.writeControlReport(metrics, .event, report, "program_status", "report");
    }

    /// Writes an OSC 9;4 progress report between frames, like OSC 7501.
    pub fn writeTerminalProgress(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        report: []const u8,
    ) void {
        self.writeControlReport(metrics, .terminal_progress, report, "terminal", "progress");
    }

    /// Writes the terminal title (OSC 0) between frames; a newer title takes
    /// the place of one still waiting whole on a busy terminal.
    pub fn writeTerminalTitle(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        sequence: []const u8,
    ) void {
        self.writeControlReport(metrics, .terminal_title, sequence, "terminal", "title");
    }

    /// Writes an OSC 7577 report between frames, like the notification bell.
    pub fn writeProgramResume(
        self: *TranscriptRuntime,
        metrics: *Metrics,
        report: []const u8,
    ) void {
        self.writeControlReport(metrics, .event, report, "program_resume", "report");
    }

    fn writeFrameSink(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *TranscriptRuntime = @ptrCast(@alignCast(ctx));
        // A frame whose images cannot go first is retried as one a busy
        // terminal took none of.
        if (!self.writeOwedImages(metrics)) return .{ .partial = .{ .accepted_bytes = 0, .err = error.WouldBlock } };
        return transcript_io.writeFrameBytes(self, metrics, bytes);
    }

    pub fn recomputeCursorFromTranscript(self: *TranscriptRuntime) void {
        self.resetCursorTracking();
        if (self.notebook.transcript.items.len == 0) return;
        _ = self.advanceCursor(self.notebook.transcript.items);
    }

    pub fn prepareTranscriptSurfacePaint(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        bottom_reserved_rows: u16,
    ) !transcript_painter.PreparedTranscriptSurfacePaint {
        return transcript_painter.prepareTranscriptSurfacePaint(self, alloc, metrics, bottom_reserved_rows);
    }

    /// The frozen prefix this runtime's preparations use: its own, or the one
    /// of the runtime a mutation shadow was cloned from. It is a cache, so
    /// filling it through a const runtime does not change what that runtime
    /// shows.
    /// The derived state a preparation reads: its own, or for a mutation
    /// shadow, the runtime's it was cloned from.
    pub fn borrowedDerived(self: *const TranscriptRuntime) *derived.Derived {
        return self.derived_source orelse @constCast(&self.notebook.derived);
    }

    pub fn borrowedFrozenPrefix(self: *const TranscriptRuntime) *frozen_prefix.FrozenPrefix {
        return self.frozen_prefix_source orelse @constCast(&self.frozen_prefix);
    }

    pub fn prepareTranscriptSource(
        self: *TranscriptRuntime,
        alloc: Allocator,
        tracked_entry_id: ?u32,
    ) !TranscriptPreparationSource {
        _ = try transcript_store.settleTranscriptPublication(self, alloc, null);
        return source_preparation.prepareTranscriptSource(self, alloc, tracked_entry_id);
    }

    pub fn cachedTranscriptSource(
        self: *TranscriptRuntime,
        alloc: Allocator,
    ) !TranscriptPreparationSource {
        return self.cachedTranscriptSourceInterruptible(alloc, null) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
    }

    /// Cached compact transcript source with one pending tool entry omitted
    /// from its tool group projection, so repeated file-approval repaints
    /// (choice movement, wheel scroll) reuse the shared source in O(1) without
    /// mutating the normal screen's memo or cache slot.
    pub fn cachedTranscriptSourceOmittingEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        omitted_entry_id: u32,
    ) !TranscriptPreparationSource {
        _ = try transcript_store.settleTranscriptPublication(self, alloc, null);
        const tail_shown = self.assistant_tail.items.len > 0;
        if (!tail_shown) {
            if (self.notebook.compact_transcript_source_cache.findWithOmitted(
                self.notebook.full_transcript_content_revision,
                self.layout.cols,
                self.has_committed_frame,
                omitted_entry_id,
            )) |source| {
                source.preview.cursor_row = self.cursor_row;
                source.preview.cursor_col = self.cursor_col;
                source.preview.replaceable_row = self.replaceable_row;
                source.replaceable_row = self.replaceable_row;
                return source.clone(alloc);
            }
        }
        var source = try source_preparation.prepareTranscriptSourceOmittingToolGroupEntry(
            self,
            alloc,
            omitted_entry_id,
        );
        errdefer source.deinit(alloc);
        try source.ensureLineIndex(alloc);
        if (tail_shown) return source;
        const cached = self.notebook.compact_transcript_source_cache.insert(alloc, .{
            .source = source,
            .content_revision = self.notebook.full_transcript_content_revision,
            .cols = self.layout.cols,
            .has_committed_frame = self.has_committed_frame,
            .omitted_entry_id = omitted_entry_id,
        });
        return cached.clone(alloc);
    }

    pub fn cachedTranscriptSourceInterruptible(
        self: *TranscriptRuntime,
        alloc: Allocator,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !TranscriptPreparationSource {
        _ = try transcript_store.settleTranscriptPublication(self, alloc, checkpoint);
        // A provisional tail changes without a content revision, so a source
        // built while one shows is neither read from nor stored in the cache.
        const tail_shown = self.assistant_tail.items.len > 0;
        if (!tail_shown) {
            if (self.notebook.compact_transcript_source_cache.find(
                self.notebook.full_transcript_content_revision,
                self.layout.cols,
                self.has_committed_frame,
            )) |source| {
                source.preview.cursor_row = self.cursor_row;
                source.preview.cursor_col = self.cursor_col;
                source.preview.replaceable_row = self.replaceable_row;
                source.replaceable_row = self.replaceable_row;
                return source.clone(alloc);
            }
            // Once a frame committed, a source differs from the one prepared
            // before only in the welcome cut, which it no longer carries
            // (`adoptCommittedTranscriptSource`). So the first frame after a
            // commit lends that one's text instead of preparing the whole
            // history again, which a key typed then would wait for.
            if (self.has_committed_frame) {
                if (self.notebook.compact_transcript_source_cache.find(
                    self.notebook.full_transcript_content_revision,
                    self.layout.cols,
                    false,
                )) |before_commit| {
                    var after_commit = try before_commit.clone(alloc);
                    after_commit.welcome_cut_line = null;
                    const cached = self.notebook.compact_transcript_source_cache.insert(alloc, .{
                        .source = after_commit,
                        .content_revision = self.notebook.full_transcript_content_revision,
                        .cols = self.layout.cols,
                        .has_committed_frame = true,
                    });
                    cached.preview.cursor_row = self.cursor_row;
                    cached.preview.cursor_col = self.cursor_col;
                    cached.preview.replaceable_row = self.replaceable_row;
                    cached.replaceable_row = self.replaceable_row;
                    return cached.clone(alloc);
                }
            }
        }

        var source = try source_preparation.prepareTranscriptSourceInterruptible(
            self,
            alloc,
            null,
            null,
            null,
            checkpoint,
        );
        errdefer source.deinit(alloc);
        try source.ensureLineIndexInterruptible(alloc, checkpoint);
        if (tail_shown) return source;
        const cached = self.notebook.compact_transcript_source_cache.insert(alloc, .{
            .source = source,
            .content_revision = self.notebook.full_transcript_content_revision,
            .cols = self.layout.cols,
            .has_committed_frame = self.has_committed_frame,
        });
        return cached.clone(alloc);
    }

    /// Takes ownership of the source a resume projection prepared for the
    /// entries it installed, so the first frames paint from it instead of
    /// preparing the whole history again, and records that none of that flow
    /// is on this terminal yet (`flow_unwritten`).
    pub fn adoptInstalledFlowSource(
        self: *TranscriptRuntime,
        alloc: Allocator,
        installed: TranscriptPreparationSource,
    ) void {
        self.flow_unwritten = true;
        if (installed.cols != self.layout.cols) {
            var source = installed;
            source.deinit(alloc);
            return;
        }
        _ = self.notebook.compact_transcript_source_cache.insert(alloc, .{
            .source = installed,
            .content_revision = self.notebook.full_transcript_content_revision,
            .cols = self.layout.cols,
            .has_committed_frame = self.has_committed_frame,
        });
    }

    /// Takes ownership of the source a recorded mutation commit prepared for
    /// the committed entries and caches it for the next inline frame, which
    /// would otherwise render every entry again. Discards it whenever a frame
    /// would prepare differently from the commit: the content revision did not
    /// advance, no frame has committed yet, the full transcript is open, or
    /// released rows are still published.
    pub fn adoptCommittedTranscriptSource(
        self: *TranscriptRuntime,
        alloc: Allocator,
        committed: TranscriptPreparationSource,
        previous_revision: u64,
    ) void {
        var source = committed;
        const publishes_released_rows = if (self.committedRetentionIdentity()) |identity|
            identity.publication_entries.len > 0
        else
            false;
        if (self.notebook.full_transcript_content_revision == previous_revision or
            !self.has_committed_frame or
            self.fullTranscriptActive() or
            publishes_released_rows or
            source.cols != self.layout.cols)
        {
            source.deinit(alloc);
            return;
        }
        // The commit prepares from a shadow that has not committed a frame;
        // a frame-time source never carries the welcome cut after the first one.
        source.welcome_cut_line = null;
        source.ensureLineIndex(alloc) catch |err| {
            debug_trace.logf(
                "render",
                "committed transcript source dropped before reuse err={s}",
                .{@errorName(err)},
            );
            source.deinit(alloc);
            return;
        };
        _ = self.notebook.compact_transcript_source_cache.insert(alloc, .{
            .source = source,
            .content_revision = self.notebook.full_transcript_content_revision,
            .cols = self.layout.cols,
            .has_committed_frame = self.has_committed_frame,
        });
    }

    pub fn prepareTranscriptSourceForFrameInterruptible(
        self: *TranscriptRuntime,
        alloc: Allocator,
        focused_entry_id: ?u32,
        omitted_entry_id: ?u32,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !TranscriptPreparationSource {
        _ = try transcript_store.settleTranscriptPublication(self, alloc, checkpoint);
        return source_preparation.prepareTranscriptSourceInterruptible(
            self,
            alloc,
            focused_entry_id,
            focused_entry_id,
            omitted_entry_id,
            checkpoint,
        );
    }

    pub fn prepareTranscriptSourceOmittingEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        omitted_entry_id: u32,
    ) !TranscriptPreparationSource {
        return source_preparation.prepareTranscriptSourceOmittingEntry(self, alloc, omitted_entry_id);
    }

    pub fn prepareTranscriptSourceWithFocusedEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        focused_entry_id: u32,
    ) !TranscriptPreparationSource {
        return source_preparation.prepareTranscriptSourceWithFocusedEntry(self, alloc, focused_entry_id);
    }

    pub fn prepareFullTranscriptViewportSource(
        self: *TranscriptRuntime,
        alloc: Allocator,
        bytes: []u8,
    ) !TranscriptPreparationSource {
        return source_preparation.prepareFullTranscriptViewportSource(self, alloc, bytes);
    }

    pub const FullTranscriptSurfacePaint = struct {
        owned_source: ?TranscriptPreparationSource = null,
        borrowed_source: ?*TranscriptPreparationSource = null,
        prepared: transcript_painter.PreparedTranscriptSurfacePaint,

        pub fn source(self: *FullTranscriptSurfacePaint) *TranscriptPreparationSource {
            if (self.owned_source) |*owned| return owned;
            return self.borrowed_source.?;
        }

        pub fn deinit(self: *FullTranscriptSurfacePaint, alloc: Allocator) void {
            self.prepared.deinit(alloc);
            if (self.owned_source) |*source_value| source_value.deinit(alloc);
            self.* = undefined;
        }
    };

    pub noinline fn buildFullTranscriptProjection(
        self: *TranscriptRuntime,
        alloc: Allocator,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) !full_transcript_screen.Projection {
        self.prepareFullTranscriptProjectionLayout();
        return self.buildFullTranscriptProjectionUncached(
            alloc,
            full_diff_resolver,
            self.fullTranscriptAnchorEntryId(),
            null,
        ) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
    }

    pub fn pollFullTranscriptPageLoad(
        self: *TranscriptRuntime,
    ) !bool {
        if (self.full_transcript_window_load.takeCompleted()) |window_task| {
            defer window_task.deinit();
            if (self.full_transcript_installed_page_retired) {
                self.discardInstalledFullTranscriptPage();
                return false;
            }
            const page = if (self.full_transcript_installed_page) |*value| value else null;
            if (page) |installed| {
                if (installed.measurement_snapshot_ready and
                    full_transcript_page.sameRequest(installed.source.request, window_task.request.page_request) and
                    installed.projection.measurement_cols != installed.source.request.cols)
                {
                    debug_trace.logf(
                        "full_transcript_cache",
                        "page_invalidated reason=stored_result_changed revision={d} cols={d}",
                        .{ installed.source.request.content_revision, installed.source.request.cols },
                    );
                    self.discardInstalledFullTranscriptPage();
                    self.full_transcript_failed_request = null;
                    return true;
                }
            }
            if (window_task.cancel_requested.load(.acquire)) {
                // Superseded scroll windows are expected and have no visible
                // failure state; the latest offset schedules on the next tick.
            } else if (window_task.failure) |failure| {
                self.full_transcript_failed_request = window_task.request.page_request;
                self.full_transcript_failure_pending = true;
                if (failure != error.InputPending) {
                    debug_trace.logf(
                        "full_transcript_cache",
                        "window_build_failed revision={d} cols={d} offset={d} err={s}",
                        .{
                            window_task.request.page_request.content_revision,
                            window_task.request.page_request.cols,
                            window_task.request.target_offset,
                            @errorName(failure),
                        },
                    );
                }
            } else if (page != null and
                !window_task.cancel_requested.load(.acquire) and
                full_transcript_page.sameRequest(
                    page.?.source.request,
                    window_task.request.page_request,
                ))
            {
                if (window_task.takePreparedWindow()) |window| {
                    if (page.?.prepared_window) |*current| {
                        current.deinit(std.heap.c_allocator);
                    }
                    page.?.prepared_window = window;
                    page.?.presented_offset = window.target_offset;
                    self.full_transcript_failed_request = null;
                    return true;
                }
            }
        }
        const task = self.full_transcript_page_load.takeCompleted() orelse
            return false;
        defer task.deinit();

        const request = task.source.request;
        const desired = self.desiredFullTranscriptPageRequest();
        if (task.cancel_requested.load(.acquire)) {
            // Closing, resizing, or superseding a page intentionally cancels
            // its worker. It must not poison the next open request.
        } else if (task.failure) |failure| {
            self.full_transcript_failed_request = request;
            self.full_transcript_failure_pending = true;
            if (failure != error.InputPending) {
                debug_trace.logf(
                    "full_transcript_cache",
                    "page_build_failed revision={d} cols={d} err={s}",
                    .{ request.content_revision, request.cols, @errorName(failure) },
                );
            }
        } else if (!task.cancel_requested.load(.acquire) and
            full_transcript_page.sameSurface(desired, request))
        {
            if (task.projection) |projection| {
                const prepared_window = task.prepared_window orelse
                    return error.MissingPreparedFullTranscriptSource;
                const measured_item_rows = try std.heap.c_allocator.dupe(
                    transcript_presentation.ItemRow,
                    projection.measured_item_rows.items,
                );
                errdefer if (measured_item_rows.len > 0) {
                    std.heap.c_allocator.free(measured_item_rows);
                };
                const source = task.takeInstalledSource();
                std.debug.assert(!self.full_transcript_installed_page_retired);
                self.full_transcript = self.presentationForRebuiltPage();
                if (self.full_transcript_installed_page) |*page| page.deinit();
                self.full_transcript_installed_page = .{
                    .source = source,
                    .projection = task.takeProjection().?,
                    .prepared_window = task.takePreparedWindow().?,
                    .measured_total_rows = projection.measured_total_rows,
                    .measured_anchor_row = projection.measured_anchor_row,
                    .measured_item_rows = measured_item_rows,
                    .measurement_snapshot_ready = true,
                    .presented_offset = prepared_window.target_offset,
                };
                self.full_transcript_installed_page_retired = false;
                self.full_transcript_failed_request = null;
            }
        }

        // A page prepared while the full transcript is closed changes nothing
        // on screen. Asking for a frame anyway would leave a file approval
        // unsettled and drop the user's answer until that frame painted.
        return self.full_transcript.depth == .full;
    }

    pub fn prewarmFullTranscriptPage(
        self: *TranscriptRuntime,
        capability: ?*session_child_store.SessionChildCapability,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) !void {
        try self.ensureFullTranscriptPageLoad(capability, full_diff_resolver);
    }

    pub fn fullTranscriptPreparedForOpen(self: *const TranscriptRuntime) bool {
        if (self.notebook.entries.items.len == 0) return true;
        if (self.full_transcript_installed_page_retired) return false;
        const page = if (self.full_transcript_installed_page) |*value| value else return false;
        return page.prepared_window != null and
            full_transcript_page.sameRequest(
                self.desiredFullTranscriptPageRequest(),
                page.source.request,
            );
    }

    pub fn requestFullTranscriptOpen(self: *TranscriptRuntime) bool {
        self.full_transcript_restore_open_pending = false;
        // Pending primary damage must commit before another buffer can consume it.
        if (self.fullTranscriptPreparedForOpen() and self.render_requests.pendingInvalidations().isEmpty()) {
            self.full_transcript_open_request = null;
            debug_trace.logf("full_transcript", "open_request state=ready", .{});
            return true;
        }
        if (self.full_transcript_open_request != null) {
            self.endFullTranscriptOpenRequest();
            debug_trace.logf("full_transcript", "open_request state=cancelled", .{});
            return false;
        }
        const request = self.desiredFullTranscriptPageRequest();
        if (self.full_transcript_failed_request) |failed| {
            if (full_transcript_page.sameRequest(
                request,
                failed,
            )) {
                self.full_transcript_open_request = request;
                self.full_transcript_failure_pending = true;
                debug_trace.logf("full_transcript", "open_request state=failed", .{});
                return false;
            }
        }
        self.full_transcript_open_request = request;
        debug_trace.logf("full_transcript", "open_request state=pending", .{});
        return false;
    }

    pub fn deferRestoredFullTranscriptOpen(self: *TranscriptRuntime) void {
        std.debug.assert(self.full_transcript.depth == .full);
        self.full_transcript_open_request = self.desiredFullTranscriptPageRequest();
        self.full_transcript = self.full_transcript.defer_full_open();
        self.full_transcript_restore_open_pending = true;
        debug_trace.logf(
            "full_transcript",
            "restored_open deferred scroll_rows={d} follow_tail={} bookmark_pending={} bookmark_entry_id={d}",
            .{
                self.full_transcript.scroll_rows,
                self.full_transcript.follow_tail,
                self.full_transcript.bookmark_pending,
                self.full_transcript.bookmark_entry_id orelse 0,
            },
        );
    }

    pub fn cancelPendingFullTranscriptOpen(self: *TranscriptRuntime) bool {
        if (self.full_transcript_open_request == null) return false;
        self.full_transcript_restore_open_pending = false;
        self.endFullTranscriptOpenRequest();
        debug_trace.logf("full_transcript", "open_request state=cancelled", .{});
        return true;
    }

    /// Ends a pending open that will not open the screen. The resumed history
    /// fill wrote no rows while it waited (`fill_paused_for_open`), and a
    /// frame that writes none asks for no next one, so this asks for it.
    fn endFullTranscriptOpenRequest(self: *TranscriptRuntime) void {
        self.full_transcript_open_request = null;
        if (self.historyCatchupPending() and !self.fullTranscriptOpenOrOpening()) {
            self.render_requests.request(.transcript);
        }
    }

    pub fn takeReadyFullTranscriptOpen(self: *TranscriptRuntime) bool {
        const requested = self.full_transcript_open_request orelse return false;
        if (!self.render_requests.pendingInvalidations().isEmpty()) return false;
        if (self.full_transcript_installed_page_retired) return false;
        const page = if (self.full_transcript_installed_page) |*value| value else return false;
        if (page.prepared_window == null or
            !full_transcript_page.sameRequest(requested, page.source.request)) return false;
        self.full_transcript_open_request = null;
        return true;
    }

    pub fn takeFullTranscriptPreparationFailure(self: *TranscriptRuntime) bool {
        const pending = self.full_transcript_failure_pending and
            (self.fullTranscriptActive() or self.full_transcript_open_request != null);
        if (!pending) return false;
        self.full_transcript_failure_pending = false;
        self.endFullTranscriptOpenRequest();
        return true;
    }

    pub fn preparedFullTranscriptPageProjectionInterruptible(
        self: *TranscriptRuntime,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
        capability: ?*session_child_store.SessionChildCapability,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !*full_transcript_screen.Projection {
        try build_checkpoint.poll(checkpoint);
        std.debug.assert(self.full_transcript.depth == .full);

        try self.ensureFullTranscriptPageLoad(capability, full_diff_resolver);
        if (self.installedFullTranscriptPageProjection()) |projection| return projection;
        if (!self.full_transcript_installed_page_retired) {
            if (self.full_transcript_installed_page) |*page| {
                if (page.prepared_window != null and
                    full_transcript_page.sameSurface(
                        self.desiredFullTranscriptPageRequest(),
                        page.source.request,
                    ))
                {
                    return &page.projection;
                }
            }
        }
        return error.InputPending;
    }

    fn installedFullTranscriptPageProjection(
        self: *TranscriptRuntime,
    ) ?*full_transcript_screen.Projection {
        if (self.full_transcript_installed_page_retired) return null;
        const page = if (self.full_transcript_installed_page) |*value| value else return null;
        const desired = self.desiredFullTranscriptPageRequest();
        if (full_transcript_page.sameRequest(desired, page.source.request)) {
            return &page.projection;
        }
        if (!full_transcript_page.sameSurface(desired, page.source.request)) {
            return null;
        }
        if (self.full_transcript_prepared_page_visible or
            (self.full_transcript_page_load.busy() and
                self.notebook.command_output_display.open_command_block != null))
        {
            return &page.projection;
        }
        if (self.notebook.command_output_display.open_command_block == null) return null;
        return &page.projection;
    }

    pub fn preparedFullTranscriptPageCapability(
        self: *TranscriptRuntime,
    ) ?*session_child_store.SessionChildCapability {
        if (self.full_transcript_installed_page_retired) return null;
        const page = if (self.full_transcript_installed_page) |*value| value else return null;
        return if (page.source.capability) |*capability| capability else null;
    }

    fn desiredFullTranscriptPageRequest(
        self: *const TranscriptRuntime,
    ) full_transcript_page.Request {
        return .{
            .content_revision = self.notebook.full_transcript_content_revision,
            .cols = self.layout.cols,
            .anchor = self.full_transcript_page_anchor,
        };
    }

    fn ensureFullTranscriptPageLoad(
        self: *TranscriptRuntime,
        capability: ?*session_child_store.SessionChildCapability,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) !void {
        if (self.full_transcript_installed_page_retired) {
            if (self.full_transcript_window_load.busy()) {
                self.full_transcript_window_load.cancelActive();
                return;
            }
            self.discardInstalledFullTranscriptPage();
        }
        // A pending open waits for the page of the screen it will show. A
        // resize or a new anchor meanwhile changes that screen, and a page of
        // the old one never installs (`pollFullTranscriptPageLoad`), so the
        // open asks for the new one, as a Ctrl+O pressed now would (FXC-4420).
        if (self.full_transcript_open_request) |pending| {
            const desired = self.desiredFullTranscriptPageRequest();
            if (!full_transcript_page.sameSurface(pending, desired)) self.full_transcript_open_request = desired;
        }
        const request = self.full_transcript_open_request orelse
            self.desiredFullTranscriptPageRequest();
        if (self.full_transcript_failed_request) |failed| {
            if (full_transcript_page.sameRequest(request, failed)) return;
            self.full_transcript_failed_request = null;
        }
        if (self.full_transcript_installed_page) |*page| {
            if (full_transcript_page.sameRequest(request, page.source.request)) return;
        }
        if (self.notebook.command_output_display.open_command_block != null and
            self.full_transcript_open_request == null)
        {
            if (self.full_transcript_installed_page) |*page| {
                if (full_transcript_page.sameSurface(
                    request,
                    page.source.request,
                )) return;
            }
        }

        if (self.full_transcript_page_load.hasRequest(request)) return;
        if (self.full_transcript_window_load.busy()) {
            self.full_transcript_window_load.cancelActive();
            return;
        }
        if (self.full_transcript_page_load.busy()) {
            if (!self.full_transcript_page_load.hasCompatibleRequest(request)) {
                self.full_transcript_page_load.cancelActive();
            }
            return;
        }
        var source = self.snapshotFullTranscriptPage(
            request,
            capability,
            full_diff_resolver,
        ) catch |err| switch (err) {
            error.TranscriptArchiveNotLoaded => {
                // While Ctrl+O is closed, the newest page reads the cycle it
                // joins between turns, so the next Ctrl+O opens at once.
                if (self.fullTranscriptOpenOrOpening() or self.transcriptArchivePrewarmAllowed()) {
                    self.transcript_archive_request = self.pageStoreArchiveBack(request.anchor);
                }
                return;
            },
            error.FullTranscriptPageSnapshotTooLarge => {
                self.full_transcript_failed_request = request;
                self.full_transcript_failure_pending = true;
                debug_trace.logf(
                    "full_transcript_cache",
                    "page_snapshot_rejected revision={d} cols={d} err={s}",
                    .{ request.content_revision, request.cols, @errorName(err) },
                );
                return;
            },
            else => |other| return other,
        };
        var source_owned = true;
        errdefer if (source_owned) source.deinit(std.heap.c_allocator);
        try self.full_transcript_page_load.schedule(source);
        self.full_transcript_failed_request = null;
        source_owned = false;
    }

    pub fn snapshotFullTranscriptPage(
        self: *const TranscriptRuntime,
        request: full_transcript_page.Request,
        capability: ?*session_child_store.SessionChildCapability,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) !full_transcript_worker.Source {
        const alloc = std.heap.c_allocator;
        if (request.anchor == .archive) {
            // An older cycle's page comes from the cycle's own entries.
            const held = self.archiveFor(request.anchor.archive.back) orelse return error.TranscriptArchiveNotLoaded;
            const cycle = JoinedPageStore{ .archived = &.{}, .held = held.runtime.notebook.entries.items };
            const range = cycle.sourceRange(request);
            var source = try self.snapshotArchivedRange(held, request, range);
            source.range = range;
            return source;
        }
        const store = self.joinedPageStore() orelse return error.TranscriptArchiveNotLoaded;
        const range = store.sourceRange(request);
        // A page that reaches into the part a trimmed cycle let go needs the
        // whole cycle, which loads at the same indexes.
        if (range.start < store.trimmed) return error.TranscriptArchiveNotLoaded;
        const held_start = store.heldStart();
        if (held_start == 0) return self.snapshotEntryRange(request, range, capability, full_diff_resolver);
        // A page across the join: the older cycle's part from its own
        // runtime, the held part from this one. Their entry ids are apart
        // (`archiveEntryIdBase`).
        const archived_end = @min(range.end, held_start);
        var source = if (range.start < archived_end)
            try self.snapshotArchivedRange(self.archiveFor(1).?, request, .{ .start = range.start - store.trimmed, .end = archived_end - store.trimmed })
        else
            try self.snapshotEntryRange(request, .{ .start = 0, .end = 0 }, null, null);
        errdefer source.deinit(alloc);
        if (range.end > held_start) {
            var held = try self.snapshotEntryRange(request, .{
                .start = @max(range.start, held_start) - held_start,
                .end = range.end - held_start,
            }, capability, full_diff_resolver);
            defer held.deinit(alloc);
            try moveSnapshotParts(alloc, &source, &held);
        }
        source.range = range;
        return source;
    }

    /// A page of an older cycle, shown with this runtime's Ctrl+O state.
    fn snapshotArchivedRange(
        self: *const TranscriptRuntime,
        archive: *const TranscriptArchive,
        request: full_transcript_page.Request,
        range: full_transcript_page.SourceRange,
    ) !full_transcript_worker.Source {
        archive.runtime.layout = self.layout;
        archive.runtime.command_output_render = self.command_output_render;
        var source = try archive.runtime.snapshotEntryRange(request, range, null, null);
        source.presentation = self.presentationForRebuiltPage();
        source.visible_rows = @intCast(@min(self.fullTranscriptPageRows(), std.math.maxInt(u16)));
        return source;
    }

    /// Moves `from`'s entries, details, command blocks and diffs after
    /// `into`'s, leaving `from` empty.
    fn moveSnapshotParts(alloc: Allocator, into: *full_transcript_worker.Source, from: *full_transcript_worker.Source) !void {
        try into.entries.appendSlice(alloc, from.entries.items);
        from.entries.clearRetainingCapacity();
        try into.details.appendSlice(alloc, from.details.items);
        from.details.clearRetainingCapacity();
        try into.command_blocks.appendSlice(alloc, from.command_blocks.items);
        from.command_blocks.clearRetainingCapacity();
        try into.full_diffs.appendSlice(alloc, from.full_diffs.items);
        from.full_diffs.clearRetainingCapacity();
        try into.full_diff_lifecycles.appendSlice(alloc, from.full_diff_lifecycles.items);
        from.full_diff_lifecycles.clearRetainingCapacity();
        into.presentation = from.presentation;
        into.visible_rows = from.visible_rows;
        if (from.capability) |capability| {
            if (into.capability) |*old| old.deinit();
            into.capability = capability;
            from.capability = null;
        }
    }

    /// One store's entries `range` as a page source: the entries, their tool
    /// details, the command output and full diffs they show.
    fn snapshotEntryRange(
        self: *const TranscriptRuntime,
        request: full_transcript_page.Request,
        range: full_transcript_page.SourceRange,
        capability: ?*session_child_store.SessionChildCapability,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) !full_transcript_worker.Source {
        const alloc = std.heap.c_allocator;
        // Entries the transcript window dropped but still holds for the
        // screen belong to an older cycle, which Ctrl+O reads from the log.
        const pending_drops: []const u32 = if (self.transcript_window) |*window| window.pending_drops.items else &.{};
        if (self.fullTranscriptPageSnapshotBytes(
            range,
            full_diff_resolver,
        ) > full_transcript_snapshot_clone_max_bytes) {
            return error.FullTranscriptPageSnapshotTooLarge;
        }
        var source = full_transcript_worker.Source{
            .request = request,
            .range = range,
            .styles = self.command_output_render.styles,
            .presentation = self.presentationForRebuiltPage(),
            .visible_rows = @intCast(@min(
                self.fullTranscriptPageRows(),
                std.math.maxInt(u16),
            )),
        };
        errdefer source.deinit(alloc);
        try source.entries.ensureTotalCapacity(alloc, range.len());
        try source.details.ensureTotalCapacity(alloc, range.len());
        try source.command_blocks.ensureTotalCapacity(
            alloc,
            @min(self.notebook.command_output_blocks.items.len, range.len()),
        );
        for (self.notebook.entries.items[range.start..range.end]) |entry| {
            if (JoinedPageStore.isEmptyTrimmedCommandOutput(entry)) continue;
            if (pending_drops.len > 0 and std.mem.findScalar(u32, pending_drops, entry.id()) != null) continue;
            source.entries.appendAssumeCapacity(
                try transcript_store.cloneEntryForSnapshot(alloc, entry),
            );
            if (self.toolDetailForEntry(entry.id())) |detail| {
                source.details.appendAssumeCapacity(
                    try transcript_store.cloneToolDetailForSnapshot(
                        alloc,
                        detail.*,
                    ),
                );
            }
        }
        const page_id_bounds = snapshotEntryIdBounds(source.entries.items);
        const page_block_indices = try alloc.alloc(?usize, self.notebook.command_output_blocks.items.len);
        defer alloc.free(page_block_indices);
        @memset(page_block_indices, null);
        for (self.notebook.command_output_blocks.items, page_block_indices) |block, *page_block_index| {
            if (!snapshotCommandBlockIntersects(
                source.entries.items,
                page_id_bounds,
                block,
            )) continue;
            const block_index = try appendSnapshotCommandBlock(
                alloc,
                &source,
                block,
                page_block_index,
            );
            const snapshot_block = &source.command_blocks.items[block_index];
            if (page_id_bounds) |bounds| {
                try appendSnapshotEntryIds(
                    alloc,
                    &snapshot_block.source_entry_ids,
                    block.source_entry_ids.items,
                    bounds,
                );
                try appendSnapshotEntryIds(
                    alloc,
                    &snapshot_block.live_entry_ids,
                    block.live_entry_ids.items,
                    bounds,
                );
            }
            if (block.lifecycle_id) |lifecycle_id| {
                for (self.notebook.tool_details.items) |detail| {
                    if (!command_output_runtime.sameLifecycleId(
                        detail.lifecycle_id,
                        lifecycle_id,
                    )) continue;
                    try appendSnapshotToolDetail(alloc, &source, detail);
                    try appendSnapshotToolHeading(alloc, &source, detail);
                    break;
                }
            }
        }
        var detail_index: usize = 0;
        while (detail_index < source.details.items.len) : (detail_index += 1) {
            const detail = source.details.items[detail_index];
            for (self.notebook.command_output_blocks.items, page_block_indices) |block, *page_block_index| {
                const same_output_entry = command_output_runtime.commandBlockOwnsDetailOutput(block, detail);
                const same_lifecycle = if (detail.lifecycle_id) |lifecycle_id|
                    command_output_runtime.sameLifecycleId(
                        block.lifecycle_id,
                        lifecycle_id,
                    )
                else
                    false;
                if (!same_output_entry and !same_lifecycle) continue;
                _ = try appendSnapshotCommandBlock(alloc, &source, block, page_block_index);
                break;
            }
        }
        if (full_diff_resolver) |resolver| {
            try appendSnapshotFullDiffs(alloc, &source, resolver);
        }
        if (capability) |current| {
            source.capability = try current.cloneReadOnly(alloc);
        }
        debug_trace.logf(
            "full_transcript_cache",
            "page_snapshot revision={d} cols={d} range={d}..{d} entries={d} details={d} blocks={d} diffs={d}",
            .{
                request.content_revision,
                request.cols,
                range.start,
                range.end,
                source.entries.items.len,
                source.details.items.len,
                source.command_blocks.items.len,
                source.full_diffs.items.len,
            },
        );
        return source;
    }

    fn fullTranscriptPageSnapshotBytes(
        self: *const TranscriptRuntime,
        range: full_transcript_page.SourceRange,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
    ) usize {
        const entries = self.notebook.entries.items[range.start..range.end];
        var total: usize = entries.len *| @sizeOf(TranscriptEntry);
        for (entries) |entry| {
            if (JoinedPageStore.isEmptyTrimmedCommandOutput(entry)) continue;
            total +|= transcript_store.entrySnapshotRetainedBytes(entry);
            if (full_diff_resolver) |resolver| {
                const raw = switch (entry) {
                    .raw_bytes => |value| value,
                    else => continue,
                };
                if (raw.class != .diff_block) continue;
                const marker_id = diff_mod.markedDiffBlockId(raw.bytes) orelse continue;
                if (resolver.full_for_marker(resolver.context, marker_id)) |content| {
                    total +|= content.len;
                }
            }
            if (total > full_transcript_snapshot_clone_max_bytes) return total;
        }
        const bounds = snapshotEntryIdBounds(entries);
        for (self.notebook.tool_details.items) |detail| {
            if (bounds) |page_bounds| {
                if (detail.entry_id < page_bounds.min or detail.entry_id > page_bounds.max) {
                    continue;
                }
            } else continue;
            total +|= toolDetailSnapshotBytes(detail);
            if (total > full_transcript_snapshot_clone_max_bytes) return total;
        }
        for (self.notebook.command_output_blocks.items) |block| {
            if (!snapshotCommandBlockIntersects(entries, bounds, block)) continue;
            total +|= command_output_runtime.commandOutputBlockRetainedBytes(block);
            if (total > full_transcript_snapshot_clone_max_bytes) return total;
        }
        return total;
    }

    fn appendSnapshotFullDiffs(
        alloc: Allocator,
        source: *full_transcript_worker.Source,
        resolver: full_transcript_screen.FullDiffResolver,
    ) !void {
        for (source.entries.items) |entry| {
            const raw = switch (entry) {
                .raw_bytes => |value| value,
                else => continue,
            };
            if (raw.class != .diff_block) continue;
            const marker_id = diff_mod.markedDiffBlockId(raw.bytes) orelse continue;
            var duplicate = false;
            for (source.full_diffs.items) |existing| {
                if (existing.marker_id == marker_id) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            const content = resolver.full_for_marker(
                resolver.context,
                marker_id,
            ) orelse continue;
            try source.appendFullDiff(alloc, marker_id, content);
        }

        for (source.details.items) |detail| {
            const lifecycle_id = detail.lifecycle_id orelse continue;
            if (!resolver.has_full_for_lifecycle(
                resolver.context,
                lifecycle_id,
            )) continue;
            var duplicate = false;
            for (source.full_diff_lifecycles.items) |existing| {
                if (command_output_runtime.sameLifecycleId(
                    existing,
                    lifecycle_id,
                )) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            try source.appendFullDiffLifecycle(alloc, lifecycle_id);
        }
    }

    fn snapshotContainsEntry(
        entries: []const TranscriptEntry,
        entry_id: u32,
    ) bool {
        for (entries) |entry| {
            if (entry.id() == entry_id) return true;
        }
        return false;
    }

    const SnapshotEntryIdBounds = struct {
        min: u32,
        max: u32,
    };

    fn toolDetailSnapshotBytes(detail: ToolDetailRecord) usize {
        var total = @sizeOf(ToolDetailRecord) +| detail.tool_name.len;
        if (detail.arguments_json) |value| total +|= value.len;
        if (detail.result) |value| total +|= value.len;
        if (detail.result_handle) |value| total +|= value.len;
        if (detail.command_artifact_handle) |value| total +|= value.len;
        if (detail.command_output_replay) |replay| switch (replay) {
            .available => |value| total +|= value.handle.len,
            .unavailable => {},
        };
        if (detail.lifecycle_id) |value| total +|= value.call_id.len;
        return total;
    }

    fn snapshotEntryIdBounds(
        entries: []const TranscriptEntry,
    ) ?SnapshotEntryIdBounds {
        if (entries.len == 0) return null;
        var bounds = SnapshotEntryIdBounds{
            .min = entries[0].id(),
            .max = entries[0].id(),
        };
        for (entries[1..]) |entry| {
            bounds.min = @min(bounds.min, entry.id());
            bounds.max = @max(bounds.max, entry.id());
        }
        return bounds;
    }

    fn snapshotCommandBlockIntersects(
        entries: []const TranscriptEntry,
        bounds: ?SnapshotEntryIdBounds,
        block: CommandOutputBlock,
    ) bool {
        if (block.entry_id) |entry_id| {
            if (snapshotContainsEntry(entries, entry_id)) return true;
        }
        const page_bounds = bounds orelse return false;
        const ShownEntryIds = command_output_runtime.ShownEntryIds;
        const lowest = ShownEntryIds.lowest(&block) orelse return false;
        const highest = ShownEntryIds.highest(&block) orelse return false;
        if (highest < page_bounds.min or lowest > page_bounds.max) return false;
        // The block's own entry counts only when the page holds it.
        var ids: ShownEntryIds = .{ .block = &block, .part = .live };
        while (ids.next()) |id| {
            if (id >= page_bounds.min and id <= page_bounds.max) return true;
        }
        return false;
    }

    fn appendSnapshotEntryIds(
        alloc: Allocator,
        destination: *std.ArrayList(u32),
        ids: []const u32,
        bounds: SnapshotEntryIdBounds,
    ) !void {
        var low: usize = 0;
        var high = ids.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (ids[middle] < bounds.min) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        var index = low;
        while (index < ids.len and ids[index] <= bounds.max) : (index += 1) {
            try destination.append(alloc, ids[index]);
        }
    }

    fn appendSnapshotToolDetail(
        alloc: Allocator,
        source: *full_transcript_worker.Source,
        detail: ToolDetailRecord,
    ) !void {
        for (source.details.items) |existing| {
            if (existing.entry_id == detail.entry_id) return;
        }
        try source.details.append(
            alloc,
            try transcript_store.cloneToolDetailForSnapshot(alloc, detail),
        );
    }

    fn appendSnapshotToolHeading(
        alloc: Allocator,
        source: *full_transcript_worker.Source,
        detail: ToolDetailRecord,
    ) !void {
        if (snapshotContainsEntry(source.entries.items, detail.entry_id)) return;
        const bytes = try alloc.print(
            "● {s}\n",
            .{detail.tool_name},
        );
        errdefer alloc.free(bytes);
        var created_at_ms: i64 = 0;
        for (source.entries.items) |entry| {
            if (entry.createdAtMs() <= 0) continue;
            created_at_ms = entry.createdAtMs();
            break;
        }
        try source.entries.insert(alloc, 0, .{ .raw_bytes = .{
            .id = detail.entry_id,
            .created_at_ms = created_at_ms,
            .bytes = bytes,
            .class = .tool_status,
        } });
    }

    /// The index of the page's copy of `block`, copied the first time.
    /// `page_block_index` keeps it by the block's place in the notebook,
    /// since two blocks can have neither an entry nor a lifecycle.
    fn appendSnapshotCommandBlock(
        alloc: Allocator,
        source: *full_transcript_worker.Source,
        block: CommandOutputBlock,
        page_block_index: *?usize,
    ) !usize {
        if (page_block_index.*) |index| return index;
        try source.command_blocks.append(
            alloc,
            try full_transcript_worker.cloneCommandBlockForPageSnapshot(alloc, block),
        );
        page_block_index.* = source.command_blocks.items.len - 1;
        return source.command_blocks.items.len - 1;
    }

    fn prepareFullTranscriptProjectionLayout(self: *TranscriptRuntime) void {
        self.full_transcript = self.full_transcript.prepare_projection(
            self.layout.cols,
        );
    }

    fn buildFullTranscriptProjectionUncached(
        self: *TranscriptRuntime,
        alloc: Allocator,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
        anchor_entry_id: ?u32,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !full_transcript_screen.Projection {
        return self.buildFullTranscriptProjectionUncachedFrom(
            alloc,
            full_diff_resolver,
            anchor_entry_id,
            0,
            checkpoint,
        );
    }

    fn buildFullTranscriptProjectionUncachedFrom(
        self: *TranscriptRuntime,
        alloc: Allocator,
        full_diff_resolver: ?full_transcript_screen.FullDiffResolver,
        anchor_entry_id: ?u32,
        start_index: usize,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !full_transcript_screen.Projection {
        var relationships = try tool_group_projection.buildExpandedRelationshipsInterruptible(
            alloc,
            self.notebook.entries.items,
            self.notebook.tool_details.items,
            checkpoint,
        );
        defer relationships.deinit(alloc);
        var entry_actions = try tool_group_projection.materializeExpandedRelationshipsRangeInterruptible(
            alloc,
            &relationships,
            start_index,
            self.layout.cols,
            checkpoint,
        );
        defer entry_actions.deinit(alloc);
        return full_transcript_screen.buildProjectionWithEntryActionsInterruptible(
            alloc,
            self.notebook.entries.items[start_index..],
            self.notebook.tool_details.items,
            self.notebook.command_output_blocks.items,
            self.command_output_render.styles,
            self.layout.cols,
            anchor_entry_id,
            full_diff_resolver,
            entry_actions.entry_actions.items,
            checkpoint,
        );
    }

    pub noinline fn prepareFullTranscriptSurfacePaint(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        projection: *full_transcript_screen.Projection,
        capability: ?*session_child_store.SessionChildCapability,
        area: render_engine.frame_layout.FrameRect,
    ) !FullTranscriptSurfacePaint {
        return self.prepareFullTranscriptSurfacePaintInterruptible(
            alloc,
            metrics,
            projection,
            capability,
            area,
            null,
        ) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
    }

    pub noinline fn prepareFullTranscriptSurfacePaintInterruptible(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        projection: *full_transcript_screen.Projection,
        capability: ?*session_child_store.SessionChildCapability,
        area: render_engine.frame_layout.FrameRect,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !FullTranscriptSurfacePaint {
        if (self.installedFullTranscriptPreparedWindow(projection)) |window| {
            self.full_transcript_prepared_page_visible = true;
            const page = &self.full_transcript_installed_page.?;
            const measurement = self.installedPageMeasurement(page);
            const offset = selectProjectionViewportOffset(
                self,
                measurement,
                area.height(),
            );
            const cached_rows = @as(u32, window.source.preview.natural_visual_rows);
            const cache_end = window.start_row +| cached_rows;
            if (offset >= window.start_row and
                (offset +| area.height() <= cache_end or
                    cache_end == measurement.total_rows))
            {
                const local_offset = offset - window.start_row;
                debug_trace.logf(
                    "full_transcript_cache",
                    "window cols={d} offset={d} local_offset={d} visible={d} source=indexed rows={d} cache_start={d} cache_rows={d}",
                    .{
                        self.layout.cols,
                        offset,
                        local_offset,
                        area.height(),
                        measurement.total_rows,
                        window.start_row,
                        cached_rows,
                    },
                );
                const prepared = try transcript_painter.prepareIndexedFullTranscriptSurfacePaintForArea(
                    self,
                    alloc,
                    metrics,
                    &window.source,
                    area,
                    local_offset,
                );
                page.presented_offset = offset;
                return .{
                    .borrowed_source = &window.source,
                    .prepared = prepared,
                };
            }
            try self.ensureFullTranscriptWindowLoad(
                page,
                measurement,
                offset,
                area.height(),
            );
            const stable_offset = @min(
                @max(page.presented_offset, window.start_row),
                cache_end -| @min(@as(u32, area.height()), cached_rows),
            );
            const prepared = try transcript_painter.prepareIndexedFullTranscriptSurfacePaintForArea(
                self,
                alloc,
                metrics,
                &window.source,
                area,
                stable_offset -| window.start_row,
            );
            return .{
                .borrowed_source = &window.source,
                .prepared = prepared,
            };
        }
        const source_bytes = try full_transcript_screen.renderProjectionViewportSourceWithSelectorInterruptible(
            alloc,
            projection,
            capability,
            self.layout.cols,
            area.height(),
            .{
                .context = self,
                .select_offset = selectProjectionViewportOffset,
                .priority_bookmark = self.full_transcript.bookmark_command_line,
            },
            checkpoint,
        );
        var source = try self.prepareFullTranscriptViewportSource(alloc, source_bytes);
        errdefer source.deinit(alloc);
        const prepared = try transcript_painter.preparePreselectedTranscriptSurfacePaintFromSourceForArea(
            self,
            alloc,
            metrics,
            &source,
            area,
        );
        return .{ .owned_source = source, .prepared = prepared };
    }

    fn installedFullTranscriptPreparedWindow(
        self: *TranscriptRuntime,
        projection: *const full_transcript_screen.Projection,
    ) ?*full_transcript_worker.PreparedWindow {
        if (self.full_transcript_installed_page_retired) return null;
        const page = if (self.full_transcript_installed_page) |*value| value else return null;
        if (&page.projection != projection) return null;
        return if (page.prepared_window) |*window| window else null;
    }

    /// Presentation for positioning a page that replaces the installed one:
    /// the reading position is pinned to the entry it shows on that page.
    fn presentationForRebuiltPage(self: *const TranscriptRuntime) transcript_presentation.State {
        if (self.full_transcript_installed_page_retired) return self.full_transcript;
        const page = if (self.full_transcript_installed_page) |*value| value else return self.full_transcript;
        return self.full_transcript.pin_reading_position(self.installedPageMeasurement(page).item_rows);
    }

    fn installedPageMeasurement(
        self: *const TranscriptRuntime,
        page: *const InstalledFullTranscriptPage,
    ) full_transcript_screen.ProjectionMeasurement {
        _ = self;
        if (page.measurement_snapshot_ready) {
            return .{
                .total_rows = page.measured_total_rows,
                .anchor_row = page.measured_anchor_row,
                .item_rows = page.measured_item_rows,
            };
        }
        return .{
            .total_rows = page.projection.measured_total_rows,
            .anchor_row = page.projection.measured_anchor_row,
            .item_rows = page.projection.measured_item_rows.items,
        };
    }

    fn ensureFullTranscriptWindowLoad(
        self: *TranscriptRuntime,
        page: *InstalledFullTranscriptPage,
        measurement: full_transcript_screen.ProjectionMeasurement,
        target_offset: u32,
        visible_rows: u16,
    ) !void {
        if (self.full_transcript_page_load.busy()) return;
        if (self.full_transcript_window_load.hasTarget(target_offset)) return;
        if (self.full_transcript_window_load.busy()) {
            self.full_transcript_window_load.cancelActive();
            return;
        }
        const request = full_transcript_worker.preparedWindowRequest(
            page.source.request,
            measurement.total_rows,
            target_offset,
            visible_rows,
        );
        try self.full_transcript_window_load.schedule(
            request,
            &page.projection,
            if (page.source.capability) |*capability| capability else null,
        );
    }

    fn borrowsInstalledFullTranscriptSource(
        self: *TranscriptRuntime,
        source: *const TranscriptPreparationSource,
    ) bool {
        if (self.full_transcript_installed_page_retired) return false;
        const page = if (self.full_transcript_installed_page) |*value| value else return false;
        const window = if (page.prepared_window) |*value| value else return false;
        return &window.source == source;
    }

    fn selectProjectionViewportOffset(
        context: *anyopaque,
        measurement: full_transcript_screen.ProjectionMeasurement,
        visible_rows: u16,
    ) u32 {
        const self: *TranscriptRuntime = @ptrCast(@alignCast(context));
        const selection = self.full_transcript.select_visual_offset(
            measurement.total_rows,
            visible_rows,
            measurement.item_rows,
        );
        self.full_transcript = selection.state;
        return selection.offset;
    }

    pub fn prepareTranscriptSurfacePaintFromSourceForArea(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        source: *const TranscriptPreparationSource,
        area: render_engine.frame_layout.FrameRect,
    ) !transcript_painter.PreparedTranscriptSurfacePaint {
        return self.prepareTranscriptSurfacePaintFromSourceForFrame(
            alloc,
            metrics,
            source,
            area,
            false,
        );
    }

    pub fn prepareTranscriptSurfacePaintFromSourceForFrame(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        source: *const TranscriptPreparationSource,
        area: render_engine.frame_layout.FrameRect,
        footer_reservation_changed: bool,
    ) !transcript_painter.PreparedTranscriptSurfacePaint {
        return transcript_painter.prepareTranscriptSurfacePaintFromSourceForFrame(
            self,
            alloc,
            metrics,
            source,
            area,
            footer_reservation_changed,
        );
    }

    pub fn prepareTranscriptSurfacePaintForArea(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        area: render_engine.frame_layout.FrameRect,
    ) !transcript_painter.PreparedTranscriptSurfacePaint {
        return transcript_painter.prepareTranscriptSurfacePaintForArea(self, alloc, metrics, area);
    }

    pub fn prepareTranscriptSurfacePaintForAreaTrackingEntry(
        self: *TranscriptRuntime,
        alloc: Allocator,
        metrics: *Metrics,
        area: render_engine.frame_layout.FrameRect,
        entry_id: ?u32,
    ) !transcript_painter.PreparedTranscriptSurfacePaint {
        return transcript_painter.prepareTranscriptSurfacePaintForAreaTrackingEntry(
            self,
            alloc,
            metrics,
            area,
            entry_id,
        );
    }

    pub fn previewTranscriptFlow(
        self: *TranscriptRuntime,
        alloc: Allocator,
    ) !render_engine.frame_layout.TranscriptFlowPreview {
        return transcript_painter.previewTranscriptFlow(self, alloc);
    }

    pub fn paintPreparedTranscriptIntoSurface(
        self: *TranscriptRuntime,
        alloc: Allocator,
        surface: *render_engine.frame_surface.FrameSurface,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    ) !render_engine.paint_plan.TranscriptPaintResult {
        const result = try transcript_painter.paintPreparedTranscriptIntoSurface(self, alloc, surface, prepared);
        if (@import("builtin").is_test and self.test_plant_busy_flip and self.test_plant_busy_phase and self.transcript_commit_state == .recovering) {
            const area = self.committed_frame_layout.transcript_area;
            if (!area.isEmpty()) try surface.writeCell(area.top, self.layout.cols, .{
                .codepoint = '~',
                .width = 1,
                .style = .{},
                .owner = .transcript,
            }, .same_owner);
        }
        return result;
    }

    pub fn markTranscriptDirty(self: *TranscriptRuntime) void {
        self.transcript_band_dirty = true;
        self.render_requests.request(.transcript);
    }

    fn markTranscriptContentPaint(self: *TranscriptRuntime) void {
        self.transcript_band_dirty = true;
        if (self.deferLiveFullTranscriptRefresh()) return;
        self.render_requests.request(.transcript);
    }

    fn deferLiveFullTranscriptRefresh(self: *const TranscriptRuntime) bool {
        if (self.full_transcript.depth != .full or
            self.notebook.command_output_display.open_command_block == null)
        {
            return false;
        }
        if (self.full_transcript_page_load.busy() or
            self.full_transcript_window_load.busy()) return true;
        if (self.full_transcript_installed_page_retired) return false;
        const page = if (self.full_transcript_installed_page) |*value| value else return false;
        if (page.source.request.cols != self.layout.cols or
            !std.meta.eql(page.source.request.anchor, self.full_transcript_page_anchor))
        {
            return false;
        }
        return true;
    }

    pub fn nativeHistoryActive(self: *const TranscriptRuntime) bool {
        return switch (self.transcript_commit_state) {
            .invalid => false,
            .stable => |anchor| anchor.history_visual_offset > 0,
            .recovering => |receipt| receipt.accepted_history_visual_offset > 0,
        };
    }

    pub fn markTranscriptContentDirty(self: *TranscriptRuntime) void {
        self.notebook.full_transcript_content_revision +%= 1;
        debug_trace.logf(
            "full_transcript_cache",
            "content_dirty content_revision={d} command_open={s}",
            .{
                self.notebook.full_transcript_content_revision,
                if (self.notebook.command_output_display.open_command_block == null) "false" else "true",
            },
        );
        self.markTranscriptContentPaint();
    }

    pub fn markTranscriptStructureDirty(self: *TranscriptRuntime) void {
        self.notebook.full_transcript_content_revision +%= 1;
        debug_trace.logf(
            "full_transcript_cache",
            "structure_dirty content_revision={d}",
            .{self.notebook.full_transcript_content_revision},
        );
        self.markTranscriptDirty();
    }

    pub fn markTranscriptContentDirtyFrom(
        self: *TranscriptRuntime,
        entry_id: u32,
    ) void {
        self.notebook.full_transcript_content_revision +%= 1;
        debug_trace.logf(
            "full_transcript_cache",
            "content_dirty_from entry_id={d} content_revision={d} command_open={s}",
            .{
                entry_id,
                self.notebook.full_transcript_content_revision,
                if (self.notebook.command_output_display.open_command_block == null) "false" else "true",
            },
        );
        self.markTranscriptContentPaint();
    }

    pub fn markTranscriptCommandOutputDirty(self: *TranscriptRuntime) void {
        self.notebook.full_transcript_content_revision +%= 1;
        debug_trace.logf(
            "full_transcript_cache",
            "command_output_dirty content_revision={d}",
            .{self.notebook.full_transcript_content_revision},
        );
        self.markTranscriptContentPaint();
    }

    pub fn markTranscriptCommandOutputDirtyFrom(
        self: *TranscriptRuntime,
        entry_id: u32,
    ) void {
        self.notebook.full_transcript_content_revision +%= 1;
        debug_trace.logf(
            "full_transcript_cache",
            "command_output_dirty_from entry_id={d} content_revision={d}",
            .{
                entry_id,
                self.notebook.full_transcript_content_revision,
            },
        );
        self.markTranscriptContentPaint();
    }

    pub fn recordFrameInvalidation(
        shell: *TranscriptRuntime,
        range: render_engine.paint_plan.FrameInvalidationRange,
    ) !void {
        if (range.top == 0 or range.bottom == 0 or range.bottom < range.top) {
            return error.InvalidFrameInvalidationRange;
        }

        const request_invalidations = shell.render_requests.pendingInvalidations();
        if (request_invalidations.len >= render_engine.paint_plan.max_frame_invalidation_ranges) {
            var collapsed = request_invalidations.collapsedWith(range);
            const bottom = if (shell.layout.rows == 0) range.bottom else shell.layout.rows;
            var top = if (shell.owned_top_row == 0) @as(u16, 1) else shell.owned_top_row;
            if (bottom == 0) {
                top = range.top;
            } else if (top > bottom) {
                top = 1;
            }
            collapsed.top = top;
            collapsed.bottom = bottom;
            debug_trace.logf(
                "frame_plan",
                "collapse_pending_invalidations count={d} incoming_reason={s} collapsed_reason={s} top={d} bottom={d}",
                .{
                    request_invalidations.len,
                    @tagName(range.reason),
                    @tagName(collapsed.reason),
                    collapsed.top,
                    collapsed.bottom,
                },
            );
            shell.render_requests.replacePendingInvalidation(collapsed, range);
        } else {
            shell.render_requests.requestInvalidation(range);
        }
    }

    pub fn normalizeFrameInvalidations(
        shell: *const TranscriptRuntime,
        pending: *render_engine.paint_plan.FrameInvalidationSet,
    ) void {
        if (shell.layout.rows == 0) return;
        var i: usize = 0;
        while (i < pending.len) : (i += 1) {
            const range = &pending.items[i];
            if (range.bottom <= shell.layout.rows and range.top <= range.bottom) continue;
            range.top = if (shell.owned_top_row == 0 or shell.owned_top_row > shell.layout.rows) 1 else shell.owned_top_row;
            range.bottom = shell.layout.rows;
        }
    }

    /// Updates the capped terminal cursor and returns the uncapped text walk.
    /// Scroll calculations must use `result.end_row`, not `self.cursor_row`,
    /// which cannot represent overflow below the viewport. Wrap-exact walks may
    /// return `layout.cols + 1` in `end_col`.
    pub fn advanceCursor(self: *TranscriptRuntime, text: []const u8) WalkResult {
        const result = walkText(@as(u32, self.cursor_row), self.cursor_col, text, self.layout.cols);
        self.cursor_col = result.end_col;
        self.cursor_row = @intCast(@min(result.end_row, @as(u32, self.layout.rows)));
        return result;
    }

    pub fn updateExtraInputRows(self: *TranscriptRuntime, alloc: Allocator, metrics: *Metrics, new_extra: u16) !void {
        _ = alloc;
        _ = metrics;
        if (new_extra == self.extra_input_rows) return;
        const old_extra = self.extra_input_rows;
        self.extra_input_rows = new_extra;
        self.markTranscriptDirty();
        self.footer_viewport.invalidateAfterExternalClear();

        if (self.layout.rows > 0) {
            const top = if (self.owned_top_row == 0 or self.owned_top_row > self.layout.rows)
                @as(u16, 1)
            else
                self.owned_top_row;
            try self.recordFrameInvalidation(.{
                .reason = .external_clear,
                .top = top,
                .bottom = self.layout.rows,
            });
        }
        debug_trace.logf(
            "frame_plan",
            "footer_extra_update_frame_deferred old={d} new={d} owned_top={d} rows={d}",
            .{ old_extra, new_extra, self.owned_top_row, self.layout.rows },
        );
    }

    pub fn resetCursorTracking(self: *TranscriptRuntime) void {
        self.cursor_row = 1;
        self.cursor_col = 1;
    }
};

test "transcript runtime initializer preserves an empty compact source cache" {
    var runtime = TranscriptRuntime.init();
    defer runtime.deinit(std.testing.allocator);

    for (runtime.notebook.compact_transcript_source_cache.entries) |entry| {
        try std.testing.expect(entry == null);
    }
    try std.testing.expectEqual(
        @as(usize, 0),
        runtime.notebook.compact_transcript_source_cache.next_replacement,
    );
}

fn totalVisualRows(line_rows: []const u16) u32 {
    var total: u32 = 0;
    for (line_rows) |rows| {
        total += rows;
    }
    return total;
}

const AcceptedTranscriptRows = struct {
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_progress_rows: u32,
};

const TranscriptTransitionCommit = struct {
    accepted: AcceptedTranscriptRows,
    remaining_resize_reflow_rows: u16,
    remaining_semantic_rows: u32,
    remaining_semantic_progress_rows: u32,
    remaining_unplanned_scroll_rows: u16,
    complete: bool,
    stable: bool,
    committed_measured_history_origin: ?transcript_painter.MeasuredHistoryOrigin,
};

const TranscriptRecoveryCommit = struct {
    accepted_visual_offset: u32,
    accepted_history_visual_offset: u32,
    materialized_visual_offset: u32,
    materialized_visual_rows: u16,
    materialized_flow_len: ?usize,
    materialized_flow_at_visual_row: bool,
    document_append_committed: bool,
};

/// Whether a recovery's endpoint is one a frame may resume from: only a
/// recovery that tracks its progress, compatibly and with no rebase owed.
/// Any other recovery repaints its view before it appends. `facts` is the
/// plan of the frame that would resume (`TranscriptScrollFacts`) or the
/// frame that leaves the endpoint (`TranscriptTransition`), which carry the
/// same three facts.
fn endpointResumable(facts: anytype) bool {
    return facts.recovery_progress_compatible and
        facts.recovery_tracks_semantic_progress and
        !facts.recovery_rebase;
}

/// Whether the frame replays history into the transcript band: its document
/// append clears the band's rows before it writes them.
fn isBandReplay(transition: *const TranscriptTransition) bool {
    return !transition.document_append.isEmpty() and transition.document_append.clear == .rows;
}

/// Where a recovery's projection ends after a frame the terminal took only
/// part of: the frame's own end once its append applied, or else the end it
/// started from. It says where the projection ends, never which rows the
/// screen shows: the next frame asks the shadow for that (`screen_proof`;
/// FXC-3541). The publication limit (`committedPublicationLimit`), the scroll
/// cap (`materializedTranscriptProjection`), and the next frame's endpoint
/// without an append (`materializedEndpointWithoutAppend`) read it.
fn resolveRecoveryMaterializedEndpoint(
    transition: *const TranscriptTransition,
    result: render_engine.terminal_diff.FrameCommitResult,
    commit: TranscriptTransitionCommit,
) MaterializedEndpoint {
    var planned = transition.materialized;
    const band_replay = isBandReplay(transition);
    if (!commit.complete and result.cut == null and band_replay) {
        // Replaying history does not prove that the subsequent viewport paint
        // reached its endpoint, so the projection's end in the flow is not
        // known. A cut says where the terminal's bytes stopped, which settles it.
        debug_trace.logf("scroll", "history replay endpoint unconfirmed after partial frame", .{});
        planned.flow_len = null;
        return planned;
    }
    if (band_replay and result.cut == .document_clear) {
        // The bytes stopped in the band clear before the replay's rows: no
        // row of the frame reached the terminal, and the clear may have
        // erased rows of the frame before, so the end the frame started from
        // is not known either (FXC-3246).
        debug_trace.logf("scroll", "history replay endpoint unconfirmed after a cut in its band clear", .{});
        var before = transition.materialized_without_append;
        before.flow_len = null;
        return before;
    }
    if (commit.complete or !endpointResumable(transition)) return planned;
    return if (result.document_append_applied()) planned else transition.materialized_without_append;
}

fn resolveTranscriptTransitionCommit(
    transition: *const TranscriptTransition,
    result: render_engine.terminal_diff.FrameCommitResult,
    scroll_commit: render_engine.frame_scroll_plan.FrameScrollCommit,
) TranscriptTransitionCommit {
    const accepted = acceptedTranscriptRowsForInlineRows(
        scroll_commit.accepted_rows.inline_advance_rows,
        transition.resize_reflow_rows,
        transition.semantic_rows,
        transition.semantic_progress_rows,
    );
    const remaining_resize_reflow_rows =
        transition.resize_reflow_rows - accepted.resize_reflow_rows;
    const remaining_semantic_rows =
        transition.semantic_rows - accepted.semantic_rows;
    const remaining_semantic_progress_rows =
        transition.semantic_progress_rows - accepted.semantic_progress_rows;
    const remaining_unplanned_scroll_rows = scroll_commit.unplanned_terminal_scroll_rows;
    const complete = result.is_committed() and scroll_commit.complete();
    return .{
        .accepted = accepted,
        .remaining_resize_reflow_rows = remaining_resize_reflow_rows,
        .remaining_semantic_rows = remaining_semantic_rows,
        .remaining_semantic_progress_rows = remaining_semantic_progress_rows,
        .remaining_unplanned_scroll_rows = remaining_unplanned_scroll_rows,
        .complete = complete,
        .stable = complete and
            !transition.recovery_projection_deferred and
            remaining_resize_reflow_rows == 0 and
            remaining_semantic_rows == 0 and
            remaining_unplanned_scroll_rows == 0,
        .committed_measured_history_origin = transcript_painter.advanceMeasuredHistoryOriginForCommittedRows(
            transition.target_flow,
            transition.measured_history_origin,
            transition.target_layout.terminal_cols,
            accepted.resize_reflow_rows,
        ),
    };
}

fn resolveTranscriptRecoveryCommit(
    runtime: *const TranscriptRuntime,
    transition: *const TranscriptTransition,
    result: render_engine.terminal_diff.FrameCommitResult,
    commit: TranscriptTransitionCommit,
) TranscriptRecoveryCommit {
    const source_offset = switch (runtime.transcript_commit_state) {
        .stable => |anchor| committedProjectionVisualOffset(anchor),
        .recovering => |receipt| receipt.accepted_visual_offset,
        .invalid => 0,
    };
    const source_history_offset = switch (runtime.transcript_commit_state) {
        .stable => |anchor| anchor.history_visual_offset,
        .recovering => |receipt| receipt.accepted_history_visual_offset,
        .invalid => 0,
    };
    const projection_base_offset = if (transition.recovery_rebase and
        !transition.recovery_progress_compatible)
        transition.visual_offset
    else
        source_offset;
    // A cut that took every row the frame meant to scroll leaves the frame's
    // own projection on screen. That is past the rows it scrolled when the
    // frame holds back rows that are not final yet and shows the live view
    // ahead of them; the recovery then waits for nothing. A deferred
    // projection is not such a view: the rows it passes are on no screen, and
    // the next frame owes them.
    const accepted_visual_offset = if (commit.remaining_semantic_progress_rows == 0 and
        commit.remaining_resize_reflow_rows == 0 and
        transition.recovery_tracks_semantic_progress and
        !transition.recovery_projection_deferred)
        @max(transition.visual_offset, writtenAfterAcceptedRows(
            projection_base_offset,
            commit.accepted.semantic_progress_rows,
            transition.total_visual_rows,
        ))
    else
        writtenAfterAcceptedRows(
            projection_base_offset,
            commit.accepted.semantic_progress_rows,
            transition.total_visual_rows,
        );
    const accepted_history_visual_offset = writtenAfterAcceptedRows(
        source_history_offset,
        commit.accepted.semantic_rows,
        transition.total_visual_rows,
    );
    const materialized = resolveRecoveryMaterializedEndpoint(transition, result, commit);
    return .{
        .accepted_visual_offset = accepted_visual_offset,
        .accepted_history_visual_offset = accepted_history_visual_offset,
        .materialized_visual_offset = materialized.visual_offset,
        .materialized_visual_rows = materialized.visual_rows,
        .materialized_flow_len = materialized.flow_len,
        .materialized_flow_at_visual_row = materialized.flow_at_visual_row,
        .document_append_committed = transition.recovery_tracks_semantic_progress and
            materialized.visual_offset > accepted_visual_offset,
    };
}

test "resume view snapshot captures visible transcript styling" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout = .{
        .rows = 6,
        .cols = 12,
        .content_bottom = 3,
        .divider_top_row = 4,
        .input_row = 5,
        .divider_bottom_row = 5,
        .hint_row = 6,
    };
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed(
        "\x1b[1;1Hnot cached\x1b[2;1H" ++
            "\x1b]8;;https://example.com\x1b\\" ++
            "\x1b[1;3;38;2;1;2;3m\x1b[48;5;245mvisible one\x1b[0m" ++
            "\x1b]8;;\x1b\\\x1b[3;1H\x1b[31mvisible two\x1b[0m" ++
            "\x1b[4;1Hfooter",
    );
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 2;
    runtime.last_visible_transcript_last_row = 3;

    var snapshot = (try runtime.snapshotVisibleTranscriptText(alloc, 128)).?;
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.complete);
    try std.testing.expectEqual(@as(u16, 6), snapshot.terminal_rows);
    try std.testing.expectEqual(@as(u16, 12), snapshot.terminal_cols);
    try std.testing.expectEqualStrings(
        "\x1b[0m\x1b[1m\x1b[3m\x1b[38;2;1;2;3m" ++
            "\x1b[48;5;245mvisible one\x1b[0m\n" ++
            "\x1b[0m\x1b[31mvisible two\x1b[0m\n",
        snapshot.text,
    );
}

test "resume view snapshot preserves the committed footer gap" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout.rows = 6;
    runtime.layout.cols = 12;
    runtime.committed_frame_layout.footer_area = .{ .top = 4, .bottom = 6 };
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed("\x1b[1;1Hvisible");
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 1;
    runtime.last_visible_transcript_last_row = 1;

    var snapshot = (try runtime.snapshotVisibleTranscriptText(alloc, 128)).?;
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.complete);
    try std.testing.expectEqualStrings("visible\n\n\n", snapshot.text);
}

test "resume view snapshot omits a visible leading welcome entry" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout = .{
        .rows = 6,
        .cols = 40,
        .content_bottom = 4,
        .divider_top_row = 5,
        .input_row = 6,
        .divider_bottom_row = 6,
        .hint_row = 6,
    };
    var metrics: Metrics = .{};
    try runtime.writeTranscriptClassified(
        alloc,
        &metrics,
        "fx · Run /help for commands\n\n",
        true,
        .welcome,
    );
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed(
        "\x1b[1;1Hfx · Run /help for commands" ++
            "\x1b[3;1Hvisible one\x1b[4;1Hvisible two",
    );
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 1;
    runtime.last_visible_transcript_last_row = 4;
    runtime.last_viewport_selection = .{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = 0,
        .partial_skip_rows = 0,
        .line_count = 4,
    };

    var snapshot = (try runtime.snapshotVisibleTranscriptText(alloc, 128)).?;
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.complete);
    try std.testing.expectEqualStrings("visible one\nvisible two\n", snapshot.text);
}

test "resume view snapshot keeps one complete UTF-8 row at the byte limit" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout.rows = 6;
    runtime.layout.cols = 12;
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed("\x1b[1;1Hééé");
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 1;
    runtime.last_visible_transcript_last_row = 1;

    var snapshot = (try runtime.snapshotVisibleTranscriptText(alloc, 7)).?;
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.complete);
    try std.testing.expectEqualStrings("ééé\n", snapshot.text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(snapshot.text));
}

test "resume view snapshot drops oldest rows and retains the newest tail" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout.rows = 6;
    runtime.layout.cols = 12;
    try runtime.enableShadowVt(alloc);
    try runtime.shadow_vt.?.feed(
        "\x1b[1;1Holdest\x1b[2;1Høø\x1b[3;1HTAIL",
    );
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 1;
    runtime.last_visible_transcript_last_row = 3;

    var snapshot = (try runtime.snapshotVisibleTranscriptText(alloc, 10)).?;
    defer snapshot.deinit(alloc);
    try std.testing.expect(!snapshot.complete);
    try std.testing.expectEqualStrings("øø\nTAIL\n", snapshot.text);
}

test "resume view snapshot returns no text for empty visible rows" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.layout.rows = 6;
    runtime.layout.cols = 12;
    try runtime.enableShadowVt(alloc);
    runtime.has_painted_transcript = true;
    runtime.last_visible_transcript_top_row = 1;
    runtime.last_visible_transcript_last_row = 2;

    try std.testing.expect(
        try runtime.snapshotVisibleTranscriptText(alloc, 128) == null,
    );
}

fn acceptedTranscriptRows(
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    committed_terminal_scroll_rows: u16,
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_progress_rows: u32,
) AcceptedTranscriptRows {
    const accepted_scroll_rows = scroll_plan.commit(committed_terminal_scroll_rows).accepted_rows;
    return acceptedTranscriptRowsForInlineRows(
        accepted_scroll_rows.inline_advance_rows,
        resize_reflow_rows,
        semantic_rows,
        semantic_progress_rows,
    );
}

fn acceptedTranscriptRowsForInlineRows(
    accepted_inline_rows: u32,
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_progress_rows: u32,
) AcceptedTranscriptRows {
    const accepted_resize_reflow_rows: u16 = @intCast(@min(
        accepted_inline_rows,
        @as(u32, resize_reflow_rows),
    ));
    const accepted_semantic_rows = @min(
        accepted_inline_rows - @as(u32, accepted_resize_reflow_rows),
        semantic_rows,
    );
    std.debug.assert(semantic_progress_rows <= semantic_rows);
    const unprojected_semantic_rows = semantic_rows - semantic_progress_rows;
    const accepted_unprojected_semantic_rows = @min(
        accepted_semantic_rows,
        unprojected_semantic_rows,
    );
    return .{
        .resize_reflow_rows = accepted_resize_reflow_rows,
        .semantic_rows = accepted_semantic_rows,
        .semantic_progress_rows = accepted_semantic_rows - accepted_unprojected_semantic_rows,
    };
}

fn resolveAndSealTranscriptTransitionForRuntimeTest(
    runtime: *TranscriptRuntime,
    alloc: Allocator,
    source: *TranscriptPreparationSource,
    prepared: *transcript_painter.PreparedTranscriptSurfacePaint,
    target_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    plan: *render_engine.paint_plan.PaintPlan,
    scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
) !TranscriptTransition {
    const scroll_facts = try runtime.prepareTranscriptScrollFactsForFrame(
        alloc,
        prepared,
        false,
        false,
    );
    const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
        runtime.committed_frame_layout.transcript_area,
        plan.invalidation,
    );
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrame(
        alloc,
        source,
        prepared,
        target_layout,
        scroll_plan,
        scroll_facts,
        destructive_invalidation,
        plan.activity == .overlay_entry,
    );
    resolved.applyToPaintPlan(plan);
    return runtime.sealTranscriptTransition(
        alloc,
        source,
        prepared,
        plan,
        resolved,
    );
}

fn testFrameCommitResult(
    committed_rows: u16,
    shadow_state: render_engine.terminal_diff.ShadowCommitState,
) render_engine.terminal_diff.FrameCommitResult {
    return .{
        .bytes_written = 1,
        .changed_cells = 1,
        .full_repaint = false,
        .terminal_scroll_rows_committed = committed_rows,
        .document_append_committed = false,
        .committed_cursor_row = 1,
        .committed_cursor_col = 1,
        .shadow_state = shadow_state,
        .next_invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
    };
}

test "transition commit snapshot derives accepted rows and stable state from frame result" {
    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, 2);
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = scroll_plan,
        .document_append = .{},
        .materialized_without_append = .{},
        .resize_reflow_rows = 1,
        .semantic_rows = 1,
        .semantic_progress_rows = 1,
        .target_flow = &.{},
        .target_cache = .empty,
        .folded_summary_indices = &.{},
        .target_layout = .{
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
        .selection = .{
            .top_row = 1,
            .bottom_row = 4,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
        },
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 2,
        .cursor_row = 4,
        .cursor_col = 1,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 4,
        .trace_transcript_frame = false,
        .trace_visible_rows = 4,
    };

    const partial_result = testFrameCommitResult(1, .terminal_partial_write);
    const partial = resolveTranscriptTransitionCommit(
        &transition,
        partial_result,
        scroll_plan.commit(partial_result.terminal_scroll_rows_committed),
    );
    try std.testing.expectEqual(@as(u16, 1), partial.accepted.resize_reflow_rows);
    try std.testing.expectEqual(@as(u32, 0), partial.accepted.semantic_rows);
    try std.testing.expectEqual(@as(u16, 0), partial.remaining_resize_reflow_rows);
    try std.testing.expectEqual(@as(u32, 1), partial.remaining_semantic_rows);
    try std.testing.expect(!partial.complete);
    try std.testing.expect(!partial.stable);

    const complete_result = testFrameCommitResult(2, .committed);
    const complete = resolveTranscriptTransitionCommit(
        &transition,
        complete_result,
        scroll_plan.commit(complete_result.terminal_scroll_rows_committed),
    );
    try std.testing.expectEqual(@as(u16, 1), complete.accepted.resize_reflow_rows);
    try std.testing.expectEqual(@as(u32, 1), complete.accepted.semantic_rows);
    try std.testing.expectEqual(@as(u32, 1), complete.accepted.semantic_progress_rows);
    try std.testing.expectEqual(@as(u16, 0), complete.remaining_resize_reflow_rows);
    try std.testing.expectEqual(@as(u32, 0), complete.remaining_semantic_rows);
    try std.testing.expect(complete.complete);
    try std.testing.expect(complete.stable);

    transition.recovery_projection_deferred = true;
    const deferred_result = testFrameCommitResult(2, .committed);
    const deferred = resolveTranscriptTransitionCommit(
        &transition,
        deferred_result,
        scroll_plan.commit(deferred_result.terminal_scroll_rows_committed),
    );
    try std.testing.expect(deferred.complete);
    try std.testing.expect(!deferred.stable);
}

test "resume recovery selects a safe materialized endpoint for every outcome" {
    var target_flow = [_]u8{ 'f', 'i', 'r', 's', 't', '\n', 's', 'e', 'c', 'o', 'n', 'd' };
    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, 1);
    var runtime = TranscriptRuntime{
        .layout = testLayoutWithRows(8),
        .committed_frame_layout = .{
            .terminal_rows = 8,
            .terminal_cols = 80,
            .transcript_area = .{ .top = 1, .bottom = 8 },
        },
    };
    defer runtime.deinit(std.testing.allocator);
    const document_append: render_engine.frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "first\n",
        .start_row = 2,
        .start_col = 3,
    };
    const planned: MaterializedEndpoint = .{
        .visual_offset = 1,
        .visual_rows = 1,
        .flow_len = 6,
    };
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = scroll_plan,
        .document_append = document_append,
        .semantic_rows = 2,
        .semantic_progress_rows = 2,
        .recovery_progress_compatible = true,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = true,
        .target_flow = &target_flow,
        .target_cache = .empty,
        .folded_summary_indices = &.{},
        .target_layout = .{
            .terminal_rows = 8,
            .terminal_cols = 80,
        },
        .selection = .{
            .top_row = 1,
            .bottom_row = 8,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 2,
        },
        .visual_offset = 1,
        .history_visual_offset = 1,
        .total_visual_rows = 2,
        .materialized = planned,
        .materialized_without_append = runtime.materializedEndpointWithoutAppend(
            false,
            document_append,
            planned,
        ),
        .cursor_row = 3,
        .cursor_col = 1,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 3,
        .trace_transcript_frame = false,
        .trace_visible_rows = 2,
    };
    const result = testFrameCommitResult(0, .terminal_partial_write);
    const commit = resolveTranscriptTransitionCommit(
        &transition,
        result,
        scroll_plan.commit(result.terminal_scroll_rows_committed),
    );

    const unapplied = resolveTranscriptRecoveryCommit(&runtime, &transition, result, commit);
    try std.testing.expectEqual(@as(u32, 0), unapplied.materialized_visual_offset);
    try std.testing.expectEqual(@as(u16, 0), unapplied.materialized_visual_rows);
    try std.testing.expectEqual(@as(?usize, 0), unapplied.materialized_flow_len);

    try std.testing.expectEqualDeep(
        transition.materialized_without_append,
        resolveRecoveryMaterializedEndpoint(&transition, result, commit),
    );

    var complete_commit = commit;
    complete_commit.complete = true;
    try std.testing.expectEqualDeep(
        planned,
        resolveRecoveryMaterializedEndpoint(&transition, result, complete_commit),
    );

    var appended_result = result;
    appended_result.document_append_committed = true;
    try std.testing.expectEqualDeep(
        planned,
        resolveRecoveryMaterializedEndpoint(&transition, appended_result, commit),
    );

    transition.recovery_progress_compatible = false;
    try std.testing.expectEqualDeep(
        planned,
        resolveRecoveryMaterializedEndpoint(&transition, result, commit),
    );
    transition.recovery_progress_compatible = true;

    transition.recovery_tracks_semantic_progress = false;
    try std.testing.expectEqualDeep(
        planned,
        resolveRecoveryMaterializedEndpoint(&transition, result, commit),
    );
    transition.recovery_tracks_semantic_progress = true;

    transition.recovery_rebase = true;
    try std.testing.expectEqualDeep(
        planned,
        resolveRecoveryMaterializedEndpoint(&transition, result, commit),
    );
    transition.recovery_rebase = false;

    transition.document_append = .{};
    transition.materialized_without_append = runtime.materializedEndpointWithoutAppend(
        false,
        .{},
        planned,
    );
    const absent = resolveTranscriptRecoveryCommit(&runtime, &transition, result, commit);
    try std.testing.expectEqual(@as(u32, 1), absent.materialized_visual_offset);
    try std.testing.expectEqual(@as(u16, 1), absent.materialized_visual_rows);
    try std.testing.expectEqual(@as(?usize, 6), absent.materialized_flow_len);

    // A history replay cut in its band clear wrote none of its rows and may
    // have erased rows of the frame before, so it resumes from before its
    // append with no end known. One cut inside its document resumes from
    // before its append with the end it started from (FXC-3246).
    transition.document_append = .{ .bytes = "first\n", .start_row = 2, .start_col = 3, .clear = .{ .rows = 4 } };
    transition.materialized_without_append = runtime.materializedEndpointWithoutAppend(false, transition.document_append, planned);
    try std.testing.expect(transition.materialized_without_append.flow_len != null);
    var clear_cut = result;
    clear_cut.cut = .document_clear;
    var unknown_end = transition.materialized_without_append;
    unknown_end.flow_len = null;
    try std.testing.expectEqualDeep(unknown_end, resolveRecoveryMaterializedEndpoint(&transition, clear_cut, commit));
    var document_cut = result;
    document_cut.cut = .document_append;
    try std.testing.expectEqualDeep(transition.materialized_without_append, resolveRecoveryMaterializedEndpoint(&transition, document_cut, commit));
    // A replay cut before its append wrote nothing, so nothing was erased:
    // it keeps the end it started from.
    var early_cut = result;
    early_cut.cut = .before_document_append;
    try std.testing.expectEqualDeep(transition.materialized_without_append, resolveRecoveryMaterializedEndpoint(&transition, early_cut, commit));
    // An append with no band clear cut in its leading move erased no row
    // either, so it keeps that end too.
    transition.document_append = .{ .bytes = "first\n", .start_row = 2, .start_col = 3 };
    transition.materialized_without_append = runtime.materializedEndpointWithoutAppend(false, transition.document_append, planned);
    try std.testing.expect(transition.materialized_without_append.flow_len != null);
    try std.testing.expectEqualDeep(transition.materialized_without_append, resolveRecoveryMaterializedEndpoint(&transition, clear_cut, commit));
}

test "a partial publication keeps its flow and debt and requests the next frame" {
    const alloc = std.testing.allocator;
    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, 128);
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    defer runtime.deinit(alloc);
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = scroll_plan,
        .document_append = .{},
        .materialized_without_append = .{},
        .semantic_rows = 256,
        .semantic_progress_rows = 256,
        .recovery_progress_compatible = true,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = true,
        .target_flow = try alloc.dupe(u8, "pending"),
        .target_cache = .empty,
        .target_cache_unchanged = true,
        .folded_summary_indices = &.{},
        .target_layout = .{ .terminal_rows = 8, .terminal_cols = 40 },
        .selection = .{
            .top_row = 1,
            .bottom_row = 4,
            .start_line = 252,
            .partial_skip_rows = 0,
            .line_count = 256,
        },
        .visual_offset = 256,
        .history_visual_offset = 128,
        .source_endpoint_visual_offset = 256,
        .total_visual_rows = 256,
        .cursor_row = 4,
        .cursor_col = 1,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 4,
        .trace_transcript_frame = false,
        .trace_visible_rows = 4,
    };
    defer transition.deinit(alloc);

    runtime.consumeTranscriptTransition(
        alloc,
        &transition,
        testFrameCommitResult(128, .committed),
    );

    switch (runtime.transcript_commit_state) {
        .recovering => |receipt| {
            try std.testing.expectEqual(@as(u32, 128), receipt.accepted_visual_offset);
            try std.testing.expectEqual(@as(u32, 128), receipt.remaining_semantic_rows);
            try std.testing.expectEqualStrings("pending", receipt.flow);
        },
        .invalid, .stable => return error.TestExpectedRecoveringTranscript,
    }
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
}

test "the first stable commit of an installed flow traces the rows it owes and clears the fact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "resume-source-drop.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "session");

    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    defer runtime.deinit(alloc);
    runtime.bindDetachedCommitAllocator(alloc);
    runtime.flow_unwritten = true;
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .semantic_rows = 0,
        .semantic_progress_rows = 0,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(8, 1),
        .document_append = .{},
        .target_flow = try alloc.dupe(u8, "a\nb\nc\nfresh"),
        .target_cache = .empty,
        .folded_summary_indices = &.{},
        .target_layout = .{ .terminal_rows = 8, .terminal_cols = 80 },
        .selection = .{
            .top_row = 1,
            .bottom_row = 1,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 4,
        },
        .visual_offset = 3,
        .history_visual_offset = 0,
        .total_visual_rows = 4,
        .materialized_without_append = .{},
        .cursor_row = 1,
        .cursor_col = 6,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 1,
        .trace_transcript_frame = false,
        .trace_visible_rows = 1,
    };
    defer transition.deinit(alloc);

    runtime.consumeTranscriptTransition(
        alloc,
        &transition,
        testFrameCommitResult(0, .committed),
    );
    debug_trace.shutdown();
    try std.testing.expect(!runtime.flow_unwritten);

    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "unwritten flow owed rows=3 viewport=3",
    ) != null);
}

const ResumeHandoffPlan = struct {
    start_line: usize,
    line_count: usize,
    facts: TranscriptScrollFacts,
};

fn resumeHandoffTestRuntime(
    alloc: Allocator,
    transcript: []const u8,
) !TranscriptRuntime {
    const layout: Layout = .{
        .rows = 8,
        .cols = 40,
        .content_bottom = 4,
        .divider_top_row = 5,
        .input_row = 6,
        .divider_bottom_row = 7,
        .hint_row = 8,
    };
    var runtime = TranscriptRuntime{
        .layout = layout,
        .owned_top_row = 1,
        .viewport_top_row = 1,
    };
    errdefer runtime.deinit(alloc);
    try runtime.enableShadowVt(alloc);
    try runtime.notebook.transcript.appendSlice(alloc, transcript);
    return runtime;
}

fn commitResumeHandoff(
    alloc: Allocator,
    runtime: *TranscriptRuntime,
    flow: []const u8,
    start_line: usize,
    line_count: usize,
    visual_offset: u32,
    cursor_col: u16,
) !void {
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .semantic_rows = 0,
        .semantic_progress_rows = 0,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(
            runtime.layout.rows,
            runtime.owned_top_row,
        ),
        .document_append = .{},
        .materialized_without_append = .{},
        .target_flow = try alloc.dupe(u8, flow),
        .target_cache = .empty,
        .target_cache_unchanged = true,
        .folded_summary_indices = &.{},
        .target_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 8 },
            .body_area = .{ .top = 1, .bottom = 4 },
            .transcript_area = .{ .top = 1, .bottom = 4 },
            .footer_area = .{ .top = 5, .bottom = 8 },
            .solved_frame_height = 8,
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
        .selection = .{
            .top_row = 1,
            .bottom_row = 4,
            .start_line = start_line,
            .partial_skip_rows = 0,
            .line_count = line_count,
            .last_visible_row = 4,
        },
        .visual_offset = visual_offset,
        .history_visual_offset = visual_offset,
        .total_visual_rows = @intCast(line_count),
        .cursor_row = 4,
        .cursor_col = cursor_col,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 4,
        .trace_transcript_frame = false,
        .trace_visible_rows = 4,
    };
    defer transition.deinit(alloc);
    runtime.consumeTranscriptTransition(
        alloc,
        &transition,
        testFrameCommitResult(0, .committed),
    );
}

fn planAfterResumeHandoff(
    alloc: Allocator,
    runtime: *TranscriptRuntime,
) !ResumeHandoffPlan {
    var source = try runtime.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 4 },
    );
    defer prepared.deinit(alloc);
    return .{
        .start_line = prepared.selection.start_line,
        .line_count = prepared.selection.line_count,
        .facts = runtime.planTranscriptScroll(&prepared),
    };
}

test "a resumed flow that grows after its first commit scrolls the rows it pushes off" {
    const alloc = std.testing.allocator;
    const flow =
        "line-1\n" ++
        "line-2\n" ++
        "line-3\n" ++
        "line-4\n" ++
        "line-5\n" ++
        "line-6";
    var runtime = try resumeHandoffTestRuntime(alloc, flow);
    defer runtime.deinit(alloc);

    try commitResumeHandoff(alloc, &runtime, flow, 2, 6, 2, 7);
    try runtime.notebook.transcript.appendSlice(alloc, "\nline-7\nline-8\nline-9\nline-10");

    const result = try planAfterResumeHandoff(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 6), result.start_line);
    try std.testing.expectEqual(@as(usize, 10), result.line_count);
    try std.testing.expectEqual(@as(u32, 6), result.facts.target_visual_offset);
    try std.testing.expectEqual(@as(u16, 4), result.facts.planned_rows);
}

test "a resumed flow that grew before its first commit scrolls the rows it pushes off" {
    const alloc = std.testing.allocator;
    const flow =
        "line-1\n" ++
        "line-2\n" ++
        "line-3\n" ++
        "line-4\n" ++
        "line-5\n" ++
        "line-6";
    var runtime = try resumeHandoffTestRuntime(alloc, flow);
    defer runtime.deinit(alloc);

    try runtime.notebook.transcript.appendSlice(alloc, "\nline-7\nline-8\nline-9\nline-10");
    try commitResumeHandoff(alloc, &runtime, flow, 2, 6, 2, 7);

    const result = try planAfterResumeHandoff(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 6), result.start_line);
    try std.testing.expectEqual(@as(usize, 10), result.line_count);
    try std.testing.expectEqual(@as(u32, 6), result.facts.target_visual_offset);
    try std.testing.expectEqual(@as(u16, 4), result.facts.planned_rows);
}

test "pending tail projection seals against the complete frame layout" {
    const alloc = std.testing.allocator;
    const layout = invalidationTestLayout();
    var runtime = TranscriptRuntime{
        .layout = layout,
        .owned_top_row = 1,
    };
    defer runtime.deinit(alloc);

    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (0..100) |_| try flow.appendSlice(alloc, "row\n");
    var source_value = try source_preparation.prepareFullTranscriptViewportSource(
        &runtime,
        alloc,
        try alloc.dupe(u8, flow.items),
    );
    defer source_value.deinit(alloc);
    try source_value.ensureLineIndex(alloc);

    const candidate = render_engine.frame_layout.solve(.{
        .terminal = layout,
        .owned_top = runtime.owned_top_row,
        .footer = .{
            .natural_rows = 3,
            .min_rows = 3,
            .max_rows = 3,
        },
        .transcript = source_value.preview,
        .prior = runtime.committed_frame_layout,
    });
    const projection_area = render_engine.frame_layout.FrameRect{
        .top = candidate.transcript_area.top,
        .bottom = candidate.transcript_area.bottom - 1,
    };
    const source = &source_value;
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        source,
        projection_area,
    );
    errdefer prepared.deinit(alloc);
    const facts = try runtime.prepareTranscriptScrollFactsForFrame(
        alloc,
        &prepared,
        false,
        false,
    );
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    const footer_rows = render_engine.footer_layout.resolve(.{
        .footer_top_for_extra = candidate.footer_area.top,
        .terminal_rows = layout.rows,
        .activity_offset = 0,
        .extra_input_rows = 0,
        .input_extra = 0,
        .composer_top_chrome_rows = 0,
        .picker_rows = 0,
        .banner_active = false,
    });
    var plan = candidate.toPaintPlan(.{
        .footer_rows = footer_rows,
        .viewport = prepared.selection,
        .cursor_target = .{
            .row = prepared.cursor.cursor_row,
            .col = prepared.cursor.cursor_col,
            .visible = true,
        },
    });
    const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate);
    try std.testing.expectError(
        error.InvalidTranscriptTransition,
        runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            source,
            &prepared,
            target_layout,
            .{
                .top = projection_area.top,
                .bottom = target_layout.transcript_area.bottom + 1,
            },
            scroll_plan,
            facts,
            false,
            false,
        ),
    );
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
        alloc,
        source,
        &prepared,
        target_layout,
        projection_area,
        scroll_plan,
        facts,
        false,
        false,
    );
    try std.testing.expectEqual(projection_area.bottom, resolved.selection().bottom_row);
    try std.testing.expectEqual(
        candidate.transcript_area.bottom,
        resolved.target_layout.transcript_area.bottom,
    );
    resolved.applyToPaintPlan(&plan);
    var transition = try runtime.sealTranscriptTransition(
        alloc,
        source,
        &prepared,
        &plan,
        resolved,
    );
    prepared.deinit(alloc);
    defer transition.deinit(alloc);
    try std.testing.expectEqual(
        candidate.transcript_area.bottom,
        transition.target_layout.transcript_area.bottom,
    );
}

test "history recovery preserves retained geometry and stages painted frames" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |repaint| {
        const layout = invalidationTestLayout();
        var runtime = TranscriptRuntime{ .layout = layout, .owned_top_row = 1 };
        defer runtime.deinit(alloc);
        var flow: std.ArrayList(u8) = .empty;
        defer flow.deinit(alloc);
        for (0..79) |_| try flow.appendSlice(alloc, "row\n");
        try flow.appendSlice(alloc, "row");
        var source = try source_preparation.prepareFullTranscriptViewportSource(
            &runtime,
            alloc,
            try alloc.dupe(u8, flow.items),
        );
        defer source.deinit(alloc);
        const activity = render_engine.frame_layout.ActivityState{ .thinking = .{
            .gap_above_activity = 0,
            .footer_gap_after_activity = 1,
        } };
        const frame_input = render_engine.frame_layout.SolveInput{
            .terminal = layout,
            .owned_top = 1,
            .footer = .{ .natural_rows = 3, .min_rows = 3, .max_rows = 3 },
            .transcript = source.preview,
            .activity = activity,
        };
        const candidate = render_engine.frame_layout.solve(frame_input);
        var prior_input = frame_input;
        if (repaint) prior_input.footer = .{ .natural_rows = 5, .min_rows = 5, .max_rows = 5 };
        const committed = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(
            render_engine.frame_layout.solve(prior_input),
        );
        runtime.committed_frame_layout = committed;
        const committed_selection = ViewportSelection{
            .top_row = 1,
            .bottom_row = 16,
            .start_line = 62,
            .partial_skip_rows = 0,
            .line_count = 80,
            .last_visible_row = 16,
            .replaceable_start_row = 1,
        };
        // A pending card left fewer canonical rows in the committed frame.
        runtime.transcript_commit_state = .{ .stable = .{
            .history_catchup_pending = false,
            .selection = committed_selection,
            .visual_offset = 64,
            .history_visual_offset = 62,
            .total_visual_rows = 80,
            .flow = try alloc.dupe(u8, flow.items),
            .cursor_row = 17,
            .cursor_col = 1,
            .occupied_last_row = 16,
            .occupied_last_row_blank = false,
            .layout_id = committed.layout_id,
            .normal_buffer_recovery_pending = true,
        } };
        try paintCommittedViewIntoShadowForTest(&runtime, null);
        const area = render_engine.frame_layout.FrameRect{ .top = 1, .bottom = if (repaint) 16 else 18 };
        var metrics: Metrics = .{};
        var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForFrame(
            alloc,
            &metrics,
            &source,
            area,
            repaint,
        );
        defer prepared.deinit(alloc);
        const facts = try runtime.prepareTranscriptScrollFactsForFrame(
            alloc,
            &prepared,
            repaint,
            false,
        );
        const scroll = render_engine.frame_scroll_plan.merge(layout.rows, 1, 0, facts.planned_rows);
        if (repaint) {
            try std.testing.expectEqual(@as(u32, 64), facts.target_visual_offset);
            try std.testing.expectEqual(@as(u32, 0), facts.semantic_rows);
        }
        const resolved = try runtime.resolveTranscriptTransitionTargetForFrameInArea(
            alloc,
            &source,
            &prepared,
            render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate),
            area,
            scroll,
            facts,
            repaint,
            false,
        );
        if (repaint) {
            try std.testing.expect(resolved.bodyDisposition() == .paint);
            try std.testing.expectEqual(@as(usize, 62), resolved.selection().start_line);
            try std.testing.expectEqual(@as(u16, 17), resolved.cursorRow());
            try std.testing.expectEqual(@as(u16, 1), resolved.cursorCol());
            try std.testing.expectEqual(@as(u16, 16), resolved.selection().last_visible_row);
        } else {
            try std.testing.expect(resolved.bodyDisposition() == .retain_committed);
            try std.testing.expectEqualDeep(committed_selection, resolved.selection());
            try std.testing.expectEqual(@as(u16, 17), resolved.cursorRow());
            try std.testing.expectEqual(@as(u16, 1), resolved.cursorCol());
        }
        const footer_rows = render_engine.footer_layout.resolve(.{
            .footer_top_for_extra = candidate.footer_area.top,
            .terminal_rows = layout.rows,
            .activity_offset = 0,
            .extra_input_rows = 0,
            .input_extra = 0,
            .composer_top_chrome_rows = 0,
            .picker_rows = 0,
            .banner_active = false,
        });
        var plan = candidate.toPaintPlan(.{
            .footer_rows = footer_rows,
            .viewport = resolved.selection(),
            .activity = render_engine.activity_placement.resolve(
                .{ .turn_thinking = .{ .label = "Thinking" } },
                activity,
                candidate,
            ),
            .cursor_target = .{
                .row = resolved.cursorRow(),
                .col = resolved.cursorCol(),
                .visible = true,
            },
        });
        if (repaint) try plan.invalidation.append(.{ .reason = .external_clear, .top = 1, .bottom = 18 });
        var transition = try runtime.sealTranscriptTransition(alloc, &source, &prepared, &plan, resolved);
        defer transition.deinit(alloc);
        try std.testing.expectEqualDeep(resolved.selection(), transition.selection);
        try std.testing.expectEqual(resolved.cursorRow(), transition.cursor_row);
        try std.testing.expectEqual(resolved.cursorCol(), transition.cursor_col);
    }
}

test "transition commit keeps unplanned physical scroll as recovery debt" {
    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 1, 0, 2);
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = scroll_plan,
        .document_append = .{},
        .materialized_without_append = .{},
        .semantic_rows = 2,
        .semantic_progress_rows = 2,
        .target_flow = &.{},
        .target_cache = .empty,
        .folded_summary_indices = &.{},
        .target_layout = .{
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
        .selection = .{
            .top_row = 1,
            .bottom_row = 4,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 2,
        },
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 2,
        .cursor_row = 4,
        .cursor_col = 1,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 4,
        .trace_transcript_frame = false,
        .trace_visible_rows = 4,
    };

    const result = testFrameCommitResult(scroll_plan.terminal_scroll_rows + 1, .committed);
    const commit = resolveTranscriptTransitionCommit(
        &transition,
        result,
        scroll_plan.commit(result.terminal_scroll_rows_committed),
    );
    try std.testing.expectEqual(@as(u32, 2), commit.accepted.semantic_rows);
    try std.testing.expectEqual(@as(u32, 0), commit.remaining_semantic_rows);
    try std.testing.expectEqual(@as(u16, 1), commit.remaining_unplanned_scroll_rows);
    try std.testing.expect(!commit.complete);
    try std.testing.expect(!commit.stable);

    var runtime = TranscriptRuntime{
        .layout = testLayoutWithRows(8),
        .owned_top_row = 1,
        .viewport_top_row = 1,
    };
    defer runtime.deinit(std.testing.allocator);
    runtime.consumeFrameScrollCommit(
        std.testing.allocator,
        scroll_plan,
        result,
        &transition,
    );
    const diagnostic = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(TranscriptCommitDiagnosticState.recovering, diagnostic.state);
    try std.testing.expectEqual(@as(u16, 1), diagnostic.remaining_unplanned_scroll_rows);
}

fn frameInlineScrollBudget(resize_reflow_rows: u16, semantic_rows: u32) u16 {
    return frameInlineScrollBudgetCapped(
        resize_reflow_rows,
        semantic_rows,
        std.math.maxInt(u32),
    );
}

test "a line fx wrote marks the text entry that shows it, and nothing else" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    // A tool row is last, so there is no text to mark.
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read a.txt\n", .tool_status);
    runtime.markOperationalText();
    try std.testing.expect(runtime.notebook.entries.items[0] == .raw_bytes);

    const assistant_id = try runtime.appendAssistantTurnEntry(alloc);
    const segments = runtime.lookupAssistantSegments(assistant_id).?;
    try segments.text.appendSlice(alloc, "The model stopped without a reply. Asking it to continue.\n");
    try std.testing.expect(!runtime.notebook.entries.items[1].assistant_turn.operational);
    const revision = runtime.notebook.full_transcript_content_revision;
    runtime.markOperationalText();
    try std.testing.expect(runtime.notebook.entries.items[1].assistant_turn.operational);
    // The compact view's cached rows are stale now.
    try std.testing.expect(runtime.notebook.full_transcript_content_revision != revision);

    // A snapshot keeps the mark.
    var copy = try transcript_store.cloneEntryForSnapshot(alloc, runtime.notebook.entries.items[1]);
    defer copy.deinit(alloc);
    try std.testing.expect(copy.assistant_turn.operational);
}

/// How many rows from visual row `first_row` fit in `budget` flow bytes: at
/// least one, so a row longer than the budget still moves, and at most the
/// rows one replay counts (`TransitionHistoryReplay.clear_rows`).
fn historySliceRows(
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    cols: u16,
    first_row: u32,
    budget: usize,
) u32 {
    const rows_left: u32 = @min(prepared.sourceTotalVisualRows() -| first_row, std.math.maxInt(u16));
    if (rows_left == 0) return 0;
    const start = flowOffsetBeforeVisualRow(prepared, cols, first_row);
    var fits: u32 = 1;
    var too_many: u32 = rows_left + 1;
    while (too_many - fits > 1) {
        const rows = fits + (too_many - fits) / 2;
        const end = flowOffsetBeforeVisualRow(prepared, cols, first_row + rows);
        if (end -| start <= budget) fits = rows else too_many = rows;
    }
    return fits;
}

/// The flow bytes before visual row `row`: exact inside a wrapped line, and
/// rounded to the line start where only folded lines precede it.
fn flowOffsetBeforeVisualRow(
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    cols: u16,
    row: u32,
) usize {
    return transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(prepared, cols, row) orelse
        TranscriptRuntime.flowOffsetForVisualRowsFloor(prepared, row);
}

fn expectHistorySlices(alloc: Allocator, row_text: []const u8, rows: usize, first_row: u32, expected: u32) !void {
    var runtime = TranscriptRuntime{ .layout = testLayoutWithRows(8) };
    runtime.layout.cols = 80;
    defer runtime.deinit(alloc);
    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (0..rows) |_| try flow.appendSlice(alloc, row_text);
    var source = try source_preparation.prepareFullTranscriptViewportSource(&runtime, alloc, try flow.toOwnedSlice(alloc));
    defer source.deinit(alloc);
    try source.ensureLineIndex(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, .{ .top = 1, .bottom = 4 });
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(expected, historySliceRows(&prepared, 80, first_row, history_bytes_per_frame));
}

test "a history slice holds one byte budget of rows, oldest first, and at most the rows one replay counts" {
    const alloc = std.testing.allocator;
    const row = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n";
    // 80 bytes a row: 1,638 rows fit in 128 KiB, and the 1,639th does not.
    try expectHistorySlices(alloc, row, 3000, 0, history_bytes_per_frame / row.len);
    // Near the end, the slice is the rows left.
    try expectHistorySlices(alloc, row, 3000, 2990, 10);
    // Two bytes a row: 65,536 rows fit the budget, but one replay counts at
    // most 65,535.
    try expectHistorySlices(alloc, "a\n", 70_000, 0, std.math.maxInt(u16));
}

test "an installed flow whose transcript area gains one row moves the live view up and writes its debt" {
    const alloc = std.testing.allocator;
    const layout: Layout = .{
        .rows = 73,
        .cols = 80,
        .content_bottom = 69,
        .divider_top_row = 70,
        .input_row = 71,
        .divider_bottom_row = 72,
        .hint_row = 73,
    };
    var runtime = TranscriptRuntime{
        .layout = layout,
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .has_painted_transcript = true,
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 73 },
            .body_area = .{ .top = 1, .bottom = 68 },
            .transcript_area = .{ .top = 1, .bottom = 68 },
            .footer_area = .{ .top = 69, .bottom = 73 },
            .solved_frame_height = 73,
            .terminal_rows = 73,
            .terminal_cols = 80,
        },
    };
    defer runtime.deinit(alloc);

    var flow: std.ArrayList(u8) = .empty;
    defer flow.deinit(alloc);
    for (0..980) |_| try flow.appendSlice(alloc, "row\n");
    var source_value = try source_preparation.prepareFullTranscriptViewportSource(
        &runtime,
        alloc,
        try flow.toOwnedSlice(alloc),
    );
    defer source_value.deinit(alloc);
    try source_value.ensureLineIndex(alloc);
    const source = &source_value;

    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        source,
        .{ .top = 1, .bottom = 69 },
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 980), prepared.sourceTotalVisualRows());
    try std.testing.expectEqual(@as(u32, 911), prepared.sourceVisualOffset());

    runtime.transcript_commit_state = .{
        .stable = .{
            .normal_buffer_recovery_pending = false,
            .selection = .{
                .top_row = 1,
                .bottom_row = 68,
                .start_line = 912,
                .partial_skip_rows = 0,
                .line_count = 980,
                .last_visible_row = 68,
            },
            .visual_offset = 912,
            .history_visual_offset = 0,
            .total_visual_rows = 980,
            .flow = try alloc.dupe(u8, source.bytes),
            .cursor_row = 68,
            .cursor_col = 1,
            .occupied_last_row = 68,
            .occupied_last_row_blank = false,
            .layout_id = 17,
            // The first frame painted the live view and owes every row above it.
            .history_catchup_pending = true,
        },
    };

    const facts = try runtime.prepareTranscriptScrollFactsForFrame(
        alloc,
        &prepared,
        false,
        false,
    );
    try std.testing.expectEqual(@as(u32, 911), facts.target_visual_offset);

    const target_layout: render_engine.frame_layout.CommittedLayoutSnapshot = .{
        .layout_id = 18,
        .owned_top = 1,
        .owned_band = .{ .top = 1, .bottom = 73 },
        .body_area = .{ .top = 1, .bottom = 69 },
        .transcript_area = .{ .top = 1, .bottom = 69 },
        .footer_area = .{ .top = 70, .bottom = 73 },
        .solved_frame_height = 73,
        .terminal_rows = 73,
        .terminal_cols = 80,
    };
    const scroll_plan = render_engine.frame_scroll_plan.merge(
        layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    const resolved = try runtime.resolveTranscriptTransitionTargetForFrame(
        alloc,
        source,
        &prepared,
        target_layout,
        scroll_plan,
        facts,
        false,
        false,
    );
    // The owed rows are on no screen, so the live view moves up one row in
    // the taller area; the rows above it fit one byte budget, so the history
    // replay writes all of them in this frame.
    try std.testing.expect(!facts.geometry_rebase);
    try std.testing.expectEqual(@as(usize, 911), resolved.selection().start_line);
    try std.testing.expectEqual(@as(u32, 911), resolved.target.history_visual_offset);
}

fn frameInlineScrollBudgetCapped(
    resize_reflow_rows: u16,
    semantic_rows: u32,
    semantic_cap: u32,
) u16 {
    const semantic_budget = @min(
        @min(semantic_rows, semantic_cap),
        @as(u32, std.math.maxInt(u16) - resize_reflow_rows),
    );
    return resize_reflow_rows + @as(u16, @intCast(semantic_budget));
}

fn projectionVisualRows(total_visual_rows: u32, visual_offset: u32) u16 {
    return @intCast(@min(
        total_visual_rows -| visual_offset,
        @as(u32, std.math.maxInt(u16)),
    ));
}

fn projectionVisualRowsInArea(
    total_visual_rows: u32,
    visual_offset: u32,
    area: render_engine.frame_layout.FrameRect,
) u16 {
    if (area.isEmpty()) return 0;
    return @min(
        projectionVisualRows(total_visual_rows, visual_offset),
        area.height(),
    );
}

fn visualOffsetForSelection(line_rows: []const u16, selection: ViewportSelection) u32 {
    var offset: u32 = 0;
    const end = @min(selection.start_line, line_rows.len);
    for (line_rows[0..end]) |rows| {
        offset += rows;
    }
    return offset + selection.partial_skip_rows;
}

fn reflowedRows(
    grid: *const vt_emulator.Grid,
    start_row: u16,
    end_row: u16,
    target_cols: u16,
    include_cursor: bool,
) u32 {
    if (target_cols == 0 or start_row == 0 or start_row > end_row or start_row > grid.rows) return 0;

    var total: u32 = 0;
    var row = start_row;
    const last_row = @min(end_row, grid.rows);
    while (row <= last_row) : (row += 1) {
        var occupied_col: u16 = 0;
        var col: u16 = 1;
        while (col <= grid.cols) : (col += 1) {
            const cell = grid.cellAt(row, col).?;
            if (cell.codepoint != ' ' or
                cell.combining_suffix_id != 0 or
                !cell.style.eql(.{}))
            {
                occupied_col = col;
            }
        }
        if (include_cursor and row == grid.cursor_row) {
            occupied_col = @max(occupied_col, grid.cursor_col);
        }
        total += if (occupied_col == 0)
            1
        else
            (@as(u32, occupied_col) - 1) / target_cols + 1;
    }
    return total;
}

test "reflowed rows count a combining suffix attached to a space" {
    var grid = try vt_emulator.Grid.init(std.testing.allocator, 4, 1);
    defer grid.deinit();
    try grid.feed("   \u{0301}");

    try std.testing.expectEqual(
        @as(u32, 2),
        reflowedRows(&grid, 1, 1, 2, false),
    );
}

fn invalidationTestLayout() Layout {
    return .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
}

test "frame invalidations move into one request snapshot" {
    var runtime = TranscriptRuntime{ .layout = invalidationTestLayout(), .owned_top_row = 5 };
    defer runtime.deinit(std.testing.allocator);

    try runtime.recordFrameInvalidation(.{ .reason = .resize, .top = 5, .bottom = 24 });
    try runtime.recordFrameInvalidation(.{ .reason = .external_clear, .top = 21, .bottom = 24 });

    var attempt = (try runtime.render_requests.beginAttempt()).?;
    try std.testing.expectEqual(@as(u8, 2), attempt.snapshot.invalidations.len);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.resize, attempt.snapshot.invalidations.ranges()[0].reason);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.external_clear, attempt.snapshot.invalidations.ranges()[1].reason);
    attempt.commit(0, render_request.animation_interval_ms, false);
    try std.testing.expect((try runtime.render_requests.beginAttempt()) == null);
}

test "recording a frame invalidation schedules request-owned work" {
    var runtime = TranscriptRuntime{ .layout = invalidationTestLayout(), .owned_top_row = 5 };
    defer runtime.deinit(std.testing.allocator);

    try runtime.recordFrameInvalidation(.{ .reason = .external_clear, .top = 5, .bottom = 24 });

    try std.testing.expect(runtime.render_requests.hasReason(.external_damage));
}

test "terminal reset drops stale mid-scrollback footer clear before reanchor" {
    var metrics: Metrics = .{};
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 36,
            .cols = 120,
            .content_bottom = 32,
            .divider_top_row = 33,
            .input_row = 34,
            .divider_bottom_row = 35,
            .hint_row = 36,
        },
        .owned_top_row = 22,
        .viewport_top_row = 22,
        .has_painted_transcript = true,
        .min_visible_viewport_rows = 11,
    };
    defer runtime.deinit(std.testing.allocator);
    runtime.footer_viewport.has_frame = true;
    runtime.footer_viewport.geometry.top = 25;
    runtime.footer_viewport.externally_invalidated = true;

    try runtime.recordFrameInvalidation(.{
        .reason = .external_clear,
        .top = 25,
        .bottom = 36,
    });

    try runtime.requestTerminalReset(&metrics);

    try std.testing.expectEqual(@as(u16, 1), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), runtime.viewport_top_row);
    try std.testing.expect(!runtime.footer_viewport.has_frame);
    try std.testing.expect(!runtime.footer_viewport.externally_invalidated);

    const pending = runtime.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(
        render_engine.paint_plan.FrameInvalidationReason.viewport_reanchor,
        pending.ranges()[0].reason,
    );
    try std.testing.expectEqual(@as(u16, 1), pending.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 36), pending.ranges()[0].bottom);

    var plan = render_engine.paint_plan.PaintPlan{
        .layout = runtime.layout,
        .viewport = .{
            .top_row = 1,
            .bottom_row = 3,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 3,
            .last_visible_row = 3,
            .last_visible_row_blank = false,
            .tail_kind = null,
            .replaceable_start_row = 1,
            .split_active = false,
            .split_prefix_lines = 0,
            .split_suffix_start_line = 0,
        },
        .footer = .{
            .top = 4,
            .top_divider = 4,
            .banner = 4,
            .banner_active = false,
            .input_base = 5,
            .picker_divider = 6,
            .picker_start = 7,
            .bottom_divider = 6,
            .hint = 7,
            .total_rows = 4,
        },
        .activity = .none,
        .preserved_band = render_engine.paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = 3, .owner = .transcript },
        .blank_band = render_engine.paint_plan.FrameBand.empty(.gap),
        .activity_band = render_engine.paint_plan.FrameBand.empty(.activity),
        .footer_gap_band = render_engine.paint_plan.FrameBand.empty(.gap),
        .footer_band = .{ .top = 4, .bottom = 7, .owner = .footer },
        .invalidation = pending,
        .footer_clean_allowed = false,
        .synchronized_update = false,
        .cursor_target = null,
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
    try plan.validate();

    try std.testing.expectError(
        error.InvalidInvalidationRange,
        render_engine.paint_plan.validateInvalidationRange(plan, .{
            .reason = .external_clear,
            .top = 25,
            .bottom = 36,
        }),
    );
}

test "marking transcript cache dirty also schedules transcript work" {
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(std.testing.allocator);

    runtime.markTranscriptDirty();

    try std.testing.expect(runtime.transcript_band_dirty);
    try std.testing.expect(runtime.render_requests.hasReason(.transcript));
}

test "frame invalidation overflow collapses to owned band with dominant reason" {
    var runtime = TranscriptRuntime{ .layout = invalidationTestLayout(), .owned_top_row = 7 };
    defer runtime.deinit(std.testing.allocator);

    var i: u8 = 0;
    while (i < render_engine.paint_plan.max_frame_invalidation_ranges) : (i += 1) {
        const row: u16 = 7 + i;
        try runtime.recordFrameInvalidation(.{ .reason = .external_clear, .top = row, .bottom = row });
    }
    try runtime.recordFrameInvalidation(.{ .reason = .shadow_feed_failure, .top = 12, .bottom = 12 });

    const pending = runtime.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.shadow_feed_failure, pending.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 7), pending.ranges()[0].top);
    try std.testing.expectEqual(@as(u16, 24), pending.ranges()[0].bottom);
}

test "an external clear that overflows the pending ranges still marks the shadow stale" {
    var runtime = TranscriptRuntime{ .layout = invalidationTestLayout(), .owned_top_row = 7 };
    defer runtime.deinit(std.testing.allocator);

    var i: u8 = 0;
    while (i < render_engine.paint_plan.max_frame_invalidation_ranges) : (i += 1) {
        const row: u16 = 7 + i;
        try runtime.recordFrameInvalidation(.{ .reason = .partial_write, .top = row, .bottom = row });
    }
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), runtime.render_requests.shadowStaleFrom());

    // The collapse keeps `partial_write`, the more severe reason, but the
    // clear still says the shadow does not follow the terminal from row 12
    // (`tests/tla/screen_proof/ScreenProof.tla` ShadowDiverges).
    try runtime.recordFrameInvalidation(.{ .reason = .external_clear, .top = 12, .bottom = 12 });
    const pending = runtime.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.partial_write, pending.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 12), runtime.render_requests.shadowStaleFrom());
}

test "a resize that overflows the pending ranges still asks for a resize frame" {
    var runtime = TranscriptRuntime{ .layout = invalidationTestLayout(), .owned_top_row = 7 };
    defer runtime.deinit(std.testing.allocator);

    var i: u8 = 0;
    while (i < render_engine.paint_plan.max_frame_invalidation_ranges) : (i += 1) {
        const row: u16 = 7 + i;
        try runtime.recordFrameInvalidation(.{ .reason = .partial_write, .top = row, .bottom = row });
    }
    try std.testing.expect(!runtime.render_requests.hasReason(.resize));

    try runtime.recordFrameInvalidation(.{ .reason = .resize, .top = 9, .bottom = 9 });
    const pending = runtime.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.partial_write, pending.ranges()[0].reason);
    try std.testing.expect(runtime.render_requests.hasReason(.resize));
    try std.testing.expectEqual(@as(u16, 9), runtime.render_requests.shadowStaleFrom());
}

test "preserved row acknowledgment lowers ownership and viewport boundaries" {
    var runtime = TranscriptRuntime{
        .layout = invalidationTestLayout(),
        .owned_top_row = 5,
        .viewport_top_row = 7,
    };
    defer runtime.deinit(std.testing.allocator);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, runtime.owned_top_row, 2, 0);

    try runtime.ackPreservedRowRelease(scroll_plan, 2);

    try std.testing.expectEqual(@as(u16, 3), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 5), runtime.viewport_top_row);
}

test "preserved row acknowledgment applies only committed rows inside the plan" {
    var partial = TranscriptRuntime{
        .layout = invalidationTestLayout(),
        .owned_top_row = 5,
        .viewport_top_row = 7,
    };
    defer partial.deinit(std.testing.allocator);
    const scroll_plan = render_engine.frame_scroll_plan.merge(partial.layout.rows, partial.owned_top_row, 2, 0);

    try partial.ackPreservedRowRelease(scroll_plan, 1);
    try std.testing.expectEqual(@as(u16, 4), partial.owned_top_row);
    try std.testing.expectEqual(@as(u16, 6), partial.viewport_top_row);

    var above_plan = TranscriptRuntime{
        .layout = invalidationTestLayout(),
        .owned_top_row = 5,
        .viewport_top_row = 7,
    };
    defer above_plan.deinit(std.testing.allocator);
    try above_plan.ackPreservedRowRelease(scroll_plan, 20);
    try std.testing.expectEqual(@as(u16, 3), above_plan.owned_top_row);
    try std.testing.expectEqual(@as(u16, 5), above_plan.viewport_top_row);
}

test "preserved row acknowledgment normalizes stale resize boundaries before release" {
    var full = TranscriptRuntime{
        .layout = testLayoutWithRows(5),
        .owned_top_row = 8,
        .viewport_top_row = 9,
    };
    defer full.deinit(std.testing.allocator);
    const full_plan = render_engine.frame_scroll_plan.merge(full.layout.rows, full.owned_top_row, 4, 0);
    try full.ackPreservedRowRelease(full_plan, 4);
    try std.testing.expectEqual(@as(u16, 1), full.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), full.viewport_top_row);

    var partial = TranscriptRuntime{
        .layout = testLayoutWithRows(5),
        .owned_top_row = 8,
        .viewport_top_row = 9,
    };
    defer partial.deinit(std.testing.allocator);
    const partial_plan = render_engine.frame_scroll_plan.merge(partial.layout.rows, partial.owned_top_row, 4, 0);
    try partial.ackPreservedRowRelease(partial_plan, 2);
    try std.testing.expectEqual(@as(u16, 3), partial.owned_top_row);
    try std.testing.expectEqual(@as(u16, 3), partial.viewport_top_row);
}

test "preserved row acknowledgment normalizes shrink boundaries even without accepted release" {
    var runtime = TranscriptRuntime{
        .layout = testLayoutWithRows(5),
        .owned_top_row = 8,
        .viewport_top_row = 9,
    };
    defer runtime.deinit(std.testing.allocator);
    const scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(runtime.layout.rows, runtime.owned_top_row);

    try runtime.ackPreservedRowRelease(scroll_plan, 0);

    try std.testing.expectEqual(@as(u16, 5), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 5), runtime.viewport_top_row);
}

test "preserved row acknowledgment keeps viewport at or below owned top boundary" {
    var runtime = TranscriptRuntime{
        .layout = invalidationTestLayout(),
        .owned_top_row = 5,
        .viewport_top_row = 2,
    };
    defer runtime.deinit(std.testing.allocator);
    const scroll_plan = render_engine.frame_scroll_plan.merge(runtime.layout.rows, runtime.owned_top_row, 4, 0);

    try runtime.ackPreservedRowRelease(scroll_plan, 4);

    try std.testing.expectEqual(@as(u16, 1), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), runtime.viewport_top_row);
}

test "transcript runtime owns render request state" {
    try std.testing.expect(@hasField(TranscriptRuntime, "render_requests"));
}

test "source rewrite replays unchanged history prefix after footer projection rebase" {
    try expectHistoryReplayBoundary(
        "rewrite-row-01\nrewrite-row-02\nrewrite-row-03\nrewrite-row-04\n" ++
            "rewrite-row-05\nrewrite-row-06\nrewrite-row-07\nrewrite-row-08\n" ++
            "rewrite-row-09\nrewrite-row-10\nrewrite-row-11\nrewrite-row-12\n",
        false,
    );
}

test "append pending wrap history replay starts a fresh row at a soft wrap" {
    try expectHistoryReplayBoundary(text_utils.repeat("12345678", 60), true);
}

fn expectHistoryReplayBoundary(target_flow: []const u8, source_pending_wrap: bool) !void {
    const alloc = std.testing.allocator;
    const layout: Layout = .{
        .rows = 8,
        .cols = 40,
        .content_bottom = 4,
        .divider_top_row = 5,
        .input_row = 6,
        .divider_bottom_row = 7,
        .hint_row = 8,
    };
    var runtime = TranscriptRuntime{
        .layout = layout,
        .owned_top_row = 1,
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 8 },
            .body_area = .{ .top = 1, .bottom = 4 },
            .transcript_area = .{ .top = 1, .bottom = 4 },
            .footer_area = .{ .top = 5, .bottom = 8 },
            .solved_frame_height = 8,
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
    };
    defer runtime.deinit(alloc);

    var source = try runtime.prepareFullTranscriptViewportSource(
        alloc,
        try alloc.dupe(u8, target_flow),
    );
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 4 },
    );
    defer prepared.deinit(alloc);

    const target_offset = visualOffsetForSelection(
        prepared.sourceVisualRows(),
        prepared.selection,
    );
    try std.testing.expect(target_offset > 5);
    const history_offset = target_offset - 5;
    const previous_flow = try alloc.dupe(u8, target_flow);
    previous_flow[previous_flow.len - 2] = 'X';
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .selection = prepared.selection,
        .visual_offset = target_offset,
        .history_visual_offset = history_offset,
        .total_visual_rows = totalVisualRows(prepared.sourceVisualRows()),
        .flow = previous_flow,
        .cursor_row = prepared.cursor.cursor_row,
        .cursor_col = prepared.cursor.cursor_col,
        .occupied_last_row = prepared.selection.last_visible_row,
        .occupied_last_row_blank = prepared.selection.last_visible_row_blank,
        .layout_id = 17,
        .normal_buffer_recovery_pending = true,
    } };
    try paintCommittedViewIntoShadowForTest(&runtime, null);

    const facts = runtime.planTranscriptScroll(&prepared);
    try std.testing.expect(!facts.source_compatible);
    try std.testing.expect(facts.recovery_rebase);
    try std.testing.expectEqual(target_offset, facts.target_visual_offset);
    try std.testing.expectEqual(target_offset - history_offset, facts.semantic_rows);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        0,
        facts.planned_rows,
    );
    var plan: render_engine.paint_plan.PaintPlan = .{
        .layout = runtime.layout,
        .viewport = prepared.selection,
        .footer = .{
            .top = 5,
            .top_divider = 5,
            .banner = 5,
            .banner_active = false,
            .input_base = 6,
            .picker_divider = 7,
            .picker_start = 8,
            .bottom_divider = 7,
            .hint = 8,
            .total_rows = 4,
        },
        .activity = .none,
        .preserved_band = render_engine.paint_plan.FrameBand.empty(.preserved_shell),
        .transcript_band = .{ .top = 1, .bottom = 4, .owner = .transcript },
        .activity_band = render_engine.paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 5, .bottom = 8, .owner = .footer },
        .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{
            .row = prepared.cursor.cursor_row,
            .col = prepared.cursor.cursor_col,
            .visible = true,
        },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
    var transition = try resolveAndSealTranscriptTransitionForRuntimeTest(
        &runtime,
        alloc,
        &source,
        &prepared,
        render_engine.frame_layout.CommittedLayoutSnapshot.fromPaintPlan(plan),
        &plan,
        scroll_plan,
    );
    defer transition.deinit(alloc);
    try std.testing.expect(!transition.document_append.isEmpty());
    try std.testing.expect(!transition.document_append.start_pending_wrap);
    try std.testing.expectEqual(@as(u16, 1), transition.document_append.start_col);
    const base = (try runtime.resolveTransitionAppendBase(&prepared, facts, transition.target_flow, facts.target_visual_offset, .{})).?;
    var boundary = try transcript_painter.prepareTranscriptDocumentAppend(alloc, transition.target_flow, layout.cols, base.flow_len, base.flow_len, false);
    defer boundary.deinit(alloc);
    try std.testing.expectEqual(source_pending_wrap, boundary.start_pending_wrap);
    // A history replay publishes a prefix, but the committed paint also
    // materializes the viewport. Its cursor must pair with that later byte end.
    try std.testing.expectEqual(transition.target_flow.len, transition.materialized.flow_len.?);
    for ([_]bool{ false, true }) |complete| {
        const result = render_engine.terminal_diff.FrameCommitResult{
            .bytes_written = 1,
            .changed_cells = 0,
            .full_repaint = false,
            .document_append_committed = true,
            .terminal_scroll_rows_committed = transition.scroll_plan.terminal_scroll_rows,
            .committed_cursor_row = transition.cursor_row,
            .committed_cursor_col = transition.cursor_col,
            .shadow_state = if (complete) .committed else .terminal_partial_write,
            .next_invalidation = .empty(),
        };
        const commit = resolveTranscriptTransitionCommit(&transition, result, result.scrollCommit(transition.scroll_plan));
        const endpoint = resolveRecoveryMaterializedEndpoint(&transition, result, commit);
        try std.testing.expectEqual(if (complete) @as(?usize, transition.target_flow.len) else null, endpoint.flow_len);
    }
    switch (transition.document_append.clear) {
        .rows => |rows| try std.testing.expectEqual(
            @as(u16, @intCast(facts.semantic_rows)),
            rows,
        ),
        .remainder => return error.TestExpectedHistoryReplay,
    }
}

const history_replay_committed_flow =
    "source-row-01\nsource-row-02\nsource-row-03\nsource-row-04\n";
const history_replay_target_flow = history_replay_committed_flow ++
    "target-row-05\ntarget-row-06\ntarget-row-07\ntarget-row-08\n" ++
    "target-row-09\ntarget-row-10\ntarget-row-11\ntarget-row-12\n";

/// A stable anchor that owes rows behind its view, over the rows its flow
/// shows at the transcript area: the next frame replays the history from
/// the committed source top. The caller deinits `runtime`.
fn initStableHistoryReplayForTest(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    const layout: Layout = .{
        .rows = 12,
        .cols = 40,
        .content_bottom = 8,
        .divider_top_row = 9,
        .input_row = 10,
        .divider_bottom_row = 11,
        .hint_row = 12,
    };
    runtime.* = TranscriptRuntime{
        .layout = layout,
        .owned_top_row = 5,
        .viewport_top_row = 5,
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 5,
            .owned_band = .{ .top = 5, .bottom = 12 },
            .body_area = .{ .top = 5, .bottom = 8 },
            .transcript_area = .{ .top = 5, .bottom = 8 },
            .footer_area = .{ .top = 9, .bottom = 12 },
            .solved_frame_height = 8,
            .terminal_rows = 12,
            .terminal_cols = 40,
        },
        .transcript_commit_state = .{ .stable = .{
            .normal_buffer_recovery_pending = false,
            .selection = .{
                .top_row = 5,
                .bottom_row = 8,
                .start_line = 0,
                .partial_skip_rows = 0,
                .line_count = 4,
                .last_visible_row = 8,
            },
            .visual_offset = 0,
            .history_visual_offset = 0,
            .total_visual_rows = 4,
            .flow = try alloc.dupe(u8, history_replay_committed_flow),
            .cursor_row = 8,
            .cursor_col = 1,
            .occupied_last_row = 8,
            .occupied_last_row_blank = true,
            .layout_id = 17,
            .history_catchup_pending = true,
        } },
    };
    errdefer runtime.deinit(alloc);
    try paintFlowIntoShadowForTest(runtime, history_replay_committed_flow, runtime.committed_frame_layout.transcript_area);
}

/// A frame with no reset replays the history the commit state owes, and a
/// frame that resets the terminal writes the whole flow itself, so it gets
/// no base at all.
fn expectResetGetsNoAppendBase(runtime: *TranscriptRuntime, alloc: Allocator) !void {
    var source = try runtime.prepareFullTranscriptViewportSource(alloc, try alloc.dupe(u8, history_replay_target_flow));
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, .{ .top = 1, .bottom = 8 });
    defer prepared.deinit(alloc);
    const facts = runtime.planTranscriptScroll(&prepared);

    for ([_]bool{ false, true }) |reset| {
        errdefer std.debug.print("terminal reset pending: {}\n", .{reset});
        runtime.terminal_reset_pending = reset;
        var proof_save: ?FlowBoundary = null;
        defer if (proof_save) |*boundary| boundary.deinit(alloc);
        const proof = try runtime.frameProof(alloc, &prepared, source.bytes, prepared.projectionArea(), &proof_save);
        const base = try runtime.resolveTransitionAppendBase(&prepared, facts, source.bytes, facts.target_visual_offset, proof);
        if (reset) {
            try std.testing.expect(base == null);
        } else {
            const replay = base orelse return error.TestExpectedHistoryReplay;
            try std.testing.expect(replay.history_replay != null);
        }
    }
}

test "an append from a stable anchor starts where its cursor stands in the flow" {
    var anchor: CommittedTranscriptAnchor = undefined;
    anchor.flow = @constCast("row 5\n\nrow 6\n");
    anchor.cursor_line_end_owed = false;
    try std.testing.expectEqual(@as(?usize, anchor.flow.len), TranscriptRuntime.anchorCursorFlowOffset(anchor));
    // The cursor stays at the end of `row 6`: the line feed after it is owed.
    anchor.cursor_line_end_owed = true;
    try std.testing.expectEqual(@as(?usize, anchor.flow.len - 1), TranscriptRuntime.anchorCursorFlowOffset(anchor));
    // A folded last row with no line feed in the flow has none to start before.
    anchor.flow = @constCast("row 5\n\nfolded");
    try std.testing.expectEqual(@as(?usize, null), TranscriptRuntime.anchorCursorFlowOffset(anchor));
}

test "a stable base at a line end the cursor owes is the anchor's plain append base" {
    // The append base starts before the owed line feed (FXC-4077), so a
    // check against the flow's end read it as another base and compared the
    // kept prefix again.
    var anchor: CommittedTranscriptAnchor = undefined;
    anchor.flow = @constCast("row 5\n\nrow 6\n");
    anchor.cursor_line_end_owed = true;
    var base: TranscriptRuntime.TransitionAppendBase = .{ .flow_len = anchor.flow.len - 1, .visual_offset = 0, .visual_rows = 0, .cursor_row = 1, .cursor_col = 1 };
    try std.testing.expect(TranscriptRuntime.isPlainStableAppendBase(anchor, base));
    base.flow_len = anchor.flow.len;
    try std.testing.expect(!TranscriptRuntime.isPlainStableAppendBase(anchor, base));
    anchor.cursor_line_end_owed = false;
    try std.testing.expect(TranscriptRuntime.isPlainStableAppendBase(anchor, base));
    const replay: TranscriptRuntime.TransitionHistoryReplay = undefined;
    base.history_replay = replay;
    try std.testing.expect(!TranscriptRuntime.isPlainStableAppendBase(anchor, base));
}

test "a frame that resets the terminal gets no append base from a stable anchor whose invalidation waits on its publication" {
    // The anchor's publication defers its invalidation, so the anchor stays
    // and owes its history.
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = undefined;
    try initStableHistoryReplayForTest(&runtime, alloc);
    defer runtime.deinit(alloc);
    runtime.transcript_commit_state.stable.retention_identity.publication_entries = try alloc.dupe(u32, &.{1});
    runtime.invalidateTranscriptAnchor("test");
    try std.testing.expectEqual(.stable, runtime.transcriptCommitDiagnostic().state);
    try expectResetGetsNoAppendBase(&runtime, alloc);
}

test "a frame that resets the terminal gets no append base from a recovery receipt that holds a publication and owes history" {
    // The receipt's publication lets it replay its history on a screen of
    // the size it committed at; only the reset rule at the top of
    // `resolveTransitionAppendBase` keeps a reset frame from that replay.
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = undefined;
    try initStableHistoryReplayForTest(&runtime, alloc);
    defer runtime.deinit(alloc);
    runtime.transcript_commit_state.deinit(alloc);
    runtime.transcript_commit_state = .{ .recovering = .{
        .accepted_visual_offset = 0,
        .accepted_history_visual_offset = 0,
        .attempt_total_visual_rows = 4,
        .materialized_visual_offset = 0,
        .materialized_visual_rows = 4,
        .materialized_flow_len = history_replay_committed_flow.len,
        .remaining_resize_reflow_rows = 0,
        .remaining_semantic_rows = 0,
        .remaining_semantic_progress_rows = 0,
        .dropped_semantic_rows = 0,
        .remaining_unplanned_scroll_rows = 0,
        .attempt_cols = 40,
        .projection_rebase_pending = false,
        .tracks_semantic_progress = true,
        .flow = try alloc.dupe(u8, history_replay_committed_flow),
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = true,
        .history_behind_live_view = false,
    } };
    runtime.transcript_commit_state.recovering.retention_identity.publication_entries = try alloc.dupe(u32, &.{1});
    try std.testing.expectEqual(.recovering, runtime.transcriptCommitDiagnostic().state);
    try expectResetGetsNoAppendBase(&runtime, alloc);
}

test "history replay starts at committed source top and follows resize eligibility" {
    const alloc = std.testing.allocator;
    const target_flow = history_replay_target_flow;
    var runtime: TranscriptRuntime = undefined;
    try initStableHistoryReplayForTest(&runtime, alloc);
    defer runtime.deinit(alloc);

    var source = try runtime.prepareFullTranscriptViewportSource(
        alloc,
        try alloc.dupe(u8, target_flow),
    );
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(
        alloc,
        &metrics,
        &source,
        .{ .top = 1, .bottom = 8 },
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 1), prepared.projectionArea().top);

    const facts = runtime.planTranscriptScroll(&prepared);
    try std.testing.expect(facts.source_compatible);
    try std.testing.expectEqual(@as(u32, 4), facts.target_visual_offset);
    try std.testing.expectEqual(@as(u16, 4), facts.planned_rows);

    var proof_save: ?FlowBoundary = null;
    defer if (proof_save) |*boundary| boundary.deinit(alloc);
    const proof = try runtime.frameProof(alloc, &prepared, source.bytes, prepared.projectionArea(), &proof_save);
    try std.testing.expect(proof.view_shown);
    const append_base = (try runtime.resolveTransitionAppendBase(
        &prepared,
        facts,
        source.bytes,
        facts.target_visual_offset,
        proof,
    )) orelse return error.TestExpectedHistoryReplay;
    try std.testing.expect(append_base.history_replay != null);
    try std.testing.expectEqual(
        runtime.committed_frame_layout.transcript_area.top,
        append_base.cursor_row,
    );
    try std.testing.expectEqual(@as(u16, 1), append_base.cursor_col);

    const scroll_plan = render_engine.frame_scroll_plan.merge(
        runtime.layout.rows,
        runtime.owned_top_row,
        runtime.owned_top_row - 1,
        facts.planned_rows,
    );
    try std.testing.expectEqual(@as(u16, 4), scroll_plan.preserved_release_rows);
    try std.testing.expectEqual(@as(u16, 8), scroll_plan.terminal_scroll_rows);

    runtime.resize_history_row_delta = 1;
    const resize_facts = runtime.planTranscriptScroll(&prepared);
    const resize_append_base = (try runtime.resolveTransitionAppendBase(
        &prepared,
        resize_facts,
        source.bytes,
        resize_facts.target_visual_offset,
        proof,
    )) orelse return error.TestExpectedNaturalAppendBase;
    try std.testing.expect(resize_append_base.history_replay == null);
}

/// Paints `flow` into the runtime's shadow as a committed frame shows it:
/// the flow's last rows in `area`, through the transcript painter and the
/// frame builder, so a fixture's receipt or anchor states rows the shadow
/// really holds (`TranscriptRuntime.screenProofRun` reads them). Writes no
/// terminal byte. It allocates from the testing allocator, never from the
/// one a test gives fx, so a test that fails fx's allocations sees only
/// fx's own.
fn paintFlowIntoShadowForTest(
    runtime: *TranscriptRuntime,
    flow: []const u8,
    area: render_engine.frame_layout.FrameRect,
) !void {
    const alloc = std.testing.allocator;
    if (runtime.shadow_vt) |shadow| if (shadow.cols != runtime.layout.cols or shadow.rows != runtime.layout.rows) runtime.disableShadowVt();
    try runtime.enableShadowVt(alloc);
    var source = try runtime.prepareFullTranscriptViewportSource(alloc, try alloc.dupe(u8, flow));
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, area);
    defer prepared.deinit(alloc);
    const rows = runtime.layout.rows;
    const empty = render_engine.paint_plan.FrameBand.empty;
    const plan: render_engine.paint_plan.PaintPlan = .{
        .layout = runtime.layout,
        .viewport = prepared.selection,
        .footer = .{
            .top = rows,
            .top_divider = rows,
            .banner = rows,
            .input_base = rows,
            .picker_divider = rows,
            .picker_start = rows,
            .bottom_divider = rows,
            .hint = rows,
            .total_rows = 0,
        },
        .activity = .none,
        .preserved_band = empty(.preserved_shell),
        .transcript_band = .{ .top = area.top, .bottom = area.bottom, .owner = .transcript },
        .blank_band = empty(.gap),
        .activity_band = empty(.activity),
        .footer_band = empty(.footer),
        .invalidation = .empty(),
        .footer_clean_allowed = true,
        .synchronized_update = false,
        .cursor_target = .{ .row = 1, .col = 1, .visible = false },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
    const Paint = struct {
        runtime: *TranscriptRuntime,
        alloc: Allocator,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,

        fn paint(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = try self.runtime.paintPreparedTranscriptIntoSurface(self.alloc, surface, self.prepared);
        }

        fn discard(_: *anyopaque, _: *Metrics, _: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
            return .complete;
        }
    };
    var painter = Paint{ .runtime = runtime, .alloc = alloc, .prepared = &prepared };
    const saved_sink = runtime.test_frame_sink;
    runtime.test_frame_sink = .{ .ctx = &painter, .write_frame = Paint.discard };
    defer runtime.test_frame_sink = saved_sink;
    const result = try render_engine.frame_builder.buildAndFlushFrame(alloc, runtime, &metrics, .{
        .plan = plan,
        .body = .transcript,
        .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(rows, runtime.owned_top_row),
        .body_painter = .{ .ctx = &painter, .paint = Paint.paint },
    });
    if (result.shadow_state != .committed) return error.TestShadowPaintFailed;
}

/// Paints `flow`'s visual rows from `first_row` into the runtime's shadow, at
/// `area`'s top and at most as many as the area holds, as an append from
/// that row would write them (`paintFlowIntoShadowForTest`).
fn paintFlowRowsIntoShadowForTest(
    runtime: *TranscriptRuntime,
    flow: []const u8,
    first_row: u32,
    area: render_engine.frame_layout.FrameRect,
) !void {
    const alloc = std.testing.allocator;
    var source = try runtime.prepareFullTranscriptViewportSource(alloc, try alloc.dupe(u8, flow));
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, area);
    defer prepared.deinit(alloc);
    const cols = runtime.layout.cols;
    // A view that starts at or past the flow's last row shows no row of it.
    if (first_row >= prepared.sourceTotalVisualRows()) return paintFlowIntoShadowForTest(runtime, "", area);
    const start = transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, first_row) orelse return error.TestRowNotInFlow;
    var end = @min(flow.len, transcript_painter.preparedTranscriptFlowOffsetForVisualOffset(&prepared, cols, first_row + area.height()) orelse flow.len);
    // The last row's line end starts no row of its own.
    if (end > start and flow[end - 1] == '\n') end -= 1;
    try paintFlowIntoShadowForTest(runtime, flow[@min(start, end)..end], area);
}

/// Scrolls the runtime's shadow up by `rows`, as a frame whose terminal
/// write scrolled that many rows and was cut before any other byte leaves the
/// terminal. For fixtures that commit a partial result by hand.
pub fn scrollShadowForTest(runtime: *TranscriptRuntime, rows: u32) !void {
    if (rows == 0) return;
    const shadow = runtime.shadow_vt orelse return;
    var buf: [32]u8 = undefined;
    try shadow.feed(try std.mem.print(&buf, "\x1b[{d};1H", .{shadow.rows}));
    for (0..rows) |_| try shadow.feed("\n");
}

/// Paints into the runtime's shadow the rows its committed state says the
/// screen shows, from the committed transcript area's top: a stable
/// anchor's view, a recovery's projection from its accepted progress, or,
/// after a frame that deferred its projection, the view it painted from
/// `deferred_view`. For fixtures that commit a frame result by hand, so that
/// the shadow holds the rows the result claims.
pub fn paintCommittedViewIntoShadowForTest(runtime: *TranscriptRuntime, deferred_view: ?u32) !void {
    const area = runtime.committed_frame_layout.transcript_area;
    if (area.isEmpty()) return;
    switch (runtime.transcript_commit_state) {
        .invalid => {},
        .stable => |anchor| try paintFlowRowsIntoShadowForTest(runtime, anchor.flow, committedProjectionVisualOffset(anchor), area),
        .recovering => |receipt| try paintFlowRowsIntoShadowForTest(runtime, receipt.flow, deferred_view orelse receipt.accepted_visual_offset, area),
    }
}

/// The append base a frame resolves from a recovery receipt whose endpoint
/// is the end of its first eight rows, with the recovery resumable, when
/// the shadow shows `shown` in the transcript area (rows 1 to 4).
/// Where the recovery tests' screen has its footer: under the transcript
/// area, as the TUI's, or nowhere, as fx ask's, so the area ends at the
/// screen's last row.
const RecoveryTestFooter = enum { under_area, none };

fn recoveringAppendBaseForShown(shown: []const u8) !?TranscriptRuntime.TransitionAppendBase {
    return recoveringAppendBaseForShownWith(shown, .under_area, null);
}

/// The text of the screen row an append base starts on, as the shadow holds
/// it, the text of the first row the append writes there, and whether the
/// shadow row's cells, style included, are the cells that row writes.
const RewrittenRowForTest = struct {
    shown: std.ArrayList(u8) = .empty,
    written: []const u8 = "",
    same_cells: bool = false,

    fn deinit(self: *RewrittenRowForTest) void {
        self.shown.deinit(std.testing.allocator);
        std.testing.allocator.free(self.written);
    }
};

fn recoveringAppendBaseForShownWith(
    shown: []const u8,
    footer: RecoveryTestFooter,
    rewritten: ?*RewrittenRowForTest,
) !?TranscriptRuntime.TransitionAppendBase {
    const alloc = std.testing.allocator;
    const committed_flow =
        "recover-row-01\nrecover-row-02\nrecover-row-03\nrecover-row-04\n" ++
        recovering_rows_5_to_8 ++ "\n";
    const target_flow = committed_flow ++
        "recover-row-09\nrecover-row-10\nrecover-row-11\nrecover-row-12\n";
    const area: render_engine.frame_layout.FrameRect = .{ .top = 1, .bottom = 4 };
    const screen_rows: u16 = switch (footer) {
        .under_area => 8,
        .none => 4,
    };
    var runtime = TranscriptRuntime{
        .layout = switch (footer) {
            .under_area => .{
                .rows = 8,
                .cols = 40,
                .content_bottom = 4,
                .divider_top_row = 5,
                .input_row = 6,
                .divider_bottom_row = 7,
                .hint_row = 8,
            },
            .none => .{
                .rows = 4,
                .cols = 40,
                .content_bottom = 4,
                .divider_top_row = 4,
                .input_row = 4,
                .divider_bottom_row = 4,
                .hint_row = 4,
            },
        },
        .owned_top_row = 1,
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = screen_rows },
            .body_area = area,
            .transcript_area = area,
            .footer_area = switch (footer) {
                .under_area => .{ .top = 5, .bottom = 8 },
                .none => .{ .top = 0, .bottom = 0 },
            },
            .solved_frame_height = screen_rows,
            .terminal_rows = screen_rows,
            .terminal_cols = 40,
        },
    };
    defer runtime.deinit(alloc);
    try paintFlowIntoShadowForTest(&runtime, shown, area);
    runtime.transcript_commit_state = .{ .recovering = .{
        .accepted_visual_offset = 4,
        .accepted_history_visual_offset = 4,
        .attempt_total_visual_rows = 8,
        .materialized_visual_offset = 4,
        .materialized_visual_rows = 4,
        .materialized_flow_len = committed_flow.len,
        .remaining_resize_reflow_rows = 0,
        .remaining_semantic_rows = 4,
        .remaining_semantic_progress_rows = 4,
        .dropped_semantic_rows = 0,
        .remaining_unplanned_scroll_rows = 0,
        .attempt_cols = 40,
        .projection_rebase_pending = false,
        .tracks_semantic_progress = true,
        .flow = try alloc.dupe(u8, committed_flow),
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .history_behind_live_view = false,
    } };

    var source = try runtime.prepareFullTranscriptViewportSource(alloc, try alloc.dupe(u8, target_flow));
    defer source.deinit(alloc);
    var metrics: Metrics = .{};
    var prepared = try runtime.prepareTranscriptSurfacePaintFromSourceForArea(alloc, &metrics, &source, area);
    defer prepared.deinit(alloc);
    const facts: TranscriptScrollFacts = .{
        .publication_hold = .none,
        .source_visual_offset = 4,
        .target_visual_offset = 8,
        .resize_reflow_rows = 0,
        .semantic_rows = 4,
        .semantic_progress_rows = 4,
        .planned_rows = 4,
        .source_compatible = true,
        .recovery_progress_compatible = true,
        .recovery_tracks_semantic_progress = true,
        .recovery_projection_deferred = false,
        .history_behind_live_view = false,
        .finality_hold = false,
    };
    var save: ?FlowBoundary = null;
    defer if (save) |*boundary| boundary.deinit(alloc);
    const proof = try runtime.frameProof(alloc, &prepared, source.bytes, area, &save);
    const base = try runtime.resolveTransitionAppendBase(&prepared, facts, source.bytes, facts.target_visual_offset, proof);
    if (rewritten) |row| if (base) |resolved| {
        const shadow = runtime.shadow_vt orelse return error.TestExpectedShadowVt;
        try shadow.rowTextTrimmed(resolved.cursor_row, &row.shown);
        const rest = source.bytes[resolved.flow_len..];
        const first_row = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
        var written = try vt_emulator.Grid.init(alloc, shadow.cols, 1);
        defer written.deinit();
        try written.feed(first_row);
        row.same_cells = vt_emulator.Grid.rowsMatchAt(shadow.*, resolved.cursor_row, written, 1);
        var written_text: std.ArrayList(u8) = .empty;
        defer written_text.deinit(alloc);
        try written.rowTextTrimmed(1, &written_text);
        row.written = try written_text.toOwnedSlice(alloc);
    };
    return base;
}

const recovering_rows_1_to_4 =
    "recover-row-01\nrecover-row-02\nrecover-row-03\nrecover-row-04\n";
/// Row 8 is bold, so a row compare sees its style.
const recovering_rows_5_to_8 =
    "recover-row-05\nrecover-row-06\nrecover-row-07\n\x1b[1mrecover-row-08\x1b[22m";

test "a recovery whose proven rows reach the screen's last row starts its append at that row" {
    // With no footer the area's last row is the screen's: the row under the
    // run is off the screen, so the append starts at the last proven row and
    // writes it again, and its next line feed scrolls the screen.
    var rewritten: RewrittenRowForTest = .{};
    defer rewritten.deinit();
    const resumed = (try recoveringAppendBaseForShownWith(
        recovering_rows_1_to_4 ++ recovering_rows_5_to_8,
        .none,
        &rewritten,
    )) orelse return error.TestExpectedRecoveringAppendBase;
    try std.testing.expectEqual(@as(u32, 4), resumed.visual_offset);
    try std.testing.expectEqual(@as(u16, 3), resumed.visual_rows);
    try std.testing.expectEqual(recovering_rows_1_to_4.len + "recover-row-05\nrecover-row-06\nrecover-row-07\n".len, resumed.flow_len);
    try std.testing.expectEqual(@as(u16, 4), resumed.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), resumed.cursor_col);
    // The append writes the last row again with the cells it holds.
    try std.testing.expectEqualStrings("recover-row-08", rewritten.shown.items);
    try std.testing.expectEqualStrings(rewritten.shown.items, rewritten.written);
    try std.testing.expect(rewritten.same_cells);
}

test "a recovery appends under the rows the shadow proves from its progress" {
    // The area shows rows 5 to 8, the receipt's progress: the append starts
    // under them.
    const resumed = (try recoveringAppendBaseForShown(
        recovering_rows_1_to_4 ++ recovering_rows_5_to_8,
    )) orelse return error.TestExpectedRecoveringAppendBase;
    try std.testing.expectEqual(@as(u32, 4), resumed.visual_offset);
    try std.testing.expectEqual(@as(u16, 4), resumed.visual_rows);
    try std.testing.expectEqual(recovering_rows_1_to_4.len + recovering_rows_5_to_8.len + 1, resumed.flow_len);
    try std.testing.expectEqual(@as(u16, 5), resumed.cursor_row);
    try std.testing.expect(resumed.history_replay == null);
}

/// The append base when the shadow proves no row of the progress: it writes
/// every row from the progress on, from the area's top, so a scroll pushes
/// only rows it wrote (`tests/tla/screen_proof/ScreenProof.tla` FrameOps).
fn expectRecoveryAppendsFromAreaTop(shown: []const u8) !void {
    const resumed = (try recoveringAppendBaseForShown(shown)) orelse return error.TestExpectedRecoveringAppendBase;
    try std.testing.expectEqual(@as(u32, 4), resumed.visual_offset);
    try std.testing.expectEqual(@as(u16, 0), resumed.visual_rows);
    try std.testing.expectEqual(recovering_rows_1_to_4.len, resumed.flow_len);
    try std.testing.expectEqual(@as(u16, 1), resumed.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), resumed.cursor_col);
}

test "a recovery whose area shows other rows than its progress appends every row from the area's top" {
    // One row before the progress, then one row after it.
    try expectRecoveryAppendsFromAreaTop(recovering_rows_1_to_4 ++ "recover-row-05\nrecover-row-06\nrecover-row-07");
    try expectRecoveryAppendsFromAreaTop(
        recovering_rows_1_to_4 ++ recovering_rows_5_to_8 ++ "\nrecover-row-09",
    );
}

test "a recovery whose area shows no transcript row appends every row from the area's top" {
    try expectRecoveryAppendsFromAreaTop("");
}

test "preserved source rewrite holds the normal buffer at committed history" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 8 },
            .body_area = .{ .top = 1, .bottom = 4 },
            .transcript_area = .{ .top = 1, .bottom = 4 },
            .footer_area = .{ .top = 5, .bottom = 8 },
            .solved_frame_height = 8,
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
        .transcript_commit_state = .{ .stable = .{
            .history_catchup_pending = false,
            .normal_buffer_recovery_pending = false,
            .selection = .{
                .top_row = 1,
                .bottom_row = 4,
                .start_line = 2,
                .partial_skip_rows = 0,
                .line_count = 6,
                .last_visible_row = 4,
            },
            .visual_offset = 5,
            .history_visual_offset = 2,
            .total_visual_rows = 6,
            .flow = try alloc.dupe(u8, "old source\n"),
            .cursor_row = 4,
            .cursor_col = 1,
            .occupied_last_row = 4,
            .occupied_last_row_blank = false,
            .layout_id = 17,
        } },
    };
    defer runtime.deinit(alloc);

    runtime.reconcileTranscriptCommitSourceWithRewriteMode(
        "rewritten source\n",
        false,
        "test rewrite",
        .preserve_same_epoch,
    );

    switch (runtime.transcript_commit_state) {
        .stable => |anchor| {
            try std.testing.expect(anchor.normal_buffer_recovery_pending);
            try std.testing.expectEqual(
                anchor.history_visual_offset,
                committedProjectionVisualOffset(anchor),
            );
        },
        .invalid, .recovering => return error.TestExpectedStableTranscript,
    }
}

test "a target between the on-screen history offset and the logical offset is not a rewind" {
    const runtime = TranscriptRuntime{
        .layout = .{
            .rows = 8,
            .cols = 40,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .committed_frame_layout = .{
            .layout_id = 17,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 8 },
            .body_area = .{ .top = 1, .bottom = 4 },
            .transcript_area = .{ .top = 1, .bottom = 4 },
            .footer_area = .{ .top = 5, .bottom = 8 },
            .solved_frame_height = 8,
            .terminal_rows = 8,
            .terminal_cols = 40,
        },
    };
    const selection: ViewportSelection = .{
        .top_row = 1,
        .bottom_row = 4,
        .start_line = 2,
        .partial_skip_rows = 0,
        .line_count = 6,
        .last_visible_row = 4,
    };
    // The footer shrank during a long turn: the logical offset is 30, and the
    // screen shows the history offset, 27.
    const anchor: CommittedTranscriptAnchor = .{
        .history_catchup_pending = false,
        .selection = selection,
        .visual_offset = 30,
        .history_visual_offset = 27,
        .total_visual_rows = 40,
        .flow = &.{},
        .cursor_row = 4,
        .cursor_col = 1,
        .occupied_last_row = 4,
        .occupied_last_row_blank = false,
        .layout_id = 17,
        .normal_buffer_recovery_pending = true,
    };
    const target: TranscriptRuntime.TransitionTarget = .{
        .selection = selection,
        .visual_offset = 28,
        .history_visual_offset = 27,
        .source_endpoint_visual_offset = 28,
        .total_visual_rows = 40,
        .cursor_row = 4,
        .cursor_col = 1,
        .measured_history_origin = null,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
    };
    const facts: TranscriptScrollFacts = .{
        .finality_hold = false,
        .publication_hold = .none,
        .resize_reflow_rows = 0,
        .semantic_rows = 0,
        .semantic_progress_rows = 0,
        .planned_rows = 0,
        .source_compatible = true,
        .geometry_rebase = false,
        .target_visual_offset = 28,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
    };

    try std.testing.expect(!runtime.paintedStableTargetWouldRewind(target, anchor, facts, false));

    // The boundaries: a target at the on-screen history offset stays where the
    // screen is, and a target at the logical offset is the projection itself.
    // Neither moves back.
    var on_history = target;
    on_history.visual_offset = 27;
    on_history.history_visual_offset = 27;
    on_history.source_endpoint_visual_offset = 27;
    var on_history_facts = facts;
    on_history_facts.target_visual_offset = 27;
    try std.testing.expect(!runtime.paintedStableTargetWouldRewind(on_history, anchor, on_history_facts, false));

    var on_logical = target;
    on_logical.visual_offset = 30;
    on_logical.history_visual_offset = 30;
    on_logical.source_endpoint_visual_offset = 30;
    var on_logical_facts = facts;
    on_logical_facts.target_visual_offset = 30;
    try std.testing.expect(!runtime.paintedStableTargetWouldRewind(on_logical, anchor, on_logical_facts, false));

    // A target behind the on-screen offset is still a rewind. Its history
    // offset matches its visual offset, as TransitionTarget.init sets them.
    var behind = target;
    behind.visual_offset = 26;
    behind.history_visual_offset = 26;
    behind.source_endpoint_visual_offset = 26;
    var behind_facts = facts;
    behind_facts.target_visual_offset = 26;
    try std.testing.expect(runtime.paintedStableTargetWouldRewind(behind, anchor, behind_facts, false));

    // Without pending recovery, the logical offset 30 is the projection, so 28
    // still rewinds.
    var settled = anchor;
    settled.normal_buffer_recovery_pending = false;
    settled.history_visual_offset = 30;
    try std.testing.expect(runtime.paintedStableTargetWouldRewind(target, settled, facts, false));
}

test "frame scroll commit consumption releases rows before transition advancement" {
    var runtime = TranscriptRuntime{
        .layout = testLayoutWithRows(8),
        .owned_top_row = 4,
        .viewport_top_row = 4,
    };
    defer runtime.deinit(std.testing.allocator);

    const scroll_plan = render_engine.frame_scroll_plan.merge(8, 4, 3, 1);
    var transition = TranscriptTransition{
        .history_settle_pending = false,
        .resize_reflow_rows = 0,
        .recovery_projection_deferred = false,
        .recovery_tracks_semantic_progress = false,
        .history_behind_live_view = false,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
        .scroll_plan = scroll_plan,
        .document_append = .{},
        .materialized_without_append = .{},
        .semantic_rows = 1,
        .semantic_progress_rows = 1,
        .target_flow = &.{},
        .target_cache = .empty,
        .folded_summary_indices = &.{},
        .target_layout = .{
            .layout_id = 18,
            .owned_top = 1,
            .owned_band = .{ .top = 1, .bottom = 8 },
            .body_area = .{ .top = 1, .bottom = 4 },
            .transcript_area = .{ .top = 1, .bottom = 4 },
            .footer_area = .{ .top = 5, .bottom = 8 },
            .solved_frame_height = 8,
            .terminal_rows = 8,
            .terminal_cols = 80,
        },
        .selection = .{
            .top_row = 1,
            .bottom_row = 4,
            .start_line = 1,
            .partial_skip_rows = 0,
            .line_count = 4,
            .last_visible_row = 4,
        },
        .visual_offset = 1,
        .history_visual_offset = 1,
        .total_visual_rows = 5,
        .cursor_row = 4,
        .cursor_col = 1,
        .replaceable_last_line = false,
        .replaceable_start = 0,
        .replaceable_row = 4,
        .trace_transcript_frame = false,
        .trace_visible_rows = 4,
    };
    defer transition.deinit(std.testing.allocator);

    const result = testFrameCommitResult(scroll_plan.terminal_scroll_rows, .committed);
    runtime.consumeFrameScrollCommit(
        std.testing.allocator,
        scroll_plan,
        result,
        &transition,
    );

    try std.testing.expect(transition.consumed);
    try std.testing.expectEqual(@as(u16, 1), runtime.owned_top_row);
    try std.testing.expectEqual(@as(u16, 1), runtime.viewport_top_row);
    const committed = runtime.transcriptCommitDiagnostic();
    try std.testing.expectEqual(TranscriptCommitDiagnosticState.stable, committed.state);
    try std.testing.expectEqual(@as(u32, 1), committed.visual_offset);
}

fn testLayoutWithRows(rows: u16) Layout {
    return .{
        .rows = rows,
        .cols = 80,
        .content_bottom = rows,
        .divider_top_row = rows,
        .input_row = rows,
        .divider_bottom_row = rows,
        .hint_row = rows,
    };
}

test "notification bell writes standalone BEL bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "notification-bells.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var runtime = TranscriptRuntime{ .stdout_file = file };
    defer runtime.deinit(std.testing.allocator);
    var metrics: Metrics = .{};
    runtime.writeNotificationBell(&metrics);

    var bytes: [1]u8 = undefined;
    try std.testing.expectEqual(
        @as(usize, 1),
        try file.readPositionalAll(io_mod.getIo(), &bytes, 0),
    );
    try std.testing.expectEqualSlices(u8, "\x07", &bytes);
}

test {
    _ = @import("runtime_tests.zig");
}

test "changed stored result retires stale full transcript geometry" {
    for ([_]bool{ false, true }) |cancelled| {
        const request = full_transcript_page.Request{
            .content_revision = 1,
            .cols = 80,
            .anchor = .tail,
        };
        var runtime = TranscriptRuntime{
            .layout = testLayoutWithRows(24),
            .full_transcript = .{ .depth = .full },
            .full_transcript_installed_page = .{
                .source = .{ .request = request, .range = .{ .start = 0, .end = 0 } },
                .projection = .{ .styles = .{}, .measurement_cols = null },
                .measured_total_rows = 800,
                .measurement_snapshot_ready = true,
            },
        };
        defer runtime.deinit(std.testing.allocator);
        const task = try std.heap.c_allocator.create(full_transcript_worker.WindowTask);
        task.* = .{
            .request = full_transcript_worker.preparedWindowRequest(request, 800, 700, 20),
            .projection = &runtime.full_transcript_installed_page.?.projection,
            .capability = null,
        };
        task.cancel_requested.store(cancelled, .release);
        task.done.store(true, .release);
        runtime.full_transcript_window_load.task = task;

        try std.testing.expect(try runtime.pollFullTranscriptPageLoad());
        try std.testing.expect(runtime.full_transcript_installed_page == null);
    }
}

fn tailEventsWithText(alloc: Allocator, text: []const u8) ![]assistant_presentation.Event {
    const events = try alloc.alloc(assistant_presentation.Event, 1);
    errdefer alloc.free(events);
    events[0] = .{ .text = try alloc.dupe(u8, text) };
    return events;
}

test "staged assistant tail applies only the id it was staged under" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    const first = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "one"));
    const second = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "two"));
    const third = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "three"));
    try std.testing.expect(first < second and second < third);

    runtime.applyStagedAssistantTail(alloc, second);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("two", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.staged_assistant_tails.items.len);
    try std.testing.expectEqual(third, runtime.staged_assistant_tails.items[0].id);

    // Applying a stale (already freed) id changes nothing.
    runtime.applyStagedAssistantTail(alloc, first);
    runtime.applyStagedAssistantTail(alloc, second);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("two", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.staged_assistant_tails.items.len);

    runtime.applyStagedAssistantTail(alloc, third);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("three", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.staged_assistant_tails.items.len);

    runtime.applyStagedAssistantTail(alloc, third);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("three", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
}

test "staged assistant tail is freed when a newer tail replaces it and when the runtime deinits" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    _ = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "old"));
    _ = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "new"));
    runtime.deinit(alloc);
}

// Ownership rule for `assistant_tail`: only the active reply's own handoff
// (`streamAssistantChunk`, assistant blocks, `freezeAssistantTail`, explicit
// empty tail) and deliberate turn/transcript ends (`turn_summary`,
// `turn_cancellation`, user prompt, active `turn_finished`, `clearTranscript`,
// `discardAssistantAttempt`) clear the shown tail. Unrelated direct appends,
// atomic command output swaps, notices, tool status updates, and stale
// `turn_finished` events preserve the live reply.
test "unrelated appends and status updates preserve the assistant tail while own handoff and turn ends clear it" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("streaming") }};

    // Finalize turn 1 first so a stale turn_finished(1) can be tested during turn 2.
    _ = try runtime.applyTurnFinishedLifecycle(alloc, .{ .turn_id = 1, .outcome = .completed }, false);

    const cmd_id = types.ToolLifecycleId{ .turn_id = 2, .call_id = "bg-cmd" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = cmd_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh bg.sh\"}",
    } });

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    // Direct raw append, atomic pinned status, status update, command output,
    // command summary flush, notices, and stale turn_finished all preserve the tail.
    _ = try transcript_store.appendRawTranscriptEntry(&runtime, alloc, "tool status\n");
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    const pinned_id = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running helper\n");
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtomic(&runtime, alloc, pinned_id, "● Ran helper\n"));
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, cmd_id, .stdout, "late-1\nlate-2\nlate-3\n", true);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, cmd_id, true);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "info", .tone = .neutral, .body = "background note" });
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try transcript_store.writeNotice(&runtime, alloc, &metrics, .{ .topic = "call", .tone = .neutral, .body = "full-only", .visibility = .full_only }, true);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    _ = try runtime.applyTurnFinishedLifecycle(alloc, .{ .turn_id = 1, .outcome = .interrupted }, false);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    // Live reply's own handoff clears the tail atomically.
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "committed reply\n");
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);

    // Turn summary and turn cancellation clear the tail.
    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&runtime, alloc, &metrics, "  1s\n", .turn_summary);
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&runtime, alloc, &metrics, "Cancelled\n", .turn_cancellation);
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);

    // An active turn's finished lifecycle clears the tail.
    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    _ = try runtime.applyTurnFinishedLifecycle(alloc, .{ .turn_id = 7, .outcome = .interrupted }, false);
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
}

test "grouped tool updates preserve a shown assistant tail and keep the group closed through handoff" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } };
    defer runtime.deinit(alloc);
    var metrics = Metrics{};

    const group_id = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const read_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "grouped-read" };
    const cmd_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "grouped-cmd" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = read_id,
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"README.md\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = read_id,
        .outcome = .{ .kind = .completed, .summary = "Read README.md" },
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = cmd_id,
        .presentation_group_id = group_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh bg.sh\"}",
    } });

    // Before a reply follows, the grouped call stays open.
    {
        var open_source = try runtime.prepareTranscriptSource(alloc, null);
        defer open_source.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, open_source.bytes, "✓") == null);
    }

    // Showing the live reply closes the preceding group via noteTailShownChange.
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("LIVE_GROUP_REPLY") }};
    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    {
        var live_source = try runtime.prepareTranscriptSource(alloc, null);
        defer live_source.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, live_source.bytes, "LIVE_GROUP_REPLY") != null);
    }

    // Unrelated output and terminal completion for the grouped command keep
    // the live reply visible and mark the closed group complete.
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, cmd_id, .stdout, "late-1\nlate-2\nlate-3\n", true);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = cmd_id,
        .outcome = .{ .kind = .completed, .summary = "Ran sh bg.sh" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 0 } },
    } });
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    {
        var updated_source = try runtime.prepareTranscriptSource(alloc, null);
        defer updated_source.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, updated_source.bytes, "LIVE_GROUP_REPLY") != null);
        try std.testing.expect(std.mem.find(u8, updated_source.bytes, "✓") != null);
    }

    // Final handoff replaces the live tail with committed rows and keeps the closed group.
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "LIVE_GROUP_REPLY final.\n");
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
    {
        var final_source = try runtime.prepareTranscriptSource(alloc, null);
        defer final_source.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, final_source.bytes, "LIVE_GROUP_REPLY"));
        try std.testing.expect(std.mem.find(u8, final_source.bytes, "LIVE_GROUP_REPLY final.") != null);
        try std.testing.expect(std.mem.find(u8, final_source.bytes, "✓") != null);
    }
}

test "turn_finished keeps shown assistant tail while staged tails wait for the pacer" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("GATED_RESIZE_FINAL_CHUNK") }};

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    // Pacer holds an upcoming tail slot while text is still revealing.
    const empty_tail = try alloc.alloc(assistant_presentation.Event, 0);
    _ = runtime.stageAssistantTail(alloc, empty_tail);

    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = 2, .outcome = .interrupted } });
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
}

test "clearing the transcript drops a shown assistant tail" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("streaming") }};

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);

    runtime.clearTranscript(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
}

test "freezing a shown tail makes it committed entries with new ids and an empty tail" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("Streaming bold") }};

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    const first_id = runtime.notebook.next_entry_id;
    try runtime.freezeAssistantTail(alloc, "cancel");

    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    const frozen = runtime.notebook.entries.items[0].assistant_turn;
    try std.testing.expectEqual(first_id, frozen.id);
    try std.testing.expectEqual(first_id +% 1, runtime.notebook.next_entry_id);
    try std.testing.expectEqualStrings("Streaming bold", frozen.segments.text.items);
}

test "a frozen tail continues the trailing committed turn in place" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Committed line\n");
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("Streaming bold") }};

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    try runtime.freezeAssistantTail(alloc, "cancel");

    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    const text = runtime.notebook.entries.items[0].assistant_turn.segments.text.items;
    try std.testing.expect(std.mem.startsWith(u8, text, "Committed line"));
    try std.testing.expect(std.mem.endsWith(u8, text, "Streaming bold"));
}

test "an assistant block append clears the shown tail through the committed mutation" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var events = [_]assistant_presentation.Event{.{ .text = @constCast("streaming") }};

    transcript_store.setAssistantTail(&runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    _ = try runtime.appendAssistantThematicRule(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
}

test "staged assistant tail FIFO applies matching id and frees older staged entries" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    const first = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "one"));
    const second = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "two"));
    const third = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "three"));
    try std.testing.expect(first < second and second < third);
    try std.testing.expectEqual(@as(usize, 3), runtime.staged_assistant_tails.items.len);

    runtime.applyStagedAssistantTail(alloc, second);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("two", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqual(@as(usize, 1), runtime.staged_assistant_tails.items.len);
    try std.testing.expectEqual(third, runtime.staged_assistant_tails.items[0].id);

    runtime.discardStagedAssistantTail();
    try std.testing.expectEqual(@as(usize, 0), runtime.staged_assistant_tails.items.len);
}

test "incremental staged assistant tail folds skipped deltas, keeps prefix in place on open updates, and freezes cleanly on cancel" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    const s1 = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "line1\n"), try alloc.alloc(assistant_presentation.Event, 0));
    const s2 = runtime.stageAssistantTailUpdate(alloc, .staged_extend, try alloc.dupe(u8, "line2\n"), try alloc.alloc(assistant_presentation.Event, 0));
    const s3 = runtime.stageAssistantTailUpdate(alloc, .staged_extend, try alloc.dupe(u8, "line3\n"), try tailEventsWithText(alloc, "open1 open2"));
    try std.testing.expect(s1 < s2 and s2 < s3);

    runtime.applyStagedAssistantTail(alloc, s3);
    try std.testing.expectEqual(@as(usize, 2), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("line1\nline2\nline3\n", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqualStrings("open1 open2", runtime.assistant_tail.items[1].assistant_turn.segments.text.items);

    const prefix_ptr = runtime.assistant_tail.items[0].assistant_turn.segments.text.items.ptr;
    const s4 = runtime.stageAssistantTailUpdate(alloc, .staged_extend, &.{}, try tailEventsWithText(alloc, "open1 open2 open3"));
    runtime.applyStagedAssistantTail(alloc, s4);
    try std.testing.expectEqual(prefix_ptr, runtime.assistant_tail.items[0].assistant_turn.segments.text.items.ptr);
    try std.testing.expectEqualStrings("open1 open2 open3", runtime.assistant_tail.items[1].assistant_turn.segments.text.items);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.entries.items.len);

    _ = runtime.stageAssistantTailUpdate(alloc, .staged_extend, try alloc.dupe(u8, "unrevealed\n"), try alloc.alloc(assistant_presentation.Event, 0));
    try runtime.freezeAssistantTail(alloc, "cancel");
    try std.testing.expectEqual(@as(usize, 0), runtime.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.staged_assistant_tails.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "line1\nline2\nline3\nopen1 open2 open3",
        runtime.notebook.entries.items[0].assistant_turn.segments.text.items,
    );

    const next = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "fresh\n"), try alloc.alloc(assistant_presentation.Event, 0));
    runtime.applyStagedAssistantTail(alloc, next);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("fresh\n", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
}

test "applyStagedAssistantTail with an unmatched stale id drops older entries without modifying the shown tail" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    const shown = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "currently-shown"));
    runtime.applyStagedAssistantTail(alloc, shown);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("currently-shown", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);

    const first = runtime.stageAssistantTail(alloc, try tailEventsWithText(alloc, "skipped-replace"));
    const second = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "skipped-prefix\n"), try tailEventsWithText(alloc, "skipped-open"));
    try std.testing.expect(first < second);

    runtime.applyStagedAssistantTail(alloc, second + 10);
    try std.testing.expectEqual(@as(usize, 0), runtime.staged_assistant_tails.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
    try std.testing.expectEqualStrings("currently-shown", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    try std.testing.expect(!runtime.staged_tail_prefix.active);
}

test "incremental staged prefix respects notebook.max_transcript_bytes on safe boundaries" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{ .notebook = .{ .max_transcript_bytes = 24 } };
    defer runtime.deinit(alloc);

    const a = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "aaaa\nbbbb\ncccc\n"), try alloc.alloc(assistant_presentation.Event, 0));
    runtime.applyStagedAssistantTail(alloc, a);
    const b = runtime.stageAssistantTailUpdate(alloc, .staged_extend, try alloc.dupe(u8, "dddd\neeee\nffff\n"), try alloc.alloc(assistant_presentation.Event, 0));
    runtime.applyStagedAssistantTail(alloc, b);
    const kept = runtime.assistant_tail.items[0].assistant_turn.segments.text.items;
    try std.testing.expect(kept.len <= 24);
    try std.testing.expectEqualStrings("cccc\ndddd\neeee\nffff\n", kept);
}

test "staged assistant tail FIFO overflow preserves empty staged_start, bounds repeated merges, and traces merge OOM" {
    const alloc = std.testing.allocator;

    {
        var runtime: TranscriptRuntime = .{};
        defer runtime.deinit(alloc);

        const prior = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "stale-attempt\n"), try alloc.alloc(assistant_presentation.Event, 0));
        runtime.applyStagedAssistantTail(alloc, prior);
        try std.testing.expectEqualStrings("stale-attempt\n", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);

        _ = runtime.stageAssistantTailUpdate(alloc, .staged_start, &.{}, try tailEventsWithText(alloc, "open-first"));
        var last_id: u64 = 0;
        for (0..max_staged_assistant_tails) |i| {
            const delta: []u8 = if (i == 0) try alloc.dupe(u8, "fresh-line\n") else &.{};
            last_id = runtime.stageAssistantTailUpdate(alloc, .staged_extend, delta, try alloc.alloc(assistant_presentation.Event, 0));
        }
        try std.testing.expectEqual(max_staged_assistant_tails, runtime.staged_assistant_tails.items.len);
        try std.testing.expectEqual(assistant_presentation.AssistantTailMode.staged_start, runtime.staged_assistant_tails.items[0].mode);

        runtime.applyStagedAssistantTail(alloc, last_id);
        try std.testing.expectEqual(@as(usize, 1), runtime.assistant_tail.items.len);
        try std.testing.expectEqualStrings("fresh-line\n", runtime.assistant_tail.items[0].assistant_turn.segments.text.items);
    }

    {
        var runtime: TranscriptRuntime = .{ .notebook = .{ .max_transcript_bytes = 32 } };
        defer runtime.deinit(alloc);

        _ = runtime.stageAssistantTailUpdate(alloc, .staged_start, try alloc.dupe(u8, "m0000\n"), try alloc.alloc(assistant_presentation.Event, 0));
        var last_id: u64 = 0;
        var line_buf: [6]u8 = undefined;
        for (1..max_staged_assistant_tails + 128) |i| {
            const line = std.mem.print(&line_buf, "m{d:0>4}\n", .{i}) catch unreachable;
            last_id = runtime.stageAssistantTailUpdate(alloc, .staged_extend, try alloc.dupe(u8, line), try alloc.alloc(assistant_presentation.Event, 0));
            try std.testing.expect(runtime.staged_assistant_tails.items[0].prefix_delta.len <= 32);
        }
        try std.testing.expectEqual(max_staged_assistant_tails, runtime.staged_assistant_tails.items.len);
        try std.testing.expectEqual(assistant_presentation.AssistantTailMode.staged_start, runtime.staged_assistant_tails.items[0].mode);

        runtime.applyStagedAssistantTail(alloc, last_id);
        const kept = runtime.assistant_tail.items[0].assistant_turn.segments.text.items;
        try std.testing.expect(kept.len <= 32);
        try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
        try std.testing.expect(std.mem.find(u8, kept, "m4223\n") != null);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "staged-overflow-oom.log" });
        defer alloc.free(trace_path);

        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "transcript");

        var runtime: TranscriptRuntime = .{};
        defer runtime.deinit(alloc);

        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 2 });
        const fail_alloc = failing.allocator();
        const older_delta = try fail_alloc.dupe(u8, "evicted\n");
        const next_delta = try fail_alloc.dupe(u8, "kept\n");
        try runtime.staged_assistant_tails.append(alloc, .{
            .id = 1,
            .mode = .staged_start,
            .prefix_delta = older_delta,
            .events = &.{},
            .alloc = fail_alloc,
        });
        try runtime.staged_assistant_tails.append(alloc, .{
            .id = 2,
            .mode = .staged_extend,
            .prefix_delta = next_delta,
            .events = &.{},
            .alloc = fail_alloc,
        });
        runtime.staged_assistant_tails_alloc = alloc;

        runtime.evictOldestStagedAssistantTail();
        try std.testing.expectEqual(@as(usize, 1), runtime.staged_assistant_tails.items.len);
        try std.testing.expectEqual(assistant_presentation.AssistantTailMode.staged_start, runtime.staged_assistant_tails.items[0].mode);
        try std.testing.expectEqualStrings("kept\n", runtime.staged_assistant_tails.items[0].prefix_delta);

        var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
        defer trace_file.close(std.testing.io);
        const trace_bytes = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
        defer alloc.free(trace_bytes);
        try std.testing.expect(std.mem.find(u8, trace_bytes, "reason=overflow_merge_failed") != null);
    }
}

test "historySliceBytesFromValue parses and clamps FX_TEST_HISTORY_SLICE_BYTES" {
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue(null));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue(""));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("not-a-number"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("8kb"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("-256"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("99999999999999999999999999999"));

    try std.testing.expectEqual(min_test_history_bytes_per_frame, historySliceBytesFromValue("0"));
    try std.testing.expectEqual(min_test_history_bytes_per_frame, historySliceBytesFromValue("1"));
    try std.testing.expectEqual(min_test_history_bytes_per_frame, historySliceBytesFromValue("255"));
    try std.testing.expectEqual(min_test_history_bytes_per_frame, historySliceBytesFromValue("256"));

    try std.testing.expectEqual(@as(usize, 8192), historySliceBytesFromValue("8192"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("131072"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("131073"));
    try std.testing.expectEqual(history_bytes_per_frame, historySliceBytesFromValue("1048576"));
}

test "initViewport resolves FX_TEST_HISTORY_SLICE_BYTES once and preserves explicit overrides" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put(history_slice_bytes_env, "8192");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);
    var metrics = Metrics{};
    try runtime.initViewport(&metrics, 1);
    try std.testing.expectEqual(@as(?usize, 8192), runtime.history_slice_bytes);

    // Changing the env afterwards does not re-read once resolved.
    try env.put(history_slice_bytes_env, "4096");
    try runtime.initViewport(&metrics, 1);
    try std.testing.expectEqual(@as(?usize, 8192), runtime.history_slice_bytes);

    // An explicit assignment before initViewport is preserved.
    var explicit: TranscriptRuntime = .{};
    defer explicit.deinit(alloc);
    explicit.history_slice_bytes = 1024;
    try explicit.initViewport(&metrics, 1);
    try std.testing.expectEqual(@as(?usize, 1024), explicit.history_slice_bytes);
}

fn testScreenPaint(alloc: Allocator, first_row: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("\x1b[?25l\x1b[H\x1b[2J");
    for (1..41) |row| {
        try out.writer.print("\x1b[{d};1H\x1b[0m\x1b[K", .{row});
        if (row == 1) try out.writer.writeAll(first_row) else try out.writer.print("row {d} 日本語テスト ", .{row});
        try out.writer.splatByteAll('x', 90);
        try out.writer.writeAll("\x1b[0m");
    }
    return out.toOwnedSlice();
}

fn testScreenWire(alloc: Allocator, file: std.Io.File) ![]u8 {
    const len: usize = @intCast(try file.length(std.testing.io));
    const bytes = try alloc.alloc(u8, len);
    errdefer alloc.free(bytes);
    _ = try file.readPositionalAll(std.testing.io, bytes, 0);
    return bytes;
}

fn toolImagesTestRuntime(file: std.Io.File, cols: u16) TranscriptRuntime {
    return .{
        .stdout_file = file,
        .layout = .{ .rows = 24, .cols = cols, .content_bottom = 21, .divider_top_row = 22, .input_row = 23, .divider_bottom_row = 24, .hint_row = 22 },
    };
}

/// Runs one MCP call that ends with `views`, and returns its row's entry id.
fn endCallWithImages(shell: *TranscriptRuntime, alloc: Allocator, call_id: []const u8, views: []const types.ToolImageView) !u32 {
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
    _ = try shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "mcp_design_preview",
        .activity_kind = .mcp,
    } });
    const entry_id = shell.toolActivityRecord(id).?.entry_id;
    _ = try shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Used Design to preview" },
        .result_memory = .{ .tool_image_views = views },
    } });
    return entry_id;
}

test "a call's images show as rows of placeholder cells under its row, and reach the terminal once, before the frame that shows them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tool-images.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};

    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    const placement = inline_images.placementFor(views[0]);
    const tool_entry = try endCallWithImages(&shell, alloc, "preview", &views);

    const rows = shell.notebook.entries.items[entryIndex(&shell, tool_entry).? + 1].raw_bytes.bytes;
    try std.testing.expectEqual(@as(usize, placement.rows), std.mem.count(u8, rows, "\n"));
    try std.testing.expectEqual(@as(usize, placement.rows) * placement.cols, std.mem.count(u8, rows, "\u{10EEEE}"));
    try std.testing.expect(std.mem.startsWith(u8, rows, "\x1b[0m" ++ TranscriptRuntime.tool_image_indent ++ "\x1b[38;2;"));

    try std.testing.expect(shell.inline_images.hasOwed());
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "FIRST_FRAME");
    try std.testing.expect(!shell.inline_images.hasOwed());
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "SECOND_FRAME");
    {
        const wire = try testScreenWire(alloc, file);
        defer alloc.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "\x1b_Ga=T,U=1,q=2,f=100,t=f,i="));
        try std.testing.expect(std.mem.endsWith(u8, wire, "\x1b\\FIRST_FRAMESECOND_FRAME"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "\x1b_G"));
    }

    // Another screen is owed the image again. While the terminal is busy
    // and owed other bytes, the image waits in the queue behind them: it
    // goes whole, once the terminal took what it was owed, before the next
    // frame.
    shell.screenChanged();
    try std.testing.expect(shell.inline_images.hasOwed());
    tty.budget = 0;
    shell.writeProgramStatus(&metrics, "\x1b]7501;state=idle:app=fx\x1b\\");
    try std.testing.expect(shell.terminal_owed.hasOwed());
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "");
    try std.testing.expect(!shell.inline_images.hasOwed());
    try std.testing.expect(shell.terminal_owed.len > "\x1b]7501;state=idle:app=fx\x1b\\".len);
    tty.budget = std.math.maxInt(usize);
    try shell.drainOwedBytes(&metrics);
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "THIRD_FRAME");
    try std.testing.expect(!shell.inline_images.hasOwed());
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, "\x1b_G"));
    try std.testing.expect(std.mem.endsWith(u8, wire, "\x1b\\THIRD_FRAME"));
    // Each escape went out whole: every start has its end before the next.
    var rest: []const u8 = wire;
    while (std.mem.find(u8, rest, "\x1b_G")) |start| {
        const end = std.mem.find(u8, rest[start..], "\x1b\\").?;
        try std.testing.expect(std.mem.find(u8, rest[start + 3 .. start + end], "\x1b") == null);
        rest = rest[start + end + 2 ..];
    }
}

test "a call with several images shows each that fits, in order, and one image shown twice is owed once" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(sink, 40);
    defer shell.deinit(alloc);

    const views = [_]types.ToolImageView{
        .{ .path = "/tmp/fx-images-test/small.png", .width_px = 100, .height_px = 40 },
        // 60 cells: wider than this screen.
        .{ .path = "/tmp/fx-images-test/wide.png", .width_px = 600, .height_px = 40 },
        .{ .path = "/tmp/fx-images-test/tall.png", .width_px = 100, .height_px = 80 },
    };
    const small = inline_images.placementFor(views[0]);
    const tall = inline_images.placementFor(views[2]);
    const tool_entry = try endCallWithImages(&shell, alloc, "three", &views);
    const rows = shell.notebook.entries.items[entryIndex(&shell, tool_entry).? + 1].raw_bytes.bytes;
    try std.testing.expectEqual(@as(usize, small.rows) + tall.rows, std.mem.count(u8, rows, "\n"));
    var small_color_buf: [32]u8 = undefined;
    var tall_color_buf: [32]u8 = undefined;
    const small_color = try std.mem.print(&small_color_buf, "\x1b[38;2;{d};{d};{d}m", .{ (small.id >> 16) & 0xff, (small.id >> 8) & 0xff, small.id & 0xff });
    const tall_color = try std.mem.print(&tall_color_buf, "\x1b[38;2;{d};{d};{d}m", .{ (tall.id >> 16) & 0xff, (tall.id >> 8) & 0xff, tall.id & 0xff });
    try std.testing.expect(std.mem.find(u8, rows, small_color).? < std.mem.find(u8, rows, tall_color).?);
    try std.testing.expectEqual(@as(usize, 2), shell.inline_images.images.items.len);

    // The same image from a later call adds its rows and no second copy for the terminal.
    _ = try endCallWithImages(&shell, alloc, "again", views[0..1]);
    try std.testing.expectEqual(@as(usize, 2), shell.inline_images.images.items.len);
}

test "images of a call whose row is gone add no entry and leak nothing" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(sink, 80);
    defer shell.deinit(alloc);

    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    const entries_before = shell.notebook.entries.items.len;
    try std.testing.expect(!try shell.insertToolImageRows(alloc, 9_999, &views));
    try std.testing.expectEqual(entries_before, shell.notebook.entries.items.len);
    // Nothing is kept for the terminal either, so it is sent no image that no row shows.
    try std.testing.expectEqual(@as(usize, 0), shell.inline_images.images.items.len);
}

test "a full-screen paint is given the owed images first, as a frame is" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tool-images-screen.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};

    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    _ = try endCallWithImages(&shell, alloc, "preview", &views);
    shell.screenChanged();
    const paint = try testScreenPaint(alloc, "approval ");
    defer alloc.free(paint);
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.complete, try shell.writeScreenFrame(alloc, &metrics, paint));
    try std.testing.expect(!shell.inline_images.hasOwed());
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expect(std.mem.startsWith(u8, wire, "\x1b_Ga=T,U=1,q=2,f=100,t=f,i="));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "\x1b_G"));
    try std.testing.expect(std.mem.endsWith(u8, wire, paint));
}

test "an owed image waits while a frame is cut, so it never comes before the frame's cleanup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tool-images-cut.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};

    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    _ = try endCallWithImages(&shell, alloc, "preview", &views);
    shell.terminal_owed.frame_cut_open = true;
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "CLEANUP");
    try std.testing.expect(shell.inline_images.hasOwed());
    shell.terminal_owed.frame_cut_open = false;
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "NEXT_FRAME");
    try std.testing.expect(!shell.inline_images.hasOwed());
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expect(std.mem.startsWith(u8, wire, "CLEANUP\x1b_G"));
    try std.testing.expect(std.mem.endsWith(u8, wire, "\x1b\\NEXT_FRAME"));
}

/// Whether every image escape in `wire` comes whole before `frame`.
fn imagesBefore(wire: []const u8, frame: []const u8, images: usize) !void {
    const frame_at = std.mem.find(u8, wire, frame) orelse return error.TestExpectedFrame;
    try std.testing.expectEqual(images, std.mem.count(u8, wire[0..frame_at], "\x1b_G"));
    try std.testing.expectEqual(images, std.mem.count(u8, wire, "\x1b_G"));
    var rest: []const u8 = wire[0..frame_at];
    while (std.mem.find(u8, rest, "\x1b_G")) |start| {
        const end = std.mem.find(u8, rest[start..], "\x1b\\") orelse return error.TestExpectedWholeEscape;
        try std.testing.expect(std.mem.find(u8, rest[start + 3 .. start + end], "\x1b") == null);
        rest = rest[start + end + 2 ..];
    }
}

test "an owed image goes out before a frame that comes while the terminal still owes other bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    for ([_]bool{ false, true }) |full_screen| {
        var file = try tmp.dir.createFile(std.testing.io, if (full_screen) "owed-screen.log" else "owed-frame.log", .{ .read = true });
        defer file.close(io_mod.getIo());
        var shell = toolImagesTestRuntime(file, 80);
        defer shell.deinit(alloc);
        var tty = transcript_io.TestTty{ .file = file };
        shell.test_tty = &tty;
        var metrics: Metrics = .{};
        _ = try endCallWithImages(&shell, alloc, "preview", &views);

        // A control write met a busy terminal, which takes bytes again by
        // the time the frame comes.
        tty.budget = 0;
        shell.writeProgramStatus(&metrics, "\x1b]7501;state=idle:app=fx\x1b\\");
        try std.testing.expect(shell.terminal_owed.hasOwed());
        tty.budget = std.math.maxInt(usize);
        const paint = try testScreenPaint(alloc, "approval ");
        defer alloc.free(paint);
        if (full_screen) {
            try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.complete, try shell.writeScreenFrame(alloc, &metrics, paint));
        } else {
            try std.testing.expect(TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME") == .complete);
        }
        try std.testing.expect(!shell.inline_images.hasOwed());
        const wire = try testScreenWire(alloc, file);
        defer alloc.free(wire);
        try std.testing.expect(std.mem.startsWith(u8, wire, "\x1b]7501;state=idle:app=fx\x1b\\"));
        try imagesBefore(wire, if (full_screen) paint else "FRAME", 1);
    }
}

test "every owed image goes out before the frame, also when the terminal takes only part of the first" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "owed-two.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};
    const views = [_]types.ToolImageView{
        .{ .path = "/tmp/fx-images-test/a.png", .width_px = 100, .height_px = 40 },
        .{ .path = "/tmp/fx-images-test/b.png", .width_px = 120, .height_px = 40 },
    };
    _ = try endCallWithImages(&shell, alloc, "two", &views);
    try std.testing.expectEqual(@as(usize, 2), shell.inline_images.images.items.len);

    // The terminal takes 10 bytes of the first escape, then nothing.
    tty.budget = 10;
    try std.testing.expect(TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME") != .complete);
    // The retried frame goes out once the terminal reads again.
    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME") == .complete);
    try std.testing.expect(!shell.inline_images.hasOwed());
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try imagesBefore(wire, "FRAME", 2);
    try std.testing.expect(std.mem.endsWith(u8, wire, "\x1b\\FRAME"));
}

test "a frame waits while an owed image fits nowhere, and goes after it once the terminal reads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "owed-full.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};
    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    _ = try endCallWithImages(&shell, alloc, "preview", &views);

    // A busy terminal is owed so much that the image's escape does not fit.
    tty.budget = 0;
    const filler = try alloc.alloc(u8, 16 * 1024 - 16);
    defer alloc.free(filler);
    @memset(filler, 'f');
    try std.testing.expectEqual(transcript_io.ControlWrite.owed, try transcript_io.writeControlBytes(&shell, &metrics, .event, filler));
    const held = TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME");
    try std.testing.expectEqual(@as(usize, 0), held.partial.accepted_bytes);
    try std.testing.expect(held.partial.err == error.WouldBlock);
    try std.testing.expect(shell.inline_images.hasOwed());
    const paint = try testScreenPaint(alloc, "approval ");
    defer alloc.free(paint);
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, paint));

    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME") == .complete);
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expect(std.mem.startsWith(u8, wire, filler));
    try imagesBefore(wire, "FRAME", 1);
}

test "an image whose file name is too long for an escape is dropped, not sent in part" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tool-images-long.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(file, 80);
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};

    const long_path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes + 64);
    defer alloc.free(long_path);
    @memset(long_path, 'a');
    _ = try shell.inline_images.show(alloc, .{ .path = long_path, .width_px = 30, .height_px = 20 });
    _ = TranscriptRuntime.writeFrameSink(&shell, &metrics, "FRAME");
    try std.testing.expect(!shell.inline_images.hasOwed());
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expectEqualStrings("FRAME", wire);
}

test "a row that keeps its cancelled end shows no image of a late end" {
    const alloc = std.testing.allocator;
    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 300, .height_px = 200 }};
    const kept = storedOutputOnly(.{ .output_handle = "result-1", .tool_image_views = &views }).?;
    try std.testing.expectEqual(@as(usize, 0), kept.tool_image_views.len);
    try std.testing.expectEqualStrings("result-1", kept.output_handle.?);
    _ = alloc;
}

test "a call with no images, or with one wider than the screen, adds no row and owes the terminal nothing" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var shell = toolImagesTestRuntime(sink, 20);
    defer shell.deinit(alloc);

    const plain = try endCallWithImages(&shell, alloc, "plain", &.{});
    try std.testing.expectEqual(shell.notebook.entries.items.len - 1, entryIndex(&shell, plain).?);

    const views = [_]types.ToolImageView{.{ .path = "/tmp/fx-images-test/wide.png", .width_px = 300, .height_px = 200 }};
    const wide = try endCallWithImages(&shell, alloc, "wide", &views);
    try std.testing.expectEqual(shell.notebook.entries.items.len - 1, entryIndex(&shell, wide).?);
    try std.testing.expectEqual(@as(usize, 0), shell.inline_images.images.items.len);
}

test "a screen paint a busy terminal cuts goes on after the rows it took, and starts again when the screen changed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "screen-paint.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = TranscriptRuntime{ .stdout_file = file };
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};

    const paint = try testScreenPaint(alloc, "first ");
    defer alloc.free(paint);
    var writes: usize = 0;
    while (true) : (writes += 1) {
        try std.testing.expect(writes < 20);
        tty.budget = 1000;
        if (try shell.writeScreenFrame(alloc, &metrics, paint) == .complete) break;
        // What is kept is the paint's own start, up to a row start.
        const held = shell.screen_paint_cut.items;
        try std.testing.expect(held.len > 0 and held.len < paint.len);
        try std.testing.expect(std.mem.startsWith(u8, paint, held));
        try std.testing.expect(isScreenPaintRowStart(paint, held.len));
    }
    try std.testing.expect(writes > 3);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);
    try std.testing.expectEqual(@as(usize, 0), shell.terminal_owed.len);

    // The terminal ends with the cells of the whole paint, and got far less
    // than the paint again for each write.
    const wire = try testScreenWire(alloc, file);
    defer alloc.free(wire);
    try std.testing.expect(wire.len < paint.len + 400 * writes);
    var want = try vt_emulator.Grid.init(alloc, 140, 40);
    defer want.deinit();
    try want.feed(paint);
    var got = try vt_emulator.Grid.init(alloc, 140, 40);
    defer got.deinit();
    try got.feed(wire);
    var want_row: std.ArrayList(u8) = .empty;
    defer want_row.deinit(alloc);
    var got_row: std.ArrayList(u8) = .empty;
    defer got_row.deinit(alloc);
    for (1..41) |row| {
        want_row.clearRetainingCapacity();
        got_row.clearRetainingCapacity();
        try want.rowText(@intCast(row), &want_row);
        try got.rowText(@intCast(row), &got_row);
        try std.testing.expectEqualStrings(want_row.items, got_row.items);
    }
    try std.testing.expect(!got.cursor_visible);

    // A cut, then a paint of a changed screen: it goes out from its first byte.
    tty.budget = 1000;
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, paint));
    try std.testing.expect(shell.screen_paint_cut.items.len > 0);
    const changed = try testScreenPaint(alloc, "changed ");
    defer alloc.free(changed);
    tty.budget = std.math.maxInt(usize);
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.complete, try shell.writeScreenFrame(alloc, &metrics, changed));
    const after = try testScreenWire(alloc, file);
    defer alloc.free(after);
    try std.testing.expect(std.mem.endsWith(u8, after, changed));
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);
}

test "a terminal reset that drops a kept screen paint traces what it dropped and why" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    const out_file = try tmp.dir.createFile(io_mod.getIo(), "reset.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());
    var metrics: Metrics = .{};
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    // Nothing kept: the reset drops nothing and says nothing.
    try shell.requestTerminalReset(&metrics);
    try shell.screen_paint_cut.appendSlice(alloc, "\x1b[?25l\x1b[1;1Hrow one");
    try shell.requestTerminalReset(&metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "screen paint cut dropped"));
    try std.testing.expect(std.mem.find(u8, trace, "screen paint cut dropped bytes=19 reason=terminal_reset") != null);
}

test "a paint of a changed screen traces the kept start it drops, however the paint ends" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    var file = try tmp.dir.createFile(std.testing.io, "screen-paint.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = TranscriptRuntime{ .stdout_file = file };
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};
    const first = try testScreenPaint(alloc, "first ");
    defer alloc.free(first);
    const second = try testScreenPaint(alloc, "second ");
    defer alloc.free(second);
    const third = try testScreenPaint(alloc, "third ");
    defer alloc.free(third);

    // A cut keeps the first screen's start; the changed screen goes out whole.
    tty.budget = 1000;
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, first));
    const kept_first = shell.screen_paint_cut.items.len;
    try std.testing.expect(kept_first > 0);
    tty.budget = std.math.maxInt(usize);
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.complete, try shell.writeScreenFrame(alloc, &metrics, second));

    // A cut keeps the second screen's start; the changed screen is cut after
    // some whole rows of its own, which it keeps instead.
    tty.budget = 1000;
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, second));
    const kept_second = shell.screen_paint_cut.items.len;
    try std.testing.expect(kept_second > 0);
    tty.budget = 1000;
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, third));
    try std.testing.expect(std.mem.startsWith(u8, third, shell.screen_paint_cut.items));

    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "screen paint cut dropped"));
    var want: [96]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, trace, try std.mem.print(&want, "screen paint cut dropped bytes={d} reason=screen_changed", .{kept_first})) != null);
    try std.testing.expect(std.mem.find(u8, trace, try std.mem.print(&want, "screen paint cut dropped bytes={d} reason=screen_changed", .{kept_second})) != null);
}

test "a cut paint that cannot grow what it keeps keeps it whole, and a later drop traces it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    var file = try tmp.dir.createFile(std.testing.io, "screen-paint.log", .{ .read = true });
    defer file.close(io_mod.getIo());
    var shell = TranscriptRuntime{ .stdout_file = file };
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file };
    shell.test_tty = &tty;
    var metrics: Metrics = .{};
    const paint = try testScreenPaint(alloc, "first ");
    defer alloc.free(paint);

    tty.budget = 1000;
    try std.testing.expectEqual(TranscriptRuntime.ScreenWrite.cut, try shell.writeScreenFrame(alloc, &metrics, paint));
    const kept = shell.screen_paint_cut.items.len;
    try std.testing.expect(kept > 0);

    // The resumed write gets its wire bytes; growing what is kept fails.
    failing.fail_index = failing.alloc_index + 1;
    tty.budget = 2500;
    try std.testing.expectError(error.OutOfMemory, shell.writeScreenFrame(alloc, &metrics, paint));
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(kept, shell.screen_paint_cut.items.len);
    try std.testing.expect(std.mem.startsWith(u8, paint, shell.screen_paint_cut.items));

    shell.forgetScreenPaintCut(.alternate_screen_owner_change);
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(trace);
    var want: [96]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, trace, try std.mem.print(&want, "screen paint cut dropped bytes={d} reason=alternate_screen_owner_change", .{kept})) != null);
}

test "a tool detail's end setter sets how its call ended and nothing else" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    try runtime.notebook.tool_details.append(alloc, .{
        .entry_id = 7,
        .tool_name = try alloc.dupe(u8, "shell"),
        .outcome = .completed,
        .fallback_disposition = .completion_unreported,
        .check_found_command_ended = true,
    });

    runtime.setToolDetailEnd(7, .cancelled, null);
    const detail = runtime.toolDetailForEntry(7).?;
    try std.testing.expectEqual(@as(?types.ToolOutcomeKind, .cancelled), detail.outcome);
    try std.testing.expectEqual(@as(?transcript_blocks.ToolFallbackDisposition, null), detail.fallback_disposition);
    try std.testing.expect(detail.check_found_command_ended);
    try std.testing.expectEqualStrings("shell", detail.tool_name);

    runtime.setToolDetailEnd(7, .failed, .not_executed);
    try std.testing.expectEqual(@as(?types.ToolOutcomeKind, .failed), detail.outcome);
    try std.testing.expectEqual(@as(?transcript_blocks.ToolFallbackDisposition, .not_executed), detail.fallback_disposition);
}

test "settling a tool detail after its terminal takes the resolved path and keeps only a result's stored copy" {
    const alloc = std.testing.allocator;
    var runtime = TranscriptRuntime{};
    defer runtime.deinit(alloc);
    try runtime.notebook.tool_details.append(alloc, .{
        .entry_id = 3,
        .tool_name = try alloc.dupe(u8, "read_file"),
        .result = try alloc.dupe(u8, "inline result"),
        .result_handle = try alloc.dupe(u8, "result-1.txt"),
        .resolved_path = try alloc.dupe(u8, "/old/notes.md"),
        .check_found_command_ended = true,
    });
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "read" };

    var resolved: ?[]u8 = try alloc.dupe(u8, "/new/notes.md");
    defer if (resolved) |path| alloc.free(path);
    // A row that shows its cancelled end keeps what a check found.
    runtime.settleToolDetailAfterTerminal(alloc, 3, id, .read, null, &resolved);
    try std.testing.expect(resolved == null);
    const detail = runtime.toolDetailForEntry(3).?;
    try std.testing.expectEqualStrings("/new/notes.md", detail.resolved_path.?);
    try std.testing.expect(detail.result == null);
    try std.testing.expectEqualStrings("result-1.txt", detail.result_handle.?);
    try std.testing.expect(detail.check_found_command_ended);

    runtime.settleToolDetailAfterTerminal(alloc, 3, id, .read, false, &resolved);
    try std.testing.expect(!detail.check_found_command_ended);
    try std.testing.expectEqualStrings("/new/notes.md", detail.resolved_path.?);

    // A detail that is gone takes nothing, and the caller keeps its path.
    resolved = try alloc.dupe(u8, "/kept.md");
    runtime.settleToolDetailAfterTerminal(alloc, 99, id, .read, true, &resolved);
    try std.testing.expectEqualStrings("/kept.md", resolved.?);
}

test "marking the trailing reply operational marks it once and only when the last entry is a reply" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    try std.testing.expectEqual(transcript_store.OperationalMark.no_trailing_text, transcript_store.markTrailingTextOperational(&runtime));
    const reply = try runtime.appendAssistantTurnEntry(alloc);
    try std.testing.expectEqual(transcript_store.OperationalMark{ .marked = reply }, transcript_store.markTrailingTextOperational(&runtime));
    try std.testing.expect(runtime.notebook.entries.items[0].assistant_turn.operational);
    try std.testing.expectEqual(transcript_store.OperationalMark.unchanged, transcript_store.markTrailingTextOperational(&runtime));
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read a.txt\n", .tool_status);
    try std.testing.expectEqual(transcript_store.OperationalMark.no_trailing_text, transcript_store.markTrailingTextOperational(&runtime));
}

test "hiding an entry inline hides only the entry with that id" {
    const alloc = std.testing.allocator;
    var runtime: TranscriptRuntime = .{};
    defer runtime.deinit(alloc);

    const first = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read a.txt\n", .tool_status);
    const second = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read b.txt\n", .tool_status);
    try std.testing.expect(runtime.hideEntryInline(second));
    try std.testing.expect(!runtime.notebook.entries.items[0].raw_bytes.inline_hidden);
    try std.testing.expect(runtime.notebook.entries.items[1].raw_bytes.inline_hidden);
    try std.testing.expect(!runtime.hideEntryInline(second + first + 100));
}

fn testCommandOutputRuntime() TranscriptRuntime {
    return .{ .layout = .{ .rows = 24, .cols = 72, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
}

const test_command_output_styles: Styles = .{ .system_notice_label_style = "", .system_notice_text_style = "", .reset_style = "", .dim_style = "", .red_style = "" };

/// Everything a command output write can change in `runtime`'s notebook,
/// written out so two states compare as text. The caller owns the result.
fn testCommandOutputState(runtime: *const TranscriptRuntime, alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("next={d} open={?d} floor={d}\n", .{ runtime.notebook.next_entry_id, runtime.notebook.command_output_display.open_command_block, runtime.notebook.derived.floor() });
    for (runtime.notebook.entries.items) |entry| {
        try writer.print("entry {d}", .{entry.id()});
        if (entry == .raw_bytes) try writer.print(" {t} {s}", .{ entry.raw_bytes.class, entry.raw_bytes.bytes });
        try writer.writeByte('\n');
    }
    for (runtime.notebook.command_output_blocks.items) |block| {
        try writer.print("block total={d} retained={d} open={any} overflow={any}/{any}/{} at={?d} ids={any}\n", .{ block.total_lines, block.retained_text_bytes, block.open_line_indices, block.overflow_open_records, block.overflow_record_visible, block.retention_overflow, block.overflow_line_index, block.live_entry_ids.items });
        for (block.decoders) |decoder| try writer.print("decoder {d} {} {t} {d}\n", .{ decoder.utf8_pending_len, decoder.pending_cr, decoder.escape_state, decoder.escape_len });
        for (block.lines.items) |line| try writer.print("line {s} {} {} {?d}\n", .{ line.text, line.visible, line.terminated, line.entry_id });
    }
    return out.toOwnedSlice();
}

test "a decoded command output write copies nothing of the notebook before it" {
    const alloc = testing_allocator.no_resize;
    var counts: [2]usize = undefined;
    for ([_]usize{ 10, 3_000 }, 0..) |earlier_entries, run| {
        var runtime = testCommandOutputRuntime();
        defer runtime.deinit(alloc);
        var metrics: Metrics = .{};
        for (0..earlier_entries) |_| _ = try runtime.appendRawBytesEntryClassified(alloc, try alloc.dupe(u8, "earlier row"), .unknown_raw);
        try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "one\ntw", true);

        var counting = std.testing.FailingAllocator.init(alloc, .{});
        try runtime.writeCommandOutputChunk(counting.allocator(), &metrics, test_command_output_styles, .stdout, "o\nthree\nfo", true);
        counts[run] = counting.allocations;
    }
    try std.testing.expectEqual(counts[0], counts[1]);
}

fn decodedWriteKeepsNotebookOnFailure(earlier: []const u8, write: []const u8) !void {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime = testCommandOutputRuntime();
        defer runtime.deinit(alloc);
        var metrics: Metrics = .{};
        if (earlier.len > 0) try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, earlier, true);
        const before = try testCommandOutputState(&runtime, std.testing.allocator);
        defer std.testing.allocator.free(before);

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        runtime.writeCommandOutputChunk(failing.allocator(), &metrics, test_command_output_styles, .stdout, write, true) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            const after = try testCommandOutputState(&runtime, std.testing.allocator);
            defer std.testing.allocator.free(after);
            try std.testing.expectEqualStrings(before, after);
            continue;
        };
        try std.testing.expect(!failing.has_induced_failure);
        return;
    }
}

test "a decoded command output write that fails an allocation keeps the replaceable line before it" {
    // #6290's deep review: the write's undo gave back the entries but not
    // the replaceable line that its append ended.
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var runtime = testCommandOutputRuntime();
        defer runtime.deinit(alloc);
        var metrics: Metrics = .{};
        const line = try runtime.appendReplaceableTranscriptLine(alloc, &metrics, "STATUS_ONE\n");
        const start = runtime.notebook.replaceable_start;

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        runtime.writeCommandOutputChunk(failing.allocator(), &metrics, test_command_output_styles, .stdout, "one\ntw", true) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(line, runtime.replaceableEntryId().?);
            try std.testing.expectEqual(start, runtime.notebook.replaceable_start);
            continue;
        };
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expect(runtime.replaceableEntryId() == null);
        return;
    }
}

test "a decoded command output write that fails an allocation leaves the notebook as it was" {
    try decodedWriteKeepsNotebookOnFailure("", "one\ntw");
    try decodedWriteKeepsNotebookOnFailure("one\ntw", "o\nthree\rTHREE\nfo");
    try decodedWriteKeepsNotebookOnFailure("a\rb", "c\x1b[31md\n\xc3");
}

test "a decoded command output write updates the anchor of a pruned range before the block's lines" {
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "one\ntwo\nthree\n", true);
    for (0..3) |_| try std.testing.expect(try command_output_runtime.trimRetainedCommandOutputLine(&runtime, alloc, 0, 0));
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].pruned_ranges.items.len > 0);

    // An escape sequence takes the decoder, not the count of plain rows.
    try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "\x1b[1mfour\nfive\nsix\nseven\neight\nnine\n", true);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].lines.items.len > 0);
    // The write left every entry as a full sync of every block would.
    try std.testing.expect(!try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc));
}

/// Writes three lines to a command's output and prunes every one, so the
/// block shows rows only on the anchor of its pruned range. Returns the
/// anchor's index in the entries.
fn testPruneEveryCommandOutputLine(runtime: *TranscriptRuntime, alloc: Allocator, lifecycle_id: ?types.ToolLifecycleId) !usize {
    var metrics: Metrics = .{};
    if (lifecycle_id) |id| {
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, test_command_output_styles, id, .stdout, "one\ntwo\nthree\n", true);
    } else {
        try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "one\ntwo\nthree\n", true);
    }
    for (0..3) |_| try std.testing.expect(try command_output_runtime.trimRetainedCommandOutputLine(runtime, alloc, 0, 0));
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(?u32, null), block.entry_id);
    try std.testing.expectEqual(@as(usize, 0), block.live_entry_ids.items.len + block.source_entry_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), block.pruned_ranges.items.len);
    const anchor = block.pruned_ranges.items[0].anchor_entry_id;
    for (runtime.notebook.entries.items, 0..) |entry, index| {
        if (entry.id() == anchor) return index;
    }
    return error.TestUnexpectedResult;
}

test "a write to a command whose lines are all pruned notes the anchor of its pruned range" {
    // #6369's deep review: the note took the block's own entry and its
    // lines' entries, and missed its pruned ranges' anchors.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, null);
    runtime.notebook.derived.settle();

    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "four\nfive\n", true);
    try std.testing.expectEqual(@as(usize, 5), runtime.notebook.command_output_blocks.items[0].total_lines);
    try std.testing.expect(runtime.notebook.derived.floor() <= anchor_index);
}

test "every lookup of a command's entries counts the anchors of its pruned ranges" {
    // #6369's deep review: these lookups read the block's own entry and its
    // lines' entries, and missed its pruned ranges' anchors.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 4, .call_id = "command-pruned" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf demo\"}",
    } });
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, id);
    const anchor = runtime.notebook.entries.items[anchor_index].id();
    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;

    try std.testing.expectEqual(anchor, command_output_runtime.openCommandOutputDirtyEntryId(&runtime).?);
    try std.testing.expectEqual(anchor, command_output_runtime.commandOutputDirtyEntryIdForLifecycle(&runtime, id).?);
    try std.testing.expectEqual(anchor, runtime.commandOutputEntryIdForLifecycle(id).?);
    try std.testing.expectEqual(status_entry_id, runtime.detailEntryIdForCommandOutputSource(anchor).?);
}

test "a Ctrl+O page that holds only a pruned range's anchor takes the command's block" {
    // #6369's deep review: the page took a block by its own entry and its
    // lines' entries, and missed its pruned ranges' anchors.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, null);
    const page = runtime.notebook.entries.items[anchor_index .. anchor_index + 1];
    try std.testing.expect(TranscriptRuntime.snapshotCommandBlockIntersects(
        page,
        TranscriptRuntime.snapshotEntryIdBounds(page),
        runtime.notebook.command_output_blocks.items[0],
    ));
}

test "a Ctrl+O page that holds only an entry a command's line shows takes the command's block" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .entry_id = 3 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{ .stream = .stdout, .text = &.{}, .entry_id = 7 });
    const page = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 7, .bytes = @constCast(""), .class = .command_output } }};
    try std.testing.expect(TranscriptRuntime.snapshotCommandBlockIntersects(
        &page,
        TranscriptRuntime.snapshotEntryIdBounds(&page),
        block,
    ));
    const other_page = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 8, .bytes = @constCast(""), .class = .command_output } }};
    try std.testing.expect(!TranscriptRuntime.snapshotCommandBlockIntersects(
        &other_page,
        TranscriptRuntime.snapshotEntryIdBounds(&other_page),
        block,
    ));
}

fn testStartCommand(runtime: *TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId) !void {
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf demo\"}",
    } });
}

test "a command whose lines were all pruned before it ended keeps its pruned range's anchor as its entry" {
    // #6466's deep review: the seal took the block's entry only from its
    // source entries, so the block and its detail kept none.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 4, .call_id = "command-sealed" };
    try testStartCommand(&runtime, alloc, id);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, id);
    const anchor = runtime.notebook.entries.items[anchor_index].id();

    var metrics: Metrics = .{};
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, test_command_output_styles, id, true);
    try std.testing.expectEqual(@as(?u32, anchor), runtime.notebook.command_output_blocks.items[0].entry_id);
    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    try std.testing.expectEqual(@as(?u32, anchor), runtime.toolDetailForEntry(status_entry_id).?.command_output_entry_id);
}

test "the latest command output entry of a command whose lines are all pruned is its pruned range's anchor" {
    // #6466's deep review: the lookup read only the block's own entry.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, null);
    try std.testing.expectEqual(@as(?u32, runtime.notebook.entries.items[anchor_index].id()), runtime.latestCommandOutputEntryId());
}

test "a Ctrl+O page keeps two commands that no lifecycle owns and whose lines are all pruned" {
    // #6466's deep review: the page took two blocks with no entry and no
    // lifecycle as one block.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    for (0..2) |_| {
        const anchor = try runtime.appendRawBytesEntryClassified(alloc, try alloc.dupe(u8, "│ … 1 line more"), .command_output);
        var block = CommandOutputBlock{ .total_lines = 1 };
        errdefer block.deinit(alloc);
        try block.pruned_ranges.append(alloc, .{ .anchor_entry_id = anchor, .start_record = 0, .end_record = 1 });
        try runtime.notebook.command_output_blocks.append(alloc, block);
    }

    var source = try runtime.snapshotFullTranscriptPage(.{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = 80,
        .anchor = .tail,
    }, null, null);
    defer source.deinit(std.heap.c_allocator);
    try std.testing.expectEqual(@as(usize, 2), runtime.notebook.entries.items.len);
    try std.testing.expectEqual(@as(usize, 2), source.command_blocks.items.len);
}

test "a command detail that names a pruned range's anchor as its output gives the block its process row" {
    // #6466's deep review: the match read only the block's own entry.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 5, .call_id = "command-exit" };
    try testStartCommand(&runtime, alloc, id);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, null);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf demo" },
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 7 } },
    } });
    runtime.attachCommandOutputEntryForLifecycle(id, runtime.notebook.entries.items[anchor_index].id());

    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(?types.ToolLifecycleId, null), block.lifecycle_id);
    try std.testing.expectEqual(
        @as(?types.CommandProcessPresentation, .{ .exit_code = 7 }),
        command_output_runtime.processPresentationForBlock(&runtime, block),
    );
}

test "a Ctrl+O page with a command detail takes the block whose pruned range's anchor the detail names" {
    // #6466's deep review: the match read only the block's own entry.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 6, .call_id = "command-page" };
    try testStartCommand(&runtime, alloc, id);
    const anchor_index = try testPruneEveryCommandOutputLine(&runtime, alloc, null);
    runtime.attachCommandOutputEntryForLifecycle(id, runtime.notebook.entries.items[anchor_index].id());
    const status_entry_id = runtime.toolActivityRecord(id).?.entry_id;
    var status_index: usize = 0;
    while (runtime.notebook.entries.items[status_index].id() != status_entry_id) status_index += 1;

    var source = try runtime.snapshotEntryRange(.{
        .content_revision = runtime.notebook.full_transcript_content_revision,
        .cols = 80,
        .anchor = .tail,
    }, .{ .start = status_index, .end = status_index + 1 }, null, null);
    defer source.deinit(std.heap.c_allocator);
    try std.testing.expectEqual(@as(usize, 1), source.details.items.len);
    try std.testing.expectEqual(@as(usize, 1), source.command_blocks.items.len);
}

test "a finished command with a stored copy trims the block whose live entry its detail names" {
    // #6466's deep review: the match read only the block's own entry.
    const alloc = std.testing.allocator;
    var runtime = testCommandOutputRuntime();
    defer runtime.deinit(alloc);
    const id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "command-trim" };
    try testStartCommand(&runtime, alloc, id);
    var metrics: Metrics = .{};
    try runtime.writeCommandOutputChunk(alloc, &metrics, test_command_output_styles, .stdout, "1\n2\n3\n4\n5\n6\n7\n8\n", true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf demo" },
        .command_artifact_handle = "fx-command-trim.log",
    } });
    const block = &runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(?types.ToolLifecycleId, null), block.lifecycle_id);
    try std.testing.expect(!block.tail_trimmed);
    runtime.attachCommandOutputEntryForLifecycle(id, command_output_runtime.commandBlockEntryId(block.*).?);

    var resolved: ?[]u8 = null;
    runtime.settleToolDetailAfterTerminal(alloc, runtime.toolActivityRecord(id).?.entry_id, id, .command, null, &resolved);
    try std.testing.expect(runtime.notebook.command_output_blocks.items[0].tail_trimmed);
}
