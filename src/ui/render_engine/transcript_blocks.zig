const std = @import("std");
const builtin = @import("builtin");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const ansi = @import("../../core/agent/presentation/ansi.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const url_reader = @import("../../core/shared/url_reader.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const assistant_wrap = @import("assistant_wrap.zig");
const assistant_pacer = @import("../assistant/pacer.zig");
const transcript_measure = @import("transcript_measure.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const question_resolution = @import("question_resolution.zig");
const input_visual_layout = @import("../input/visual_layout.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const code_highlight = @import("../../core/agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../../core/agent/presentation/code_highlight_languages.zig");
const ui_render = @import("../render.zig");
const table_layout = @import("table_layout.zig");
const link_rows = @import("../../core/shared/link_rows.zig");

const Allocator = std.mem.Allocator;

pub const WalkResult = transcript_measure.WalkResult;
pub const walkText = transcript_measure.walkText;
pub const nextCursorColForLine = transcript_measure.nextCursorColForLine;
pub const skipVisualRowsInLine = transcript_measure.skipVisualRowsInLine;
pub const visualRowsForLine = transcript_measure.visualRowsForLine;

pub const CommandOutputDisplayState = struct {
    open_block: ?usize = null,
    open_command_block: ?usize = null,
};

const CodeHighlightTheme = code_highlight.Theme;

pub const Styles = struct {
    system_notice_label_style: []const u8 = "",
    system_notice_text_style: []const u8 = "",
    reset_style: []const u8 = "",
    dim_style: []const u8 = "",
    red_style: []const u8 = "",
    notice_information_style: []const u8 = "",
    notice_success_style: []const u8 = "",
    notice_warning_style: []const u8 = "",
    notice_error_style: []const u8 = "",
    notice_cancelled_style: []const u8 = "",
    code_highlight_theme: CodeHighlightTheme = .dark,
};

pub const ToolFallbackDisposition = enum {
    completion_unreported,
    not_executed,
};

pub const ToolDetailRecord = struct {
    entry_id: u32,
    // Recorded identities are archival and cannot pin live output.
    origin: enum { live, recorded } = .live,
    created_at_ms: i64 = 0,
    tool_name: []u8,
    captured_command: bool = false,
    activity_kind: ?types.ToolActivityKind = null,
    arguments_json: ?[]u8 = null,
    command_display: ?[]u8 = null,
    command_action_label: ?[]u8 = null,
    result: ?[]u8 = null,
    /// The notice lines of a shell run's result, joined by newlines, as the person sees them
    /// (`ToolResultMemory.notice`). Only the call's own end sets it.
    notice: ?[]u8 = null,
    result_handle: ?[]u8 = null,
    command_artifact_handle: ?[]u8 = null,
    command_output_replay: ?types.CommandOutputReplay = null,
    command_process_presentation: ?types.CommandProcessPresentation = null,
    outcome: ?types.ToolOutcomeKind = null,
    /// Whether the call's arguments still stream in, before the call
    /// itself starts.
    streaming: bool = false,
    /// True when the provider itself executes this streaming call (e.g.
    /// provider web search) rather than fx running it locally.
    provider_executed: bool = false,
    /// Reserved step ordinal so later known provisional rows keep model order
    /// beside earlier non-provisional calls. Live memory only (R3.5).
    step_order: ?types.ToolStepOrder = null,
    /// True once an interactive question prompt opened for this provisional
    /// `ask_user_question` call, so its `● Writing a question` row hides instead
    /// of sitting above the open prompt or leaving `● Asked` / duplicate
    /// `▪ Cancelled` behind. Live memory only (R3.5).
    superseded_by_question_prompt: bool = false,
    /// The first call of a child row already painted in the compact transcript.
    compact_row_shown: bool = false,
    /// First entry of the finished group this call belongs to in native scrollback.
    compact_sealed_group: ?u32 = null,
    fallback_disposition: ?ToolFallbackDisposition = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    presentation_group_id: ?types.ToolPresentationGroupId = null,
    command_output_entry_id: ?u32 = null,
    /// Whether the row shows a subagent's report or message to main
    /// (src/core/subagent/reports.zig, Row), not a call main made. Its call
    /// has no id, so only this mark tells the two apart.
    subagent_report: bool = false,
    /// Whether that report row shows a monitor's message, not a subagent's
    /// (src/core/subagent/reports.zig, Row.from_monitor). Set only with
    /// `subagent_report`.
    from_monitor: bool = false,
    /// Whether the call, a shell check, found its session's command ended,
    /// which its status (`Observed`) does not say when the command passed
    /// (`checkFoundCommandEnded` in src/core/agent/runtime/tool_presentation.zig).
    check_found_command_ended: bool = false,
    /// The file a read, edit, or write read or changed, as core resolved it
    /// with symlinks followed, the same for every way the call named the
    /// file: live, from the terminal event; on resume, the path its saved
    /// result names. It is absolute when the transcript knows the folder a
    /// relative one is in, and relative when the call may have run in another
    /// workspace (`TranscriptRuntime.saved_calls_root`). Only the compact rows
    /// read it: to join a file's changes, and to link to the file, which
    /// they do only from an absolute path.
    resolved_path: ?[]u8 = null,
    /// A `subagent` message that made a new subagent, as its host said
    /// live and its session saved (D101).
    subagent_started: bool = false,
    /// What the saved call a `read_tool_result` call reopened did, as core
    /// read it from the record live and its session saved (D105). Owned.
    opened_record: ?types.OpenedRecord = null,
    /// Where an admitted shell command ran, from admission's placement
    /// (`ToolLifecycleEvent.authoritative_started.command_placement` and
    /// `ToolResultMemory.command_placement`). Null for any other call or a
    /// row restored from a saved session (R3.5).
    command_placement: ?types.CommandPlacement = null,
    /// The MCP server a call's tool is on and the tool's own name, as core
    /// knew them when the call started or the session recorded them
    /// (`types.McpToolName`); null for any other call, or one core could not
    /// name. Only the compact rows read them.
    mcp_server: ?[]u8 = null,
    mcp_tool: ?[]u8 = null,
    failure_reason: ?[]u8 = null,
    command_session_id: ?[]u8 = null,
    /// The words a live call's row reads if a cancel stops it
    /// (`ToolLifecycleEvent.authoritative_started.cancelled_summary`). Null
    /// for a call that has not started or a restored row.
    cancelled_summary: ?[]u8 = null,
    stopped_question: bool = false,
    toolbox_entry: ?types.ToolboxEntryKind = null,
    /// What a streaming call's arguments name so far, as core sent it with
    /// the call (`ToolLifecycleEvent.provisional.target`). The compact rows
    /// place a call that is still streaming by it. Null for a call core has
    /// named nothing for, and for a restored row.
    live_target: ?[]u8 = null,
    invalid_field_count: u16 = 0,

    pub fn isCapturedCommand(self: ToolDetailRecord) bool {
        // Hand-built details and restored records may predate the explicit
        // classifier. Preserve their historical presentation contract.
        return self.captured_command or std.mem.eql(u8, self.tool_name, "run_command");
    }

    pub fn deinit(self: *ToolDetailRecord, alloc: std.mem.Allocator) void {
        alloc.free(self.tool_name);
        if (self.arguments_json) |value| alloc.free(value);
        if (self.command_display) |value| alloc.free(value);
        if (self.command_action_label) |value| alloc.free(value);
        if (self.result) |value| alloc.free(value);
        if (self.notice) |value| alloc.free(value);
        if (self.result_handle) |value| alloc.free(value);
        if (self.command_artifact_handle) |value| alloc.free(value);
        if (self.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (self.resolved_path) |value| alloc.free(value);
        if (self.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
        if (self.mcp_server) |value| alloc.free(value);
        if (self.mcp_tool) |value| alloc.free(value);
        types.freeOpenedRecord(alloc, self.opened_record);
        if (self.failure_reason) |value| alloc.free(value);
        if (self.command_session_id) |value| alloc.free(value);
        if (self.cancelled_summary) |value| alloc.free(value);
        if (self.live_target) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const FullDetailAppend = struct {
    attached: bool = false,
    ends_with_newline: bool = false,
};

pub const FullPresentationSink = struct {
    context: *anyopaque,
    skip_entry: *const fn (context: *anyopaque, entry: TranscriptEntry, index: usize) bool,
    override_kind: *const fn (context: *anyopaque, entry: TranscriptEntry) ?TranscriptBlockKind,
    append_override: *const fn (context: *anyopaque, entry: TranscriptEntry, out: *std.Io.Writer.Allocating) anyerror!bool,
    before_entry: *const fn (context: *anyopaque, entry_id: u32, out: *std.Io.Writer.Allocating) anyerror!void,
    append_detail: *const fn (context: *anyopaque, entry_id: u32, out: *std.Io.Writer.Allocating) anyerror!FullDetailAppend,
    /// Whether an overridden entry starts on the row under the block before
    /// it, with no blank row between: a model call's line under the text
    /// the call wrote.
    attaches_below: *const fn (context: *anyopaque, entry: TranscriptEntry, previous: TranscriptBlockKind) bool,
};

pub const AssistantTurnSegments = struct {
    /// Raw streamed text from the pacer, with inline SGR runs. No
    /// injected wraps. Paint-time reflow decides wrap boundaries
    /// for the current cols and reasserts SGR at each boundary so
    /// bold and colour never leak into continuation rows.
    text: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *AssistantTurnSegments, alloc: Allocator) void {
        self.text.deinit(alloc);
    }
};

pub const RawEntryClass = enum {
    welcome,
    turn_summary,
    tool_status,
    command_output,
    diff_block,
    question_resolution,
    turn_cancellation,
    subagent_status,
    unknown_raw,
};

pub const TranscriptBlockKind = enum {
    user_turn,
    assistant_turn,
    assistant_table,
    assistant_code_block,
    assistant_thematic_rule,
    turn_summary,
    welcome,
    tool_status,
    command_output,
    diff_block,
    system_notice,
    error_notice,
    cancel_notice,
    subagent_status,
    unknown_raw,
};

const TranscriptEntryClass = enum {
    user_turn,
    assistant_turn,
    assistant_table,
    assistant_code_block,
    assistant_thematic_rule,
    welcome,
    turn_summary,
    tool_status,
    command_output,
    diff_block,
    system_notice,
    context_notice,
    error_notice,
    cancel_notice,
    subagent_status,
    unknown_raw,
};

pub const LineProvenance = union(enum) {
    entry: struct {
        entry_id: u32,
        entry_class: TranscriptEntryClass,
        projection_part: enum { body, group_header, group_child, group_cancel } = .body,
    },
    block_separator,
    boundary_blank,
    capped_continuation,
    folded_command_output: struct {
        entry_id: ?u32,
        stream: command_output_content.Stream,
    },
    unattributed,
    empty_transcript,
};

pub const RowProvenance = struct {
    row: u16,
    source: LineProvenance,
};

pub fn blockKindForRawClass(class: RawEntryClass) TranscriptBlockKind {
    return switch (class) {
        .welcome => .welcome,
        .turn_summary => .turn_summary,
        .tool_status => .tool_status,
        .command_output => .command_output,
        .diff_block => .diff_block,
        .question_resolution => .cancel_notice,
        .turn_cancellation => .cancel_notice,
        .subagent_status => .subagent_status,
        .unknown_raw => .unknown_raw,
    };
}

pub fn blockKindForNoticeTone(tone: types.NoticeTone) TranscriptBlockKind {
    return switch (tone) {
        .information, .success, .warning, .neutral => .system_notice,
        .@"error" => .error_notice,
        .cancelled => .cancel_notice,
    };
}

pub fn blockGapRowsBetween(prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
    return default_block_gap_policy.gapBetween(prev, next);
}

fn blockKindForEntry(entry: TranscriptEntry) TranscriptBlockKind {
    return switch (entry) {
        .raw_bytes => |e| blockKindForRawClass(e.class),
        .semantic_notice => |e| blockKindForNoticeTone(e.tone),
        .user_turn => .user_turn,
        .assistant_turn => .assistant_turn,
        .assistant_table => .assistant_table,
        .assistant_code_block => .assistant_code_block,
        .assistant_thematic_rule => .assistant_thematic_rule,
        .question_answers => .unknown_raw,
    };
}

pub fn isEntryVisibleInCompactPresentation(entry: TranscriptEntry) bool {
    return switch (entry) {
        .semantic_notice => |notice| !notice.inline_hidden and notice.visibility == .compact_and_full,
        // Normal (compact) view never draws tool output or diff bodies (UI-4.3, UI-4.5, R1.8);
        // both belong exclusively to Ctrl+O (`full_transcript_screen.zig`).
        .raw_bytes => |raw| !raw.inline_hidden and raw.class != .command_output and raw.class != .diff_block,
        inline else => |payload| !payload.inline_hidden,
    };
}

fn entryClassForEntry(entry: TranscriptEntry) TranscriptEntryClass {
    return switch (entry) {
        .user_turn => .user_turn,
        .assistant_turn => .assistant_turn,
        .assistant_table => .assistant_table,
        .assistant_code_block => .assistant_code_block,
        .assistant_thematic_rule => .assistant_thematic_rule,
        .question_answers => .unknown_raw,
        .semantic_notice => |notice| switch (notice.tone) {
            .information, .success, .warning, .neutral => if (std.ascii.eqlIgnoreCase(notice.topic, "context"))
                .context_notice
            else
                .system_notice,
            .@"error" => .error_notice,
            .cancelled => .cancel_notice,
        },
        .raw_bytes => |raw| switch (raw.class) {
            .welcome => .welcome,
            .turn_summary => .turn_summary,
            .tool_status => .tool_status,
            .command_output => .command_output,
            .diff_block => .diff_block,
            .question_resolution => .cancel_notice,
            .turn_cancellation => .cancel_notice,
            .subagent_status => .subagent_status,
            .unknown_raw => .unknown_raw,
        },
    };
}

const BlockGapPolicy = struct {
    default_gap_rows: u16 = 1,

    pub fn gapBetween(self: BlockGapPolicy, prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
        if (prev == .tool_status and next == .command_output) return 0;
        if (prev == .command_output and next == .command_output) return 0;
        if (prev == .subagent_status and next == .subagent_status) return 0;
        return self.default_gap_rows;
    }
};

const EntryRenderOverride = struct {
    entry_id: u32,
    kind: TranscriptBlockKind,
    bytes: []const u8,
    line_provenance: []const LineProvenance = &.{},
};

pub const EntryRenderAction = union(enum) {
    keep,
    hide,
    override: struct {
        kind: TranscriptBlockKind,
        bytes: []const u8,
        line_provenance: []const LineProvenance = &.{},
    },
};

pub const default_block_gap_policy: BlockGapPolicy = .{};

pub const TurnRecap = union(enum) {
    /// A turn summary made without `appendTurnSummaryEntry` has no stored
    /// recap, so projection computes it from the entries before it.
    uncomputed,
    empty,
    text: []const u8,
};

pub const TranscriptEntry = union(enum) {
    /// Banners, command-output summaries, system notices, spinners:
    /// content with a fixed byte shape that does not reshape across
    /// widths. Entry owns the byte slice; freed with the entry.
    raw_bytes: RawBytesEntry,
    /// One retained semantic notice. Topic and body are owned by the entry;
    /// paint-time rendering supplies theme, width, marker, and spacing.
    semantic_notice: SemanticNoticeEntry,
    /// One user prompt. Stored as its logical text plus images and optional
    /// display-only skill spans; the bordered card is rebuilt at paint time
    /// at the current cols so reshape is correct at any width.
    user_turn: UserTurnEntry,
    /// One assistant response, populated incrementally as the pacer
    /// emits tokens. Reflowed at paint time for the current cols.
    assistant_turn: AssistantTurnEntry,
    /// One completed Markdown table, retained as cells so it can be
    /// re-laid out at the active terminal width.
    assistant_table: AssistantTableEntry,
    /// One completed Markdown code block, retained as literal source so it
    /// can be re-laid out at the active terminal width.
    assistant_code_block: AssistantCodeBlockEntry,
    /// One completed Markdown thematic rule, retained semantically so it
    /// can fill the active terminal width.
    assistant_thematic_rule: AssistantThematicRuleEntry,
    /// One answered question batch, retained as its question and answer
    /// pairs so the block re-wraps at the active terminal width.
    question_answers: QuestionAnswersEntry,

    pub const RawBytesEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        bytes: []const u8,
        class: RawEntryClass = .unknown_raw,
        lifecycle_pinned: bool = false,
        tail_trimmed: bool = false,
        /// The trimmed rows an empty trimmed row stands for on a Ctrl+O page:
        /// its own and those of the rows compacted into it.
        trimmed_rows: u32 = 0,
        turn_recap: TurnRecap = .uncomputed,
    };

    pub const SemanticNoticeEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        topic: []const u8,
        tone: types.NoticeTone,
        body: []const u8,
        visibility: types.NoticeVisibility,
        detail: []const u8 = "",
        detail_visibility: types.NoticeVisibility = .compact_and_full,
        // The producer will replace this entry in place; its bytes are not
        // final and must not be released into terminal history.
        pending_replacement: bool = false,
    };

    pub const UserTurnEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        turn: types.UserTurn,
        skill_tokens: []input_visual_layout.SkillTokenSpan = &.{},
    };

    pub const AssistantTurnEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        /// Holds a line fx wrote between steps, such as the empty-reply
        /// nudge. It draws as any other text; the main screen draws the
        /// turn's later calls below it (`breaksPresentationGroup`).
        operational: bool = false,
        /// Closed to further streaming appends (for example, a restart notice
        /// entry or a prior attempt sealed before a new attempt starts).
        sealed: bool = false,
        segments: AssistantTurnSegments,
    };

    pub const AssistantTableEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        table: assistant_presentation.TablePayload,
    };

    pub const AssistantCodeBlockEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        block: assistant_presentation.CodeBlockPayload,
    };

    pub const AssistantThematicRuleEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
    };

    pub const QuestionAnswersEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        inline_hidden: bool = false,
        /// Owned by the entry, strings included (`question_resolution.dupeAnswers`).
        answers: []const types.QuestionAnswer,
    };

    pub fn hideInline(self: *TranscriptEntry) void {
        switch (self.*) {
            inline else => |*payload| payload.inline_hidden = true,
        }
    }

    pub fn id(self: TranscriptEntry) u32 {
        return switch (self) {
            .raw_bytes => |e| e.id,
            .semantic_notice => |e| e.id,
            .user_turn => |e| e.id,
            .assistant_turn => |e| e.id,
            .assistant_table => |e| e.id,
            .assistant_code_block => |e| e.id,
            .assistant_thematic_rule => |e| e.id,
            .question_answers => |e| e.id,
        };
    }

    pub fn createdAtMs(self: TranscriptEntry) i64 {
        return switch (self) {
            .raw_bytes => |e| e.created_at_ms,
            .semantic_notice => |e| e.created_at_ms,
            .user_turn => |e| e.created_at_ms,
            .assistant_turn => |e| e.created_at_ms,
            .assistant_table => |e| e.created_at_ms,
            .assistant_code_block => |e| e.created_at_ms,
            .assistant_thematic_rule => |e| e.created_at_ms,
            .question_answers => |e| e.created_at_ms,
        };
    }

    pub fn deinit(self: *TranscriptEntry, alloc: Allocator) void {
        switch (self.*) {
            .raw_bytes => |e| {
                alloc.free(e.bytes);
                switch (e.turn_recap) {
                    .text => |recap| alloc.free(recap),
                    .uncomputed, .empty => {},
                }
            },
            .semantic_notice => |e| {
                alloc.free(e.topic);
                alloc.free(e.body);
                alloc.free(e.detail);
            },
            .user_turn => |*e| {
                types.freeUserTurn(alloc, e.turn);
                for (e.skill_tokens) |token| {
                    alloc.free(@constCast(token.name));
                    alloc.free(@constCast(token.path));
                }
                if (e.skill_tokens.len > 0) alloc.free(e.skill_tokens);
            },
            .assistant_turn => |*e| e.segments.deinit(alloc),
            .assistant_table => |*e| e.table.deinit(alloc),
            .assistant_code_block => |*e| e.block.deinit(alloc),
            .assistant_thematic_rule => {},
            .question_answers => |e| question_resolution.freeAnswers(alloc, e.answers),
        }
    }
};

/// Reflow assistant text to fit within `cols` while preserving inline
/// SGR attributes and OSC 8 links across wrap boundaries. Paragraphs wrap at whitespace
/// and move a preceding word down when that avoids a single-word tail.
/// Pre-existing hard newlines in `text` are honoured. The returned slice is
/// owned by the caller and freed with `alloc`.
pub fn wrapAssistantText(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    return assistant_wrap.wrapAssistantText(alloc, text, cols);
}

fn renderThematicRuleForTranscript(alloc: Allocator, cols: u16) ![]u8 {
    if (cols == 0) return alloc.dupe(u8, "");

    const gutter = assistant_wrap.gutterWidth(cols);
    const rule_width = cols -| gutter;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendNTimes(alloc, ' ', gutter);
    const rule = ansi.mark(shared_theme.current().rule_open, .dim);
    try out.appendSlice(alloc, rule.open);
    var i: u16 = 0;
    while (i < rule_width) : (i += 1) try out.appendSlice(alloc, "\xe2\x94\x80");
    try out.appendSlice(alloc, rule.close);
    return out.toOwnedSlice(alloc);
}

fn toolStatusOmissionMarker(cols: u16) []const u8 {
    return switch (cols) {
        0 => "",
        1 => ".",
        2 => "..",
        else => "...",
    };
}

const ToolStatusLine = struct {
    end: usize,
    next: usize,
    hard_break: bool = false,
    omitted_rune: bool = false,
};

fn skipToolStatusWrapWhitespace(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return index;
}

fn toolStatusTokenExceedsWidth(text: []const u8, start: usize, max_width: usize) bool {
    if (max_width == 0) return false;

    var index = start;
    var width: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            if (end <= index) return false;
            index = end;
            continue;
        }
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return false;
        if (byte < 32) {
            index += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(text, index);
        const cell_width = unit.cell_width;
        if (width + cell_width > max_width) return true;
        width += cell_width;
        index += unit.byte_len;
    }
    return false;
}

fn scanToolStatusLine(text: []const u8, start: usize, max_width: usize) ToolStatusLine {
    if (start >= text.len or max_width == 0) return .{ .end = start, .next = start };

    var index = start;
    var width: usize = 0;
    var last_wrap_end: ?usize = null;
    var last_wrap_next: usize = start;
    // The width after the last space or tab that fits. When width is still
    // this value, no cell of the word after the break is on the row.
    var width_at_wrap: usize = 0;
    // The run of spaces and tabs the scan is in, and the width before it. An
    // escape or another control byte ends a run, so a space before it stays.
    const SpaceRun = struct { start: usize, width: usize };
    var space_run: ?SpaceRun = null;
    // Where the sequences right before the next byte start. When a character
    // after them does not fit, they go with it to the next row, or out with
    // the text that a cut leaves out, as in `display_width.cutPrefixIgnoringAnsi`:
    // a style or a link that opens for that text stays off this row and off
    // the cut's marker. A link close or an SGR that only ends styles, with no
    // opener before it in the run, ends what the text before it drew, so it
    // stays on this row, as a notice row's does (`scanNoticeLine`). A
    // zero-width mark after them marks the character before them, so it
    // ends the run and keeps them on this row. Before a space where the row
    // breaks, they go to the next row the same way: the row ends before
    // them, and the next row takes back the state they set.
    var sequences_start: ?usize = null;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            if (end <= index) return .{ .end = index, .next = text.len, .omitted_rune = true };
            space_run = null;
            if (sequences_start == null and !sequenceEndsStyles(text[index..end])) sequences_start = index;
            index = end;
            continue;
        }
        const cut = sequences_start orelse index;
        sequences_start = null;
        // The openers right before a line break are for the text after it,
        // so the row ends before them, and the next row takes back the
        // state they set.
        if (byte == '\n' or byte == '\r') {
            return .{ .end = cut, .next = lineBreakEnd(text, index), .hard_break = true };
        }
        if (byte == ' ' or byte == '\t') {
            const run: SpaceRun = space_run orelse .{ .start = cut, .width = width };
            space_run = run;
            const next = skipToolStatusWrapWhitespace(text, index);
            const cell_width: usize = if (byte == ' ') 1 else 0;
            // A line ends at its last word: the spaces before the break stay
            // off it too, unless nothing visible comes before them.
            const end = if (run.width > 0) run.start else index;
            if (width + cell_width > max_width) {
                return .{ .end = end, .next = next };
            }
            last_wrap_end = end;
            last_wrap_next = next;
            width += cell_width;
            width_at_wrap = width;
            index += 1;
            continue;
        }
        space_run = null;
        if (byte < 32) {
            index += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(text, index);
        const cell_width = unit.cell_width;
        if (width + cell_width > max_width) {
            if (last_wrap_end) |end| {
                // A word too long for any row fills the rest of this row, but
                // only when part of it is already here. Otherwise the row would
                // end in the spaces before it.
                const word_on_row = width > width_at_wrap;
                if (word_on_row and toolStatusTokenExceedsWidth(text, last_wrap_next, max_width)) {
                    return .{ .end = cut, .next = cut };
                }
                return .{ .end = end, .next = last_wrap_next };
            }
            if (width == 0) {
                const after = omittedUnitRowEnd(text, index + unit.byte_len);
                return .{
                    .end = index,
                    .next = after.next,
                    .hard_break = after.hard_break,
                    .omitted_rune = true,
                };
            }
            return .{ .end = cut, .next = cut };
        }
        width += cell_width;
        index += unit.byte_len;
    }

    return .{ .end = index, .next = index };
}

/// Where the row that leaves out the character ending at `unit_end` hands
/// over to the next row, and whether a line break ends it. The zero-width
/// marks on the character go out with it; the style and link ends right
/// after it end what came before it, so this row writes them
/// (`appendToolStatusRowText`) and the next row takes back the state after
/// them; and a line break right after them ends this row, so it draws no
/// blank row of its own. `scanNoticeLine` keeps the same bytes with a
/// character it forces onto a row.
fn omittedUnitRowEnd(text: []const u8, unit_end: usize) struct { next: usize, hard_break: bool } {
    var next = unit_end;
    while (next < text.len) {
        if (text[next] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, next);
            if (end <= next or !sequenceEndsStyles(text[next..end])) break;
            next = end;
            continue;
        }
        if (text[next] == '\t') {
            // The `?` fills its one column, where a tab moves no column, so
            // the marks after tabs are the character's too, as
            // `display_width.marksRunEnd` takes them.
            const marks_end = display_width.marksRunEnd(text, next);
            if (marks_end == next) break;
            next = marks_end;
            continue;
        }
        // A mark is never ASCII; an ASCII byte with no width is a control.
        if (text[next] < 0x80) break;
        const mark = display_width.displayUnitAt(text, next);
        if (mark.byte_len == 0 or mark.cell_width > 0) break;
        next += mark.byte_len;
    }
    if (next < text.len and (text[next] == '\n' or text[next] == '\r')) {
        return .{ .next = lineBreakEnd(text, next), .hard_break = true };
    }
    return .{ .next = next, .hard_break = false };
}

/// The end of the line break at `text[index]`, a `\n`, a `\r`, or a `\r\n`.
fn lineBreakEnd(text: []const u8, index: usize) usize {
    return if (text[index] == '\r' and index + 1 < text.len and text[index + 1] == '\n') index + 2 else index + 1;
}

fn lineLeavesToolStatusContent(text: []const u8, line: ToolStatusLine) bool {
    return line.next < text.len or line.omitted_rune;
}

fn plainToolStatusFitsPreview(text: []const u8, cols: u16) bool {
    if (text.len > cols) return false;

    var hard_breaks: u8 = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        switch (text[index]) {
            0x1b => return false,
            '\n' => {
                hard_breaks += 1;
                if (hard_breaks > 1) return false;
            },
            '\r' => {
                hard_breaks += 1;
                if (hard_breaks > 1) return false;
                if (index + 1 < text.len and text[index + 1] == '\n') index += 1;
            },
            else => {},
        }
    }
    return true;
}

fn toolStatusNeedsPreview(text: []const u8, cols: u16) bool {
    if (cols == 0 or text.len == 0) return false;
    if (plainToolStatusFitsPreview(text, cols)) return false;

    const first = scanToolStatusLine(text, 0, cols);
    if (first.omitted_rune) return true;
    if (first.hard_break) return first.next < text.len;
    return lineLeavesToolStatusContent(text, first);
}

/// The next SGR sequence in `text` from `index.*`, which moves past it.
fn nextToolStatusSgr(text: []const u8, index: *usize) ?[]const u8 {
    while (std.mem.findScalarPos(u8, text, index.*, 0x1b)) |escape| {
        const end = display_width.ansiSequenceEnd(text, escape);
        if (end <= escape) {
            index.* = escape + 1;
            continue;
        }
        index.* = end;
        const sequence = text[escape..end];
        if (isCompleteSgr(sequence)) return sequence;
    }
    return null;
}

/// Ends a wrapped tool status row and starts the next, as a notice row does,
/// so that each row draws the same alone: the link the row holds at its end,
/// when `holds_link`, closes there, the indent is drawn plain and outside it,
/// and the styles of `through`, the text up to the next row's start, open
/// again after the indent. `before` is the text up to the row's end, and
/// `through` holds it and the bytes the break skips. Returns the opener of
/// the link open after `through`, which the caller writes again before the
/// next row's text when that row takes it back (`link_rows.rowTakesLinkBack`).
fn appendToolStatusRowBreak(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    before: []const u8,
    through: []const u8,
    holds_link: bool,
    indent: usize,
) !?[]const u8 {
    try appendPlainToolStatusRowBreak(alloc, out, before, holds_link, indent);
    var index: usize = 0;
    while (nextToolStatusSgr(through, &index)) |sgr| try out.appendSlice(alloc, sgr);
    return openLinkAfter(through);
}

/// The row break and the plain indent of `appendToolStatusRowBreak`, without
/// the styles of `before` opened again after the indent: for a row with no
/// text of its own, whose marker those styles are not for.
fn appendPlainToolStatusRowBreak(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    before: []const u8,
    holds_link: bool,
    indent: usize,
) !void {
    if (holds_link) try out.appendSlice(alloc, notice_osc8_close);
    try out.append(alloc, '\n');
    var probe: usize = 0;
    if (nextToolStatusSgr(before, &probe) != null) try out.appendSlice(alloc, "\x1b[0m");
    try out.appendNTimes(alloc, ' ', indent);
}

/// The start of every diff row's gutter: two spaces, the bar, and a space.
const diff_bar = "  │ ";
/// The columns `diff_bar` takes.
const diff_bar_width: u16 = 4;

const DiffPrefix = struct {
    text_start: usize,
    width: u16,
    /// Where the gutter's bar starts: the styles before it are the gutter's.
    bar_start: usize,
};

fn skipDiffPrefixAnsi(line: []const u8, index: *usize) bool {
    while (index.* < line.len and line[index.*] == 0x1b) {
        const end = display_width.ansiSequenceEnd(line, index.*);
        if (end <= index.*) return false;
        index.* = end;
    }
    return true;
}

fn consumeDiffPrefixByte(line: []const u8, index: *usize, expected: u8) bool {
    if (!skipDiffPrefixAnsi(line, index)) return false;
    if (index.* >= line.len or line[index.*] != expected) return false;
    index.* += 1;
    return true;
}

fn diffPrefix(line: []const u8) ?DiffPrefix {
    var index: usize = 0;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    if (!skipDiffPrefixAnsi(line, &index)) return null;
    if (!std.mem.startsWith(u8, line[index..], "│")) return null;
    const bar_start = index;
    index += "│".len;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;

    while (true) {
        if (!skipDiffPrefixAnsi(line, &index)) return null;
        if (index >= line.len or line[index] != ' ') break;
        index += 1;
    }
    var digit_count: usize = 0;
    while (true) {
        if (!skipDiffPrefixAnsi(line, &index)) return null;
        if (index >= line.len or !std.ascii.isDigit(line[index])) break;
        digit_count += 1;
        index += 1;
    }
    if (digit_count == 0) return null;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    if (!skipDiffPrefixAnsi(line, &index) or index >= line.len) return null;
    switch (line[index]) {
        '+', '-', ' ' => {},
        else => return null,
    }
    index += 1;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    if (!skipDiffPrefixAnsi(line, &index)) return null;

    const text_start = index;
    const width = std.math.cast(u16, display_width.visibleWidthIgnoringAnsi(line[0..text_start])) orelse return null;
    if (width < diff_bar_width) return null;
    return .{ .text_start = text_start, .width = width, .bar_start = bar_start };
}

fn isCompleteSgr(sequence: []const u8) bool {
    return sequence.len >= 3 and sequence[0] == 0x1b and sequence[1] == '[' and sequence[sequence.len - 1] == 'm';
}

/// Whether `sequence` is an SGR that ends styles and starts none: every
/// parameter after its last reset, or every parameter when it has none,
/// turns a style off (bold and dim, italic, underline, blink, inverse,
/// hidden, strikethrough, the foreground, the background, or the underline
/// color). It reads the parameters as the terminal engine does
/// (`vt_emulator.Grid.applySgr`, `extendedColorAt`): by value, so `ESC[00m`
/// resets and `38;05;0` is a color, and with a color's own parameters only
/// after a `5` or a `2` that as many parameters follow, so the 0 of `38;5;0`
/// is no reset, but the 0 of `38;0` is, and a bare `38` or `38;2;0;0` sets
/// no color. A mode or an operand with a colon is no such `5`, `2`, or
/// operand, so `38;5:1;0` and `38;2;1:2;0;0` end styles, as tmux 3.6 reads
/// them (`theme.semicolonColorOperands`). A parameter with a colon is read as
/// tmux 3.6 reads one (`theme.colonParameter`): `4:0` ends the underline, and
/// any other starts something, even a form tmux reads as nothing, such as
/// `0:1` or `:1`, since what a colon means is not settled. So
/// `38;2;1;2;0:1` starts dim and bold. `ESC[1;0m` ends styles; `ESC[0;1m`
/// starts bold. A sequence with a private marker, such as `ESC[>4;0m`, is no
/// SGR.
fn sgrEndsStyles(sequence: []const u8) bool {
    if (!isCompleteSgr(sequence)) return false;
    const parameters = sequence[2 .. sequence.len - 1];
    for (parameters) |byte| switch (byte) {
        '0'...'9', ';', ':' => {},
        else => return false,
    };
    var ends = true;
    // Parameters that belong to the 38, 48, or 58 before them.
    var color_operands: usize = 0;
    var groups = std.mem.splitScalar(u8, parameters, ';');
    while (groups.next()) |group| {
        if (color_operands > 0) {
            color_operands -= 1;
            continue;
        }
        if (std.mem.findScalar(u8, group, ':') != null) {
            if (shared_theme.colonParameter(group) != .underline_off) ends = false;
            continue;
        }
        switch (sgrParameterValue(group)) {
            0 => ends = true,
            22, 23, 24, 25, 27, 28, 29, 39, 49, 59 => {},
            38, 48, 58 => {
                // `38;5;N` and `38;2;R;G;B` take their operands when that
                // many follow with no colon in them; any other form is the
                // introducer alone, which sets no color, and the parameters
                // after it count on their own.
                const operands = shared_theme.semicolonColorOperands(groups.rest());
                if (operands > 0) {
                    ends = false;
                    color_operands = operands;
                }
            },
            else => ends = false,
        }
    }
    return ends;
}

/// The value of an SGR parameter with no colon: an empty one is 0, and one
/// too large to read is no style fx knows.
fn sgrParameterValue(group: []const u8) u16 {
    if (group.len == 0) return 0;
    return std.fmt.parseUnsigned(u16, group, 10) catch std.math.maxInt(u16);
}

/// Appends the SGR sequences in `trailing`, the sequences a cut takes off a
/// row's end, that only end styles (`sgrEndsStyles`). They end what `kept`,
/// the text the cut keeps on the row, drew, so they stay, and the indent or
/// the omission marker after them draws outside that style; the others open
/// for text the cut leaves out. When `kept` draws no column, an
/// end would end the caller's own style instead, so none stays. The
/// zero-width marks among them go too, and the ends after a mark still stay;
/// the first character that draws ends the scan, and so does a line break or
/// a tab, which moves the cursor as a character does, so the ends after it
/// are for the text after it. `kept` can be the end of `out`'s own items:
/// it is read before anything is appended.
pub fn appendStyleEnds(alloc: Allocator, out: *std.ArrayList(u8), kept: []const u8, trailing: []const u8) !void {
    if (display_width.visibleWidthIgnoringAnsi(kept) == 0) return;
    var index: usize = 0;
    while (index < trailing.len) {
        if (trailing[index] != 0x1b) {
            // The marks end at the next sequence, so a line break or a tab
            // among them is outside every sequence.
            const marks_end = display_width.zeroWidthMarksEnd(trailing, index);
            if (marks_end == index or std.mem.findAny(u8, trailing[index..marks_end], "\r\n\t") != null) return;
            index = marks_end;
            continue;
        }
        const end = display_width.ansiSequenceEnd(trailing, index);
        if (end <= index) return;
        if (sgrEndsStyles(trailing[index..end])) try out.appendSlice(alloc, trailing[index..end]);
        index = end;
    }
}

/// Where the escape sequences at `text[start..end]`'s start end.
fn leadingSequencesEnd(text: []const u8, start: usize, end: usize) usize {
    var index = start;
    while (index < end and text[index] == 0x1b) {
        const sequence_end = display_width.ansiSequenceEnd(text, index);
        if (sequence_end <= index or sequence_end > end) break;
        index = sequence_end;
    }
    return index;
}

/// Whether `sequence` only ends what the text before it opened: a link close
/// or an SGR that ends styles.
fn sequenceEndsStyles(sequence: []const u8) bool {
    return link_rows.isLinkClose(sequence) or sgrEndsStyles(sequence);
}

fn appendSgrTransitions(
    alloc: Allocator,
    transitions: *std.ArrayList(u8),
    bytes: []const u8,
) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] != 0x1b) {
            index += display_width.decodeNextRune(bytes, index).len;
            continue;
        }
        const end = display_width.ansiSequenceEnd(bytes, index);
        if (end <= index) return;
        const sequence = bytes[index..end];
        if (isCompleteSgr(sequence)) try transitions.appendSlice(alloc, sequence);
        index = end;
    }
}

/// Counts the bytes of `line` that each step reads as work for
/// `checkpoint`, so a pending key stops one long line (R2.1).
fn reflowDiffRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    prefix: DiffPrefix,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    try build_checkpoint.consume(checkpoint, prefix.text_start);
    // The link the terminal holds on the row being written. The prefix ends
    // with the text's leading sequences (`diffPrefix`), so a close there
    // with no link open closes nothing and is left out. A row
    // that takes no link back holds none, so a close among its sequences is
    // left out too, as is a close the text has with no link open.
    var held: ?[]const u8 = null;
    // Where the row being written starts in `out`.
    var row_start = out.items.len;
    try link_rows.appendWithoutLoneLinkCloses(alloc, out, line[0..prefix.text_start], &held);

    // Each continuation row draws its bar in the gutter's own styles, as the
    // first row does, and takes the text's styles and link back after its
    // indent, so the chrome never draws in a style or a link of the text.
    var gutter_sgr: std.ArrayList(u8) = .empty;
    defer gutter_sgr.deinit(alloc);
    try appendSgrTransitions(alloc, &gutter_sgr, line[0..prefix.bar_start]);
    var sgr_transitions: std.ArrayList(u8) = .empty;
    defer sgr_transitions.deinit(alloc);
    try appendSgrTransitions(alloc, &sgr_transitions, line[0..prefix.text_start]);
    // The text's link, which the prefix leaves open as it leaves `held`.
    var link = held;

    // The next column a character draws in, as a u32, so it can count past
    // the last column of even the widest terminal with no overflow.
    const text_start_col: u32 = @as(u32, prefix.width) + 1;
    var col: u32 = text_start_col;
    var index = prefix.text_start;
    // Where the sequences right before the next character start. They go to
    // the row that character lands on, so a style or a link that opens for
    // it does not end the row above. A link close or an SGR that only ends
    // styles, with no opener before it in the run, ends what the row above
    // drew, so it stays there, as a notice row's does (`scanNoticeLine`). A
    // zero-width mark after them marks the character before them, so it
    // keeps them on its row.
    var sequences_start: ?usize = null;
    while (index < line.len) {
        if (line[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(line, index);
            try build_checkpoint.consume(checkpoint, end -| index);
            if (end <= index) {
                try out.appendSlice(alloc, line[sequences_start orelse index ..]);
                return;
            }
            const sequence = line[index..end];
            if (sequences_start == null) {
                var link_after = link;
                link_rows.updateLink(sequence, &link_after);
                if ((link != null and link_after == null) or sgrEndsStyles(sequence)) {
                    try link_rows.appendWithoutLoneLinkCloses(alloc, out, sequence, &held);
                    try appendSgrTransitions(alloc, &sgr_transitions, sequence);
                    link = link_after;
                } else {
                    sequences_start = index;
                }
            }
            index = end;
            continue;
        }

        const unit = display_width.displayUnitAt(line, index);
        try build_checkpoint.consume(checkpoint, unit.byte_len);
        const width = unit.cell_width;
        if (width > 0) {
            const cell_width: u32 = @intCast(width);
            // A row with no text on it yet takes the character anyway: the
            // next row has no more room, and a break here would leave this
            // row with no text, and a link that opens for the character
            // closed again with none. Past the last column the character
            // wraps, as `display_width.shouldWrapAt` reads it.
            if (col > text_start_col and col + cell_width - 1 > cols) {
                const run = if (sequences_start) |start| line[start..index] else "";
                try appendDiffContinuation(alloc, out, gutter_sgr.items, prefix.width, sgr_transitions.items, link, run, &held);
                row_start = std.mem.findScalarLast(u8, out.items, '\n').? + 1;
                col = text_start_col;
            }
            col += cell_width;
        }
        if (sequences_start) |start| {
            const sequences = line[start..index];
            try link_rows.appendWithoutLoneLinkCloses(alloc, out, sequences, &held);
            try appendSgrTransitions(alloc, &sgr_transitions, sequences);
            link_rows.updateLink(sequences, &link);
            sequences_start = null;
        }
        try out.appendSlice(alloc, line[index .. index + unit.byte_len]);
        index += unit.byte_len;
    }
    if (sequences_start) |start| try link_rows.appendWithoutLoneLinkCloses(alloc, out, line[start..], &held);
    try leaveOutOpenersAfterLastCell(alloc, out, row_start, checkpoint);
}

/// Writes the row at `out.items[row_start..]`, a line's last row, again
/// without each link opener after its last cell, and the close of such a
/// link (`link_rows.appendRowText`): the sequences at the line's end, and the
/// zero-width characters after them, draw no cell. The bytes it reads for the
/// row's last cell, then the bytes it copies, count as work for `checkpoint`
/// (R2.1).
fn leaveOutOpenersAfterLastCell(alloc: Allocator, out: *std.ArrayList(u8), row_start: usize, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    const written = out.items[row_start..];
    if (std.mem.find(u8, written, notice_osc8_prefix) == null) return;
    const cells_end = try countedRowCellsEnd(written, checkpoint);
    if (!link_rows.rowTextLeavesOutBefore(written, cells_end)) return;
    try build_checkpoint.consume(checkpoint, written.len);
    const row = try alloc.dupe(u8, written);
    defer alloc.free(row);
    out.shrinkRetainingCapacity(row_start);
    var held: ?[]const u8 = null;
    try link_rows.appendRowTextBefore(alloc, out, row, cells_end, &held);
}

/// Ends a diff row inside its text and starts the next: the link the row
/// holds, `held`, closes, the bar draws in the gutter's own styles
/// `gutter_sgr` with the indent to the text's column, and the text's styles
/// `text_sgr` and link take back after it. The link opens again only when
/// `run`, the sequences right before the character that wraps, leaves it as
/// it is (`link_rows.rowTakesLinkBack`); a run that closes it or opens
/// another writes that itself, so the row holds no link with no text.
/// `held` is the link the new row holds on return.
fn appendDiffContinuation(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    gutter_sgr: []const u8,
    prefix_width: u16,
    text_sgr: []const u8,
    link: ?[]const u8,
    run: []const u8,
    held: *?[]const u8,
) !void {
    if (held.* != null) try out.appendSlice(alloc, link_close);
    held.* = null;
    try out.appendSlice(alloc, "\x1b[0m\n");
    try out.appendSlice(alloc, gutter_sgr);
    try out.appendSlice(alloc, diff_bar);
    try out.appendNTimes(alloc, ' ', prefix_width - diff_bar_width);
    try out.appendSlice(alloc, "\x1b[0m");
    try out.appendSlice(alloc, text_sgr);
    if (link) |opener| {
        // The character that wraps is the row's first cell.
        if (link_rows.rowTakesLinkBack(opener, run, true)) {
            try out.appendSlice(alloc, opener);
            held.* = opener;
        }
    }
}

/// `text` with each character wider than `cols` drawn as `?`, in its style and
/// link, as assistant and tool rows draw one; null when it has none, at zero
/// columns, where nothing draws, or at `display_width.max_cell_width` columns
/// or more, where a row holds every character, so it reads no text then. For
/// rows that reach the terminal unwrapped: no row holds such a character, so
/// the terminal engine drops it while the row count gives it a row, and the
/// frame fails. Its marks go with it, and escape sequences stay.
/// The caller owns the result.
fn markUnfitCharacters(alloc: Allocator, text: []const u8, cols: u16) Allocator.Error!?[]u8 {
    return markUnfitCharactersInterruptible(alloc, text, cols, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
    };
}

/// `markUnfitCharacters`, with the bytes that each step reads counted as work
/// for `checkpoint`, the marks that a `?` drops with its character too, so a
/// long text still polls for input (R2.1).
pub fn markUnfitCharactersInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) (Allocator.Error || error{InputPending})!?[]u8 {
    if (cols == 0 or cols >= display_width.max_cell_width) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const step_start = index;
        index = step: {
            if (text[index] == 0x1b) break :step display_width.ansiSequenceEnd(text, index);
            if (text[index] >= 0x20 and text[index] <= 0x7e) {
                const run_end = transcript_measure.asciiRunEnd(text, index);
                if (run_end > index) break :step run_end;
            }
            const unit = display_width.displayUnitAt(text, index);
            if (unit.byte_len == 0) break;
            const drawn = unitOnRow(text, index, unit, cols);
            if (drawn.replaced) {
                try out.appendSlice(alloc, text[copied..index]);
                try out.appendSlice(alloc, drawn.bytes);
                copied = drawn.end;
            }
            break :step drawn.end;
        };
        try build_checkpoint.consume(checkpoint, index - step_start);
    }
    if (copied == 0) return null;
    try out.appendSlice(alloc, text[copied..]);
    return try out.toOwnedSlice(alloc);
}

/// What a row `cols` wide draws for `unit`, the character at `text[index..]`.
const UnitOnRow = struct {
    /// The character, or `?` in its place when it is wider than the row.
    bytes: []const u8,
    cell_width: usize,
    /// Where the text after it starts.
    end: usize,
    replaced: bool,
};

/// How a row `cols` wide draws `unit`, the character at `text[index..]`: as it
/// is, or as `?` when it is wider than the row, since no row holds it. The
/// `?` takes the character's place in its style and link, and its zero-width
/// marks go with it, with the tabs before them (`display_width.marksRunEnd`);
/// a line break after it stays, and so does a tab that no mark follows.
/// `markUnfitCharacters`, the full transcript's rows, and the rows of
/// `assistant_wrap` draw one so.
/// Nothing draws at 0 columns, so there every character stays as it is, as
/// `markUnfitCharacters` keeps the text then.
pub fn unitOnRow(text: []const u8, index: usize, unit: display_width.DisplayUnit, cols: u16) UnitOnRow {
    const unit_end = index + unit.byte_len;
    if (cols == 0 or unit.cell_width <= cols) return .{ .bytes = text[index..unit_end], .cell_width = unit.cell_width, .end = unit_end, .replaced = false };
    return .{ .bytes = "?", .cell_width = 1, .end = display_width.marksRunEnd(text, unit_end), .replaced = true };
}

test "a row draws a character wider than it as ? and keeps every character at 0 columns" {
    const text = "日\u{301}x";
    const unit = display_width.displayUnitAt(text, 0);
    const one = unitOnRow(text, 0, unit, 1);
    try std.testing.expectEqualStrings("?", one.bytes);
    try std.testing.expectEqual("日\u{301}".len, one.end);
    const two = unitOnRow(text, 0, unit, 2);
    try std.testing.expectEqualStrings("日", two.bytes);
    const none = unitOnRow(text, 0, unit, 0);
    try std.testing.expectEqualStrings("日", none.bytes);
    try std.testing.expectEqual(@as(usize, 2), none.cell_width);
    try std.testing.expect(!none.replaced);
}

/// Reflows logical diff rows for the current terminal width. The caller owns
/// the returned bytes.
fn reflowDiffBlock(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    return reflowDiffBlockInterruptible(alloc, text, cols, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `reflowDiffBlock` that counts its work for `checkpoint`: each line break,
/// the bytes of each line as it reflows them, and the bytes that its pass for
/// the characters no row holds reads, so a pending key stops a
/// large diff or one long line (R2.1).
pub fn reflowDiffBlockInterruptible(alloc: Allocator, text: []const u8, cols: u16, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
    if (cols == 0 or text.len == 0) return alloc.dupe(u8, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var start: usize = 0;
    while (start < text.len) {
        const newline = std.mem.findScalarPos(u8, text, start, '\n');
        const end = newline orelse text.len;
        // A line's break counts as work, so an empty line counts too.
        try build_checkpoint.tick(checkpoint);
        const line = text[start..end];
        const prefix = diffPrefix(line);
        if (prefix != null and prefix.?.width < cols) {
            try reflowDiffRow(alloc, &out, line, prefix.?, cols, checkpoint);
        } else {
            // A line the writer cannot fit goes out as it came, with no link
            // open at its start, as `reflowDiffRow` starts a line, but
            // without a close that closes nothing or an opener after its
            // last cell.
            var held: ?[]const u8 = null;
            try appendRowTextCounted(alloc, &out, line, &held, checkpoint);
        }
        if (newline) |_| {
            try out.append(alloc, '\n');
            start = end + 1;
        } else break;
    }
    // A row whose prefix leaves no room goes out as it came.
    if (try markUnfitCharactersInterruptible(alloc, out.items, cols, checkpoint)) |marked| {
        out.deinit(alloc);
        return marked;
    }
    return out.toOwnedSlice(alloc);
}

/// `link_rows.appendRowText` that counts the bytes it reads as work for
/// `checkpoint`, a step at a time while it looks for the row's last cell,
/// then the bytes it copies before it copies them, so a pending key stops
/// one long row (R2.1).
fn appendRowTextCounted(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    bytes: []const u8,
    held: *?[]const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    if (std.mem.find(u8, bytes, notice_osc8_prefix) == null) {
        try build_checkpoint.consume(checkpoint, bytes.len);
        return out.appendSlice(alloc, bytes);
    }
    const cells_end = try countedRowCellsEnd(bytes, checkpoint);
    try build_checkpoint.consume(checkpoint, bytes.len);
    try link_rows.appendRowTextBefore(alloc, out, bytes, cells_end, held);
}

/// `link_rows.rowCellsEnd` that counts the bytes of each step as work for
/// `checkpoint`.
fn countedRowCellsEnd(bytes: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !usize {
    var scan: link_rows.RowCellsScan = .{ .text = bytes };
    while (scan.next()) |read| try build_checkpoint.consume(checkpoint, read);
    return scan.cells_end;
}

fn formatToolStatusPreview(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or text.len == 0) return out.toOwnedSlice(alloc);

    const first = scanToolStatusLine(text, 0, cols);
    const marker = toolStatusOmissionMarker(cols);
    // A first character wider than the row leaves the row no text, so the
    // preview draws only the marker, as the activity row does. The sequences
    // before that character are for it, and the cut leaves it out, so they
    // stay out and the marker draws plain.
    if (first.omitted_rune) {
        try out.appendSlice(alloc, marker);
        return out.toOwnedSlice(alloc);
    }
    // Each row leaves out an opener after its last cell
    // (`link_rows.appendRowText`); the next row takes the link
    // back itself.
    var first_link: ?[]const u8 = null;
    try link_rows.appendRowText(alloc, &out, text[0..first.end], &first_link);
    if (!lineLeavesToolStatusContent(text, first)) {
        if (first.hard_break) try out.append(alloc, '\n');
        return out.toOwnedSlice(alloc);
    }

    const continuation_indent: usize = if (cols >= 6) 2 else 0;
    const continuation_width = @as(usize, cols) - continuation_indent;
    const full_second = scanToolStatusLine(text, first.next, continuation_width);
    const second_fits = !lineLeavesToolStatusContent(text, full_second);
    const second = if (second_fits)
        full_second
    else
        scanToolStatusLine(text, first.next, continuation_width - marker.len);
    // When the marker follows, the sequences at the row's end, before a
    // space or a line break that the cut leaves out, are for the text after
    // it, so they stay out too, but the ones that end a style stay.
    const second_row = text[first.next..second.end];
    const second_text = if (second_fits)
        second_row
    else
        display_width.withoutTrailingSequences(second_row);
    // A row that draws no text of its own, only sequences or zero-width marks,
    // has no text for the link or the styles of the row above, so its indent
    // and marker are drawn plain, and its marks, which would join the indent,
    // are left out.
    const has_text = display_width.visibleWidthIgnoringAnsi(second_text) > 0;
    // The bytes the row break skips, its spaces and the openers before
    // them, count toward the state the next row takes back, and the row
    // takes it back only when its first cell is in it (`link_rows.rowTakesLinkBack`).
    var held: ?[]const u8 = if (!has_text) blk: {
        try appendPlainToolStatusRowBreak(alloc, &out, text[0..first.end], first_link != null, continuation_indent);
        break :blk null;
    } else blk: {
        const opener = (try appendToolStatusRowBreak(alloc, &out, text[0..first.end], text[0..first.next], first_link != null, continuation_indent)) orelse break :blk null;
        if (!link_rows.rowTakesLinkBack(opener, second_text[0..link_rows.rowFirstCell(second_text, 0, second_text.len)], true)) break :blk null;
        try out.appendSlice(alloc, opener);
        break :blk opener;
    };
    // The marker after a cut draws outside the link, so the row's text
    // holds its last cell also then.
    if (has_text) try link_rows.appendRowText(alloc, &out, second_text, &held);
    if (second_fits) {
        if (second.hard_break) try out.append(alloc, '\n');
        return out.toOwnedSlice(alloc);
    }

    // The style ends come from the text after the row's text, not only from
    // the row: the scan ends a row before an opener at the cut, so a style
    // end right after that opener is past the row.
    try appendStyleEnds(alloc, &out, second_text, text[first.next + second_text.len ..]);
    // A link that the cut leaves open would take in the marker and whatever
    // the terminal draws after it, so it closes first.
    if (held != null) try out.appendSlice(alloc, notice_osc8_close);
    try out.appendSlice(alloc, marker);
    if (std.mem.findScalar(u8, text, 0x1b) != null) try out.appendSlice(alloc, "\x1b[0m");
    return out.toOwnedSlice(alloc);
}

/// Renders a typed command status as one clipped physical row. The caller owns
/// the returned bytes.
pub fn formatCompactCommandStatus(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (cols == 0 or text.len == 0) return alloc.alloc(u8, 0);

    const line_end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    var next = line_end;
    if (next < text.len) {
        if (text[next] == '\r' and next + 1 < text.len and text[next + 1] == '\n') {
            next += 2;
        } else {
            next += 1;
        }
    }
    const line = text[0..line_end];
    const preserve_trailing_newline = text.len > 0 and
        (text[text.len - 1] == '\n' or text[text.len - 1] == '\r');
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    // The row leaves out a close that closes nothing and an opener after its
    // last cell (`link_rows.appendRowText`).
    var held: ?[]const u8 = null;
    if (next == text.len and display_width.fitsWidthIgnoringAnsi(line, cols)) {
        try link_rows.appendRowText(alloc, &out, line, &held);
        if (preserve_trailing_newline) try out.append(alloc, '\n');
        return out.toOwnedSlice(alloc);
    }

    // When the first line fits, the marker stands for the lines after it, so
    // the sequences at the line's end, which are for those lines, stay out,
    // but the ones that end a style stay.
    const prefix = display_width.withoutTrailingSequences(display_width.cutPrefixIgnoringAnsi(line, cols - 1));
    try link_rows.appendRowText(alloc, &out, prefix, &held);
    try appendStyleEnds(alloc, &out, prefix, line[prefix.len..]);
    // A link that the cut leaves open would take in the marker and whatever
    // the terminal draws after it, so it closes first.
    if (held != null) try out.appendSlice(alloc, notice_osc8_close);
    try out.appendSlice(alloc, "…");
    if (std.mem.findScalar(u8, prefix, 0x1b) != null) {
        try out.appendSlice(alloc, "\x1b[0m");
    }
    if (preserve_trailing_newline) try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

test "a compact command status row closes only a link it holds, at every width" {
    // The row writes no close while no link is open.
    const alloc = std.testing.allocator;
    for (link_rows.test_texts) |case| for (1..33) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        const row = try formatCompactCommandStatus(alloc, case.text, cols);
        defer alloc.free(row);
        errdefer std.debug.print("{d} columns: text {any}\nrow: {any}\n", .{ cols, case.text, row });
        try link_rows.expectRowsLinkTheirOwnText(row);
    };
}

// The footer draws a running command's status row each frame, so it reads
// the line only as far as it needs to see that it fits (R2.1).
test "a compact command status row reads a long line only up to the columns it has" {
    const alloc = std.testing.allocator;
    var reads: [2]usize = undefined;
    var rows: [2][]u8 = undefined;
    for ([_]usize{ 60, 600 }, &reads, &rows) |words, *read, *row| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (0..words) |_| try text.appendSlice(alloc, "word ");
        const before = display_width.unitReadsForTest();
        row.* = try formatCompactCommandStatus(alloc, text.items, 20);
        read.* = display_width.unitReadsForTest() - before;
    }
    defer for (rows) |row| alloc.free(row);
    try std.testing.expectEqualStrings(rows[0], rows[1]);
    try std.testing.expectEqualStrings("word word word word…", rows[0]);
    try std.testing.expectEqual(reads[0], reads[1]);
}

fn formatFullToolStatus(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    return formatFullToolStatusInterruptible(alloc, text, cols, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `formatFullToolStatus` that counts its work for `checkpoint`: the call
/// itself and the bytes of each row it writes, so a pending key stops a long
/// row in Ctrl+O (R2.1).
fn formatFullToolStatusInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    try build_checkpoint.tick(checkpoint);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or text.len == 0) return out.toOwnedSlice(alloc);

    var start: usize = 0;
    // Where the row above ended: the bytes from there to `start`, which no
    // row writes, still set the state the next row takes back.
    var row_end: usize = 0;
    // The link the terminal holds at the end of the row written last: the
    // one that row took back, then the ones its own bytes open or close.
    var held: ?[]const u8 = null;
    var continuation = false;
    while (start < text.len) {
        const indent: usize = if (continuation and cols >= 6) 2 else 0;
        const line = scanToolStatusLine(text, start, @as(usize, cols) - indent);
        if (continuation) {
            const link = try appendToolStatusRowBreak(alloc, &out, text[0..row_end], text[0..start], held != null, indent);
            held = null;
            if (link) |opener| {
                if (link_rows.rowTakesLinkBack(opener, text[start..link_rows.rowFirstCell(text, start, line.end)], try toolStatusRowDraws(text, start, line, checkpoint))) {
                    try out.appendSlice(alloc, opener);
                    held = opener;
                }
            }
        }
        const row = try appendToolStatusRowText(alloc, &out, text, start, line, &held, checkpoint);
        try build_checkpoint.consume(checkpoint, row.next - start);
        row_end = row.state_end;
        start = row.next;
        continuation = true;

        if (line.hard_break and start == text.len) try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// Where a row that `appendToolStatusRowText` wrote hands over: the escapes
/// it wrote are those of the text up to `state_end`, and the next row starts
/// at `next`.
const ToolStatusRowEnd = struct { state_end: usize, next: usize };

/// Writes the row that `line` scanned from `start`. A character the row has
/// no room for draws as `?`, so the row stands for it, in its style and link,
/// and is never blank, and the style and link ends that go out with it end
/// the row, so they hold also when the character ends the text; a row that
/// takes nothing draws its first character as `?` and goes past it. The two
/// forms that keep all of a tool row's text, the expanded row and the full
/// transcript's, write their rows through it. `held` is the link the
/// terminal holds at the row's start, and at the row's end on return; a
/// close while it holds none is left out, and so is an opener after the
/// row's last cell (`link_rows.appendRowText`).
fn appendToolStatusRowText(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, start: usize, line: ToolStatusLine, held: *?[]const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !ToolStatusRowEnd {
    if (line.omitted_rune) {
        // The `?` is the row's last cell, in the link of the character it
        // stands for, so an opener right before that character stays.
        try build_checkpoint.consume(checkpoint, line.end - start);
        try link_rows.appendWithoutLoneLinkCloses(alloc, out, text[start..line.end], held);
        try out.append(alloc, '?');
        try appendLeftOutEnds(alloc, out, text[line.end..line.next], held.*);
        link_rows.updateLink(text[line.end..line.next], held);
        return .{ .state_end = line.next, .next = line.next };
    }
    try appendRowTextCounted(alloc, out, text[start..line.end], held, checkpoint);
    if (line.next > start) return .{ .state_end = @max(line.end, start), .next = line.next };
    if (line.end > start) return .{ .state_end = line.end, .next = line.end };
    try out.append(alloc, '?');
    return .{ .state_end = start, .next = start + display_width.displayUnitAt(text, start).byte_len };
}

/// Whether the row that `appendToolStatusRowText` writes for `line` draws a
/// cell: text of its own, or the `?` that stands for a character. The bytes
/// it reads count as work for `checkpoint`.
fn toolStatusRowDraws(text: []const u8, start: usize, line: ToolStatusLine, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    if (line.omitted_rune) return true;
    if (line.next <= start and line.end <= start) return true;
    return try table_layout.countedVisibleWidth(text[start..line.end], checkpoint) > 0;
}

/// Writes the escapes among `taken`, the bytes that a row took out with the
/// character it left out (`omittedUnitRowEnd`): the style and link ends
/// right after it, a link close only while the terminal holds a link,
/// `held`. Its marks and the line break after them are not written.
fn appendLeftOutEnds(alloc: Allocator, out: *std.ArrayList(u8), taken: []const u8, held: ?[]const u8) !void {
    var link = held;
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, taken, index, 0x1b)) |escape| {
        const end = display_width.ansiSequenceEnd(taken, escape);
        index = end;
        const sequence = taken[escape..end];
        if (!sequenceEndsStyles(sequence)) continue;
        if (link_rows.isLinkClose(sequence)) {
            if (link == null) continue;
            link = null;
        }
        try out.appendSlice(alloc, sequence);
    }
}

/// Word-wraps one expanded tool row for the full transcript without dropping
/// any of its text. Each continuation row starts with `continuation_prefix`
/// in the default style and outside any link, then reopens the attributes,
/// the foreground color, and the link active at the wrap point; the row
/// before closes that link at its end. The reopen comes from tracked state,
/// so output stays linear in the row length; styles the shared SGR state
/// does not track, such as backgrounds, are not reopened. A prefix that
/// leaves no room for content is omitted, and a wide character that cannot
/// fit leaves a `?` marker. The caller owns the result.
fn wrapFullToolStatus(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    continuation_prefix: []const u8,
) ![]u8 {
    return wrapFullToolStatusInterruptible(alloc, text, cols, continuation_prefix, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `wrapFullToolStatus` that counts its work for `checkpoint`: the call
/// itself, so that many empty lines count, and the bytes of each row it
/// writes, so a pending key stops a long row (R2.1).
pub fn wrapFullToolStatusInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    continuation_prefix: []const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    try build_checkpoint.tick(checkpoint);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or text.len == 0) return out.toOwnedSlice(alloc);

    const prefix_width = display_width.visibleWidthIgnoringAnsi(continuation_prefix);
    const prefix = if (prefix_width < cols) continuation_prefix else "";
    var style: assistant_pacer.SgrState = .{};
    var styled = false;
    var link: ?[]const u8 = null;
    // The link the terminal holds at the end of the row written last.
    var held: ?[]const u8 = null;
    var start: usize = 0;
    var continuation = false;
    while (start < text.len) {
        const indent: usize = if (continuation and prefix.len > 0) prefix_width else 0;
        const line = scanToolStatusLine(text, start, @as(usize, cols) - indent);
        held = if (continuation) held: {
            if (held != null) try out.appendSlice(alloc, notice_osc8_close);
            try out.append(alloc, '\n');
            if (styled) try out.appendSlice(alloc, "\x1b[0m");
            try out.appendSlice(alloc, prefix);
            if (style.isActive()) {
                var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
                try out.appendSlice(alloc, reopen[0..style.writeOpens(reopen[0..])]);
            }
            const opener = link orelse break :held null;
            if (!link_rows.rowTakesLinkBack(opener, text[start..link_rows.rowFirstCell(text, start, line.end)], try toolStatusRowDraws(text, start, line, checkpoint))) break :held null;
            try out.appendSlice(alloc, opener);
            break :held opener;
        } else null;
        // What the row took back and its own bytes decide what it closes;
        // the bytes the break skips, its spaces and the openers before them,
        // still set what the next row takes back.
        const row = try appendToolStatusRowText(alloc, &out, text, start, line, &held, checkpoint);
        try build_checkpoint.consume(checkpoint, row.next - start);
        if (trackToolStatusStyle(&style, text[start..row.next])) styled = true;
        link_rows.updateLink(text[start..row.next], &link);
        start = row.next;
        continuation = true;

        if (line.hard_break and start == text.len) try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// Folds every SGR sequence in `text` into `style`. Returns whether any was
/// present.
fn trackToolStatusStyle(style: *assistant_pacer.SgrState, text: []const u8) bool {
    var styled = false;
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, 0x1b)) |escape| {
        const end = display_width.ansiSequenceEnd(text, escape);
        const sequence = text[escape..end];
        if (isCompleteSgr(sequence)) {
            styled = true;
            style.apply(sequence);
        }
        index = @max(end, escape + 1);
    }
    return styled;
}

/// Renders a table in the first layout that keeps every word whole within
/// `cols`: a boxed grid, then a borderless grid, then cards
/// (`table_layout.choose`). Caller owns the result.
pub fn renderTableForTranscript(
    alloc: Allocator,
    table: assistant_presentation.TablePayload,
    cols: u16,
) ![]u8 {
    return renderTableForTranscriptInterruptible(alloc, table, cols, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `renderTableForTranscript` that counts its work for `checkpoint`: in each
/// pass over the rows, each row, cell, and column as the pass reaches it, and
/// the bytes it reads there, so a pending key stops a large table, one huge
/// cell, or a wide row of empty cells (R2.1).
fn renderTableForTranscriptInterruptible(
    alloc: Allocator,
    table: assistant_presentation.TablePayload,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(alloc);
    if (table.column_count == 0 or table.rows.len == 0) return rendered.toOwnedSlice(alloc);
    if (!ansi.TableBudget.withinCaps(table.rows.len, table.column_count)) {
        try build_checkpoint.consume(checkpoint, table.column_count);
        try renderTablePlain(alloc, table, cols, &rendered, checkpoint);
        return rendered.toOwnedSlice(alloc);
    }
    var budget = ansi.TableBudget.forTable(table.source_bytes, table.rows);
    renderTableLayout(alloc, table, cols, &rendered, checkpoint, &budget) catch |err| switch (err) {
        error.TableBudgetExceeded => {
            rendered.clearRetainingCapacity();
            try renderTablePlain(alloc, table, cols, &rendered, checkpoint);
        },
        else => |other| return other,
    };
    return rendered.toOwnedSlice(alloc);
}

fn renderTableLayout(alloc: Allocator, table: assistant_presentation.TablePayload, cols: u16, rendered: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: *ansi.TableBudget) !void {
    var drawn_cells: std.heap.ArenaAllocator = .init(alloc);
    defer drawn_cells.deinit();
    const drawn = try drawnTable(drawn_cells.allocator(), table, checkpoint);
    if (cols <= 2) return renderUnboxedTable(alloc, drawn, cols, rendered, checkpoint, budget);
    const columns = try alloc.alloc(table_layout.Column, drawn.column_count);
    defer alloc.free(columns);
    const widths = try alloc.alloc(usize, drawn.column_count);
    defer alloc.free(widths);
    try measureTableColumns(drawn, columns, checkpoint);
    switch (table_layout.choose(columns, cols, widths)) {
        .boxed => try renderBoxedGrid(alloc, drawn, widths, rendered, checkpoint, budget),
        .borderless => try renderBorderlessGrid(alloc, drawn, widths, rendered, checkpoint, budget),
        .cards => try renderCards(alloc, drawn, cols, rendered, checkpoint, budget),
    }
}

fn renderTablePlain(alloc: Allocator, table: assistant_presentation.TablePayload, cols: u16, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);
    for (table.rows) |row| {
        try build_checkpoint.tick(checkpoint);
        row_buf.clearRetainingCapacity();
        for (row.cells, 0..) |cell, col| {
            try build_checkpoint.tick(checkpoint);
            try row_buf.appendSlice(alloc, if (col == 0) "| " else " | ");
            try appendPlainTableCell(alloc, &row_buf, cell, checkpoint);
        }
        if (row.cells.len > 0) try row_buf.appendSlice(alloc, " |");
        const res = if (cols <= 2) appendCutLine(alloc, out, row_buf.items, cols, checkpoint, null) else appendWrappedLines(alloc, out, row_buf.items, cols, 0, false, &lines, checkpoint, null);
        // With no budget it never exceeds one.
        res catch |err| if (err == error.TableBudgetExceeded) unreachable else return err;
    }
}

fn appendPlainTableCell(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    var i: usize = 0;
    while (i < cell.len) {
        if (cell[i] == 0x1b) {
            const end = @max(display_width.ansiSequenceEnd(cell, i), i + 1);
            try build_checkpoint.consume(checkpoint, end - i);
            i = end;
            continue;
        }
        if (cell[i] == line_break) {
            try build_checkpoint.tick(checkpoint);
            try out.appendSlice(alloc, "<br>");
            i += 1;
            continue;
        }
        const start = i;
        while (i < cell.len and cell[i] != 0x1b and cell[i] != line_break) : (i += 1) {
            if (drawnPieceEndsBefore(cell, start, i)) break;
        }
        try appendDrawnText(alloc, out, cell[start..i], checkpoint);
    }
}

/// `table` with each cell as the table draws it (`appendDrawnCell`), so
/// every layout measures the cells it draws. The copy lives in `arena`.
fn drawnTable(arena: Allocator, table: assistant_presentation.TablePayload, checkpoint: ?*build_checkpoint.BuildCheckpoint) !assistant_presentation.TablePayload {
    const rows = try arena.alloc(assistant_presentation.TableRow, table.rows.len);
    for (rows, table.rows) |*row, source| {
        try build_checkpoint.tick(checkpoint);
        const cells = try arena.alloc([]u8, source.cells.len);
        for (cells, source.cells) |*cell, text| {
            try build_checkpoint.tick(checkpoint);
            var drawn: std.ArrayList(u8) = .empty;
            try appendDrawnCell(arena, &drawn, text, checkpoint);
            cell.* = drawn.items;
        }
        row.* = .{ .cells = cells };
    }
    return .{ .rows = rows, .alignments = table.alignments, .column_count = table.column_count, .source_bytes = table.source_bytes };
}

/// Appends `cell` as the table draws it. The layout gives a control no cell,
/// but a tab or a carriage return moves the terminal's cursor, so the rest of
/// the row would not stand where the layout put it. A tab draws as a space,
/// and every other control, and an escape that is not a style or a link, as
/// the escape the markdown parser writes for a model's control (R4.6). A line
/// break stays: it is the cell's own (`table_cell_line_break`), and the
/// layouts start a new line of the cell there. So a cell draws the same
/// whatever built it. A long run of text goes out a piece at a time, each
/// piece counted as work for `checkpoint`, and each tab and line break
/// counts too, so a pending key stops a huge cell (R2.1).
fn appendDrawnCell(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    var escape_ends: EscapeEnds = .{};
    var start: usize = 0;
    var index: usize = 0;
    while (index < cell.len) {
        const kept_escape_end = if (cell[index] == 0x1b) styleEscapeEnd(cell, index, escape_ends.at(cell, index)) else null;
        if (cell[index] != '\t' and cell[index] != line_break and kept_escape_end == null) {
            if (drawnPieceEndsBefore(cell, start, index)) {
                try appendDrawnText(alloc, out, cell[start..index], checkpoint);
                start = index;
            }
            index += 1;
            continue;
        }
        try appendDrawnText(alloc, out, cell[start..index], checkpoint);
        if (kept_escape_end) |end| {
            try build_checkpoint.consume(checkpoint, end - index);
            try out.appendSlice(alloc, cell[index..end]);
            index = end;
        } else {
            try build_checkpoint.tick(checkpoint);
            try out.append(alloc, if (cell[index] == line_break) line_break else ' ');
            index += 1;
        }
        start = index;
    }
    try appendDrawnText(alloc, out, cell[start..], checkpoint);
}

/// How many bytes of a cell's text `appendDrawnCell` writes at least between
/// two counts of its work: one checkpoint quota.
const drawn_cell_piece_bytes: usize = build_checkpoint.work_quota;

/// The most UTF-8 continuation bytes one character holds.
const utf8_max_continuation_bytes: usize = 3;

/// Whether a piece of `appendDrawnCell`'s text that starts at `start` ends
/// before `cell[index]`: it holds `drawn_cell_piece_bytes`, and no character
/// that started in it goes on at `index`, so the terminal-safe text of the
/// pieces is the text of the whole.
fn drawnPieceEndsBefore(cell: []const u8, start: usize, index: usize) bool {
    const continues_character = cell[index] & 0xc0 == 0x80;
    const piece_bytes = drawn_cell_piece_bytes + if (continues_character) utf8_max_continuation_bytes else 0;
    return index - start >= piece_bytes;
}

fn appendDrawnText(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    try build_checkpoint.consume(checkpoint, text.len);
    try out.print(alloc, "{f}", .{text_utils.terminalSafeTextLine(text)});
}

/// Where each escape in one text ends (`display_width.ansiSequenceEnd`),
/// with no byte read twice to find an OSC's end. An OSC ends at the first BEL
/// or ST after its `ESC ]`, or at the end of the text, so every OSC that
/// starts before the end of the last one read ends there too (R2.1).
const EscapeEnds = struct {
    osc_end: usize = 0,

    fn at(self: *EscapeEnds, text: []const u8, index: usize) usize {
        const osc = index + 1 < text.len and text[index + 1] == ']';
        if (osc and index < self.osc_end) return self.osc_end;
        const end = display_width.ansiSequenceEnd(text, index);
        if (builtin.is_test) test_escape_read_bytes += end - index;
        if (osc) self.osc_end = end;
        return end;
    }
};

/// Where the style or link that starts at `index` and ends at `end`
/// (`display_width.ansiSequenceEnd`) ends. A style is an SGR
/// whose bytes between `ESC [` and `m` are parameter or intermediate bytes.
/// A link is an OSC 8 that ends at its first BEL or `ESC \`, with text before
/// it that the markdown parser takes for a link's address
/// (`text_utils.isLinkAddressText`): UTF-8 such as `Zürich`, but no control
/// and no character that draws nothing or turns text around. So a BEL is
/// only ever a link's own terminator, no control inside an escape reaches the
/// terminal, and a table keeps only a link that prose would make. Null for
/// any other escape, which then draws as text.
fn styleEscapeEnd(text: []const u8, index: usize, end: usize) ?usize {
    const sequence = text[index..end];
    if (isCompleteSgr(sequence)) {
        for (sequence[2 .. sequence.len - 1]) |byte| if (byte < 0x20 or byte > 0x3f) return null;
        return end;
    }
    if (link_rows.linkSequence(sequence) == null) return null;
    const terminator: usize = if (sequence[sequence.len - 1] == 0x07) 1 else 2;
    if (!text_utils.isLinkAddressText(sequence[2 .. sequence.len - terminator])) return null;
    return end;
}

test "a table cell keeps an OSC 8 only when it opens or closes a link" {
    const no_link = "\x1b]8;https://example.com\x1b\\";
    try std.testing.expectEqual(@as(?usize, null), styleEscapeEnd(no_link, 0, no_link.len));
    for ([_][]const u8{ "\x1b]8;id=1;https://example.com\x07", "\x1b]8;;\x1b\\" }) |sequence| {
        try std.testing.expectEqual(@as(?usize, sequence.len), styleEscapeEnd(sequence, 0, sequence.len));
    }
}

test "a table cell reads its escapes in linear time" {
    const patterns = [_]struct { name: []const u8, opener: []const u8, tail: []const u8 }{
        .{ .name = "unended OSC 8", .opener = link_rows.osc8_prefix ++ ";x", .tail = "" },
        .{ .name = "OSCs inside one", .opener = "\x1b]x", .tail = "\x07" },
        .{ .name = "OSCs inside one with ST", .opener = "\x1b]8;x", .tail = "\x1b\\" },
        .{ .name = "unended CSI", .opener = "\x1b[1", .tail = "" },
    };
    for (patterns) |pattern| {
        var read: [2]usize = undefined;
        for ([_]usize{ 2048, 4096 }, 0..) |openers, index| {
            var cell: std.ArrayList(u8) = .empty;
            defer cell.deinit(std.testing.allocator);
            for (0..openers) |_| try cell.appendSlice(std.testing.allocator, pattern.opener);
            try cell.appendSlice(std.testing.allocator, pattern.tail);
            var drawn: std.ArrayList(u8) = .empty;
            defer drawn.deinit(std.testing.allocator);
            const before = test_escape_read_bytes;
            try appendDrawnCell(std.testing.allocator, &drawn, cell.items, null);
            read[index] = test_escape_read_bytes - before;
            try std.testing.expect(std.mem.findScalar(u8, drawn.items, 0x1b) == null);
        }
        errdefer std.debug.print("{s}: {d} bytes read for 2048 escapes, {d} for 4096\n", .{ pattern.name, read[0], read[1] });
        try std.testing.expect(read[1] <= 2 * read[0] + 64);
    }
}

/// How many bytes `appendDrawnCell` read to find where each escape ends.
threadlocal var test_escape_read_bytes: usize = 0;

// A drawn cell goes out in pieces, and a piece can end inside a character, or inside a run of bytes that
// start no character.
test "a table cell drawn in pieces is the same as drawn whole" {
    const alloc = std.testing.allocator;
    const piece = drawn_cell_piece_bytes;
    const cell = try std.mem.concat(alloc, u8, &.{
        text_utils.repeat("a", piece - 1), "\u{65e5}",
        text_utils.repeat("b", piece - 2), "\u{1f680}",
        text_utils.repeat("c", piece - 1), "\xf0\x9f\x9a\x80\x80\x80\x80\x80",
        text_utils.repeat("d", piece),     "\x80\x80\x80\x80\x80\x80\x07e",
    });
    defer alloc.free(cell);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(alloc);
    try whole.print(alloc, "{f}", .{text_utils.terminalSafeTextLine(cell)});
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(alloc);
    try appendDrawnCell(alloc, &pieces, cell, null);
    try std.testing.expectEqualStrings(whole.items, pieces.items);
}

const line_break = assistant_presentation.table_cell_line_break;

/// `text_utils.min_secret_cell_piece_bytes` is checked against it.
pub const table_min_column_width = table_layout.min_column_cells;

fn measureTableColumns(table: assistant_presentation.TablePayload, columns: []table_layout.Column, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    @memset(columns, .{});
    for (table.rows, 0..) |row, row_index| {
        try build_checkpoint.tick(checkpoint);
        for (row.cells, 0..) |cell, col| {
            if (col >= columns.len) break;
            try columns[col].addCell(cell, row_index > 0, checkpoint);
        }
    }
}

fn renderCodeBlockForTranscript(
    alloc: Allocator,
    block: assistant_presentation.CodeBlockPayload,
    cols: u16,
) ![]u8 {
    return renderCodeBlockForTranscriptWithTheme(alloc, block, cols, .dark, null);
}

/// `checkpoint` counts the bytes of the code's rows as work, so a long code
/// line still polls for input (R2.1).
fn renderCodeBlockForTranscriptWithTheme(
    alloc: Allocator,
    block: assistant_presentation.CodeBlockPayload,
    cols: u16,
    theme: CodeHighlightTheme,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(alloc);
    if (cols == 0) return rendered.toOwnedSlice(alloc);

    const profile = if (block.language.len > 0)
        code_highlight_languages.resolve(block.language)
    else
        code_highlight_languages.infer(alloc, block.code);
    const language = if (block.language.len > 0)
        block.language
    else if (profile) |inferred|
        inferred.label()
    else
        "";
    const styled_code = if (profile) |resolved|
        if (resolved.diff_lines)
            try code_highlight.highlightDiff(alloc, block.code, theme, ui_render.diff_added_marker_style, ui_render.diff_removed_marker_style)
        else
            try code_highlight.highlight(alloc, block.code, resolved, theme, null)
    else
        null;
    defer if (styled_code) |code| alloc.free(code);
    const code = styled_code orelse block.code;

    const max_code_width = maxCodeLineWidth(block.code);
    if (cols <= 5) {
        try renderUnboxedCode(alloc, code, cols, &rendered, checkpoint);
        return rendered.toOwnedSlice(alloc);
    }

    const panel_width = codePanelWidth(max_code_width, language, cols);
    if (language.len > 0) {
        try appendCodePanelHeader(alloc, &rendered, panel_width, language);
    } else {
        try appendCodePanelRule(alloc, &rendered, panel_width);
    }

    var start: usize = 0;
    var emitted_line = false;
    while (start < code.len) {
        const end = std.mem.findScalarPos(u8, code, start, '\n') orelse code.len;
        try appendCodePanelLine(alloc, &rendered, code[start..end], panel_width, checkpoint);
        emitted_line = true;
        if (end == code.len) break;
        start = end + 1;
    }
    if (!emitted_line) try appendCodePanelLine(alloc, &rendered, "", panel_width, checkpoint);
    try appendCodePanelRule(alloc, &rendered, panel_width);
    return rendered.toOwnedSlice(alloc);
}

const CodeStyle = struct {
    foreground: ?[]const u8 = null,

    fn apply(self: *CodeStyle, text: []const u8) void {
        var index: usize = 0;
        while (index < text.len) {
            if (text[index] == 0x1b) {
                const end = display_width.ansiSequenceEnd(text, index);
                if (end > index) {
                    self.applySequence(text[index..end]);
                    index = end;
                    continue;
                }
            }
            const rune = display_width.decodeNextRune(text, index);
            index += rune.len;
        }
    }

    fn applySequence(self: *CodeStyle, sequence: []const u8) void {
        if (!isCompleteSgr(sequence)) return;
        if (shared_theme.sgrHasParam(sequence, "38")) {
            self.foreground = sequence;
        } else if (std.mem.eql(u8, sequence, "\x1b[39m") or std.mem.eql(u8, sequence, "\x1b[0m")) {
            self.foreground = null;
        }
    }
};

const VisibleUnit = struct {
    start: usize,
    len: usize,
    width: usize,
};

/// The first character of `text` that draws a cell. The bytes of each escape
/// and zero-width character it reads past count as work for `checkpoint`, so
/// a long run of them, which draws nothing, counts as it reads it (R2.1).
fn countedFirstCodeGlyph(text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) error{InputPending}!?VisibleUnit {
    var index: usize = 0;
    while (index < text.len) {
        const step_start = index;
        if (text[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            if (end > index) {
                index = end;
                try build_checkpoint.consume(checkpoint, index - step_start);
                continue;
            }
        }
        const unit = display_width.displayUnitAt(text, index);
        if (unit.cell_width > 0) return .{ .start = index, .len = unit.byte_len, .width = unit.cell_width };
        index += unit.byte_len;
        try build_checkpoint.consume(checkpoint, index - step_start);
    }
    return null;
}

fn maxCodeLineWidth(code: []const u8) usize {
    var max_width: usize = 0;
    var start: usize = 0;
    while (start < code.len) {
        const end = std.mem.findScalarPos(u8, code, start, '\n') orelse code.len;
        max_width = @max(max_width, display_width.visibleWidth(code[start..end]));
        if (end == code.len) break;
        start = end + 1;
    }
    return max_width;
}

fn codePanelWidth(max_code_width: usize, language: []const u8, cols: u16) usize {
    const label_width = if (language.len == 0) 0 else @min(
        display_width.visibleWidth(language),
        @as(usize, cols) - 4,
    );
    return @min(@as(usize, cols), @max(@as(usize, 6), @max(max_code_width, label_width + 4)));
}

fn appendCodePanelHeader(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    panel_width: usize,
    language: []const u8,
) !void {
    const label_limit = panel_width - 4;
    const label_prefix = display_width.prefixByWidth(language, label_limit);
    const label = if (label_prefix.len > 0) label_prefix else "?";
    const label_width = display_width.visibleWidth(label);

    const rule = ansi.mark(shared_theme.current().rule_open, .dim);
    try out.appendSlice(alloc, rule.open);
    try out.appendSlice(alloc, "─ ");
    try out.appendSlice(alloc, label);
    try out.append(alloc, ' ');
    var edge: usize = 0;
    while (edge < panel_width - 3 - label_width) : (edge += 1) try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

fn appendCodePanelRule(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    panel_width: usize,
) !void {
    const rule = ansi.mark(shared_theme.current().rule_open, .dim);
    try out.appendSlice(alloc, rule.open);
    var edge: usize = 0;
    while (edge < panel_width) : (edge += 1) try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

fn appendCodePanelLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    panel_width: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    const indent = leadingCodeIndent(line);
    const indent_width = display_width.visibleWidth(indent);
    var remaining = line;
    var continuation = false;
    var style: CodeStyle = .{};
    if (remaining.len == 0) {
        try out.append(alloc, '\n');
        // Its row is work too.
        try build_checkpoint.consume(checkpoint, 1);
        return;
    }
    while (remaining.len > 0) {
        const continuation_indent = if (continuation and indent_width < panel_width) indent else "";
        const available_width = panel_width - display_width.visibleWidth(continuation_indent);
        var prefix = try display_width.countedPrefixByWidthIgnoringAnsi(remaining, available_width, build_checkpoint.work(checkpoint));
        if (try countedFirstCodeGlyph(prefix, checkpoint) == null) {
            const rune = (try countedFirstCodeGlyph(remaining, checkpoint)) orelse {
                style.apply(remaining);
                // Reading the escapes is work too.
                try build_checkpoint.consume(checkpoint, remaining.len);
                break;
            };
            if (rune.width > available_width) {
                var fallback_style = style;
                fallback_style.apply(remaining[0..rune.start]);
                try appendCodeRow(alloc, out, continuation_indent, fallback_style, "?", fallback_style);
                style = fallback_style;
                // The `?` takes the character's marks with it (`unitOnRow`),
                // and the bytes it drops count as work too.
                const next = display_width.marksRunEnd(remaining, rune.start + rune.len);
                try build_checkpoint.consume(checkpoint, next);
                remaining = remaining[next..];
                continuation = true;
                continue;
            }
            prefix = remaining[0 .. rune.start + rune.len];
        }
        const row_style = style;
        style.apply(prefix);
        try appendCodeRow(alloc, out, continuation_indent, row_style, prefix, style);
        try build_checkpoint.consume(checkpoint, prefix.len);
        remaining = remaining[prefix.len..];
        continuation = true;
    }
}

fn leadingCodeIndent(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) : (index += 1) {}
    return line[0..index];
}

fn appendCodeRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    leading: []const u8,
    before: CodeStyle,
    content: []const u8,
    after: CodeStyle,
) !void {
    try out.appendSlice(alloc, leading);
    if (before.foreground) |foreground| try out.appendSlice(alloc, foreground);
    try out.appendSlice(alloc, content);
    if (after.foreground != null) try out.appendSlice(alloc, "\x1b[0m");
    try out.append(alloc, '\n');
}

fn renderUnboxedCode(
    alloc: Allocator,
    code: []const u8,
    cols: u16,
    out: *std.ArrayList(u8),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    var start: usize = 0;
    while (start < code.len) {
        const end = std.mem.findScalarPos(u8, code, start, '\n') orelse code.len;
        const line = code[start..end];
        const indent = leadingCodeIndent(line);
        const indent_width = display_width.visibleWidth(indent);
        var remaining = line;
        var continuation = false;
        var style: CodeStyle = .{};
        if (remaining.len == 0) {
            try out.append(alloc, '\n');
            // Its row is work too.
            try build_checkpoint.consume(checkpoint, 1);
        } else while (remaining.len > 0) {
            const continuation_indent = if (continuation and indent_width < cols) indent else "";
            const available_width = @as(usize, cols) - display_width.visibleWidth(continuation_indent);
            var prefix = try display_width.countedPrefixByWidthIgnoringAnsi(remaining, available_width, build_checkpoint.work(checkpoint));
            if (try countedFirstCodeGlyph(prefix, checkpoint) == null) {
                const rune = (try countedFirstCodeGlyph(remaining, checkpoint)) orelse {
                    style.apply(remaining);
                    // Reading the escapes is work too.
                    try build_checkpoint.consume(checkpoint, remaining.len);
                    break;
                };
                if (rune.width > available_width) {
                    var fallback_style = style;
                    fallback_style.apply(remaining[0..rune.start]);
                    try out.appendSlice(alloc, continuation_indent);
                    if (fallback_style.foreground) |foreground| try out.appendSlice(alloc, foreground);
                    try out.append(alloc, '?');
                    if (fallback_style.foreground != null) try out.appendSlice(alloc, "\x1b[0m");
                    style = fallback_style;
                    // The `?` takes the character's marks with it (`unitOnRow`),
                    // and the bytes it drops count as work too.
                    const next = display_width.marksRunEnd(remaining, rune.start + rune.len);
                    try build_checkpoint.consume(checkpoint, next);
                    remaining = remaining[next..];
                    try out.append(alloc, '\n');
                    continuation = true;
                    continue;
                }
                prefix = remaining[0 .. rune.start + rune.len];
            }
            const row_style = style;
            style.apply(prefix);
            try out.appendSlice(alloc, continuation_indent);
            if (row_style.foreground) |foreground| try out.appendSlice(alloc, foreground);
            try out.appendSlice(alloc, prefix);
            if (style.foreground != null) try out.appendSlice(alloc, "\x1b[0m");
            try out.append(alloc, '\n');
            try build_checkpoint.consume(checkpoint, prefix.len);
            remaining = remaining[prefix.len..];
            continuation = true;
        }
        if (end == code.len) break;
        start = end + 1;
    }
}

/// A cell of a grid's border or rule.
const grid_rule_cell = "─";

/// Writes a boxed grid's border. Each column's bytes count as work for
/// `checkpoint` as they go, so a pending key stops a wide border (R2.1).
fn appendTableBorder(alloc: Allocator, out: *std.ArrayList(u8), left: []const u8, middle: []const u8, right: []const u8, widths: []const usize, checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    const rule = ansi.mark(shared_theme.current().rule_open, .plain);
    try ansi.TableBudget.consumeRule(budget, widths, 2, grid_rule_cell.len, middle.len, rule.open.len +| left.len +| right.len +| rule.close.len +| 1);
    try out.appendSlice(alloc, rule.open);
    try out.appendSlice(alloc, left);
    for (widths, 0..) |width, index| {
        if (index > 0) try appendCounted(alloc, out, middle, checkpoint);
        for (0..width + 2) |_| try appendCounted(alloc, out, grid_rule_cell, checkpoint);
    }
    try out.appendSlice(alloc, right);
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

fn renderBoxedGrid(alloc: Allocator, table: assistant_presentation.TablePayload, widths: []const usize, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    const cell_lines = try allocCellLines(alloc, widths.len);
    defer freeCellLines(alloc, cell_lines);

    try appendTableBorder(alloc, out, "┌", "┬", "┐", widths, checkpoint, budget);
    for (table.rows, 0..) |row, row_index| {
        const row_height = try wrapTableRow(alloc, row, widths, cell_lines, checkpoint);
        for (0..row_height) |line_index| {
            const rule = ansi.mark(shared_theme.current().rule_open, .plain);
            try ansi.TableBudget.consume(budget, (rule.open.len +| "│".len +| rule.close.len) *| (widths.len +| 1) +| widths.len *| 2 +| 1);
            try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, "│", .plain);
            for (widths, cell_lines, 0..) |width, lines, col| {
                try out.append(alloc, ' ');
                try appendGridCellLine(alloc, out, lines.items, line_index, width, cellAlignment(table, row_index, col), row_index == 0, .padded, checkpoint, budget);
                try out.append(alloc, ' ');
                try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, "│", .plain);
            }
            try out.append(alloc, '\n');
        }
        if (row_index == 0 and table.rows.len > 1) try appendTableBorder(alloc, out, "├", "┼", "┤", widths, checkpoint, budget);
        if (row_index > 0 and row_index + 1 < table.rows.len) try appendTableBorder(alloc, out, "├", "┼", "┤", widths, checkpoint, budget);
    }
    try appendTableBorder(alloc, out, "└", "┴", "┘", widths, checkpoint, budget);
}

/// The space between two borderless columns.
const borderless_gap = text_utils.repeat(" ", table_layout.borderless_gap_cells);

/// A grid without a frame: columns `borderless_gap` apart and a dim rule
/// under the header. Body rows are a blank line apart when any of them wraps,
/// so the lines of one row stay together. Whether one wraps is known only
/// after the last row, so the body is drawn first, each row wrapped once, and
/// the blank lines go in as it is copied out.
fn renderBorderlessGrid(alloc: Allocator, table: assistant_presentation.TablePayload, widths: []const usize, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    const cell_lines = try allocCellLines(alloc, widths.len);
    defer freeCellLines(alloc, cell_lines);

    _ = try appendBorderlessRow(alloc, out, table, 0, widths, cell_lines, checkpoint, budget);
    try appendBorderlessRule(alloc, out, widths, checkpoint, budget);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    // Where each body row ends in `body`.
    const row_ends = try alloc.alloc(usize, table.rows.len - 1);
    defer alloc.free(row_ends);
    var body_wraps = false;
    for (row_ends, 1..) |*row_end, row_index| {
        if (try appendBorderlessRow(alloc, &body, table, row_index, widths, cell_lines, checkpoint, budget) > 1) body_wraps = true;
        row_end.* = body.items.len;
    }
    // `body` was already charged to `budget` as rows were appended above.
    if (!body_wraps) return appendCounted(alloc, out, body.items, checkpoint);
    try ansi.TableBudget.consume(budget, row_ends.len -| 1);
    var row_start: usize = 0;
    for (row_ends, 0..) |row_end, index| {
        if (index > 0) try out.append(alloc, '\n');
        try appendCounted(alloc, out, body.items[row_start..row_end], checkpoint);
        row_start = row_end;
    }
}

/// Copies `bytes` to `out` a quota at a time, each piece counted as work for
/// `checkpoint` before it goes, so a pending key stops a long copy (R2.1).
fn appendCounted(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    var start: usize = 0;
    while (start < bytes.len) {
        const end = @min(bytes.len, start + build_checkpoint.work_quota);
        try build_checkpoint.consume(checkpoint, end - start);
        try out.appendSlice(alloc, bytes[start..end]);
        start = end;
    }
}

/// Writes row `row_index` of a borderless grid and returns its height in lines.
fn appendBorderlessRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    table: assistant_presentation.TablePayload,
    row_index: usize,
    widths: []const usize,
    cell_lines: []std.ArrayList(TableCellLine),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    budget: ?*ansi.TableBudget,
) !usize {
    const row_height = try wrapTableRow(alloc, table.rows[row_index], widths, cell_lines, checkpoint);
    for (0..row_height) |line_index| {
        try ansi.TableBudget.consume(budget, borderless_gap.len *| (widths.len -| 1) +| 1);
        for (widths, cell_lines, 0..) |width, lines, col| {
            if (col > 0) try out.appendSlice(alloc, borderless_gap);
            const padding: CellPadding = if (col + 1 == widths.len) .unpadded_right else .padded;
            try appendGridCellLine(alloc, out, lines.items, line_index, width, cellAlignment(table, row_index, col), row_index == 0, padding, checkpoint, budget);
        }
        try out.append(alloc, '\n');
    }
    return row_height;
}

/// Writes the rule under a borderless grid's header. Each column's bytes
/// count as work for `checkpoint` as they go, so a pending key stops a wide
/// rule (R2.1).
fn appendBorderlessRule(alloc: Allocator, out: *std.ArrayList(u8), widths: []const usize, checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    const rule = ansi.mark(shared_theme.current().rule_open, .dim);
    try ansi.TableBudget.consumeRule(budget, widths, 0, grid_rule_cell.len, borderless_gap.len, rule.open.len +| rule.close.len +| 1);
    try out.appendSlice(alloc, rule.open);
    for (widths, 0..) |width, col| {
        if (col > 0) try appendCounted(alloc, out, borderless_gap, checkpoint);
        for (0..width) |_| try appendCounted(alloc, out, grid_rule_cell, checkpoint);
    }
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

fn allocCellLines(alloc: Allocator, count: usize) ![]std.ArrayList(TableCellLine) {
    const cell_lines = try alloc.alloc(std.ArrayList(TableCellLine), count);
    @memset(cell_lines, .empty);
    return cell_lines;
}

fn freeCellLines(alloc: Allocator, cell_lines: []std.ArrayList(TableCellLine)) void {
    for (cell_lines) |*lines| lines.deinit(alloc);
    alloc.free(cell_lines);
}

/// Wraps each cell of `row` into `cell_lines` and returns the row's height.
fn wrapTableRow(
    alloc: Allocator,
    row: assistant_presentation.TableRow,
    widths: []const usize,
    cell_lines: []std.ArrayList(TableCellLine),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !usize {
    var row_height: usize = 1;
    for (widths, cell_lines, 0..) |width, *lines, col| {
        try wrapTableCell(alloc, cellAt(row, col), width, lines, checkpoint);
        row_height = @max(row_height, lines.items.len);
    }
    return row_height;
}

fn cellAt(row: assistant_presentation.TableRow, col: usize) []const u8 {
    return if (col < row.cells.len) row.cells[col] else "";
}

/// Header cells sit at the left; body cells follow their column.
fn cellAlignment(table: assistant_presentation.TablePayload, row_index: usize, col: usize) assistant_presentation.TableColumnAlign {
    return if (row_index == 0 or col >= table.alignments.len) .left else table.alignments[col];
}

const CellPadding = enum {
    padded,
    /// The last column of a borderless grid ends with its text.
    unpadded_right,
};

/// Writes line `line_index` of a wrapped cell, padded to `width`; a cell with
/// fewer lines writes blank space. Its text and padding count as work for
/// `checkpoint`.
fn appendGridCellLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    lines: []const TableCellLine,
    line_index: usize,
    width: usize,
    alignment: assistant_presentation.TableColumnAlign,
    header: bool,
    padding: CellPadding,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    budget: ?*ansi.TableBudget,
) !void {
    const text_bytes = if (line_index < lines.len) lines[line_index].text.len else 0;
    // An empty column of no width counts too, so a row of many draws them
    // a quota at a time.
    try build_checkpoint.consume(checkpoint, @max(width + text_bytes, 1));
    if (line_index >= lines.len) {
        if (padding == .padded) try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', width);
        return;
    }
    const line = lines[line_index];
    const pad = width -| line.width;
    const left_pad = switch (alignment) {
        .left => 0,
        .right => pad,
        .center => pad / 2,
    };
    try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', left_pad);
    try appendTableCellLine(alloc, out, line, header, checkpoint, budget);
    if (padding == .padded) try ansi.TableBudget.writeNTimes(budget, alloc, out, ' ', pad - left_pad);
}

/// One physical line of a wrapped cell. `text` borrows the cell bytes; the
/// style fields let the line be drawn on its own between borders.
const TableCellLine = struct {
    text: []const u8,
    width: usize,
    /// Styles and link still open from earlier lines of the cell.
    style: assistant_pacer.SgrState = .{},
    hyperlink: ?[]const u8 = null,
    /// Whether the line must reset styles before its padding.
    close_style: bool = false,
};

/// Splits a rendered cell into lines no wider than `width`: a new line at
/// each of the cell's line breaks, then breaking at spaces where possible,
/// then after a path mark, and inside a word only when no mark fits. Callers
/// choose widths no narrower than the cell's widest display unit. Each of the
/// cell's lines, and the bytes each wrapped line takes, count as work for
/// `checkpoint`, so a pending key stops a huge cell (R2.1).
fn wrapTableCell(
    alloc: Allocator,
    cell: []const u8,
    width: usize,
    lines: *std.ArrayList(TableCellLine),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    lines.clearRetainingCapacity();
    var style: assistant_pacer.SgrState = .{};
    var hyperlink: ?[]const u8 = null;
    var cell_lines = std.mem.splitScalar(u8, cell, line_break);
    while (cell_lines.next()) |cell_line| {
        // A line counts also when it is empty, so a cell of many line breaks
        // counts each of them.
        try build_checkpoint.tick(checkpoint);
        const first = lines.items.len;
        const rest = try wrapTableCellLine(alloc, cell_line, width, lines, &style, &hyperlink, checkpoint);
        if (lines.items.len == first) {
            try lines.append(alloc, .{ .text = "", .width = 0, .style = style, .hyperlink = hyperlink, .close_style = style.isActive() });
        }
        // Styles the line closes or opens after its last character carry to the next line.
        _ = try trackTableCellEscapes(rest, &style, &hyperlink, checkpoint);
    }
}

/// Wraps one line of a cell into `lines`, carrying the styles and link open
/// from earlier lines in `style` and `hyperlink`. Returns what is left after
/// the last character: only escapes.
fn wrapTableCellLine(
    alloc: Allocator,
    cell: []const u8,
    width: usize,
    lines: *std.ArrayList(TableCellLine),
    style: *assistant_pacer.SgrState,
    hyperlink: *?[]const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]const u8 {
    var remaining = cell;
    // Each step's cut reads up to `width` cells of the text, also for a short
    // line, so a step counts that width and the bytes it took off
    // `remaining` as work.
    var remaining_len_counted = cell.len;
    while (try countedFirstCodeGlyph(remaining, checkpoint)) |glyph| : ({
        try build_checkpoint.consume(checkpoint, width + remaining_len_counted - remaining.len);
        remaining_len_counted = remaining.len;
    }) {
        var text = try tableCellCut(remaining, width, checkpoint);
        if (!try hasTableCellText(text, checkpoint)) {
            // A leading space is a break like any other, not a line of its own.
            // Skipping from the space itself always consumes input, even when
            // zero-width units precede it.
            if (remaining[glyph.start] == ' ') {
                _ = try trackTableCellEscapes(remaining[0..glyph.start], style, hyperlink, checkpoint);
                const next = skipTableCellBreak(remaining[glyph.start..], style, hyperlink);
                std.debug.assert(next.len < remaining.len);
                remaining = next;
                continue;
            }
            text = remaining[0 .. glyph.start + glyph.len];
        }
        std.debug.assert(text.len > 0);
        var line: TableCellLine = .{
            .text = text,
            .width = try table_layout.countedVisibleWidth(text, checkpoint),
            .style = style.*,
            .hyperlink = hyperlink.*,
        };
        const styled = try trackTableCellEscapes(text, style, hyperlink, checkpoint);
        line.close_style = styled or style.isActive();
        try lines.append(alloc, line);
        remaining = skipTableCellBreak(remaining[text.len..], style, hyperlink);
    }
    return remaining;
}

/// Whether `text` draws a cell other than a space. The bytes it reads count as
/// work for `checkpoint`.
fn hasTableCellText(text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    var index: usize = 0;
    while (try countedFirstCodeGlyph(text[index..], checkpoint)) |glyph| {
        if (text[index + glyph.start] != ' ') return true;
        index += glyph.start + glyph.len;
    }
    return false;
}

/// Cuts at the last space that fits, or at the width itself when the text
/// continues with a space there, without the spaces before the cut. A word
/// wider than the line breaks after its last path mark that fits
/// (`tableTokenCut`). The bytes it reads count as work for `checkpoint`, so a
/// long run of zero-width characters, which take no width, still polls (R2.1).
fn tableCellCut(text: []const u8, width: usize, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]const u8 {
    const work = build_checkpoint.work(checkpoint);
    const prefix = try display_width.countedPrefixByWidthIgnoringAnsi(text, width, work);
    if (prefix.len == text.len) return prefix;
    const at_space = try display_width.countedWrapCutIgnoringAnsi(text, width, work);
    if (text[prefix.len] == ' ' or at_space.len < prefix.len) return at_space;
    return tableTokenCut(text, prefix, checkpoint);
}

/// Cuts `prefix`, the part of a word that fits, after its last path mark, or
/// inside the word when it has none. When that cut would leave only closing
/// punctuation for the next line, it cuts before the word's last other unit
/// instead, at a mark when one comes before it, so the punctuation goes with it.
/// The bytes it reads count as work for `checkpoint`.
fn tableTokenCut(text: []const u8, prefix: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]const u8 {
    var after_mark: ?usize = null;
    // The last unit that is not closing punctuation and comes after another
    // such unit, so a cut before it keeps a letter on this line, and the last
    // mark cut at or before it.
    var word_end_start: ?usize = null;
    var mark_before_word_end: ?usize = null;
    var seen_word_unit = false;
    var unit_count: usize = 0;
    var index: usize = 0;
    while (index < prefix.len) {
        if (prefix[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(prefix, index);
            if (end > index) {
                try build_checkpoint.consume(checkpoint, end - index);
                index = end;
                continue;
            }
        }
        const unit = display_width.displayUnitAt(prefix, index);
        try build_checkpoint.consume(checkpoint, unit.byte_len);
        const ascii = unit.byte_len == 1;
        if (unit.cell_width > 0) {
            unit_count += 1;
            const closing = ascii and std.mem.findScalar(u8, table_layout.closing_punctuation, prefix[index]) != null;
            if (!closing) {
                if (seen_word_unit) {
                    word_end_start = index;
                    mark_before_word_end = after_mark;
                }
                seen_word_unit = true;
            }
        }
        const is_mark = ascii and std.mem.findScalar(u8, table_layout.token_break_marks, prefix[index]) != null;
        index += unit.byte_len;
        // A mark that starts the word, as in `/usr` or `-v`, is not a break.
        if (is_mark and unit_count > 1) after_mark = index;
    }
    const cut = after_mark orelse prefix.len;
    if (!try onlyClosingPunctuation(text[cut..], checkpoint)) return text[0..cut];
    if (word_end_start) |start| return text[0 .. mark_before_word_end orelse start];
    return text[0..cut];
}

/// Whether the rest of the word, up to the next space, is only closing
/// punctuation, ignoring escapes. The escapes it reads past count as work for
/// `checkpoint`.
fn onlyClosingPunctuation(rest: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    var seen = false;
    var index: usize = 0;
    while (index < rest.len) {
        if (rest[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(rest, index);
            if (end > index) {
                try build_checkpoint.consume(checkpoint, end - index);
                index = end;
                continue;
            }
        }
        if (rest[index] == ' ' or rest[index] == '\t') break;
        if (std.mem.findScalar(u8, table_layout.closing_punctuation, rest[index]) == null) return false;
        seen = true;
        index += 1;
    }
    return seen;
}

/// Drops the spaces at a break. Escapes among them only update the carried
/// state, which the next line reopens.
fn skipTableCellBreak(text: []const u8, style: *assistant_pacer.SgrState, hyperlink: *?[]const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == ' ' or text[index] == '\t') {
            index += 1;
        } else if (text[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            const sequence = text[index..end];
            style.apply(sequence);
            link_rows.updateLink(sequence, hyperlink);
            index = end;
        } else break;
    }
    return text[index..];
}

/// Returns whether `text` sets SGR state. Lines that do are reset before the
/// border even when the tracker cannot restore the style they set. The bytes
/// up to each escape, and the escape, count as work for `checkpoint`.
fn trackTableCellEscapes(text: []const u8, style: *assistant_pacer.SgrState, hyperlink: ?*?[]const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    var styled = false;
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(text, start);
        try build_checkpoint.consume(checkpoint, end - index);
        const sequence = text[start..end];
        if (isCompleteSgr(sequence)) styled = true;
        style.apply(sequence);
        if (hyperlink) |link| link_rows.updateLink(sequence, link);
        index = end;
    }
    return styled;
}

fn appendTableCellLine(alloc: Allocator, out: *std.ArrayList(u8), line: TableCellLine, header: bool, checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    if (line.style.isActive()) {
        var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
        const len = line.style.writeOpens(reopen[0..]);
        try ansi.TableBudget.writeSlice(budget, alloc, out, reopen[0..len]);
    }
    // The line takes the cell's link back only when its first cell is in it,
    // and leaves out each close that closes nothing and each opener after
    // its last cell (`link_rows`).
    var held: ?[]const u8 = null;
    if (line.hyperlink) |open| {
        const first = try link_rows.countedRowFirstCell(line.text, 0, line.text.len, build_checkpoint.work(checkpoint));
        if (link_rows.rowTakesLinkBack(open, line.text[0..first], first < line.text.len)) {
            try ansi.TableBudget.writeSlice(budget, alloc, out, open);
            held = open;
        }
    }
    if (header) {
        try ansi.TableBudget.consume(budget, ansi.bold_open.len +| line.text.len +| ansi.bold_close.len);
        // Only a header line needs its text whole, to wrap it in bold.
        var kept: std.ArrayList(u8) = .empty;
        defer kept.deinit(alloc);
        const text = if (std.mem.find(u8, line.text, notice_osc8_prefix) == null) line.text else text: {
            try appendRowTextCounted(alloc, &kept, line.text, &held, checkpoint);
            break :text kept.items;
        };
        // The bold header copies the text.
        try build_checkpoint.consume(checkpoint, text.len);
        try assistant_presentation.writeTableHeaderCell(alloc, out, text);
    } else {
        try ansi.TableBudget.consume(budget, line.text.len);
        try appendRowTextCounted(alloc, out, line.text, &held, checkpoint);
    }
    if (line.close_style) try ansi.TableBudget.writeSlice(budget, alloc, out, "\x1b[0m");
    // The padding after the line stays out of the link the line holds.
    if (held != null) try ansi.TableBudget.writeSlice(budget, alloc, out, notice_osc8_close);
}

test "a wrapped table body cell's line with a link takes no buffer of its own" {
    var counting = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = counting.allocator();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, 256);
    const line: TableCellLine = .{ .text = link_rows.test_link_a ++ "ab" ++ link_rows.link_close ++ " cd", .width = 5 };
    const before = counting.allocations;
    try appendTableCellLine(alloc, &out, line, false, null, null);
    try std.testing.expectEqual(before, counting.allocations);
    try std.testing.expectEqualStrings(line.text, out.items);
}

/// Cells a card's value lines sit in from its label.
const card_value_indent = 2;

/// Each body row as fields, rows apart by a dim rule. A field is
/// `Label: value` when that fits on one line; otherwise the label takes its
/// own lines and the value wraps under it, indented.
fn renderCards(alloc: Allocator, table: assistant_presentation.TablePayload, cols: u16, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    const width: usize = cols;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);
    const header = table.rows[0];
    if (table.rows.len == 1) {
        // A table with no body rows still shows its labels.
        for (0..table.column_count) |col| try appendWrappedLines(alloc, out, cellAt(header, col), width, 0, true, &lines, checkpoint, budget);
        return;
    }
    for (table.rows[1..], 0..) |row, row_index| {
        if (row_index > 0) try appendCardRule(alloc, out, width, budget);
        for (0..table.column_count) |col| {
            try appendCardField(alloc, out, cellAt(header, col), cellAt(row, col), width, &lines, checkpoint, budget);
        }
    }
}

fn appendCardField(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    label: []const u8,
    value: []const u8,
    width: usize,
    lines: *std.ArrayList(TableCellLine),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    budget: ?*ansi.TableBudget,
) !void {
    // A field counts also when its label and value are empty, so a row of
    // many draws them a quota at a time.
    try build_checkpoint.tick(checkpoint);
    const label_width = try table_layout.countedVisibleWidth(label, checkpoint);
    const value_width = try table_layout.countedVisibleWidth(value, checkpoint);
    const separator = ": ";
    const one_line_label = std.mem.findScalar(u8, label, line_break) == null;
    if (one_line_label and label_width + separator.len + value_width <= width) inline_field: {
        try wrapTableCell(alloc, value, @max(value_width, 1), lines, checkpoint);
        if (lines.items.len != 1) break :inline_field;
        // The label is one line of its cell, as in the wrapped field below,
        // so it keeps the link-row rule and closes its link before the `:`.
        try ansi.TableBudget.consume(budget, if (value_width > 0) 3 else 2);
        try appendTableCellLine(alloc, out, .{ .text = label, .width = label_width }, true, checkpoint, budget);
        try out.append(alloc, ':');
        if (value_width > 0) {
            try out.append(alloc, ' ');
            try appendTableCellLine(alloc, out, lines.items[0], false, checkpoint, budget);
        }
        try out.append(alloc, '\n');
        return;
    }
    try appendWrappedLines(alloc, out, label, width, 0, true, lines, checkpoint, budget);
    if (value_width == 0) return;
    // A screen too narrow for the indent and a legible value drops the indent.
    const indent: usize = if (width >= card_value_indent + table_layout.min_column_cells) card_value_indent else 0;
    try appendWrappedLines(alloc, out, value, width - indent, indent, false, lines, checkpoint, budget);
}

/// Writes `text` wrapped at `width`, each line after `indent` spaces. Each
/// line it writes counts as work for `checkpoint`.
fn appendWrappedLines(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
    indent: usize,
    header: bool,
    lines: *std.ArrayList(TableCellLine),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    budget: ?*ansi.TableBudget,
) !void {
    try wrapTableCell(alloc, text, width, lines, checkpoint);
    for (lines.items) |line| {
        try build_checkpoint.consume(checkpoint, indent + line.text.len + 1);
        try ansi.TableBudget.consume(budget, indent +| 1);
        try out.appendNTimes(alloc, ' ', indent);
        try appendTableCellLine(alloc, out, line, header, checkpoint, budget);
        try out.append(alloc, '\n');
    }
}

fn appendCardRule(alloc: Allocator, out: *std.ArrayList(u8), width: usize, budget: ?*ansi.TableBudget) !void {
    const rule = ansi.mark(shared_theme.current().rule_open, .dim);
    try ansi.TableBudget.consume(budget, rule.open.len +| width *| "─".len +| rule.close.len +| 1);
    try out.appendSlice(alloc, rule.open);
    for (0..width) |_| try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, rule.close);
    try out.append(alloc, '\n');
}

/// A screen of one or two columns: each field as `Label: value` cut to the
/// width, one line each. Like cards, a table with no body rows shows its labels.
fn renderUnboxedTable(alloc: Allocator, table: assistant_presentation.TablePayload, cols: u16, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    std.debug.assert(cols <= 2);
    const width: usize = cols;
    const header = table.rows[0];
    if (table.rows.len == 1) {
        for (0..table.column_count) |col| try appendCutLine(alloc, out, cellAt(header, col), width, checkpoint, budget);
        return;
    }
    // Pre-cut each header once: `": "` already spans `cols <= 2`, so values never show.
    var precut: std.ArrayList(u8) = .empty;
    defer precut.deinit(alloc);
    const ends = try alloc.alloc(usize, table.column_count);
    defer alloc.free(ends);
    var field: std.ArrayList(u8) = .empty;
    defer field.deinit(alloc);
    for (ends, 0..) |*end, col| {
        field.clearRetainingCapacity();
        const raw = cellAt(header, col);
        const nl = std.mem.findScalar(u8, raw, line_break);
        const first_line = raw[0 .. nl orelse raw.len];
        const cut = try display_width.countedCutPrefixIgnoringAnsi(first_line, width, build_checkpoint.work(checkpoint));
        const fits = nl == null and try countedFirstCodeGlyph(first_line[cut.len..], checkpoint) == null;
        // The label keeps the link-row rule and closes its link before the
        // `:`, as the cards' inline field does (`appendCardField`).
        var held: ?[]const u8 = null;
        try appendRowTextCounted(alloc, &field, if (fits) first_line else cut, &held, checkpoint);
        if (held != null) try field.appendSlice(alloc, notice_osc8_close);
        if (fits) try field.appendSlice(alloc, ": ");
        try appendCutLine(alloc, &precut, field.items, width, checkpoint, null);
        end.* = precut.items.len;
    }
    for (table.rows[1..]) |_| {
        var start: usize = 0;
        for (ends) |end| {
            const line = precut.items[start..end];
            try build_checkpoint.consume(checkpoint, @max(line.len, 1));
            try ansi.TableBudget.writeSlice(budget, alloc, out, line);
            start = end;
        }
    }
}

/// Writes the part of `text` that fits in `width` as one line. The cut can
/// drop the closes of the styles and links that part opens, so the line
/// closes them itself, as a wrapped cell line does (`appendTableCellLine`).
/// The bytes it reads and copies count as work for `checkpoint` (R2.1).
fn appendCutLine(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize, checkpoint: ?*build_checkpoint.BuildCheckpoint, budget: ?*ansi.TableBudget) !void {
    // A line counts also when it is empty, so a table of many empty fields
    // draws them a quota at a time.
    try build_checkpoint.tick(checkpoint);
    // The sequences right before the first character that does not fit are
    // for the text the cut leaves out, so they stay out: an opener there would
    // only open a link or a style for the closes below.
    // A line this narrow shows only the start of a field, so a cell's later lines stay out.
    const first_line = text[0 .. std.mem.findScalar(u8, text, line_break) orelse text.len];
    const prefix = try display_width.countedCutPrefixIgnoringAnsi(first_line, width, build_checkpoint.work(checkpoint));
    var style: assistant_pacer.SgrState = .{};
    const styled = try trackTableCellEscapes(prefix, &style, null, checkpoint);
    // The line leaves out each close that closes nothing and each opener
    // after its last cell, so it closes only a link it holds (`link_rows`).
    try ansi.TableBudget.consume(budget, prefix.len);
    var held: ?[]const u8 = null;
    try appendRowTextCounted(alloc, out, prefix, &held, checkpoint);
    if (styled or style.isActive()) try ansi.TableBudget.writeSlice(budget, alloc, out, "\x1b[0m");
    if (held != null) try ansi.TableBudget.writeSlice(budget, alloc, out, notice_osc8_close);
    try ansi.TableBudget.writeSlice(budget, alloc, out, "\n");
}

const NoticeLine = struct {
    end: usize,
    next: usize,
};

const notice_osc8_prefix = link_rows.osc8_prefix;
const notice_osc8_close = link_rows.link_close;

/// Whether an OSC 8 link is still open at the end of `text`. A cut that adds
/// an omission marker after such text writes `link_close` first, so the
/// marker and what the terminal draws after it stay out of the link.
pub fn linkOpenAfter(text: []const u8) bool {
    return openLinkAfter(text) != null;
}

/// The OSC 8 sequence that opened the link still open after `text`, or null.
pub fn openLinkAfter(text: []const u8) ?[]const u8 {
    var link: ?[]const u8 = null;
    link_rows.updateLink(text, &link);
    return link;
}

pub const link_close = notice_osc8_close;
const notice_link_underline = "\x1b[4m";
const notice_link_underline_off = "\x1b[24m";

/// Copies a notice row's text, underlining what an OSC 8 link in it covers,
/// as fx underlines every link. `held` is the link the row holds before the
/// text, which goes on, and after it on return. As `link_rows.appendRowText`
/// does, it leaves out a close while no link is on and an opener
/// after the row's last cell, which would write an empty link.
/// A style reset in the link's text turns the underline off, so it comes
/// back right after one. `underline` is whether the row has the
/// underline on before the text, from the styles it opened again. `open` is
/// the link open before the text, whether or not the row holds it. A close
/// that the row leaves out, since it holds no link, still ends an underline
/// the link's text turned on, as a close it writes does, but only
/// when it closes that link: a close that closes nothing changes no cell, as
/// `trackNoticeTextStyle` keeps the underline then too. The bytes
/// it reads for the row's last cell, then the bytes it copies, count as work
/// for `checkpoint` (R2.1).
fn appendNoticeText(out: *std.ArrayList(u8), alloc: Allocator, text: []const u8, held: *?[]const u8, open: ?[]const u8, underline: bool, checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
    const cells_end = try countedRowCellsEnd(text, checkpoint);
    try build_checkpoint.consume(checkpoint, text.len);
    if (held.* != null) try out.appendSlice(alloc, notice_link_underline);
    var style: assistant_pacer.SgrState = .{ .underline = underline or held.* != null };
    var link = open;
    var copied: usize = 0;
    var next: usize = 0;
    while (std.mem.findScalarPos(u8, text, next, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(text, start);
        if (end <= start or end > text.len) break;
        next = end;
        if (!std.mem.startsWith(u8, text[start..end], notice_osc8_prefix)) {
            style.apply(text[start..end]);
            if (held.* != null and sgrEndsUnderline(text[start..end])) {
                try out.appendSlice(alloc, text[copied..end]);
                try out.appendSlice(alloc, notice_link_underline);
                copied = end;
                style.underline = true;
            }
            continue;
        }
        const was = held.* != null;
        const link_was_open = link != null;
        link_rows.updateLink(text[start..end], &link);
        const effect = link_rows.linkSequence(text[start..end]);
        const left_out = if (effect) |sequence| switch (sequence) {
            .close => !was,
            .open => start >= cells_end,
        } else false;
        if (left_out) {
            try out.appendSlice(alloc, text[copied..start]);
            if (effect.? == .close and link_was_open and style.underline) {
                try out.appendSlice(alloc, notice_link_underline_off);
                style.underline = false;
            }
            copied = end;
            continue;
        }
        link_rows.updateLink(text[start..end], held);
        if (was and held.* == null) {
            try out.appendSlice(alloc, text[copied..start]);
            try out.appendSlice(alloc, notice_link_underline_off);
            try out.appendSlice(alloc, text[start..end]);
            style.underline = false;
        } else {
            try out.appendSlice(alloc, text[copied..end]);
            if (!was and held.* != null) {
                try out.appendSlice(alloc, notice_link_underline);
                style.underline = true;
            }
        }
        copied = end;
    }
    try out.appendSlice(alloc, text[copied..]);
}

/// Whether `seq`, a whole escape, is an SGR that turns the underline off,
/// such as a reset.
fn sgrEndsUnderline(seq: []const u8) bool {
    var style: assistant_pacer.SgrState = .{ .underline = true };
    style.apply(seq);
    return !style.underline;
}

/// A bare URL up to this wide shows whole in the compact view; a longer one shows its host.
const max_full_url_cells: usize = 40;

/// Host and port of a notice URL as `url_reader` reads them, or the URL
/// itself when it reads none. Userinfo is dropped, so the shown host is the
/// one the link opens.
fn urlHost(url: []const u8) []const u8 {
    return switch (url_reader.read(url)) {
        .url => |parts| parts.host_and_port,
        .unreadable => url,
    };
}

/// URL an OSC 8 opener carries, as the one OSC 8 parser reads it (R1.8).
fn noticeOpenerUrl(opener: []const u8) []const u8 {
    return link_rows.linkAddress(opener) orelse "";
}

/// One OSC 8 link on a bare URL. The compact view shows the URL when it fits
/// `max_full_url_cells` and its host when it does not; the full view always
/// shows the whole URL. A link target is printable ASCII, so its bytes are its cells.
fn appendBareUrlLink(out: *std.ArrayList(u8), alloc: Allocator, url: []const u8, presentation: TranscriptPresentation) !void {
    try out.appendSlice(alloc, "\x1b]8;;");
    try out.appendSlice(alloc, url);
    try out.appendSlice(alloc, "\x1b\\");
    const shows_whole_url = presentation == .full or url.len <= max_full_url_cells;
    try out.appendSlice(alloc, if (shows_whole_url) url else urlHost(url));
    try out.appendSlice(alloc, notice_osc8_close);
}

/// Copies notice text and turns each bare http(s) URL outside an fx link into
/// an OSC 8 link, labeled as appendBareUrlLink describes. In the full view, a
/// link whose label is not its URL gets the URL after it, so the full
/// transcript shows where the link goes. The bytes each step reads count as
/// work for `checkpoint` (R2.1).
fn appendLinkedNoticeText(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    text: []const u8,
    presentation: TranscriptPresentation,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    var link: ?[]const u8 = null;
    var label_start: usize = 0;
    var copied: usize = 0;
    var index: usize = 0;
    var step_start: usize = 0;
    while (index < text.len) : (try build_checkpoint.consume(checkpoint, index - step_start)) {
        step_start = index;
        if (text[index] == 0x1b) {
            const sequence_end = display_width.ansiSequenceEnd(text, index);
            if (sequence_end <= index or sequence_end > text.len) {
                index += 1;
                continue;
            }
            const opener = link;
            link_rows.updateLink(text[index..sequence_end], &link);
            if (opener == null and link != null) label_start = sequence_end;
            if (opener != null and link == null and presentation == .full) {
                const url = noticeOpenerUrl(opener.?);
                if (!std.mem.eql(u8, text[label_start..index], url)) {
                    try out.appendSlice(alloc, text[copied..sequence_end]);
                    try out.appendSlice(alloc, " (");
                    try out.appendSlice(alloc, url);
                    try out.append(alloc, ')');
                    copied = sequence_end;
                }
            }
            index = sequence_end;
            continue;
        }
        if (link == null) {
            if (assistant_presentation.bareUrlEnd(text, index)) |bare_end| {
                // An escaped outside byte shows as `\xNN` text, so it must not join a link.
                const url_end = if (std.mem.findScalar(u8, text[index..bare_end], '\\')) |backslash| index + backslash else bare_end;
                const url = text[index..url_end];
                if (text_utils.isLinkTarget(url)) {
                    try out.appendSlice(alloc, text[copied..index]);
                    try appendBareUrlLink(out, alloc, url, presentation);
                    index = url_end;
                    copied = url_end;
                    continue;
                }
            }
        }
        index += 1;
    }
    try out.appendSlice(alloc, text[copied..]);
}

/// Notice text with each fx OSC 8 link written as "label (url)", for
/// plain-text views. The bytes each step reads count as work for
/// `checkpoint`, so a pending key stops a long notice (R2.1). The
/// caller owns the result.
pub fn noticeLinksAsText(alloc: Allocator, text: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var link: ?[]const u8 = null;
    var label_start: usize = 0;
    var copied: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] != 0x1b) {
            const escape = std.mem.findScalarPos(u8, text, index, 0x1b) orelse text.len;
            try build_checkpoint.consume(checkpoint, escape - index);
            index = escape;
            continue;
        }
        const sequence_end = display_width.ansiSequenceEnd(text, index);
        if (sequence_end <= index or sequence_end > text.len) {
            try build_checkpoint.tick(checkpoint);
            index += 1;
            continue;
        }
        try build_checkpoint.consume(checkpoint, sequence_end - index);
        if (!std.mem.startsWith(u8, text[index..sequence_end], notice_osc8_prefix)) {
            index = sequence_end;
            continue;
        }
        const opener = link;
        link_rows.updateLink(text[index..sequence_end], &link);
        try out.appendSlice(alloc, text[copied..index]);
        copied = sequence_end;
        if (opener == null and link != null) label_start = sequence_end;
        if (opener != null and link == null) {
            const url = noticeOpenerUrl(opener.?);
            if (!std.mem.eql(u8, text[label_start..index], url)) {
                try out.appendSlice(alloc, " (");
                try out.appendSlice(alloc, url);
                try out.append(alloc, ')');
            }
        }
        index = sequence_end;
    }
    try out.appendSlice(alloc, text[copied..]);
    return out.toOwnedSlice(alloc);
}

fn skipNoticeWhitespace(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return index;
}

/// `linked`: the row starts inside an fx link, so its `/` is not a break point.
/// `link_end`: where the links open before it end, as a notice's label ends
/// the links its topic opens, so the text after it breaks at `/`.
fn scanNoticeLine(text: []const u8, start: usize, max_width: usize, linked: bool, link_end: ?usize) NoticeLine {
    std.debug.assert(max_width > 0);
    if (start >= text.len) return .{ .end = start, .next = start };

    var index = start;
    var width: usize = 0;
    var last_wrap_end: ?usize = null;
    var last_wrap_next: usize = start;
    var link: ?[]const u8 = if (linked) "" else null;
    var links_end: ?usize = if (link_end) |at| (if (start < at) at else null) else null;
    // The run of spaces and tabs the scan is in, and the width before it. An
    // escape ends a run, so a space before an escape stays on its line.
    const SpaceRun = struct { start: usize, width: usize };
    var space_run: ?SpaceRun = null;
    // Where the sequences right before the next byte start. When a character
    // after them does not fit, they go with it to the next row, as in
    // `scanToolStatusLine`: a link that opens for that character stays off
    // this row. A sequence that ends what the text before it opened, a link
    // close or an SGR that resets or turns styles off, starts no run, so one
    // right after that text stays with it, and the next row neither opens
    // the link only to close it nor loses the style it starts with. After an
    // opener, an end is part of the opener's run and goes with it. A
    // zero-width mark after them marks the character before them, so it
    // ends the run and keeps them on this row.
    var sequences_start: ?usize = null;
    while (index < text.len) {
        if (links_end) |at| if (index >= at) {
            link = null;
            links_end = null;
        };
        const byte = text[index];
        if (byte == 0x1b) {
            const sequence_end = display_width.ansiSequenceEnd(text, index);
            if (sequence_end <= index) return .{ .end = index, .next = index + 1 };
            const sequence = text[index..sequence_end];
            link_rows.updateLink(sequence, &link);
            space_run = null;
            // An end starts no run, so one right after the text stays with
            // it; after an opener it is part of that opener's run. A close
            // with no link open ends nothing, and stays too.
            if (sequences_start == null) {
                if (!sequenceEndsStyles(sequence)) {
                    sequences_start = index;
                } else if (last_wrap_end == index and last_wrap_next == index) {
                    // An end right after a `/` or `\` break ends the text
                    // before it, so a row that breaks there keeps it.
                    last_wrap_end = sequence_end;
                    last_wrap_next = sequence_end;
                }
            }
            index = sequence_end;
            continue;
        }
        const cut = sequences_start orelse index;
        sequences_start = null;
        // A link that opens right before a line break opens on the next row,
        // as at a space where the row breaks, so the row ends
        // before the escapes there. The next row opens their styles again,
        // as it opens every style its text carries in.
        if (byte == '\n' or byte == '\r') {
            const next = if (byte == '\r' and index + 1 < text.len and text[index + 1] == '\n')
                index + 2
            else
                index + 1;
            return .{ .end = cut, .next = next };
        }
        if (byte == ' ' or byte == '\t') {
            // Openers right before the space go to the next row with the word
            // after it; the caller takes back the link they set.
            const run: SpaceRun = space_run orelse .{ .start = cut, .width = width };
            space_run = run;
            const next = skipNoticeWhitespace(text, index);
            // A line ends at its last word: the spaces before the break stay
            // off it too, unless nothing visible comes before them.
            const end = if (run.width > 0) run.start else index;
            if (width + 1 > max_width) {
                return .{ .end = end, .next = next };
            }
            last_wrap_end = end;
            last_wrap_next = next;
            width += 1;
            index += 1;
            continue;
        }
        space_run = null;

        const unit = display_width.displayUnitAt(text, index);
        const cell_width = unit.cell_width;
        if (width + cell_width > max_width) {
            if (last_wrap_end) |end| {
                if (end > start) return .{ .end = end, .next = last_wrap_next };
            }
            // A row with nothing drawn on it yet takes the character anyway,
            // with the sequences before it, so the scan always moves on and
            // no row is blank, even one that starts with an end, which
            // starts no run. The row is full then, and the scan goes on as
            // after any text that fills it, so the marks on the character,
            // the ends right after it, and a line break stay with it.
            if (width == 0) {
                width = max_width;
                index += unit.byte_len;
                continue;
            }
            return .{ .end = cut, .next = cut };
        }
        width += cell_width;
        index += unit.byte_len;
        if ((byte == '/' or byte == '\\') and link == null) {
            last_wrap_end = index;
            last_wrap_next = index;
        }
    }
    return .{ .end = index, .next = index };
}

/// The color of a notice's label, its glyph and "topic:", from its tone's
/// theme slot: the label slot for neutral and information notices. The glyph
/// draws bold (`notice_glyph_bold`) and the topic without (`notice_label_weight`).
fn noticeGlyphStyle(styles: Styles, tone: types.NoticeTone) []const u8 {
    return switch (tone) {
        .information => styles.notice_information_style,
        .neutral => styles.system_notice_label_style,
        .success => styles.notice_success_style,
        .warning => styles.notice_warning_style,
        .@"error" => styles.notice_error_style,
        .cancelled => styles.notice_cancelled_style,
    };
}

/// Turns bold off after a label's glyph, so a theme slot that is bold, as
/// the label slot is by default, keeps a bold glyph but draws the topic at
/// the normal weight.
const notice_label_weight = "\x1b[22m";
const notice_glyph_bold = "\x1b[1m";

fn noticeContinuationIndent(text: []const u8, cursor: usize, cols: u16) usize {
    if (cols <= 2 or cursor >= text.len) return 0;
    const line_start = cursor > 0 and (text[cursor - 1] == '\n' or text[cursor - 1] == '\r');
    if (line_start and (std.mem.startsWith(u8, text[cursor..], "├ ") or std.mem.startsWith(u8, text[cursor..], "└ "))) return 0;
    // A row can start with the sequences before its first character, which
    // `scanNoticeLine` leaves to the next row, and with zero-width marks,
    // which draw no cell, so the indent is measured on that character.
    var at = leadingSequencesEnd(text, cursor, text.len);
    while (at < text.len) {
        const marks_end = display_width.nonAsciiMarksEnd(text, at);
        if (marks_end == at) break;
        at = leadingSequencesEnd(text, marks_end, text.len);
    }
    if (at >= text.len or text[at] == '\n' or text[at] == '\r') return 2;
    const unit = display_width.displayUnitAt(text, at);
    return if (unit.cell_width <= cols - 2) 2 else 0;
}

/// The reset that ends a styled part of a notice row: the styles' own, or,
/// for styles that reset nothing, a plain one after a part that set a style,
/// so that no style it set reaches the next row. A plain part of
/// plain styles writes none.
fn noticeReset(styles: Styles, styled: bool) []const u8 {
    if (styles.reset_style.len > 0) return styles.reset_style;
    return if (styled) "\x1b[0m" else "";
}

/// Sets `active` to the link open after `logical[start..end]`, from the one
/// open before it. The label ends the links its topic opens, so a
/// link the topic leaves open goes on over the label's own rows only.
fn followNoticeTextLink(logical: []const u8, label_end: usize, start: usize, end: usize, active: *?[]const u8) void {
    if (start < label_end) {
        link_rows.updateLink(logical[start..@min(end, label_end)], active);
        if (end < label_end) return;
        active.* = null;
    }
    const text_start = @max(start, label_end);
    if (end > text_start) link_rows.updateLink(logical[text_start..end], active);
}

/// Tracks into `style` the styles that `text`, a notice's text, leaves open,
/// as `trackToolStatusStyle` does, from `link`, the link open before it. A
/// close of the open link ends the underline too, as the close's own row does
/// (`appendNoticeText`), so an underline that the link's text turned on
/// reaches no row after the link.
fn trackNoticeTextStyle(style: *assistant_pacer.SgrState, text: []const u8, link: ?[]const u8) void {
    var held = link;
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, 0x1b)) |escape| {
        const end = display_width.ansiSequenceEnd(text, escape);
        const sequence = text[escape..end];
        if (isCompleteSgr(sequence)) {
            style.apply(sequence);
        } else if (link_rows.linkSequence(sequence) != null) {
            const was_open = held != null;
            link_rows.updateLink(sequence, &held);
            if (was_open and held == null) style.apply(notice_link_underline_off);
        }
        index = @max(end, escape + 1);
    }
}

/// Whether `text` holds an SGR sequence.
fn containsSgr(text: []const u8) bool {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, text, index, 0x1b)) |escape| {
        const end = display_width.ansiSequenceEnd(text, escape);
        if (isCompleteSgr(text[escape..end])) return true;
        index = @max(end, escape + 1);
    }
    return false;
}

fn appendNoticeRow(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    logical: []const u8,
    glyph_end: usize,
    label_end: usize,
    start: usize,
    end: usize,
    /// The styles the text before the row left open, which the row's end
    /// before it reset.
    carried: assistant_pacer.SgrState,
    indent: usize,
    styles: Styles,
    tone: types.NoticeTone,
    active_hyperlink: *?[]const u8,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    try out.appendNTimes(alloc, ' ', indent);
    // The link the terminal holds on this row: the one the row opens again,
    // then the ones its own sequences open or close.
    var on_row: ?[]const u8 = null;
    if (active_hyperlink.*) |opener| {
        // The sequences at the row's start are the ones the cut above left
        // to it. A blank line inside the link, or one of only zero-width
        // characters, opens nothing.
        const first_cell = try link_rows.countedRowFirstCell(logical, start, end, build_checkpoint.work(checkpoint));
        if (link_rows.rowTakesLinkBack(opener, logical[start..first_cell], first_cell < end)) {
            try out.appendSlice(alloc, opener);
            on_row = opener;
        }
    }
    if (start < @min(end, label_end)) {
        const label_row_end = @min(end, label_end);
        const topic_start = @min(@max(start, glyph_end), label_row_end);
        const label_style = noticeGlyphStyle(styles, tone);
        if (start < topic_start) {
            // The glyph carries the tone in its own slot and always draws
            // bold; unstyled output, such as plain text, gets no escape.
            try out.appendSlice(alloc, label_style);
            if (label_style.len > 0) try out.appendSlice(alloc, notice_glyph_bold);
            try out.appendSlice(alloc, logical[start..topic_start]);
            try out.appendSlice(alloc, noticeReset(styles, label_style.len > 0));
        }
        if (topic_start < label_row_end) {
            // The "topic:" draws in the glyph's color at the normal weight.
            const topic = logical[topic_start..label_row_end];
            try out.appendSlice(alloc, label_style);
            if (label_style.len > 0) try out.appendSlice(alloc, notice_label_weight);
            try appendRowTextCounted(alloc, out, topic, &on_row, checkpoint);
            try out.appendSlice(alloc, noticeReset(styles, label_style.len > 0 or containsSgr(topic)));
        }
        // A link the topic opens ends with the label, as its styles do.
        if (end >= label_end and on_row != null) {
            try out.appendSlice(alloc, notice_osc8_close);
            on_row = null;
        }
    }
    // A blank row writes no style: the row above reset, and it draws nothing.
    const text_start = @max(start, label_end);
    if (end > text_start) {
        const text = logical[text_start..end];
        try out.appendSlice(alloc, styles.system_notice_text_style);
        if (carried.isActive()) {
            var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
            const len = carried.writeOpens(reopen[0..]);
            try out.appendSlice(alloc, reopen[0..len]);
        }
        // The text goes on in the link only when this row opened it again,
        // so a row that does not, such as a blank line or one that resets
        // and opens another link first, turns no underline on for it. The
        // label ends the links its topic opens, so the text after
        // it starts in none, as `trackNoticeTextStyle` reads it.
        const open_before_text = if (start < label_end) null else active_hyperlink.*;
        try appendNoticeText(out, alloc, text, &on_row, open_before_text, carried.underline, checkpoint);
        try out.appendSlice(alloc, noticeReset(styles, styles.system_notice_text_style.len > 0 or carried.isActive() or containsSgr(text)));
    }
    followNoticeTextLink(logical, label_end, start, end, active_hyperlink);
    if (on_row != null) {
        try out.appendSlice(alloc, notice_link_underline_off);
        try out.appendSlice(alloc, notice_osc8_close);
    }
}

/// Returns an owned semantic notice block without surrounding blank rows.
pub fn renderSemanticNotice(
    alloc: Allocator,
    notice: types.SemanticNotice,
    styles: Styles,
    cols: u16,
) ![]u8 {
    return renderSemanticNoticeForPresentation(alloc, notice, styles, cols, .compact);
}

/// Returns an owned semantic notice block for `presentation`, without surrounding blank rows.
fn renderSemanticNoticeForPresentation(
    alloc: Allocator,
    notice: types.SemanticNotice,
    styles: Styles,
    cols: u16,
    presentation: TranscriptPresentation,
) ![]u8 {
    return renderSemanticNoticeForPresentationInterruptible(alloc, notice, styles, cols, presentation, null) catch |err| switch (err) {
        // With no checkpoint it polls for no input.
        error.InputPending => unreachable,
        else => |other| other,
    };
}

/// `renderSemanticNoticeForPresentation` that counts its work for
/// `checkpoint`: the bytes its link pass reads, each row's bytes, and its
/// pass for the characters no row holds, so a pending key stops a long notice
/// (R2.1).
fn renderSemanticNoticeForPresentationInterruptible(
    alloc: Allocator,
    notice: types.SemanticNotice,
    styles: Styles,
    cols: u16,
    presentation: TranscriptPresentation,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(alloc);
    try logical.appendSlice(alloc, types.noticeGlyph(notice.tone));
    try logical.append(alloc, ' ');
    // The glyph keeps its slot's weight; the "topic:" after it does not.
    const glyph_end = logical.items.len;
    // An empty topic drops the "topic:" label and renders the body alone.
    if (notice.topic.len > 0) {
        try logical.appendSlice(alloc, notice.topic);
        try logical.append(alloc, ':');
    }
    const label_end = logical.items.len;
    const body = std.mem.trimEnd(u8, notice.body, "\r\n");
    if (body.len > 0) {
        if (notice.topic.len > 0) try logical.append(alloc, ' ');
        try appendLinkedNoticeText(&logical, alloc, body, presentation, checkpoint);
    }
    // The detail starts on its own row; rows from here on render dim.
    const detail = if (notice.detail_visibility == .compact_and_full or presentation == .full)
        std.mem.trim(u8, notice.detail, "\r\n")
    else
        "";
    const detail_start = if (detail.len > 0) blk: {
        try logical.append(alloc, '\n');
        const start = logical.items.len;
        try appendLinkedNoticeText(&logical, alloc, detail, presentation, checkpoint);
        break :blk start;
    } else logical.items.len;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var cursor: usize = 0;
    var row: usize = 0;
    var active_hyperlink: ?[]const u8 = null;
    // The styles the text has left open at the cursor. Each row resets at
    // its end, so the next row opens them again, also the ones set among
    // the escapes and spaces where a row breaks, which no row writes.
    var carried: assistant_pacer.SgrState = .{};
    var in_detail = false;
    while (cursor < logical.items.len) : (row += 1) {
        if (row > 0) try out.append(alloc, '\n');
        if (cursor >= detail_start and !in_detail) {
            // The detail is a line of its own, so it takes none of the
            // styles the body left open, and not its link.
            carried = .{};
            active_hyperlink = null;
            in_detail = true;
        }
        const indent: usize = if (row > 0) noticeContinuationIndent(logical.items, cursor, cols) else 0;
        const available: usize = @max(@as(usize, cols) -| indent, 1);
        const line = scanNoticeLine(logical.items, cursor, available, active_hyperlink != null, label_end);
        var row_styles = styles;
        if (in_detail) row_styles.system_notice_text_style = styles.dim_style;
        // The link open at the cursor, for the styles the row carries on.
        const link_at_cursor = active_hyperlink;
        try appendNoticeRow(
            &out,
            alloc,
            logical.items,
            glyph_end,
            label_end,
            cursor,
            line.end,
            carried,
            indent,
            row_styles,
            notice.tone,
            &active_hyperlink,
            checkpoint,
        );
        // The label resets at its end, so only the text after it carries
        // styles to the next row. It ends the links its topic
        // opens too, so the text after it starts in none.
        if (line.next > label_end) trackNoticeTextStyle(
            &carried,
            logical.items[@max(cursor, label_end)..line.next],
            if (cursor < label_end) null else link_at_cursor,
        );
        // The spaces where the row breaks, and the openers before them,
        // which no row writes, still set the link the next row takes back.
        followNoticeTextLink(logical.items, label_end, line.end, line.next, &active_hyperlink);
        std.debug.assert(line.next > cursor);
        try build_checkpoint.consume(checkpoint, line.next - cursor);
        cursor = line.next;
    }
    // A row takes one character when none fits, so at one column a wide
    // one gets a row of its own.
    if (try markUnfitCharactersInterruptible(alloc, out.items, cols, checkpoint)) |marked| {
        out.deinit(alloc);
        return marked;
    }
    return out.toOwnedSlice(alloc);
}

const TranscriptPresentation = enum {
    compact,
    full,
};

pub fn renderEntryToBlock(
    alloc: Allocator,
    entry: TranscriptEntry,
    cols: u16,
    styles: Styles,
) !RenderedBlock {
    return renderEntryToBlockForPresentation(alloc, entry, cols, styles, .compact);
}

fn renderEntryToBlockForPresentation(
    alloc: Allocator,
    entry: TranscriptEntry,
    cols: u16,
    styles: Styles,
    presentation: TranscriptPresentation,
) !RenderedBlock {
    return renderEntryToBlockForPresentationInterruptible(
        alloc,
        entry,
        cols,
        styles,
        presentation,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn renderEntryToBlockForPresentationInterruptible(
    alloc: Allocator,
    entry: TranscriptEntry,
    cols: u16,
    styles: Styles,
    presentation: TranscriptPresentation,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !RenderedBlock {
    const kind = blockKindForEntry(entry);
    if (presentation == .compact and !isEntryVisibleInCompactPresentation(entry)) {
        return .{
            .kind = kind,
            .bytes = "",
            .stored_tail_newlines = 0,
        };
    }
    return switch (entry) {
        .raw_bytes => |e| if (e.class == .tool_status and presentation == .full) blk: {
            const full = try formatFullToolStatusInterruptible(alloc, e.bytes, cols, checkpoint);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, full);
        } else if (e.class == .tool_status and toolStatusNeedsPreview(e.bytes, cols)) blk: {
            const preview = try formatToolStatusPreview(alloc, e.bytes, cols);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, preview);
        } else if (try markUnfitCharactersInterruptible(alloc, e.bytes, cols, checkpoint)) |marked|
            try normalizeOwnedRenderedBlock(alloc, kind, marked)
        else
            try normalizeRenderedBlockTail(alloc, kind, e.bytes),
        .semantic_notice => |e| blk: {
            const rendered = try renderSemanticNoticeForPresentationInterruptible(
                alloc,
                .{
                    .topic = e.topic,
                    .tone = e.tone,
                    .body = e.body,
                    .visibility = e.visibility,
                    .detail = e.detail,
                    .detail_visibility = e.detail_visibility,
                },
                styles,
                cols,
                presentation,
                checkpoint,
            );
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, rendered);
        },
        .user_turn => |e| blk: {
            const card = try user_message_card.buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
                alloc,
                e.turn.text,
                e.turn.images,
                cols,
                e.skill_tokens,
                checkpoint,
            );
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, card);
        },
        .assistant_turn => |e| try renderAssistantTurnBlock(alloc, e.segments.text.items, cols, checkpoint, .closed),
        .assistant_table => |e| blk: {
            const gutter = assistant_wrap.gutterWidth(cols);
            const rendered = try renderTableForTranscriptInterruptible(alloc, e.table, cols -| gutter, checkpoint);
            defer alloc.free(rendered);
            const prefixed = try assistant_wrap.prefixStructuralRows(alloc, rendered, gutter, checkpoint);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, prefixed);
        },
        .assistant_code_block => |e| blk: {
            const gutter = assistant_wrap.gutterWidth(cols);
            const rendered = try renderCodeBlockForTranscriptWithTheme(
                alloc,
                e.block,
                cols -| gutter,
                styles.code_highlight_theme,
                checkpoint,
            );
            defer alloc.free(rendered);
            const prefixed = try assistant_wrap.prefixStructuralRows(alloc, rendered, gutter, checkpoint);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, prefixed);
        },
        .assistant_thematic_rule => blk: {
            const rendered = try renderThematicRuleForTranscript(alloc, cols);
            break :blk .{
                .kind = kind,
                .bytes = rendered,
                .stored_tail_newlines = 0,
                .allocation = rendered,
                .owned = true,
            };
        },
        .question_answers => |e| blk: {
            const rendered = try question_resolution.composeInterruptible(alloc, e.answers, cols, checkpoint);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, rendered);
        },
    };
}

fn renderAssistantTurnBlock(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    last_line: assistant_wrap.LastLine,
) !RenderedBlock {
    const wrapped = try assistant_wrap.wrapTranscriptAssistantTextWithFinalityInterruptible(
        alloc,
        text,
        cols,
        checkpoint,
        last_line,
    );
    return finalizeAssistantTurnBlock(alloc, wrapped.bytes, wrapped.finalized_prefix_bytes);
}

fn renderAssistantTurnBlockCached(
    alloc: Allocator,
    cache: *assistant_wrap.AssistantWrapCache,
    entry_id: u32,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    store_result: bool,
) !RenderedBlock {
    const wrapped = try cache.wrapInterruptible(alloc, entry_id, text, cols, checkpoint, store_result);
    return finalizeAssistantTurnBlock(alloc, wrapped.bytes, wrapped.finalized_prefix_bytes);
}

fn finalizeAssistantTurnBlock(
    alloc: Allocator,
    wrapped_bytes: []u8,
    finalized_prefix_bytes: usize,
) !RenderedBlock {
    const trimmed = trimAssistantBlockHead(wrapped_bytes);
    const trimmed_head_bytes = wrapped_bytes.len - trimmed.len;
    var block = try normalizeOwnedRenderedBlockWithAllocation(
        alloc,
        .assistant_turn,
        trimmed,
        wrapped_bytes,
    );
    block.assistant_finalized_prefix_bytes =
        @min(finalized_prefix_bytes -| trimmed_head_bytes, block.bytes.len);
    return block;
}

fn normalizeOwnedRenderedBlock(
    alloc: Allocator,
    kind: TranscriptBlockKind,
    bytes: []const u8,
) !RenderedBlock {
    return normalizeOwnedRenderedBlockWithAllocation(alloc, kind, bytes, bytes);
}

fn normalizeOwnedRenderedBlockWithAllocation(
    alloc: Allocator,
    kind: TranscriptBlockKind,
    bytes: []const u8,
    allocation: []const u8,
) !RenderedBlock {
    errdefer alloc.free(allocation);
    var block = try normalizeRenderedBlockTail(alloc, kind, bytes);
    if (block.owned) {
        alloc.free(allocation);
    } else {
        block.allocation = allocation;
        block.owned = true;
    }
    return block;
}

fn renderEntriesForFullPresentationInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    sink: *const FullPresentationSink,
    out: *std.Io.Writer.Allocating,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    return renderEntriesWithTailForFullPresentationInterruptible(
        alloc,
        entries,
        &.{},
        .closed,
        cols,
        styles,
        sink,
        out,
        checkpoint,
    );
}

pub fn renderEntriesWithTailForFullPresentationInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    tail: []const TranscriptEntry,
    tail_last_line: assistant_wrap.LastLine,
    cols: u16,
    styles: Styles,
    sink: *const FullPresentationSink,
    out: *std.Io.Writer.Allocating,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    var sequence: BlockSequenceState = .{};

    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        const entry_id = entry.id();
        if (sink.skip_entry(sink.context, entry, entry_index)) {
            try sink.before_entry(sink.context, entry_id, out);
            continue;
        }

        if (sink.override_kind(sink.context, entry)) |kind| {
            const attached = if (sequence.previous_kind) |previous| sink.attaches_below(sink.context, entry, previous) else false;
            try out.writer.splatByteAll('\n', if (attached) sequence.attachedNewlineCountBefore() else sequence.separatorNewlineCountBefore(kind));
            try sink.before_entry(sink.context, entry_id, out);
            const override_ends_with_newline = try sink.append_override(sink.context, entry, out);
            const detail = try sink.append_detail(sink.context, entry_id, out);
            sequence.observe(
                kind,
                if (detail.attached) detail.ends_with_newline else override_ends_with_newline,
                0,
            );
            continue;
        }

        const block = try renderEntryToBlockForPresentationInterruptible(
            alloc,
            entry,
            cols,
            styles,
            .full,
            checkpoint,
        );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;

        try out.writer.splatByteAll('\n', sequence.separatorNewlineCountBefore(block.kind));
        try sink.before_entry(sink.context, entry_id, out);
        try out.writer.writeAll(block.bytes);
        const detail = try sink.append_detail(sink.context, entry_id, out);
        sequence.observe(block.kind, detail.ends_with_newline, if (detail.attached) 0 else block.stored_tail_newlines);
    }

    for (tail, 0..) |entry, index| {
        try build_checkpoint.tick(checkpoint);
        const open_text = index + 1 == tail.len and entry == .assistant_turn;
        const block = if (open_text)
            try renderAssistantTurnBlock(alloc, entry.assistant_turn.segments.text.items, cols, checkpoint, tail_last_line)
        else
            try renderEntryToBlockForPresentationInterruptible(
                alloc,
                entry,
                cols,
                styles,
                .full,
                checkpoint,
            );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;

        const separator_newlines = if (block.kind == .assistant_turn and sequence.previous_kind == .assistant_turn)
            sequence.continuedTextNewlineCountBefore()
        else
            sequence.separatorNewlineCountBefore(block.kind);
        try out.writer.splatByteAll('\n', separator_newlines);
        try out.writer.writeAll(block.bytes);
        sequence.observe(block.kind, false, block.stored_tail_newlines);
    }

    try out.writer.splatByteAll('\n', sequence.finalNewlineCount());
}

test "auto permission notice contributes content only to full presentation" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendSemanticNoticeTestEntry(&entries, alloc, 1, .{
        .topic = "system",
        .tone = .information,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });
    const entry = entries.items[0];

    const compact = try renderEntryToBlockForPresentation(
        alloc,
        entry,
        80,
        .{},
        .compact,
    );
    defer compact.deinit(alloc);
    try std.testing.expectEqual(TranscriptBlockKind.system_notice, compact.kind);
    try std.testing.expectEqual(@as(usize, 0), compact.bytes.len);

    const full = try renderEntryToBlockForPresentation(
        alloc,
        entry,
        80,
        .{},
        .full,
    );
    defer full.deinit(alloc);
    try std.testing.expectEqual(TranscriptBlockKind.system_notice, full.kind);
    try std.testing.expectEqualStrings(
        "i system: Auto agent approved this request: Running command.",
        full.bytes,
    );
}

test "full presentation composition keeps normal block gaps around detail" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try entries.append(alloc, .{ .assistant_turn = .{ .id = 1, .segments = .{} } });
    try entries.append(alloc, .{ .raw_bytes = .{
        .id = 2,
        .bytes = try alloc.dupe(u8, "● Ran a deliberately long command that reaches FULL_STATUS_TAIL\n"),
        .class = .tool_status,
    } });
    try entries.append(alloc, .{ .assistant_turn = .{ .id = 3, .segments = .{} } });
    try entries.items[0].assistant_turn.segments.text.appendSlice(alloc, "Before");
    try entries.items[2].assistant_turn.segments.text.appendSlice(alloc, "After");

    const Context = struct {
        fn skip(_: *anyopaque, _: TranscriptEntry, _: usize) bool {
            return false;
        }

        fn before(_: *anyopaque, _: u32, _: *std.Io.Writer.Allocating) !void {}

        fn override_kind(_: *anyopaque, _: TranscriptEntry) ?TranscriptBlockKind {
            return null;
        }

        fn append_override(_: *anyopaque, _: TranscriptEntry, _: *std.Io.Writer.Allocating) !bool {
            unreachable;
        }

        fn append_detail(_: *anyopaque, entry_id: u32, out: *std.Io.Writer.Allocating) !FullDetailAppend {
            if (entry_id != 2) return .{};
            try out.writer.writeAll("\n  input\n  FULL_DETAIL\n");
            return .{ .attached = true, .ends_with_newline = true };
        }

        fn attaches_below(_: *anyopaque, _: TranscriptEntry, _: TranscriptBlockKind) bool {
            return false;
        }
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var context: u8 = 0;
    const sink = FullPresentationSink{
        .context = &context,
        .skip_entry = Context.skip,
        .override_kind = Context.override_kind,
        .append_override = Context.append_override,
        .before_entry = Context.before,
        .append_detail = Context.append_detail,
        .attaches_below = Context.attaches_below,
    };
    try renderEntriesForFullPresentationInterruptible(
        alloc,
        entries.items,
        24,
        .{},
        &sink,
        &out,
        null,
    );

    try std.testing.expect(std.mem.find(u8, out.written(), "  Before\n\n● Ran") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "FULL_STATUS_TAIL") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "  FULL_DETAIL\n\n  After") != null);
}

test "full presentation tail continues assistant text without extra blank rows and preserves paragraph breaks" {
    const alloc = std.testing.allocator;
    const Context = struct {
        fn skip(_: *anyopaque, _: TranscriptEntry, _: usize) bool {
            return false;
        }
        fn before(_: *anyopaque, _: u32, _: *std.Io.Writer.Allocating) !void {}
        fn override_kind(_: *anyopaque, _: TranscriptEntry) ?TranscriptBlockKind {
            return null;
        }
        fn append_override(_: *anyopaque, _: TranscriptEntry, _: *std.Io.Writer.Allocating) !bool {
            unreachable;
        }
        fn append_detail(_: *anyopaque, _: u32, _: *std.Io.Writer.Allocating) !FullDetailAppend {
            return .{};
        }
        fn attaches_below(_: *anyopaque, _: TranscriptEntry, _: TranscriptBlockKind) bool {
            return false;
        }
    };
    var context: u8 = 0;
    const sink = FullPresentationSink{
        .context = &context,
        .skip_entry = Context.skip,
        .override_kind = Context.override_kind,
        .append_override = Context.append_override,
        .before_entry = Context.before,
        .append_detail = Context.append_detail,
        .attaches_below = Context.attaches_below,
    };

    // Single-newline continuation + staged multi-entry tail.
    {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try entries.append(alloc, .{ .assistant_turn = .{ .id = 1, .segments = .{} } });
        try entries.items[0].assistant_turn.segments.text.appendSlice(alloc, "Line 1\n");

        var tail: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&tail, alloc);
        try tail.append(alloc, .{ .assistant_turn = .{ .id = std.math.maxInt(u32), .segments = .{} } });
        try tail.items[0].assistant_turn.segments.text.appendSlice(alloc, "Line 2\n");
        try tail.append(alloc, .{ .assistant_turn = .{ .id = std.math.maxInt(u32), .segments = .{} } });
        try tail.items[1].assistant_turn.segments.text.appendSlice(alloc, "Partial 3");

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try renderEntriesWithTailForFullPresentationInterruptible(
            alloc,
            entries.items,
            tail.items,
            .closed,
            80,
            .{},
            &sink,
            &out,
            null,
        );
        try std.testing.expectEqualStrings("  Line 1\n  Line 2\n  Partial 3", out.written());
    }

    // Paragraph break (\n\n) between committed text and live tail stays one blank row.
    {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try entries.append(alloc, .{ .assistant_turn = .{ .id = 1, .segments = .{} } });
        try entries.items[0].assistant_turn.segments.text.appendSlice(alloc, "Para 1\n\n");

        var tail: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&tail, alloc);
        try tail.append(alloc, .{ .assistant_turn = .{ .id = std.math.maxInt(u32), .segments = .{} } });
        try tail.items[0].assistant_turn.segments.text.appendSlice(alloc, "Para 2 partial");

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try renderEntriesWithTailForFullPresentationInterruptible(
            alloc,
            entries.items,
            tail.items,
            .closed,
            80,
            .{},
            &sink,
            &out,
            null,
        );
        try std.testing.expectEqualStrings("  Para 1\n\n  Para 2 partial", out.written());
    }
}

fn renderedBlockHasContent(block: RenderedBlock) bool {
    return block.bytes.len > 0;
}

pub fn leadingWelcomeCutLine(alloc: Allocator, entries: []const TranscriptEntry, cols: u16, styles: Styles) !?usize {
    if (entries.len == 0) return null;
    for (entries[1..]) |entry| {
        switch (entry) {
            .user_turn, .assistant_turn, .assistant_table, .assistant_code_block, .assistant_thematic_rule => return null,
            .raw_bytes, .semantic_notice, .question_answers => {},
        }
    }
    const boundary = try leadingWelcomeBoundary(alloc, entries, cols, styles) orelse return null;
    return boundary.full_cut_line;
}

pub const LeadingWelcomeBoundary = struct {
    full_cut_line: usize,
    tail_replay_line: usize,
};

pub fn leadingWelcomeBoundary(alloc: Allocator, entries: []const TranscriptEntry, cols: u16, styles: Styles) !?LeadingWelcomeBoundary {
    if (entries.len == 0) return null;
    if (entries[0] != .raw_bytes or entries[0].raw_bytes.class != .welcome) return null;

    const welcome_block = try renderEntryToBlock(alloc, entries[0], cols, styles);
    defer welcome_block.deinit(alloc);
    if (!renderedBlockHasContent(welcome_block)) return null;
    const welcome_line_count = renderedHardLineCount(welcome_block.bytes);
    if (welcome_line_count == 0) return null;

    var next_kind: ?TranscriptBlockKind = null;
    for (entries[1..]) |entry| {
        const next_block = try renderEntryToBlock(alloc, entry, cols, styles);
        defer next_block.deinit(alloc);
        if (!renderedBlockHasContent(next_block)) continue;
        next_kind = next_block.kind;
        break;
    }
    const following_kind = next_kind orelse return null;

    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(alloc);
    try prefix.appendSlice(alloc, welcome_block.bytes);
    try appendBlockSeparator(&prefix, alloc, default_block_gap_policy.gapBetween(welcome_block.kind, following_kind));

    return .{
        .full_cut_line = renderedHardLineCount(prefix.items),
        .tail_replay_line = welcome_line_count - 1,
    };
}

fn renderedHardLineCount(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var total: usize = 1;
    for (bytes[0 .. bytes.len - 1]) |byte| {
        if (byte == '\n') total += 1;
    }
    return total;
}

const RenderedEntries = struct {
    bytes: []u8,
    trailing_boundary_blank_rows: u16 = 0,
    kept_line_count: usize = 0,
    target_entry_start_line: ?usize,
    target_entry_start_byte: ?usize,
    tail_start_byte: ?usize = null,
    tail_emitted_kind: ?TranscriptBlockKind = null,
};

/// Tracks per-block overflow freezing for provisional tail tables and code
/// blocks (`tests/tla/assistant_stream/BlockHandoff.tla`). Each slot stores at
/// most one fitting preview (bounded by the terminal viewport) and stays paused
/// until the block closes or the tail clears.
pub const TailBlockPreviewState = struct {
    pub const PreviewKind = enum {
        assistant_table,
        assistant_code_block,
    };

    const Slot = struct {
        kind: ?PreviewKind = null,
        paused: bool = false,
        preview_entry: ?TranscriptEntry = null,
        saved_generation: u64 = 0,

        fn reset(self: *Slot, alloc: Allocator, next_kind: ?PreviewKind) void {
            if (self.preview_entry) |*entry| entry.deinit(alloc);
            self.* = .{ .kind = next_kind };
        }
    };

    slots: std.ArrayList(Slot) = .empty,
    owner_alloc: ?Allocator = null,
    tail_generation: u64 = 0,

    pub fn deinit(self: *TailBlockPreviewState, fallback_alloc: Allocator) void {
        const alloc = self.owner_alloc orelse fallback_alloc;
        for (self.slots.items) |*slot| {
            if (slot.preview_entry) |*entry| entry.deinit(alloc);
        }
        self.slots.deinit(alloc);
        self.* = .{};
    }

    pub fn clear(self: *TailBlockPreviewState, fallback_alloc: Allocator) void {
        self.deinit(fallback_alloc);
    }

    pub fn syncWithTail(self: *TailBlockPreviewState, alloc: Allocator, tail: []const TranscriptEntry) void {
        if (tail.len == 0) {
            self.clear(alloc);
            return;
        }
        const slot_alloc = self.owner_alloc orelse alloc;
        if (self.owner_alloc == null) self.owner_alloc = slot_alloc;
        self.tail_generation +%= 1;
        if (self.slots.items.len > tail.len) {
            for (self.slots.items[tail.len..]) |*slot| {
                if (slot.preview_entry) |*entry| entry.deinit(slot_alloc);
            }
            self.slots.items.len = tail.len;
        }
        for (self.slots.items, 0..) |*slot, i| {
            const next_kind = previewKindOf(tail[i]);
            if (slot.kind != next_kind) {
                if (slot.paused or slot.preview_entry != null) {
                    logPreviewReset(i, "kind_changed", slot.preview_entry);
                }
                slot.reset(slot_alloc, next_kind);
                continue;
            }
            if (slot.paused) {
                if (slot.preview_entry) |saved| {
                    if (!sameBlockContinuation(saved, tail[i])) {
                        logPreviewReset(i, "continuation_mismatch", saved);
                        slot.reset(slot_alloc, next_kind);
                    }
                }
            }
        }
    }

    fn logPreviewReset(index: usize, reason: []const u8, saved: ?TranscriptEntry) void {
        if (!debug_trace.isScopeEnabled("transcript")) return;
        var cur_len: usize = 0;
        var open = false;
        if (saved) |entry| switch (entry) {
            .assistant_code_block => |cb| {
                cur_len = cb.block.code.len;
                open = !cb.block.last_line_has_lf;
            },
            .assistant_table => |tbl| {
                cur_len = tbl.table.rows.len;
            },
            else => {},
        };
        debug_trace.logf(
            "transcript",
            "tail block preview reset index={d} reason={s} cur_len={d} open={}",
            .{ index, reason, cur_len, open },
        );
    }

    /// Whether `cand` continues the same streaming table as `cur`.
    pub fn isTableContinuation(cur: assistant_presentation.TablePayload, cand: assistant_presentation.TablePayload) bool {
        if (cur.column_count != cand.column_count) return false;
        if (cur.rows.len == 0 or cand.rows.len < cur.rows.len) return false;
        const cur_hdr = cur.rows[0].cells;
        const cand_hdr = cand.rows[0].cells;
        if (cur_hdr.len != cand_hdr.len) return false;
        for (cur_hdr, cand_hdr) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }

    /// Whether `cand` continues the same streaming code block as `cur`.
    /// `appendCodeLine` ends an open partial line with a synthetic `\n`
    /// (`last_line_has_lf == false`), so only that trailing `\n` is trimmed
    /// before checking the prefix. Closed lines keep their trailing `\n`, and
    /// an empty block (`code.len == 0`) stays matchable until its first line arrives.
    pub fn isCodeBlockContinuation(cur: assistant_presentation.CodeBlockPayload, cand: assistant_presentation.CodeBlockPayload) bool {
        if (!std.mem.eql(u8, cur.language, cand.language)) return false;
        const cur_prefix = if (!cur.last_line_has_lf and cur.code.len > 0 and cur.code[cur.code.len - 1] == '\n')
            cur.code[0 .. cur.code.len - 1]
        else
            cur.code;
        return cand.code.len >= cur_prefix.len and std.mem.startsWith(u8, cand.code, cur_prefix);
    }

    fn sameBlockContinuation(saved: TranscriptEntry, incoming: TranscriptEntry) bool {
        return switch (saved) {
            .assistant_table => |cur| switch (incoming) {
                .assistant_table => |cand| isTableContinuation(cur.table, cand.table),
                else => false,
            },
            .assistant_code_block => |cur| switch (incoming) {
                .assistant_code_block => |cand| isCodeBlockContinuation(cur.block, cand.block),
                else => false,
            },
            else => false,
        };
    }

    pub const PausedBlock = struct {
        index: usize,
        kind: PreviewKind,
    };

    pub fn pausedBlock(self: *const TailBlockPreviewState) ?PausedBlock {
        var i = self.slots.items.len;
        while (i > 0) {
            i -= 1;
            const slot = self.slots.items[i];
            if (slot.paused) {
                if (slot.kind) |kind| return .{ .index = i, .kind = kind };
            }
        }
        return null;
    }

    pub fn slotAt(self: *const TailBlockPreviewState, index: usize) ?Slot {
        if (index >= self.slots.items.len) return null;
        return self.slots.items[index];
    }

    fn previewKindOf(entry: TranscriptEntry) ?PreviewKind {
        return switch (entry) {
            .assistant_table => .assistant_table,
            .assistant_code_block => .assistant_code_block,
            else => null,
        };
    }

    fn ensureSlot(self: *TailBlockPreviewState, fallback_alloc: Allocator, index: usize, kind: PreviewKind) !*Slot {
        const alloc = self.owner_alloc orelse fallback_alloc;
        if (self.owner_alloc == null) self.owner_alloc = alloc;
        while (self.slots.items.len <= index) {
            try self.slots.append(alloc, .{});
        }
        const slot = &self.slots.items[index];
        if (slot.kind != kind) slot.reset(alloc, kind);
        return slot;
    }

    fn replacePreview(self: *TailBlockPreviewState, fallback_alloc: Allocator, slot: *Slot, entry: TranscriptEntry) !void {
        const alloc = self.owner_alloc orelse fallback_alloc;
        if (self.owner_alloc == null) self.owner_alloc = alloc;
        const cloned = try clonePreviewBlockEntry(alloc, entry);
        if (slot.preview_entry) |*old| old.deinit(alloc);
        slot.preview_entry = cloned;
        slot.saved_generation = self.tail_generation;
    }
};

fn codeLineCount(code: []const u8) usize {
    if (code.len == 0) return 0;
    const trimmed = if (code[code.len - 1] == '\n') code[0 .. code.len - 1] else code;
    if (trimmed.len == 0) return 1;
    var count: usize = 1;
    for (trimmed) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

fn codePrefixEndForLines(code: []const u8, line_limit: usize) usize {
    if (line_limit == 0 or code.len == 0) return 0;
    var seen: usize = 0;
    for (code, 0..) |byte, idx| {
        if (byte == '\n') {
            seen += 1;
            if (seen == line_limit) return idx + 1;
        }
    }
    return code.len;
}

fn borrowedPreviewPrefix(saved: TranscriptEntry, count: usize) TranscriptEntry {
    return switch (saved) {
        .assistant_table => |e| .{ .assistant_table = .{
            .id = e.id,
            .created_at_ms = e.created_at_ms,
            .table = .{
                .rows = e.table.rows[0..count],
                .alignments = e.table.alignments,
                .column_count = e.table.column_count,
            },
        } },
        .assistant_code_block => |e| blk: {
            const prefix_end = codePrefixEndForLines(e.block.code, count);
            break :blk .{ .assistant_code_block = .{
                .id = e.id,
                .created_at_ms = e.created_at_ms,
                .block = .{
                    .language = e.block.language,
                    .code = e.block.code[0..prefix_end],
                    .last_line_has_lf = prefix_end < e.block.code.len or e.block.last_line_has_lf,
                },
            } };
        },
        else => unreachable,
    };
}

const FittedSavedPreview = struct {
    entry: TranscriptEntry,
    block: RenderedBlock,
    trimmed: bool,
};

/// Renders `saved` as-is when it fits `max_rows`; when a terminal shrink makes
/// `saved` taller than `max_rows`, binary-searches the largest fitting prefix
/// of `saved` (never reading newer unpaused rows) so the pane never blanks.
fn fitSavedPreview(
    alloc: Allocator,
    saved: TranscriptEntry,
    cols: u16,
    styles: Styles,
    gap_rows: usize,
    max_rows: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !?FittedSavedPreview {
    const full = try renderEntryToBlockForPresentationInterruptible(
        alloc,
        saved,
        cols,
        styles,
        .compact,
        checkpoint,
    );
    if (renderedBlockHasContent(full) and gap_rows + renderedVisualRows(full.bytes, cols) <= max_rows) {
        return .{ .entry = saved, .block = full, .trimmed = false };
    }
    full.deinit(alloc);

    const max_count: usize = switch (saved) {
        .assistant_table => |e| e.table.rows.len -| 1,
        .assistant_code_block => |e| codeLineCount(e.block.code) -| 1,
        else => return null,
    };
    const min_count: usize = switch (saved) {
        // Keep header + at least one data row when the saved table has data rows.
        .assistant_table => |e| if (e.table.rows.len >= 2) 2 else 1,
        .assistant_code_block => 1,
        else => return null,
    };
    if (max_count < min_count) return null;

    var lo: usize = min_count;
    var hi: usize = max_count;
    var best: usize = 0;
    while (lo <= hi) {
        const mid = lo + (hi - lo) / 2;
        const candidate_entry = borrowedPreviewPrefix(saved, mid);
        const candidate = try renderEntryToBlockForPresentationInterruptible(
            alloc,
            candidate_entry,
            cols,
            styles,
            .compact,
            checkpoint,
        );
        const fits = renderedBlockHasContent(candidate) and
            gap_rows + renderedVisualRows(candidate.bytes, cols) <= max_rows;
        candidate.deinit(alloc);
        if (fits) {
            best = mid;
            lo = mid + 1;
        } else {
            if (mid == 0) break;
            hi = mid - 1;
        }
    }
    if (best == 0) return null;

    const best_entry = borrowedPreviewPrefix(saved, best);
    const best_block = try renderEntryToBlockForPresentationInterruptible(
        alloc,
        best_entry,
        cols,
        styles,
        .compact,
        checkpoint,
    );
    if (!renderedBlockHasContent(best_block)) {
        best_block.deinit(alloc);
        return null;
    }
    return .{ .entry = best_entry, .block = best_block, .trimmed = true };
}

fn clonePreviewBlockEntry(alloc: Allocator, entry: TranscriptEntry) !TranscriptEntry {
    return switch (entry) {
        .assistant_table => |e| .{ .assistant_table = .{
            .id = e.id,
            .created_at_ms = e.created_at_ms,
            .table = try e.table.clone(alloc),
        } },
        .assistant_code_block => |e| .{ .assistant_code_block = .{
            .id = e.id,
            .created_at_ms = e.created_at_ms,
            .block = try e.block.clone(alloc),
        } },
        else => unreachable,
    };
}

fn renderedVisualRows(bytes: []const u8, cols: u16) usize {
    if (bytes.len == 0) return 0;
    const trimmed = if (bytes[bytes.len - 1] == '\n') bytes[0 .. bytes.len - 1] else bytes;
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        total += visualRowsForLine(line, cols);
    }
    return total;
}

const BlockSequenceState = struct {
    previous_kind: ?TranscriptBlockKind = null,
    previous_ends_with_newline: bool = false,
    emitted_any: bool = false,
    final_tail_newlines: usize = 0,

    fn gapRowsBefore(self: BlockSequenceState, next_kind: TranscriptBlockKind) u16 {
        if (!self.emitted_any) return 0;
        return default_block_gap_policy.gapBetween(self.previous_kind.?, next_kind);
    }

    fn separatorNewlineCountBefore(self: BlockSequenceState, next_kind: TranscriptBlockKind) u16 {
        if (!self.emitted_any) return 0;
        return blockSeparatorNewlineCount(self.previous_kind.?, next_kind) -| @intFromBool(self.previous_ends_with_newline);
    }

    /// The newlines that start a block on the row under the last one.
    fn attachedNewlineCountBefore(self: BlockSequenceState) u16 {
        if (!self.emitted_any) return 0;
        return 1 -| @intFromBool(self.previous_ends_with_newline);
    }

    /// The newlines that continue the previous block's text: the newlines its
    /// text ended with, which the block drops, so the blank rows they make stay
    /// as they will when the next text commits into the same block.
    fn continuedTextNewlineCountBefore(self: BlockSequenceState) usize {
        if (!self.emitted_any) return 0;
        return @max(1, self.final_tail_newlines) -| @intFromBool(self.previous_ends_with_newline);
    }

    fn observe(
        self: *BlockSequenceState,
        kind: TranscriptBlockKind,
        ends_with_newline: bool,
        tail_newlines: usize,
    ) void {
        self.previous_kind = kind;
        self.previous_ends_with_newline = ends_with_newline;
        self.final_tail_newlines = tail_newlines;
        self.emitted_any = true;
    }

    fn finalNewlineCount(self: BlockSequenceState) u16 {
        if (!self.emitted_any) return 0;
        return finalBlockTailNewlineCount(self.final_tail_newlines);
    }
};

const RenderEntriesOptions = struct {
    target_entry_id: ?u32 = null,
    target_byte_entry_id: ?u32 = null,
    finality_entry_ids: []const u32 = &.{},
    finality_entry_floor_bytes: []?usize = &.{},
    omitted_entry_id: ?u32 = null,
    entry_actions: []const EntryRenderAction = &.{},
    summary_entry_ids: []const ?u32 = &.{},
    summary_transcript_indices: []usize = &.{},
    line_provenance: ?*std.ArrayList(LineProvenance) = null,
    entry_overrides: []const EntryRenderOverride = &.{},
    /// Rendered after the committed entries, and never captured in a prefix.
    tail: []const TranscriptEntry = &.{},
    tail_last_line: assistant_wrap.LastLine = .open,
    tail_preview_max_rows: ?u16 = null,
    tail_block_previews: ?*TailBlockPreviewState = null,
    /// When true, reads existing paused previews without mutating live state.
    read_only_tail_previews: bool = false,
    /// Optional incremental wrap cache for a growing committed `.assistant_turn`.
    assistant_wrap_cache: ?*assistant_wrap.AssistantWrapCache = null,
    /// Continue after this prefix instead of rendering from the first entry.
    resume_from: ?*const PreparationResume = null,
    /// Save the renderer's state before the entry at this index (or after the
    /// last entry) into `captured`.
    capture_at: ?usize = null,
    captured: ?*?PreparationResume = null,
    /// When true, trims trailing boundary blank rows in place before
    /// `toOwnedSlice` and reports the kept hard-line count in O(1).
    trim_trailing_boundary: bool = false,

    fn resetSummaryIndices(self: RenderEntriesOptions) void {
        std.debug.assert(self.summary_entry_ids.len == self.summary_transcript_indices.len);
        @memset(self.summary_transcript_indices, 0);
    }

    fn shouldOmit(
        self: RenderEntriesOptions,
        entry_index: usize,
        entry: TranscriptEntry,
    ) bool {
        if (self.omitted_entry_id == entry.id()) return true;
        if (self.entry_actions.len == 0) return false;
        std.debug.assert(self.entry_actions.len > entry_index);
        return self.entry_actions[entry_index] == .hide;
    }

    fn overrideForEntry(
        self: RenderEntriesOptions,
        entry_index: usize,
        entry: TranscriptEntry,
    ) ?EntryRenderOverride {
        if (self.entry_actions.len > 0) {
            std.debug.assert(self.entry_actions.len > entry_index);
            return switch (self.entry_actions[entry_index]) {
                .override => |override| .{
                    .entry_id = entry.id(),
                    .kind = override.kind,
                    .bytes = override.bytes,
                    .line_provenance = override.line_provenance,
                },
                .keep, .hide => null,
            };
        }
        for (self.entry_overrides) |override| {
            if (override.entry_id == entry.id()) return override;
        }
        return null;
    }
};

/// Where one rendered entry begins in a prepared flow.
const PreparationMark = struct {
    entry_id: u32,
    start_line: usize,
    start_byte: usize,
    finalized_prefix_bytes: ?usize,
};

/// The preparation renderer's state after the first `entry_count` entries,
/// so a later preparation of the same entries renders only the ones after
/// them. The flow up to this point is `bytes`; `finish` has not run, so the
/// closing newlines are not part of it.
pub const PreparationResume = struct {
    entry_count: usize,
    bytes: []u8,
    has_provenance: bool,
    line_provenance: []LineProvenance,
    sequence: BlockSequenceState,
    line_index: usize,
    marks: []PreparationMark,
    mark_by_id: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub fn deinit(self: *PreparationResume, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.line_provenance);
        alloc.free(self.marks);
        self.mark_by_id.deinit(alloc);
        self.* = undefined;
    }

    fn mark(self: *const PreparationResume, entry_id: u32) ?PreparationMark {
        const index = self.mark_by_id.get(entry_id) orelse return null;
        return self.marks[index];
    }
};

const RenderEntriesBuilder = struct {
    out: std.ArrayList(u8) = .empty,
    sequence: BlockSequenceState = .{},
    line_index: usize = 0,
    target_entry_start_line: ?usize = null,
    target_entry_start_byte: ?usize = null,
    record_marks: bool = false,
    marks: std.ArrayList(PreparationMark) = .empty,
    tail_start_byte: ?usize = null,
    tail_emitted_kind: ?TranscriptBlockKind = null,

    fn deinit(self: *RenderEntriesBuilder, alloc: Allocator) void {
        self.out.deinit(alloc);
        self.marks.deinit(alloc);
    }

    /// Restores the state `prefix` saved, and the outputs its entries wrote:
    /// the target positions, finality floors, and folded-summary lines.
    fn resumeFrom(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        prefix: *const PreparationResume,
        options: RenderEntriesOptions,
    ) !void {
        std.debug.assert(prefix.has_provenance == (options.line_provenance != null));
        try self.out.ensureTotalCapacity(alloc, prefix.bytes.len +| 4096);
        self.out.appendSliceAssumeCapacity(prefix.bytes);
        self.sequence = prefix.sequence;
        self.line_index = prefix.line_index;
        if (options.line_provenance) |lines| {
            try lines.ensureTotalCapacity(alloc, prefix.line_provenance.len +| 128);
            lines.appendSliceAssumeCapacity(prefix.line_provenance);
        }
        if (self.record_marks) try self.marks.appendSlice(alloc, prefix.marks);
        if (options.target_entry_id) |entry_id| {
            if (prefix.mark(entry_id)) |found| self.target_entry_start_line = found.start_line;
        }
        if (options.target_byte_entry_id) |entry_id| {
            if (prefix.mark(entry_id)) |found| self.target_entry_start_byte = found.start_byte;
        }
        for (options.finality_entry_ids, 0..) |entry_id, index| {
            const found = prefix.mark(entry_id) orelse continue;
            options.finality_entry_floor_bytes[index] = found.start_byte + (found.finalized_prefix_bytes orelse 0);
        }
        for (options.summary_entry_ids, 0..) |summary_entry_id, index| {
            const entry_id = summary_entry_id orelse continue;
            const found = prefix.mark(entry_id) orelse continue;
            options.summary_transcript_indices[index] = found.start_line + 1;
        }
    }

    fn capture(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        options: RenderEntriesOptions,
        entry_count: usize,
    ) !void {
        const out = options.captured orelse return;
        const bytes = try alloc.dupe(u8, self.out.items);
        errdefer alloc.free(bytes);
        const provenance = try alloc.dupe(
            LineProvenance,
            if (options.line_provenance) |lines| lines.items else &.{},
        );
        errdefer alloc.free(provenance);
        const marks = try alloc.dupe(PreparationMark, self.marks.items);
        errdefer alloc.free(marks);
        var by_id: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        errdefer by_id.deinit(alloc);
        try by_id.ensureTotalCapacity(alloc, @intCast(marks.len));
        for (marks, 0..) |found, index| by_id.putAssumeCapacity(found.entry_id, @intCast(index));
        if (out.*) |*previous| previous.deinit(alloc);
        out.* = .{
            .entry_count = entry_count,
            .bytes = bytes,
            .has_provenance = options.line_provenance != null,
            .line_provenance = provenance,
            .sequence = self.sequence,
            .line_index = self.line_index,
            .marks = marks,
            .mark_by_id = by_id,
        };
    }

    fn appendSeparatorBefore(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        next_kind: TranscriptBlockKind,
        provenance: ?*std.ArrayList(LineProvenance),
    ) !void {
        if (!self.sequence.emitted_any) return;

        const gap_rows = self.sequence.gapRowsBefore(next_kind);
        const separator_newlines = self.sequence.separatorNewlineCountBefore(next_kind);
        try self.out.appendNTimes(alloc, '\n', separator_newlines);
        self.line_index += separator_newlines;
        if (provenance) |lines| {
            var gap_index: u16 = 0;
            while (gap_index < gap_rows) : (gap_index += 1) {
                try lines.append(alloc, .block_separator);
            }
        }
        debug_trace.logf(
            "transcript.block_gap",
            "prev={s} next={s} rows={d}",
            .{ @tagName(self.sequence.previous_kind.?), @tagName(next_kind), gap_rows },
        );
    }

    fn appendBlockProvenanceCount(
        alloc: Allocator,
        provenance: ?*std.ArrayList(LineProvenance),
        entry: TranscriptEntry,
        block_lines: usize,
    ) !void {
        const lines = provenance orelse return;
        const source = LineProvenance{ .entry = .{
            .entry_id = entry.id(),
            .entry_class = entryClassForEntry(entry),
        } };
        try lines.appendNTimes(alloc, source, block_lines);
    }

    fn appendBlock(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        entry: TranscriptEntry,
        block: RenderedBlock,
        options: RenderEntriesOptions,
        block_provenance: []const LineProvenance,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !void {
        try self.appendSeparatorBefore(alloc, block.kind, options.line_provenance);
        try self.appendBlockAfterSeparator(alloc, entry, block, options, block_provenance, checkpoint);
    }

    /// Starts an assistant text block where the previous block's text would
    /// continue, after the blank rows that text ended with, as the text of one
    /// turn continues in the same block.
    fn appendContinuedBlock(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        entry: TranscriptEntry,
        block: RenderedBlock,
        options: RenderEntriesOptions,
        block_provenance: []const LineProvenance,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !void {
        const newlines = self.sequence.continuedTextNewlineCountBefore();
        try self.out.appendNTimes(alloc, '\n', newlines);
        self.line_index += newlines;
        if (options.line_provenance) |lines| {
            try lines.appendNTimes(alloc, .block_separator, newlines -| 1);
        }
        try self.appendBlockAfterSeparator(alloc, entry, block, options, block_provenance, checkpoint);
    }

    fn appendBlockAfterSeparator(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        entry: TranscriptEntry,
        block: RenderedBlock,
        options: RenderEntriesOptions,
        block_provenance: []const LineProvenance,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !void {
        const entry_id = entry.id();
        if (self.record_marks) try self.marks.append(alloc, .{
            .entry_id = entry_id,
            .start_line = self.line_index,
            .start_byte = self.out.items.len,
            .finalized_prefix_bytes = block.assistant_finalized_prefix_bytes,
        });
        if (options.target_entry_id == entry_id) self.target_entry_start_line = self.line_index;
        if (options.target_byte_entry_id == entry_id) self.target_entry_start_byte = self.out.items.len;
        for (options.finality_entry_ids, 0..) |finality_entry_id, index| {
            if (finality_entry_id == entry_id) {
                options.finality_entry_floor_bytes[index] = self.out.items.len +
                    (block.assistant_finalized_prefix_bytes orelse 0);
            }
        }
        for (options.summary_entry_ids, 0..) |summary_entry_id, index| {
            if (summary_entry_id != null and summary_entry_id.? == entry_id) {
                options.summary_transcript_indices[index] = self.line_index + 1;
            }
        }

        try self.out.appendSlice(alloc, block.bytes);
        const block_newlines = std.mem.countScalar(u8, block.bytes, '\n');
        const block_lines = if (block.bytes.len == 0)
            0
        else
            block_newlines + @intFromBool(block.bytes[block.bytes.len - 1] != '\n');
        if (block_provenance.len > 0) {
            if (options.line_provenance) |lines| {
                std.debug.assert(block_provenance.len >= block_lines);
                try lines.appendSlice(alloc, block_provenance[0..block_lines]);
            }
        } else try appendBlockProvenanceCount(alloc, options.line_provenance, entry, block_lines);
        try build_checkpoint.consume(checkpoint, block.bytes.len);
        self.line_index += block_newlines;
        self.sequence.observe(block.kind, false, block.stored_tail_newlines);
    }

    fn finish(self: *RenderEntriesBuilder, alloc: Allocator, trim_trailing_boundary: bool) !RenderedEntries {
        const final_newlines = self.sequence.finalNewlineCount();
        try self.out.appendNTimes(alloc, '\n', final_newlines);
        self.line_index += final_newlines;
        self.marks.deinit(alloc);
        self.marks = .empty;
        var trailing_boundary_blank_rows: u16 = 0;
        var kept_line_count: usize = 0;
        if (trim_trailing_boundary) {
            const boundary = splitTrailingBoundaryRows(self.out.items);
            trailing_boundary_blank_rows = boundary.blank_rows;
            const stripped_newlines = std.mem.count(u8, self.out.items[boundary.content_len..], "\n");
            const kept_newlines = self.line_index - stripped_newlines;
            self.out.items.len = boundary.content_len;
            kept_line_count = if (boundary.content_len == 0)
                0
            else
                kept_newlines + @intFromBool(self.out.items[boundary.content_len - 1] != '\n');
            if (@import("builtin").is_test) {
                std.debug.assert(kept_line_count == renderedHardLineCount(self.out.items));
            }
        }
        return .{
            .bytes = try self.out.toOwnedSlice(alloc),
            .trailing_boundary_blank_rows = trailing_boundary_blank_rows,
            .kept_line_count = kept_line_count,
            .target_entry_start_line = self.target_entry_start_line,
            .target_entry_start_byte = self.target_entry_start_byte,
            .tail_start_byte = self.tail_start_byte,
            .tail_emitted_kind = self.tail_emitted_kind,
        };
    }
};

/// Reflows structured entries at paint-time width and centralizes block spacing.
fn renderEntries(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: RenderEntriesOptions,
) !RenderedEntries {
    // Keep this wrapper out of line so constant `checkpoint = null` does not
    // specialize and inline the full entry renderer into a second copy.
    return @call(.never_inline, renderEntriesInterruptible, .{ alloc, entries, cols, styles, options, null }) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn renderEntriesInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: RenderEntriesOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !RenderedEntries {
    std.debug.assert(options.finality_entry_ids.len == options.finality_entry_floor_bytes.len);
    options.resetSummaryIndices();
    if (options.entry_actions.len > 0) {
        std.debug.assert(options.entry_actions.len == entries.len);
    }

    var builder: RenderEntriesBuilder = .{ .record_marks = options.capture_at != null };
    errdefer builder.deinit(alloc);

    var first: usize = 0;
    if (options.resume_from) |prefix| {
        std.debug.assert(prefix.entry_count <= entries.len);
        first = prefix.entry_count;
        try builder.resumeFrom(alloc, prefix, options);
    }
    for (entries[first..], first..) |entry, entry_index| {
        if (options.capture_at == entry_index) try builder.capture(alloc, options, entry_index);
        try build_checkpoint.tick(checkpoint);
        if (!isEntryVisibleInCompactPresentation(entry) or options.shouldOmit(entry_index, entry)) continue;
        if (options.overrideForEntry(entry_index, entry)) |override| {
            const block = try normalizeRenderedBlockTail(
                alloc,
                override.kind,
                override.bytes,
            );
            defer block.deinit(alloc);
            if (!renderedBlockHasContent(block)) continue;
            try builder.appendBlock(alloc, entry, block, options, override.line_provenance, checkpoint);
            continue;
        }
        const block = if (entry == .assistant_turn and options.assistant_wrap_cache != null)
            try renderAssistantTurnBlockCached(
                alloc,
                options.assistant_wrap_cache.?,
                entry.assistant_turn.id,
                entry.assistant_turn.segments.text.items,
                cols,
                checkpoint,
                options.capture_at == null or entry_index >= options.capture_at.?,
            )
        else
            try renderEntryToBlockForPresentationInterruptible(
                alloc,
                entry,
                cols,
                styles,
                .compact,
                checkpoint,
            );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;

        try builder.appendBlock(alloc, entry, block, options, &.{}, checkpoint);
    }
    if (options.capture_at == entries.len) try builder.capture(alloc, options, entries.len);
    try appendTailEntries(&builder, alloc, options.tail, cols, styles, options, checkpoint);

    return builder.finish(alloc, options.trim_trailing_boundary);
}

/// Draws the provisional tail with the same per-entry renderer as committed
/// entries. Its first rendered byte is the tail start, which the caller uses
/// as a finality floor, so tail rows never enter native history.
///
/// Tables and code blocks update while their wrapped height (including borders
/// and spacing) fits in `options.tail_preview_max_rows`. Once one overflows,
/// only that block pauses at its last fitting preview (or is omitted when its
/// first update already overflows, preserving prior text) until the block
/// closes or the tail clears (`tests/tla/assistant_stream/BlockHandoff.tla`).
fn appendTailEntries(
    builder: *RenderEntriesBuilder,
    alloc: Allocator,
    tail: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: RenderEntriesOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    for (tail, 0..) |entry, index| {
        try build_checkpoint.tick(checkpoint);
        if (!isEntryVisibleInCompactPresentation(entry)) continue;
        if (options.tail_preview_max_rows) |max_rows| {
            if (options.tail_block_previews) |previews| {
                if (TailBlockPreviewState.previewKindOf(entry)) |preview_kind| {
                    const block_kind: TranscriptBlockKind = switch (preview_kind) {
                        .assistant_table => .assistant_table,
                        .assistant_code_block => .assistant_code_block,
                    };
                    const gap_rows = builder.sequence.gapRowsBefore(block_kind);
                    if (options.read_only_tail_previews) {
                        const existing = previews.slotAt(index);
                        const is_paused = existing != null and existing.?.kind == preview_kind and existing.?.paused;
                        if (!is_paused) {
                            const block = try renderEntryToBlockForPresentationInterruptible(
                                alloc,
                                entry,
                                cols,
                                styles,
                                .compact,
                                checkpoint,
                            );
                            defer block.deinit(alloc);
                            if (!renderedBlockHasContent(block)) continue;
                            if (gap_rows + renderedVisualRows(block.bytes, cols) <= max_rows) {
                                if (builder.tail_start_byte == null) builder.tail_start_byte = builder.out.items.len;
                                try builder.appendBlock(alloc, entry, block, options, &.{}, checkpoint);
                                builder.tail_emitted_kind = block.kind;
                                continue;
                            }
                        }
                        if (existing) |slot_copy| {
                            if (slot_copy.kind == preview_kind) {
                                if (slot_copy.preview_entry) |saved| {
                                    if (try fitSavedPreview(alloc, saved, cols, styles, gap_rows, max_rows, checkpoint)) |fitted| {
                                        defer fitted.block.deinit(alloc);
                                        if (builder.tail_start_byte == null) builder.tail_start_byte = builder.out.items.len;
                                        try builder.appendBlock(alloc, fitted.entry, fitted.block, options, &.{}, checkpoint);
                                        builder.tail_emitted_kind = fitted.block.kind;
                                    }
                                }
                            }
                        }
                        continue;
                    }
                    const slot = try previews.ensureSlot(alloc, index, preview_kind);
                    if (!slot.paused) {
                        const block = try renderEntryToBlockForPresentationInterruptible(
                            alloc,
                            entry,
                            cols,
                            styles,
                            .compact,
                            checkpoint,
                        );
                        defer block.deinit(alloc);
                        if (!renderedBlockHasContent(block)) continue;
                        const total_rows = gap_rows + renderedVisualRows(block.bytes, cols);
                        if (total_rows <= max_rows) {
                            if (slot.preview_entry == null or slot.saved_generation != previews.tail_generation) {
                                try previews.replacePreview(alloc, slot, entry);
                            }
                            if (builder.tail_start_byte == null) builder.tail_start_byte = builder.out.items.len;
                            try builder.appendBlock(alloc, entry, block, options, &.{}, checkpoint);
                            builder.tail_emitted_kind = block.kind;
                            continue;
                        }
                        slot.paused = true;
                        debug_trace.logf(
                            "transcript",
                            "tail block preview paused kind={s} rows={d} max_rows={d} has_preview={}",
                            .{ @tagName(block.kind), total_rows, max_rows, slot.preview_entry != null },
                        );
                    }
                    // Paused: skip rendering the growing incoming block (R2.1)
                    // and keep the fitting portion of the frozen preview visible.
                    if (slot.preview_entry) |saved| {
                        if (try fitSavedPreview(alloc, saved, cols, styles, gap_rows, max_rows, checkpoint)) |fitted| {
                            defer fitted.block.deinit(alloc);
                            if (fitted.trimmed) {
                                try previews.replacePreview(alloc, slot, fitted.entry);
                            }
                            const emit_entry = slot.preview_entry orelse fitted.entry;
                            if (builder.tail_start_byte == null) builder.tail_start_byte = builder.out.items.len;
                            try builder.appendBlock(alloc, emit_entry, fitted.block, options, &.{}, checkpoint);
                            builder.tail_emitted_kind = fitted.block.kind;
                            continue;
                        }
                    }
                    continue;
                }
            }
        }
        // The tail's last text ends on the line that is still streaming.
        const open_text = index + 1 == tail.len and entry == .assistant_turn;
        const block = if (open_text)
            try renderAssistantTurnBlock(alloc, entry.assistant_turn.segments.text.items, cols, checkpoint, options.tail_last_line)
        else
            try renderEntryToBlockForPresentationInterruptible(
                alloc,
                entry,
                cols,
                styles,
                .compact,
                checkpoint,
            );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;
        if (builder.tail_start_byte == null) builder.tail_start_byte = builder.out.items.len;
        if (block.kind == .assistant_turn and builder.sequence.previous_kind == .assistant_turn) {
            try builder.appendContinuedBlock(alloc, entry, block, options, &.{}, checkpoint);
        } else {
            try builder.appendBlock(alloc, entry, block, options, &.{}, checkpoint);
        }
        builder.tail_emitted_kind = block.kind;
    }
}

/// `renderEntriesToBytes` that continues after `resume_from` and saves the
/// renderer's state before entry `capture_at` into `captured`.
pub fn renderEntriesToBytesResumable(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    resume_from: ?*const PreparationResume,
    capture_at: ?usize,
    captured: ?*?PreparationResume,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{
        .resume_from = resume_from,
        .capture_at = capture_at,
        .captured = captured,
    })).bytes;
}

pub fn renderEntriesToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{})).bytes;
}

/// `renderEntriesToBytes` that counts its work for `checkpoint` (R2.1).
pub fn renderEntriesToBytesInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return (try renderEntriesInterruptible(alloc, entries, cols, styles, .{}, checkpoint)).bytes;
}

fn renderEntriesWithOverridesToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    entry_overrides: []const EntryRenderOverride,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{
        .entry_overrides = entry_overrides,
    })).bytes;
}

pub fn renderEntriesWithProjectionToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    entry_actions: []const EntryRenderAction,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{
        .entry_actions = entry_actions,
    })).bytes;
}

pub fn renderEntriesWithProjectionToBytesResumable(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    entry_actions: []const EntryRenderAction,
    resume_from: ?*const PreparationResume,
    capture_at: ?usize,
    captured: ?*?PreparationResume,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{
        .entry_actions = entry_actions,
        .resume_from = resume_from,
        .capture_at = capture_at,
        .captured = captured,
    })).bytes;
}

test "compact projection overrides its first entry and hides later entries" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "FIRST_TOOL", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "SECOND_TOOL", .class = .tool_status } },
    };
    const actions = [_]EntryRenderAction{
        .{ .override = .{
            .kind = .tool_status,
            .bytes = "● 2 tool calls · 1 read · 1 edit",
        } },
        .hide,
    };

    const rendered = try renderEntriesWithProjectionToBytes(
        alloc,
        &entries,
        80,
        .{},
        &actions,
    );
    defer alloc.free(rendered);

    try std.testing.expectEqualStrings("● 2 tool calls · 1 read · 1 edit", rendered);
    try std.testing.expectEqualStrings("FIRST_TOOL", entries[0].raw_bytes.bytes);
    try std.testing.expectEqualStrings("SECOND_TOOL", entries[1].raw_bytes.bytes);
}

pub fn renderedEntryStartLine(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    entry_id: u32,
    cols: u16,
    styles: Styles,
) !?usize {
    const rendered = try renderEntries(alloc, entries, cols, styles, .{ .target_entry_id = entry_id });
    defer alloc.free(rendered.bytes);
    return rendered.target_entry_start_line;
}

const TranscriptFlowBytes = struct {
    bytes: []u8,
    trailing_boundary_blank_rows: u16,
    target_entry_start_line: ?usize = null,
};

fn renderEntriesToFlowBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
) !TranscriptFlowBytes {
    return renderEntriesToFlowBytesForEntry(alloc, entries, cols, styles, null);
}

fn renderEntriesToFlowBytesForEntry(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    target_entry_id: ?u32,
) !TranscriptFlowBytes {
    const rendered = try renderEntries(alloc, entries, cols, styles, .{ .target_entry_id = target_entry_id });
    errdefer alloc.free(rendered.bytes);

    const boundary = splitTrailingBoundaryRows(rendered.bytes);
    if (boundary.content_len == rendered.bytes.len) {
        return .{
            .bytes = rendered.bytes,
            .trailing_boundary_blank_rows = boundary.blank_rows,
            .target_entry_start_line = rendered.target_entry_start_line,
        };
    }

    const trimmed = try alloc.dupe(u8, rendered.bytes[0..boundary.content_len]);
    alloc.free(rendered.bytes);
    return .{
        .bytes = trimmed,
        .trailing_boundary_blank_rows = boundary.blank_rows,
        .target_entry_start_line = rendered.target_entry_start_line,
    };
}

pub const TranscriptPreparationBytes = struct {
    bytes: []u8,
    trailing_boundary_blank_rows: u16,
    target_entry_start_line: ?usize = null,
    target_entry_start_byte: ?usize = null,
    tail_start_byte: ?usize = null,
    tail_emitted_kind: ?TranscriptBlockKind = null,
    folded_summary_indices: []usize,
    line_provenance: []const LineProvenance = &.{},

    pub fn deinit(self: *TranscriptPreparationBytes, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.folded_summary_indices);
        if (self.line_provenance.len > 0) alloc.free(self.line_provenance);
        self.* = undefined;
    }
};

pub const LastLine = assistant_wrap.LastLine;

pub const TranscriptPreparationOptions = struct {
    target_entry_id: ?u32 = null,
    target_byte_entry_id: ?u32 = null,
    finality_entry_ids: []const u32 = &.{},
    /// Parallel to `finality_entry_ids`. Each rendered nomination writes the
    /// first byte that remains mutable; immutable entries use their start.
    finality_entry_floor_bytes: []?usize = &.{},
    omitted_entry_id: ?u32 = null,
    entry_actions: []const EntryRenderAction = &.{},
    folded_summary_entry_ids: []const ?u32 = &.{},
    capture_provenance: bool = false,
    entry_overrides: []const EntryRenderOverride = &.{},
    tail: []const TranscriptEntry = &.{},
    tail_last_line: assistant_wrap.LastLine = .open,
    tail_preview_max_rows: ?u16 = null,
    tail_block_previews: ?*TailBlockPreviewState = null,
    read_only_tail_previews: bool = false,
    assistant_wrap_cache: ?*assistant_wrap.AssistantWrapCache = null,
    resume_from: ?*const PreparationResume = null,
    capture_at: ?usize = null,
    captured: ?*?PreparationResume = null,
};

pub fn renderEntriesForPreparation(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: TranscriptPreparationOptions,
) !TranscriptPreparationBytes {
    return renderEntriesForPreparationInterruptible(
        alloc,
        entries,
        cols,
        styles,
        options,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn renderEntriesForPreparationInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: TranscriptPreparationOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationBytes {
    const summary_indices = try alloc.alloc(usize, options.folded_summary_entry_ids.len);
    errdefer alloc.free(summary_indices);
    var line_provenance: std.ArrayList(LineProvenance) = .empty;
    errdefer line_provenance.deinit(alloc);
    const rendered = try renderEntriesInterruptible(
        alloc,
        entries,
        cols,
        styles,
        .{
            .target_entry_id = options.target_entry_id,
            .target_byte_entry_id = options.target_byte_entry_id,
            .finality_entry_ids = options.finality_entry_ids,
            .finality_entry_floor_bytes = options.finality_entry_floor_bytes,
            .omitted_entry_id = options.omitted_entry_id,
            .entry_actions = options.entry_actions,
            .summary_entry_ids = options.folded_summary_entry_ids,
            .summary_transcript_indices = summary_indices,
            .line_provenance = if (options.capture_provenance) &line_provenance else null,
            .entry_overrides = options.entry_overrides,
            .tail = options.tail,
            .tail_last_line = options.tail_last_line,
            .tail_preview_max_rows = options.tail_preview_max_rows,
            .tail_block_previews = options.tail_block_previews,
            .read_only_tail_previews = options.read_only_tail_previews,
            .assistant_wrap_cache = options.assistant_wrap_cache,
            .resume_from = options.resume_from,
            .capture_at = options.capture_at,
            .captured = options.captured,
            .trim_trailing_boundary = true,
        },
        checkpoint,
    );
    errdefer alloc.free(rendered.bytes);

    if (options.capture_provenance) {
        std.debug.assert(rendered.kept_line_count <= line_provenance.items.len);
        line_provenance.items.len = rendered.kept_line_count;
    }
    const owned_provenance = if (options.capture_provenance)
        try line_provenance.toOwnedSlice(alloc)
    else
        &.{};
    errdefer if (owned_provenance.len > 0) alloc.free(owned_provenance);
    return .{
        .bytes = rendered.bytes,
        .trailing_boundary_blank_rows = rendered.trailing_boundary_blank_rows,
        .target_entry_start_line = rendered.target_entry_start_line,
        .target_entry_start_byte = rendered.target_entry_start_byte,
        .tail_start_byte = rendered.tail_start_byte,
        .tail_emitted_kind = rendered.tail_emitted_kind,
        .folded_summary_indices = summary_indices,
        .line_provenance = owned_provenance,
    };
}

test "interruptible compact preparation checks inside one oversized assistant entry" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{.{ .assistant_turn = .{ .id = 1, .segments = .{} } }};
    defer entries[0].assistant_turn.segments.deinit(alloc);
    try entries[0].assistant_turn.segments.text.appendNTimes(alloc, 'x', 4 * build_checkpoint.work_quota);

    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    try std.testing.expectError(
        error.InputPending,
        renderEntriesForPreparationInterruptible(alloc, &entries, 80, .{}, .{}, &checkpoint),
    );
}

// The raw rows, a diff, and a code block that draw a character as `?` drop
// its marks, with the tabs before them, in one step, and count that run on
// the checkpoint as the reply wrap does, so a key pressed while they read a
// long run stops them (R2.1).
test "a pending key stops the raw rows, a diff, and a code block while they drop the marks after a ?" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    // More marks than the checkpoint's work between two polls.
    var marks: std.ArrayList(u8) = .empty;
    defer marks.deinit(alloc);
    for (0..2 * build_checkpoint.work_quota) |_| try marks.appendSlice(alloc, "\t\u{301}");
    const text = try std.mem.concat(alloc, u8, &.{ "\u{65e5}", marks.items, "x" });
    defer alloc.free(text);
    const diff = try std.mem.concat(alloc, u8, &.{ "  │ 1 + \u{65e5}", marks.items, "x" });
    defer alloc.free(diff);
    // A panel six columns wide whose rows after the first keep the line's
    // five-column indent, so they have one column for the character.
    const indented = try std.mem.concat(alloc, u8, &.{ "     a\u{65e5}", marks.items, "x" });
    defer alloc.free(indented);
    const Case = struct { name: []const u8, entry: TranscriptEntry, cols: u16 };
    for ([_]Case{
        .{ .name = "raw", .entry = .{ .raw_bytes = .{ .id = 1, .bytes = text, .class = .command_output } }, .cols = 1 },
        .{ .name = "diff", .entry = .{ .raw_bytes = .{ .id = 2, .bytes = diff, .class = .diff_block } }, .cols = 1 },
        .{ .name = "code rows", .entry = .{ .assistant_code_block = .{ .id = 3, .block = .{ .language = "", .code = text } } }, .cols = 3 },
        .{ .name = "code panel", .entry = .{ .assistant_code_block = .{ .id = 4, .block = .{ .language = "", .code = indented } } }, .cols = 8 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var probe = Probe{};
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
        if (case.entry == .raw_bytes and case.entry.raw_bytes.class == .diff_block) {
            if (reflowDiffBlockInterruptible(alloc, case.entry.raw_bytes.bytes, case.cols, &checkpoint)) |bytes| {
                alloc.free(bytes);
                return error.TestExpectedError;
            } else |err| try std.testing.expectEqual(error.InputPending, err);
        } else {
            const pres: TranscriptPresentation = if (case.entry == .raw_bytes and case.entry.raw_bytes.class == .command_output) .full else .compact;
            if (renderEntryToBlockForPresentationInterruptible(alloc, case.entry, case.cols, .{}, pres, &checkpoint)) |block| {
                block.deinit(alloc);
                return error.TestExpectedError;
            } else |err| try std.testing.expectEqual(error.InputPending, err);
        }
        try std.testing.expectEqual(@as(usize, 1), probe.polls);
    }
}

// A code line that holds only escapes counts as work, so a key pressed
// meanwhile stops the block (R2.1).
test "a pending key stops a code block whose line holds only escapes" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    var escapes: std.ArrayList(u8) = .empty;
    defer escapes.deinit(alloc);
    // More bytes than the checkpoint's work between two polls.
    for (0..2 * build_checkpoint.work_quota) |_| try escapes.appendSlice(alloc, "\x1b[0m");
    const Case = struct { name: []const u8, cols: u16 };
    for ([_]Case{ .{ .name = "code rows", .cols = 3 }, .{ .name = "code panel", .cols = 40 } }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const entry: TranscriptEntry = .{ .assistant_code_block = .{ .id = 1, .block = .{ .language = "", .code = escapes.items } } };
        var probe = Probe{};
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
        if (renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, &checkpoint)) |block| {
            block.deinit(alloc);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InputPending, err);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);

        // The count changes no byte that the block draws.
        const Idle = struct {
            fn pending(_: *anyopaque) bool {
                return false;
            }
        };
        var idle_context: u8 = 0;
        var idle = build_checkpoint.BuildCheckpoint.init(&idle_context, Idle.pending);
        const counted = try renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, &idle);
        defer counted.deinit(alloc);
        const plain = try renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, null);
        defer plain.deinit(alloc);
        try std.testing.expectEqualStrings(plain.bytes, counted.bytes);
    }
}

// An empty code line counts as work, so a key pressed while a block of
// blank lines draws stops it (R2.1).
test "a pending key stops a code block of blank lines" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        polls: usize = 0,

        fn pending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return true;
        }
    };
    // More lines than the checkpoint's work between two polls.
    const blank = try alloc.alloc(u8, 2 * build_checkpoint.work_quota);
    defer alloc.free(blank);
    @memset(blank, '\n');
    const Case = struct { name: []const u8, cols: u16 };
    for ([_]Case{ .{ .name = "code rows", .cols = 3 }, .{ .name = "code panel", .cols = 40 } }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const entry: TranscriptEntry = .{ .assistant_code_block = .{ .id = 1, .block = .{ .language = "", .code = blank } } };
        var probe = Probe{};
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);
        if (renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, &checkpoint)) |block| {
            block.deinit(alloc);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InputPending, err);
        try std.testing.expectEqual(@as(usize, 1), probe.polls);

        // The count changes no byte that the block draws.
        const Idle = struct {
            fn pending(_: *anyopaque) bool {
                return false;
            }
        };
        var idle_context: u8 = 0;
        var idle = build_checkpoint.BuildCheckpoint.init(&idle_context, Idle.pending);
        const counted = try renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, &idle);
        defer counted.deinit(alloc);
        const plain = try renderEntryToBlockForPresentationInterruptible(alloc, entry, case.cols, .{}, .compact, null);
        defer plain.deinit(alloc);
        try std.testing.expectEqualStrings(plain.bytes, counted.bytes);
    }
}

const BoundarySplit = struct {
    content_len: usize,
    blank_rows: u16,
};

fn splitTrailingBoundaryRows(bytes: []const u8) BoundarySplit {
    var blank_rows: usize = 0;
    var content_len = if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes.len - 1 else bytes.len;
    while (content_len > 0) {
        const line_start = if (std.mem.findScalarLast(u8, bytes[0..content_len], '\n')) |newline|
            newline + 1
        else
            0;
        if (!isBoundaryBlankLine(bytes[line_start..content_len])) break;
        blank_rows += 1;
        content_len = if (line_start > 0) line_start - 1 else 0;
    }

    return .{
        .content_len = content_len,
        .blank_rows = @intCast(@min(blank_rows, @as(usize, std.math.maxInt(u16)))),
    };
}

fn isBoundaryBlankLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(line, i);
            if (end <= i) return false;
            i = end;
            continue;
        }
        switch (byte) {
            ' ', '\t', '\r' => i += 1,
            else => return false,
        }
    }
    return true;
}

pub fn stripTrailingNewline(text: []const u8) []const u8 {
    if (text.len > 0 and text[text.len - 1] == '\n') return text[0 .. text.len - 1];
    return text;
}

fn trimAssistantBlockHead(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len and text[start] == '\n') : (start += 1) {}
    return text[start..];
}

pub fn isVisuallyBlankLine(text: []const u8) bool {
    return display_width.visibleWidthIgnoringAnsi(stripTrailingNewline(text)) == 0;
}

pub fn trimBlockTail(bytes: []const u8) []const u8 {
    var end = if (trailingAnsiOnlySuffixAfterFinalNewline(bytes)) |suffix| bytes.len - suffix.len else bytes.len;
    while (end > 0 and bytes[end - 1] == '\n') : (end -= 1) {}
    return bytes[0..end];
}

fn isAnsiOnlyTail(bytes: []const u8) bool {
    if (bytes.len == 0) return false;

    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] != 0x1b) return false;
        const next = display_width.ansiSequenceEnd(bytes, i);
        if (next <= i) return false;
        i = next;
    }
    return true;
}

fn trailingAnsiOnlySuffixAfterFinalNewline(bytes: []const u8) ?[]const u8 {
    if (bytes.len == 0 or bytes[bytes.len - 1] == '\n') return null;
    const newline = std.mem.findScalarLast(u8, bytes, '\n') orelse return null;
    const suffix = bytes[newline + 1 ..];
    return if (isAnsiOnlyTail(suffix)) suffix else null;
}

fn normalizeRenderedBlockTail(alloc: Allocator, kind: TranscriptBlockKind, bytes: []const u8) !RenderedBlock {
    const ansi_suffix = trailingAnsiOnlySuffixAfterFinalNewline(bytes);
    const logical_end = if (ansi_suffix) |suffix| bytes.len - suffix.len else bytes.len;
    var tail_newlines: usize = 0;
    var content_end = logical_end;
    while (content_end > 0 and bytes[content_end - 1] == '\n') : (content_end -= 1) {
        tail_newlines += 1;
    }
    if (kind == .assistant_turn) {
        // Drop trailing whitespace-only lines (spaces/tabs/CR after a preceding
        // `\n`, or a standalone whitespace-only block such as `"   \n"` after a
        // closed code block or table) so an assistant block ending in blank
        // whitespace rows still separates from the next block by one blank row.
        while (content_end > 0) {
            var scan = content_end;
            while (scan > 0 and (bytes[scan - 1] == ' ' or bytes[scan - 1] == '\t' or bytes[scan - 1] == '\r')) : (scan -= 1) {}
            if (scan == 0) {
                content_end = 0;
                break;
            }
            if (bytes[scan - 1] != '\n') break;
            content_end = scan;
            while (content_end > 0 and bytes[content_end - 1] == '\n') : (content_end -= 1) {
                tail_newlines += 1;
            }
        }
    }

    if (ansi_suffix) |suffix| {
        if (tail_newlines > 0) {
            const normalized = try alloc.alloc(u8, content_end + suffix.len);
            @memcpy(normalized[0..content_end], bytes[0..content_end]);
            @memcpy(normalized[content_end..], suffix);
            return .{
                .kind = kind,
                .bytes = normalized,
                .stored_tail_newlines = tail_newlines,
                .allocation = normalized,
                .owned = true,
            };
        }
    }

    return .{
        .kind = kind,
        .bytes = bytes[0..content_end],
        .stored_tail_newlines = tail_newlines,
        .owned = false,
    };
}

pub fn tailVisibleBlockKind(entries: []const TranscriptEntry) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(entries, null, &.{}, .full);
}

pub fn compactTailVisibleBlockKind(entries: []const TranscriptEntry) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(entries, null, &.{}, .compact);
}

fn compactTailVisibleBlockKindWithoutEntry(
    entries: []const TranscriptEntry,
    omitted_entry_id: u32,
) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(entries, omitted_entry_id, &.{}, .compact);
}

pub fn compactTailVisibleBlockKindForProjection(
    entries: []const TranscriptEntry,
    omitted_entry_id: ?u32,
    entry_actions: []const EntryRenderAction,
) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(
        entries,
        omitted_entry_id,
        entry_actions,
        .compact,
    );
}

/// The last visible block kind on screen: the provisional tail when it shows
/// anything, otherwise the committed entries. The footer gap follows it.
pub fn compactTailVisibleBlockKindWithTail(
    entries: []const TranscriptEntry,
    tail: []const TranscriptEntry,
    omitted_entry_id: ?u32,
    entry_actions: []const EntryRenderAction,
) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(tail, null, &.{}, .compact) orelse
        compactTailVisibleBlockKindForProjection(entries, omitted_entry_id, entry_actions);
}

fn tailVisibleBlockKindOmittingEntries(
    entries: []const TranscriptEntry,
    omitted_entry_id: ?u32,
    entry_actions: []const EntryRenderAction,
    presentation: TranscriptPresentation,
) ?TranscriptBlockKind {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        const entry = entries[index];
        if (omitted_entry_id == entry.id()) continue;
        if (entry_actions.len > 0) {
            std.debug.assert(entry_actions.len == entries.len);
            if (entry_actions[index] == .hide) continue;
        }
        if (presentation == .compact and !isEntryVisibleInCompactPresentation(entry)) continue;
        switch (entry) {
            .raw_bytes => |e| {
                if (trimBlockTail(e.bytes).len == 0) continue;
                return blockKindForRawClass(e.class);
            },
            .semantic_notice => |e| {
                if (e.topic.len == 0 and e.body.len == 0) continue;
                return blockKindForNoticeTone(e.tone);
            },
            .user_turn => return .user_turn,
            .assistant_turn => |e| {
                if (e.segments.text.items.len == 0) continue;
                return .assistant_turn;
            },
            .assistant_table => return .assistant_table,
            .assistant_code_block => return .assistant_code_block,
            .assistant_thematic_rule => return .assistant_thematic_rule,
            .question_answers => return .unknown_raw,
        }
    }
    return null;
}

pub fn footerBoundaryGapRowsForTail(kind: ?TranscriptBlockKind) u16 {
    return switch (kind orelse return 0) {
        .assistant_turn,
        .turn_summary,
        .tool_status,
        .system_notice,
        .error_notice,
        .cancel_notice,
        .subagent_status,
        => 1,
        else => 0,
    };
}

test "footer boundary gap applies to response-like and notice tail blocks" {
    try std.testing.expectEqual(
        TranscriptBlockKind.cancel_notice,
        blockKindForRawClass(.turn_cancellation),
    );
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.assistant_turn));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.turn_summary));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.tool_status));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.subagent_status));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.system_notice));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.error_notice));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.cancel_notice));
    try std.testing.expectEqual(@as(u16, 0), footerBoundaryGapRowsForTail(.user_turn));
    try std.testing.expectEqual(@as(u16, 0), footerBoundaryGapRowsForTail(.welcome));
    try std.testing.expectEqual(@as(u16, 0), footerBoundaryGapRowsForTail(null));
}

test "compact tail policy ignores hidden context notices" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "assistant response");
    try appendSemanticNoticeTestEntry(&entries, alloc, 2, .{
        .topic = "context",
        .tone = .warning,
        .body = "trailing warning",
        .visibility = .full_only,
    });

    try std.testing.expectEqual(@as(?TranscriptBlockKind, .system_notice), tailVisibleBlockKind(entries.items));
    try std.testing.expectEqual(@as(?TranscriptBlockKind, .assistant_turn), compactTailVisibleBlockKind(entries.items));
    try std.testing.expectEqual(@as(?TranscriptBlockKind, .assistant_turn), compactTailVisibleBlockKindWithoutEntry(entries.items, 2));

    var only_context: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&only_context, alloc);
    try appendSemanticNoticeTestEntry(&only_context, alloc, 3, .{
        .topic = "context",
        .tone = .warning,
        .body = "only warning",
        .visibility = .full_only,
    });
    try std.testing.expectEqual(@as(?TranscriptBlockKind, null), compactTailVisibleBlockKind(only_context.items));

    var grouped_command: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&grouped_command, alloc);
    try appendRawTestEntry(&grouped_command, alloc, 4, "● Ran command\n", .tool_status);
    try appendRawTestEntry(&grouped_command, alloc, 5, "command output\n", .command_output);
    try std.testing.expectEqual(
        @as(?TranscriptBlockKind, .tool_status),
        compactTailVisibleBlockKindForProjection(
            grouped_command.items,
            null,
            &.{ .keep, .hide },
        ),
    );
}

fn appendBlockSeparator(out: *std.ArrayList(u8), alloc: Allocator, gap_rows: u16) !void {
    try out.appendNTimes(alloc, '\n', 1 + gap_rows);
}

pub fn blockSeparatorNewlineCount(prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
    return 1 + default_block_gap_policy.gapBetween(prev, next);
}

fn finalBlockTailNewlineCount(stored_tail_newlines: usize) u16 {
    return if (stored_tail_newlines == 0) 0 else if (stored_tail_newlines > 1) 2 else 1;
}

const RenderedBlock = struct {
    kind: TranscriptBlockKind,
    bytes: []const u8,
    stored_tail_newlines: usize,
    allocation: []const u8 = &.{},
    owned: bool = false,
    assistant_finalized_prefix_bytes: ?usize = null,

    pub fn deinit(self: RenderedBlock, alloc: Allocator) void {
        if (self.owned) alloc.free(self.allocation);
    }
};

fn deinitTestEntries(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator) void {
    for (entries.items) |*entry| entry.deinit(alloc);
    entries.deinit(alloc);
}

fn appendRawTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8, class: RawEntryClass) !void {
    const bytes = try alloc.dupe(u8, text);
    errdefer alloc.free(bytes);
    try entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = bytes, .class = class } });
}

fn appendAssistantTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8) !void {
    var segments: AssistantTurnSegments = .{};
    errdefer segments.deinit(alloc);
    try segments.text.appendSlice(alloc, text);
    try entries.append(alloc, .{ .assistant_turn = .{ .id = id, .segments = segments } });
}

fn appendSemanticNoticeTestEntry(
    entries: *std.ArrayList(TranscriptEntry),
    alloc: Allocator,
    id: u32,
    notice: types.SemanticNotice,
) !void {
    const owned = try types.dupeSemanticNotice(alloc, notice);
    errdefer types.freeSemanticNotice(alloc, owned);
    try entries.append(alloc, .{ .semantic_notice = .{
        .id = id,
        .topic = owned.topic,
        .tone = owned.tone,
        .body = owned.body,
        .visibility = owned.visibility,
        .detail = owned.detail,
        .detail_visibility = owned.detail_visibility,
    } });
}

fn appendWithoutAsciiWhitespace(out: *std.ArrayList(u8), alloc: Allocator, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        ' ', '\t', '\r', '\n' => {},
        else => try out.append(alloc, byte),
    };
}

test "semantic notice renders every tone and resets before following content" {
    const alloc = std.testing.allocator;
    const styles: Styles = .{
        .system_notice_label_style = "\x1b[35m",
        .system_notice_text_style = "\x1b[37m",
        .reset_style = "\x1b[0m",
        .notice_information_style = "\x1b[36m",
        .notice_success_style = "\x1b[32m",
        .notice_warning_style = "\x1b[33m",
        .notice_error_style = "\x1b[31m",
        .notice_cancelled_style = "\x1b[90m",
    };
    const tones = [_]types.NoticeTone{ .information, .success, .warning, .@"error", .cancelled };
    const glyph_styles = [_][]const u8{ "\x1b[36m", "\x1b[32m", "\x1b[33m", "\x1b[31m", "\x1b[90m" };
    const glyphs = [_][]const u8{ "i", "✓", "!", "✗", "⊘" };

    for (tones, glyph_styles, glyphs) |tone, glyph_style, glyph| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = "topic",
            .tone = tone,
            .body = "body",
        }, styles, 80);
        defer alloc.free(rendered);

        const expected = try alloc.print(
            "{s}\x1b[1m{s} \x1b[0m{s}\x1b[22mtopic:\x1b[0m\x1b[37m body\x1b[0m",
            .{ glyph_style, glyph, glyph_style },
        );
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "●") == null);
        try std.testing.expect(std.mem.find(u8, rendered, "[Topic]") == null);

        var feed: std.ArrayList(u8) = .empty;
        defer feed.deinit(alloc);
        try feed.appendSlice(alloc, rendered);
        try feed.append(alloc, 'Z');
        var grid = try vt_emulator.Grid.init(alloc, 40, 2);
        defer grid.deinit();
        try grid.feed(feed.items);
        const following = grid.cellAt(1, 14).?;
        try std.testing.expectEqual(@as(u21, 'Z'), following.codepoint);
        try std.testing.expect(following.style.eql(.{}));
    }
}

test "semantic notice glyph grid regression locks tone markers and lowercase topic" {
    const alloc = std.testing.allocator;
    const styles: Styles = .{
        .system_notice_label_style = "\x1b[35m",
        .system_notice_text_style = "\x1b[37m",
        .reset_style = "\x1b[0m",
        .notice_information_style = "\x1b[36m",
        .notice_success_style = "\x1b[32m",
        .notice_warning_style = "\x1b[33m",
        .notice_error_style = "\x1b[31m",
        .notice_cancelled_style = "\x1b[90m",
    };
    const cases = [_]struct {
        tone: types.NoticeTone,
        topic: []const u8,
        body: []const u8,
        row_text: []const u8,
        glyph_fg: u8,
    }{
        .{ .tone = .neutral, .topic = "session", .body = "renamed to \"custom models\"", .row_text = "» session: renamed to \"custom models\"", .glyph_fg = 5 },
        .{ .tone = .information, .topic = "background", .body = "command #7 started", .row_text = "i background: command #7 started", .glyph_fg = 6 },
        .{ .tone = .success, .topic = "update", .body = "fx has been updated to v9.9.9", .row_text = "✓ update: fx has been updated to v9.9.9", .glyph_fg = 2 },
        .{ .tone = .warning, .topic = "skills", .body = "1 discovery issue", .row_text = "! skills: 1 discovery issue", .glyph_fg = 3 },
        .{ .tone = .@"error", .topic = "session", .body = "usage: /rename <title>", .row_text = "✗ session: usage: /rename <title>", .glyph_fg = 1 },
        .{ .tone = .cancelled, .topic = "system", .body = "cancelled", .row_text = "⊘ system: cancelled", .glyph_fg = 8 },
    };

    for (cases) |case| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = case.topic,
            .tone = case.tone,
            .body = case.body,
        }, styles, 80);
        defer alloc.free(rendered);

        var grid = try vt_emulator.Grid.init(alloc, 80, 2);
        defer grid.deinit();
        try grid.feed(rendered);

        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try grid.rowTextTrimmed(1, &row);
        try std.testing.expectEqualStrings(case.row_text, row.items);

        // The glyph and its topic carry the tone color; the body is grey.
        // Columns are 1-based: glyph, space, topic cells, then the colon.
        const colon_col: u16 = @intCast(3 + case.topic.len);
        const fg_index = struct {
            fn get(cell: vt_emulator.Cell) u8 {
                return switch (cell.style.fg) {
                    .indexed => |ix| ix,
                    else => 255,
                };
            }
        }.get;
        try std.testing.expectEqual(case.glyph_fg, fg_index(grid.cellAt(1, 1).?));
        try std.testing.expectEqual(case.glyph_fg, fg_index(grid.cellAt(1, 3).?));
        try std.testing.expectEqual(case.glyph_fg, fg_index(grid.cellAt(1, colon_col).?));
        try std.testing.expectEqual(@as(u8, 7), fg_index(grid.cellAt(1, colon_col + 2).?));
    }
}

test "a notice glyph and its topic take the tone's theme slot, the glyph bold and the topic at the normal weight" {
    const alloc = std.testing.allocator;
    const styles: Styles = .{
        .system_notice_label_style = "<L>",
        .system_notice_text_style = "<T>",
        .reset_style = "<R>",
        .notice_information_style = "<I>",
        .notice_success_style = "<S>",
        .notice_warning_style = "<W>",
        .notice_error_style = "<E>",
        .notice_cancelled_style = "<C>",
    };
    const cases = [_]struct { tone: types.NoticeTone, row: []const u8 }{
        .{ .tone = .neutral, .row = "<L>\x1b[1m» <R><L>\x1b[22mauth:<R><T> connected<R>" },
        .{ .tone = .information, .row = "<I>\x1b[1mi <R><I>\x1b[22mauth:<R><T> connected<R>" },
        .{ .tone = .success, .row = "<S>\x1b[1m✓ <R><S>\x1b[22mauth:<R><T> connected<R>" },
        .{ .tone = .warning, .row = "<W>\x1b[1m! <R><W>\x1b[22mauth:<R><T> connected<R>" },
        .{ .tone = .@"error", .row = "<E>\x1b[1m✗ <R><E>\x1b[22mauth:<R><T> connected<R>" },
        .{ .tone = .cancelled, .row = "<C>\x1b[1m⊘ <R><C>\x1b[22mauth:<R><T> connected<R>" },
    };
    for (cases) |case| {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "auth", .tone = case.tone, .body = "connected" }, styles, 40);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.row, rendered);
    }

    // With no styles, as in plain output, the label gets no escape at all.
    const plain = try renderSemanticNotice(alloc, .{ .topic = "auth", .tone = .warning, .body = "connected" }, .{}, 40);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("! auth: connected", plain);
}

test "semantic notice detail renders dim on its own indented rows" {
    const alloc = std.testing.allocator;
    const styles: Styles = .{
        .system_notice_label_style = "<L>",
        .system_notice_text_style = "<T>",
        .dim_style = "<D>",
        .reset_style = "<R>",
    };
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .neutral,
        .body = "Using Vercel team Acme (acme).",
        .detail = "Get more tokens with a pass",
    }, styles, 20);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(
        "<L>\x1b[1m» <R><T>Using Vercel team<R>\n  <T>Acme (acme).<R>\n  <D>Get more tokens<R>\n  <D>with a pass<R>",
        rendered,
    );

    const plain = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .neutral,
        .body = "Using Vercel team Acme (acme).",
    }, styles, 80);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "<D>") == null);
    try std.testing.expect(std.mem.find(u8, plain, "\n") == null);
}

test "a full-only notice detail shows only in the full transcript" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendSemanticNoticeTestEntry(&entries, alloc, 1, .{
        .topic = "",
        .tone = .warning,
        .body = "Gemini request failed.",
        .detail = "HTTP 400",
        .detail_visibility = .full_only,
    });
    const entry = entries.items[0];

    const compact = try renderEntryToBlockForPresentation(alloc, entry, 80, .{}, .compact);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "HTTP 400") == null);

    const full = try renderEntryToBlockForPresentation(alloc, entry, 80, .{}, .full);
    defer full.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, full.bytes, "HTTP 400") != null);
}

test "a warning notice leads with the status line's warning sign" {
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "x",
    }, .{}, 80);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "! "));
}

test "semantic notice topics never render the tool-activity bullet or forced capitalization" {
    const alloc = std.testing.allocator;
    for ([_]types.NoticeTone{ .neutral, .information, .success, .warning, .@"error", .cancelled }) |tone| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = "mcp",
            .tone = tone,
            .body = "body",
        }, .{}, 80);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "●") == null);
        try std.testing.expect(std.mem.find(u8, rendered, "Mcp") == null);
        try std.testing.expect(std.mem.find(u8, rendered, "mcp:") != null);
    }
}

test "semantic notice keeps an OSC 8 target hidden, clickable, and underlined" {
    const alloc = std.testing.allocator;
    const url = "https://fx.sh/feedback";
    const body = try alloc.print(
        "\x1b]8;;{s}\x1b\\Open feedback form\x1b]8;;\x1b\\.",
        .{url},
    );
    defer alloc.free(body);
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "feedback",
        .tone = .neutral,
        .body = body,
    }, .{}, 120);
    defer alloc.free(rendered);

    var grid = try vt_emulator.Grid.init(alloc, 120, 2);
    defer grid.deinit();
    try grid.feed(rendered);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try grid.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("» feedback: Open feedback form.", row.items);

    const link_cell = grid.cellAt(1, 13).?;
    try std.testing.expectEqual(@as(u21, 'O'), link_cell.codepoint);
    try std.testing.expect(link_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(link_cell.style.hyperlink_id).?);
    try std.testing.expect(grid.cellAt(1, 31).?.style.eql(.{}));
    try expectUnderlinedExactlyWhereLinked(&grid);

    var narrow_grid = try vt_emulator.Grid.init(alloc, 9, 16);
    defer narrow_grid.deinit();
    const narrow = try renderSemanticNotice(alloc, .{
        .topic = "feedback",
        .tone = .neutral,
        .body = body,
    }, .{}, 9);
    defer alloc.free(narrow);
    try narrow_grid.feed(narrow);

    var linked_text: std.ArrayList(u8) = .empty;
    defer linked_text.deinit(alloc);
    for (1..narrow_grid.rows + 1) |row_index| {
        for (1..narrow_grid.cols + 1) |col_index| {
            const cell = narrow_grid.cellAt(@intCast(row_index), @intCast(col_index)).?;
            if (cell.style.hyperlink_id == 0) continue;
            try std.testing.expect(col_index > 2);
            try std.testing.expectEqualStrings(url, narrow_grid.hyperlinkUrl(cell.style.hyperlink_id).?);
            try linked_text.append(alloc, @intCast(cell.codepoint));
        }
    }
    try std.testing.expectEqualStrings("Openfeedback form", linked_text.items);
    // Each row a link wraps onto is underlined too, and nothing after it.
    try expectUnderlinedExactlyWhereLinked(&narrow_grid);
    try std.testing.expect(narrow_grid.current_style.eql(.{}));
}

test "a notice link stays underlined after a style reset in its text" {
    const alloc = std.testing.allocator;
    const a = link_rows.test_link_a;
    const close = link_rows.link_close;
    const texts = [_][]const u8{
        "oo" ++ a ++ "\x1b[0maaaa" ++ close,
        "oo" ++ a ++ "aa\x1b[0maa" ++ close ++ " oo",
        "oo" ++ a ++ "aa\x1b[maa" ++ close,
        "oo" ++ a ++ "aa\x1b[24maa" ++ close,
        "oo" ++ a ++ "aa\x1b[0;1maa\x1b[22m" ++ close,
        "oo" ++ a ++ "aa\x1b[4:0maa" ++ close,
        // The reset on the row the link wraps onto.
        "oo " ++ a ++ "aaaaaaaaaaaaaaa aa\x1b[0maaa" ++ close,
        // A reset right before the close leaves the text after it plain.
        "oo" ++ a ++ "aaaa\x1b[0m" ++ close ++ " oo",
    };
    for (texts) |text| for (notice_link_test_styles) |styles| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        const notice = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = text }, styles, 20);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        try link_rows.expectRowsLinkTheirOwnText(notice);
        try link_rows.expectCellsLinkedAsTheirText(alloc, notice, 20, .{ .underlined = true });
    };
}

const bare_notice_url = "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway%2Fbudgets%3Fdimension%3Duser&title=AI+Gateway+Budgets+%26+Spend";
const bare_notice_body = "To keep sending requests, raise the budget in AI Gateway Budgets & Spend (" ++ bare_notice_url ++ ").";

fn noticeGridText(alloc: Allocator, grid: *const vt_emulator.Grid) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (1..grid.rows + 1) |row_index| {
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try grid.rowTextTrimmed(@intCast(row_index), &row);
        try text.appendSlice(alloc, row.items);
        try text.append(alloc, '\n');
    }
    return text.toOwnedSlice(alloc);
}

/// Expects the linked cells to read `text`, with every linked cell pointing at `url`.
fn expectLinkedText(alloc: Allocator, grid: *const vt_emulator.Grid, text: []const u8, url: []const u8) !void {
    var linked: std.ArrayList(u8) = .empty;
    defer linked.deinit(alloc);
    for (1..grid.rows + 1) |row_index| {
        for (1..grid.cols + 1) |col_index| {
            const cell = grid.cellAt(@intCast(row_index), @intCast(col_index)).?;
            if (cell.style.hyperlink_id == 0) continue;
            try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(cell.style.hyperlink_id).?);
            try linked.append(alloc, @intCast(cell.codepoint));
        }
    }
    try std.testing.expectEqualStrings(text, linked.items);
}

fn gridFirstRowText(alloc: Allocator, grid: *const vt_emulator.Grid) ![]u8 {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try grid.rowTextTrimmed(1, &row);
    return row.toOwnedSlice(alloc);
}

test "a notice links a bare URL under its host and never breaks it" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 60, 80, 120 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = "",
            .tone = .warning,
            .body = bare_notice_body,
        }, .{}, cols);
        defer alloc.free(rendered);

        var grid = try vt_emulator.Grid.init(alloc, cols, 8);
        defer grid.deinit();
        try grid.feed(rendered);
        const text = try noticeGridText(alloc, &grid);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "(vercel.com).") != null);
        try std.testing.expect(std.mem.find(u8, text, "https://") == null);
        try expectLinkedText(alloc, &grid, "vercel.com", bare_notice_url);
        try expectUnderlinedExactlyWhereLinked(&grid);
    }
}

test "the full transcript shows a notice link's whole URL" {
    const alloc = std.testing.allocator;
    const wide = try renderSemanticNoticeForPresentation(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = bare_notice_body,
    }, .{}, 200, .full);
    defer alloc.free(wide);
    var wide_grid = try vt_emulator.Grid.init(alloc, 200, 4);
    defer wide_grid.deinit();
    try wide_grid.feed(wide);
    const wide_text = try noticeGridText(alloc, &wide_grid);
    defer alloc.free(wide_text);
    try std.testing.expect(std.mem.find(u8, wide_text, bare_notice_url) != null);

    const narrow = try renderSemanticNoticeForPresentation(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = bare_notice_body,
    }, .{}, 60, .full);
    defer alloc.free(narrow);
    var narrow_grid = try vt_emulator.Grid.init(alloc, 60, 12);
    defer narrow_grid.deinit();
    try narrow_grid.feed(narrow);
    const narrow_text = try noticeGridText(alloc, &narrow_grid);
    defer alloc.free(narrow_text);
    var found_url_row = false;
    var lines = std.mem.splitScalar(u8, narrow_text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(!std.mem.endsWith(u8, line, "vercel.com/"));
        if (std.mem.find(u8, line, "https://") == null) continue;
        found_url_row = true;
        try std.testing.expect(std.mem.startsWith(u8, line, "  (https://vercel.com/d?to="));
    }
    try std.testing.expect(found_url_row);
}

test "a labeled notice link shows its URL only in the full transcript" {
    const alloc = std.testing.allocator;
    const body = "\x1b]8;;https://fx.sh/token-pass\x1b\\Subscribe to Token Pass\x1b]8;;\x1b\\";

    const compact = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = body,
    }, .{}, 120);
    defer alloc.free(compact);
    var compact_grid = try vt_emulator.Grid.init(alloc, 120, 2);
    defer compact_grid.deinit();
    try compact_grid.feed(compact);
    const compact_row = try gridFirstRowText(alloc, &compact_grid);
    defer alloc.free(compact_row);
    try std.testing.expectEqualStrings("! Subscribe to Token Pass", compact_row);
    try expectLinkedText(alloc, &compact_grid, "Subscribe to Token Pass", "https://fx.sh/token-pass");

    const full = try renderSemanticNoticeForPresentation(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = body,
    }, .{}, 120, .full);
    defer alloc.free(full);
    var full_grid = try vt_emulator.Grid.init(alloc, 120, 2);
    defer full_grid.deinit();
    try full_grid.feed(full);
    const full_row = try gridFirstRowText(alloc, &full_grid);
    defer alloc.free(full_row);
    try std.testing.expectEqualStrings("! Subscribe to Token Pass (https://fx.sh/token-pass)", full_row);
}

test "a notice row that breaks after a slash keeps the end right after it" {
    // An end right after a `/` break point stays on its row, so no reset on
    // the next row undoes the style that row starts with.
    const text = "aaaa/\x1b[0mbbbbbbbb";
    const line = scanNoticeLine(text, 0, 8, false, null);
    try std.testing.expectEqualStrings("aaaa/\x1b[0m", text[0..line.end]);
    try std.testing.expectEqualStrings("bbbbbbbb", text[line.next..]);
    // An opener there still goes to the next row with its word.
    const opened = "aaaa/\x1b[1mbbbbbbbb";
    const opened_line = scanNoticeLine(opened, 0, 8, false, null);
    try std.testing.expectEqualStrings("aaaa/", opened[0..opened_line.end]);
}

test "a notice row that breaks at a space leaves an opener before it to the next row" {
    // The opener does not stay at the end of the row before the space, where
    // it would open and close an empty link.
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const text = "aaaa" ++ link ++ " bbbb" ++ close;
    const line = scanNoticeLine(text, 0, 6, false, null);
    try std.testing.expectEqualStrings("aaaa", text[0..line.end]);
    try std.testing.expectEqualStrings("bbbb" ++ close, text[line.next..]);

    // Rendered, the first row holds no link, and the next row links its word.
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = text ++ " cc",
    }, .{}, 6);
    defer alloc.free(rendered);
    link_rows.expectRowsLinkTheirOwnText(rendered) catch |err| {
        std.debug.print("rows: {s}\n", .{rendered});
        return err;
    };
    const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, 6, 4);
    defer grid.deinit();
    try grid.feed(fed);
    var linked: usize = 0;
    var row: u16 = 1;
    while (row <= 4) : (row += 1) {
        var col: u16 = 1;
        while (col <= 6) : (col += 1) {
            const cell = grid.cellAt(row, col).?;
            if (cell.style.hyperlink_id == 0) continue;
            linked += 1;
            try std.testing.expectEqual(@as(u21, 'b'), cell.codepoint);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), linked);
}

/// The plain notice styles and the TUI's, which each notice-link test renders its notice in.
const notice_link_test_styles = [_]Styles{
    .{},
    // A label style of its own, as the TUI's (`shellStyles`), so a style the
    // label writes where it should not shows.
    .{ .system_notice_text_style = "\x1b[38;5;250m", .notice_information_style = "\x1b[36m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" },
};

/// Renders a warning notice of `body` in `styles` at 20 columns and checks
/// its link: each row links only text of its own (`link_rows.expectRowsLinkTheirOwnText`),
/// and on a VT grid the six linked cells are letters from `a` to `f` and the
/// only underlined ones. Returns the rendered notice, which the caller owns.
fn expectNoticeLinksAtoF(alloc: Allocator, styles: Styles, body: []const u8) ![]u8 {
    const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = body }, styles, 20);
    errdefer alloc.free(rendered);
    errdefer std.debug.print("rows: {any}\n", .{rendered});
    try link_rows.expectRowsLinkTheirOwnText(rendered);
    const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, 20, 6);
    defer grid.deinit();
    try grid.feed(fed);
    var linked: usize = 0;
    for (1..7) |row| for (1..21) |col| {
        const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
        if (cell.style.hyperlink_id == 0) continue;
        linked += 1;
        try std.testing.expect(cell.codepoint >= 'a' and cell.codepoint <= 'f');
    };
    try std.testing.expectEqual(@as(usize, 6), linked);
    try expectUnderlinedExactlyWhereLinked(&grid);
    return rendered;
}

test "a blank line inside a notice's link opens no link on its row" {
    // The blank row does not open the link again with nothing after it, an
    // empty link, and does not turn the link's underline on, so the next
    // row's indent is not underlined.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for (notice_link_test_styles) |styles| {
        const rendered = try expectNoticeLinksAtoF(alloc, styles, link ++ "abc\n\ndef" ++ close);
        defer alloc.free(rendered);
        // Only the two rows with the link's text turn its underline on and off.
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, notice_link_underline));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, notice_link_underline_off));
    }
}

test "a notice row that resets and opens another link underlines that link's text" {
    // The row's own reset does not take the underline from the second link,
    // so its text is underlined as well as linked.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const other = "\x1b]8;;https://b.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for (notice_link_test_styles) |styles| {
        alloc.free(try expectNoticeLinksAtoF(alloc, styles, link ++ "abc\n\x1b[0m" ++ other ++ "def" ++ close));
    }
}

test "a notice's rows after a link's close take back no underline its text turned on" {
    const alloc = std.testing.allocator;
    const a = link_rows.test_link_a;
    const b = link_rows.test_link_b;
    const close = link_rows.link_close;
    const texts = [_][]const u8{
        "oo" ++ a ++ "aa\x1b[4maa" ++ close ++ " oooo oooo oooo oooo oooo",
        a ++ "\x1b[4maaaa" ++ close ++ " oo oo oo oo oo oo oo oo oo",
        "oo " ++ a ++ "aaaa aa\x1b[1;4maaaa aaaa" ++ close ++ " oooo oooo oooo",
        // The colon form of the underline, a curly one here.
        "oo " ++ a ++ "aaaa aa\x1b[4:3maaaa aaaa" ++ close ++ " oooo oooo oooo",
        a ++ "\x1b[4maa" ++ close ++ " oooo " ++ b ++ "bb" ++ close ++ " oooo oooo oooo",
        // The row breaks at the space before the
        // underline, so the next row starts with it and the link's close,
        // which that row leaves out, as it holds no link.
        "oo " ++ a ++ "aaaaa \x1b[4m" ++ close ++ "oooooooo",
        // The underline on the row before, so the row of the close takes it
        // back with the styles the text carried.
        "oo " ++ a ++ "aaaa\x1b[4maaaa " ++ close ++ "oooooooo",
    };
    for (texts) |text| for (notice_link_test_styles) |styles| for ([_]u16{ 8, 10, 12, 20, 40 }) |cols| {
        errdefer std.debug.print("text {f} at {d} columns\n", .{ std.zig.fmtString(text), cols });
        const notice = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = text }, styles, cols);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        try link_rows.expectRowsLinkTheirOwnText(notice);
        try link_rows.expectCellsLinkedAsTheirText(alloc, notice, cols, .{ .underlined = true, .linked_spaces = true });
    };
}

test "a notice's close that closes no link leaves the text's own underline on" {
    const alloc = std.testing.allocator;
    const a = link_rows.test_link_a;
    const close = link_rows.link_close;
    const Case = struct {
        topic: []const u8 = "",
        body: []const u8,
        cols: u16,
        /// The letters of the body, all underlined.
        letters: []const u8,
    };
    const cases = [_]Case{
        .{ .body = "\x1b[4mhello" ++ close ++ " world oooo oooo", .cols = 14, .letters = "helowrd" },
        .{ .body = a ++ "aa" ++ close ++ " \x1b[4mhello" ++ close ++ " world oooo", .cols = 16, .letters = "ahelowrd" },
        .{ .body = a ++ "aaa\n" ++ close ++ "\x1b[4mbbb" ++ close ++ "ccc oooo", .cols = 12, .letters = "abco" },
        .{ .topic = "t" ++ a ++ "x", .body = "\x1b[4mhello" ++ close ++ " world oooo", .cols = 18, .letters = "helowrd" },
    };
    for (cases) |case| for (notice_link_test_styles) |styles| for ([_]u16{ case.cols, 9, 12, 40 }) |cols| {
        errdefer std.debug.print("topic {f} body {f} at {d} columns\n", .{ std.zig.fmtString(case.topic), std.zig.fmtString(case.body), cols });
        const notice = try renderSemanticNotice(alloc, .{ .topic = case.topic, .tone = .warning, .body = case.body }, styles, cols);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        try link_rows.expectRowsLinkTheirOwnText(notice);
        const fed = try std.mem.replaceOwned(u8, alloc, notice, "\n", "\r\n");
        defer alloc.free(fed);
        const rows: u16 = @intCast(std.mem.count(u8, notice, "\n") + 2);
        var grid = try vt_emulator.Grid.init(alloc, cols, rows);
        defer grid.deinit();
        try grid.feed(fed);
        for (1..@as(usize, rows) + 1) |row| for (1..@as(usize, cols) + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            errdefer std.debug.print("cell {d}:{d} '{u}'\n", .{ row, col, cell.codepoint });
            // The glyph and the indent before the text take no underline.
            if (col <= 2) try std.testing.expect(!cell.style.flags.underline);
            if (cell.codepoint > 0x7f or std.mem.findScalar(u8, case.letters, @intCast(cell.codepoint)) == null) continue;
            try std.testing.expect(cell.style.flags.underline);
            const want: []const u8 = if (cell.codepoint == 'a') "https://a.example" else "no link";
            try std.testing.expectEqualStrings(want, grid.hyperlinkUrl(cell.style.hyperlink_id) orelse "no link");
        };
    };
}

// A styled link writes the underline once for
// each row it takes, where the row opens it, and after no style of its text.
test "a notice link turns its underline on only where a row opens it" {
    const alloc = std.testing.allocator;
    const a = link_rows.test_link_a;
    const close = link_rows.link_close;
    const text = "oo" ++ a ++ "a\x1b[1ma\x1b[22ma\x1b[31maaaa\x1b[39maaaa aaaa\x1b[2maa" ++ close ++ " oo";
    for (notice_link_test_styles) |styles| for ([_]u16{ 8, 12, 40 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        const notice = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = text }, styles, cols);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        // Each row that holds the link's text opens the link.
        const linked_rows = std.mem.count(u8, notice, a);
        try std.testing.expect(linked_rows > 0);
        try std.testing.expectEqual(linked_rows, std.mem.count(u8, notice, notice_link_underline));
    };
}

test "a notice row of only zero-width characters inside a link opens no link" {
    // The row has bytes after the sequences at its start, but it draws
    // nothing in the link, so it does not open the link again.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for ([_][]const u8{
        link ++ "abc\n\u{200b}\ndef" ++ close,
        link ++ "abc\n\x1b[1m\u{200b}\u{0301}\ndef" ++ close,
    }) |body| for (notice_link_test_styles) |styles| {
        alloc.free(try expectNoticeLinksAtoF(alloc, styles, body));
    };
}

// A link opened after the row's last
// cell, with only a zero-width character after it, writes no link, and its
// close at the next row's start still ends the underline the text turned on
// before the link.
test "a notice link opened after a row's last cell links nothing, and its close ends the text's underline" {
    const alloc = std.testing.allocator;
    const body = "\x1b[4moo" ++ link_rows.test_link_a ++ "\u{200b}\n" ++ link_rows.link_close ++ "oooo oooo";
    for (notice_link_test_styles) |styles| for ([_]u16{ 8, 12, 20, 40 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        const notice = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = body }, styles, cols);
        defer alloc.free(notice);
        errdefer std.debug.print("notice rows {f}\n", .{std.zig.fmtString(notice)});
        try link_rows.expectRowsLinkTheirOwnText(notice);
        const fed = try std.mem.replaceOwned(u8, alloc, notice, "\n", "\r\n");
        defer alloc.free(fed);
        const rows: u16 = @intCast(std.mem.count(u8, notice, "\n") + 2);
        var grid = try vt_emulator.Grid.init(alloc, cols, rows);
        defer grid.deinit();
        try grid.feed(fed);
        // The first two letters, before the link, are underlined, and the
        // eight after its close are not. No cell is linked.
        var letters: usize = 0;
        for (1..@as(usize, rows) + 1) |row| for (1..@as(usize, cols) + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            errdefer std.debug.print("cell {d}:{d}\n", .{ row, col });
            try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
            if (cell.codepoint != 'o') {
                try std.testing.expect(!cell.style.flags.underline);
                continue;
            }
            try std.testing.expectEqual(letters < 2, cell.style.flags.underline);
            letters += 1;
        };
        try std.testing.expectEqual(@as(usize, 10), letters);
    };
}

test "a notice's link links only its text across rows of only sequences, several blank lines, and CRLF line ends" {
    // The rows that draw nothing in the
    // link, in the plain styles and the TUI's.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for ([_][]const u8{
        link ++ "abc\n\x1b[1m\ndef" ++ close,
        link ++ "abc\n\n\n\ndef" ++ close,
        link ++ "abc\r\n\r\ndef" ++ close,
        link ++ "abc\r\n\x1b[1m\r\ndef" ++ close,
    }) |body| for (notice_link_test_styles) |styles| {
        alloc.free(try expectNoticeLinksAtoF(alloc, styles, body));
    };
}

test "a notice row cut inside a word leaves the sequences before the cut to the next row" {
    // The scan keeps no link opener right before a character that does not
    // fit on the row, where it would open and close an empty link at the
    // row's end.
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const at_cut = scanNoticeLine("aaaa" ++ link ++ "bbbb" ++ close, 0, 4, false, null);
    try std.testing.expectEqual(@as(usize, 4), at_cut.end);
    try std.testing.expectEqual(@as(usize, 4), at_cut.next);
    // A zero-width mark after the sequences marks the character before
    // them, so they stay with it.
    const marked = "aa\x1b[1m\u{0301}";
    const mark = scanNoticeLine(marked ++ "bb", 0, 2, false, null);
    try std.testing.expectEqual(marked.len, mark.end);
    // A row with nothing on it yet takes its first character with the
    // sequences before it, so no row holds only an opener.
    const first = scanNoticeLine(link ++ "\u{6f22}x", 0, 1, false, null);
    try std.testing.expectEqual((link ++ "\u{6f22}").len, first.end);

    // Rendered, the row before the link holds no link at all.
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "aaaaaaaa" ++ link ++ "bbbb" ++ close,
    }, .{}, 10);
    defer alloc.free(rendered);
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    var linked_rows: usize = 0;
    while (rows.next()) |row| {
        if (std.mem.find(u8, row, "\x1b]8;") == null) continue;
        linked_rows += 1;
        try std.testing.expect(std.mem.find(u8, row, "bbbb") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), linked_rows);
}

test "a link close or a style reset right before a notice row cut stays on the row it ends" {
    // The scan does not leave every sequence before a cut to the next row,
    // so a link that ends right at the edge does not open again on the next
    // row with no text, and no reset there undoes the style that row starts
    // with.
    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };

    // `/feedback`'s notice at 24 columns: the address ends at the row's edge.
    const opened = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = "Opened https://fx.sh/feedback." }, styles, 24);
    defer alloc.free(opened);
    var rows = std.mem.splitScalar(u8, opened, '\n');
    var linked_rows: usize = 0;
    while (rows.next()) |row| {
        if (std.mem.find(u8, row, "\x1b]8;;https") == null) continue;
        linked_rows += 1;
        var grid = try vt_emulator.Grid.init(alloc, 24, 1);
        defer grid.deinit();
        try grid.feed(row);
        var linked_cells: usize = 0;
        var col: u16 = 1;
        while (col <= 24) : (col += 1) {
            if (grid.cellAt(1, col).?.style.hyperlink_id != 0) linked_cells += 1;
        }
        try std.testing.expect(linked_cells > 0);
    }
    try std.testing.expectEqual(@as(usize, 1), linked_rows);

    // A reset right before the cut, in the body and in the detail: the next
    // row's text keeps the notice's color, or the detail's dim. A reset in
    // another form the terminal reads the same way, and a close with no link
    // open before a reset, stay on the row too.
    for ([_][]const u8{
        "aaaa\x1b[1mbbbb\x1b[0mcccc",
        "aaaa\x1b[1mbbbb\x1b[00mcccc",
        "aaaa\x1b[1mbbbb\x1b[38;0mcccc",
        "aaaa\x1b[1mbbbb\x1b[38;mcccc",
        "aaaa\x1b[1mbbbb\x1b]8;;\x1b\\\x1b[0mcccc",
        // A 38 or a 48 after a reset, or with too few
        // parameters, sets no color, so these end styles too.
        "aaaa\x1b[1mbbbb\x1b[0;38mcccc",
        "aaaa\x1b[1mbbbb\x1b[0;48mcccc",
        "aaaa\x1b[1mbbbb\x1b[38;2;0;0mcccc",
        "aaaa\x1b[1mbbbb\x1b[38;2;0mcccc",
    }) |text| for ([_]bool{ false, true }) |in_detail| {
        errdefer std.debug.print("text {s} in_detail {}\n", .{ text, in_detail });
        const notice: types.SemanticNotice = if (in_detail)
            .{ .topic = "", .tone = .neutral, .body = "x", .detail = text }
        else
            .{ .topic = "", .tone = .neutral, .body = text };
        const rendered = try renderSemanticNotice(alloc, notice, styles, 10);
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        var checked: usize = 0;
        while (lines.next()) |line| {
            var grid = try vt_emulator.Grid.init(alloc, 10, 1);
            defer grid.deinit();
            try grid.feed(line);
            var col: u16 = 1;
            while (col <= 10) : (col += 1) {
                const cell = grid.cellAt(1, col).?;
                if (cell.codepoint != 'c') continue;
                checked += 1;
                if (in_detail) try std.testing.expect(cell.style.flags.dim) else try std.testing.expect(cell.style.fg.eql(.{ .indexed = 250 }));
            }
        }
        try std.testing.expectEqual(@as(usize, 4), checked);
    };
}

test "a notice row opens its link again only when the sequences it starts with keep it" {
    // A style that opens and then the link's close before the cut do not
    // open the link again on the next row only to close it at once.
    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
    const opener = "\x1b]8;;https://x.example\x1b\\";
    const body = "see " ++ opener ++ "abcdefghijklmnop\x1b[1m" ++ notice_osc8_close ++ "QRSTUVWXYZ";
    var cols: u16 = 4;
    while (cols <= 40) : (cols += 1) {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = body }, styles, cols);
        defer alloc.free(rendered);
        errdefer std.debug.print("cols {d}: {s}\n", .{ cols, rendered });
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        var linked: usize = 0;
        while (rows.next()) |row| {
            var at: usize = 0;
            while (std.mem.findPos(u8, row, at, opener)) |open| {
                const inside = open + opener.len;
                const close = std.mem.findPos(u8, row, inside, notice_osc8_close) orelse row.len;
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row[inside..close]) > 0);
                at = inside;
            }
            var grid = try vt_emulator.Grid.init(alloc, cols, 1);
            defer grid.deinit();
            try grid.feed(row);
            var col: u16 = 1;
            while (col <= cols) : (col += 1) {
                const cell = grid.cellAt(1, col).?;
                if (cell.style.hyperlink_id == 0) continue;
                linked += 1;
                try std.testing.expect(cell.codepoint >= 'a' and cell.codepoint <= 'p');
            }
        }
        // Every linked letter is linked, and nothing after the close.
        try std.testing.expectEqual(@as(usize, 16), linked);
    }
}

test "a notice row that starts with an end before a character too wide for it is not blank" {
    // An end starts no run, so at one column a row that starts with one
    // before a wide character is not cut right after it into a blank row.
    const reset_first = scanNoticeLine("\x1b[0m\u{6f22}x", 0, 1, false, null);
    try std.testing.expectEqual(("\x1b[0m\u{6f22}").len, reset_first.end);
    // The end right after that character ends what it
    // drew, so it stays on its row, and the next row keeps the notice color.
    const reset_after = scanNoticeLine("\x1b[1m\u{6f22}\x1b[0ma", 0, 1, false, null);
    try std.testing.expectEqual(("\x1b[1m\u{6f22}\x1b[0m").len, reset_after.end);
    // A mark on that character, and the end after the
    // mark, stay with it too, and a line break after the end draws no blank
    // row.
    const mark_after = scanNoticeLine("\x1b[1m\u{6f22}\u{0301}\x1b[0ma", 0, 1, false, null);
    try std.testing.expectEqual(("\x1b[1m\u{6f22}\u{0301}\x1b[0m").len, mark_after.end);
    const break_after = scanNoticeLine("\x1b[1m\u{6f22}\x1b[0m\na", 0, 1, false, null);
    try std.testing.expectEqual(("\x1b[1m\u{6f22}\x1b[0m").len, break_after.end);
    try std.testing.expectEqual(("\x1b[1m\u{6f22}\x1b[0m\n").len, break_after.next);
    for ([_][]const u8{ "\x1b[1m\u{6f22}\x1b[0ma", "\x1b[1m\u{6f22}\u{0301}\x1b[0ma" }) |body| {
        errdefer std.debug.print("body {s}\n", .{body});
        const narrow_styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
        const rendered = try renderSemanticNotice(std.testing.allocator, .{ .topic = "", .tone = .neutral, .body = body }, narrow_styles, 1);
        defer std.testing.allocator.free(rendered);
        var a_cells: usize = 0;
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            var grid = try vt_emulator.Grid.init(std.testing.allocator, 1, 1);
            defer grid.deinit();
            try grid.feed(line);
            const cell = grid.cellAt(1, 1).?;
            if (cell.codepoint != 'a') continue;
            a_cells += 1;
            try std.testing.expect(cell.style.fg.eql(.{ .indexed = 250 }));
        }
        try std.testing.expectEqual(@as(usize, 1), a_cells);
    }

    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
    const opener = "\x1b]8;;https://x.example\x1b\\";
    for ([_][]const u8{
        "\x1b[0m\u{6f22}",
        "a\x1b[0m\u{6f22}",
        notice_osc8_close ++ "\u{6f22}",
        opener ++ "a" ++ notice_osc8_close ++ "\u{6f22}",
        "a\u{0301}\x1b[0m\u{6f22}b",
        opener ++ "\u{6f22}\u{0301}" ++ notice_osc8_close ++ "a",
        "\x1b[1m\u{6f22}\x1b[0m\na",
    }) |body| for ([_]u16{ 1, 2 }) |cols| {
        errdefer std.debug.print("body {s} at {d} columns\n", .{ body, cols });
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = body }, styles, cols);
        defer alloc.free(rendered);
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) > 0);
            // No row opens the link with no text after it.
            const last = std.mem.findLast(u8, row, opener) orelse continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row[last + opener.len ..]) > 0);
        }
    };
}

test "a notice row keeps a color whose mode has a leading zero" {
    // The mode is read by value, not as text, so `38;05;0` is no end, and
    // the next row keeps the color.
    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
    const Case = struct { color: []const u8, fg: ?vt_emulator.Color = null, bg: ?vt_emulator.Color = null };
    for ([_]Case{
        .{ .color = "\x1b[38;05;0m", .fg = .{ .indexed = 0 } },
        .{ .color = "\x1b[38;02;255;0;0m", .fg = .{ .rgb = .{ .r = 255, .g = 0, .b = 0 } } },
        .{ .color = "\x1b[48;05;0m", .bg = .{ .indexed = 0 } },
    }) |case| {
        errdefer std.debug.print("color {s}\n", .{case.color[1..]});
        const body = try std.mem.concat(alloc, u8, &.{ "aaaa", case.color, "bbbb" });
        defer alloc.free(body);
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = body }, styles, 6);
        defer alloc.free(rendered);
        var b_cells: usize = 0;
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            var grid = try vt_emulator.Grid.init(alloc, 6, 1);
            defer grid.deinit();
            try grid.feed(line);
            var col: u16 = 1;
            while (col <= 6) : (col += 1) {
                const cell = grid.cellAt(1, col).?;
                if (cell.codepoint != 'b') continue;
                b_cells += 1;
                if (case.fg) |fg| try std.testing.expect(cell.style.fg.eql(fg));
                if (case.bg) |bg| try std.testing.expect(cell.style.bg.eql(bg));
            }
        }
        try std.testing.expectEqual(@as(usize, 4), b_cells);
    }
}

test "a notice row keeps its color after a reset that follows a mode with a colon" {
    // The `5:1` of `38;5:1;0` is not the 5 of `38;5;N`, so the reset after
    // it is no color index, and the text on the next row keeps the notice
    // color.
    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
    for ([_][]const u8{ "\x1b[38;5:1;0m", "\x1b[38;2:1;0;0;0m" }) |reset| {
        errdefer std.debug.print("reset {s}\n", .{reset[1..]});
        const body = try std.mem.concat(alloc, u8, &.{ "aaaa\x1b[1mbbbb", reset, "cccc" });
        defer alloc.free(body);
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = body }, styles, 10);
        defer alloc.free(rendered);
        var c_cells: usize = 0;
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            var grid = try vt_emulator.Grid.init(alloc, 10, 1);
            defer grid.deinit();
            try grid.feed(line);
            var col: u16 = 1;
            while (col <= 10) : (col += 1) {
                const cell = grid.cellAt(1, col).?;
                if (cell.codepoint != 'c') continue;
                c_cells += 1;
                try std.testing.expect(cell.style.fg.eql(.{ .indexed = 250 }));
            }
        }
        try std.testing.expectEqual(@as(usize, 4), c_cells);
    }
}

test "an SGR ends styles when it resets them or only turns them off" {
    for ([_][]const u8{ "\x1b[0m", "\x1b[m", "\x1b[1;0m", "\x1b[0;22m", "\x1b[22m", "\x1b[24;39m", "\x1b[49m", "\x1b[59m", "\x1b[0;59m" }) |sequence| {
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // The terminal engine reads parameters by value, an
    // empty one as 0, and a 38 with no `5` or `2` after it alone, so each of
    // these resets.
    for ([_][]const u8{ "\x1b[00m", "\x1b[022m", "\x1b[;m", "\x1b[38;0m", "\x1b[38;m", "\x1b[48;0;0m", "\x1b[38;5;1;0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // A 38 or a 48 that too few parameters follow is
    // the introducer alone, which sets no color, as the engine reads it, so
    // each of these ends styles.
    for ([_][]const u8{ "\x1b[0;38m", "\x1b[0;48m", "\x1b[38m", "\x1b[38;2;0;0m", "\x1b[38;2;0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // A mode with a colon is no `5` or `2` that takes
    // the parameters after it, so the 0 after it resets, as tmux reads it.
    for ([_][]const u8{ "\x1b[38;5:1;0m", "\x1b[38;2:1;0;0;0m", "\x1b[48;5:1;0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // An operand with a colon is no semicolon operand
    // either, so the 38 or 48 before it takes none, and the 0 after the
    // colon group resets, as tmux 3.6 and `theme.semicolonColorOperands`
    // read it.
    for ([_][]const u8{ "\x1b[38;2;1:2;0;0m", "\x1b[48;2;0;0:1;0m", "\x1b[38;5;1:0;0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // There the 38 or 58 takes no operands, so the parameters after it count
    // on their own: the 5 turns on blink, the `2;1;2` dim and bold, and the
    // colon group resets nothing.
    for ([_][]const u8{ "\x1b[38;5;1:0m", "\x1b[58;2;1;2;3:4m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(!sgrEndsStyles(sequence));
    }
    // A colon group is not read by the value before its colon, so `0:1` and
    // `:1` do not reset the styles the parameters before them started. tmux
    // 3.6 reads them as nothing.
    for ([_][]const u8{
        "\x1b[38;2;1;2;0:1m",
        "\x1b[48;2;1;2;0:1m",
        "\x1b[58;2;1;2;0:1m",
        "\x1b[38;2;1;2;:1m",
        "\x1b[48;2;1;2;:1m",
        "\x1b[38;5;0:1m",
        "\x1b[1;0:1m",
        "\x1b[1;:m",
    }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(!sgrEndsStyles(sequence));
    }
    // `4:0` ends an underline, so it ends styles, as a 24 does.
    for ([_][]const u8{ "\x1b[4:0m", "\x1b[0;4:0m", "\x1b[1;0;4:0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(sgrEndsStyles(sequence));
    }
    // A private marker makes it no SGR. A 38 that too few parameters follow
    // sets no color, but the parameters after it count on their own, so the
    // 5 of `38;5` turns on blink. A color in the colon form, or a parameter
    // fx does not know, starts something too.
    for ([_][]const u8{ "\x1b[>4;0m", "\x1b[?0m", "\x1b[38;5m", "\x1b[38;2;1m", "\x1b[38:5:0m", "\x1b[99999m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(!sgrEndsStyles(sequence));
    }
    // A style after the reset starts again, and a color's own 0, as in
    // black, is no reset.
    for ([_][]const u8{ "\x1b[0;1m", "\x1b[0;38;5;1m", "\x1b[1m", "\x1b[38;5;0m", "\x1b[48;2;0;0;0m", "\x1b[22;1m", "\x1b]8;;\x1b\\", "\x1b[0K" }) |sequence| {
        try std.testing.expect(!sgrEndsStyles(sequence));
    }
    // The mode is read by value, so a leading zero
    // still names the color's form.
    for ([_][]const u8{ "\x1b[38;05;0m", "\x1b[38;02;255;0;0m", "\x1b[48;05;0m", "\x1b[38;005;1m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        try std.testing.expect(!sgrEndsStyles(sequence));
    }
}

test "an end after an opener in the run before a notice row cut goes with the opener" {
    // An end does not clear the run, so an opener or a style before it in
    // the same run does not stay on the row above the cut, and a reset that
    // starts a style again is no end.
    const alloc = std.testing.allocator;
    const styles: Styles = .{ .system_notice_text_style = "\x1b[38;5;250m", .reset_style = "\x1b[0m", .dim_style = "\x1b[2m" };
    const alphabet = "abcdefghijklmnopqrstuvwxyz";
    const opener = "\x1b]8;;https://x.example\x1b\\";
    const Case = struct { body: []const u8, first: u21, check: enum { linked, reverse, bold } };
    const cases = [_]Case{
        .{ .body = alphabet ++ opener ++ "\x1b[0mLinked" ++ notice_osc8_close, .first = 'L', .check = .linked },
        .{ .body = alphabet ++ "\x1b[7m\x1b[39mReversed\x1b[27m", .first = 'R', .check = .reverse },
        .{ .body = alphabet ++ "\x1b[0;1mBold\x1b[22m", .first = 'B', .check = .bold },
    };
    for (cases) |case| {
        var cols: u16 = 2;
        while (cols <= 40) : (cols += 1) {
            const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = case.body }, styles, cols);
            defer alloc.free(rendered);
            var rows = std.mem.splitScalar(u8, rendered, '\n');
            var seen = false;
            while (rows.next()) |row| {
                var grid = try vt_emulator.Grid.init(alloc, cols, 1);
                defer grid.deinit();
                try grid.feed(row);
                var linked_cells: usize = 0;
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(1, col).?;
                    if (cell.style.hyperlink_id != 0) linked_cells += 1;
                    if (cell.codepoint != case.first) continue;
                    seen = true;
                    switch (case.check) {
                        .linked => try std.testing.expect(cell.style.hyperlink_id != 0),
                        .reverse => try std.testing.expect(cell.style.flags.reverse),
                        .bold => try std.testing.expect(cell.style.flags.bold),
                    }
                }
                // No row opens a link with no text.
                if (std.mem.find(u8, row, opener) != null) try std.testing.expect(linked_cells > 0);
            }
            try std.testing.expect(seen);
        }
    }
}

test "a notice row that starts with the sequences before a wide character fits 3 columns" {
    // The continuation indent is not measured on the escape at the row's
    // start, 0 columns, so the wide character after the sequences does not
    // take the row to 4 columns at 3. A zero-width mark at the row's start,
    // after a break's space, does not either.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    for ([_][]const u8{
        "a\x1b[1m\u{6f22}",
        "abc\x1b[22m\u{1f468}",
        "aaaa\x1b[7m\u{754c}x",
        "a" ++ link ++ "\u{6f22}\u{5b57}" ++ close,
        "a \u{301}\u{6f22}",
        "ab \u{301}\u{302}\u{6f22}",
        "a \x1b[1m\u{301}\x1b[22m\u{301}\u{6f22}",
    }) |body| {
        for ([_]TranscriptPresentation{ .compact, .full }) |presentation| {
            const rendered = try renderSemanticNoticeForPresentation(alloc, .{ .topic = "", .tone = .warning, .body = body }, .{}, 3, presentation);
            defer alloc.free(rendered);
            var rows = std.mem.splitScalar(u8, rendered, '\n');
            while (rows.next()) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 3);
            if (std.mem.find(u8, body, "\u{6f22}") != null) try std.testing.expect(std.mem.find(u8, rendered, "\u{6f22}") != null);
        }
    }
}

// `bareUrlEnd` takes no URL longer than `ansi.max_link_url_bytes`, which is
// well below what a terminal grid reads (`vt_emulator.linkFits`).
test "a notice keeps a bare URL whose link a terminal grid could not read as text" {
    const alloc = std.testing.allocator;
    const url = "https://auth.example/authorize?state=" ++ text_utils.repeat("x", vt_emulator.max_string_bytes);
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "Go to " ++ url ++ " now.",
    }, .{}, 80);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\x1b]8;") == null);
    // Every grid that reads the transcript reads it, one that fails on a
    // string past its limit too.
    var grid = try vt_emulator.Grid.init(alloc, 80, 80);
    defer grid.deinit();
    try grid.feed(rendered);
}

test "a notice keeps a short bare URL whole and still links it" {
    const alloc = std.testing.allocator;
    const url = "https://fx.sh/feedback";
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "Could not open " ++ url ++ ". Open it manually.",
    }, .{}, 80);
    defer alloc.free(rendered);
    var grid = try vt_emulator.Grid.init(alloc, 80, 2);
    defer grid.deinit();
    try grid.feed(rendered);
    const row = try gridFirstRowText(alloc, &grid);
    defer alloc.free(row);
    try std.testing.expectEqualStrings("! Could not open https://fx.sh/feedback. Open it manually.", row);
    try expectLinkedText(alloc, &grid, url, url);
    try expectUnderlinedExactlyWhereLinked(&grid);
}

test "a notice link shows the real host after userinfo" {
    const alloc = std.testing.allocator;
    const url = "https://vercel.com@evil.example/login/session";
    try std.testing.expect(url.len > max_full_url_cells);
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "Open " ++ url ++ " now",
    }, .{}, 80);
    defer alloc.free(rendered);
    var grid = try vt_emulator.Grid.init(alloc, 80, 2);
    defer grid.deinit();
    try grid.feed(rendered);
    const row = try gridFirstRowText(alloc, &grid);
    defer alloc.free(row);
    try std.testing.expectEqualStrings("! Open evil.example now", row);
    try expectLinkedText(alloc, &grid, "evil.example", url);
}

test "a notice URL that cannot be a link stays plain text" {
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "See https://h.example/caf\xc3\xa9 now",
    }, .{}, 80);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\x1b]8;") == null);

    var grid = try vt_emulator.Grid.init(alloc, 80, 2);
    defer grid.deinit();
    try grid.feed(rendered);
    const row = try gridFirstRowText(alloc, &grid);
    defer alloc.free(row);
    try std.testing.expect(std.mem.find(u8, row, "https://h.example/café") != null);
}

test "a notice does not link a URL inside an fx link again" {
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .warning,
        .body = "\x1b]8;;https://fx.sh/a\x1b\\https://fx.sh/a\x1b]8;;\x1b\\",
    }, .{}, 80);
    defer alloc.free(rendered);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "\x1b]8;;https://fx.sh/a"));
}

test "a notice link stops before escaped outside bytes" {
    const alloc = std.testing.allocator;
    const rendered = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .neutral,
        .body = "Open https://evil.example\\x07fake now",
    }, .{}, 100);
    defer alloc.free(rendered);

    var grid = try vt_emulator.Grid.init(alloc, 100, 2);
    defer grid.deinit();
    try grid.feed(rendered);
    const row = try gridFirstRowText(alloc, &grid);
    defer alloc.free(row);
    try std.testing.expectEqualStrings("» Open https://evil.example\\x07fake now", row);
    try std.testing.expectEqual(@as(u21, 'h'), grid.cellAt(1, 8).?.codepoint);
    try std.testing.expectEqualStrings("https://evil.example", grid.hyperlinkUrl(grid.cellAt(1, 8).?.style.hyperlink_id).?);
    try std.testing.expectEqual(@as(u21, 'f'), grid.cellAt(1, 32).?.codepoint);
    try std.testing.expect(grid.cellAt(1, 32).?.style.eql(.{}));
    try expectLinkedText(alloc, &grid, "https://evil.example", "https://evil.example");
    try expectUnderlinedExactlyWhereLinked(&grid);
}

test "noticeLinksAsText writes a link as its label and URL" {
    const alloc = std.testing.allocator;
    const labeled = try noticeLinksAsText(alloc, "Pay \x1b]8;;https://a.example/pay\x1b\\here\x1b]8;;\x1b\\ now", null);
    defer alloc.free(labeled);
    try std.testing.expectEqualStrings("Pay here (https://a.example/pay) now", labeled);

    const same = try noticeLinksAsText(alloc, "\x1b]8;;https://a.example/x\x1b\\https://a.example/x\x1b]8;;\x1b\\", null);
    defer alloc.free(same);
    try std.testing.expectEqualStrings("https://a.example/x", same);

    const plain = try noticeLinksAsText(alloc, "No link here.", null);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("No link here.", plain);
}

test "urlHost keeps only the host and port of a notice URL" {
    try std.testing.expectEqualStrings("a.example", urlHost("https://a.example/x"));
    try std.testing.expectEqualStrings("a.example:8080", urlHost("http://a.example:8080?q"));
    try std.testing.expectEqualStrings("b.example", urlHost("https://u:p@b.example#f"));
    try std.testing.expectEqualStrings("https://", urlHost("https://"));
    try std.testing.expectEqualStrings("c.example", urlHost("https://c.example"));
}

fn expectUnderlinedExactlyWhereLinked(grid: *vt_emulator.Grid) !void {
    for (1..grid.rows + 1) |row_index| {
        for (1..grid.cols + 1) |col_index| {
            const cell = grid.cellAt(@intCast(row_index), @intCast(col_index)).?;
            try std.testing.expectEqual(cell.style.hyperlink_id != 0, cell.style.flags.underline);
        }
    }
}

test "background semantic notices render one topic for launch and failure" {
    const alloc = std.testing.allocator;
    const launch = try renderSemanticNotice(alloc, .{
        .topic = "background",
        .tone = .information,
        .body = "Command #1 started. Log: /tmp/run.log",
    }, .{}, 80);
    defer alloc.free(launch);
    try std.testing.expectEqualStrings(
        "i background: Command #1 started. Log: /tmp/run.log",
        launch,
    );

    const failure = try renderSemanticNotice(alloc, .{
        .topic = "background",
        .tone = .@"error",
        .body = "Command #1 failed (exit 1).",
    }, .{}, 80);
    defer alloc.free(failure);
    try std.testing.expectEqualStrings(
        "✗ background: Command #1 failed (exit 1).",
        failure,
    );

    for ([_][]const u8{ launch, failure }) |rendered| {
        try std.testing.expect(std.mem.find(u8, rendered, "system: background") == null);
        try std.testing.expect(std.mem.find(u8, rendered, "background: background") == null);
    }
}

test "semantic notice tree branches align with the header while wrapped prose stays indented" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, cols: u16, expected: []const u8 }{
        .{ .body = "2 skills loaded\n├ Loaded alpha\n└ Loaded beta", .cols = 40, .expected = "» 2 skills loaded\n├ Loaded alpha\n└ Loaded beta" },
        .{ .body = "Ready\n└ alpha beta gamma", .cols = 12, .expected = "» Ready\n└ alpha beta\n  gamma" },
        .{ .body = "alpha └ beta", .cols = 8, .expected = "» alpha\n  └ beta" },
        .{ .body = "Ready\nordinary prose", .cols = 40, .expected = "» Ready\n  ordinary prose" },
    };
    for (cases) |case| {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = case.body }, .{}, case.cols);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.expected, rendered);
    }
    const styled = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .neutral,
        .body = cases[0].body,
    }, .{ .system_notice_text_style = "\x1b[37m", .reset_style = "\x1b[0m" }, 40);
    defer alloc.free(styled);
    var grid = try vt_emulator.Grid.init(alloc, 40, 4);
    defer grid.deinit();
    try grid.feed(styled);
    try std.testing.expectEqual(@as(u21, '»'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '├'), grid.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '└'), grid.cellAt(3, 1).?.codepoint);
}

test "a tool status line cut at a run of spaces ends at its last word" {
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        // The run crosses the cut.
        .{ .text = "aaaa  bbbb", .width = 5, .first = "aaaa", .rest = "bbbb" },
        // The run comes before the last space that fits.
        .{ .text = "aa  bbbbbb", .width = 7, .first = "aa", .rest = "bbbbbb" },
        // A tab in the run stays off the line too.
        .{ .text = "aa\t bbbbbb", .width = 6, .first = "aa", .rest = "bbbbbb" },
        // An escape or another control byte ends the run, so the space before
        // it stays. A style that opens before the break goes to the next row
        // with the word after it.
        .{ .text = "aa \x1b[1m bbbbbb", .width = 7, .first = "aa ", .rest = "bbbbbb" },
        .{ .text = "aa \x01 bbbbbb", .width = 7, .first = "aa \x01", .rest = "bbbbbb" },
        // A line of only spaces keeps them.
        .{ .text = "   bbbb", .width = 2, .first = "  ", .rest = "bbbb" },
        // A line that ends at a line break, not at a cut, keeps its spaces.
        .{ .text = "aaaa \nbbb", .width = 10, .first = "aaaa ", .rest = "bbb" },
    };
    for (cases) |case| {
        const line = scanToolStatusLine(case.text, 0, case.width);
        try std.testing.expectEqualStrings(case.first, case.text[0..line.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[line.next..]);
    }
}

test "a tool status line ends at its last word when the next word is too long for any row" {
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        // The run fills the row, and no cell of the long word fits after it.
        .{ .text = "aaaa  bbbbbbb", .width = 6, .first = "aaaa", .rest = "bbbbbbb" },
        .{ .text = "aaaa  \t\tbbbbbbb", .width = 6, .first = "aaaa", .rest = "bbbbbbb" },
        .{ .text = "aaaa  \x1b[1mbbbbbbb", .width = 6, .first = "aaaa", .rest = "\x1b[1mbbbbbbb" },
        .{ .text = "aaaa  \u{754c}\u{754c}\u{754c}\u{754c}", .width = 7, .first = "aaaa", .rest = "\u{754c}\u{754c}\u{754c}\u{754c}" },
        // When part of the long word fits, it still fills the rest of the row.
        .{ .text = "aaaa  bbbbbbbb", .width = 7, .first = "aaaa  b", .rest = "bbbbbbb" },
    };
    for (cases) |case| {
        const line = scanToolStatusLine(case.text, 0, case.width);
        try std.testing.expectEqualStrings(case.first, case.text[0..line.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[line.next..]);
    }
}

test "a tool status line cut inside a word leaves the sequences before the cut to the next row" {
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        // A style that opens for the character that does not fit goes with it.
        .{ .text = "abc\x1b[7mdef", .width = 3, .first = "abc", .rest = "\x1b[7mdef" },
        // A reset that only ends the row's styles stays with them; the link
        // after it goes with the character.
        .{
            .text = "abc\x1b[0m\x1b]8;;https://example.com\x1b\\def",
            .width = 3,
            .first = "abc\x1b[0m",
            .rest = "\x1b]8;;https://example.com\x1b\\def",
        },
        // A word too long for any row fills the rest of the row the same way.
        .{ .text = "aaaa  b\x1b[1mbbbbbbb", .width = 7, .first = "aaaa  b", .rest = "\x1b[1mbbbbbbb" },
        // A zero-width mark after the sequences marks the character before
        // them, so it and the sequences stay with that character.
        .{ .text = "abc\x1b[1m\u{0301}def", .width = 3, .first = "abc\x1b[1m\u{0301}", .rest = "def" },
        // Sequences before a character that fits, and at the end of a text
        // that fits, stay.
        .{ .text = "ab\x1b[1mc\x1b[0m", .width = 3, .first = "ab\x1b[1mc\x1b[0m", .rest = "" },
    };
    for (cases) |case| {
        const line = scanToolStatusLine(case.text, 0, case.width);
        try std.testing.expectEqualStrings(case.first, case.text[0..line.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[line.next..]);
    }
}

test "a tool status line keeps a link close or a style end on the row it ends" {
    // The scan does not move them to the next row with the character after
    // them, where they would open the link again only to close it, and reset
    // the styles that row takes back.
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        .{ .text = "aaaa" ++ link ++ "bbbb" ++ close ++ "cccc", .width = 8, .first = "aaaa" ++ link ++ "bbbb" ++ close, .rest = "cccc" },
        .{ .text = "aaaa\x1b[1mbbbb\x1b[0mcccc", .width = 8, .first = "aaaa\x1b[1mbbbb\x1b[0m", .rest = "cccc" },
        // An end after an opener in the run goes with the opener.
        .{ .text = "bbbbbbbb" ++ link ++ "\x1b[0mcc", .width = 8, .first = "bbbbbbbb", .rest = link ++ "\x1b[0mcc" },
        // A reset that turns a style on after it starts a style.
        .{ .text = "bbbbbbbb\x1b[0;1mcc", .width = 8, .first = "bbbbbbbb", .rest = "\x1b[0;1mcc" },
        // At a space where the row breaks, an opener before it goes to the
        // next row, and a close before it stays.
        .{ .text = "aaaa" ++ link ++ " bbbb" ++ close, .width = 6, .first = "aaaa", .rest = "bbbb" ++ close },
        .{ .text = link ++ "aaaa" ++ close ++ " bbbb", .width = 6, .first = link ++ "aaaa" ++ close, .rest = "bbbb" },
    };
    for (cases) |case| {
        const line = scanToolStatusLine(case.text, 0, case.width);
        try std.testing.expectEqualStrings(case.first, case.text[0..line.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[line.next..]);
    }
}

test "a tool status row that leaves out a wide character takes the marks after its tabs" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, next: []const u8, rows: []const u8 };
    for ([_]Case{
        .{ .text = "\u{65e5}\t\u{301}Z", .next = "Z", .rows = "?\nZ" },
        .{ .text = "\u{65e5}\t\t\u{301}\t\u{302}Z", .next = "Z", .rows = "?\nZ" },
        // A tab that no mark follows ends the marks, and stays.
        .{ .text = "\u{65e5}\u{301}\tZ", .next = "\tZ", .rows = "?\n\tZ" },
    }) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const line = scanToolStatusLine(case.text, 0, 1);
        try std.testing.expect(line.omitted_rune);
        try std.testing.expectEqualStrings(case.next, case.text[line.next..]);
        const wrapped = try wrapFullToolStatus(alloc, case.text, 1, "  ");
        defer alloc.free(wrapped);
        try std.testing.expectEqualStrings(case.rows, wrapped);
    }
}

test "wrapped tool status rows open no empty link and close no link they do not hold" {
    // The closer rule and the space break, through each
    // writer that wraps a tool status.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { text: []const u8, linked: usize };
    const cases = [_]Case{
        .{ .text = "aaaa" ++ link ++ "bbbb" ++ close ++ "cccc dd", .linked = 4 },
        .{ .text = "aaaa" ++ link ++ " bbbb" ++ close ++ " cc", .linked = 4 },
    };
    for (cases) |case| for ([_]u16{ 6, 8, 10 }) |cols| {
        errdefer std.debug.print("cols {d}: {s}\n", .{ cols, case.text });
        const full = try formatFullToolStatus(alloc, case.text, cols);
        defer alloc.free(full);
        const wrapped = try wrapFullToolStatus(alloc, case.text, cols, "  ");
        defer alloc.free(wrapped);
        const preview = try formatToolStatusPreview(alloc, case.text, cols);
        defer alloc.free(preview);
        for ([_][]const u8{ full, wrapped, preview }) |rendered| link_rows.expectRowsLinkTheirOwnText(rendered) catch |err| {
            std.debug.print("rows: {s}\n", .{rendered});
            return err;
        };
        // The preview links each linked character it draws.
        {
            const fed = try std.mem.replaceOwned(u8, alloc, preview, "\n", "\r\n");
            defer alloc.free(fed);
            var grid = try vt_emulator.Grid.init(alloc, cols, 4);
            defer grid.deinit();
            try grid.feed(fed);
            var row: u16 = 1;
            while (row <= 4) : (row += 1) {
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(row, col).?;
                    if (cell.codepoint == 'b') try std.testing.expect(cell.style.hyperlink_id != 0);
                }
            }
        }
        // The whole text, wrapped, links each of its linked characters.
        for ([_][]const u8{ full, wrapped }) |rendered| {
            const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
            defer alloc.free(fed);
            var grid = try vt_emulator.Grid.init(alloc, cols, 8);
            defer grid.deinit();
            try grid.feed(fed);
            var linked: usize = 0;
            var row: u16 = 1;
            while (row <= 8) : (row += 1) {
                var col: u16 = 1;
                while (col <= cols) : (col += 1) {
                    const cell = grid.cellAt(row, col).?;
                    if (cell.style.hyperlink_id == 0) continue;
                    // The link holds the space before its word, which a row
                    // draws only when it does not break there.
                    if (cell.codepoint == ' ') continue;
                    linked += 1;
                    try std.testing.expectEqual(@as(u21, 'b'), cell.codepoint);
                }
            }
            try std.testing.expectEqual(case.linked, linked);
        }
    };
}

test "a wrapped tool status row takes its link back only on a row that draws text in it" {
    // Both writers that keep all of a tool row's text open the link again on
    // a row after the first only for text in it, so no blank row, or row of
    // only sequences or zero-width characters, holds a link with no text.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://x.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { text: []const u8, rows: []const []const u8, linked: usize };
    const cases = [_]Case{
        .{ .text = link ++ "abc\n\ndef" ++ close, .rows = &.{ "abc", "", "def" }, .linked = 6 },
        .{ .text = link ++ "abc\n\n\ndef" ++ close, .rows = &.{ "abc", "", "", "def" }, .linked = 6 },
        .{ .text = link ++ "abc\r\n\r\ndef" ++ close, .rows = &.{ "abc", "", "def" }, .linked = 6 },
        .{ .text = link ++ "abc\n\x1b[1m\ndef" ++ close, .rows = &.{ "abc", "", "def" }, .linked = 6 },
        .{ .text = link ++ "abc\n\u{200b}\ndef" ++ close, .rows = &.{ "abc", "\u{200b}", "def" }, .linked = 6 },
    };
    for (cases) |case| {
        const full = try formatFullToolStatus(alloc, case.text, 20);
        defer alloc.free(full);
        const wrapped = try wrapFullToolStatus(alloc, case.text, 20, "  ");
        defer alloc.free(wrapped);
        for ([_][]const u8{ full, wrapped }) |rendered| {
            errdefer std.debug.print("text: {any}\nrows: {any}\n", .{ case.text, rendered });
            try link_rows.expectRowsLinkTheirOwnText(rendered);
            // The rows draw the same cells: their text, and the link on its
            // letters only.
            const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
            defer alloc.free(fed);
            var grid = try vt_emulator.Grid.init(alloc, 20, 8);
            defer grid.deinit();
            try grid.feed(fed);
            var row_text: std.ArrayList(u8) = .empty;
            defer row_text.deinit(alloc);
            for (case.rows, 1..) |want, row| {
                row_text.clearRetainingCapacity();
                try grid.rowTextTrimmed(@intCast(row), &row_text);
                try std.testing.expectEqualStrings(want, std.mem.trim(u8, row_text.items, " "));
            }
            var linked: usize = 0;
            for (1..9) |row| for (1..21) |col| {
                const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
                if (cell.style.hyperlink_id == 0) continue;
                linked += 1;
                try std.testing.expect(cell.codepoint >= 'a' and cell.codepoint <= 'f');
            };
            try std.testing.expectEqual(case.linked, linked);
        }
    }
}

test "a wrapped row takes its link back only when its first cell is in it, and closes no link it does not hold" {
    // A row decides by more than the sequences at its start, so a zero-width
    // character before a close or another link does not open the link again
    // with no cell in it; the preview's second row checks too; and a row whose
    // own first bytes close the link writes no close with no link open.
    const alloc = std.testing.allocator;
    const close = "\x1b]8;;\x1b\\";
    const texts = [_][]const u8{
        link_rows.test_link_a ++ "aaa\n" ++ close ++ "ooo",
        link_rows.test_link_a ++ "aaa\n" ++ link_rows.test_link_b ++ "bbb" ++ close,
        link_rows.test_link_a ++ "aaa\n\u{200b}" ++ close ++ "ooo",
        link_rows.test_link_a ++ "aaa\n\u{200b}" ++ link_rows.test_link_b ++ "bbb" ++ close,
        link_rows.test_link_a ++ "aaa\n\x1b[1m\u{200b}" ++ close ++ "ooo\x1b[0m",
        link_rows.test_link_a ++ "aaa\n\u{200b}\u{0301}" ++ link_rows.test_link_b ++ "bbb" ++ close,
        link_rows.test_link_a ++ "aaa\n\x1b[0m" ++ link_rows.test_link_b ++ "bbb" ++ close,
    };
    for (texts) |text| {
        errdefer std.debug.print("text: {any}\n", .{text});
        const full = try formatFullToolStatus(alloc, text, 20);
        defer alloc.free(full);
        const wrapped = try wrapFullToolStatus(alloc, text, 20, "  ");
        defer alloc.free(wrapped);
        const preview = try formatToolStatusPreview(alloc, text, 20);
        defer alloc.free(preview);
        for ([_][]const u8{ full, wrapped, preview }) |rendered| {
            errdefer std.debug.print("rows: {any}\n", .{rendered});
            try link_rows.expectRowsLinkTheirOwnText(rendered);
            try link_rows.expectCellsLinkedAsTheirText(alloc, rendered, 20, .{});
        }
        for (notice_link_test_styles) |styles| {
            const notice = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = text }, styles, 20);
            defer alloc.free(notice);
            errdefer std.debug.print("notice rows: {any}\n", .{notice});
            try link_rows.expectRowsLinkTheirOwnText(notice);
            try link_rows.expectCellsLinkedAsTheirText(alloc, notice, 20, .{ .underlined = true });
        }
    }
}

test "an assistant row opens its link only on a row that draws a cell" {
    // A blank row of literal command output leaves no link open, so the next
    // row's rail does not draw in the link, and a row of only zero-width
    // characters holds no link with no cell in it.
    const alloc = std.testing.allocator;
    const close = "\x1b]8;;\x1b\\";
    const texts = [_][]const u8{
        link_rows.test_link_a ++ "aaa\n\naaa" ++ close,
        link_rows.test_link_a ++ "aaa\n\n\naaa" ++ close,
        link_rows.test_link_a ++ "aaa\n\u{200b}\naaa" ++ close,
        link_rows.test_link_a ++ "aaa\n\u{200b}aaa" ++ close,
        link_rows.test_link_a ++ "aaa\n\u{200b}" ++ close ++ "ooo",
        link_rows.test_link_a ++ "aaa\n\n",
    };
    for (texts) |text| {
        errdefer std.debug.print("text: {any}\n", .{text});
        const prose = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, text, 20, null);
        defer alloc.free(prose);
        const command = try assistant_wrap.wrapLiteralCommandOutput(alloc, text, 20);
        defer alloc.free(command);
        const tool = try assistant_wrap.wrapLiteralToolOutput(alloc, text, 20);
        defer alloc.free(tool);
        for ([_][]const u8{ prose, command, tool }) |rendered| {
            errdefer std.debug.print("rows: {any}\n", .{rendered});
            try link_rows.expectRowsLinkTheirOwnText(rendered);
            try link_rows.expectCellsLinkedAsTheirText(alloc, rendered, 20, .{});
        }
    }
}

test "a blank command output row leaves no style or link on the next row's rail" {
    // A blank row of command output does not draw its rail with the styles
    // the text has on, so the next row's rail does not draw in them either.
    const alloc = std.testing.allocator;
    const texts = [_][]const u8{
        link_rows.test_link_a ++ "aaa\n\x1b[1m\naaa" ++ link_rows.link_close ++ "\x1b[0m",
        "\x1b[1maaa\n\n\naaa\x1b[0m",
        "\x1b[4;31maaa\r\n\r\naaa\x1b[0m",
    };
    for (texts) |text| for ([_]u16{ 6, 20 }) |cols| {
        const rendered = try assistant_wrap.wrapLiteralCommandOutput(alloc, text, cols);
        defer alloc.free(rendered);
        errdefer std.debug.print("{d} columns: text {any}\nrows: {any}\n", .{ cols, text, rendered });
        const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, cols, 8);
        defer grid.deinit();
        try grid.feed(fed);
        var rails: usize = 0;
        for (1..9) |row| {
            const cell = grid.cellAt(@intCast(row), 1).?;
            if (cell.codepoint != '│') continue;
            rails += 1;
            try std.testing.expect(cell.style.eql(.{}));
        }
        // One rail on each of the text's rows, the blank ones too.
        try std.testing.expectEqual(std.mem.count(u8, text, "\n") + 1, rails);
    };
}

/// The writers that draw a link's text over more than one row. `table`
/// draws the text as a body cell; `table_header` and `table_header_only`
/// draw it as a header cell, with a body row and without one, so it also
/// reaches the cards' inline field and the narrow cut.
const LinkRowWriter = enum { full, wrapped, preview, notice_plain, notice_styled, diff, table, table_header, table_header_only, assistant, literal_command, literal_tool };

/// `text` drawn at `cols` by `writer`, or null when the writer takes no such
/// text: a diff row and a table cell hold one line. The caller owns the
/// result.
fn renderLinkRows(alloc: Allocator, writer: LinkRowWriter, text: []const u8, cols: u16) !?[]u8 {
    return switch (writer) {
        .full => try formatFullToolStatus(alloc, text, cols),
        .wrapped => try wrapFullToolStatus(alloc, text, cols, "  "),
        .preview => try formatToolStatusPreview(alloc, text, cols),
        .notice_plain, .notice_styled => try renderSemanticNotice(
            alloc,
            .{ .topic = "", .tone = .warning, .body = text },
            notice_link_test_styles[if (writer == .notice_plain) 0 else 1],
            cols,
        ),
        .diff => blk: {
            if (std.mem.findAny(u8, text, "\r\n") != null) break :blk null;
            const row = try std.mem.concat(alloc, u8, &.{ "  │ 1 + ", text });
            defer alloc.free(row);
            break :blk try reflowDiffBlock(alloc, row, cols);
        },
        .table => blk: {
            if (std.mem.findAny(u8, text, "\r\n\t") != null) break :blk null;
            const header = try alloc.dupe(u8, "h");
            defer alloc.free(header);
            const cell = try alloc.dupe(u8, text);
            defer alloc.free(cell);
            var header_cells = [_][]u8{header};
            var body_cells = [_][]u8{cell};
            var rows = [_]assistant_presentation.TableRow{ .{ .cells = &header_cells }, .{ .cells = &body_cells } };
            var alignments = [_]assistant_presentation.TableColumnAlign{.left};
            break :blk try renderTableForTranscript(alloc, .{ .rows = &rows, .alignments = &alignments, .column_count = 1 }, cols);
        },
        .table_header, .table_header_only => blk: {
            if (std.mem.findAny(u8, text, "\r\n\t") != null) break :blk null;
            // Three columns, so the cards draw the header from a few
            // columns up, and a body row that fits beside its label.
            const header = try alloc.dupe(u8, text);
            defer alloc.free(header);
            var other_header = "oo".*;
            var body = "o".*;
            var header_cells = [_][]u8{ header, &other_header, &other_header };
            var body_cells = [_][]u8{ &body, &body, &body };
            var rows = [_]assistant_presentation.TableRow{ .{ .cells = &header_cells }, .{ .cells = &body_cells } };
            var alignments: [3]assistant_presentation.TableColumnAlign = @splat(.left);
            const row_count: usize = if (writer == .table_header) 2 else 1;
            break :blk try renderTableForTranscript(alloc, .{ .rows = rows[0..row_count], .alignments = &alignments, .column_count = 3 }, cols);
        },
        .assistant => try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, text, cols, null),
        .literal_command => try assistant_wrap.wrapLiteralCommandOutput(alloc, text, cols),
        .literal_tool => try assistant_wrap.wrapLiteralToolOutput(alloc, text, cols),
    };
}

test "every writer links each cell as its text does, and opens no link it draws nothing in, at every width" {
    // Each writer that breaks a link's
    // text into rows, on a VT grid, at each width from 1 to 32 columns.
    const alloc = std.testing.allocator;
    for (std.enums.values(LinkRowWriter)) |writer| for (link_rows.test_texts ++ link_rows.test_cut_mark_texts) |case| for (1..33) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        const rendered = (try renderLinkRows(alloc, writer, case.text, cols)) orelse continue;
        defer alloc.free(rendered);
        errdefer std.debug.print("{s} at {d} columns: text {any}\nrows: {any}\n", .{ @tagName(writer), cols, case.text, rendered });
        if (case.row_rule) try link_rows.expectRowsLinkTheirOwnText(rendered);
        try link_rows.expectCellsLinkedAsTheirText(alloc, rendered, cols, .{
            .underlined = writer == .notice_plain or writer == .notice_styled,
            .linked_spaces = case.linked_spaces,
        });
    };
}

test "a tool row, a notice, a diff row, and a table write no link opener after their last cell, at every width" {
    const alloc = std.testing.allocator;
    const texts = [_][]const u8{
        "ooo" ++ link_rows.test_link_a,
        "ooo " ++ link_rows.test_link_a,
        "ooo" ++ link_rows.test_link_a ++ "\x1b[1m",
        "ooo" ++ link_rows.test_link_a ++ "\u{200b}",
        link_rows.test_link_a ++ "aaa" ++ link_rows.link_close ++ link_rows.test_link_b,
        link_rows.test_link_a,
        "ooo\n" ++ link_rows.test_link_a,
    };
    const writers = [_]LinkRowWriter{ .full, .wrapped, .preview, .notice_plain, .notice_styled, .diff, .table, .table_header, .table_header_only };
    for (writers) |writer| for (texts) |text| for (1..33) |cols_usize| {
        const cols: u16 = @intCast(cols_usize);
        // A diff row and a table cell hold one line.
        const rendered = (try renderLinkRows(alloc, writer, text, cols)) orelse continue;
        defer alloc.free(rendered);
        errdefer std.debug.print("{s} at {d} columns: text {any}\nrows: {any}\n", .{ @tagName(writer), cols, text, rendered });
        try link_rows.expectRowsLinkTheirOwnText(rendered);
        try link_rows.expectCellsLinkedAsTheirText(alloc, rendered, cols, .{
            .underlined = writer == .notice_plain or writer == .notice_styled,
        });
    };
}

test "a wrapped tool status row does not open again a style its text ended before the cut" {
    // An end right before a mid-word cut stays on the row above, and the next
    // row opens again the styles the text still holds, which counts an off
    // code in a multi-parameter SGR and a reset with a leading zero.
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\x1b[22;39m", "\x1b[00m", "\x1b[1;22m", "\x1b[0;2m" }) |end| {
        errdefer std.debug.print("end: {s}\n", .{end[1..]});
        const text = try std.mem.concat(alloc, u8, &.{ "abcd\x1b[1mefgh", end, "ijkl" });
        defer alloc.free(text);
        const wrapped = try wrapFullToolStatus(alloc, text, 8, "");
        defer alloc.free(wrapped);
        const fed = try std.mem.replaceOwned(u8, alloc, wrapped, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, 8, 4);
        defer grid.deinit();
        try grid.feed(fed);
        var plain: usize = 0;
        var row: u16 = 1;
        while (row <= 4) : (row += 1) {
            var col: u16 = 1;
            while (col <= 8) : (col += 1) {
                const cell = grid.cellAt(row, col).?;
                if (cell.codepoint < 'i' or cell.codepoint > 'l') continue;
                try std.testing.expect(!cell.style.flags.bold);
                plain += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 4), plain);
    }
}

test "a wrapped tool status row draws each character in the style an unwrapped row gives it" {
    // The row's reopen does not keep a foreground SGR whole, so after an off
    // code that stayed on the row above, `ESC[1;31m` does not turn bold on
    // again; and it reads the 0 of `48;0` and `58;0` as a reset, as a
    // terminal does. (`SgrState`'s own tests cover the
    // bytes that make no SGR.)
    const alloc = std.testing.allocator;
    const Case = struct { open: []const u8, end: []const u8 };
    for ([_]Case{
        .{ .open = "\x1b[1;31m", .end = "\x1b[22m" },
        .{ .open = "\x1b[1;38;5;245m", .end = "\x1b[22m" },
        .{ .open = "\x1b[2;31m", .end = "\x1b[22m" },
        .{ .open = "\x1b[3;31m", .end = "\x1b[23m" },
        .{ .open = "\x1b[4;31m", .end = "\x1b[24m" },
        .{ .open = "\x1b[9;31m", .end = "\x1b[29m" },
        .{ .open = "\x1b[1m", .end = "\x1b[48;0m" },
        .{ .open = "\x1b[1m", .end = "\x1b[58;0m" },
        .{ .open = "\x1b[31m", .end = "\x1b[038;5;1m" },
        .{ .open = "\x1b[31m", .end = "\x1b[38;02;1;2;3m" },
        .{ .open = "\x1b[1;38;2;1;2;3m", .end = "\x1b[22m" },
        // The reopen keeps the background, and a colon color form that the
        // terminal ignores does not replace the red.
        .{ .open = "\x1b[1;38;5;255;48;5;24m", .end = "\x1b[22m" },
        .{ .open = "\x1b[44m", .end = "\x1b[1m" },
        .{ .open = "\x1b[31m\x1b[38:5m", .end = "\x1b[1m" },
    }) |case| {
        errdefer std.debug.print("open {s} end {s}\n", .{ case.open[1..], case.end[1..] });
        const text = try std.mem.concat(alloc, u8, &.{ "abcd", case.open, "efgh", case.end, "ijkl" });
        defer alloc.free(text);
        var wide = try vt_emulator.Grid.init(alloc, 40, 1);
        defer wide.deinit();
        try wide.feed(text);
        const wrapped = try wrapFullToolStatus(alloc, text, 8, "");
        defer alloc.free(wrapped);
        const fed = try std.mem.replaceOwned(u8, alloc, wrapped, "\n", "\r\n");
        defer alloc.free(fed);
        var narrow = try vt_emulator.Grid.init(alloc, 8, 4);
        defer narrow.deinit();
        try narrow.feed(fed);
        var seen: usize = 0;
        var row: u16 = 1;
        while (row <= 4) : (row += 1) {
            var col: u16 = 1;
            while (col <= 8) : (col += 1) {
                const cell = narrow.cellAt(row, col).?;
                if (cell.codepoint < 'a' or cell.codepoint > 'l') continue;
                const want = wide.cellAt(1, @intCast(cell.codepoint - 'a' + 1)).?;
                try std.testing.expectEqual(want.codepoint, cell.codepoint);
                try std.testing.expect(want.style.eql(cell.style));
                seen += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 12), seen);
    }
}

test "tool status preview leaves the sequences of the text it cuts out of its marker" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    const cases = [_]Case{
        // A style and a link that open at the cut.
        .{ .text = "first\naaaaaa\x1b[7mbbbbbbbb", .want = "first\n  aaaaaa...\x1b[0m" },
        .{
            .text = "first\naaaaaa\x1b]8;;https://example.com\x1b\\bbbbbbbb\x1b]8;;\x1b\\",
            .want = "first\n  aaaaaa...\x1b[0m",
        },
        // A style that opens before the space or the line break where the
        // cut ends the row.
        .{ .text = "first\naaaa\x1b[7m bbbbb cc", .want = "first\n  aaaa...\x1b[0m" },
        .{ .text = "first\nsecond\x1b[1m\nthird", .want = "first\n  second...\x1b[0m" },
        // A zero-width mark after the sequences goes out with them, as in
        // `display_width.cutPrefixIgnoringAnsi`.
        .{ .text = "first\naaaaaa\x1b[7m\u{0301}bbbbbbbb", .want = "first\n  aaaaaa...\x1b[0m" },
    };
    for (cases) |case| {
        const out = try formatToolStatusPreview(alloc, case.text, 11);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

test "tool status preview draws a row that holds only its marker plain" {
    // A second row with no text of its own, because the second line is empty
    // or the row has no room, does not open the first row's styles again
    // after the indent, so the marker does not take them.
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    const cases = [_]Case{
        // A style that the first row opens at its end is for the text after
        // it, so it stays off the row.
        .{ .text = "first\x1b[7m\n\nthird", .want = "first\n  ...\x1b[0m" },
        // A style that the second line closes before its end.
        .{ .text = "\x1b[7mfirst\n\x1b[0m\nthird", .want = "\x1b[7mfirst\n\x1b[0m  ...\x1b[0m" },
    };
    for (cases) |case| {
        const out = try formatToolStatusPreview(alloc, case.text, 80);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
    // At the widths where the second row has room for the marker alone, the
    // first row's reverse video stays out of it.
    var marker_rows: usize = 0;
    for (1..12) |cols| {
        const out = try formatToolStatusPreview(alloc, "\x1b[7mfirst word\nsecond line\nthird", @intCast(cols));
        defer alloc.free(out);
        var grid = try vt_emulator.Grid.init(alloc, @intCast(cols), 3);
        defer grid.deinit();
        try grid.feed(out);
        var marker_only = std.mem.findScalar(u8, out, '\n') != null;
        for (1..cols + 1) |col| {
            const codepoint = grid.cellAt(2, @intCast(col)).?.codepoint;
            if (codepoint != ' ' and codepoint != '.') marker_only = false;
        }
        if (!marker_only) continue;
        marker_rows += 1;
        for (1..cols + 1) |col| try std.testing.expect(grid.cellAt(2, @intCast(col)).?.style.eql(.{}));
    }
    try std.testing.expect(marker_rows > 0);

    // A second row whose only text is a zero-width mark, before a wide
    // character that does not fit, does not open the first row's link again
    // or draw the mark on the indent. A style that opens at the first row's
    // break stays off the marker too.
    const marked_inputs = [_][]const u8{
        "\x1b]8;;https://example.com\x1b\\aaaaaa \u{0301}\u{6f22}\u{5b57}\u{6f22}",
        "aaaaaa\x1b[1m \u{6f22}\u{5b57}\u{6f22}",
    };
    for (marked_inputs) |input| {
        const out = try formatToolStatusPreview(alloc, input, 6);
        defer alloc.free(out);
        try std.testing.expect(std.mem.find(u8, out, "\u{0301}") == null);
        var grid = try vt_emulator.Grid.init(alloc, 6, 3);
        defer grid.deinit();
        try grid.feed(out);
        for (1..7) |col| {
            const cell = grid.cellAt(2, @intCast(col)).?;
            try std.testing.expect(cell.codepoint == ' ' or cell.codepoint == '.');
            try std.testing.expect(cell.style.eql(.{}));
            try std.testing.expectEqual(@as(u32, 0), cell.combining_suffix_id);
        }
    }
}

/// Checks the cells of `row` in `grid` against `mask`, one character a cell:
/// `.` a plain cell, `l` a linked one, `r` a reversed one, and `u` an
/// underlined one.
fn expectToolStatusRowCells(grid: *vt_emulator.Grid, row: u16, mask: []const u8) !void {
    for (mask, 1..) |want, col| {
        const style = grid.cellAt(row, @intCast(col)).?.style;
        var unlinked = style;
        unlinked.hyperlink_id = 0;
        const want_style: vt_emulator.Style = switch (want) {
            '.', 'l' => .{},
            'r' => .{ .flags = .{ .reverse = true } },
            'u' => .{ .flags = .{ .underline = true } },
            else => unreachable,
        };
        std.testing.expect(unlinked.eql(want_style) and (want == 'l') == (style.hyperlink_id != 0)) catch |err| {
            std.debug.print("row {d} col {d}: want '{c}', got {any}\n", .{ row, col, want, style });
            return err;
        };
    }
}

test "a wide character left out of a tool status row takes its marks, its ends, and its line break with it" {
    // At a width with no room for the character, the row leaves it out with
    // what comes right after it, so the next row does not start with the
    // character's combining mark, open a link only to close it, or draw a
    // blank row for the line break.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const texts = [_][]const u8{
        "\u{6f22}\u{0301}ab",
        "\u{6f22}\u{0301}\u{0302}\nab",
        link ++ "\u{6f22}" ++ notice_osc8_close ++ "ab",
        link ++ "\u{6f22}\u{0301}" ++ notice_osc8_close ++ "\nab",
        "\u{6f22}\nab",
        "\u{6f22}\r\nab",
    };
    const Form = enum { full, wrap };
    for (texts) |text| for ([_]Form{ .full, .wrap }) |form| {
        const out = switch (form) {
            .full => try formatFullToolStatus(alloc, text, 1),
            .wrap => try wrapFullToolStatus(alloc, text, 1, ""),
        };
        defer alloc.free(out);
        errdefer std.debug.print("{s} of {any}: {any}\n", .{ @tagName(form), text, out });
        // The marks go out with the character.
        try std.testing.expect(std.mem.find(u8, out, "\u{0301}") == null);
        try std.testing.expect(std.mem.find(u8, out, "\u{0302}") == null);
        // The first row stands for the character: `?`, or nothing in the
        // full form. Each row after it draws one character of the text and
        // opens no link.
        var rows = std.mem.splitScalar(u8, out, '\n');
        _ = rows.first();
        var drawn: usize = 0;
        while (rows.next()) |row| {
            try std.testing.expectEqual(@as(usize, 1), display_width.visibleWidthIgnoringAnsi(row));
            try std.testing.expect(std.mem.find(u8, row, link) == null);
            drawn += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), drawn);
    };
}

/// A tool row's rows in each form with no room for a wide character on a
/// row: the expanded row and the full transcript's at one column, and the
/// full transcript's at five, where its detail indent leaves one.
const LeftOutRowForm = enum {
    full,
    wrap,
    wrap_indented,

    fn cols(form: LeftOutRowForm) u16 {
        return if (form == .wrap_indented) 5 else 1;
    }

    /// The text before the character that fills a row of its own: none
    /// leaves the character first, `a` puts it on a continuation row.
    fn leads(form: LeftOutRowForm) []const []const u8 {
        return if (form == .wrap_indented) &.{"hello"} else &.{ "", "a" };
    }

    fn render(form: LeftOutRowForm, alloc: Allocator, text: []const u8) ![]u8 {
        return switch (form) {
            .full => formatFullToolStatus(alloc, text, 1),
            .wrap => wrapFullToolStatus(alloc, text, 1, ""),
            .wrap_indented => wrapFullToolStatus(alloc, text, 5, "    "),
        };
    }
};

/// An opener before the left-out character and the end right after it.
const LeftOutStyle = struct { open: []const u8, end: []const u8 };
const left_out_styles = [_]LeftOutStyle{
    .{ .open = "\x1b]8;;https://example.com\x1b\\", .end = notice_osc8_close },
    .{ .open = "\x1b[31m", .end = "\x1b[39m" },
    .{ .open = "\x1b[1m", .end = "\x1b[22m" },
    .{ .open = "\x1b[1;31m", .end = "\x1b[0m" },
    .{ .open = "\x1b[2m", .end = "\x1b[22m" },
    .{ .open = "\x1b[3m", .end = "\x1b[23m" },
    .{ .open = "\x1b[4m", .end = "\x1b[24m" },
    .{ .open = "\x1b[7m", .end = "\x1b[27m" },
    .{ .open = "\x1b[9m", .end = "\x1b[29m" },
    .{ .open = "\x1b[48;5;17m", .end = "\x1b[49m" },
};

/// Fails unless `rendered`, a tool row's rows, leaves no style, color, or
/// link open for the transcript entry after it, which draws `Z`.
fn expectNextEntryPlain(alloc: Allocator, rendered: []const u8, cols: u16) !void {
    const joined = try std.mem.concat(alloc, u8, &.{ rendered, if (std.mem.endsWith(u8, rendered, "\n")) "Z" else "\nZ" });
    defer alloc.free(joined);
    const fed = try std.mem.replaceOwned(u8, alloc, joined, "\n", "\r\n");
    defer alloc.free(fed);
    const height: u16 = 16;
    var grid = try vt_emulator.Grid.init(alloc, cols, height);
    defer grid.deinit();
    try grid.feed(fed);
    for (1..height + 1) |row| {
        const cell = grid.cellAt(@intCast(row), 1).?;
        if (cell.codepoint != 'Z') continue;
        try std.testing.expect(cell.style.eql(.{}));
        return;
    }
    return error.TestUnexpectedResult;
}

test "expectNextEntryPlain fails when any style, color, or link stays open for the next entry" {
    // Pins the helper itself, as the expectPlainMarker
    // test does, so a check that reads only some of the style's fields
    // fails here.
    const alloc = std.testing.allocator;
    try expectNextEntryPlain(alloc, "ab\n", 4);
    for ([_][]const u8{
        "\x1b[1m",  "\x1b[2m",       "\x1b[3m",                           "\x1b[4m", "\x1b[7m", "\x1b[9m",
        "\x1b[31m", "\x1b[48;5;17m", "\x1b]8;;https://example.com\x1b\\",
    }) |open| {
        errdefer std.debug.print("open \"{f}\"\n", .{std.zig.fmtString(open)});
        const rendered = try std.mem.concat(alloc, u8, &.{ "ab", open, "\n" });
        defer alloc.free(rendered);
        try std.testing.expectError(error.TestUnexpectedResult, expectNextEntryPlain(alloc, rendered, 4));
    }
}

test "a left-out wide character's style and link ends end its row, also when they finish the text" {
    // The row that leaves the character out writes the ends right after it,
    // and does not leave them to the next row: when the character and its
    // ends finish the text, with or without a line break, no row comes, and
    // the link or the style would run on into the next transcript entry.
    const alloc = std.testing.allocator;
    for ([_]LeftOutRowForm{ .full, .wrap, .wrap_indented }) |form| for (form.leads()) |lead| for (left_out_styles) |style| {
        for ([_][]const u8{ "", "\u{0301}" }) |mark| for ([_][]const u8{ "", "\n", "\r\n" }) |tail| {
            const text = try std.mem.concat(alloc, u8, &.{ style.open, lead, "\u{6f22}", mark, style.end, tail });
            defer alloc.free(text);
            const out = try form.render(alloc, text);
            defer alloc.free(out);
            errdefer std.debug.print("{t} at {d}: \"{f}\" -> \"{f}\"\n", .{ form, form.cols(), std.zig.fmtString(text), std.zig.fmtString(out) });
            try link_rows.expectRowsLinkTheirOwnText(out);
            try expectNextEntryPlain(alloc, out, form.cols());
        };
    };
}

test "the row that leaves out a wide character writes its ends once" {
    // Each row that holds the link opens and closes it once, and the row of
    // the character's `?` writes the end once after it, whether the text
    // goes on or not. A row break's own reset comes before the row's text.
    const alloc = std.testing.allocator;
    for ([_]LeftOutRowForm{ .full, .wrap, .wrap_indented }) |form| for (form.leads()) |lead| for (left_out_styles) |style| {
        for ([_][]const u8{ "", "ab", "\nab" }) |tail| {
            const text = try std.mem.concat(alloc, u8, &.{ style.open, lead, "\u{6f22}", style.end, tail });
            defer alloc.free(text);
            const out = try form.render(alloc, text);
            defer alloc.free(out);
            errdefer std.debug.print("{t} at {d}: \"{f}\" -> \"{f}\"\n", .{ form, form.cols(), std.zig.fmtString(text), std.zig.fmtString(out) });
            var marked_rows: usize = 0;
            var rows = std.mem.splitScalar(u8, out, '\n');
            while (rows.next()) |row| {
                const opens = std.mem.count(u8, row, "\x1b]8;;https");
                try std.testing.expect(opens <= 1);
                try std.testing.expectEqual(opens, std.mem.count(u8, row, notice_osc8_close));
                const mark = std.mem.findScalar(u8, row, '?') orelse continue;
                marked_rows += 1;
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, row[mark + 1 ..], style.end));
            }
            try std.testing.expectEqual(@as(usize, 1), marked_rows);
        }
    };
}

test "a wrapped tool status row draws its indent plain and keeps its text's style and link" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const Case = struct { text: []const u8, rows: []const []const u8 };
    const cases = [_]Case{
        // A reset at the cut goes to the next row with the text after it.
        .{ .text = "\x1b[7maaaaaaaaaa\x1b[0mbbbbbb", .rows = &.{ "rrrrrrrrrr", "........" } },
        // A link that opens at the cut, and one that closes there.
        .{ .text = "aaaaaaaaaa" ++ link ++ "bbbbbb" ++ link_close, .rows = &.{ "..........", "..llllll" } },
        .{ .text = link ++ "aaaaaaaaaa" ++ link_close ++ "bbbbbb", .rows = &.{ "llllllllll", "........" } },
        // A link and an underline that go on past a wrap at a space.
        .{ .text = link ++ "aaaa bbbb cccc" ++ link_close, .rows = &.{ "lllllllll", "..llll" } },
        .{ .text = "\x1b[4maaaa bbbb cccc\x1b[0m", .rows = &.{ "uuuuuuuuu", "..uuuu" } },
    };
    const Form = enum { preview, full, wrap };
    for (cases) |case| {
        for ([_]Form{ .preview, .full, .wrap }) |form| {
            const out = switch (form) {
                .preview => try formatToolStatusPreview(alloc, case.text, 10),
                .full => try formatFullToolStatus(alloc, case.text, 10),
                .wrap => try wrapFullToolStatus(alloc, case.text, 10, "  "),
            };
            defer alloc.free(out);
            errdefer std.debug.print("{s} of {any}: {any}\n", .{ @tagName(form), case.text, out });

            // Drawn in one pass, as the terminal gets them.
            var whole = try vt_emulator.Grid.init(alloc, 10, @intCast(case.rows.len));
            defer whole.deinit();
            try whole.feed(out);
            for (case.rows, 1..) |mask, row| try expectToolStatusRowCells(&whole, @intCast(row), mask);

            // And each row alone, as a redraw of one row gets it.
            var rows = std.mem.splitScalar(u8, out, '\n');
            var count: usize = 0;
            while (rows.next()) |row_bytes| : (count += 1) {
                var alone = try vt_emulator.Grid.init(alloc, 10, 1);
                defer alone.deinit();
                try alone.feed(row_bytes);
                try expectToolStatusRowCells(&alone, 1, case.rows[count]);
            }
            try std.testing.expectEqual(case.rows.len, count);
        }
    }
}

test "tool status preview closes a link that its cut leaves open before the marker" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16, want: []const u8 };
    const cases = [_]Case{
        // The second row's cut comes inside the link.
        .{
            .text = "first\n\x1b]8;;https://example.com\x1b\\aaaaaaaaaaaaaaaaaaaa\x1b]8;;\x1b\\ done",
            .cols = 11,
            .want = "first\n  \x1b]8;;https://example.com\x1b\\aaaaaa\x1b]8;;\x1b\\...\x1b[0m",
        },
        // The link opens on the first row and is still open at the cut. It
        // closes at the first row's end and opens again after the indent.
        .{
            .text = "\x1b]8;;https://example.com\x1b\\aaaa bbbb cccc dddd eeee",
            .cols = 11,
            .want = "\x1b]8;;https://example.com\x1b\\aaaa bbbb\x1b]8;;\x1b\\\n  \x1b]8;;https://example.com\x1b\\cccc\x1b]8;;\x1b\\...\x1b[0m",
        },
        // The text closes its link before the cut, so no second close.
        .{
            .text = "first\n\x1b]8;;https://example.com\x1b\\aa\x1b]8;;\x1b\\ bbbbbbbbbbbbbbbb",
            .cols = 11,
            .want = "first\n  \x1b]8;;https://example.com\x1b\\aa\x1b]8;;\x1b\\ bbb...\x1b[0m",
        },
        // A link with parameters that ends in BEL instead of ST.
        .{
            .text = "first\n\x1b]8;id=1;https://example.com\x07aaaaaaaaaaaaaaaaaaaa\x1b]8;;\x07 done",
            .cols = 11,
            .want = "first\n  \x1b]8;id=1;https://example.com\x07aaaaaa\x1b]8;;\x1b\\...\x1b[0m",
        },
        // At 3 columns the marker takes the whole second row, so the link
        // that the first row opens closes at that row's end and does not
        // open again.
        .{
            .text = "\x1b]8;;https://example.com\x1b\\aaaaaaaaaa",
            .cols = 3,
            .want = "\x1b]8;;https://example.com\x1b\\aaa\x1b]8;;\x1b\\\n...\x1b[0m",
        },
    };
    for (cases) |case| {
        const out = try formatToolStatusPreview(alloc, case.text, case.cols);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

test "a malformed link escape does not stop the link tracker" {
    // No second `;`: the terminal reads no link, and the link after it counts.
    try std.testing.expect(linkOpenAfter("\x1b]8;https://bad\x1b\\aa\x1b]8;;https://example.com\x1b\\bb"));
    // A link that closes after a malformed escape is closed.
    try std.testing.expect(!linkOpenAfter("\x1b]8;;https://example.com\x1b\\aa\x1b]8;bad\x07bb\x1b]8;;\x1b\\cc"));
    // The malformed escape itself opens and closes nothing.
    try std.testing.expect(linkOpenAfter("\x1b]8;;https://example.com\x1b\\aa\x1b]8;bad\x1b\\bb"));
    try std.testing.expect(!linkOpenAfter("aa\x1b]8;bad\x1b\\bb"));
    // An escape with no terminator runs to the end of the text and changes nothing.
    try std.testing.expect(!linkOpenAfter("aa\x1b]8;bad"));
    try std.testing.expect(linkOpenAfter("\x1b]8;;https://example.com\x1b\\aa\x1b]8;bad"));
    // An escape with an empty payload has no second `;` either.
    try std.testing.expect(!linkOpenAfter("\x1b]8;\x07"));
    try std.testing.expect(!linkOpenAfter("\x1b]8;\x1b\\"));
    try std.testing.expect(linkOpenAfter("\x1b]8;;https://example.com\x1b\\aa\x1b]8;\x07bb"));
}

test "openLinkAfter returns the sequence that opened the link still open" {
    const bel = "\x1b]8;id=1;https://example.com\x07";
    const st = "\x1b]8;;https://other.example\x1b\\";
    try std.testing.expect(openLinkAfter("") == null);
    try std.testing.expect(openLinkAfter("aa") == null);
    // The whole sequence, with its parameters and terminator.
    try std.testing.expectEqualStrings(bel, openLinkAfter("aa" ++ bel ++ "bb").?);
    // A later link takes its place.
    try std.testing.expectEqualStrings(st, openLinkAfter(bel ++ "aa" ++ st ++ "bb").?);
    // A close ends it.
    try std.testing.expect(openLinkAfter(bel ++ "aa\x1b]8;;\x1b\\bb") == null);
    // A malformed escape changes nothing.
    try std.testing.expectEqualStrings(st, openLinkAfter(st ++ "aa\x1b]8;bad\x1b\\bb").?);
}

test "tool status cuts read past a malformed link escape" {
    const alloc = std.testing.allocator;
    // The preview still closes the link that opens after a malformed escape.
    const preview = try formatToolStatusPreview(
        alloc,
        "first\n\x1b]8;bad\x1b\\\x1b]8;;https://example.com\x1b\\aaaaaaaaaaaaaaaaaaaa done",
        11,
    );
    defer alloc.free(preview);
    try std.testing.expectEqualStrings(
        "first\n  \x1b]8;bad\x1b\\\x1b]8;;https://example.com\x1b\\aaaaaa\x1b]8;;\x1b\\...\x1b[0m",
        preview,
    );
    // The compact row does not close again a link that closed after one.
    const compact = try formatCompactCommandStatus(
        alloc,
        "\x1b]8;;https://example.com\x1b\\aa\x1b]8;bad\x1b\\\x1b]8;;\x1b\\ bbbbbbbbbb",
        6,
    );
    defer alloc.free(compact);
    try std.testing.expectEqualStrings(
        "\x1b]8;;https://example.com\x1b\\aa\x1b]8;bad\x1b\\\x1b]8;;\x1b\\ bb\u{2026}\x1b[0m",
        compact,
    );
}

test "compact tool status closes a link that its cut leaves open before the marker" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .text = "\x1b]8;;https://example.com\x1b\\aaaaaaaaaa\x1b]8;;\x1b\\ done",
            .want = "\x1b]8;;https://example.com\x1b\\aaaaa\x1b]8;;\x1b\\\u{2026}\x1b[0m",
        },
        .{
            .text = "\x1b]8;id=1;https://example.com\x07aaaaaaaaaa",
            .want = "\x1b]8;id=1;https://example.com\x07aaaaa\x1b]8;;\x1b\\\u{2026}\x1b[0m",
        },
        // A style that starts right at the cut is left out with its text,
        // so the marker is plain and needs no reset.
        .{
            .text = "aaaaa\x1b[1mbbbb",
            .want = "aaaaa\u{2026}",
        },
        // The text closes its link before the cut, so no second close.
        .{
            .text = "\x1b]8;;https://example.com\x1b\\aa\x1b]8;;\x1b\\ bbbbbbbbbb",
            .want = "\x1b]8;;https://example.com\x1b\\aa\x1b]8;;\x1b\\ bb\u{2026}\x1b[0m",
        },
        // The first line fits, and the marker stands for the next lines, so a
        // style or a link that opens at the first line's end, for them, stays out.
        .{
            .text = "ab\x1b[1m\ncd",
            .want = "ab\u{2026}",
        },
        .{
            .text = "ab\x1b]8;;https://example.com\x1b\\\ncd\x1b]8;;\x1b\\",
            .want = "ab\u{2026}",
        },
        // A link that the first line leaves open still closes first.
        .{
            .text = "\x1b]8;;https://example.com\x1b\\ab\ncd",
            .want = "\x1b]8;;https://example.com\x1b\\ab\x1b]8;;\x1b\\\u{2026}\x1b[0m",
        },
    };
    for (cases) |case| {
        const out = try formatCompactCommandStatus(alloc, case.text, 6);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
    }
}

/// Feeds `bytes`, rows that end with a line feed, into a grid of `cols` and
/// `rows`, and checks whether every cell of the omission marker, the dots or
/// the ellipsis, is plain: in no style, no color, and no link.
fn expectToolStatusMarkerPlain(bytes: []const u8, cols: u16, rows: u16, plain: bool) !void {
    const alloc = std.testing.allocator;
    const fed = try std.mem.replaceOwned(u8, alloc, bytes, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(fed);
    var marker_cells: usize = 0;
    for (1..rows + 1) |row| for (1..cols + 1) |col| {
        const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
        if (cell.codepoint != '.' and cell.codepoint != 0x2026) continue;
        marker_cells += 1;
        try std.testing.expectEqual(plain, cell.style.eql(.{}));
    };
    try std.testing.expect(marker_cells > 0);
}

/// Texts whose style, of each kind a cell can draw, ends right after `kept`,
/// where the cut falls, so the marker after them draws plain. `between`
/// comes before the end: the space where the row breaks, or an opener for
/// the text the cut leaves out.
fn styleEndsBeforeCut(comptime kept: []const u8, comptime between: []const u8) [7][]const u8 {
    const rest = "bbbbbbbb";
    return .{
        "\x1b[2m" ++ kept ++ between ++ "\x1b[22m" ++ rest,
        "\x1b[4m" ++ kept ++ between ++ "\x1b[24m" ++ rest,
        "\x1b[7m" ++ kept ++ between ++ "\x1b[27m" ++ rest,
        "\x1b[9m" ++ kept ++ between ++ "\x1b[29m" ++ rest,
        "\x1b[48;5;75m" ++ kept ++ between ++ "\x1b[49m" ++ rest,
        "\x1b[38;2;1;2;3m\x1b[48;5;1m" ++ kept ++ between ++ "\x1b[0m" ++ rest,
        "\x1b]8;;https://fx.sh\x1b\\" ++ kept ++ between ++ "\x1b]8;;\x1b\\" ++ rest,
    };
}

test "tool status cuts keep the style ends right before their marker" {
    // The cut keeps a 22, a 23, or a 39 that ends a style at the end of the
    // row before the marker, so the marker does not draw bold, italic, or in
    // the text's color.
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, plain: bool };
    for ([_]Case{
        .{ .text = "first\n\x1b[1maaaa\x1b[22m bbbb cccc", .plain = true },
        .{ .text = "first\n\x1b[3maaaaaa\x1b[23mbbbbbbbb", .plain = true },
        .{ .text = "first\n\x1b[38;5;75maaaa\x1b[39m\nthird", .plain = true },
        .{ .text = "first\n\x1b[1maaaa\x1b[4m\u{0301}\x1b[22;24m bbbb cccc", .plain = true },
        // A cut inside a styled run still draws the marker in its style.
        .{ .text = "first\n\x1b[1maaaaaabbbbbbbb", .plain = false },
    }) |case| {
        errdefer std.debug.print("preview of {any}\n", .{case.text});
        const out = try formatToolStatusPreview(alloc, case.text, 11);
        defer alloc.free(out);
        try expectToolStatusMarkerPlain(out, 11, 2, case.plain);
    }
    // Each style a cell draws, and a
    // link, ends before the marker too.
    for (styleEndsBeforeCut("aaaaaa", "") ++ styleEndsBeforeCut("aaaa", " ")) |second| {
        const text = try std.mem.concat(alloc, u8, &.{ "first\n", second });
        defer alloc.free(text);
        errdefer std.debug.print("preview of {any}\n", .{text});
        const out = try formatToolStatusPreview(alloc, text, 11);
        defer alloc.free(out);
        try expectToolStatusMarkerPlain(out, 11, 2, true);
    }
    for ([_]Case{
        .{ .text = "\x1b[1mabcde\x1b[22mfghij", .plain = true },
        .{ .text = "\x1b[38;5;75mab\x1b[39m\ncd", .plain = true },
        .{ .text = "\x1b[3mabcde\x1b[4m\u{0301}\x1b[23;24mfghij", .plain = true },
        .{ .text = "\x1b[1mabcdefghij", .plain = false },
        // An opener for the text the
        // cut leaves out, right before the end, stays out with that text.
        .{ .text = "\x1b[1mabcde\x1b[38;5;75m\x1b[22mfghij", .plain = true },
        .{ .text = "\x1b[1mabcde\x1b]8;;https://fx.sh\x1b\\\x1b[22mfghij\x1b]8;;\x1b\\", .plain = true },
        // A tab draws, so the end after
        // it is for the text after it, and the marker keeps the style.
        .{ .text = "\x1b[1mabcde\x1b[4m\t\x1b[22mfghij", .plain = false },
    }) |case| {
        errdefer std.debug.print("compact row of {any}\n", .{case.text});
        const out = try formatCompactCommandStatus(alloc, case.text, 6);
        defer alloc.free(out);
        try expectToolStatusMarkerPlain(out, 6, 1, case.plain);
    }
    for (styleEndsBeforeCut("aaaaa", "") ++ styleEndsBeforeCut("aaaaa", "\x1b[1m")) |text| {
        errdefer std.debug.print("compact row of {any}\n", .{text});
        const out = try formatCompactCommandStatus(alloc, text, 6);
        defer alloc.free(out);
        try expectToolStatusMarkerPlain(out, 6, 1, true);
    }
    // The colon group `0:1` is no reset, so the SGR that turns on bold and
    // dim does not stay before the marker.
    for ([_][]const u8{ "hello\x1b[38;2;1;2;0:1mworld", "hello\x1b[38;2;1;2;:1mworld", "hello\x1b[1;0:1mworld" }) |text| {
        errdefer std.debug.print("compact row of {any}\n", .{text});
        const out = try formatCompactCommandStatus(alloc, text, 6);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("hello\u{2026}", out);
    }
}

test "a tool row cut that draws nothing keeps no style end of its text" {
    // With no column drawn, the text opens no style for an end to end, so
    // the end would end the row's own style, and the marker would draw
    // outside it.
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, cols: u16 };
    for ([_]Case{
        .{ .text = "\x1b[39mhello", .cols = 1 },
        .{ .text = "\x1b[0m\u{6f22}ab", .cols = 2 },
    }) |case| {
        const out = try formatCompactCommandStatus(alloc, case.text, case.cols);
        defer alloc.free(out);
        try std.testing.expectEqualStrings("\u{2026}", out);
        // The marker draws in the row's own color.
        const fed = try std.mem.concat(alloc, u8, &.{ "\x1b[38;5;3m", out });
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, case.cols, 1);
        defer grid.deinit();
        try grid.feed(fed);
        const marker = grid.cellAt(1, 1).?;
        try std.testing.expectEqual(@as(u21, 0x2026), marker.codepoint);
        try std.testing.expect(marker.style.eql(.{ .fg = .{ .indexed = 3 } }));
    }
}

test "a tool status preview keeps the style ends after an opener right before its cut" {
    // The row's scan ends before an opener at the cut, so the slice after the
    // row's text is empty, but the style end after the opener stays, and the
    // marker does not draw bold.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://fx.sh\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const Case = struct { text: []const u8, plain: bool };
    for ([_]Case{
        .{ .text = "first\n\x1b[1maaaaaa\x1b[38;5;75m\x1b[22mbbbbbbbb", .plain = true },
        .{ .text = "first\n\x1b[1maaaa\x1b[4m\x1b[22m bbbb cccc", .plain = true },
        .{ .text = "first\n\x1b[1maaaaaa" ++ link ++ "\x1b[22mbbbbbbbb" ++ close, .plain = true },
        .{ .text = "first\n\x1b[1maaaa\x1b[38;5;75m\x1b[0m bbbb cccc", .plain = true },
        // A style end on the next line ends nothing on this row.
        .{ .text = "first\n\x1b[1maaaaaa\x1b[38;5;75m\n\x1b[22mthird", .plain = false },
        // Nor does one
        // after a carriage return, and a tab draws, so the end after it is
        // for the text after it, and the marker keeps the style.
        .{ .text = "first\n\x1b[1maaaaaa\x1b[38;5;75m\r\x1b[22mthird", .plain = false },
        .{ .text = "first\n\x1b[1maaaaaa\x1b[38;5;75m\r\n\x1b[22mthird", .plain = false },
        .{ .text = "first\n\x1b[1maaaaaa\x1b[38;5;75m\t\x1b[22mbbbbbbbb", .plain = false },
        .{ .text = "first\n\x1b[2;4;7;9;48;5;1maaaaaa\x1b[38;5;75m\t\x1b[0mbbbbbbbb", .plain = false },
        // A tab inside a sequence is no tab of the text: the end after the
        // link's opener still stays.
        .{ .text = "first\n\x1b[1maaaaaa\x1b]8;;https://fx.sh/a\tb\x1b\\\x1b[22mbbbbbbbb" ++ close, .plain = true },
    }) |case| {
        errdefer std.debug.print("preview of {any}\n", .{case.text});
        const out = try formatToolStatusPreview(alloc, case.text, 11);
        defer alloc.free(out);
        try expectToolStatusMarkerPlain(out, 11, 2, case.plain);
    }
}

test "tool status preview puts its marker after the last word before a long word" {
    const alloc = std.testing.allocator;
    const out = try formatToolStatusPreview(alloc, "first\naaaa  bbbbbbb", 11);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("first\n  aaaa...", out);
}

test "a notice keeps a style that opens right before a line break for the text after it" {
    const alloc = std.testing.allocator;
    const Case = struct { body: []const u8, after: []const u8, bold: bool, underline: bool };
    const cases = [_]Case{
        .{ .body = "abc\x1b[1m\ndef", .after = "def", .bold = true, .underline = false },
        // A link's text is underlined.
        .{ .body = link_rows.test_link_a ++ "abc\n\x1b[1m\ndef" ++ link_rows.link_close, .after = "def", .bold = true, .underline = true },
        .{ .body = "f\x1b[4m\x1b]8;;\x07\n\n\u{4e2d}wordy", .after = "\u{4e2d}wordy", .bold = false, .underline = true },
    };
    for (cases) |case| for ([_]u16{ 4, 8, 12, 40 }) |cols| for (notice_link_test_styles) |styles| {
        errdefer std.debug.print("body {f} at {d} columns, reset {f}\n", .{ std.zig.fmtString(case.body), cols, std.zig.fmtString(styles.reset_style) });
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = case.body }, styles, cols);
        defer alloc.free(rendered);
        if (styles.reset_style.len > 0) {
            const doubled = try std.mem.concat(alloc, u8, &.{ styles.reset_style, styles.reset_style });
            defer alloc.free(doubled);
            var rows = std.mem.splitScalar(u8, rendered, '\n');
            while (rows.next()) |row| try std.testing.expect(!std.mem.endsWith(u8, row, doubled));
        }
        const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, cols, 12);
        defer grid.deinit();
        try grid.feed(fed);
        _ = try expectPlainContinuationIndent(rendered, &grid);

        var drawn: std.ArrayList(vt_emulator.Cell) = .empty;
        defer drawn.deinit(alloc);
        for (1..grid.rows + 1) |row| for (1..grid.cols + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            if (cell.width > 0 and cell.codepoint != ' ') try drawn.append(alloc, cell);
        };
        const count = try std.unicode.utf8CountCodepoints(case.after);
        try std.testing.expect(drawn.items.len >= count);
        var codepoints = (try std.unicode.Utf8View.init(case.after)).iterator();
        for (drawn.items[drawn.items.len - count ..]) |cell| {
            try std.testing.expectEqual(codepoints.nextCodepoint().?, cell.codepoint);
            try std.testing.expectEqual(case.bold, cell.style.flags.bold);
            try std.testing.expectEqual(case.underline, cell.style.flags.underline);
        }
    };
}

test "a notice row opens again the styles its text carries in" {
    const alloc = std.testing.allocator;
    const Case = struct { body: []const u8, cols: u16, after: []const u8, bold: bool, underline: bool };
    const cases = [_]Case{
        // A style that opens right before the space where the row breaks.
        .{ .body = "aa\x1b[4m bbbbbb", .cols = 9, .after = "bbbbbb", .bold = false, .underline = true },
        // One between the spaces there.
        .{ .body = "aa \x1b[1m bbbbbb", .cols = 9, .after = "bbbbbb", .bold = true, .underline = false },
        // One set earlier on the row.
        .{ .body = "aa \x1b[4mbbbbbb cccccc", .cols = 13, .after = "cccccc", .bold = false, .underline = true },
        // One right before a line break.
        .{ .body = "abc\x1b[1m\ndef", .cols = 12, .after = "def", .bold = true, .underline = false },
        // A style turned off where the row breaks stays off, and one turned
        // off on the row too.
        .{ .body = "aa\x1b[1mbb \x1b[22m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false },
        .{ .body = "aa\x1b[1mbb\x1b[22m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false },
    };
    const production: Styles = .{ .reset_style = "\x1b[0m", .system_notice_text_style = "\x1b[38;5;245m" };
    for (cases) |case| for ([_]bool{ false, true }) |is_production| {
        errdefer std.debug.print("body {f} at {d} columns, production styles {}\n", .{ std.zig.fmtString(case.body), case.cols, is_production });
        const styles: Styles = if (is_production) production else .{};
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = case.body }, styles, case.cols);
        defer alloc.free(rendered);
        const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, case.cols, 6);
        defer grid.deinit();
        try grid.feed(fed);
        _ = try expectPlainContinuationIndent(rendered, &grid);

        // `after` is the text the last row draws.
        var drawn: std.ArrayList(vt_emulator.Cell) = .empty;
        defer drawn.deinit(alloc);
        for (1..grid.rows + 1) |row| for (1..grid.cols + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            if (cell.width > 0 and cell.codepoint != ' ') try drawn.append(alloc, cell);
        };
        try std.testing.expect(drawn.items.len >= case.after.len);
        for (drawn.items[drawn.items.len - case.after.len ..], case.after) |cell, byte| {
            try std.testing.expectEqual(@as(u21, byte), cell.codepoint);
            try std.testing.expectEqual(case.bold, cell.style.flags.bold);
            try std.testing.expectEqual(case.underline, cell.style.flags.underline);
        }
    };
}

/// Checks that each row of `rendered` after the first starts, on `grid`,
/// with its two indent cells as plain spaces: no style and no link.
/// The rows come from the line breaks, not from what a row
/// writes before its text, so a style written on the indent fails too. For
/// notices whose rows all take the indent. Returns how many rows it checked.
fn expectPlainContinuationIndent(rendered: []const u8, grid: *const vt_emulator.Grid) !usize {
    const rows = std.mem.count(u8, rendered, "\n") + 1;
    for (2..rows + 1) |row| for (1..3) |col| {
        const cell = grid.cellAt(@intCast(row), @intCast(col)) orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("indent cell at row {d}, column {d}: {any}\n", .{ row, col, cell });
        try std.testing.expectEqual(@as(u21, ' '), cell.codepoint);
        try std.testing.expect(cell.style.eql(.{}));
    };
    return rows - 1;
}

/// Renders `notice` in `styles` at `cols` columns on a VT grid and returns
/// the cells of the last characters it draws, which are `after`, a text
/// with no space. It checks each continuation row's indent
/// (`expectPlainContinuationIndent`) and adds the rows it checked to
/// `indent_rows`. The caller owns the cells.
fn noticeLastCells(alloc: Allocator, notice: types.SemanticNotice, styles: Styles, cols: u16, after: []const u8, indent_rows: *usize) ![]vt_emulator.Cell {
    const rendered = try renderSemanticNotice(alloc, notice, styles, cols);
    defer alloc.free(rendered);
    errdefer std.debug.print("rendered {f}\n", .{std.zig.fmtString(rendered)});
    const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, cols, 12);
    defer grid.deinit();
    try grid.feed(fed);
    indent_rows.* += try expectPlainContinuationIndent(rendered, &grid);
    var drawn: std.ArrayList(vt_emulator.Cell) = .empty;
    defer drawn.deinit(alloc);
    for (1..grid.rows + 1) |row| for (1..grid.cols + 1) |col| {
        const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
        if (cell.width > 0 and cell.codepoint != ' ') try drawn.append(alloc, cell);
    };
    try std.testing.expect(drawn.items.len >= after.len);
    const last = drawn.items[drawn.items.len - after.len ..];
    for (last, after) |cell, byte| try std.testing.expectEqual(@as(u21, byte), cell.codepoint);
    return alloc.dupe(vt_emulator.Cell, last);
}

test "a notice's detail and wrapped body rows take no style that ended before them" {
    const alloc = std.testing.allocator;
    const Case = struct { notice: types.SemanticNotice, cols: u16, after: []const u8, bold: bool };
    const cases = [_]Case{
        // The detail takes none of the body's open styles.
        .{ .notice = .{ .topic = "warn", .tone = .warning, .body = "\x1b[1m\x1b[31mred body", .detail = "detail" }, .cols = 40, .after = "detail", .bold = false },
        .{ .notice = .{ .topic = "warn", .tone = .warning, .body = "\x1b[1m\x1b[31mred body", .detail = "detail" }, .cols = 12, .after = "detail", .bold = false },
        // A style that opens in the detail still goes on over its rows.
        .{ .notice = .{ .topic = "warn", .tone = .warning, .body = "body", .detail = "\x1b[1mdddd eeee" }, .cols = 8, .after = "eeee", .bold = true },
        // A wrapped body row takes none of the topic's styles.
        .{ .notice = .{ .topic = "\x1b[1m\x1b[31minfo", .tone = .information, .body = "first second" }, .cols = 14, .after = "second", .bold = false },
        .{ .notice = .{ .topic = "\x1b[1m\x1b[31minfo", .tone = .information, .body = "first second" }, .cols = 40, .after = "second", .bold = false },
        // A topic that wraps, so its own rows' indents are checked too.
        // At 8 columns its colon takes a row of its own.
        .{ .notice = .{ .topic = "safety review", .tone = .information, .body = "first second" }, .cols = 8, .after = "second", .bold = false },
        .{ .notice = .{ .topic = "\x1b[1m\x1b[31msafety review", .tone = .information, .body = "first second" }, .cols = 10, .after = "second", .bold = false },
    };
    var indent_rows: usize = 0;
    for (cases) |case| for (notice_link_test_styles) |styles| {
        errdefer std.debug.print("notice {any} at {d} columns, reset {f}\n", .{ case.notice, case.cols, std.zig.fmtString(styles.reset_style) });
        const cells = try noticeLastCells(alloc, case.notice, styles, case.cols, case.after, &indent_rows);
        defer alloc.free(cells);
        // The detail draws in the dim style, and the body in its own color.
        const in_detail = std.mem.find(u8, case.notice.detail, case.after) != null;
        const base_fg: vt_emulator.Color = if (in_detail or styles.system_notice_text_style.len == 0) .default else .{ .indexed = 250 };
        for (cells) |cell| {
            try std.testing.expectEqual(case.bold, cell.style.flags.bold);
            try std.testing.expect(cell.style.fg.eql(base_fg));
            try std.testing.expectEqual(in_detail and styles.dim_style.len > 0, cell.style.flags.dim);
        }
    };
    try std.testing.expect(indent_rows > 0);
}

test "a notice row break keeps the styles its skipped escapes leave, colors too, in both style sets" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const Case = struct { body: []const u8, cols: u16, after: []const u8, bold: bool, underline: bool, fg: ?vt_emulator.Color = null, bg: vt_emulator.Color = .default };
    const cases = [_]Case{
        // An opener and a reset or an off code where the row breaks.
        .{ .body = "aa\x1b[1mbb\x1b[4m\x1b[0m\ncc", .cols = 12, .after = "cc", .bold = false, .underline = false },
        .{ .body = "aa\x1b[1mbb\x1b[4m\x1b[0m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false },
        .{ .body = "aa\x1b[1mbb\x1b[4m\x1b[22m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = true },
        .{ .body = "aa\x1b[1mbb\x1b[4m\x1b[22m\ncc", .cols = 12, .after = "cc", .bold = false, .underline = true },
        .{ .body = "aa\x1b[1mbb" ++ link ++ "\x1b[22m cccccc" ++ link_close, .cols = 9, .after = "cccccc", .bold = false, .underline = true },
        // Colors go on over the break, and one turned off stays off.
        .{ .body = "aa\x1b[38;5;196m\x1b[48;5;21mbb cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false, .fg = .{ .indexed = 196 }, .bg = .{ .indexed = 21 } },
        .{ .body = "aa\x1b[38;2;1;2;3mbb\ncc", .cols = 12, .after = "cc", .bold = false, .underline = false, .fg = .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } } },
        .{ .body = "aa\x1b[31mbb\x1b[39m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false },
        .{ .body = "aa\x1b[44mbb \x1b[49m cccccc", .cols = 9, .after = "cccccc", .bold = false, .underline = false },
    };
    var indent_rows: usize = 0;
    for (cases) |case| for (notice_link_test_styles) |styles| {
        errdefer std.debug.print("body {f} at {d} columns, reset {f}\n", .{ std.zig.fmtString(case.body), case.cols, std.zig.fmtString(styles.reset_style) });
        const cells = try noticeLastCells(alloc, .{ .topic = "", .tone = .warning, .body = case.body }, styles, case.cols, case.after, &indent_rows);
        defer alloc.free(cells);
        const base_fg: vt_emulator.Color = if (styles.system_notice_text_style.len == 0) .default else .{ .indexed = 250 };
        for (cells) |cell| {
            try std.testing.expectEqual(case.bold, cell.style.flags.bold);
            try std.testing.expectEqual(case.underline, cell.style.flags.underline);
            try std.testing.expect(cell.style.fg.eql(case.fg orelse base_fg));
            try std.testing.expect(cell.style.bg.eql(case.bg));
        }
    };
    try std.testing.expect(indent_rows > 0);
}

test "a blank notice row writes no style, and a plain notice no escape" {
    const alloc = std.testing.allocator;
    for (notice_link_test_styles) |styles| for ([_][]const u8{ "aa\x1b[41m\n\nbb", "aa\x1b[1m \n\n bb", "aa\n\nbb" }) |body| {
        errdefer std.debug.print("body {f}, reset {f}\n", .{ std.zig.fmtString(body), std.zig.fmtString(styles.reset_style) });
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .warning, .body = body }, styles, 12);
        defer alloc.free(rendered);
        errdefer std.debug.print("rendered {f}\n", .{std.zig.fmtString(rendered)});
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        _ = rows.next();
        const blank = rows.next().?;
        try std.testing.expectEqualStrings("", std.mem.trim(u8, blank, " "));
    };
    for ([_]types.SemanticNotice{
        .{ .topic = "", .tone = .warning, .body = "aa bb cc\n\ndd" },
        .{ .topic = "system", .tone = .information, .body = "first second third", .detail = "a detail line" },
    }) |notice| for ([_]u16{ 6, 12, 40 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, notice, .{}, cols);
        defer alloc.free(rendered);
        errdefer std.debug.print("{d} columns: rendered {f}\n", .{ cols, std.zig.fmtString(rendered) });
        try std.testing.expect(std.mem.findScalar(u8, rendered, 0x1b) == null);
    };
}

test "a notice's open link stays out of its detail and out of the body after its topic" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    // `linked` letters draw only in the link's own text, and `plain` ones
    // only in the text after the boundary.
    const Case = struct { notice: types.SemanticNotice, cols: u16, linked: []const u8, plain: []const u8 };
    const cases = [_]Case{
        // The body's link goes on over its own wrapped rows, not the detail's.
        .{ .notice = .{ .topic = "warn", .tone = .warning, .body = link ++ "bcd efg", .detail = "XYZ" }, .cols = 40, .linked = "bcdefg", .plain = "XYZ" },
        .{ .notice = .{ .topic = "warn", .tone = .warning, .body = link ++ "bcd efg", .detail = "XYZ WVU" }, .cols = 8, .linked = "bcdefg", .plain = "XYZWVU" },
        // The topic's link covers the topic, not the body after the label.
        .{ .notice = .{ .topic = link ++ "info", .tone = .information, .body = "XXX YYYY" }, .cols = 40, .linked = "nfo", .plain = "XY" },
        .{ .notice = .{ .topic = link ++ "info", .tone = .information, .body = "XXX YYYY" }, .cols = 14, .linked = "nfo", .plain = "XY" },
        // A topic's link goes on over the topic's own wrapped rows, closed in
        // the topic or not.
        .{ .notice = .{ .topic = link ++ "foo bar" ++ notice_osc8_close, .tone = .information, .body = "XXX YYYY" }, .cols = 8, .linked = "fobar", .plain = "XY" },
        .{ .notice = .{ .topic = link ++ "foo bar", .tone = .information, .body = "XXX YYYY" }, .cols = 8, .linked = "fobar", .plain = "XY" },
    };
    var indent_rows: usize = 0;
    for (cases) |case| for (notice_link_test_styles) |styles| {
        errdefer std.debug.print("notice {any} at {d} columns, reset {f}\n", .{ case.notice, case.cols, std.zig.fmtString(styles.reset_style) });
        const rendered = try renderSemanticNotice(alloc, case.notice, styles, case.cols);
        defer alloc.free(rendered);
        errdefer std.debug.print("rendered {f}\n", .{std.zig.fmtString(rendered)});
        const fed = try std.mem.replaceOwned(u8, alloc, rendered, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, case.cols, 12);
        defer grid.deinit();
        try grid.feed(fed);
        indent_rows += try expectPlainContinuationIndent(rendered, &grid);
        try link_rows.expectRowsLinkTheirOwnText(rendered);

        var plain_cells: usize = 0;
        for (1..grid.rows + 1) |row| for (1..grid.cols + 1) |col| {
            const cell = grid.cellAt(@intCast(row), @intCast(col)).?;
            if (cell.width == 0 or cell.codepoint > 0x7f) continue;
            errdefer std.debug.print("cell {u} at row {d}, column {d}: {any}\n", .{ cell.codepoint, row, col, cell });
            const byte: u8 = @intCast(cell.codepoint);
            if (std.mem.findScalar(u8, case.linked, byte) != null) try std.testing.expect(cell.style.hyperlink_id != 0);
            if (std.mem.findScalar(u8, case.plain, byte) != null) {
                try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
                try std.testing.expect(!cell.style.flags.underline);
                plain_cells += 1;
            }
        };
        // Every character after the boundary drew.
        var want: usize = 0;
        for ([_][]const u8{ case.notice.body, case.notice.detail }) |text| for (text) |byte| {
            if (std.mem.findScalar(u8, case.plain, byte) != null) want += 1;
        };
        try std.testing.expectEqual(want, plain_cells);
    };
    try std.testing.expect(indent_rows > 0);

    // Text after the boundary breaks at `/` as it does after plain text: the
    // body on the label's row after the topic's link, and the detail after
    // the body's link. `breaks`: the plain notice breaks after `aaa/`, which
    // a body's own link does not.
    const SlashCase = struct { linked: types.SemanticNotice, plain: types.SemanticNotice, cols: u16, breaks: bool = true };
    const slash_cases = [_]SlashCase{
        .{
            .linked = .{ .topic = link ++ "info", .tone = .information, .body = "aaa/bbbbbbbb" },
            .plain = .{ .topic = "info", .tone = .information, .body = "aaa/bbbbbbbb" },
            .cols = 15,
        },
        .{
            .linked = .{ .topic = "warn", .tone = .warning, .body = link ++ "see", .detail = "aaa/bbbbbbbb" },
            .plain = .{ .topic = "warn", .tone = .warning, .body = "see", .detail = "aaa/bbbbbbbb" },
            .cols = 10,
        },
        .{
            .linked = .{ .topic = link ++ "info", .tone = .information, .body = link ++ "aaa/bbbbbbbb" },
            .plain = .{ .topic = "info", .tone = .information, .body = link ++ "aaa/bbbbbbbb" },
            .cols = 15,
            .breaks = false,
        },
    };
    for (slash_cases) |case| for (notice_link_test_styles) |styles| {
        const linked = try renderSemanticNotice(alloc, case.linked, styles, case.cols);
        defer alloc.free(linked);
        errdefer std.debug.print("linked {f}\n", .{std.zig.fmtString(linked)});
        try link_rows.expectRowsLinkTheirOwnText(linked);
        const plain = try renderSemanticNotice(alloc, case.plain, styles, case.cols);
        defer alloc.free(plain);
        const linked_rows = try visibleRowsForTest(alloc, linked);
        defer alloc.free(linked_rows);
        defer freeRowsForTest(alloc, linked_rows);
        const plain_rows = try visibleRowsForTest(alloc, plain);
        defer alloc.free(plain_rows);
        defer freeRowsForTest(alloc, plain_rows);
        var breaks = false;
        for (plain_rows) |row| breaks = breaks or std.mem.endsWith(u8, row, "aaa/");
        try std.testing.expectEqual(case.breaks, breaks);
        try std.testing.expectEqual(plain_rows.len, linked_rows.len);
        for (plain_rows, linked_rows) |want, got| try std.testing.expectEqualStrings(want, got);
    };
}

test "a notice line cut at a run of spaces ends at its last word" {
    const Case = struct { text: []const u8, width: usize, first: []const u8, rest: []const u8 };
    const cases = [_]Case{
        // The run crosses the cut.
        .{ .text = "aaaa  bbbb", .width = 5, .first = "aaaa", .rest = "bbbb" },
        // The run comes before the last space that fits.
        .{ .text = "aa  bbbbbb", .width = 7, .first = "aa", .rest = "bbbbbb" },
        // A tab in the run stays off the line too.
        .{ .text = "aa \t bbbbbb", .width = 8, .first = "aa", .rest = "bbbbbb" },
        // An escape ends the run, so the space before it stays. A style that
        // opens before the break is left off both lines; the next row opens
        // it again ("a notice row opens again the styles its text carries in").
        .{ .text = "aa \x1b[1m bbbbbb", .width = 7, .first = "aa ", .rest = "bbbbbb" },
        // A line of only spaces keeps them.
        .{ .text = "   bbbb", .width = 2, .first = "  ", .rest = "bbbb" },
        // A line that ends at a line break, not at a cut, keeps its spaces.
        .{ .text = "aaaa \nbbb", .width = 10, .first = "aaaa ", .rest = "bbb" },
    };
    for (cases) |case| {
        const line = scanNoticeLine(case.text, 0, case.width, false, null);
        try std.testing.expectEqualStrings(case.first, case.text[0..line.end]);
        try std.testing.expectEqualStrings(case.rest, case.text[line.next..]);
    }
}

test "semantic notice wraps words paths UTF-8 and explicit newlines without truncation" {
    const alloc = std.testing.allocator;
    const body = "alpha beta/gamma/delta\n東京🙂 final-token";
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(alloc);
    try appendWithoutAsciiWhitespace(&logical, alloc, "i system: ");
    try appendWithoutAsciiWhitespace(&logical, alloc, body);
    // At one column no row holds a wide character, so each draws as `?`: a
    // row two columns wide there is the one the painter refuses.
    var one_column: std.ArrayList(u8) = .empty;
    defer one_column.deinit(alloc);
    try appendWithoutAsciiWhitespace(&one_column, alloc, "i system: alpha beta/gamma/delta\n??? final-token");

    for ([_]u16{ 0, 1, 2, 3, 6, 12, 18 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = "system",
            .tone = .information,
            .body = body,
        }, .{}, cols);
        defer alloc.free(rendered);
        try std.testing.expect(std.unicode.utf8ValidateSlice(rendered));

        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(alloc);
        try appendWithoutAsciiWhitespace(&normalized, alloc, rendered);
        try std.testing.expectEqualStrings(if (cols == 1) one_column.items else logical.items, normalized.items);

        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= (if (cols == 1) 1 else @max(cols, 2)));
        }
    }

    const path = try renderSemanticNotice(alloc, .{
        .topic = "x",
        .tone = .information,
        .body = "alpha/beta/gamma",
    }, .{}, 11);
    defer alloc.free(path);
    try std.testing.expectEqualStrings("i x: alpha/\n  beta/\n  gamma", path);

    const words = try renderSemanticNotice(alloc, .{
        .topic = "x",
        .tone = .information,
        .body = "one two\nthree",
    }, .{}, 9);
    defer alloc.free(words);
    try std.testing.expectEqualStrings("i x: one\n  two\n  three", words);
}

test "semantic notices are independent blocks with exact neighboring and footer gaps" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 1, "before", .unknown_raw);
    try appendSemanticNoticeTestEntry(&entries, alloc, 2, .{
        .topic = "one",
        .tone = .information,
        .body = "first",
    });
    try appendSemanticNoticeTestEntry(&entries, alloc, 3, .{
        .topic = "two",
        .tone = .success,
        .body = "second",
    });
    try appendRawTestEntry(&entries, alloc, 4, "after", .unknown_raw);

    const rendered = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(
        "before\n\ni one: first\n\n✓ two: second\n\nafter",
        rendered,
    );
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.system_notice));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.error_notice));
    try std.testing.expectEqual(@as(u16, 1), footerBoundaryGapRowsForTail(.cancel_notice));
}

test "semantic notice visibility tail classification and provenance remain semantic" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendSemanticNoticeTestEntry(&entries, alloc, 41, .{
        .topic = "hidden",
        .tone = .@"error",
        .body = "full only",
        .visibility = .full_only,
    });

    try std.testing.expectEqual(@as(?TranscriptBlockKind, .error_notice), tailVisibleBlockKind(entries.items));
    try std.testing.expectEqual(@as(?TranscriptBlockKind, null), compactTailVisibleBlockKind(entries.items));
    const compact = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(compact);
    try std.testing.expectEqualStrings("", compact);

    entries.items[0].semantic_notice.visibility = .compact_and_full;
    var prepared = try renderEntriesForPreparation(
        alloc,
        entries.items,
        80,
        .{},
        .{ .capture_provenance = true },
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("✗ hidden: full only", prepared.bytes);
    try std.testing.expectEqual(@as(usize, 1), prepared.line_provenance.len);
    try std.testing.expectEqualDeep(
        LineProvenance{ .entry = .{ .entry_id = 41, .entry_class = .error_notice } },
        prepared.line_provenance[0],
    );
}

test "notice palette changes leave non-system rendering unchanged" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, "assistant response wraps normally");
    try appendRawTestEntry(&entries, alloc, 2, "raw tool output", .tool_status);

    const first = try renderEntriesToBytes(alloc, entries.items, 18, .{
        .notice_information_style = "\x1b[36m",
        .notice_success_style = "\x1b[32m",
        .notice_warning_style = "\x1b[33m",
        .notice_error_style = "\x1b[31m",
        .notice_cancelled_style = "\x1b[90m",
    });
    defer alloc.free(first);
    const second = try renderEntriesToBytes(alloc, entries.items, 18, .{
        .notice_information_style = "\x1b[34m",
        .notice_success_style = "\x1b[92m",
        .notice_warning_style = "\x1b[93m",
        .notice_error_style = "\x1b[91m",
        .notice_cancelled_style = "\x1b[2m",
    });
    defer alloc.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "renderCodeBlockForTranscript dims solid horizontal rules without side rails" {
    const alloc = std.testing.allocator;

    const labeled_language = try alloc.dupe(u8, "zig");
    defer alloc.free(labeled_language);
    const labeled_code = try alloc.dupe(u8, "x");
    defer alloc.free(labeled_code);
    const labeled = try renderCodeBlockForTranscript(alloc, .{
        .language = labeled_language,
        .code = labeled_code,
    }, 80);
    defer alloc.free(labeled);
    try std.testing.expectEqualStrings(
        "\x1b[2m─ zig ─\x1b[22m\n" ++
            "x\n" ++
            "\x1b[2m───────\x1b[22m\n",
        labeled,
    );

    const unlabeled_language = try alloc.dupe(u8, "");
    defer alloc.free(unlabeled_language);
    const unlabeled_code = try alloc.dupe(u8, "x");
    defer alloc.free(unlabeled_code);
    const unlabeled = try renderCodeBlockForTranscript(alloc, .{
        .language = unlabeled_language,
        .code = unlabeled_code,
    }, 80);
    defer alloc.free(unlabeled);
    try std.testing.expectEqualStrings(
        "\x1b[2m──────\x1b[22m\n" ++
            "x\n" ++
            "\x1b[2m──────\x1b[22m\n",
        unlabeled,
    );

    const truncated_language = try alloc.dupe(u8, "typescript");
    defer alloc.free(truncated_language);
    const truncated_code = try alloc.dupe(u8, "x");
    defer alloc.free(truncated_code);
    const truncated = try renderCodeBlockForTranscript(alloc, .{
        .language = truncated_language,
        .code = truncated_code,
    }, 8);
    defer alloc.free(truncated);
    try std.testing.expectEqualStrings(
        "\x1b[2m─ type ─\x1b[22m\n" ++
            "x\n" ++
            "\x1b[2m────────\x1b[22m\n",
        truncated,
    );

    const wide_rune_language = try alloc.dupe(u8, "\xe6\xbc\xa2");
    defer alloc.free(wide_rune_language);
    const wide_rune_code = try alloc.dupe(u8, "x");
    defer alloc.free(wide_rune_code);
    const wide_rune = try renderCodeBlockForTranscript(alloc, .{
        .language = wide_rune_language,
        .code = wide_rune_code,
    }, 6);
    defer alloc.free(wide_rune);
    try std.testing.expectEqualStrings(
        "\x1b[2m─ 漢 ─\x1b[22m\n" ++
            "x\n" ++
            "\x1b[2m──────\x1b[22m\n",
        wide_rune,
    );
}

test "a code block row that draws a character as ? drops its marks" {
    const alloc = std.testing.allocator;
    const Case = struct { code: []const u8, cols: u16, marks_kept: usize };
    for ([_]Case{
        // Unboxed rows, at 5 columns and fewer.
        .{ .code = "\u{65e5}\u{301}x", .cols = 1, .marks_kept = 0 },
        .{ .code = "\u{65e5}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}x", .cols = 1, .marks_kept = 0 },
        // A character that fits keeps its mark.
        .{ .code = "e\u{301}\u{65e5}\u{301}x", .cols = 1, .marks_kept = 1 },
        // A panel's rows, under the line's indent.
        .{ .code = "     \u{65e5}\u{301}x", .cols = 6, .marks_kept = 0 },
        .{ .code = "     \u{65e5}\u{301}\u{301}\u{301}x", .cols = 6, .marks_kept = 0 },
    }) |case| {
        const language = try alloc.dupe(u8, "");
        defer alloc.free(language);
        const code = try alloc.dupe(u8, case.code);
        defer alloc.free(code);
        const rendered = try renderCodeBlockForTranscript(alloc, .{ .language = language, .code = code }, case.cols);
        defer alloc.free(rendered);
        errdefer std.debug.print("code {f} at {d} columns: {f}\n", .{ std.zig.fmtString(case.code), case.cols, std.zig.fmtString(rendered) });
        try std.testing.expect(std.mem.find(u8, rendered, "?") != null);
        try std.testing.expectEqual(case.marks_kept, std.mem.count(u8, rendered, "\u{301}"));
        // The row after the `?` starts with the code after the marks.
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        while (rows.next()) |row| {
            const text = std.mem.trimStart(u8, row, " ");
            try std.testing.expect(!std.mem.startsWith(u8, text, "\u{301}"));
        }
    }
}

test "renderCodeBlockForTranscript bounds highlighted rows across every supported width" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "Zig");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, "  const value = \"ready\"; // comment \xe6\xbc\xa2");
    defer alloc.free(code);
    const block = assistant_presentation.CodeBlockPayload{
        .language = language,
        .code = code,
    };

    for (1..81) |cols| {
        const rendered = try renderCodeBlockForTranscript(alloc, block, @intCast(cols));
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }
}

test "renderCodeBlockForTranscript highlights registered profiles without styling unknown labels" {
    const alloc = std.testing.allocator;

    const zig_language = try alloc.dupe(u8, "Zig");
    defer alloc.free(zig_language);
    const zig_code = try alloc.dupe(u8, "const value = 1;");
    defer alloc.free(zig_code);
    const highlighted = try renderCodeBlockForTranscript(alloc, .{
        .language = zig_language,
        .code = zig_code,
    }, 80);
    defer alloc.free(highlighted);
    try std.testing.expect(std.mem.find(u8, highlighted, shared_theme.fx_dark.syntax.keyword_style ++ "const\x1b[39m") != null);

    const python_language = try alloc.dupe(u8, "python");
    defer alloc.free(python_language);
    const python_code = try alloc.dupe(u8, "def ready():\n    return True");
    defer alloc.free(python_code);
    const python = try renderCodeBlockForTranscript(alloc, .{
        .language = python_language,
        .code = python_code,
    }, 80);
    defer alloc.free(python);
    try std.testing.expect(std.mem.find(u8, python, "\x1b[2m─ python ─") != null);
    try std.testing.expect(std.mem.find(u8, python, shared_theme.fx_dark.syntax.keyword_style ++ "def\x1b[39m") != null);

    const unknown_language = try alloc.dupe(u8, "brainfuck");
    defer alloc.free(unknown_language);
    const unknown_code = try alloc.dupe(u8, "+++[>+++<-]");
    defer alloc.free(unknown_code);
    const raw = try renderCodeBlockForTranscript(alloc, .{
        .language = unknown_language,
        .code = unknown_code,
    }, 80);
    defer alloc.free(raw);
    try std.testing.expect(std.mem.find(u8, raw, "\x1b[38;5;") == null);
    try std.testing.expect(std.mem.find(u8, raw, "+++[>+++<-]") != null);
}

test "semantic code blocks use the light syntax palette when requested" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "zig");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, "const value = \"ready\"; // comment");
    defer alloc.free(code);
    const entry = TranscriptEntry{ .assistant_code_block = .{
        .id = 1,
        .block = .{
            .language = language,
            .code = code,
        },
    } };

    const rendered = try renderEntryToBlock(alloc, entry, 80, .{
        .code_highlight_theme = .light,
    });
    defer rendered.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, rendered.bytes, shared_theme.fx_light.syntax.keyword_style ++ "const\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, shared_theme.fx_light.syntax.string_style ++ "\"ready\"\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, shared_theme.fx_light.syntax.comment_style ++ "// comment\x1b[39m") != null);
}

test "renderCodeBlockForTranscript infers registered high-confidence code blocks" {
    const alloc = std.testing.allocator;
    const unlabeled_language = try alloc.dupe(u8, "");
    defer alloc.free(unlabeled_language);
    const code = try alloc.dupe(u8, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);");
    defer alloc.free(code);

    const unlabeled = try renderCodeBlockForTranscript(alloc, .{
        .language = unlabeled_language,
        .code = code,
    }, 100);
    defer alloc.free(unlabeled);
    try std.testing.expect(std.mem.find(u8, unlabeled, "\x1b[2m─ ts ─") != null);
    try std.testing.expect(std.mem.find(u8, unlabeled, shared_theme.fx_dark.syntax.keyword_style ++ "const\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, unlabeled, shared_theme.fx_dark.syntax.keyword_style ++ "await\x1b[39m") != null);

    const json_language = try alloc.dupe(u8, "");
    defer alloc.free(json_language);
    const json_code = try alloc.dupe(u8, "{\"ready\": true}");
    defer alloc.free(json_code);
    const json = try renderCodeBlockForTranscript(alloc, .{
        .language = json_language,
        .code = json_code,
    }, 100);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\x1b[2m─ json ─") != null);
    try std.testing.expect(std.mem.find(u8, json, shared_theme.fx_dark.syntax.string_style ++ "\"ready\"\x1b[39m") != null);

    const ambiguous_language = try alloc.dupe(u8, "");
    defer alloc.free(ambiguous_language);
    const ambiguous_code = try alloc.dupe(u8, "const value = 1;");
    defer alloc.free(ambiguous_code);
    const ambiguous = try renderCodeBlockForTranscript(alloc, .{
        .language = ambiguous_language,
        .code = ambiguous_code,
    }, 100);
    defer alloc.free(ambiguous);
    try std.testing.expect(std.mem.find(u8, ambiguous, "\x1b[2mts\x1b[22m") == null);
    try std.testing.expect(std.mem.find(u8, ambiguous, "\x1b[38;5;") == null);

    const explicit_unknown_language = try alloc.dupe(u8, "brainfuck");
    defer alloc.free(explicit_unknown_language);
    const explicit_unknown_code = try alloc.dupe(u8, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);");
    defer alloc.free(explicit_unknown_code);
    const explicit_unknown = try renderCodeBlockForTranscript(alloc, .{
        .language = explicit_unknown_language,
        .code = explicit_unknown_code,
    }, 100);
    defer alloc.free(explicit_unknown);
    try std.testing.expect(std.mem.find(u8, explicit_unknown, "\x1b[2m─ brainfuck ─") != null);
    try std.testing.expect(std.mem.find(u8, explicit_unknown, "\x1b[38;5;") == null);
}

test "renderCodeBlockForTranscript contains CJK fallback color in ruled and unboxed rows" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "zig");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, " //abcdefghijklmnop\xe6\xbc\xa2");
    defer alloc.free(code);
    const block = assistant_presentation.CodeBlockPayload{
        .language = language,
        .code = code,
    };

    const ruled = try renderCodeBlockForTranscript(alloc, block, 6);
    defer alloc.free(ruled);
    var ruled_grid = try vt_emulator.Grid.init(alloc, 6, 24);
    defer ruled_grid.deinit();
    try ruled_grid.feed(ruled);
    // The next entry's first character, which nothing in the block draws:
    // the panel's header draws the language, zig, dim.
    try ruled_grid.feed("Z");

    var ruled_wide_rune: ?vt_emulator.Cell = null;
    var ruled_next: ?vt_emulator.Cell = null;
    var row: u16 = 1;
    while (row <= 24) : (row += 1) {
        var col: u16 = 1;
        while (col <= 6) : (col += 1) {
            const cell = ruled_grid.cellAt(row, col).?;
            if (cell.codepoint == '\u{6f22}') ruled_wide_rune = cell;
            if (cell.codepoint == '\u{2508}' or cell.codepoint == ' ') {
                try std.testing.expect(cell.style.fg.eql(.default));
            }
            if (cell.codepoint == 'Z') ruled_next = cell;
        }
    }
    try std.testing.expect(ruled_wide_rune != null);
    try std.testing.expect(ruled_next != null);
    try std.testing.expect(ruled_next.?.style.eql(.{}));
    try std.testing.expect(ruled_wide_rune.?.style.fg.eql(.{ .indexed = 245 }));

    const unboxed = try renderCodeBlockForTranscript(alloc, block, 1);
    defer alloc.free(unboxed);
    var unboxed_grid = try vt_emulator.Grid.init(alloc, 1, 24);
    defer unboxed_grid.deinit();
    try unboxed_grid.feed(unboxed);
    try unboxed_grid.feed("Z");

    var unboxed_fallback: ?vt_emulator.Cell = null;
    var unboxed_next: ?vt_emulator.Cell = null;
    row = 1;
    while (row <= 24) : (row += 1) {
        const cell = unboxed_grid.cellAt(row, 1).?;
        if (cell.codepoint == '?') unboxed_fallback = cell;
        if (cell.codepoint == 'Z') unboxed_next = cell;
    }
    try std.testing.expect(unboxed_fallback != null);
    try std.testing.expect(unboxed_next != null);
    try std.testing.expect(unboxed_next.?.style.eql(.{}));
    try std.testing.expect(unboxed_fallback.?.style.fg.eql(.{ .indexed = 245 }));
}

// `applySequence` reads SGR framing through `isCompleteSgr`, which takes the
// 3-byte ESC[m.
// ESC[m names no foreground, so it leaves the one a code row carries.
test "CodeStyle keeps its foreground through ESC[m, cut escapes, and other sequences" {
    const dim = "\x1b[38;5;245m";
    const Case = struct { sequence: []const u8, foreground: ?[]const u8 };
    const cases = [_]Case{
        .{ .sequence = "\x1b[m", .foreground = dim },
        .{ .sequence = "\x1b[0m", .foreground = null },
        .{ .sequence = "\x1b[39m", .foreground = null },
        .{ .sequence = "\x1b[38;5;196m", .foreground = "\x1b[38;5;196m" },
        .{ .sequence = "\x1b[38;2;1;2;3m", .foreground = "\x1b[38;2;1;2;3m" },
        .{ .sequence = "\x1b[38:5:196m", .foreground = "\x1b[38:5:196m" },
        .{ .sequence = "\x1b[1;38;5;196m", .foreground = "\x1b[1;38;5;196m" },
        .{ .sequence = "\x1b", .foreground = dim },
        .{ .sequence = "\x1b[", .foreground = dim },
        .{ .sequence = "\x1b[38", .foreground = dim },
        .{ .sequence = "\x1b]8;;https://fx.sh\x1b\\", .foreground = dim },
        .{ .sequence = "\x1b[?25l", .foreground = dim },
    };
    for (cases) |case| {
        var style: CodeStyle = .{ .foreground = dim };
        style.applySequence(case.sequence);
        if (case.foreground) |expected| {
            try std.testing.expectEqualStrings(expected, style.foreground orelse "");
        } else {
            try std.testing.expect(style.foreground == null);
        }
    }
    var plain: CodeStyle = .{};
    plain.applySequence("\x1b[m");
    try std.testing.expect(plain.foreground == null);
}

test "renderCodeBlockForTranscript carries a foreground past ESC[m onto wrapped rows, ruled and unboxed" {
    const alloc = std.testing.allocator;
    const Case = struct { stop: []const u8, last: vt_emulator.Color };
    const cases = [_]Case{
        .{ .stop = "\x1b[m", .last = .{ .indexed = 196 } },
        .{ .stop = "\x1b[0m", .last = .default },
        .{ .stop = "\x1b[39m", .last = .default },
    };
    const language = try alloc.dupe(u8, "plain");
    defer alloc.free(language);
    for (cases) |case| for ([_]u16{ 6, 1 }) |cols| {
        const code = try std.mem.concat(alloc, u8, &.{ "\x1b[38;5;196mab", case.stop, "cdefghijklmnopqrstuvwxyZ" });
        defer alloc.free(code);
        const rendered = try renderCodeBlockForTranscript(alloc, .{ .language = language, .code = code }, cols);
        defer alloc.free(rendered);
        var grid = try vt_emulator.Grid.init(alloc, cols, 80);
        defer grid.deinit();
        try grid.feed(rendered);

        // The code's last letter is on a wrapped row, which starts with the
        // foreground the row before it ended with.
        var last: ?vt_emulator.Cell = null;
        var row: u16 = 1;
        while (row <= 80) : (row += 1) {
            var col: u16 = 1;
            while (col <= cols) : (col += 1) {
                const cell = grid.cellAt(row, col).?;
                if (cell.codepoint == 'Z') last = cell;
            }
        }
        try std.testing.expect(last != null);
        try std.testing.expect(last.?.style.fg.eql(case.last));
    };
}

fn appendUserTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8) !void {
    const text_dup = try alloc.dupe(u8, text);
    errdefer alloc.free(text_dup);
    const images = try alloc.alloc(types.ImageAttachment, 0);
    errdefer alloc.free(images);
    try entries.append(alloc, .{ .user_turn = .{ .id = id, .turn = .{ .text = text_dup, .images = images } } });
}

test "leading welcome boundary remains available after a user turn" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 1, "welcome", .welcome);
    try appendUserTestEntry(&entries, alloc, 2, "hello");

    try std.testing.expectEqual(@as(?usize, null), try leadingWelcomeCutLine(alloc, entries.items, 80, .{}));
    const boundary = (try leadingWelcomeBoundary(alloc, entries.items, 80, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), boundary.full_cut_line);
    try std.testing.expectEqual(@as(usize, 0), boundary.tail_replay_line);
}

test "renderEntriesToBytes keeps narrow definition bodies within terminal width" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, "\x1b[2m  \x1b[22malphabet");

    var cols: u16 = 1;
    while (cols <= 5) : (cols += 1) {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
    }

    entries.items[0].deinit(alloc);
    entries.items.len = 0;
    try appendAssistantTestEntry(&entries, alloc, 1, "\x1b[2m  \x1b[22m\xe6\xbc\xa2\xe5\xad\x97abcdef");

    cols = 2;
    while (cols <= 5) : (cols += 1) {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
    }
}

test "tool status preview uses deterministic narrow markers" {
    const alloc = std.testing.allocator;

    const one = try formatToolStatusPreview(alloc, "abcdefg", 1);
    defer alloc.free(one);
    try std.testing.expectEqualStrings("a\n.", one);

    const two = try formatToolStatusPreview(alloc, "abcdefg", 2);
    defer alloc.free(two);
    try std.testing.expectEqualStrings("ab\n..", two);

    const three = try formatToolStatusPreview(alloc, "abcdefg", 3);
    defer alloc.free(three);
    try std.testing.expectEqualStrings("abc\n...", three);
}

test "a tool status preview whose first character does not fit draws only a plain marker" {
    // The preview drew a blank first row, or an empty link, and the marker
    // on the row below it. The activity row draws only the marker there.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://x.example\x1b\\";
    for ([_][]const u8{
        "\u{65e5}\u{672c}",
        "\u{6f22}ab",
        "\x1b[1m\u{6f22}ab",
        "\x1b[3;31m\u{6f22}\x1b[0m ab",
        link ++ "\u{6f22}" ++ notice_osc8_close ++ "ab",
        "\x1b[1m" ++ link ++ "\u{6f22}\u{0301}b" ++ notice_osc8_close,
    }) |text| {
        errdefer std.debug.print("text: {s}\n", .{text});
        try std.testing.expect(toolStatusNeedsPreview(text, 1));
        const preview = try formatToolStatusPreview(alloc, text, 1);
        defer alloc.free(preview);
        errdefer std.debug.print("preview: {s}\n", .{preview});
        try link_rows.expectRowsLinkTheirOwnText(preview);
        const fed = try std.mem.replaceOwned(u8, alloc, preview, "\n", "\r\n");
        defer alloc.free(fed);
        var grid = try vt_emulator.Grid.init(alloc, 1, 2);
        defer grid.deinit();
        try grid.feed(fed);
        const marker = grid.cellAt(1, 1).?;
        try std.testing.expectEqual(@as(u21, '.'), marker.codepoint);
        try std.testing.expect(marker.style.eql(.{}));
        const below = grid.cellAt(2, 1).?;
        try std.testing.expectEqual(@as(u21, ' '), below.codepoint);
        try std.testing.expect(below.style.eql(.{}));
    }
}

test "tool status preview skips plain status that already fits in two rows" {
    try std.testing.expect(!toolStatusNeedsPreview("● Reading progress\n", 80));
    try std.testing.expect(!toolStatusNeedsPreview("first line\nsecond line", 80));
}

test "tool status preview wraps words and indents ordinary continuations" {
    const alloc = std.testing.allocator;
    const out = try formatToolStatusPreview(
        alloc,
        "● Ran command with readable words that extend past line two",
        24,
    );
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "● Ran command with\n  readable words that...",
        out,
    );
}

test "tool status preview keeps a long unbroken value beside its label" {
    const alloc = std.testing.allocator;
    const out = try formatToolStatusPreview(
        alloc,
        "● Searched INTENTIONALLY_LONG_SEARCH_QUERY_TO_VERIFY_SECOND_LINE_CONTINUATION_INDENTATION_AND_ELLIPSIS",
        24,
    );
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "● Searched INTENTIONALLY\n  _LONG_SEARCH_QUERY_...",
        out,
    );
}

test "tool status preview reasserts ANSI before standalone continuations" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        source: []const u8,
        marker_color: u8,
    };
    const fixtures = [_]Fixture{
        .{ .source = "\x1b[38;5;243m●\x1b[0m\x1b[1m Running\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 243 },
        .{ .source = "\x1b[38;5;252m▪\x1b[0m\x1b[1m\x1b[38;5;255m Cancelled\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 252 },
        .{ .source = "\x1b[38;5;252m●\x1b[0m\x1b[1m Ran\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 252 },
    };

    for (fixtures) |fixture| {
        const out = try formatToolStatusPreview(alloc, fixture.source, 24);
        defer alloc.free(out);

        const newline = std.mem.findScalar(u8, out, '\n') orelse return error.TestExpectedNewline;
        const continuation = out[newline + 1 ..];
        try std.testing.expect(std.mem.startsWith(u8, continuation, "\x1b[0m"));

        var first_row = try vt_emulator.Grid.init(alloc, 24, 1);
        defer first_row.deinit();
        try first_row.feed(out[0..newline]);
        try std.testing.expect(first_row.cellAt(1, 1).?.style.fg.eql(.{ .indexed = fixture.marker_color }));

        var continuation_row = try vt_emulator.Grid.init(alloc, 24, 1);
        defer continuation_row.deinit();
        try continuation_row.feed(continuation);
        var command_col: u16 = 1;
        while (continuation_row.cellAt(1, command_col).?.codepoint == ' ') : (command_col += 1) {}
        try std.testing.expect(continuation_row.cellAt(1, command_col).?.style.fg.eql(.{ .indexed = 245 }));
    }
}

test "full tool status reasserts ANSI before wrapped command continuations" {
    const alloc = std.testing.allocator;
    const source = "\x1b[38;5;252m●\x1b[0m\x1b[1m Ran\x1b[0m \x1b[38;5;245m" ++
        "printf command words that extend across several physical rows\x1b[0m";
    const out = try formatFullToolStatus(alloc, source, 24);
    defer alloc.free(out);

    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next() orelse return error.TestExpectedFirstToolStatusRow;
    var continuation_rows: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        continuation_rows += 1;

        var grid = try vt_emulator.Grid.init(alloc, 24, 1);
        defer grid.deinit();
        try grid.feed(line);

        var command_col: u16 = 1;
        while (grid.cellAt(1, command_col).?.codepoint == ' ') : (command_col += 1) {}
        try std.testing.expect(grid.cellAt(1, command_col).?.style.fg.eql(.{ .indexed = 245 }));
    }
    try std.testing.expect(continuation_rows >= 2);
}

test "full tool status paints its continuation prefix unstyled before replaying styles" {
    const alloc = std.testing.allocator;
    const source = "├ Ran \x1b[38;5;250m'every word of this quoted argument stays visible'\x1b[39m";
    const out = try wrapFullToolStatus(alloc, source, 20, "│ ");
    defer alloc.free(out);

    var row_count: u16 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| : (row_count += 1) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 20);
    }
    try std.testing.expect(row_count >= 3);
    try std.testing.expect(std.mem.find(u8, out, "…") == null);

    var grid = try vt_emulator.Grid.init(alloc, 20, row_count);
    defer grid.deinit();
    try grid.feed(out);
    var row: u16 = 2;
    while (row <= row_count) : (row += 1) {
        const rail = grid.cellAt(row, 1).?;
        try std.testing.expectEqual(@as(u21, '│'), rail.codepoint);
        try std.testing.expect(rail.style.eql(.{}));
        try std.testing.expect(grid.cellAt(row, 3).?.style.fg.eql(.{ .indexed = 250 }));
    }
    var last: std.ArrayList(u8) = .empty;
    defer last.deinit(alloc);
    try grid.rowTextTrimmed(row_count, &last);
    try std.testing.expect(std.mem.endsWith(u8, last.items, "visible'"));
}

test "full tool status drops a continuation prefix that leaves no room" {
    const alloc = std.testing.allocator;
    const out = try wrapFullToolStatus(alloc, "abcdef", 2, "│ ");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("ab\ncd\nef", out);
}

test "full tool status reopens a bounded style on every continuation row" {
    const alloc = std.testing.allocator;
    // A long highlighted command: replaying every earlier sequence on each
    // row would grow quadratically with its length.
    const source = "├ Ran " ++ text_utils.repeat("\x1b[38;5;250m'quoted token'\x1b[39m ", 400);
    const out = try wrapFullToolStatus(alloc, source, 20, "│ ");
    defer alloc.free(out);

    const rows = std.mem.count(u8, out, "\n") + 1;
    try std.testing.expect(rows > 100);
    try std.testing.expect(out.len <= source.len + rows * 32);

    var grid = try vt_emulator.Grid.init(alloc, 20, @intCast(rows));
    defer grid.deinit();
    try grid.feed(out);
    var row: u16 = 2;
    while (row <= rows) : (row += 1) {
        const rail = grid.cellAt(row, 1).?;
        try std.testing.expectEqual(@as(u21, '│'), rail.codepoint);
        try std.testing.expect(rail.style.eql(.{}));
        try std.testing.expect(grid.cellAt(row, 3).?.style.fg.eql(.{ .indexed = 250 }));
    }
}

test "full tool status marks a wide character that cannot fit" {
    const alloc = std.testing.allocator;
    const out = try wrapFullToolStatus(alloc, "日本", 1, "");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("?\n?", out);
}

/// `rows`, lines that end with a line feed, drawn on a grid one column wide.
fn oneColumnGridForTest(alloc: Allocator, rows: []const u8, height: u16) !vt_emulator.Grid {
    const fed = try std.mem.replaceOwned(u8, alloc, rows, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, 1, height);
    errdefer grid.deinit();
    try grid.feed(fed);
    return grid;
}

test "the expanded tool row marks a wide character that cannot fit as the full transcript does" {
    // The expanded row drew nothing for the character, so its row was blank,
    // and with a link open before it the row opened and closed the link with
    // no text. It draws the full transcript's `?` now, in the character's
    // style and link.
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const height: u16 = 8;
    for ([_][]const u8{
        "日本",
        "\u{6f22}ab",
        "\x1b[1m\u{6f22}ab\x1b[22m",
        link ++ "\u{6f22}ab" ++ notice_osc8_close,
        "x\n\u{6f22}ab",
    }) |text| {
        const expanded = try formatFullToolStatus(alloc, text, 1);
        defer alloc.free(expanded);
        const full = try wrapFullToolStatus(alloc, text, 1, "");
        defer alloc.free(full);
        errdefer std.debug.print("{any}: expanded {any}, full {any}\n", .{ text, expanded, full });
        try link_rows.expectRowsLinkTheirOwnText(expanded);
        var got = try oneColumnGridForTest(alloc, expanded, height);
        defer got.deinit();
        var want = try oneColumnGridForTest(alloc, full, height);
        defer want.deinit();
        var drawn: usize = 0;
        for (1..height + 1) |row| {
            const want_cell = want.cellAt(@intCast(row), 1).?;
            const got_cell = got.cellAt(@intCast(row), 1).?;
            try std.testing.expectEqual(want_cell.codepoint, got_cell.codepoint);
            try std.testing.expectEqual(want_cell.style.flags.bold, got_cell.style.flags.bold);
            try std.testing.expectEqual(want_cell.style.hyperlink_id != 0, got_cell.style.hyperlink_id != 0);
            if (want_cell.codepoint != ' ') drawn += 1;
        }
        try std.testing.expect(drawn >= 2);
    }
}

test "tool status preview honors explicit newlines and terminal width" {
    const alloc = std.testing.allocator;
    const out = try formatToolStatusPreview(
        alloc,
        "first command\nsecond command with a very long tail",
        24,
    );
    defer alloc.free(out);

    try std.testing.expectEqualStrings("first command\n  second command with...", out);
    var lines = std.mem.splitScalar(u8, out, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 2), line_count);
}

test "tool status rendering retains full source and provenance" {
    const alloc = std.testing.allocator;
    const source = "● Failed\x1b[0m \x1b[38;5;245mcommand with readable words that extend past line two\x1b[0m\n";
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 11, source, .tool_status);

    var prepared = try renderEntriesForPreparation(
        alloc,
        entries.items,
        24,
        .{},
        .{ .capture_provenance = true },
    );
    defer prepared.deinit(alloc);

    try std.testing.expect(std.mem.endsWith(u8, prepared.bytes, "...\x1b[0m"));
    try std.testing.expectEqual(@as(usize, 2), prepared.line_provenance.len);
    for (prepared.line_provenance) |provenance| {
        try std.testing.expectEqualDeep(
            LineProvenance{ .entry = .{
                .entry_id = 11,
                .entry_class = .tool_status,
            } },
            provenance,
        );
    }
    try std.testing.expectEqualStrings(source, entries.items[0].raw_bytes.bytes);
}

test "tool status preview reflows the same source after resize" {
    const alloc = std.testing.allocator;
    const source = "● Failed sh -c 'printf OBSERVER_TOOL_STATUS >&2; exit 17' # this command is intentionally verbose so the failed status must wrap and truncate at the terminal boundary\n";
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 11, source, .tool_status);

    const wide = try renderEntriesToBytes(alloc, entries.items, 200, .{});
    defer alloc.free(wide);
    try std.testing.expectEqualStrings(source, wide);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "..."));
    try std.testing.expectEqual(@as(usize, 2), renderedHardLineCount(narrow));
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 80);
    }
    try std.testing.expectEqualStrings(source, entries.items[0].raw_bytes.bytes);
}

test "compact diff blocks reflow styled rows inside their gutters" {
    const alloc = std.testing.allocator;
    const source =
        "\x1b]9050;17\x07" ++
        "\x1b[38;5;245m  │ 2   CONTEXT_ROW_MARKER with a deliberately long value that must wrap inside the gutter\x1b[0m\n" ++
        "\x1b[38;5;252m  │ \x1b[38;5;203m3 -\x1b[38;5;252m REMOVED_ROW_MARKER with a deliberately long value that must wrap inside the gutter\x1b[0m\n" ++
        "\x1b[38;5;252m  │ \x1b[38;5;77m3 +\x1b[38;5;252m MUTATION_NEW_MARKER with a deliberately long replacement value that must wrap correctly in the diff preview\x1b[0m\n" ++
        "\x1b]9051;17\x07";
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 17, source, .diff_block);

    // Compact mode hides diff blocks completely (UI-4.5); Ctrl+O reflows them via reflowDiffBlockInterruptible.
    const compact = try renderEntriesToBytes(alloc, entries.items, 48, .{});
    defer alloc.free(compact);
    try std.testing.expectEqualStrings("", compact);

    const narrow = try reflowDiffBlockInterruptible(alloc, source, 48, null);
    defer alloc.free(narrow);
    // The bar takes the gutter's color, and the text its own after the indent.
    try std.testing.expect(std.mem.find(u8, narrow, "\x1b[0m\n\x1b[38;5;245m  │     \x1b[0m\x1b[38;5;245m") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\x1b[0m\n\x1b[38;5;252m  │     \x1b[0m\x1b[38;5;252m\x1b[38;5;203m\x1b[38;5;252m") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\x1b[0m\n\x1b[38;5;252m  │     \x1b[0m\x1b[38;5;252m\x1b[38;5;77m\x1b[38;5;252m") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "CONTEXT_ROW_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "REMOVED_ROW_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "MUTATION_NEW_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\x1b]9050;17\x07") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\x1b]9051;17\x07") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        if (display_width.visibleWidthIgnoringAnsi(line) == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 48);
    }
    try std.testing.expectEqualStrings(source, entries.items[0].raw_bytes.bytes);
}

/// Checks that each time a row of `rendered` opens the link `opener`, the
/// link holds text before it closes or the row ends.
fn expectEachOpenedLinkHoldsText(rendered: []const u8, opener: []const u8) !void {
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    while (rows.next()) |row| {
        var at: usize = 0;
        while (std.mem.findPos(u8, row, at, opener)) |open| {
            const inside_start = open + opener.len;
            const inside_end = std.mem.findPos(u8, row, inside_start, link_close) orelse row.len;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row[inside_start..inside_end]) > 0);
            at = inside_start;
        }
    }
}

test "a wrapped diff row draws its gutter plain and takes the text's style and link back after it" {
    // The continuation replays no style before the gutter, so a background
    // of the text does not fill the bar and the indent, and a link open at
    // the wrap does not link them.
    const alloc = std.testing.allocator;
    const gutter = "\x1b[38;5;252m  │ \x1b[38;5;77m3 +\x1b[38;5;252m ";
    const opener = "\x1b]8;;https://x.example\x1b\\";
    const Case = struct { row: []const u8, linked: usize, own_opener_reset: bool = false };
    const cases = [_]Case{
        // A background and a link that open on the first row and cross the wrap.
        .{ .row = gutter ++ "\x1b[48;5;22m" ++ opener ++ text_utils.repeat("a", 30) ++ link_close ++ "\x1b[0m", .linked = 30 },
        // The same, opened right before the character that wraps.
        .{ .row = gutter ++ text_utils.repeat("b", 16) ++ "\x1b[48;5;22m" ++ opener ++ text_utils.repeat("c", 10) ++ link_close ++ "\x1b[0m", .linked = 10 },
        // Both end right at the row's edge: the close and the reset stay on
        // the row they end, so the next row opens no link and draws plain.
        .{ .row = gutter ++ "\x1b[48;5;22m" ++ opener ++ text_utils.repeat("d", 16) ++ link_close ++ "\x1b[0m" ++ text_utils.repeat("e", 10), .linked = 16 },
        // An opener and then a reset before the character that wraps: the
        // reset goes with the opener, so the link opens on the next row only.
        .{ .row = gutter ++ text_utils.repeat("b", 16) ++ opener ++ "\x1b[0m" ++ text_utils.repeat("c", 10) ++ link_close, .linked = 10, .own_opener_reset = true },
        // A style that opens and then the link's
        // close before the character that wraps go to the next row
        // together, so that row does not open the link only to close it.
        .{ .row = gutter ++ opener ++ "abcdefghijklmnop\x1b[1m" ++ link_close ++ "QRSTUVWXYZ", .linked = 16, .own_opener_reset = true },
    };
    for (cases) |case| {
        const reflowed = try reflowDiffBlock(alloc, case.row, 24);
        defer alloc.free(reflowed);
        var grid = try vt_emulator.Grid.init(alloc, 24, 6);
        defer grid.deinit();
        try grid.feed(reflowed);
        // The gutter of the first row is 8 columns wide; the text starts at 9.
        try std.testing.expect(std.mem.find(u8, reflowed, "\n") != null);
        var linked_text: usize = 0;
        var row_index: u16 = 1;
        while (row_index <= 3) : (row_index += 1) {
            var col: u16 = 1;
            while (col <= 24) : (col += 1) {
                const cell = grid.cellAt(row_index, col).?;
                if (col <= 8) {
                    try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
                    try std.testing.expect(cell.style.bg.eql(.default));
                } else if (cell.style.hyperlink_id != 0) {
                    linked_text += 1;
                    try std.testing.expect(!cell.style.bg.eql(.default) or case.own_opener_reset);
                } else if (cell.codepoint != ' ' and cell.codepoint != 0) {
                    // Text outside the link is outside its background too.
                    try std.testing.expect(cell.style.bg.eql(.default));
                }
            }
        }
        // Every linked character is linked, on each row it lands on.
        try std.testing.expectEqual(case.linked, linked_text);
        // No row holds a link with no text.
        try std.testing.expect(std.mem.find(u8, reflowed, opener ++ link_close) == null);
        if (!case.own_opener_reset) try std.testing.expect(std.mem.find(u8, reflowed, opener ++ "\x1b[0m") == null);
        try expectEachOpenedLinkHoldsText(reflowed, opener);
    }
    // The style-then-close order at every width where it matters.
    for ([_]u16{ 10, 12, 16, 24 }) |cols| {
        const reflowed = try reflowDiffBlock(alloc, cases[cases.len - 1].row, cols);
        defer alloc.free(reflowed);
        errdefer std.debug.print("cols {d}: {s}\n", .{ cols, reflowed });
        try expectEachOpenedLinkHoldsText(reflowed, opener);
    }
    // A zero-width mark after the sequences marks the character before them,
    // so they stay on its row.
    const marked = try reflowDiffBlock(alloc, gutter ++ text_utils.repeat("b", 16) ++ "\x1b[1m\u{0301}c\x1b[0m", 24);
    defer alloc.free(marked);
    try std.testing.expect(std.mem.find(u8, marked, "b\x1b[1m\u{0301}\x1b[0m\n") != null);
}

test "a diff row one column past its gutter keeps a wide first character and its link on that row" {
    // With one text column, the row breaks before a wide first character, so
    // the link that opens for it, which the gutter's prefix takes, must not
    // close again on a row with no text.
    const alloc = std.testing.allocator;
    const opener = "\x1b]8;;https://x.example\x1b\\";
    const row = "\x1b[38;5;252m  │ \x1b[38;5;77m3 +\x1b[38;5;252m " ++ opener ++ "\u{6f22}" ++ link_close ++ "ab";
    const prefix = diffPrefix(row).?;
    const reflowed = try reflowDiffBlock(alloc, row, prefix.width + 1);
    defer alloc.free(reflowed);
    errdefer std.debug.print("{s}\n", .{reflowed});
    try expectEachOpenedLinkHoldsText(reflowed, opener);
    var rows = std.mem.splitScalar(u8, reflowed, '\n');
    try std.testing.expect(std.mem.find(u8, rows.first(), "\u{6f22}") != null);
    // Each row after it draws one letter after its gutter.
    var count: usize = 1;
    while (rows.next()) |next| {
        count += 1;
        try std.testing.expectEqual(@as(usize, prefix.width) + 1, display_width.visibleWidthIgnoringAnsi(next));
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "a diff row on the widest terminal wraps after its last column with no overflow" {
    // A character in the last column of a 65,535-column row does not
    // overflow the column count.
    const alloc = std.testing.allocator;
    const gutter = "  │ 3 + ";
    const cols = std.math.maxInt(u16);
    const row = try alloc.alloc(u8, gutter.len + cols);
    defer alloc.free(row);
    @memcpy(row[0..gutter.len], gutter);
    @memset(row[gutter.len..], 'a');
    const reflowed = try reflowDiffBlock(alloc, row, cols);
    defer alloc.free(reflowed);
    var rows = std.mem.splitScalar(u8, reflowed, '\n');
    // The gutter takes 8 columns, so the first row holds the rest of them.
    try std.testing.expectEqual(@as(usize, cols), display_width.visibleWidthIgnoringAnsi(rows.first()));
    const second = rows.next().?;
    try std.testing.expect(std.mem.endsWith(u8, second, "aaaaaaaa"));
    try std.testing.expectEqual(@as(usize, 16), display_width.visibleWidthIgnoringAnsi(second));
    try std.testing.expect(rows.next() == null);
}

test "diff block reflow preserves fitting malformed and unicode rows" {
    const alloc = std.testing.allocator;
    const fitting = "\x1b[38;5;252m  │ \x1b[38;5;203m1 -\x1b[38;5;252m short λ value\x1b[0m\n";
    const wide = try reflowDiffBlock(alloc, fitting, 80);
    defer alloc.free(wide);
    try std.testing.expectEqualStrings(fitting, wide);

    const malformed = "\x1b[38;5;252m  │ not-a-diff-row that remains byte-identical\x1b[0m\n";
    const unchanged = try reflowDiffBlock(alloc, malformed, 16);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(malformed, unchanged);

    const unicode = "\x1b[38;5;252m  │ \x1b[38;5;77m2 +\x1b[38;5;252m 😀😀😀😀UNICODE_TAIL\x1b[0m\n";
    const narrow = try reflowDiffBlock(alloc, unicode, 16);
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "  │     \x1b[0m\x1b[38;5;252m\x1b[38;5;77m\x1b[38;5;252mUNICODE_") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "TAIL") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        if (display_width.visibleWidthIgnoringAnsi(line) == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 16);
    }
}

test "renderEntriesToBytes normalizes raw byte entry tails and inserts block gaps" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "first\n\n", .unknown_raw);
    try appendRawTestEntry(&entries, alloc, 2, "second\n", .unknown_raw);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("first\n\nsecond\n", out);
}

test "compact presentation hides context notices while full presentation retains them" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendSemanticNoticeTestEntry(&entries, alloc, 1, .{
        .topic = "context",
        .tone = .warning,
        .body = "first warning",
        .visibility = .full_only,
    });
    try appendSemanticNoticeTestEntry(&entries, alloc, 2, .{
        .topic = "system",
        .tone = .information,
        .body = "ordinary system notice",
    });
    try appendSemanticNoticeTestEntry(&entries, alloc, 3, .{
        .topic = "context",
        .tone = .warning,
        .body = "second warning",
        .visibility = .full_only,
    });
    try appendSemanticNoticeTestEntry(&entries, alloc, 4, .{
        .topic = "system",
        .tone = .@"error",
        .body = "ordinary error notice",
    });

    const compact = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(compact);
    try std.testing.expect(std.mem.find(u8, compact, "context:") == null);
    try std.testing.expect(std.mem.find(u8, compact, "ordinary system notice") != null);
    try std.testing.expect(std.mem.find(u8, compact, "ordinary error notice") != null);

    const first_full = try renderEntryToBlockForPresentation(alloc, entries.items[0], 80, .{}, .full);
    defer first_full.deinit(alloc);
    const second_full = try renderEntryToBlockForPresentation(alloc, entries.items[2], 80, .{}, .full);
    defer second_full.deinit(alloc);
    try std.testing.expectEqualStrings("! context: first warning", first_full.bytes);
    try std.testing.expectEqualStrings("! context: second warning", second_full.bytes);
    try std.testing.expectEqual(TranscriptEntryClass.context_notice, entryClassForEntry(entries.items[0]));
}

test "rendered entry start line follows identity after raw block normalization" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "first\n\n", .unknown_raw);
    try appendRawTestEntry(
        &entries,
        alloc,
        2,
        "● Running command\x1b[0m\n",
        .tool_status,
    );

    try std.testing.expectEqual(
        @as(?usize, 2),
        try renderedEntryStartLine(alloc, entries.items, 2, 80, .{}),
    );

    const flow = try renderEntriesToFlowBytesForEntry(alloc, entries.items, 80, .{}, 2);
    defer alloc.free(flow.bytes);
    try std.testing.expectEqual(@as(?usize, 2), flow.target_entry_start_line);
    try std.testing.expectEqualStrings(
        "first\n\n● Running command\x1b[0m",
        flow.bytes,
    );
}

test "turn summary renders as response-like transcript tail" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "assistant text");
    try appendRawTestEntry(&entries, alloc, 2, "\x1b[38;5;245m  2m 10s (15k tokens)\x1b[0m\n", .turn_summary);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("  assistant text\n\n\x1b[38;5;245m  2m 10s (15k tokens)\x1b[0m\n", out);
    try std.testing.expectEqual(@as(?TranscriptBlockKind, .turn_summary), tailVisibleBlockKind(entries.items));
}

test "renderEntriesToBytes trims trailing raw gap tail for a single block" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "hello\n\n", .unknown_raw);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings("hello\n\n", out);
}

test "renderEntriesToBytes keeps final single raw newline cursor-only" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "hello\n", .unknown_raw);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings("hello\n", out);
}

test "renderEntriesToFlowBytes separates final boundary blank row from content" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "assistant text\n\n", .unknown_raw);

    const flow = try renderEntriesToFlowBytes(alloc, entries.items, 80, .{});
    defer alloc.free(flow.bytes);

    try std.testing.expectEqualStrings("assistant text", flow.bytes);
    try std.testing.expectEqual(@as(u16, 1), flow.trailing_boundary_blank_rows);
}

test "renderEntriesToFlowBytes separates assistant final boundary blank row from content" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "assistant text\n\n");

    const flow = try renderEntriesToFlowBytes(alloc, entries.items, 80, .{});
    defer alloc.free(flow.bytes);

    try std.testing.expectEqualStrings("  assistant text", flow.bytes);
    try std.testing.expectEqual(@as(u16, 1), flow.trailing_boundary_blank_rows);
}

test "renderEntriesToFlowBytes separates whitespace ansi tail as boundary row" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "assistant text\n  \x1b[0m");

    const flow = try renderEntriesToFlowBytes(alloc, entries.items, 80, .{});
    defer alloc.free(flow.bytes);

    try std.testing.expectEqualStrings("  assistant text", flow.bytes);
    try std.testing.expectEqual(@as(u16, 1), flow.trailing_boundary_blank_rows);
}

test "renderEntriesToBytes separates tool status and assistant text" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "tests passed\n", .tool_status);
    try appendAssistantTestEntry(&entries, alloc, 2, "next answer");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings("tests passed\n\n  next answer", out);
}

test "renderEntriesToBytes indents assistant prose without moving tool status" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "● tool status\n", .tool_status);
    try appendAssistantTestEntry(&entries, alloc, 2, "assistant response");

    const normal = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(normal);
    try std.testing.expectEqualStrings("● tool status\n\n  assistant response", normal);

    var narrow_entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&narrow_entries, alloc);
    try appendAssistantTestEntry(&narrow_entries, alloc, 3, "ab");
    const narrow = try renderEntriesToBytes(alloc, narrow_entries.items, 2, .{});
    defer alloc.free(narrow);
    try std.testing.expectEqualStrings(" a\n b", narrow);
}

test "renderEntriesToBytes keeps the assistant gutter outside bold prose" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "\x1b[1mabcdef\x1b[22m");

    const out = try renderEntriesToBytes(alloc, entries.items, 5, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "  \x1b[1mabc\x1b[0m\n  \x1b[1mdef\x1b[22m",
        out,
    );
}

test "renderEntriesToBytes keeps the assistant gutter outside light inline code" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "\x1b[38;5;247mabcdef\x1b[39m");

    const out = try renderEntriesToBytes(alloc, entries.items, 5, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "  \x1b[38;5;247mabc\x1b[0m\n  \x1b[38;5;247mdef\x1b[39m",
        out,
    );
}

test "renderEntriesToBytes preserves Setext heading styles through narrow wrapping" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(
        &entries,
        alloc,
        1,
        "\x1b[1m\x1b[4mSetext H1 heading that wraps across narrow terminal rows\x1b[24m\x1b[22m\n" ++
            "\x1b[1mSetext H2 heading that also wraps across narrow terminal rows\x1b[22m",
    );

    const out = try renderEntriesToBytes(alloc, entries.items, 18, .{});
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "  \x1b[1m\x1b[4m"));
    try std.testing.expect(std.mem.find(u8, out, "\x1b[24m\x1b[22m") != null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[1mSetext H2") != null);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(std.mem.startsWith(u8, line, "  "));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 18);
    }
}

test "renderEntriesToBytes keeps the assistant gutter outside bold prose after a hard newline" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "\x1b[1mfirst\nsecond\x1b[22m");

    const out = try renderEntriesToBytes(alloc, entries.items, 20, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(
        "  \x1b[1mfirst\x1b[0m\n  \x1b[1msecond\x1b[22m",
        out,
    );
}

test "renderEntriesToBytes keeps the assistant gutter outside an OSC 8 link" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(
        &entries,
        alloc,
        1,
        "\x1b]8;id=fx-1;https://example.com\x1b\\\x1b[4mabcdef\x1b[24m\x1b]8;;\x1b\\",
    );

    const out = try renderEntriesToBytes(alloc, entries.items, 5, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "  \x1b[4m\x1b]8;id=fx-1;https://example.com\x1b\\abc"));
    try std.testing.expect(std.mem.find(u8, out, "\x1b[0m\x1b]8;;\x1b\\\n  \x1b[4m\x1b]8;id=fx-1") != null);
}

test "renderEntriesToBytes reflows an inline image label at narrow widths" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "![architecture diagram with a deliberately long label](https://example.com/diagram.png) trailing prose\n",
        &source,
    );

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    for ([_]u16{ 1, 2, 3, 32, 120 }) |cols| {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        try std.testing.expect(std.mem.find(u8, out, "▧") != null);
        if (cols >= 32) try std.testing.expect(std.mem.find(u8, out, "trailing prose") != null);
    }
}

test "renderEntriesToBytes keeps narrow CJK and emoji prose within the gutter" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "\xe6\xbc\xa2\xf0\x9f\x98\x80\n");

    for (1..6) |width| {
        const cols: u16 = @intCast(width);
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        const gutter_tail = if (cols >= 3) "\n  " else "\n ";
        try std.testing.expect(!std.mem.endsWith(u8, out, gutter_tail));
        if (cols <= 3) {
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "?"));
            try std.testing.expect(std.mem.find(u8, out, "\xe6\xbc\xa2") == null);
            try std.testing.expect(std.mem.find(u8, out, "\xf0\x9f\x98\x80") == null);
        }
    }
}

test "renderEntriesToBytes normalizes leading assistant newline after tool status" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "inspected\n", .tool_status);
    try appendAssistantTestEntry(&entries, alloc, 2, "\nassistant paragraph");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings("inspected\n\n  assistant paragraph", out);
}

test "renderEntriesToBytes hides command output in compact view and keeps adjacent raw chunks contiguous" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "one\n", .command_output);
    try appendRawTestEntry(&entries, alloc, 2, "two\n", .command_output);
    try appendAssistantTestEntry(&entries, alloc, 3, "assistant after command");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings("  assistant after command", out);

    var raw_entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&raw_entries, alloc);
    try appendRawTestEntry(&raw_entries, alloc, 1, "one\n", .unknown_raw);
    try appendRawTestEntry(&raw_entries, alloc, 2, "two\n", .unknown_raw);
    try appendAssistantTestEntry(&raw_entries, alloc, 3, "assistant after raw");

    const raw_out = try renderEntriesToBytes(alloc, raw_entries.items, 80, .{});
    defer alloc.free(raw_out);
    try std.testing.expectEqualStrings("one\n\ntwo\n\n  assistant after raw", raw_out);
}

test "renderEntriesToFlowBytes hides command output in compact view and preserves raw-to-assistant gaps" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "one\n", .command_output);
    try appendRawTestEntry(&entries, alloc, 2, "two\n", .command_output);
    try appendAssistantTestEntry(&entries, alloc, 3, "assistant after command");

    const flow = try renderEntriesToFlowBytes(alloc, entries.items, 80, .{});
    defer alloc.free(flow.bytes);

    try std.testing.expectEqualStrings("  assistant after command", flow.bytes);
    try std.testing.expectEqual(@as(u16, 0), flow.trailing_boundary_blank_rows);

    var raw_entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&raw_entries, alloc);
    try appendRawTestEntry(&raw_entries, alloc, 1, "one\n", .unknown_raw);
    try appendRawTestEntry(&raw_entries, alloc, 2, "two\n", .unknown_raw);
    try appendAssistantTestEntry(&raw_entries, alloc, 3, "assistant after raw");

    const raw_flow = try renderEntriesToFlowBytes(alloc, raw_entries.items, 80, .{});
    defer alloc.free(raw_flow.bytes);
    try std.testing.expectEqualStrings("one\n\ntwo\n\n  assistant after raw", raw_flow.bytes);
    try std.testing.expectEqual(@as(u16, 0), raw_flow.trailing_boundary_blank_rows);
}

test "preparation provenance preserves entry identity and block separators" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 11, "tool status\n", .tool_status);
    try appendAssistantTestEntry(&entries, alloc, 12, "assistant response");

    var prepared = try renderEntriesForPreparation(
        alloc,
        entries.items,
        80,
        .{},
        .{ .capture_provenance = true },
    );
    defer prepared.deinit(alloc);

    try std.testing.expectEqualStrings("tool status\n\n  assistant response", prepared.bytes);
    try std.testing.expectEqual(@as(usize, 3), prepared.line_provenance.len);
    try std.testing.expectEqualDeep(
        LineProvenance{ .entry = .{
            .entry_id = 11,
            .entry_class = .tool_status,
        } },
        prepared.line_provenance[0],
    );
    try std.testing.expectEqual(LineProvenance.block_separator, prepared.line_provenance[1]);
    try std.testing.expectEqualDeep(
        LineProvenance{ .entry = .{
            .entry_id = 12,
            .entry_class = .assistant_turn,
        } },
        prepared.line_provenance[2],
    );
}

test "renderEntriesToBytes keeps adjacent subagent statuses contiguous" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "\x1b[2m  │ subagent started\n\x1b[0m", .subagent_status);
    try appendRawTestEntry(&entries, alloc, 2, "\x1b[2m  │ subagent | 1 tools | Reading file\n\x1b[0m", .subagent_status);
    try appendRawTestEntry(&entries, alloc, 3, "\x1b[2m  │ subagent done | summary\n\x1b[0m", .subagent_status);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "\x1b[2m  │ subagent started\x1b[0m\n\x1b[2m  │ subagent | 1 tools | Reading file\x1b[0m\n\x1b[2m  │ subagent done | summary\x1b[0m\n",
        out,
    );
}

test "renderEntriesToBytes reflows assistant_turn at paint-time cols" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "abcdefghij");

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    try std.testing.expectEqualStrings("  abcdefghij", wide);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 5, .{});
    defer alloc.free(narrow);
    try std.testing.expectEqualStrings("  abc\n  def\n  ghi\n  j", narrow);
}

test "renderEntriesToBytes reflows parser-rendered lists at paint-time cols" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "- first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "1. second-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "  - third-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &source,
    );
    try processor.flush(alloc, &source);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    try std.testing.expect(std.mem.find(u8, wide, "first-abcdefghijklmnopqrstuvwxyz") != null);
    try std.testing.expect(std.mem.find(u8, wide, "second-abcdefghijklmnopqrstuvwxyz") != null);
    try std.testing.expect(std.mem.find(u8, wide, "third-abcdefghijklmnopqrstuvwxyz") != null);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 20, .{});
    defer alloc.free(narrow);
    const first = std.mem.find(u8, narrow, "first-").?;
    const second = std.mem.find(u8, narrow, "second-").?;
    const third = std.mem.find(u8, narrow, "third-").?;
    try std.testing.expect(first < second and second < third);
    try std.testing.expect(std.mem.find(u8, narrow, "\n    ") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\n       ") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\n      ") != null);

    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 20);
    }
}

test "renderEntriesToBytes preserves parser-rendered list paragraph indentation" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(alloc, "1. Heading\n   alpha beta gamma delta\n\n- Heading\n  alpha beta gamma delta\n", &source);
    try processor.flush(alloc, &source);
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);
    const narrow = try renderEntriesToBytes(alloc, entries.items, 18, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "       alpha beta\n       gamma delta") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "    alpha beta\n    gamma delta") != null);
}

test "renderEntriesToBytes reflows parser-rendered task lists at paint-time cols" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "- [ ] first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "1. [x] completed-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
            "  - [X] nested-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
        &source,
    );
    try processor.flush(alloc, &source);

    try std.testing.expect(std.mem.find(u8, source.items, "[ ]") == null);
    try std.testing.expect(std.mem.find(u8, source.items, "[x]") == null);
    try std.testing.expect(std.mem.find(u8, source.items, "[X]") == null);
    try std.testing.expect(std.mem.find(u8, source.items, shared_theme.fx_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m completed-") != null);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    try std.testing.expect(std.mem.find(u8, wide, "first-abcdefghijklmnopqrstuvwxyz") != null);
    try std.testing.expect(std.mem.find(u8, wide, "completed-abcdefghijklmnopqrstuvwxyz") != null);
    try std.testing.expect(std.mem.find(u8, wide, "nested-abcdefghijklmnopqrstuvwxyz") != null);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 20, .{});
    defer alloc.free(narrow);
    const first = std.mem.find(u8, narrow, "first-").?;
    const completed = std.mem.find(u8, narrow, "completed-").?;
    const nested = std.mem.find(u8, narrow, "nested-").?;
    try std.testing.expect(first < completed and completed < nested);
    try std.testing.expect(std.mem.find(u8, narrow, "\n    ") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\n         ") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "\n      ") != null);

    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 20);
    }
}

test "renderEntriesToBytes avoids singleton intermediate task continuations" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "  - [ ] nested observer task that wraps across a narrow terminal without losing its continuation indentation\n",
        &source,
    );
    try processor.flush(alloc, &source);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    const rendered = try renderEntriesToBytes(alloc, entries.items, 32, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\n      its continuation\n      indentation") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "\n      its\n      continuation indentation") == null);

    var lines = std.mem.splitScalar(u8, rendered, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 32);
    }
}

test "renderEntriesToBytes indents semantic table and code rows" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    const table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Status |\n" ++
            "|------|--------|\n" ++
            "| api | Complete |\n",
    );
    try entries.append(alloc, .{ .assistant_table = .{ .id = 1, .table = table } });
    try entries.append(alloc, .{ .assistant_code_block = .{
        .id = 2,
        .block = .{
            .language = try alloc.dupe(u8, "zig"),
            .code = try alloc.dupe(u8, "const value = 1;"),
        },
    } });

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "  ┌"));
    try std.testing.expect(std.mem.find(u8, out, "\n  │") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n\n  \x1b[2m─ zig") != null);

    for (1..6) |width| {
        const cols: u16 = @intCast(width);
        const narrow = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(narrow);
        var lines = std.mem.splitScalar(u8, narrow, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        const gutter_tail = if (cols >= 3) "\n  " else "\n ";
        try std.testing.expect(!std.mem.endsWith(u8, narrow, gutter_tail));
    }
}

test "semantic thematic rule fills assistant content width and keeps provenance" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try entries.append(alloc, .{ .assistant_thematic_rule = .{ .id = 7 } });

    const zero = try renderEntriesToBytes(alloc, entries.items, 0, .{});
    defer alloc.free(zero);
    try std.testing.expectEqual(@as(usize, 0), zero.len);

    for ([_]u16{ 1, 2, 3, 48, 120 }) |cols| {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);

        try std.testing.expectEqual(@as(usize, 1), renderedHardLineCount(out));
        try std.testing.expectEqual(cols, display_width.visibleWidthIgnoringAnsi(out));
        try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[22m"));
        try std.testing.expectEqual(@as(usize, cols - assistant_wrap.gutterWidth(cols)), std.mem.count(u8, out, "\xe2\x94\x80"));
    }

    var prepared = try renderEntriesForPreparation(
        alloc,
        entries.items,
        48,
        .{},
        .{ .capture_provenance = true },
    );
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), prepared.line_provenance.len);
    try std.testing.expectEqualDeep(
        LineProvenance{ .entry = .{
            .entry_id = 7,
            .entry_class = .assistant_thematic_rule,
        } },
        prepared.line_provenance[0],
    );
}

test "semantic table renderer frees rendered output when row prefixing fails" {
    const base = testing_allocator.no_resize;

    var table_entry = TranscriptEntry{ .assistant_table = .{
        .id = 1,
        .table = try assistant_presentation.parseTablePayload(
            base,
            "| Name | Status |\n" ++
                "|------|--------|\n" ++
                "| api | Complete |\n",
        ),
    } };
    defer table_entry.deinit(base);

    var reached_success = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        if (renderEntryToBlock(alloc, table_entry, 80, .{})) |block| {
            block.deinit(alloc);
            reached_success = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(reached_success);
}

fn checkCodeBlockRenderAllocationFailures(alloc: Allocator) !void {
    const base = std.testing.allocator;
    var entry = TranscriptEntry{ .assistant_code_block = .{
        .id = 1,
        .block = .{
            .language = try base.dupe(u8, "zig"),
            .code = try base.dupe(u8, "const value = \"ready\"; // highlighted\n"),
        },
    } };
    defer entry.deinit(base);

    const block = try renderEntryToBlock(alloc, entry, 80, .{});
    defer block.deinit(alloc);
}

test "renderEntryToBlock frees all highlighted code allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkCodeBlockRenderAllocationFailures,
        .{},
    );
}

test "renderEntriesToBytes keeps a semantic table as its own assistant entry" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "Before table.\n");
    const table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api | 7 |\n",
    );
    try entries.append(alloc, .{ .assistant_table = .{ .id = 2, .table = table } });
    try appendAssistantTestEntry(&entries, alloc, 3, "After table.\n");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "Name") != null);
    try std.testing.expect(std.mem.find(u8, out, "Before table.").? < std.mem.find(u8, out, "Name").?);
    try std.testing.expect(std.mem.find(u8, out, "Name").? < std.mem.find(u8, out, "After table.").?);
}

test "renderTableForTranscript draws an inline strong header span in the header's own bold" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| prefix __strong__ suffix |\n" ++
            "|------|\n" ++
            "| value |\n",
    );
    defer table.deinit(alloc);

    const out = try renderTableForTranscript(alloc, table, 80);
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(
        u8,
        out,
        "\x1b[1mprefix strong suffix\x1b[22m",
    ) != null);
}

fn withoutEscapesForTest(alloc: Allocator, text: []const u8) ![]u8 {
    var plain: std.ArrayList(u8) = .empty;
    errdefer plain.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        try plain.append(alloc, text[index]);
        index += 1;
    }
    return plain.toOwnedSlice(alloc);
}

// GFM rows hold no newline, so models break a cell's line with `<br>`, and
// GitHub draws it as a line break.
test "renderTableForTranscript breaks a cell's line at <br> and keeps it in code" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Variant | Cell |\n" ++
            "|---|---|\n" ++
            "| plain | all ABIs.<br>Running now |\n" ++
            "| self | one<br/>two |\n" ++
            "| spaced | three<br />four |\n" ++
            "| upper | five<BR>six |\n" ++
            "| code | `a<br>b` |\n",
    );
    defer table.deinit(alloc);

    const out = try renderTableForTranscript(alloc, table, 80);
    defer alloc.free(out);
    const plain = try withoutEscapesForTest(alloc, out);
    defer alloc.free(plain);
    for ([_][]const u8{
        "│ plain   │ all ABIs.   │\n│         │ Running now │\n",
        "│ self    │ one         │\n│         │ two         │\n",
        "│ spaced  │ three       │\n│         │ four        │\n",
        "│ upper   │ five        │\n│         │ six         │\n",
        "│ code    │ a<br>b      │\n",
    }) |rows| {
        std.testing.expect(std.mem.find(u8, plain, rows) != null) catch |err| {
            std.debug.print("missing rows:\n{s}\nin:\n{s}\n", .{ rows, plain });
            return err;
        };
    }
}

test "renderTableForTranscript gives a card's label and value a line each side of a <br>" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name<br>alias | Notes |\n" ++
            "|---|---|\n" ++
            "| api | **one<br>two** |\n",
    );
    defer table.deinit(alloc);

    const out = try renderTableForTranscript(alloc, table, 10);
    defer alloc.free(out);
    const plain = try withoutEscapesForTest(alloc, out);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("Name\nalias\n  api\nNotes\n  one\n  two\n", plain);
    // The bold opens again on the value's second line.
    try std.testing.expect(std.mem.find(u8, out, "  \x1b[1mtwo") != null);
}

fn expectGridLines(out: []const u8, cols: u16) !usize {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    var grid_width: ?usize = null;
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const width = display_width.visibleWidthIgnoringAnsi(line);
        try std.testing.expect(width <= cols);
        if (grid_width) |expected| {
            try std.testing.expectEqual(expected, width);
        } else {
            grid_width = width;
        }
    }
    return count;
}

const decision_table_source =
    "| # | Choice | Direct consequences |\n" ++
    "|---|--------|---------------------|\n" ++
    "| 1 | **Change:** on reopen, an unfinished turn gets `turn_interrupted{reason: crash}`; it's never cut | `recovery.json` and `recovery.asked` go away. The adapter handles a turn that ends in a tool call with no result |\n" ++
    "| 8 | **Keep:** forks start only at turn boundaries (or turn 0) | Mid-turn forks deferred |\n";

test "renderTableForTranscript wraps long cells inside the grid instead of stacking fields" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, decision_table_source);
    defer table.deinit(alloc);

    const cols: u16 = 100;
    const out = try renderTableForTranscript(alloc, table, cols);
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "┌───┬"));
    try std.testing.expect(std.mem.find(u8, out, "Choice: ") == null);
    try std.testing.expect(std.mem.find(u8, out, "#: ") == null);
    // Borders, header, and two rows need seven lines; wrapped cells add more.
    try std.testing.expect(try expectGridLines(out, cols) > 7);
    try std.testing.expect(std.mem.find(u8, out, "\n│ 1 │ ") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n│   │ ") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n│ 8 │ ") != null);
    for ([_][]const u8{ "unfinished", "turn_interrupted{reason:", "recovery.asked", "boundaries", "consequences" }) |word| {
        try std.testing.expect(std.mem.find(u8, out, word) != null);
    }
}

test "renderTableForTranscript closes and reopens inline styles across wrapped cell lines" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Notes |\n" ++
            "|------|-------|\n" ++
            "| api | see `alpha beta gamma delta` and [the project documentation](https://example.com/docs) " ++
            "or [spaced reference](<https://example.com/a b>) now |\n",
    );
    defer table.deinit(alloc);

    const cols: u16 = 30;
    const out = try renderTableForTranscript(alloc, table, cols);
    defer alloc.free(out);
    try std.testing.expect(try expectGridLines(out, cols) > 5);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    while (lines.next()) |line| {
        var style: assistant_pacer.SgrState = .{};
        var hyperlink: ?[]const u8 = null;
        var index: usize = 0;
        while (index < line.len) {
            if (line[index] == 0x1b) {
                const end = display_width.ansiSequenceEnd(line, index);
                style.apply(line[index..end]);
                link_rows.updateLink(line[index..end], &hyperlink);
                index = end;
                continue;
            }
            const word_end = std.mem.findAnyPos(u8, line, index, " \x1b") orelse line.len;
            const word = line[index..word_end];
            for ([_][]const u8{ "alpha", "beta", "gamma", "delta" }) |code_word| {
                if (std.mem.eql(u8, word, code_word)) try std.testing.expect(style.fg == .inline_code);
            }
            for ([_][]const u8{ "project", "documentation", "spaced", "reference" }) |link_word| {
                if (std.mem.eql(u8, word, link_word)) try std.testing.expect(hyperlink != null);
            }
            index = @max(word_end, index + 1);
        }
        try std.testing.expect(!style.isActive());
        try std.testing.expect(hyperlink == null);
    }
}

test "wrapTableCell breaks at the column edge and never emits a blank line" {
    const alloc = std.testing.allocator;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);

    try wrapTableCell(alloc, "A very long header that wraps", 11, &lines, null);
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqualStrings("A very long", lines.items[0].text);
    try std.testing.expectEqualStrings("header that", lines.items[1].text);
    try std.testing.expectEqualStrings("wraps", lines.items[2].text);

    // A code span ending in a space breaks after its last word.
    const cell = try alloc.print("{s}foo \x1b[39m bar", .{shared_theme.current().inline_code_open});
    defer alloc.free(cell);
    try wrapTableCell(alloc, cell, 3, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expect(lines.items[0].close_style);
    try std.testing.expectEqualStrings("bar", lines.items[1].text);
    try std.testing.expect(!lines.items[1].style.isActive());

    // A code span that starts with spaces drops them at the first break and
    // keeps its style on every line.
    const leading = try alloc.print("{s}  configuration\x1b[39m", .{shared_theme.current().inline_code_open});
    defer alloc.free(leading);
    try wrapTableCell(alloc, leading, 7, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("configu", lines.items[0].text);
    try std.testing.expectEqualStrings("ration\x1b[39m", lines.items[1].text);
    for (lines.items) |line| try std.testing.expect(line.style.fg == .inline_code);
    for (1..17) |narrow| {
        try wrapTableCell(alloc, leading, narrow, &lines, null);
        for (lines.items) |line| try std.testing.expect(try hasTableCellText(line.text, null));
    }
}

test "a table cell line cut at a run of spaces ends at its last word" {
    const alloc = std.testing.allocator;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);

    // The run crosses the cut: the space after the last column is the break,
    // and the space before it stays off the line.
    try wrapTableCell(alloc, "aaaa  bbbb", 5, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("aaaa", lines.items[0].text);
    try std.testing.expectEqual(@as(usize, 4), lines.items[0].width);
    try std.testing.expectEqualStrings("bbbb", lines.items[1].text);

    // A tab right before that space has no width, and it stays off too.
    try wrapTableCell(alloc, "aaaa\t bbbb", 4, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("aaaa", lines.items[0].text);
    try std.testing.expectEqualStrings("bbbb", lines.items[1].text);

    // The run comes before the last space that fits.
    try wrapTableCell(alloc, "aa  bbbbbb", 7, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("aa", lines.items[0].text);
    try std.testing.expectEqualStrings("bbbbbb", lines.items[1].text);
}

test "wrapTableCell advances past zero-width units at a break" {
    const alloc = std.testing.allocator;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);

    try wrapTableCell(alloc, "foo \u{200B} bar", 3, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("foo", lines.items[0].text);
    try std.testing.expectEqualStrings("bar", lines.items[1].text);

    const cells = [_][]const u8{
        "foo \u{FE0F} bar",
        "\u{200B} supercalifragilistic",
        "\u{200E} word and more",
        "a\u{200B} \u{200B} b",
    };
    for (cells) |cell| for (1..12) |width| {
        try wrapTableCell(alloc, cell, width, &lines, null);
        for (lines.items) |line| try std.testing.expect(line.width <= width);
    };
}

fn expectTableCellLines(cell: []const u8, width: usize, expected: []const []const u8) !void {
    const alloc = std.testing.allocator;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);
    try wrapTableCell(alloc, cell, width, &lines, null);
    try std.testing.expectEqual(expected.len, lines.items.len);
    for (expected, lines.items) |text, line| {
        try std.testing.expectEqualStrings(text, line.text);
        try std.testing.expect(line.width <= width);
    }
}

test "wrapTableCell breaks a path after a path mark instead of inside a name" {
    try expectTableCellLines("src/board-agent/app/agent/lib/github-writes.ts", 16, &.{ "src/board-agent/", "app/agent/lib/", "github-writes.ts" });
    try expectTableCellLines("not_planned_or_risky_actions", 12, &.{ "not_planned_", "or_risky_", "actions" });
    try expectTableCellLines("native-const-prim-arrays,native-cow-clone", 20, &.{ "native-const-prim-", "arrays,native-cow-", "clone" });
    // A mark that starts the word is not a break, and a part wider than the
    // column still breaks inside it.
    try expectTableCellLines("/usr/local/share/applications", 10, &.{ "/usr/", "local/", "share/", "applicatio", "ns" });

    const alloc = std.testing.allocator;
    const open = shared_theme.current().inline_code_open;
    const styled = try alloc.print("{s}src/board-agent/github-writes.ts\x1b[39m", .{open});
    defer alloc.free(styled);
    const first = try alloc.print("{s}src/board-agent/", .{open});
    defer alloc.free(first);
    try expectTableCellLines(styled, 16, &.{ first, "github-writes.ts\x1b[39m" });
}

test "wrapTableCell keeps closing punctuation with its word" {
    try expectTableCellLines("src/board-agent/github-writes.ts,", 16, &.{ "src/board-agent/", "github-", "writes.ts," });
    try expectTableCellLines("abcdefghijklmnop,", 16, &.{ "abcdefghijklmno", "p," });
    try expectTableCellLines("abcdefghijklmnop).", 16, &.{ "abcdefghijklmno", "p)." });
    try expectTableCellLines("abcdefghijklmnop, next", 16, &.{ "abcdefghijklmno", "p, next" });
    // The last mark ends the line, so the cut moves to the mark before it.
    try expectTableCellLines("src/board-agent/app/agent/tools/,", 32, &.{ "src/board-agent/app/agent/", "tools/," });
    try expectTableCellLines("ls/,", 3, &.{ "ls", "/," });
    // A cut between two closing marks moves before the word's last letter.
    try expectTableCellLines("xxZ;]", 4, &.{ "xx", "Z;]" });
    try expectTableCellLines("a-,)", 3, &.{ "a", "-,)" });
    try expectTableCellLines("abcdefghijklmno),", 16, &.{ "abcdefghijklmn", "o)," });
}

const path_column_table_source =
    "| Gap | Why it's needed | Where in the repository |\n" ++
    "|---|---|---|\n" ++
    "| 1. Close and label issues | The agent cannot close issues (completed / not_planned / duplicate) or add and remove labels to track triage state. It also needs a token profile that can write issues. | src/board-agent/github-writes.ts, src/board-agent/app/agent/tools/, src/board-agent/app/agent/lib/github-writes.ts |\n" ++
    "| 2. Approval policy for scheduled writes | Scheduled runs block every write except comments and reviews. Closing issues on a schedule needs a channel-approved policy (for example, verified completed or duplicate issues up to a daily cap) plus Approve and Deny cards for not_planned or risky actions. | src/board-agent/app/agent/lib/github-writes.ts, src/board-agent/convention-approval.ts (pattern for Slack cards) |\n" ++
    "| 3. Fix review friction | Reviewers must respect replies and dismissals. | src/review/github/ |\n";

const path_column_table_at_241 =
    "┌─────────────────────────────────────────┬───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┬─────────────────────────────────────────────────┐\n" ++
    "│ \x1b[1mGap\x1b[22m                                     │ \x1b[1mWhy it's needed\x1b[22m                                                                                                                                   │ \x1b[1mWhere in the repository\x1b[22m                         │\n" ++
    "├─────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────┤\n" ++
    "│ 1. Close and label issues               │ The agent cannot close issues (completed / not_planned / duplicate) or add and remove labels to track triage state. It also needs a token profile │ src/board-agent/github-writes.ts,               │\n" ++
    "│                                         │ that can write issues.                                                                                                                            │ src/board-agent/app/agent/tools/,               │\n" ++
    "│                                         │                                                                                                                                                   │ src/board-agent/app/agent/lib/github-writes.ts  │\n" ++
    "├─────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────┤\n" ++
    "│ 2. Approval policy for scheduled writes │ Scheduled runs block every write except comments and reviews. Closing issues on a schedule needs a channel-approved policy (for example, verified │ src/board-agent/app/agent/lib/github-writes.ts, │\n" ++
    "│                                         │ completed or duplicate issues up to a daily cap) plus Approve and Deny cards for not_planned or risky actions.                                    │ src/board-agent/convention-approval.ts (pattern │\n" ++
    "│                                         │                                                                                                                                                   │ for Slack cards)                                │\n" ++
    "├─────────────────────────────────────────┼───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┼─────────────────────────────────────────────────┤\n" ++
    "│ 3. Fix review friction                  │ Reviewers must respect replies and dismissals.                                                                                                    │ src/review/github/                              │\n" ++
    "└─────────────────────────────────────────┴───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┴─────────────────────────────────────────────────┘\n";

const path_column_table_at_100 =
    "┌───────────┬─────────────────────────────────────────────────────┬────────────────────────────────┐\n" ++
    "│ \x1b[1mGap\x1b[22m       │ \x1b[1mWhy it's needed\x1b[22m                                     │ \x1b[1mWhere in the repository\x1b[22m        │\n" ++
    "├───────────┼─────────────────────────────────────────────────────┼────────────────────────────────┤\n" ++
    "│ 1. Close  │ The agent cannot close issues (completed /          │ src/board-agent/github-        │\n" ++
    "│ and label │ not_planned / duplicate) or add and remove labels   │ writes.ts,                     │\n" ++
    "│ issues    │ to track triage state. It also needs a token        │ src/board-agent/app/agent/     │\n" ++
    "│           │ profile that can write issues.                      │ tools/,                        │\n" ++
    "│           │                                                     │ src/board-agent/app/agent/lib/ │\n" ++
    "│           │                                                     │ github-writes.ts               │\n" ++
    "├───────────┼─────────────────────────────────────────────────────┼────────────────────────────────┤\n" ++
    "│ 2.        │ Scheduled runs block every write except comments    │ src/board-agent/app/agent/lib/ │\n" ++
    "│ Approval  │ and reviews. Closing issues on a schedule needs a   │ github-writes.ts,              │\n" ++
    "│ policy    │ channel-approved policy (for example, verified      │ src/board-agent/convention-    │\n" ++
    "│ for       │ completed or duplicate issues up to a daily cap)    │ approval.ts (pattern for Slack │\n" ++
    "│ scheduled │ plus Approve and Deny cards for not_planned or      │ cards)                         │\n" ++
    "│ writes    │ risky actions.                                      │                                │\n" ++
    "├───────────┼─────────────────────────────────────────────────────┼────────────────────────────────┤\n" ++
    "│ 3. Fix    │ Reviewers must respect replies and dismissals.      │ src/review/github/             │\n" ++
    "│ review    │                                                     │                                │\n" ++
    "│ friction  │                                                     │                                │\n" ++
    "└───────────┴─────────────────────────────────────────────────────┴────────────────────────────────┘\n";

test "renderTableForTranscript keeps a path column's longest path whole beside wrapping prose" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, path_column_table_source);
    defer table.deinit(alloc);

    // The path column keeps its 47-cell longest path, and the prose wraps at spaces.
    const wide = try renderTableForTranscript(alloc, table, 241);
    defer alloc.free(wide);
    try std.testing.expectEqualStrings(path_column_table_at_241, wide);

    // An even share is 30 cells, so paths break after a slash or a dash and
    // each comma stays with its path.
    const narrow = try renderTableForTranscript(alloc, table, 100);
    defer alloc.free(narrow);
    try std.testing.expectEqualStrings(path_column_table_at_100, narrow);
}

test "wrapTableCell resets a style it cannot restore before the padding" {
    const alloc = std.testing.allocator;
    var lines: std.ArrayList(TableCellLine) = .empty;
    defer lines.deinit(alloc);

    // The tracker keeps no overline.
    try wrapTableCell(alloc, "\x1b[53mfoo bar\x1b[55m", 3, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expect(!lines.items[1].style.isActive());
    try std.testing.expect(lines.items[0].close_style);

    // It keeps a background, and the next line opens it again.
    try wrapTableCell(alloc, "\x1b[48;5;236mfoo bar\x1b[49m", 3, &lines, null);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    var reopen: [assistant_pacer.SgrState.max_opens_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[48;5;236m", reopen[0..lines.items[1].style.writeOpens(&reopen)]);
    try std.testing.expect(lines.items[0].close_style);
}

test "renderTableForTranscript keeps every line within the width at 3 to 120 columns" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, decision_table_source);
    defer table.deinit(alloc);

    for (3..121) |width| {
        const cols: u16 = @intCast(width);
        const out = try renderTableForTranscript(alloc, table, cols);
        defer alloc.free(out);
        try expectLinesWithin(out, cols);
        // Borders take ten cells; "#" needs one cell, Choice 16, and the consequences 14.
        try std.testing.expectEqual(width >= 41, std.mem.find(u8, out, "┬") != null);
    }
}

fn expectLinesWithin(out: []const u8, cols: usize) !void {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
}

const token_breaks_table_source =
    "| Check | Status | Notes |\n" ++
    "|---|---|---|\n" ++
    "| node tsec/scripts/seed.ts update && node tsec/scripts/seed.ts check | Pass (exit 0) | 63 .js files, byte-for-byte stage1 == stage2 == seed fixpoint |\n" ++
    "| TSE_BUILD_JOBS=4 node tsec/scripts/native.ts | Pass (exit 0) | 58 C units compiled and linked cleanly into native tsec (8.0 MB) |\n" ++
    "| TSE_BUILD_JOBS=4 node tsec/test/run.ts --only native-const-prim-arrays,native-cow-clone,native-export-inline,cache-gc,native-stats-line,native-fast-split,build-run305,d307 | Pass (exit 0) | All 8 sections passed (O2 -Werror, ASan+UBSan live 0, 8-thread TSan 0 races, --c-dir, nm -u inline proof, cache-gc 28/28, native-stats-line 213 checks) |\n" ++
    "| node tsec/test/run.ts --only query | Pass (exit 0) | All query and query layout checks passed (nullable own + --cow-reachable) |\n";

test "Unicode display units stay whole in a one-column table at three columns" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\u{2600}\u{FE0F}",
        "\u{231A}\u{FE0E}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F1FA}\u{1F1F8}",
        "#\u{FE0F}\u{20E3}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "\u{1F469}\u{200D}\u{1F4BB}",
    };

    for (sequences) |sequence| {
        const source = try alloc.print("| S |\n|---|\n| {s} |\n", .{sequence});
        defer alloc.free(source);
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);

        const out = try renderTableForTranscript(alloc, table, 3);
        defer alloc.free(out);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
        try std.testing.expect(std.mem.find(u8, out, sequence) != null);
        try expectLinesWithin(out, 3);
    }
}

/// A table of `rows`, copied as its cells are, with no markdown parse.
/// Caller frees it with `deinit`.
fn tableOfCellsForTest(alloc: Allocator, rows: []const []const []const u8) !assistant_presentation.TablePayload {
    const owned_rows = try alloc.alloc(assistant_presentation.TableRow, rows.len);
    for (owned_rows, rows) |*row, cells| {
        const owned_cells = try alloc.alloc([]u8, cells.len);
        for (owned_cells, cells) |*owned, cell| owned.* = try alloc.dupe(u8, cell);
        row.* = .{ .cells = owned_cells };
    }
    const alignments = try alloc.alloc(assistant_presentation.TableColumnAlign, rows[0].len);
    @memset(alignments, .left);
    return .{ .rows = owned_rows, .alignments = alignments, .column_count = rows[0].len };
}

test "expectOnlyTableEscapes refuses an OSC 8 that opens no link" {
    try expectOnlyTableEscapes("a\x1b]8;;https://example.com\x1b\\b\x1b]8;;\x1b\\");
    try std.testing.expectError(error.TestUnexpectedResult, expectOnlyTableEscapes("a\x1b]8;https://example.com\x1b\\b"));
}

/// `out` is UTF-8, every escape in it is a style with only parameter and
/// intermediate bytes between `ESC [` and `m`, or a link with no control
/// between its introducer and its end, as `styleEscapeEnd` keeps them, and
/// no other control is in it but the line breaks between rows.
fn expectOnlyTableEscapes(out: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    var index: usize = 0;
    while (index < out.len) {
        errdefer std.debug.print("at {d} in {f}\n", .{ index, std.zig.fmtString(out) });
        const byte = out[index];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(out, index);
            const sequence = out[index..end];
            const sgr = isCompleteSgr(sequence);
            const link = link_rows.linkSequence(sequence) != null;
            try std.testing.expect(sgr or link);
            const terminator: usize = if (sgr) 0 else if (sequence[sequence.len - 1] == 0x07) 1 else 2;
            const body = if (sgr) sequence[2 .. sequence.len - 1] else sequence[2 .. sequence.len - terminator];
            if (sgr) {
                for (body) |body_byte| try std.testing.expect(body_byte >= 0x20 and body_byte <= 0x3f);
                index = end;
                continue;
            }
            var body_index: usize = 0;
            while (body_index < body.len) {
                const rune = display_width.decodeNextRune(body, body_index);
                try std.testing.expect(rune.codepoint >= 0x20 and (rune.codepoint < 0x7f or rune.codepoint > 0x9f));
                body_index += rune.len;
            }
            index = end;
            continue;
        }
        try std.testing.expect(byte == '\n' or (byte >= 0x20 and byte != 0x7f));
        const rune = display_width.decodeNextRune(out, index);
        try std.testing.expect(rune.codepoint < 0x80 or rune.codepoint > 0x9f);
        index += rune.len;
    }
}

test "a table writes no control from its cells at any width, and keeps its own styles and links" {
    const alloc = std.testing.allocator;
    const styled = "\x1b[1mbold\x1b[22m \x1b]8;id=fx-1;https://example.com\x1b\\link\x1b]8;;\x1b\\";
    const cells = [_][]const u8{
        "\rMK",
        "M\rK",
        "MK\r",
        "\r",
        "MK\r\n",
        "M\nK",
        "M\tK",
        "M\x00\x07\x08K",
        "M\x0b\x0c\x7fK",
        "M\x1bcK",
        "M\u{85}\u{9b}2JK",
        // A control inside what would be a style or a link.
        "\x1b[1\rmK",
        "\x1b[1\tmK",
        "\x1b[1\x07mK",
        "\x1b[1\x1bmK",
        "\x1b[1\x7fmK",
        "\x1b]8;;https://a\rb\x07K",
        "\x1b]8;;https://a\tb\x1b\\K",
        "\x1b]8;;https://a\x1bcb\x07K",
        "\x1b]8;;https://a\x00b\x1b\\K",
        "\x1b]8;;https://a\x7fb\x1b\\K",
        "\x1b[1\u{85}mK",
        "\x1b[1\u{e4}mK",
        "\x1b]8;;https://a\u{9b}b\x1b\\K",
        "\x1b]8;;https://a\x9cb\x1b\\K",
    };
    for (cells) |cell| {
        var table = try tableOfCellsForTest(alloc, &.{ &.{ cell, styled }, &.{ styled, cell } });
        defer table.deinit(alloc);
        for ([_]u16{ 1, 2, 3, 4, 5, 6, 80 }) |cols| {
            errdefer std.debug.print("cell {f} at {d} columns\n", .{ std.zig.fmtString(cell), cols });
            const out = try renderTableForTranscript(alloc, table, cols);
            defer alloc.free(out);
            try expectOnlyTableEscapes(out);
            if (cols == 80) try std.testing.expect(std.mem.find(u8, out, "\x1b]8;id=fx-1;https://example.com\x1b\\") != null);
        }
    }
}

// The markdown parser keeps a link's address as the model wrote it, without
// controls (inline_render.isValidLinkUrl), so it can hold UTF-8 text.
test "a table keeps a link whose address holds UTF-8 text, with either terminator" {
    const alloc = std.testing.allocator;
    const openers = [_][]const u8{
        "\x1b]8;id=fx-1;https://de.wikipedia.org/wiki/Zürich\x1b\\",
        "\x1b]8;;https://例え.jp/パス\x07",
    };
    for (openers) |opener| {
        const cell = try alloc.print("{s}Zürich{s}", .{ opener, if (opener[opener.len - 1] == 0x07) "\x1b]8;;\x07" else "\x1b]8;;\x1b\\" });
        defer alloc.free(cell);
        var table = try tableOfCellsForTest(alloc, &.{ &.{ "k", "v" }, &.{ cell, "v" } });
        defer table.deinit(alloc);
        const out = try renderTableForTranscript(alloc, table, 80);
        defer alloc.free(out);
        try expectOnlyTableEscapes(out);
        try std.testing.expect(std.mem.find(u8, out, opener) != null);
    }

    var parsed = try assistant_presentation.parseTablePayload(alloc, "| Place |\n|---|\n| [Zürich](https://de.wikipedia.org/wiki/Zürich) |\n");
    defer parsed.deinit(alloc);
    const out = try renderTableForTranscript(alloc, parsed, 80);
    defer alloc.free(out);
    try expectOnlyTableEscapes(out);
    try std.testing.expect(std.mem.find(u8, out, ";https://de.wikipedia.org/wiki/Zürich\x1b\\") != null);
}

// A table draws a link as the reply's prose does, so a link whose
// address holds a character that draws nothing or turns text around is text
// there too, from the markdown parser or from a cell built by hand.
test "a table draws a link whose address holds a character that draws nothing or turns text around as text" {
    const alloc = std.testing.allocator;
    // From U+00AD on, format characters that the escapes' list lacks.
    const hidden_characters = [_][]const u8{ "\u{202e}", "\u{200b}", "\u{feff}", "\u{00ad}", "\u{180e}", "\u{0600}", "\u{fff9}", "\u{110bd}", "\u{1d173}" };
    for (hidden_characters) |hidden| {
        errdefer std.debug.print("hidden {f}\n", .{std.zig.fmtString(hidden)});
        const source = try std.mem.replaceOwned(u8, alloc, "| Link |\n|---|\n| [x](https://a.example/{s}y) |\n| <https://b.example/{s}y> |\n| https://c.example/{s}y |\n| [\u{1f469}\u{200d}\u{1f4bb} dev](https://example.com/dev) |\n", "{s}", hidden);
        defer alloc.free(source);
        var parsed = try assistant_presentation.parseTablePayload(alloc, source);
        defer parsed.deinit(alloc);
        const out = try renderTableForTranscript(alloc, parsed, 80);
        defer alloc.free(out);
        try expectOnlyTableEscapes(out);
        for ([_][]const u8{ "a.example/", "b.example/", "c.example/" }) |host| {
            try std.testing.expect(std.mem.find(u8, out, host) != null);
        }
        for ([_][]const u8{ ";https://a.example/", ";https://b.example/", ";https://c.example/" }) |target| {
            try std.testing.expect(std.mem.find(u8, out, target) == null);
        }
        // The good link beside it stays one, with its text's emoji sequence.
        try std.testing.expect(std.mem.find(u8, out, ";https://example.com/dev\x1b\\") != null);
        try std.testing.expect(std.mem.find(u8, out, "\u{1f469}\u{200d}\u{1f4bb} dev") != null);

        const opener = try std.mem.replaceOwned(u8, alloc, "\x1b]8;;https://a.example/{s}y\x1b\\", "{s}", hidden);
        defer alloc.free(opener);
        const cell = try std.mem.concat(alloc, u8, &.{ opener, "x" });
        defer alloc.free(cell);
        var table = try tableOfCellsForTest(alloc, &.{ &.{"k"}, &.{cell} });
        defer table.deinit(alloc);
        const drawn = try renderTableForTranscript(alloc, table, 80);
        defer alloc.free(drawn);
        try expectOnlyTableEscapes(drawn);
        try std.testing.expect(std.mem.find(u8, drawn, opener) == null);
    }
}

/// `out` without escape sequences, as the screen shows it. Caller owns the result.
fn plainTableText(alloc: Allocator, out: []const u8) ![]u8 {
    var plain: std.ArrayList(u8) = .empty;
    errdefer plain.deinit(alloc);
    var index: usize = 0;
    while (index < out.len) {
        if (out[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(out, index), index + 1);
            continue;
        }
        try plain.append(alloc, out[index]);
        index += 1;
    }
    return plain.toOwnedSlice(alloc);
}

fn expectPlainTable(source: []const u8, cols: u16, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, source);
    defer table.deinit(alloc);
    const out = try renderTableForTranscript(alloc, table, cols);
    defer alloc.free(out);
    const plain = try plainTableText(alloc, out);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(expected, plain);
}

const risk_table_source =
    "| Rank | Sev | Failure Mode (Source-Verified on 48785e1) | Exact Gap in vpg Today | Prior Art Parallel |\n" ++
    "|---:|---|---|---|---|\n" ++
    "| 1 | P0 | **GET /v1/pg Describe can execute mutations** | crates/pg-gateway/src/http/pg.rs:290 calls live query during Describe for row-returning SQL, including INSERT/UPDATE/DELETE ... RETURNING, *before* Execute or wire Sync | PG extended-protocol contract / Supabase PostgREST dry-run |\n" ++
    "| 2 | P0 | **Snapshot pin leaks across pooled sessions** | crates/vpage/src/snapshot.rs:118 keeps the pinned version in a thread-local that survives connection reuse | Neon compute pinning / PgBouncer transaction mode |\n";

test "renderTableForTranscript shows a five-column table on a phone as cards with whole words" {
    try expectPlainTable(risk_table_source, 42,
        \\Rank: 1
        \\Sev: P0
        \\Failure Mode (Source-Verified on 48785e1)
        \\  GET /v1/pg Describe can execute
        \\  mutations
        \\Exact Gap in vpg Today
        \\  crates/pg-gateway/src/http/pg.rs:290
        \\  calls live query during Describe for
        \\  row-returning SQL, including
        \\  INSERT/UPDATE/DELETE ... RETURNING,
        \\  before Execute or wire Sync
        \\Prior Art Parallel
        \\  PG extended-protocol contract / Supabase
        \\  PostgREST dry-run
        \\──────────────────────────────────────────
        \\Rank: 2
        \\Sev: P0
        \\Failure Mode (Source-Verified on 48785e1)
        \\  Snapshot pin leaks across pooled
        \\  sessions
        \\Exact Gap in vpg Today
        \\  crates/vpage/src/snapshot.rs:118 keeps
        \\  the pinned version in a thread-local
        \\  that survives connection reuse
        \\Prior Art Parallel
        \\  Neon compute pinning / PgBouncer
        \\  transaction mode
        \\
    );
}

test "renderTableForTranscript keeps the five-column table a boxed grid when its words fit" {
    try expectPlainTable(risk_table_source, 78,
        \\┌──────┬─────┬──────────────────┬────────────────────────┬───────────────────┐
        \\│ Rank │ Sev │ Failure Mode     │ Exact Gap in vpg Today │ Prior Art         │
        \\│      │     │ (Source-Verified │                        │ Parallel          │
        \\│      │     │ on 48785e1)      │                        │                   │
        \\├──────┼─────┼──────────────────┼────────────────────────┼───────────────────┤
        \\│    1 │ P0  │ GET /v1/pg       │ crates/pg-gateway/src/ │ PG                │
        \\│      │     │ Describe can     │ http/pg.rs:290 calls   │ extended-protocol │
        \\│      │     │ execute          │ live query during      │ contract /        │
        \\│      │     │ mutations        │ Describe for           │ Supabase          │
        \\│      │     │                  │ row-returning SQL,     │ PostgREST dry-run │
        \\│      │     │                  │ including              │                   │
        \\│      │     │                  │ INSERT/UPDATE/DELETE   │                   │
        \\│      │     │                  │ ... RETURNING, before  │                   │
        \\│      │     │                  │ Execute or wire Sync   │                   │
        \\├──────┼─────┼──────────────────┼────────────────────────┼───────────────────┤
        \\│    2 │ P0  │ Snapshot pin     │ crates/vpage/src/      │ Neon compute      │
        \\│      │     │ leaks across     │ snapshot.rs:118 keeps  │ pinning /         │
        \\│      │     │ pooled sessions  │ the pinned version in  │ PgBouncer         │
        \\│      │     │                  │ a thread-local that    │ transaction mode  │
        \\│      │     │                  │ survives connection    │                   │
        \\│      │     │                  │ reuse                  │                   │
        \\└──────┴─────┴──────────────────┴────────────────────────┴───────────────────┘
        \\
    );
}

const short_columns_table_source =
    "| Model | In | Out | p50 | p95 | Err | Cost | Cache | Tools |\n" ++
    "|---|---:|---:|---:|---:|---:|---:|---:|---|\n" ++
    "| deep-5.5 | 12.1k | 2.3k | 1.8s | 4.2s | 0.1% | $0.41 | 62% | yes |\n" ++
    "| quick-5 | 11.9k | 1.7k | 0.4s | 1.1s | 0.9% | $0.02 | 40% | partial |\n";

test "renderTableForTranscript drops the frame when only the frame keeps many short columns from fitting" {
    try expectPlainTable(short_columns_table_source, 70,
        \\Model     In     Out   p50   p95   Err   Cost   Cache  Tools
        \\────────  ─────  ────  ────  ────  ────  ─────  ─────  ───────
        \\deep-5.5  12.1k  2.3k  1.8s  4.2s  0.1%  $0.41    62%  yes
        \\quick-5   11.9k  1.7k  0.4s  1.1s  0.9%  $0.02    40%  partial
        \\
    );
}

test "renderTableForTranscript keeps an eleven-column numeric table a boxed grid on a wide screen" {
    const alloc = std.testing.allocator;
    const source =
        "| Model | Params | Context | MMLU | GPQA | HumanEval | SWE-bench | p50 latency | p95 latency | Input price | Output price |\n" ++
        "|---|---|---|---|---|---|---|---|---|---|---|\n" ++
        "| Atlas-XL | 405B | 128K | 88.6% | 51.1% | 89.0% | 41.2% | 820 ms | 2.4 s | $3.00 / 1M | $15.00 / 1M |\n" ++
        "| Corvid-Pro | 230B (MoE, 22B active) | 256K | 86.9% | 49.3% | 87.2% | 38.8% | 520 ms | 1.6 s | $1.20 / 1M | $4.80 / 1M |\n";
    var table = try assistant_presentation.parseTablePayload(alloc, source);
    defer table.deinit(alloc);
    const out = try renderTableForTranscript(alloc, table, 118);
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "┌"));
    try std.testing.expectEqual(@as(usize, 10), try expectGridLines(out, 118));
}

test "renderTableForTranscript shows the labels of a table with no rows when it stacks" {
    try expectPlainTable("| Alpha | Beta |\n|---|---|\n", 5, "Alpha\nBeta\n");
}

/// Expects each line of `out` to close the styles and links it opens, so a
/// line shown alone, or the text after the table, starts plain.
fn expectLinesClose(out: []const u8) !void {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        var style: assistant_pacer.SgrState = .{};
        var hyperlink: ?[]const u8 = null;
        var index: usize = 0;
        while (std.mem.findScalarPos(u8, line, index, 0x1b)) |start| {
            const end = display_width.ansiSequenceEnd(line, start);
            style.apply(line[start..end]);
            link_rows.updateLink(line[start..end], &hyperlink);
            index = end;
        }
        try std.testing.expect(!style.isActive());
        try std.testing.expect(hyperlink == null);
    }
}

const styled_table_sources = [_][]const u8{
    "| **Alpha** | [Beta](https://example.com/b) |\n|---|---|\n",
    "| **Alpha** | PlainCol |\n|---|---|\n| [Beta](https://example.com/b) | `code` and *italic* words |\n",
    "| Name | Link |\n|---|---|\n| **a bold name that wraps** | [a link label that also wraps](https://example.com/a) |\n",
};

test "renderTableForTranscript closes the styles and links of each line it cuts at one and two columns" {
    const alloc = std.testing.allocator;
    for (styled_table_sources[0..2]) |source| {
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);
        for ([_]u16{ 1, 2 }) |cols| {
            const out = try renderTableForTranscript(alloc, table, cols);
            defer alloc.free(out);
            try expectLinesClose(out);
            try expectLinesWithin(out, cols);
        }
    }
}

test "renderTableForTranscript closes the styles and links of every line at every width" {
    const alloc = std.testing.allocator;
    for (styled_table_sources) |source| {
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);
        for (1..81) |width| {
            const out = try renderTableForTranscript(alloc, table, @intCast(width));
            defer alloc.free(out);
            try expectLinesClose(out);
        }
    }
}

test "a table field line cut right where a style or a link opens leaves it out" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://example.com\x1b\\";
    const Case = struct { text: []const u8, want: []const u8 };
    const cases = [_]Case{
        // The opener is for the text the cut leaves out, so neither it nor a
        // close for it is written.
        .{ .text = "ab\x1b[1mcd\x1b[22m", .want = "ab\n" },
        .{ .text = "ab" ++ link ++ "cd" ++ notice_osc8_close, .want = "ab\n" },
        // A cut inside the link still closes it.
        .{ .text = link ++ "abcd" ++ notice_osc8_close, .want = link ++ "ab" ++ notice_osc8_close ++ "\n" },
        // A line that fits keeps its closes.
        .{ .text = "\x1b[1mab\x1b[22m", .want = "\x1b[1mab\x1b[22m\x1b[0m\n" },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try appendCutLine(alloc, &out, case.text, 2, null, null);
        try std.testing.expectEqualStrings(case.want, out.items);
    }
}

test "renderTableForTranscript shows the labels of a table with no rows at one and two columns" {
    try expectPlainTable("| Alpha | Beta |\n|---|---|\n", 2, "Al\nBe\n");
    try expectPlainTable("| Alpha | Beta |\n|---|---|\n", 1, "A\nB\n");
}

const wrapped_steps_table_source =
    "| Step | Status | Notes |\n" ++
    "|---|---|---|\n" ++
    "| build | pass | ok |\n" ++
    "| unit tests | pass | 710 of 710 passed in release safe mode |\n" ++
    "| e2e | fail | two shards timed out |\n";

test "renderTableForTranscript puts a blank line between borderless rows once any row wraps" {
    // The first body row fits on one line; a later one wraps, so every body
    // row is a blank line apart, and the header rule is not.
    try expectPlainTable(wrapped_steps_table_source, 26,
        \\Step   Status  Notes
        \\─────  ──────  ───────────
        \\build  pass    ok
        \\
        \\unit   pass    710 of 710
        \\tests          passed in
        \\               release
        \\               safe mode
        \\
        \\e2e    fail    two shards
        \\               timed out
        \\
    );
}

test "renderTableForTranscript gives a borderless cell a line each side of a <br>" {
    // Too wide for the boxed frame at 26 columns, so the grid is borderless,
    // and a row with a break is a blank line apart from the next.
    try expectPlainTable("| Step | Status | Notes |\n|---|---|---|\n| build | pass | ok<br>cached |\n| unit | pass | 710 of 710<br>passed |\n", 26,
        \\Step   Status  Notes
        \\─────  ──────  ──────────
        \\build  pass    ok
        \\               cached
        \\
        \\unit   pass    710 of 710
        \\               passed
        \\
    );
}

/// The runs of `word` that may not break: it splits after a path mark that
/// is not its first character and has more than closing punctuation after it.
fn expectPiecesWhole(word: []const u8, shown: []const u8) !void {
    var start: usize = 0;
    for (word, 0..) |byte, index| {
        if (index == 0 or std.mem.findScalar(u8, table_layout.token_break_marks, byte) == null) continue;
        if (std.mem.trim(u8, word[index + 1 ..], table_layout.closing_punctuation).len == 0) continue;
        try expectShownWhole(word[start .. index + 1], shown);
        start = index + 1;
    }
    try expectShownWhole(word[start..], shown);
}

fn expectShownWhole(piece: []const u8, shown: []const u8) !void {
    if (display_width.visibleWidth(piece) > table_layout.whole_word_cells) return;
    var lines = std.mem.splitScalar(u8, shown, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, piece) != null) return;
    }
    return error.PieceSplit;
}

test "renderTableForTranscript breaks a long token instead of widening its column" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, token_breaks_table_source);
    defer table.deinit(alloc);

    var columns: [3]table_layout.Column = undefined;
    try measureTableColumns(table, &columns, null);
    var widths: [3]usize = undefined;
    try std.testing.expectEqual(table_layout.Layout.boxed, table_layout.choose(&columns, 160, &widths));
    // Check and Notes share the open width in proportion to their natural widths, and the long token breaks.
    try std.testing.expectEqualSlices(usize, &.{ 73, 13, 64 }, &widths);

    const out = try renderTableForTranscript(alloc, table, 160);
    defer alloc.free(out);
    _ = try expectGridLines(out, 160);
    try std.testing.expect(std.mem.find(u8, out, "Pass (exit 0)") != null);
}

test "renderTableForTranscript never splits a word piece of up to 16 cells at 24 columns or wider" {
    const alloc = std.testing.allocator;
    const sources = [_][]const u8{
        risk_table_source,
        path_column_table_source,
        decision_table_source,
        token_breaks_table_source,
        short_columns_table_source,
        "| English | Japanese | Usage note |\n|---|---|---|\n| Thank you | ありがとうございます | Polite form, safe with strangers and staff |\n| Excuse me | すみません | Useful for getting attention in crowds |\n",
    };
    for (sources) |source| {
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);
        for (24..241) |width| {
            const cols: u16 = @intCast(width);
            const out = try renderTableForTranscript(alloc, table, cols);
            defer alloc.free(out);
            try expectLinesWithin(out, cols);
            const shown = try plainTableText(alloc, out);
            defer alloc.free(shown);
            for (table.rows) |row| for (row.cells) |cell| {
                const text = try plainTableText(alloc, cell);
                defer alloc.free(text);
                var words = std.mem.tokenizeAny(u8, text, " \t");
                while (words.next()) |word| try expectPiecesWhole(word, shown);
            };
        }
    }
}

const StreamedTables = struct {
    alloc: Allocator,
    events: *std.ArrayList(assistant_presentation.Event),
    sink: assistant_presentation.TableCompletion = undefined,

    fn completions(self: *StreamedTables) assistant_presentation.MarkdownCompletions {
        self.sink = .{ .ctx = self, .deliver = deliver };
        return .{ .table = &self.sink };
    }

    fn deliver(raw: *anyopaque, table: assistant_presentation.TablePayload, out: *std.ArrayList(u8)) anyerror!void {
        const self: *StreamedTables = @ptrCast(@alignCast(raw));
        out.clearRetainingCapacity();
        try self.events.append(self.alloc, .{ .table = table });
    }
};

fn lastTableEvent(events: []const assistant_presentation.Event) ?assistant_presentation.TablePayload {
    var found: ?assistant_presentation.TablePayload = null;
    for (events) |event| switch (event) {
        .table => |table| found = table,
        else => {},
    };
    return found;
}

/// The rows of `bytes` as a person sees them: no escapes, no trailing blanks.
fn visibleRowsForTest(alloc: Allocator, bytes: []const u8) ![][]u8 {
    var rows: std.ArrayList([]u8) = .empty;
    errdefer freeRowsForTest(alloc, rows.items);
    defer rows.deinit(alloc);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(alloc);
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == 0x1b) {
                const end = display_width.ansiSequenceEnd(line, i);
                i = if (end > i) end else line.len;
                continue;
            }
            try row.append(alloc, line[i]);
            i += 1;
        }
        while (row.items.len > 0 and row.items[row.items.len - 1] == ' ') row.items.len -= 1;
        try rows.append(alloc, try row.toOwnedSlice(alloc));
    }
    return rows.toOwnedSlice(alloc);
}

fn freeRowsForTest(alloc: Allocator, rows: []const []u8) void {
    for (rows) |row| alloc.free(row);
}

/// Renders a stream as the TUI shows it: the committed text, then the tail.
fn streamedRowsForTest(alloc: Allocator, committed: []const u8, tail: []const assistant_presentation.Event, cols: u16) ![][]u8 {
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    if (committed.len > 0) try appendAssistantTestEntry(&entries, alloc, 1, committed);
    var tail_entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&tail_entries, alloc);
    for (tail) |event| switch (event) {
        .text => |text| try appendAssistantTestEntry(&tail_entries, alloc, std.math.maxInt(u32), text),
        else => return error.UnexpectedTailEvent,
    };
    var rendered = try renderEntriesForPreparation(alloc, entries.items, cols, .{}, .{ .tail = tail_entries.items });
    defer rendered.deinit(alloc);
    return visibleRowsForTest(alloc, rendered.bytes);
}

const streamed_wrap_sources = [_][]const u8{
    "The wrap moves a word down when the next word is the last one on the line, so a reply that streams can show a word on one row and then on the next.\n\nShort words at a row end: a b c d e f g h i j k l m n o p q r s t u v w x y z end.\n",
    "- A bullet item with enough words in it to wrap two or three times at a narrow width\n- Another **bold words** item with `inline code` and [a link](https://fx.sh) inside it\n\n> A quoted line that is long enough to wrap at every width we test, with more words.\n",
    "1. First step with a long explanation that wraps onto the next row\n2. Second step\n\nA closing paragraph with no newline at the end",
};

test "a streamed word never moves to another row" {
    const alloc = std.testing.allocator;
    for (streamed_wrap_sources) |source| for ([_]u16{ 20, 24, 31, 40, 57, 80, 101, 120 }) |cols| {
        var final_text: std.ArrayList(u8) = .empty;
        defer final_text.deinit(alloc);
        {
            var processor = assistant_presentation.MarkdownProcessor{};
            defer processor.deinit(alloc);
            try processor.push(alloc, source, &final_text);
            try processor.flush(alloc, &final_text);
        }
        const final_rows = try streamedRowsForTest(alloc, final_text.items, &.{}, cols);
        defer alloc.free(final_rows);
        defer freeRowsForTest(alloc, final_rows);

        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(u8) = .empty;
        defer committed.deinit(alloc);
        for (0..source.len) |index| {
            try processor.push(alloc, source[index .. index + 1], &committed);
            var tail: std.ArrayList(assistant_presentation.Event) = .empty;
            defer assistant_presentation.deinitEvents(alloc, &tail);
            _ = try processor.renderProvisional(alloc, &tail);
            const rows = try streamedRowsForTest(alloc, committed.items, tail.items, cols);
            defer alloc.free(rows);
            defer freeRowsForTest(alloc, rows);
            for (rows, 0..) |row, row_index| {
                if (row.len == 0) continue;
                const final_row: []const u8 = if (row_index < final_rows.len) final_rows[row_index] else "";
                if (!std.mem.startsWith(u8, final_row, row)) {
                    std.debug.print("cols={d} byte={d} row={d}\n shown: \"{s}\"\n final: \"{s}\"\n", .{ cols, index, row_index, row, final_row });
                    return error.ShownRowMoved;
                }
            }
        }
    };
}

test "a streaming table never changes back to a wider layout" {
    const alloc = std.testing.allocator;
    const sources = [_][]const u8{ risk_table_source, path_column_table_source, decision_table_source, token_breaks_table_source, short_columns_table_source };
    const chunk_bytes = 3;
    for (sources) |source| for ([_]u16{ 42, 58, 78, 118 }) |cols| {
        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(assistant_presentation.Event) = .empty;
        defer assistant_presentation.deinitEvents(alloc, &committed);
        var collector = StreamedTables{ .alloc = alloc, .events = &committed };
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        var widest: u8 = 0;
        var start: usize = 0;
        while (start < source.len) : (start += chunk_bytes) {
            const end = @min(start + chunk_bytes, source.len);
            try processor.pushWithCompletions(alloc, source[start..end], &text, collector.completions());
            text.clearRetainingCapacity();
            var tail: std.ArrayList(assistant_presentation.Event) = .empty;
            defer assistant_presentation.deinitEvents(alloc, &tail);
            _ = try processor.renderProvisional(alloc, &tail);
            const shown = lastTableEvent(tail.items) orelse lastTableEvent(committed.items) orelse continue;
            if (shown.column_count == 0) continue;
            const columns = try alloc.alloc(table_layout.Column, shown.column_count);
            defer alloc.free(columns);
            const widths = try alloc.alloc(usize, shown.column_count);
            defer alloc.free(widths);
            try measureTableColumns(shown, columns, null);
            const layout: u8 = @backingInt(table_layout.choose(columns, cols, widths));
            try std.testing.expect(layout >= widest);
            widest = layout;
        }
    };
}

test "a streaming table keeps its layout while its open row ends in an unfinished link or entity" {
    const alloc = std.testing.allocator;
    const head = "| Area | File | Function | Notes | Link |\n|---|---|---|---|---|\n| render | transcript_blocks.zig | renderTableForTranscript | draws the boxed grid when every word fits | ";
    const sources = [_][]const u8{ head ++ "[docs](https://example.com/docs) |\n", head ++ "R&amp;D |\n" };
    const min_cols: u16 = 20;
    const max_cols: u16 = 160;
    for (sources) |source| {
        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var committed: std.ArrayList(assistant_presentation.Event) = .empty;
        defer assistant_presentation.deinitEvents(alloc, &committed);
        var collector = StreamedTables{ .alloc = alloc, .events = &committed };
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        var widest: [max_cols - min_cols + 1]u8 = @splat(0);
        for (0..source.len) |index| {
            try processor.pushWithCompletions(alloc, source[index .. index + 1], &text, collector.completions());
            text.clearRetainingCapacity();
            var tail: std.ArrayList(assistant_presentation.Event) = .empty;
            defer assistant_presentation.deinitEvents(alloc, &tail);
            _ = try processor.renderProvisionalWithPolicy(alloc, &tail, .live);
            const shown = lastTableEvent(tail.items) orelse lastTableEvent(committed.items) orelse continue;
            const columns = try alloc.alloc(table_layout.Column, shown.column_count);
            defer alloc.free(columns);
            const widths = try alloc.alloc(usize, shown.column_count);
            defer alloc.free(widths);
            try measureTableColumns(shown, columns, null);
            for (&widest, min_cols..) |*widest_layout, cols| {
                const layout: u8 = @backingInt(table_layout.choose(columns, cols, widths));
                if (layout < widest_layout.*) {
                    std.debug.print("cols={d}: layout {d} came back after {d} at \"{s}\"\n", .{ cols, layout, widest_layout.*, source[0 .. index + 1] });
                    return error.LayoutCameBack;
                }
                widest_layout.* = layout;
            }
        }
    }
}

test "renderEntriesToBytes keeps semantic code as its own assistant entry" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "Before code.\n");
    const block = assistant_presentation.CodeBlockPayload{
        .language = try alloc.dupe(u8, "zig"),
        .code = try alloc.dupe(u8, "  const value = 1;\n"),
    };
    try entries.append(alloc, .{ .assistant_code_block = .{ .id = 2, .block = block } });
    try appendAssistantTestEntry(&entries, alloc, 3, "After code.\n");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.find(u8, out, "Before code.").? < std.mem.find(u8, out, "const").?);
    try std.testing.expect(std.mem.find(u8, out, "const").? < std.mem.find(u8, out, "After code.").?);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[2m─ zig ─") != null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[2mzig\x1b[22m\n─") == null);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 6, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "┌") == null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 6);
    }
}

test "renderEntriesToBytes rebuilds user card at paint-time cols" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendUserTestEntry(&entries, alloc, 1, "this is a long user prompt that should wrap at narrow widths but not at a wide width");

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    const narrow = try renderEntriesToBytes(alloc, entries.items, 30, .{});
    defer alloc.free(narrow);

    try std.testing.expect(narrow.len > wide.len);
    try std.testing.expect(std.mem.startsWith(u8, wide, user_message_card.promptMarkerStyle()));
    try std.testing.expect(std.mem.find(u8, wide, "┃") != null);
    try std.testing.expect(std.mem.find(u8, wide, "this is") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "this is") != null);
}

test "renderEntriesToBytes preserves selected skill token spans through user card reflow" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    const text = "raw $review then $review after";
    const text_dup = try alloc.dupe(u8, text);
    var handed_off = false;
    errdefer if (!handed_off) alloc.free(text_dup);
    const images = try alloc.alloc(types.ImageAttachment, 0);
    errdefer if (!handed_off) alloc.free(images);
    const skill_tokens = try alloc.alloc(input_visual_layout.SkillTokenSpan, 1);
    errdefer if (!handed_off) alloc.free(skill_tokens);
    const token_name = try alloc.dupe(u8, "review");
    errdefer if (!handed_off) alloc.free(token_name);
    const token_path = try alloc.dupe(u8, "/tmp/review");
    errdefer if (!handed_off) alloc.free(token_path);
    skill_tokens[0] = .{
        .raw_start = "raw $review then ".len,
        .raw_end = "raw $review then $review".len,
        .name = token_name,
        .path = token_path,
    };
    try entries.append(alloc, .{ .user_turn = .{
        .id = 1,
        .turn = .{ .text = text_dup, .images = images },
        .skill_tokens = skill_tokens,
    } });
    handed_off = true;

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    const narrow = try renderEntriesToBytes(alloc, entries.items, 24, .{});
    defer alloc.free(narrow);

    try std.testing.expect(std.mem.find(u8, wide, "$review then ") != null);
    try std.testing.expect(std.mem.find(u8, wide, shared_theme.fx_dark.user_card_accent_style ++ "review") != null);
    try std.testing.expect(std.mem.find(u8, wide, "$review then $review") == null);
    try std.testing.expect(std.mem.find(u8, narrow, "$review") != null);
    try std.testing.expect(std.mem.find(u8, narrow, shared_theme.fx_dark.user_card_accent_style ++ "review") != null);
}

test "renderEntriesToBytes keeps current user rails scoped through reflow" {
    const alloc = std.testing.allocator;
    user_message_card.setStyle(false, null);
    user_message_card.setStyle(false, .{ .r = 20, .g = 80, .b = 140 });
    defer user_message_card.setStyle(false, null);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendUserTestEntry(&entries, alloc, 1, "this submitted prompt should wrap at narrow widths");
    try appendRawTestEntry(&entries, alloc, 2, "Z", .unknown_raw);

    for ([_]u16{ 80, 30 }) |cols| {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);
        var grid = try vt_emulator.Grid.init(alloc, cols, 12);
        defer grid.deinit();
        try grid.feed(out);

        var prompt_found = false;
        var following_entry_found = false;
        var row: u16 = 1;
        while (row <= grid.rows) : (row += 1) {
            var col: u16 = 1;
            while (col <= grid.cols) : (col += 1) {
                const cell = grid.cellAt(row, col).?;
                if (cell.codepoint == '┃') {
                    prompt_found = true;
                    try std.testing.expect(cell.style.bg.eql(.default));
                    try std.testing.expect(cell.style.fg.eql(.{ .indexed = 255 }));
                }
                if (cell.codepoint == 'Z') {
                    following_entry_found = true;
                    try std.testing.expect(cell.style.eql(.{}));
                }
            }
        }
        try std.testing.expect(prompt_found);
        try std.testing.expect(following_entry_found);
    }
}

test "current compact rendering reflows user prompts without card background" {
    const alloc = std.testing.allocator;
    user_message_card.setStyle(false, .{ .r = 20, .g = 80, .b = 140 });
    defer user_message_card.setStyle(false, null);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendUserTestEntry(&entries, alloc, 1, "minimal prompt");

    const out = try renderEntriesWithOverridesToBytes(alloc, entries.items, 80, .{}, &.{});
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m \x1b[1mminimal prompt"));
    try std.testing.expect(std.mem.find(u8, out, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[K") == null);
}

test "current compact rendering reflows user prompts with the fill after the rail when the message background is on" {
    const alloc = std.testing.allocator;
    user_message_card.setStyle(false, .{ .r = 20, .g = 80, .b = 140 });
    user_message_card.setFillEnabled(true);
    defer {
        user_message_card.setFillEnabled(false);
        user_message_card.setStyle(false, null);
    }

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendUserTestEntry(&entries, alloc, 1, "minimal prompt");

    const out = try renderEntriesWithOverridesToBytes(alloc, entries.items, 80, .{}, &.{});
    defer alloc.free(out);

    // The fill is the terminal background tinted toward white.
    try std.testing.expect(std.mem.startsWith(
        u8,
        out,
        shared_theme.fx_dark.user_card_marker_style ++ "┃\x1b[0m\x1b[48;2;38;94;149m \x1b[1mminimal prompt\x1b[63X\x1b[0m\n",
    ));
}

test "a preparation resumed after any prefix equals the full preparation" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 1, "fx v0 · Run /help for commands\n", .welcome);
    try appendUserTestEntry(&entries, alloc, 2, "Read the notes");
    try appendRawTestEntry(&entries, alloc, 3, "● Read notes.txt\n", .tool_status);
    try appendAssistantTestEntry(&entries, alloc, 4, "Here is **a** summary with a long line that wraps across the narrow width used here.");
    try entries.append(alloc, .{ .assistant_thematic_rule = .{ .id = 5 } });
    try appendRawTestEntry(&entries, alloc, 6, "0s (↑5 ↓5)\n", .turn_summary);
    try appendSemanticNoticeTestEntry(&entries, alloc, 7, .{ .topic = "version", .tone = .neutral, .body = "0.0.16" });
    try appendUserTestEntry(&entries, alloc, 8, "Run a command");
    try appendRawTestEntry(&entries, alloc, 9, "● Ran printf 'hello'\n", .tool_status);
    try appendRawTestEntry(&entries, alloc, 10, "hello\n", .command_output);
    try appendAssistantTestEntry(&entries, alloc, 11, "TURN_TWO_DONE");

    const finality_ids = [_]u32{ 3, 11 };
    const summary_ids = [_]?u32{ 6, null, 9 };
    const Run = struct {
        fn prepare(
            list: []const TranscriptEntry,
            resume_from: ?*const PreparationResume,
            capture_at: ?usize,
            captured: ?*?PreparationResume,
            floors: []?usize,
        ) !TranscriptPreparationBytes {
            @memset(floors, null);
            return renderEntriesForPreparation(std.testing.allocator, list, 40, .{}, .{
                .target_entry_id = 4,
                .target_byte_entry_id = 9,
                .finality_entry_ids = &finality_ids,
                .finality_entry_floor_bytes = floors,
                .folded_summary_entry_ids = &summary_ids,
                .capture_provenance = true,
                .resume_from = resume_from,
                .capture_at = capture_at,
                .captured = captured,
            });
        }
    };
    var full_floors: [finality_ids.len]?usize = undefined;
    var full = try Run.prepare(entries.items, null, null, null, &full_floors);
    defer full.deinit(alloc);
    for (0..entries.items.len + 1) |at| {
        var captured: ?PreparationResume = null;
        defer if (captured) |*value| value.deinit(alloc);
        var first_floors: [finality_ids.len]?usize = undefined;
        var first = try Run.prepare(entries.items, null, at, &captured, &first_floors);
        defer first.deinit(alloc);
        try std.testing.expectEqualStrings(full.bytes, first.bytes);
        try std.testing.expectEqual(at, captured.?.entry_count);

        var floors: [finality_ids.len]?usize = undefined;
        var resumed = try Run.prepare(entries.items, &captured.?, null, null, &floors);
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings(full.bytes, resumed.bytes);
        try std.testing.expectEqualDeep(full.line_provenance, resumed.line_provenance);
        try std.testing.expectEqualSlices(usize, full.folded_summary_indices, resumed.folded_summary_indices);
        try std.testing.expectEqual(full.target_entry_start_line, resumed.target_entry_start_line);
        try std.testing.expectEqual(full.target_entry_start_byte, resumed.target_entry_start_byte);
        try std.testing.expectEqual(full.trailing_boundary_blank_rows, resumed.trailing_boundary_blank_rows);
        try std.testing.expectEqualSlices(?usize, &full_floors, &floors);
    }
}

test "markdown rules and table edges take the theme's rule color" {
    const alloc = std.testing.allocator;
    var theme = shared_theme.fx_dark;
    theme.rule_open = "\x1b[38;5;4m";
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);

    const rule = try renderThematicRuleForTranscript(alloc, 20);
    defer alloc.free(rule);
    try std.testing.expect(std.mem.find(u8, rule, "\x1b[38;5;4m─") != null);
    try std.testing.expect(std.mem.find(u8, rule, "\x1b[2m") == null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendTableBorder(alloc, &out, "┌", "┬", "┐", &.{ 3, 4 }, null, null);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[38;5;4m┌"));

    out.clearRetainingCapacity();
    try ansi.writeMarked(alloc, &out, shared_theme.current().rule_open, "│", .plain);
    try std.testing.expectEqualStrings("\x1b[38;5;4m│\x1b[39m", out.items);
}

const themed_marker_sources = [_][]const u8{
    "How the rules are enforced\n" ++
        "- The list says what to do: each item gets its group's rule next to it, for example \"NEW: ask the owner\".\n" ++
        "- **No merge for drafts:** the check cannot stop the merge itself, so the draft jobs get the rule never merge.\n" ++
        "  - A nested item with enough words in it to wrap onto another row\n",
    "1. The scheduler finds the worker by its job, not by its tab, so a moved tab never stops it.\n" ++
        "12. A launch command starts a job in the right group and delivers the task with a check.\n" ++
        "3. [ ] An open task with enough words in it to wrap onto another row\n",
    "> A quoted line that is long enough to wrap at every width we test, with more words.\n" ++
        "> > A nested quote that is also long enough to wrap at the widths we test here.\n",
};

fn themedMarkerRows(alloc: Allocator, theme: shared_theme.Theme, source: []const u8, cut: usize, cols: u16) ![][]u8 {
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var committed: std.ArrayList(u8) = .empty;
    defer committed.deinit(alloc);
    try processor.push(alloc, source[0..cut], &committed);
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer assistant_presentation.deinitEvents(alloc, &tail);
    if (cut == source.len) {
        try processor.flush(alloc, &committed);
    } else {
        _ = try processor.renderProvisional(alloc, &tail);
    }
    return streamedRowsForTest(alloc, committed.items, tail.items, cols);
}

test "a theme's marker colors never change where wrapped list and quote rows start" {
    const alloc = std.testing.allocator;
    var truecolor = shared_theme.fx_dark;
    truecolor.list_marker_open = "\x1b[38;2;214;214;221m";
    truecolor.quote_open = "\x1b[38;2;240;240;240m";
    var styled = shared_theme.fx_dark;
    styled.list_marker_open = "\x1b[1;38;5;2m";
    styled.quote_open = "\x1b[3;38;5;3m";
    for (themed_marker_sources) |source| for ([_]u16{ 20, 33, 44, 60, 80, 120 }) |cols| {
        for (1..source.len + 1) |cut| {
            const plain = try themedMarkerRows(alloc, shared_theme.fx_dark, source, cut, cols);
            defer alloc.free(plain);
            defer freeRowsForTest(alloc, plain);
            for ([_]shared_theme.Theme{ truecolor, styled }) |theme| {
                const rows = try themedMarkerRows(alloc, theme, source, cut, cols);
                defer alloc.free(rows);
                defer freeRowsForTest(alloc, rows);
                std.testing.expectEqual(plain.len, rows.len) catch |err| {
                    std.debug.print("cols={d} cut={d} list_marker={f}\n", .{ cols, cut, std.zig.fmtString(theme.list_marker_open) });
                    return err;
                };
                for (plain, rows) |want, got| std.testing.expectEqualStrings(want, got) catch |err| {
                    std.debug.print("cols={d} cut={d} list_marker={f}\n", .{ cols, cut, std.zig.fmtString(theme.list_marker_open) });
                    return err;
                };
            }
        }
    };
}

/// Each row of `bytes` draws on the terminal engine on as many rows as the
/// row count gives it, as the transcript painter requires of every row.
fn expectRowsDrawAsMeasured(bytes: []const u8, cols: u16) !void {
    var rows = std.mem.splitScalar(u8, bytes, '\n');
    while (rows.next()) |row| {
        const measured = transcript_measure.visualRowsForLine(row, cols);
        var grid = try vt_emulator.Grid.init(std.testing.allocator, cols, measured + 1);
        defer grid.deinit();
        grid.over_limit = .drop;
        var stats: vt_emulator.FeedStats = .{};
        try grid.feedWithStats(row, &stats);
        errdefer std.debug.print("row {f} at {d} columns: {d} measured, {d} drawn, cursor on row {d}\n", .{
            std.zig.fmtString(row), cols, measured, stats.max_row_touched, grid.cursor_row,
        });
        try std.testing.expectEqual(measured, @max(stats.max_row_touched, 1));
        try std.testing.expect(grid.cursor_row <= measured);
    }
}

test "rows with a character that no row holds draw on as many rows as they measure" {
    const alloc = std.testing.allocator;
    // A keycap starts with an ASCII byte, which the scan does not step over,
    // so no keycap stays, two columns wide.
    for ([_][]const u8{ "日", "a日", "     日", "ab 日本", "1\u{fe0f}\u{20e3}", "a #\u{fe0f}\u{20e3}", "*\u{fe0f}\u{20e3} b" }) |text| {
        errdefer std.debug.print("text '{s}'\n", .{text});
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try appendRawTestEntry(&entries, alloc, 1, text, .unknown_raw);
        try appendSemanticNoticeTestEntry(&entries, alloc, 2, .{ .topic = "", .tone = .warning, .body = text });
        for (entries.items) |entry| for ([_]TranscriptPresentation{ .compact, .full }) |presentation| {
            const block = try renderEntryToBlockForPresentation(alloc, entry, 1, .{}, presentation);
            defer block.deinit(alloc);
            try expectRowsDrawAsMeasured(block.bytes, 1);
        };

        const answers = [_]types.QuestionAnswer{.{ .question = text, .answer = text }};
        const answered = try question_resolution.compose(alloc, &answers, 1);
        defer alloc.free(answered);
        try expectRowsDrawAsMeasured(answered, 1);

        const diff = try std.mem.concat(alloc, u8, &.{ "\x1b[38;5;252m  │ \x1b[38;5;77m1 +\x1b[38;5;252m ", text, "\x1b[0m\n" });
        defer alloc.free(diff);
        const reflowed = try reflowDiffBlock(alloc, diff, 1);
        defer alloc.free(reflowed);
        try expectRowsDrawAsMeasured(reflowed, 1);
    }
}

test "only a character that no row holds draws as ?" {
    const alloc = std.testing.allocator;
    const text = "\x1b[1m漢\u{0301}\x1b[0m e\u{0301} 👍🏽 🇯🇵 \x1b]8;;https://x.example\x1b\\日本\x1b]8;;\x1b\\";
    var raw: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&raw, alloc);
    try appendRawTestEntry(&raw, alloc, 1, text, .unknown_raw);

    // From two columns on a row holds every character, and nothing draws at
    // zero, so rows keep their bytes.
    for ([_]u16{ 0, 2, 3, 8, 80 }) |cols| {
        try std.testing.expect(try markUnfitCharacters(alloc, text, cols) == null);
        for ([_]TranscriptPresentation{ .compact, .full }) |presentation| {
            const block = try renderEntryToBlockForPresentation(alloc, raw.items[0], cols, .{}, presentation);
            defer block.deinit(alloc);
            try std.testing.expectEqualStrings(text, block.bytes);
        }
    }

    // The character and its marks draw as one `?`, in its style and its link.
    const marked = (try markUnfitCharacters(alloc, text, 1)).?;
    defer alloc.free(marked);
    try std.testing.expectEqualStrings("\x1b[1m?\x1b[0m e\u{0301} ? ? \x1b]8;;https://x.example\x1b\\??\x1b]8;;\x1b\\", marked);
    // A line break, a carriage return, or a tab after it is not a mark.
    const rows = (try markUnfitCharacters(alloc, "日\n本\u{0301}\r\nx\t漢\t", 1)).?;
    defer alloc.free(rows);
    try std.testing.expectEqualStrings("?\n?\r\nx\t?\t", rows);
    // A keycap, which starts with an ASCII byte,
    // is one character; a digit or a `#` that no keycap follows stays.
    const keycaps = "1\u{fe0f}\u{20e3} \x1b[1m#\u{fe0f}\u{20e3}\x1b[0m*\u{fe0f}\u{20e3}9 #x";
    for ([_]u16{ 0, 2, 80 }) |cols| try std.testing.expect(try markUnfitCharacters(alloc, keycaps, cols) == null);
    const marked_keycaps = (try markUnfitCharacters(alloc, keycaps, 1)).?;
    defer alloc.free(marked_keycaps);
    try std.testing.expectEqualStrings("? \x1b[1m?\x1b[0m?9 #x", marked_keycaps);

    // Rows that draw their own `?` have nothing left for the mark to change.
    var own: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&own, alloc);
    try appendAssistantTestEntry(&own, alloc, 1, "Pick 日本\n```\n日本\n```\n| 日本 | b |\n|---|---|\n| 日 | 本 |");
    try appendRawTestEntry(&own, alloc, 2, "● Ran printf 日本", .tool_status);
    for (own.items) |entry| for ([_]TranscriptPresentation{ .compact, .full }) |presentation| {
        const block = try renderEntryToBlockForPresentation(alloc, entry, 1, .{}, presentation);
        defer block.deinit(alloc);
        try std.testing.expect(try markUnfitCharacters(alloc, block.bytes, 1) == null);
    };
}

// At one column a tab moves no column, so the terminal joins a mark after it
// to the `?`.
test "at one column, a mark after a tab goes with the character drawn as ?" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, marked: []const u8 };
    const cases = [_]Case{
        .{ .text = "日\t\u{301}Z", .marked = "?Z" },
        .{ .text = "\x1b[1m日\t\t\u{301}\t\u{302}\x1b[0mZ", .marked = "\x1b[1m?\x1b[0mZ" },
        // A tab that no mark follows stays, and so does a mark after a line
        // break or a space.
        .{ .text = "日\tZ\t", .marked = "?\tZ\t" },
        .{ .text = "日\t\n\u{301}", .marked = "?\t\n\u{301}" },
        .{ .text = "日\t \u{301}", .marked = "?\t \u{301}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(case.text)});
        const marked = (try markUnfitCharacters(alloc, case.text, 1)).?;
        defer alloc.free(marked);
        try std.testing.expectEqualStrings(case.marked, marked);
    }
    // A character that fits keeps the mark after its tab.
    try std.testing.expect(try markUnfitCharacters(alloc, "e\t\u{301}", 1) == null);
}

// Every raw entry, diff, notice, and
// answered question goes through `markUnfitCharacters` at every width.
test "from two columns on, a row holds every character, so nothing reads the text for one it cannot hold" {
    const alloc = std.testing.allocator;
    const text = "日本 e\u{301} 👍🏽 🇯🇵 1\u{fe0f}\u{20e3}";
    for ([_]u16{ 0, 2, 3, 80, std.math.maxInt(u16) }) |cols| {
        errdefer std.debug.print("cols {d}\n", .{cols});
        const reads = display_width.unitReadsForTest();
        try std.testing.expect(try markUnfitCharacters(alloc, text, cols) == null);
        try std.testing.expectEqual(reads, display_width.unitReadsForTest());
    }
    // One column reads it, and draws each character as `?`.
    const marked = (try markUnfitCharacters(alloc, text, 1)).?;
    defer alloc.free(marked);
    try std.testing.expectEqualStrings("?? e\u{301} ? ? ?", marked);
}

test "at one column, empty text, a byte that is not UTF-8, and a cut escape stay as they are" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "\xff", "\x1b", "\x1b[", "\x1b]8;;https://x.example" }) |text| {
        errdefer std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        try std.testing.expect(try markUnfitCharacters(alloc, text, 1) == null);
    }
}

/// The most bytes the `sgr_ends_styles` fuzz target reads.
const max_sgr_ends_fuzz_bytes = 256;

/// The parameters the fuzz target builds an SGR of digits and semicolons
/// from, one for each fuzzed byte: the values `sgrEndsStyles` names, values
/// next to them, leading zeros, values past a `u16`, and separators, so
/// empty parameters come too.
const sgr_ends_fuzz_semicolon_tokens = [_][]const u8{
    ";",  ";",  ";",  ";",   "0",     "00",    "1",  "2",  "02", "5",  "05", "9",  "21", "22",
    "23", "24", "25", "26",  "27",    "28",    "29", "30", "38", "39", "48", "49", "54", "55",
    "58", "59", "60", "255", "65535", "65536",
};

/// `sgr_ends_fuzz_semicolon_tokens` with colons, for colon forms.
const sgr_ends_fuzz_colon_tokens = sgr_ends_fuzz_semicolon_tokens ++ [_][]const u8{ ":", ":", "38:5:1", "38:2::1:2:3", "4:3", "4:0", "0:1", "1:0" };

/// The longest SGR the fuzz target builds.
const sgr_ends_fuzz_sequence_bytes = longest: {
    var token_bytes: usize = 0;
    for (sgr_ends_fuzz_colon_tokens) |token| token_bytes = @max(token_bytes, token.len);
    break :longest "\x1b[m".len + max_sgr_ends_fuzz_bytes * token_bytes;
};

test "sgrEndsStyles reads any bytes, and reads its parameters by the rule it states" {
    try std.testing.fuzz({}, fuzzSgrEndsStyles, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b[m",
            "\x1b[0m",
            "\x1b[;m",
            "\x1b[;1m",
            "\x1b[1;;m",
            "\x1b[22;23;24;25;27;28;29;39;49;59m",
            "\x1b[26m",
            "\x1b[38m",
            "\x1b[38;5;0m",
            "\x1b[38;5;1;0m",
            "\x1b[38;2;0;0m",
            "\x1b[38;2;255;0;0;0m",
            "\x1b[48;05;0m",
            "\x1b[58;5m",
            "\x1b[65536m",
            "\x1b[38;5:1;0m",
            "\x1b[38:2::1:2:3m",
            "\x1b[38;2;1;2;0:1m",
            "\x1b[38;2;1:2;0;0m",
            "\x1b[1;:1m",
            "\x1b[4:0m",
            "\x1b[>4;0m",
            "\x1b[1;0",
            "\x1b]8;;\x1b\\",
            "\x00\x16\x04\x09\x04\x05",
        }) ++ @import("fuzz_corpus").sgr_ends_styles.*),
    });
}

test "every saved input of the sgr_ends_styles fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").sgr_ends_styles, max_sgr_ends_fuzz_bytes);
}

/// Reads fuzzed bytes as an SGR, as they come and as the parameters they
/// pick, one token for each byte, and checks `sgrEndsStyles` on each: it
/// never fails, and its answer depends only on the bytes and, for an SGR of
/// digits, semicolons, and colons, follows `sgrEndsStylesByRule`.
fn fuzzSgrEndsStyles(_: void, smith: *std.testing.Smith) !void {
    var input: [max_sgr_ends_fuzz_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    errdefer std.debug.print("bytes: \"{f}\"\n", .{@import("fuzz_seed").preview(bytes)});
    try expectSgrEndsStylesOf(bytes);

    var semicolon_buf: [sgr_ends_fuzz_sequence_bytes]u8 = undefined;
    const semicolon = sgrOfFuzzTokens(&semicolon_buf, bytes, &sgr_ends_fuzz_semicolon_tokens);
    errdefer std.debug.print("semicolon SGR: \"{f}\"\n", .{@import("fuzz_seed").preview(semicolon)});
    try expectSgrEndsStylesOf(semicolon);

    var colon_buf: [sgr_ends_fuzz_sequence_bytes]u8 = undefined;
    const colon = sgrOfFuzzTokens(&colon_buf, bytes, &sgr_ends_fuzz_colon_tokens);
    errdefer std.debug.print("colon SGR: \"{f}\"\n", .{@import("fuzz_seed").preview(colon)});
    try expectSgrEndsStylesOf(colon);
}

/// An SGR in `buf` whose parameters are the tokens that `bytes` pick, one for each byte.
fn sgrOfFuzzTokens(buf: *[sgr_ends_fuzz_sequence_bytes]u8, bytes: []const u8, tokens: []const []const u8) []const u8 {
    @memcpy(buf[0..2], "\x1b[");
    var len: usize = 2;
    for (bytes) |byte| {
        const token = tokens[byte % tokens.len];
        @memcpy(buf[len..][0..token.len], token);
        len += token.len;
    }
    buf[len] = 'm';
    return buf[0 .. len + 1];
}

/// Fails unless `sgrEndsStyles` gives a copy of `sequence` with other bytes
/// around it the same answer and, when it is an SGR of digits, semicolons,
/// and colons, the answer of `sgrEndsStylesByRule`.
fn expectSgrEndsStylesOf(sequence: []const u8) !void {
    const answer = sgrEndsStyles(sequence);
    var copy: [sgr_ends_fuzz_sequence_bytes + 2]u8 = undefined;
    copy[0] = 'm';
    @memcpy(copy[1..][0..sequence.len], sequence);
    copy[1 + sequence.len] = ';';
    try std.testing.expectEqual(answer, sgrEndsStyles(copy[1..][0..sequence.len]));
    if (sgrParametersOfDigits(sequence)) |parameters| {
        try std.testing.expectEqual(sgrEndsStylesByRule(parameters), answer);
    }
}

/// The parameters of `sequence` when it is an SGR of only digits, semicolons, and colons.
fn sgrParametersOfDigits(sequence: []const u8) ?[]const u8 {
    if (sequence.len < 3 or sequence[0] != 0x1b or sequence[1] != '[' or sequence[sequence.len - 1] != 'm') return null;
    const parameters = sequence[2 .. sequence.len - 1];
    for (parameters) |byte| if (byte != ';' and byte != ':' and !std.ascii.isDigit(byte)) return null;
    return parameters;
}

/// One parameter as `sgrEndsStylesByRule` reads it: its value, or for a
/// parameter with a colon what tmux 3.6 does with it.
const RuleParameter = union(enum) {
    value: u32,
    colon: shared_theme.ColonParameter,
};

/// The rule `sgrEndsStyles` states, for an SGR of digits, semicolons, and
/// colons, written apart from it for its tests. A parameter with no colon is
/// read by value, an empty one as 0. A 0 ends styles; 22 to 25, 27 to 29, 39,
/// 49, and 59 leave the answer as it was; a 38, 48, or 58 with `5;N` or
/// `2;R;G;B` after it, none of them with a colon, starts a color and takes
/// those parameters, and one with fewer after it leaves the answer as it
/// was; any other value starts something. A parameter with a colon is never
/// a color's mode or operand: `4:0` leaves the answer as it was, and any
/// other starts something. `parameters` holds at most
/// `max_sgr_ends_fuzz_bytes + 1` parameters.
fn sgrEndsStylesByRule(parameters: []const u8) bool {
    var rule_parameters: [max_sgr_ends_fuzz_bytes + 1]RuleParameter = undefined;
    var count: usize = 0;
    var groups = std.mem.splitScalar(u8, parameters, ';');
    while (groups.next()) |group| : (count += 1) {
        if (std.mem.findScalar(u8, group, ':') != null) {
            rule_parameters[count] = .{ .colon = shared_theme.colonParameter(group) };
            continue;
        }
        var value: u32 = 0;
        for (group) |digit| value = @min(value * 10 + (digit - '0'), 1_000_000);
        rule_parameters[count] = .{ .value = value };
    }
    const all = rule_parameters[0..count];
    var ends = true;
    var index: usize = 0;
    while (index < count) : (index += 1) switch (all[index]) {
        .colon => |colon| if (colon != .underline_off) {
            ends = false;
        },
        .value => |value| switch (value) {
            0 => ends = true,
            22, 23, 24, 25, 27, 28, 29, 39, 49, 59 => {},
            38, 48, 58 => {
                const operands = ruleColorOperands(all[index + 1 ..]);
                if (operands > 0) {
                    ends = false;
                    index += operands;
                }
            },
            else => ends = false,
        },
    };
    return ends;
}

/// How many of `after`, the parameters after a 38, 48, or 58, are its
/// color's: 2 for `5;N` and 4 for `2;R;G;B` when none of them has a colon.
fn ruleColorOperands(after: []const RuleParameter) usize {
    if (after.len == 0 or after[0] != .value) return 0;
    const operands: usize = switch (after[0].value) {
        5 => 2,
        2 => 4,
        else => return 0,
    };
    if (after.len < operands) return 0;
    for (after[0..operands]) |parameter| if (parameter != .value) return 0;
    return operands;
}

test "sgrEndsStyles reads every short SGR of digits, semicolons, and colons by the rule it states" {
    const values = [_][]const u8{ "", "0", "00", "1", "2", "5", "22", "26", "29", "38", "39", "48", "58", "59", "65536", ":", "0:1", "1:0", "4:0", "4:1", "38:5:1" };
    var buf: [64]u8 = undefined;
    var count: usize = 1;
    while (count <= 4) : (count += 1) {
        var picks: [4]usize = @splat(0);
        while (true) {
            @memcpy(buf[0..2], "\x1b[");
            var len: usize = 2;
            for (picks[0..count], 0..) |pick, n| {
                if (n > 0) {
                    buf[len] = ';';
                    len += 1;
                }
                @memcpy(buf[len..][0..values[pick].len], values[pick]);
                len += values[pick].len;
            }
            buf[len] = 'm';
            const sequence = buf[0 .. len + 1];
            errdefer std.debug.print("sequence: \"{f}\"\n", .{@import("fuzz_seed").preview(sequence)});
            try std.testing.expectEqual(sgrEndsStylesByRule(sequence[2 .. sequence.len - 1]), sgrEndsStyles(sequence));

            var place: usize = 0;
            while (place < count) : (place += 1) {
                picks[place] += 1;
                if (picks[place] < values.len) break;
                picks[place] = 0;
            }
            if (place == count) break;
        }
    }
}

// A diff's reflow counts all its work, not only its pass for the characters
// no row holds, which runs at one column, and the full tool status wrap
// counts its work too, so a pending key does not wait for a large diff or a
// long row (R2.1).
test "a pending key stops a diff's reflow and a full tool status wrap, which draw the same rows with no key pending" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        pending: bool,
        polls: usize = 0,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return self.pending;
        }
    };
    // More diff lines, empty lines, and bytes of one status than the
    // checkpoint's work between two polls.
    var diff: std.ArrayList(u8) = .empty;
    defer diff.deinit(alloc);
    for (0..build_checkpoint.work_quota) |index| try diff.print(alloc, "  │ {d} + line {d} of the change\n", .{ index + 1, index });
    const empty_lines: [2 * build_checkpoint.work_quota]u8 = @splat('\n');
    var status: std.ArrayList(u8) = .empty;
    defer status.deinit(alloc);
    for (0..build_checkpoint.work_quota) |index| try status.print(alloc, "\x1b[1mword\x1b[0m {d} ", .{index});
    const Case = enum { diff, empty_lines, status };
    const Run = struct {
        fn run(case: Case, text: []const u8, cols: u16, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
            return switch (case) {
                .diff, .empty_lines => reflowDiffBlockInterruptible(std.testing.allocator, text, cols, checkpoint),
                .status => wrapFullToolStatusInterruptible(std.testing.allocator, text, cols, "  ", checkpoint),
            };
        }
    };
    for (std.enums.values(Case)) |case| for ([_]u16{ 1, 24, 80 }) |cols| {
        errdefer std.debug.print("case {t}, {d} columns\n", .{ case, cols });
        const text: []const u8 = switch (case) {
            .diff => diff.items,
            .empty_lines => &empty_lines,
            .status => status.items,
        };
        // A pending key stops it at its first poll.
        var pending = Probe{ .pending = true };
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, Probe.inputPending);
        // A run that does not stop frees its bytes before the check, so the
        // check reads no freed memory.
        const stopped: anyerror!void = if (Run.run(case, text, cols, &stopping)) |bytes| alloc.free(bytes) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        // With no key pending it polls and draws what it draws with no
        // checkpoint.
        var idle = Probe{ .pending = false };
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, Probe.inputPending);
        const polled = try Run.run(case, text, cols, &polling);
        defer alloc.free(polled);
        const unpolled = try Run.run(case, text, cols, null);
        defer alloc.free(unpolled);
        try std.testing.expectEqualStrings(unpolled, polled);
        try std.testing.expect(idle.polls > 0);
    };
}

// Ctrl+O draws a tool status, a table, and an answered question with a
// checkpoint, and a diff's reflow counts a line as it draws it, so a pending
// key does not wait for a long row, a large table, many answers, or one long
// diff line (R2.1).
/// Polls for input, and keeps the most display units read before a poll,
/// between two polls, or after the last.
const UnitReadProbe = struct {
    pending: bool,
    polls: usize = 0,
    last_reads: usize,
    widest_gap: usize = 0,

    fn init(pending: bool) UnitReadProbe {
        return .{ .pending = pending, .last_reads = display_width.unitReadsForTest() };
    }

    fn inputPending(context: *anyopaque) bool {
        const self: *UnitReadProbe = @ptrCast(@alignCast(context));
        self.polls += 1;
        self.noteReads();
        return self.pending;
    }

    fn noteReads(self: *UnitReadProbe) void {
        const reads = display_width.unitReadsForTest();
        self.widest_gap = @max(self.widest_gap, reads - self.last_reads);
        self.last_reads = reads;
    }
};

test "Ctrl+O's renders poll for input within a bounded number of reads, and draw the same rows with no key pending" {
    const alloc = std.testing.allocator;
    const quota = build_checkpoint.work_quota;
    const Probe = UnitReadProbe;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each input is many times the work the bound allows between two polls.
    const input_bytes = 16 * quota;
    var status: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (status.items.len < input_bytes) : (index += 1) try status.print(arena, "word{d} ", .{index});
    var diff: std.ArrayList(u8) = .empty;
    try diff.appendSlice(arena, "  │ 1 + ");
    index = 0;
    while (diff.items.len < input_bytes) : (index += 1) try diff.print(arena, "word{d} ", .{index});
    var rows: std.ArrayList(assistant_presentation.TableRow) = .empty;
    var table_bytes: usize = 0;
    index = 0;
    while (table_bytes < input_bytes) : (index += 1) {
        const cells = try arena.alloc([]u8, 2);
        cells[0] = try arena.print("row{d}", .{index});
        cells[1] = try arena.dupe(u8, "x");
        table_bytes += cells[0].len + cells[1].len;
        try rows.append(arena, .{ .cells = cells });
    }
    const alignments = try arena.alloc(assistant_presentation.TableColumnAlign, 2);
    @memset(alignments, .left);
    var answers: std.ArrayList(types.QuestionAnswer) = .empty;
    var answer_bytes: usize = 0;
    index = 0;
    while (answer_bytes < input_bytes) : (index += 1) {
        const answer: types.QuestionAnswer = .{
            .question = try arena.print("question {d}?", .{index}),
            .answer = try arena.print("answer {d}", .{index}),
        };
        answer_bytes += answer.question.len + answer.answer.len;
        try answers.append(arena, answer);
    }

    const Case = enum { status, diff, table, answers };
    const Inputs = struct {
        status: []const u8,
        diff: []const u8,
        table: assistant_presentation.TablePayload,
        answers: []const types.QuestionAnswer,

        /// The rows `case` draws. The caller owns them.
        fn run(self: @This(), case: Case, cols: u16, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
            const test_alloc = std.testing.allocator;
            if (case == .diff) return reflowDiffBlockInterruptible(test_alloc, self.diff, cols, checkpoint);
            const entry: TranscriptEntry = switch (case) {
                .status => .{ .raw_bytes = .{ .id = 1, .bytes = self.status, .class = .tool_status } },
                .table => .{ .assistant_table = .{ .id = 1, .table = self.table } },
                .answers => .{ .question_answers = .{ .id = 1, .answers = self.answers } },
                .diff => unreachable,
            };
            const block = try renderEntryToBlockForPresentationInterruptible(test_alloc, entry, cols, .{}, .full, checkpoint);
            defer block.deinit(test_alloc);
            return test_alloc.dupe(u8, block.bytes);
        }
    };
    const inputs: Inputs = .{
        .status = status.items,
        .diff = diff.items,
        .table = .{ .rows = rows.items, .alignments = alignments, .column_count = 2 },
        .answers = answers.items,
    };
    for (std.enums.values(Case)) |case| for ([_]u16{ 1, 24, 80 }) |cols| {
        errdefer std.debug.print("case {t}, {d} columns\n", .{ case, cols });
        // A pending key stops it at its first poll.
        var pending = Probe.init(true);
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, Probe.inputPending);
        const stopped: anyerror!void = if (inputs.run(case, cols, &stopping)) |bytes| alloc.free(bytes) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        // With no key pending it polls within a bounded number of reads,
        // whatever the input's size, and draws what it draws with no
        // checkpoint.
        var idle = Probe.init(false);
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, Probe.inputPending);
        const polled = try inputs.run(case, cols, &polling);
        defer alloc.free(polled);
        idle.noteReads();
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        const unpolled = try inputs.run(case, cols, null);
        defer alloc.free(unpolled);
        try std.testing.expectEqualStrings(unpolled, polled);
    };
}

const TestUrls = enum { with_urls, no_urls };

/// Words, with a bare URL among them for `.with_urls`, at least `bytes` long,
/// in `arena`.
fn testWords(arena: Allocator, bytes: usize, urls: TestUrls) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (text.items.len < bytes) : (index += 1) {
        if (urls == .with_urls and index % 16 == 15) {
            try text.print(arena, "https://example.com/page{d} ", .{index});
        } else {
            try text.print(arena, "word{d} ", .{index});
        }
    }
    return text.items;
}

// A notice draws with the checkpoint, also in the compact transcript's
// build, which passes one, so a pending key does not wait for a long notice
// (R2.1).
test "a notice polls for input within a bounded number of reads, and draws the same rows with no key pending" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const body = try testWords(arena, 16 * quota, .with_urls);
    const detail = try testWords(arena, 16 * quota, .with_urls);
    const entry: TranscriptEntry = .{ .semantic_notice = .{
        .id = 1,
        .topic = "Update",
        .tone = .warning,
        .body = body,
        .detail = detail,
        .visibility = .compact_and_full,
    } };
    for ([_]TranscriptPresentation{ .compact, .full }) |presentation| for ([_]u16{ 1, 24, 80 }) |cols| {
        errdefer std.debug.print("{t} presentation, {d} columns\n", .{ presentation, cols });
        // A pending key stops it at its first poll.
        var pending = UnitReadProbe.init(true);
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        const stopped: anyerror!void = if (renderEntryToBlockForPresentationInterruptible(alloc, entry, cols, .{}, presentation, &stopping)) |block| block.deinit(alloc) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        // With no key pending it polls within a bounded number of reads and
        // draws what it draws with no checkpoint.
        var idle = UnitReadProbe.init(false);
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        const polled = try renderEntryToBlockForPresentationInterruptible(alloc, entry, cols, .{}, presentation, &polling);
        defer polled.deinit(alloc);
        idle.noteReads();
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        const unpolled = try renderEntryToBlockForPresentation(alloc, entry, cols, .{}, presentation);
        defer unpolled.deinit(alloc);
        try std.testing.expectEqualStrings(unpolled.bytes, polled.bytes);
    };
}

// Ctrl+O counts a table row, a Markdown question, and a diff line it cannot
// fit as it reads them, so no huge cell, question, or linked line is read
// whole between two polls (R2.1).
test "Ctrl+O polls for input within a bounded number of reads inside one huge table cell, Markdown question, or diff line" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const words = try testWords(arena, 16 * quota, .with_urls);
    // A cell's wrap counts the zero-width characters before each character
    // it draws, and those at the end of a line, so a huge cell of only such
    // characters, which draws nothing, does not run between two polls.
    var zero_width: std.ArrayList(u8) = .empty;
    while (zero_width.items.len < 16 * quota) try zero_width.appendSlice(arena, "\u{200B}");
    // One huge cell in a narrow table, and in a wide one that only cards fit.
    const Shape = struct { column_count: usize, huge_cell: []u8 };
    // The wrap does not cut and check a line from its start again with no
    // count after it counts the zero-width characters before the line's
    // first character, and reads those after it the same way.
    const around_text = try std.mem.concat(arena, u8, &.{ zero_width.items, "a", zero_width.items });
    var tables: [4]assistant_presentation.TablePayload = undefined;
    const shapes = [_]Shape{
        .{ .column_count = 2, .huge_cell = words },
        .{ .column_count = 12, .huge_cell = words },
        .{ .column_count = 2, .huge_cell = zero_width.items },
        .{ .column_count = 2, .huge_cell = around_text },
    };
    for (&tables, shapes) |*table, shape| {
        const header = try arena.alloc([]u8, shape.column_count);
        const body_row = try arena.alloc([]u8, shape.column_count);
        for (header, body_row, 0..) |*label, *cell, col| {
            label.* = try arena.print("column{d}", .{col});
            cell.* = if (col == shape.column_count - 1) shape.huge_cell else try arena.dupe(u8, "x");
        }
        const rows = try arena.alloc(assistant_presentation.TableRow, 2);
        rows[0] = .{ .cells = header };
        rows[1] = .{ .cells = body_row };
        const alignments = try arena.alloc(assistant_presentation.TableColumnAlign, shape.column_count);
        @memset(alignments, .left);
        table.* = .{ .rows = rows, .alignments = alignments, .column_count = shape.column_count };
    }
    // A question of many lines, which the Markdown parser reads one at a
    // time. Its links would take a new id in each render, so it has none.
    const question = try std.mem.concat(arena, u8, &.{ "**Pick one**:\n", try testWords(arena, 16 * quota, .no_urls) });
    var spaces: usize = 0;
    for (question) |*byte| if (byte.* == ' ') {
        spaces += 1;
        if (spaces % 10 == 0) byte.* = '\n';
    };
    const answers = [_]types.QuestionAnswer{.{ .question = question, .answer = "yes" }};
    // A line with no diff prefix goes out as it came, its link and all.
    const diff_line = try std.mem.concat(arena, u8, &.{ link_rows.test_link_a, words, link_rows.link_close });

    const Case = enum { narrow_table, wide_table, zero_width_cell, zero_width_around_text, question, diff_line };
    for (std.enums.values(Case)) |case| for ([_]u16{ 1, 24, 80 }) |cols| {
        errdefer std.debug.print("case {t}, {d} columns\n", .{ case, cols });
        const Run = struct {
            fn run(entry: TranscriptEntry, run_cols: u16, checkpoint: ?*build_checkpoint.BuildCheckpoint) ![]u8 {
                const test_alloc = std.testing.allocator;
                if (entry == .raw_bytes) return reflowDiffBlockInterruptible(test_alloc, entry.raw_bytes.bytes, run_cols, checkpoint);
                const block = try renderEntryToBlockForPresentationInterruptible(test_alloc, entry, run_cols, .{}, .full, checkpoint);
                defer block.deinit(test_alloc);
                return test_alloc.dupe(u8, block.bytes);
            }
        };
        const entry: TranscriptEntry = switch (case) {
            .narrow_table => .{ .assistant_table = .{ .id = 1, .table = tables[0] } },
            .wide_table => .{ .assistant_table = .{ .id = 1, .table = tables[1] } },
            .zero_width_cell => .{ .assistant_table = .{ .id = 1, .table = tables[2] } },
            .zero_width_around_text => .{ .assistant_table = .{ .id = 1, .table = tables[3] } },
            .question => .{ .question_answers = .{ .id = 1, .answers = &answers } },
            .diff_line => .{ .raw_bytes = .{ .id = 1, .bytes = diff_line, .class = .diff_block } },
        };
        // A pending key stops it at its first poll.
        var pending = UnitReadProbe.init(true);
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        const stopped: anyerror!void = if (Run.run(entry, cols, &stopping)) |bytes| alloc.free(bytes) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        // With no key pending it polls within a bounded number of reads,
        // also inside the one huge part, and draws what it draws with no
        // checkpoint.
        var idle = UnitReadProbe.init(false);
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        const polled = try Run.run(entry, cols, &polling);
        defer alloc.free(polled);
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        const unpolled = try Run.run(entry, cols, null);
        defer alloc.free(unpolled);
        try std.testing.expectEqualStrings(unpolled, polled);
    };
}

// Each layout draws every column of a row, also the ones a short row holds
// no cell for, so a table row counts its columns and not only its cells'
// bytes, and a pending key does not wait for a table of many columns and few
// cells (R2.1).
test "a pending key stops a table of many columns whose rows hold no cells" {
    const alloc = std.testing.allocator;
    const quota = build_checkpoint.work_quota;
    const column_count = 16 * quota;
    var no_cells: [0][]u8 = .{};
    var all_rows = [_]assistant_presentation.TableRow{ .{ .cells = &no_cells }, .{ .cells = &no_cells }, .{ .cells = &no_cells } };
    const alignments = try alloc.alloc(assistant_presentation.TableColumnAlign, column_count);
    defer alloc.free(alignments);
    @memset(alignments, .left);
    // A table of only labels takes the layouts' path for no body rows.
    for ([_]usize{ 1, all_rows.len }) |row_count| {
        const table: assistant_presentation.TablePayload = .{ .rows = all_rows[0..row_count], .alignments = alignments, .column_count = column_count };
        const entry: TranscriptEntry = .{ .assistant_table = .{ .id = 1, .table = table } };
        for ([_]u16{ 1, 24, 80 }) |cols| {
            errdefer std.debug.print("{d} rows, {d} columns\n", .{ row_count, cols });
            var pending = UnitReadProbe.init(true);
            var stopping = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
            const stopped: anyerror!void = if (renderEntryToBlockForPresentationInterruptible(alloc, entry, cols, .{}, .full, &stopping)) |block| block.deinit(alloc) else |err| err;
            try std.testing.expectError(error.InputPending, stopped);
            try std.testing.expectEqual(@as(usize, 1), pending.polls);
            // Each layout counts a row's columns as it draws them, so it
            // does not draw them all between two polls.
            var idle = UnitReadProbe.init(false);
            var polling = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
            const polled = try renderEntryToBlockForPresentationInterruptible(alloc, entry, cols, .{}, .full, &polling);
            defer polled.deinit(alloc);
            idle.noteReads();
            errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
            try std.testing.expect(idle.widest_gap <= 4 * quota);
            const unpolled = try renderEntryToBlockForPresentation(alloc, entry, cols, .{}, .full);
            defer unpolled.deinit(alloc);
            try std.testing.expectEqualStrings(unpolled.bytes, polled.bytes);
        }
        // Empty columns draw no display unit, so the reads above cannot show
        // a layout that draws them all between two polls; its polls do. Each
        // layout polls at least once for each quota of columns in each row it
        // draws. A grid takes columns this many only on a screen this wide,
        // with every column empty and so zero cells wide.
        const widths = try alloc.alloc(usize, column_count);
        defer alloc.free(widths);
        @memset(widths, 0);
        const Layout = enum { boxed, borderless, cards, unboxed };
        for (std.enums.values(Layout)) |layout| {
            errdefer std.debug.print("{t} layout, {d} rows\n", .{ layout, row_count });
            var probe = PollCountProbe{};
            var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, PollCountProbe.inputPending);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(alloc);
            switch (layout) {
                .boxed => try renderBoxedGrid(alloc, table, widths, &out, &checkpoint, null),
                .borderless => try renderBorderlessGrid(alloc, table, widths, &out, &checkpoint, null),
                .cards => try renderCards(alloc, table, 80, &out, &checkpoint, null),
                .unboxed => try renderUnboxedTable(alloc, table, 1, &out, &checkpoint, null),
            }
            const drawn_rows = @max(row_count - 1, 1);
            errdefer std.debug.print("{d} polls\n", .{probe.polls});
            try std.testing.expect(probe.polls >= drawn_rows * column_count / quota);
        }
    }
}

/// One row in a link, `text_bytes` of text long. The caller owns it.
fn testLinkedRow(alloc: Allocator, text_bytes: usize) ![]u8 {
    const opener = link_rows.test_link_a;
    const row = try alloc.alloc(u8, opener.len + text_bytes + link_rows.link_close.len);
    @memcpy(row[0..opener.len], opener);
    @memset(row[opener.len..][0..text_bytes], 'a');
    @memcpy(row[opener.len + text_bytes ..], link_rows.link_close);
    return row;
}

// A table cell's line, a cut field, a notice's topic, and a tool row count
// as they read a linked row for its last cell, so a pending key does not
// wait for one long linked row (R2.1).
test "a table cell line, a cut field, a notice topic, and a tool row poll while they read a long linked row" {
    const alloc = std.testing.allocator;
    const text_bytes = 16 * build_checkpoint.work_quota;
    const row = try testLinkedRow(alloc, text_bytes);
    defer alloc.free(row);
    const Case = enum { body_cell_line, header_cell_line, cut_line, notice_topic, notice_text, tool_row };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var pending = UnitReadProbe.init(true);
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var held: ?[]const u8 = null;
        const drawn: anyerror!void = switch (case) {
            .body_cell_line, .header_cell_line => appendTableCellLine(alloc, &out, .{ .text = row, .width = text_bytes }, case == .header_cell_line, &checkpoint, null),
            .cut_line => appendCutLine(alloc, &out, row, text_bytes, &checkpoint, null),
            // The whole row is the notice's topic.
            .notice_topic => appendNoticeRow(&out, alloc, row, 0, row.len, 0, row.len, .{}, 0, .{}, .warning, &held, &checkpoint),
            // The whole row is the text
            // of a notice's body or detail.
            .notice_text => appendNoticeRow(&out, alloc, row, 0, 0, 0, row.len, .{}, 0, .{}, .warning, &held, &checkpoint),
            .tool_row => if (appendToolStatusRowText(alloc, &out, row, 0, .{ .end = row.len, .next = row.len }, &held, &checkpoint)) |_| {} else |err| err,
        };
        try std.testing.expectError(error.InputPending, drawn);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
    }
}

test "a linked row counts its copy after the scan for its last cell, before it copies" {
    const alloc = std.testing.allocator;
    const row = try testLinkedRow(alloc, 2 * build_checkpoint.work_quota);
    defer alloc.free(row);
    var scan_probe = PollCountProbe{};
    var scan_checkpoint = build_checkpoint.BuildCheckpoint.init(&scan_probe, PollCountProbe.inputPending);
    var scan: link_rows.RowCellsScan = .{ .text = row };
    while (scan.next()) |read| try build_checkpoint.consume(&scan_checkpoint, read);
    // A key that comes after the scan's polls stops the copy.
    const LateKey = struct {
        polls: usize = 0,
        quiet_polls: usize,

        fn inputPending(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.polls += 1;
            return self.polls > self.quiet_polls;
        }
    };
    var late = LateKey{ .quiet_polls = scan_probe.polls };
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&late, LateKey.inputPending);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var held: ?[]const u8 = null;
    try std.testing.expectError(error.InputPending, appendRowTextCounted(alloc, &out, row, &held, &checkpoint));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

/// Counts its polls, with no key pending.
const PollCountProbe = struct {
    polls: usize = 0,

    fn inputPending(context: *anyopaque) bool {
        const self: *PollCountProbe = @ptrCast(@alignCast(context));
        self.polls += 1;
        return false;
    }
};

// A cell's tab or line break counts as work where the table draws or wraps
// the cell, so one huge cell of them does not run between two polls (R2.1).
test "a table counts each tab and line break of one huge cell as it draws and wraps the cell" {
    const alloc = std.testing.allocator;
    const quota = build_checkpoint.work_quota;
    const cell_bytes = 16 * quota;
    for ([_]u8{ '\t', line_break }) |byte| {
        errdefer std.debug.print("cell of {d} bytes of 0x{x}\n", .{ cell_bytes, byte });
        const cell = try alloc.alloc(u8, cell_bytes);
        defer alloc.free(cell);
        @memset(cell, byte);
        var drawing = PollCountProbe{};
        var draw_checkpoint = build_checkpoint.BuildCheckpoint.init(&drawing, PollCountProbe.inputPending);
        var drawn: std.ArrayList(u8) = .empty;
        defer drawn.deinit(alloc);
        try appendDrawnCell(alloc, &drawn, cell, &draw_checkpoint);
        try std.testing.expect(drawing.polls >= cell_bytes / quota);
        var wrapping = PollCountProbe{};
        var wrap_checkpoint = build_checkpoint.BuildCheckpoint.init(&wrapping, PollCountProbe.inputPending);
        var lines: std.ArrayList(TableCellLine) = .empty;
        defer lines.deinit(alloc);
        try wrapTableCell(alloc, cell, 1, &lines, &wrap_checkpoint);
        try std.testing.expect(wrapping.polls >= cell_bytes / quota);
    }
}

/// A run of zero-width characters, which draws no cell, at least `bytes`
/// long, in `arena`.
fn testZeroWidthRun(arena: Allocator, bytes: usize) ![]u8 {
    var run: std.ArrayList(u8) = .empty;
    while (run.items.len < bytes) try run.appendSlice(arena, "\u{200B}");
    return run.items;
}

// A cell's wrap counts the zero-width runs before and after a character it
// draws in bounded steps, and does not cut and check the line from its start
// again with no count, so a pending key never waits on them (R2.1).
test "a table cell's wrap polls within a bounded number of reads inside zero-width runs around its text" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const run = try testZeroWidthRun(arena, 16 * quota);
    const cells = [_][]const u8{
        try std.mem.concat(arena, u8, &.{ run, "a", run }),
        try std.mem.concat(arena, u8, &.{ "a", run, "b" }),
    };
    for (cells, 0..) |cell, cell_index| for ([_]usize{ 1, 7 }) |width| {
        errdefer std.debug.print("cell {d}, width {d}\n", .{ cell_index, width });
        var polled: std.ArrayList(TableCellLine) = .empty;
        defer polled.deinit(alloc);
        var idle = UnitReadProbe.init(false);
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        try wrapTableCell(alloc, cell, width, &polled, &checkpoint);
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        var unpolled: std.ArrayList(TableCellLine) = .empty;
        defer unpolled.deinit(alloc);
        try wrapTableCell(alloc, cell, width, &unpolled, null);
        try std.testing.expectEqual(unpolled.items.len, polled.items.len);
        for (unpolled.items, polled.items) |want, got| {
            try std.testing.expectEqualStrings(want.text, got.text);
            try std.testing.expectEqual(want.width, got.width);
        }
    };
}

// On a screen of one or two columns, a field's cut counts the zero-width
// characters of a label, or of a value after an empty label, and the field
// counts its copy of the value, so a pending key does not wait for them
// (R2.1).
test "a table on a screen of one or two columns polls within a bounded number of reads inside a zero-width label or value" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const run = try testZeroWidthRun(arena, 16 * quota);
    const alignments = try arena.alloc(assistant_presentation.TableColumnAlign, 1);
    @memset(alignments, .left);
    const label_only = try arena.alloc(assistant_presentation.TableRow, 1);
    label_only[0] = .{ .cells = try arena.dupe([]u8, &.{run}) };
    const empty_label = try arena.alloc(assistant_presentation.TableRow, 2);
    empty_label[0] = .{ .cells = try arena.dupe([]u8, &.{try arena.dupe(u8, "")}) };
    empty_label[1] = .{ .cells = try arena.dupe([]u8, &.{run}) };
    const Case = enum { label_only, empty_label };
    for (std.enums.values(Case)) |case| for ([_]u16{ 1, 2 }) |cols| {
        errdefer std.debug.print("case {t}, {d} columns\n", .{ case, cols });
        const rows = switch (case) {
            .label_only => label_only,
            .empty_label => empty_label,
        };
        const table: assistant_presentation.TablePayload = .{ .rows = rows, .alignments = alignments, .column_count = 1 };
        var pending = UnitReadProbe.init(true);
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        const stopped: anyerror!void = if (renderTableForTranscriptInterruptible(alloc, table, cols, &stopping)) |bytes| alloc.free(bytes) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        var idle = UnitReadProbe.init(false);
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        const polled = try renderTableForTranscriptInterruptible(alloc, table, cols, &polling);
        defer alloc.free(polled);
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        const unpolled = try renderTableForTranscript(alloc, table, cols);
        defer alloc.free(unpolled);
        try std.testing.expectEqualStrings(unpolled, polled);
    };
}

// A notice row that takes a link back, and a table cell's line that does,
// count the zero-width characters before the row's first cell (R2.1).
test "a notice row and a table cell's line that take a link back poll within a bounded number of reads before their first cell" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const row = try std.mem.concat(arena, u8, &.{ try testZeroWidthRun(arena, 16 * quota), "a" });
    const Case = enum { notice_row, table_cell_line };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var idle = UnitReadProbe.init(false);
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        switch (case) {
            .notice_row => {
                // The row above left the link open; the whole row is text.
                var held: ?[]const u8 = link_rows.test_link_a;
                try appendNoticeRow(&out, alloc, row, 0, 0, 0, row.len, .{}, 0, .{}, .warning, &held, &checkpoint);
            },
            .table_cell_line => try appendTableCellLine(alloc, &out, .{ .text = row, .width = 1, .hyperlink = link_rows.test_link_a }, false, &checkpoint, null),
        }
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
    }
}

/// Polls with no key pending, and keeps the most bytes `out` grew by before
/// a poll, between two polls, or after the last.
const OutputGrowthProbe = struct {
    out: *const std.ArrayList(u8),
    last_len: usize = 0,
    widest_growth: usize = 0,

    fn inputPending(context: *anyopaque) bool {
        const self: *OutputGrowthProbe = @ptrCast(@alignCast(context));
        self.noteGrowth();
        return false;
    }

    fn noteGrowth(self: *OutputGrowthProbe) void {
        const len = self.out.items.len;
        self.widest_growth = @max(self.widest_growth, len - self.last_len);
        self.last_len = len;
    }
};

// A boxed grid counts each border it writes, and a borderless grid its rule
// and its body, so a pending key does not wait for a wide border or rule or
// a long body (R2.1).
test "a grid polls for input while it writes a border, a rule, or its body" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const wide = 16 * quota;
    // One wide column, and many empty ones.
    const one_wide = try arena.dupe(usize, &.{wide});
    const many_empty = try arena.alloc(usize, wide);
    @memset(many_empty, 0);
    // A borderless grid of one wide column draws its body rows apart from
    // its output, then copies them in.
    const long_cell = try arena.alloc(u8, wide);
    @memset(long_cell, 'a');
    const rows = try arena.alloc(assistant_presentation.TableRow, 3);
    rows[0] = .{ .cells = try arena.dupe([]u8, &.{try arena.dupe(u8, "")}) };
    rows[1] = .{ .cells = try arena.dupe([]u8, &.{long_cell}) };
    rows[2] = .{ .cells = try arena.dupe([]u8, &.{long_cell}) };
    const alignments = try arena.dupe(assistant_presentation.TableColumnAlign, &.{.left});
    const table: assistant_presentation.TablePayload = .{ .rows = rows, .alignments = alignments, .column_count = 1 };
    const Case = enum { wide_border, empty_columns_border, wide_borderless_grid, empty_columns_rule };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var probe = OutputGrowthProbe{ .out = &out };
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, OutputGrowthProbe.inputPending);
        switch (case) {
            .wide_border => try appendTableBorder(alloc, &out, "├", "┼", "┤", one_wide, &checkpoint, null),
            .empty_columns_border => try appendTableBorder(alloc, &out, "├", "┼", "┤", many_empty, &checkpoint, null),
            .wide_borderless_grid => try renderBorderlessGrid(alloc, table, one_wide, &out, &checkpoint, null),
            .empty_columns_rule => try appendBorderlessRule(alloc, &out, many_empty, &checkpoint, null),
        }
        probe.noteGrowth();
        errdefer std.debug.print("widest growth {d} bytes of {d}\n", .{ probe.widest_growth, out.items.len });
        try std.testing.expect(probe.widest_growth <= 2 * quota);
    }
}

// A code row counts as it cuts its line and looks for its first character,
// so a run of zero-width characters does not run between two polls (R2.1).
test "a code row polls within a bounded number of reads inside zero-width runs around its text" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const run = try testZeroWidthRun(arena, 16 * quota);
    const line = try std.mem.concat(arena, u8, &.{ run, "a", run });
    const Case = enum { panel, unboxed };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        const Rows = struct {
            fn draw(row_case: Case, code: []const u8, out: *std.ArrayList(u8), checkpoint: ?*build_checkpoint.BuildCheckpoint) !void {
                const test_alloc = std.testing.allocator;
                switch (row_case) {
                    .panel => try appendCodePanelLine(test_alloc, out, code, 6, checkpoint),
                    .unboxed => try renderUnboxedCode(test_alloc, code, 1, out, checkpoint),
                }
            }
        };
        var polled: std.ArrayList(u8) = .empty;
        defer polled.deinit(alloc);
        var idle = UnitReadProbe.init(false);
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        try Rows.draw(case, line, &polled, &checkpoint);
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        var unpolled: std.ArrayList(u8) = .empty;
        defer unpolled.deinit(alloc);
        try Rows.draw(case, line, &unpolled, null);
        try std.testing.expectEqualStrings(unpolled.items, polled.items);
    }
}

// A diff line's last row counts as it is read again for a link opener after
// its last cell (R2.1).
test "a diff line's last row polls within a bounded number of reads while it looks for an opener after its last cell" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota = build_checkpoint.work_quota;
    const line = try std.mem.concat(arena, u8, &.{ "  │ 1 + a", try testZeroWidthRun(arena, 16 * quota), link_rows.test_link_a });
    for ([_]u16{ 24, 80 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        var pending = UnitReadProbe.init(true);
        var stopping = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        const stopped: anyerror!void = if (reflowDiffBlockInterruptible(alloc, line, cols, &stopping)) |bytes| alloc.free(bytes) else |err| err;
        try std.testing.expectError(error.InputPending, stopped);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        var idle = UnitReadProbe.init(false);
        var polling = build_checkpoint.BuildCheckpoint.init(&idle, UnitReadProbe.inputPending);
        const polled = try reflowDiffBlockInterruptible(alloc, line, cols, &polling);
        defer alloc.free(polled);
        idle.noteReads();
        errdefer std.debug.print("widest gap {d} reads\n", .{idle.widest_gap});
        try std.testing.expect(idle.widest_gap <= 4 * quota);
        const unpolled = try reflowDiffBlockInterruptible(alloc, line, cols, null);
        defer alloc.free(unpolled);
        try std.testing.expectEqualStrings(unpolled, polled);
        // The opener after the last cell stays out.
        try std.testing.expect(std.mem.find(u8, polled, link_rows.test_link_a) == null);
    }
}

// A table header line with no link counts as it copies its text, a tool row
// that stands for a character it has no room for counts as it copies the
// bytes before it, and the check whether a tool row draws a cell counts as it
// reads the row (R2.1).
test "a table header line, a tool row's left-out character, and a tool row's draw check poll on a long row" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const row = try testZeroWidthRun(arena, 16 * build_checkpoint.work_quota);
    const Case = enum { header_cell_line, left_out_character, tool_row_draws };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {t}\n", .{case});
        var pending = UnitReadProbe.init(true);
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&pending, UnitReadProbe.inputPending);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var held: ?[]const u8 = null;
        const drawn: anyerror!void = switch (case) {
            .header_cell_line => appendTableCellLine(alloc, &out, .{ .text = row, .width = 0 }, true, &checkpoint, null),
            .left_out_character => if (appendToolStatusRowText(alloc, &out, row, 0, .{ .end = row.len, .next = row.len, .omitted_rune = true }, &held, &checkpoint)) |_| {} else |err| err,
            .tool_row_draws => if (toolStatusRowDraws(row, 0, .{ .end = row.len, .next = row.len }, &checkpoint)) |_| {} else |err| err,
        };
        try std.testing.expectError(error.InputPending, drawn);
        try std.testing.expectEqual(@as(usize, 1), pending.polls);
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
}

test "tail block preview continuation survives partial open code line" {
    const alloc = std.testing.allocator;
    var state = TailBlockPreviewState{};
    defer state.deinit(alloc);

    const saved_entry = TranscriptEntry{ .assistant_code_block = .{
        .id = std.math.maxInt(u32),
        .created_at_ms = 0,
        .block = .{
            .language = @constCast("python"),
            .code = @constCast("L001 code line\nL002 co\n"),
            .last_line_has_lf = false,
        },
    } };
    const slot = try state.ensureSlot(alloc, 0, .assistant_code_block);
    try state.replacePreview(alloc, slot, saved_entry);
    slot.paused = true;

    const continued = [_]TranscriptEntry{.{ .assistant_code_block = .{
        .id = std.math.maxInt(u32),
        .created_at_ms = 0,
        .block = .{
            .language = @constCast("python"),
            .code = @constCast("L001 code line\nL002 code line\nL003 code line\n"),
        },
    } }};
    state.syncWithTail(alloc, &continued);
    const after_continue = state.slotAt(0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(after_continue.paused);
    try std.testing.expect(after_continue.preview_entry != null);

    const unrelated = [_]TranscriptEntry{.{ .assistant_code_block = .{
        .id = std.math.maxInt(u32),
        .created_at_ms = 0,
        .block = .{
            .language = @constCast("python"),
            .code = @constCast("OTHER_BLOCK = 1\n"),
        },
    } }};
    state.syncWithTail(alloc, &unrelated);
    const after_unrelated = state.slotAt(0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!after_unrelated.paused);
    try std.testing.expect(after_unrelated.preview_entry == null);
}

test "tail block preview continuation rejects blank-only wildcard previews" {
    const payload = struct {
        fn make(code: []const u8) assistant_presentation.CodeBlockPayload {
            return makeLang("python", code);
        }
        fn makeOpen(code: []const u8) assistant_presentation.CodeBlockPayload {
            return .{ .language = @constCast("python"), .code = @constCast(code), .last_line_has_lf = false };
        }
        fn makeLang(lang: []const u8, code: []const u8) assistant_presentation.CodeBlockPayload {
            return .{ .language = @constCast(lang), .code = @constCast(code) };
        }
    };

    // An empty code block arrives right after an opening fence line and must
    // still match same-language continuations (including staged tail lines on
    // cancel), without matching a different language.
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make(""), payload.make("")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make(""), payload.make("OTHER = 1\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make(""), payload.makeLang("rust", "fn main() {}\n")));

    // Closed lines keep their trailing newline and reject unrelated blocks.
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n"), payload.make("")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n"), payload.make("OTHER = 1\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n"), payload.make("\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n"), payload.make("\nOTHER = 1\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n"), payload.makeLang("rust", "\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("a\n"), payload.make("alpha\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("a\n"), payload.make("beta\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make("a\n"), payload.make("a\nb\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n\n"), payload.make("\nOTHER = 1\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make("\n\n"), payload.make("\n\nOTHER = 1\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.make(" \n"), payload.make(" x\n")));

    // Open partial lines trim their synthetic trailing newline before matching.
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("\n"), payload.make("foo = 1\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("\n"), payload.make("\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("\n"), payload.makeLang("rust", "fn main() {}\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("a\n"), payload.make("alpha\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("a\n"), payload.make("beta\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.make("x"), payload.make("xy")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("\n\n"), payload.make("\nOTHER = 1\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen("\n\n"), payload.make("OTHER = 1\n")));
    try std.testing.expect(TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen(" \n"), payload.make(" x\n")));
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(payload.makeOpen(" \n"), payload.make("OTHER = 1\n")));
}

test "borrowedPreviewPrefix marks trimmed open code block prefix as closed" {
    const saved = TranscriptEntry{ .assistant_code_block = .{
        .id = 1,
        .created_at_ms = 0,
        .block = .{
            .language = @constCast("python"),
            .code = @constCast("\nline2\n"),
            .last_line_has_lf = false,
        },
    } };
    const trimmed = borrowedPreviewPrefix(saved, 1).assistant_code_block.block;
    try std.testing.expectEqualStrings("python", trimmed.language);
    try std.testing.expectEqualStrings("\n", trimmed.code);
    try std.testing.expect(trimmed.last_line_has_lf);
    try std.testing.expect(!TailBlockPreviewState.isCodeBlockContinuation(trimmed, .{
        .language = @constCast("python"),
        .code = @constCast("OTHER = 1\n"),
    }));

    const full = borrowedPreviewPrefix(saved, 2).assistant_code_block.block;
    try std.testing.expectEqualStrings("\nline2\n", full.code);
    try std.testing.expect(!full.last_line_has_lf);
}

test "tail block preview keeps paused indented code fence across leading-indent split" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const unexpected_code = struct {
        fn deliver(_: *anyopaque, _: assistant_presentation.CodeBlockPayload, _: *std.ArrayList(u8)) anyerror!void {
            return error.TestUnexpectedResult;
        }
    };
    var ctx: u8 = 0;
    const completion = assistant_presentation.CodeBlockCompletion{
        .ctx = &ctx,
        .deliver = unexpected_code.deliver,
    };
    const completions = assistant_presentation.MarkdownCompletions{ .code = &completion };

    try processor.pushWithCompletions(alloc, "  ```python\n", &out, completions);
    try processor.pushWithCompletions(alloc, "  ", &out, completions);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    var tail_after_indent: std.ArrayList(assistant_presentation.Event) = .empty;
    defer assistant_presentation.deinitEvents(alloc, &tail_after_indent);
    _ = try processor.renderProvisionalWithPolicy(alloc, &tail_after_indent, .live);
    try std.testing.expectEqual(@as(usize, 1), tail_after_indent.items.len);
    const indent_block = switch (tail_after_indent.items[0]) {
        .code_block => |cb| cb,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("", indent_block.code);
    try std.testing.expect(indent_block.last_line_has_lf);

    var state = TailBlockPreviewState{};
    defer state.deinit(alloc);
    const slot = try state.ensureSlot(alloc, 0, .assistant_code_block);
    try state.replacePreview(alloc, slot, .{ .assistant_code_block = .{
        .id = std.math.maxInt(u32),
        .created_at_ms = 0,
        .block = indent_block,
    } });
    slot.paused = true;

    try processor.pushWithCompletions(alloc, "foo = 1\n  bar = 2\n", &out, completions);
    var tail_after_body: std.ArrayList(assistant_presentation.Event) = .empty;
    defer assistant_presentation.deinitEvents(alloc, &tail_after_body);
    _ = try processor.renderProvisionalWithPolicy(alloc, &tail_after_body, .live);
    try std.testing.expectEqual(@as(usize, 1), tail_after_body.items.len);
    const body_block = switch (tail_after_body.items[0]) {
        .code_block => |cb| cb,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("foo = 1\nbar = 2\n", body_block.code);
    try std.testing.expect(body_block.last_line_has_lf);

    const continued = [_]TranscriptEntry{.{ .assistant_code_block = .{
        .id = std.math.maxInt(u32),
        .created_at_ms = 0,
        .block = body_block,
    } }};
    state.syncWithTail(alloc, &continued);
    const kept = state.slotAt(0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(kept.paused);
    try std.testing.expect(kept.preview_entry != null);
}

test "restart notice: 3+ trailing newlines and whitespace-only trailing lines leave one blank row before notice" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        partial: []const u8,
    }{
        .{ .name = "3 trailing newlines", .partial = "P040 line text\n\n\n" },
        .{ .name = "4 trailing newlines", .partial = "P040 line text\n\n\n\n" },
        .{ .name = "whitespace-only line with newline", .partial = "P040 line text\n   \n" },
        .{ .name = "trailing space without newline", .partial = "P040 line text\n " },
        .{ .name = "multiple whitespace-only lines", .partial = "P040 line text\n  \n\t \n" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed N2 block spacing case: {s}\n", .{case.name});
        var seg0: AssistantTurnSegments = .{};
        defer seg0.deinit(alloc);
        try seg0.text.appendSlice(alloc, case.partial);

        var seg_notice: AssistantTurnSegments = .{};
        defer seg_notice.deinit(alloc);
        try seg_notice.text.appendSlice(alloc, "↻ Restarted the answer");

        var seg1: AssistantTurnSegments = .{};
        defer seg1.deinit(alloc);
        try seg1.text.appendSlice(alloc, "Replacement.");

        const entries = [_]TranscriptEntry{
            .{ .assistant_turn = .{ .id = 1, .segments = seg0 } },
            .{ .assistant_turn = .{ .id = 2, .segments = seg_notice } },
            .{ .assistant_turn = .{ .id = 3, .segments = seg1 } },
        };
        const rendered = try renderEntriesToBytes(alloc, &entries, 80, .{});
        defer alloc.free(rendered);

        try std.testing.expectEqualStrings(
            "  P040 line text\n\n  ↻ Restarted the answer\n\n  Replacement.",
            rendered,
        );
    }
}

test "restart notice: whitespace-only tail after closed code block or table leaves one blank row" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "   \n", "   ", "\n  \n" }) |ws_tail| {
        // Closed fenced code block followed by a whitespace-only assistant_turn.
        {
            var ws_seg: AssistantTurnSegments = .{};
            defer ws_seg.deinit(alloc);
            try ws_seg.text.appendSlice(alloc, ws_tail);

            var notice_seg: AssistantTurnSegments = .{};
            defer notice_seg.deinit(alloc);
            try notice_seg.text.appendSlice(alloc, "↻ Restarted the answer");

            var reply_seg: AssistantTurnSegments = .{};
            defer reply_seg.deinit(alloc);
            try reply_seg.text.appendSlice(alloc, "Replacement.");

            const entries = [_]TranscriptEntry{
                .{ .assistant_code_block = .{ .id = 1, .block = .{
                    .language = @constCast("python"),
                    .code = @constCast("print('closed block')\n"),
                } } },
                .{ .assistant_turn = .{ .id = 2, .segments = ws_seg } },
                .{ .assistant_turn = .{ .id = 3, .sealed = true, .segments = notice_seg } },
                .{ .assistant_turn = .{ .id = 4, .segments = reply_seg } },
            };
            const rendered = try renderEntriesToBytes(alloc, &entries, 80, .{});
            defer alloc.free(rendered);
            try std.testing.expect(std.mem.find(u8, rendered, "\n\n\n  ↻ Restarted the answer") == null);
            try std.testing.expect(std.mem.find(u8, rendered, "\n\n  ↻ Restarted the answer\n\n  Replacement.") != null);
            // Border line immediately precedes the single blank row and notice (no phantom blank rows).
            const notice_idx = std.mem.find(u8, rendered, "  ↻ Restarted the answer").?;
            const before_notice = rendered[0..notice_idx];
            try std.testing.expect(std.mem.endsWith(u8, before_notice, "\n\n"));
            try std.testing.expect(!std.mem.endsWith(u8, before_notice, "\n\n\n"));
            const prev_line_end = before_notice.len - 2;
            const prev_line_start = if (std.mem.findScalarLast(u8, before_notice[0..prev_line_end], '\n')) |nl| nl + 1 else 0;
            try std.testing.expect(std.mem.find(u8, before_notice[prev_line_start..prev_line_end], "─") != null);
        }

        // Closed markdown table followed by a whitespace-only assistant_turn.
        {
            var ws_seg: AssistantTurnSegments = .{};
            defer ws_seg.deinit(alloc);
            try ws_seg.text.appendSlice(alloc, ws_tail);

            var notice_seg: AssistantTurnSegments = .{};
            defer notice_seg.deinit(alloc);
            try notice_seg.text.appendSlice(alloc, "↻ Restarted the answer");

            var reply_seg: AssistantTurnSegments = .{};
            defer reply_seg.deinit(alloc);
            try reply_seg.text.appendSlice(alloc, "Replacement.");

            var row0 = [_][]u8{ @constCast("ColA"), @constCast("ColB") };
            var row1 = [_][]u8{ @constCast("v1"), @constCast("v2") };
            var rows = [_]assistant_presentation.TableRow{
                .{ .cells = &row0 },
                .{ .cells = &row1 },
            };
            var aligns = [_]assistant_presentation.TableColumnAlign{ .left, .left };
            const entries = [_]TranscriptEntry{
                .{ .assistant_table = .{ .id = 1, .table = .{
                    .alignments = &aligns,
                    .rows = &rows,
                    .column_count = 2,
                } } },
                .{ .assistant_turn = .{ .id = 2, .segments = ws_seg } },
                .{ .assistant_turn = .{ .id = 3, .sealed = true, .segments = notice_seg } },
                .{ .assistant_turn = .{ .id = 4, .segments = reply_seg } },
            };
            const rendered = try renderEntriesToBytes(alloc, &entries, 80, .{});
            defer alloc.free(rendered);
            try std.testing.expect(std.mem.find(u8, rendered, "\n\n\n  ↻ Restarted the answer") == null);
            try std.testing.expect(std.mem.find(u8, rendered, "\n\n  ↻ Restarted the answer\n\n  Replacement.") != null);
        }
    }
}

test "bounded markdown table bounds br padding in transcript renderer" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    try src.appendSlice(alloc, "| a | b |\n|---|---|\n| ");
    try src.appendNTimes(alloc, '1', 16_000);
    try src.appendSlice(alloc, " | ");
    for (0..4_000) |_| try src.appendSlice(alloc, "<br>");
    try src.appendSlice(alloc, " |\n");
    var table = try assistant_presentation.parseTablePayload(alloc, src.items);
    defer table.deinit(alloc);
    const limit = 10 * src.items.len + 64 * 1024;
    for ([_]u16{ 80, 10_000 }) |cols| {
        const out = try renderTableForTranscript(alloc, table, cols);
        defer alloc.free(out);
        try std.testing.expect(out.len <= limit);
    }
}

test "bounded markdown table bounds renderCards repeated header" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    try src.appendSlice(alloc, "| ");
    try src.appendNTimes(alloc, 'H', 16_000);
    try src.appendSlice(alloc, " | B | C |\n|---|---|---|\n");
    for (0..100) |_| try src.appendSlice(alloc, "| x | y | z |\n");
    var table = try assistant_presentation.parseTablePayload(alloc, src.items);
    defer table.deinit(alloc);
    const out = try renderTableForTranscript(alloc, table, 10);
    defer alloc.free(out);
    try std.testing.expect(out.len <= 10 * src.items.len + 64 * 1024);
}

test "bounded markdown table bounds boxed huge-width border padding" {
    const alloc = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(alloc);
    try src.appendSlice(alloc, "| ");
    try src.appendNTimes(alloc, 'W', 9_900);
    try src.appendSlice(alloc, " | b |\n|---|---|\n");
    for (0..100) |_| try src.appendSlice(alloc, "| 1 | 2 |\n");
    var table = try assistant_presentation.parseTablePayload(alloc, src.items);
    defer table.deinit(alloc);
    const out = try renderTableForTranscript(alloc, table, 10_000);
    defer alloc.free(out);
    try std.testing.expect(out.len <= 10 * src.items.len + 64 * 1024);
}

test "bounded markdown table bounds unboxed cols=2 and OSC 8 replay and synthetic payloads" {
    const alloc = std.testing.allocator;
    // renderUnboxedTable (cols=2) with 16 KB header and 4000 rows (8002 cells <= 8192).
    {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(alloc);
        try src.appendSlice(alloc, "| ");
        try src.appendNTimes(alloc, 'U', 16_000);
        try src.appendSlice(alloc, " | b |\n|---|---|\n");
        for (0..4_000) |_| try src.appendSlice(alloc, "| 1 |\n");
        var table = try assistant_presentation.parseTablePayload(alloc, src.items);
        defer table.deinit(alloc);
        const out = try renderTableForTranscript(alloc, table, 2);
        defer alloc.free(out);
        try std.testing.expect(out.len <= 10 * src.items.len + 64 * 1024);
    }

    // OSC 8 replay on wrapped cells (2000B URL over 1000 words).
    {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(alloc);
        try src.appendSlice(alloc, "| L |\n|---|\n| [");
        for (0..1_000) |_| try src.appendSlice(alloc, "a ");
        try src.appendSlice(alloc, "](https://example.com/");
        try src.appendNTimes(alloc, 'p', 1_980);
        try src.appendSlice(alloc, ") |\n");
        var table = try assistant_presentation.parseTablePayload(alloc, src.items);
        defer table.deinit(alloc);
        const out = try renderTableForTranscript(alloc, table, 12);
        defer alloc.free(out);
        try std.testing.expect(out.len <= 10 * src.items.len + 64 * 1024);
    }

    // Synthetic payload (source_bytes == 0) with ANSI/controls exceeding column cap.
    {
        const wide_cols = 65;
        const hdr = try alloc.alloc([]u8, wide_cols);
        defer alloc.free(hdr);
        for (hdr) |*c| c.* = @constCast("h");
        hdr[0] = @constCast("\x1b[31mred\x1b[0m\n\x1b]8;;https://example.com\x1b\\lnk\x1b]8;;\x1b\\\x07");
        var rows = [_]assistant_presentation.TableRow{.{ .cells = hdr }};
        const aligns = try alloc.alloc(assistant_presentation.TableColumnAlign, wide_cols);
        defer alloc.free(aligns);
        @memset(aligns, .left);
        const out = try renderTableForTranscript(alloc, .{ .rows = &rows, .alignments = aligns, .column_count = wide_cols }, 80);
        defer alloc.free(out);
        try std.testing.expect(std.mem.findScalar(u8, out, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, out, 0x07) == null);
        try std.testing.expect(std.mem.find(u8, out, "red<br>lnk") != null);
    }

    // Synthetic payload with fewer alignments than column_count and extra row cells.
    {
        var sh = [_][]u8{ @constCast("A"), @constCast("B") };
        var sb = [_][]u8{ @constCast("1"), @constCast("2"), @constCast("3"), @constCast("4") };
        var srows = [_]assistant_presentation.TableRow{ .{ .cells = &sh }, .{ .cells = &sb } };
        var short_align = [_]assistant_presentation.TableColumnAlign{.right};
        const out = try renderTableForTranscript(alloc, .{ .rows = &srows, .alignments = &short_align, .column_count = 2 }, 80);
        defer alloc.free(out);
        try std.testing.expect(std.mem.find(u8, out, "1") != null);
    }
}

const max_markdown_table_fuzz_bytes = ansi.max_pipe_buffer_bytes;

test "markdown tables render within byte bounds across both renderers on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzMarkdownTable, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "| a | b |\n|---|---|\n| 1 | 2 |\n",
            "| a | b | c |\n|-|\n| 1 | 2 | 3 |\n",
            "| a |\n|---|---|\n| 1 |\n",
            "| a | b |\n|-||\n| 1 | 2 |\n",
            "| a\\|b | c |\n|---|---|\n| x | y | z |\n",
            "a | b\n--- | :---:\n1 | 2\n",
            "| H |\n|-|\n| [link](https://example.com) |\n",
            "| H |\n|-|\n| a<br>b<br>c |\n",
            "| \x1b[31mred\x1b[0m |\n|-|\n| \x07val |\n",
            "|\n|-\n|\n",
            "| | |\n| - | - |\n| |\n",
        }) ++ @import("fuzz_corpus").markdown_table.*),
    });
}

test "every saved input of the markdown_table fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").markdown_table, max_markdown_table_fuzz_bytes);
}

fn fuzzMarkdownTable(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input: [max_markdown_table_fuzz_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    const limit = 10 * bytes.len + 64 * 1024;
    errdefer std.debug.print("bytes ({d}): \"{f}\"\n", .{ bytes.len, @import("fuzz_seed").preview(bytes) });

    var table = try assistant_presentation.parseTablePayload(alloc, bytes);
    defer table.deinit(alloc);

    var payload_out: std.ArrayList(u8) = .empty;
    defer payload_out.deinit(alloc);
    try assistant_presentation.renderTablePayload(alloc, table, &payload_out);
    try std.testing.expect(payload_out.items.len <= limit);

    for ([_]u16{ 1, 2, 7, 80, 10_000 }) |cols| {
        const out = try renderTableForTranscript(alloc, table, cols);
        defer alloc.free(out);
        try std.testing.expect(out.len <= limit);
    }
}
