const std = @import("std");
const experiment_build = @import("../../core/config/experiment_build.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const auth_runtime = @import("../../core/auth/auth_runtime.zig");
const credentials = @import("../../core/auth/credentials.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const types = @import("../../core/shared/types.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const visual_layout = @import("../input/visual_layout.zig");
const ui_render = @import("../render.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");

const Allocator = std.mem.Allocator;
const InputRuntime = core_input_runtime.Runtime;
const RenderContext = render_input.RenderContext;

const max_status_line_len: usize = 512;
pub const max_top_row_len = row_text.max_top_row_len;
pub const max_model_picker_rows: u16 = list_window.default_max_picker_rows;
pub const composeDividerRow = row_text.composeDividerRow;
pub const appendClipped = row_text.appendClipped;
pub const appendAbsoluteColumn = row_text.appendAbsoluteColumn;

pub const PickerKind = enum { model_stage, copy_stage, provider_stage, models, effort, file, slash, skills, help, settings, sessions, fork, agents, mcp, monitors, usage, auth };
const CappedInputRows = struct {
    row_limit: usize,
    total_lines: u16,
    input_extra: u16,
};

const RawInputGeometry = struct {
    summary: visual_layout.Summary,
    window: visual_layout.VisibleWindow,
    total_lines: u16,
    input_extra: u16,
    slash_completion_count: usize,
    show_slash_query: bool,
    picker_start_col: u16,
};

const ComposedInputRows = struct {
    rows: std.ArrayList(std.ArrayList(u8)) = .empty,

    pub fn deinit(self: *ComposedInputRows, alloc: Allocator) void {
        for (self.rows.items) |*row| row.deinit(alloc);
        self.rows.deinit(alloc);
    }
};

pub fn composeSteeringMessageRows(
    alloc: Allocator,
    message: []const u8,
    width: u16,
    row_limit: u16,
    waits_for_boundary: bool,
) !ComposedInputRows {
    var composed: ComposedInputRows = .{};
    errdefer composed.deinit(alloc);
    const layout = render_input.steering_message_layout(message, width, waits_for_boundary, row_limit);
    for (0..layout.row_count) |index| {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(alloc);
        try row.appendSlice(alloc, if (waits_for_boundary) ui_render.dim_style else ui_render.hint_style);
        if (waits_for_boundary) try row_text.appendClipped(alloc, &row, "┋ ", width);
        try appendMessageLayoutRow(alloc, &row, layout, index);
        try row.appendSlice(alloc, ui_render.reset_style);
        try composed.rows.append(alloc, row);
    }
    return composed;
}

/// Appends row `index` of a `steering_message_layout` as terminal-safe text,
/// tabs as spaces, ending in `…` when it is the last row of a cut message.
pub fn appendMessageLayoutRow(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    layout: render_input.SteeringMessageLayout,
    index: usize,
) !void {
    const normalized = try alloc.dupe(u8, layout.rows[index]);
    defer alloc.free(normalized);
    for (normalized) |*byte| {
        if (byte.* == '\t') byte.* = ' ';
    }
    var safe = try text_utils.encodeTerminalSafe(alloc, normalized, std.math.maxInt(usize));
    defer safe.deinit(alloc);
    const ellipsis = layout.truncated and index + 1 == layout.row_count and layout.content_width > 0;
    try row_text.appendClipped(alloc, row, safe.bytes, layout.content_width - @as(u16, @intFromBool(ellipsis)));
    if (ellipsis) try row.appendSlice(alloc, "…");
}

test "steering rows use the dotted rail without an escape hint" {
    var first = try composeSteeringMessageRows(std.testing.allocator, "First steer", 80, 2, true);
    defer first.deinit(std.testing.allocator);
    var second = try composeSteeringMessageRows(std.testing.allocator, "Second steer", 80, 2, true);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), first.rows.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.rows.items.len);
    try std.testing.expect(std.mem.find(u8, first.rows.items[0].items, "┋ First steer") != null);
    try std.testing.expect(std.mem.find(u8, second.rows.items[0].items, "┋ Second steer") != null);
    try std.testing.expect(std.mem.find(u8, first.rows.items[0].items, "Esc to steer now") == null);
    try std.testing.expect(std.mem.find(u8, second.rows.items[0].items, "Esc to steer now") == null);
}

test "steering preview preserves the first two lines and hides the rest" {
    const alloc = std.testing.allocator;
    var rows = try composeSteeringMessageRows(alloc, "what is this\r\nLockfile\tfailed\nHIDDEN_TAIL", 40, 2, true);
    defer rows.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), rows.rows.items.len);
    const first = rows.rows.items[0].items;
    const second = rows.rows.items[1].items;
    try std.testing.expectEqualStrings("┋ what is this", first[ui_render.dim_style.len .. first.len - ui_render.reset_style.len]);
    try std.testing.expectEqualStrings("┋ Lockfile failed…", second[ui_render.dim_style.len .. second.len - ui_render.reset_style.len]);
}

test "steering preview keeps the beginning of long paragraphs" {
    const message = "one two three four five six seven eight nine ten HIDDEN_END";
    var rows = try composeSteeringMessageRows(std.testing.allocator, message, 18, 2, true);
    defer rows.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), rows.rows.items.len);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[0].items, "┋ one two three") != null);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[1].items, "┋ ") != null);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[1].items, "┋ four five six…") != null);
    for (rows.rows.items) |row| {
        try std.testing.expect(std.mem.find(u8, row.items, "HIDDEN_END") == null);
        try std.testing.expect(std.mem.find(u8, row.items, "Esc to steer now") == null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 18);
    }
}

test "steering preview layout and painted rows agree at narrow widths" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "first\nsecond\nthird", "alpha\tbeta", "界海語", "é\xff\x1b[2Jtail", "abc\n\ndef", "12\r\n34\r56", "\u{1f469}\u{200d}\u{2764}\u{fe0f}\u{200d}\u{1f48b}\u{200d}\u{1f469}" }) |message| {
        for ([_]u16{ 0, 1, 2, 3, 5, 12, 31, 33, 80 }) |width| {
            for ([_]bool{ false, true }) |waiting| {
                for ([_]u16{ 0, 1, 2 }) |limit| {
                    const layout = render_input.steering_message_layout(message, width, waiting, limit);
                    var rows = try composeSteeringMessageRows(alloc, message, width, limit, waiting);
                    defer rows.deinit(alloc);
                    try std.testing.expectEqual(@as(usize, layout.row_count), rows.rows.items.len);
                    try std.testing.expect(rows.rows.items.len <= limit);
                    for (rows.rows.items) |row| {
                        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                        try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x0a") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x0d") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x09") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[2J") == null);
                    }
                }
            }
        }
    }
}

test "steering preview truncates after the second wide glyph" {
    var rows = try composeSteeringMessageRows(std.testing.allocator, "界海語", 5, 2, true);
    defer rows.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), rows.rows.items.len);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[0].items, "┋ 界") != null);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[1].items, "┋ 海…") != null);
}

test "steering rows visibly escape terminal control bytes" {
    var unsafe = try composeSteeringMessageRows(std.testing.allocator, "before\x1b[2Jafter", 80, 2, true);
    defer unsafe.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), unsafe.rows.items.len);
    try std.testing.expect(std.mem.find(u8, unsafe.rows.items[0].items, "┋ before\\x1b[2Jafter") != null);
    try std.testing.expect(std.mem.find(u8, unsafe.rows.items[0].items, "Esc to steer now") == null);
    try std.testing.expect(std.mem.find(u8, unsafe.rows.items[0].items, "\x1b[2J") == null);
}

// Ordered widest-first; every fallback keeps the enter/esc controls so narrow
// terminals never lose the submit and cancel instructions. Tab moves between
// the questions of a batch, so a lone question's hints leave it out.
const freeform_batch_hints = [_][]const u8{
    "type answer  ↑↓ move  tab questions  enter choose  esc cancel",
    "↑↓ move  tab questions  enter choose  esc cancel",
    "tab questions  enter choose  esc cancel",
    "enter choose  esc cancel",
};

const freeform_question_hints = [_][]const u8{
    "type answer  ↑↓ move  enter choose  esc cancel",
    "↑↓ move  enter choose  esc cancel",
    "enter choose  esc cancel",
};

// Each list follows its widest hint, which names the option count.
const predefined_batch_hints = [_][]const u8{
    "↑↓ options  tab questions  enter answer  esc cancel",
    "tab questions  enter answer  esc cancel",
    "enter answer  esc cancel",
};

const predefined_question_hints = [_][]const u8{
    "↑↓ options  enter answer  esc cancel",
    "enter answer  esc cancel",
};

fn composeQuestionInteractionHint(
    alloc: Allocator,
    projection: question_prompt.Projection,
    width: u16,
) !std.ArrayList(u8) {
    const option_count = if (projection.current_entry) |entry| entry.options.len else 0;
    const batch = projection.entry_count > 1;
    const freeform = projection.isFreeformSelected();
    var widest_buf: [128]u8 = undefined;
    var choice_variants: [1 + predefined_batch_hints.len][]const u8 = undefined;
    const variants: []const []const u8 = if (freeform)
        (if (batch) &freeform_batch_hints else &freeform_question_hints)
    else choice: {
        const base: []const []const u8 = if (batch) &predefined_batch_hints else &predefined_question_hints;
        choice_variants[0] = std.mem.print(&widest_buf, "1–{d} choose now  ↑↓ options  {s}enter answer  esc cancel", .{
            option_count,
            if (batch) "tab questions  " else "",
        }) catch break :choice base;
        @memcpy(choice_variants[1 .. 1 + base.len], base);
        break :choice choice_variants[0 .. 1 + base.len];
    };

    // Batch progress rides the hint row, right-aligned like the rest of the
    // footer chrome; a lone question needs no counter. A subagent's question
    // on main's screen names the subagent there. The hint gives up width
    // before the counter does, and a narrow row shortens the counter.
    var counter_bufs: [2][96]u8 = undefined;
    var counters: [2][]const u8 = .{ "", "" };
    if (projection.asker.len > 0 and batch) {
        counters[0] = std.mem.print(&counter_bufs[0], "{s} asks · Question {d} of {d}", .{
            projection.asker,
            projection.current_index + 1,
            projection.entry_count,
        }) catch "";
    } else if (projection.asker.len > 0) {
        counters[0] = std.mem.print(&counter_bufs[0], "{s} asks", .{projection.asker}) catch "";
    } else if (batch) {
        counters[0] = std.mem.print(&counter_bufs[0], "Question {d} of {d}", .{
            projection.current_index + 1,
            projection.entry_count,
        }) catch "";
    }
    if (batch) {
        counters[1] = std.mem.print(&counter_bufs[1], "{d}/{d}", .{
            projection.current_index + 1,
            projection.entry_count,
        }) catch "";
    }

    const width_usize: usize = width;
    for (counters) |counter| {
        if (counter.len == 0) continue;
        const counter_width = display_width.visibleWidth(counter);
        const available: u16 = @intCast(width_usize -| (counter_width + 2));
        const hint = findFittingHintLayout(variants, available) orelse continue;
        var row = try composeHintLayoutRow(alloc, available, false, hint);
        errdefer row.deinit(alloc);
        try row.appendNTimes(alloc, ' ', width_usize - counter_width - hint.cellWidth());
        try row.appendSlice(alloc, ui_render.dim_style);
        try row.appendSlice(alloc, counter);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    const hint = fitHintLayout(variants, width);
    // The containing hint row owns ellipsis and transient-cue placement.
    return composeHintLayoutRow(alloc, @intCast(hint.cellWidth()), false, hint);
}

pub fn slashInputPrefix(registry: command_specs.SlashRegistry, items: []const u8) []const u8 {
    return command_specs.slashCompletionPrefix(registry, items) orelse "";
}

pub fn inputRowLimit(content_bottom: u16) usize {
    const max_extra: usize = if (content_bottom > 4) content_bottom / 2 else 0;
    return max_extra + 1;
}

pub fn cappedInputRows(total_rows: usize, content_bottom: u16, input_visible: bool) CappedInputRows {
    const row_limit = inputRowLimit(content_bottom);
    const visible_rows = @min(total_rows, row_limit);
    const total_lines: u16 = @intCast(@min(visible_rows, std.math.maxInt(u16)));
    const input_extra: u16 = if (input_visible and total_lines > 1) total_lines - 1 else 0;
    return .{
        .row_limit = row_limit,
        .total_lines = total_lines,
        .input_extra = input_extra,
    };
}

pub fn slashCompletionPickerPrefix(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) ?[]const u8 {
    if (ctx.input.picker.isInlinePickerHidden(&ctx.input.edit_state) or modal_active or show_model_query or show_file_query) return null;
    if (ctx.input.picker.inlinePickerTriggerKind(&ctx.input.edit_state) != .slash) return null;
    // Mid-turn bare `/model` owns the footer slot before the staged picker opens.
    if (ctx.stream.active and ctx.input.picker.isModelShapedInput(&ctx.input.edit_state)) return null;
    const prefix = slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
    return if (prefix.len > 0) prefix else null;
}

fn slashCompletionPickerActive(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) bool {
    return slashCompletionPickerPrefix(ctx, modal_active, show_model_query, show_file_query) != null;
}

fn slashCompletionPickerCount(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) usize {
    const prefix = slashCompletionPickerPrefix(ctx, modal_active, show_model_query, show_file_query) orelse return 0;
    return picker_presentation.mixedSlashCompletionCount(ctx.slash_registry, prefix, ctx.skills_menu.items);
}

fn slashRawAnchor(input_items: []const u8, prefix: []const u8) ?usize {
    const slash_anchor = command_specs.argCompletionAnchor(prefix);
    if (slash_anchor == 0 or prefix.len > input_items.len or slash_anchor > prefix.len) return null;
    const leading_ws = input_items.len - prefix.len;
    return leading_ws + slash_anchor;
}

pub fn measureRawInputGeometry(
    ctx: RenderContext,
    terminal_cols: u16,
    content_bottom: u16,
    input_visible: bool,
    modal_active: bool,
    show_model_query: bool,
    show_file_query: bool,
) RawInputGeometry {
    return measureRawInputGeometryPrepared(
        ctx,
        terminal_cols,
        content_bottom,
        input_visible,
        modal_active,
        show_model_query,
        show_file_query,
        null,
    );
}

fn measureRawInputGeometryPrepared(
    ctx: RenderContext,
    terminal_cols: u16,
    content_bottom: u16,
    input_visible: bool,
    modal_active: bool,
    show_model_query: bool,
    show_file_query: bool,
    prepared_slash_completion_count: ?usize,
) RawInputGeometry {
    return measureRawInputGeometryPreparedWithProvider(
        ctx,
        terminal_cols,
        content_bottom,
        input_visible,
        modal_active,
        show_model_query,
        false,
        show_file_query,
        prepared_slash_completion_count,
    );
}

pub fn measureRawInputGeometryPreparedWithProvider(
    ctx: RenderContext,
    terminal_cols: u16,
    content_bottom: u16,
    input_visible: bool,
    modal_active: bool,
    show_model_query: bool,
    show_provider_query: bool,
    show_file_query: bool,
    prepared_slash_completion_count: ?usize,
) RawInputGeometry {
    const display_input = ctx.input.edit_state.input.items;
    const display_cursor = ctx.input.edit_state.cursor;
    const display_images = ctx.pending_images;
    const display_pasted_blocks = ctx.input.entities.pasted_blocks.items;
    const display_image_tokens = ctx.input.entities.image_tokens.items;
    const display_skill_tokens = ctx.input.entities.skill_tokens.items;
    const slash_prefix = slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
    const raw_anchor: ?usize = if (show_model_query)
        ctx.model_completion_anchor
    else if (show_provider_query)
        ctx.provider_picker_completion_anchor
    else if (show_file_query)
        ctx.file_completion_anchor
    else
        slashRawAnchor(ctx.input.edit_state.input.items, slash_prefix);

    const summary = visual_layout.summarize(.{
        .input = display_input,
        .cursor = display_cursor,
        .terminal_cols = terminal_cols,
        .images = display_images,
        .pasted_blocks = display_pasted_blocks,
        .image_tokens = display_image_tokens,
        .skill_tokens = display_skill_tokens,
    }, raw_anchor);
    const capped = cappedInputRows(summary.total_rows, content_bottom, input_visible);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, capped.row_limit);
    const slash_query_active = slashCompletionPickerActive(ctx, modal_active, show_model_query, show_provider_query or show_file_query);
    const slash_completion_count = if (slash_query_active)
        prepared_slash_completion_count orelse
            slashCompletionPickerCount(ctx, modal_active, show_model_query, show_provider_query or show_file_query)
    else
        0;
    const show_slash_query = slash_query_active and slash_completion_count > 0;
    const picker_start_col = if (show_model_query or show_provider_query or show_file_query or show_slash_query)
        visual_layout.projectedAnchorColumn(summary, terminal_cols)
    else
        @as(u16, 1);

    return .{
        .summary = summary,
        .window = window,
        .total_lines = capped.total_lines,
        .input_extra = capped.input_extra,
        .slash_completion_count = slash_completion_count,
        .show_slash_query = show_slash_query,
        .picker_start_col = picker_start_col,
    };
}

fn authPickerInteractionHint(view: auth_runtime.PickerView, width: u16) ?HintLayout {
    if (!view.active) return null;

    if (view.stage == .api_key and view.api_key_inline) {
        const key_variants = [_][]const u8{
            "enter save  esc cancel",
            "enter  esc",
        };
        return fitHintLayout(&key_variants, width);
    }

    const onboarding_variants = [_][]const u8{
        "↑↓ move     enter open     esc dismiss",
        "↑↓ move  enter open  esc dismiss",
        "enter open  esc dismiss",
        "enter esc",
    };
    const root_variants = [_][]const u8{
        "↑↓ move     enter open     esc close",
        "↑↓ move  enter open  esc",
        "enter open  esc close",
        "enter esc",
    };
    const connections_variants = [_][]const u8{
        "↑↓ move     enter open     esc back",
        "↑↓ move  enter open  esc",
        "enter open  esc back",
        "enter esc",
    };
    const selection_variants = [_][]const u8{
        "↑↓ move     enter use     esc back",
        "↑↓ move  enter use  esc",
        "enter use  esc back",
        "enter esc",
    };
    const codex_sign_in_variants = [_][]const u8{
        "enter open  esc cancel",
        "enter  esc",
        "enter esc",
    };
    const grok_browser_variants = [_][]const u8{
        "enter open  tab enter code  esc cancel",
        "enter open  tab code  esc cancel",
        "enter  tab  esc",
        "enter tab esc",
    };
    const grok_manual_variants = [_][]const u8{
        "enter submit  tab show browser  esc cancel",
        "enter submit  tab browser  esc cancel",
        "enter  tab  esc",
        "enter tab esc",
    };
    const google_browser_variants = [_][]const u8{
        "enter open  tab paste url  esc cancel",
        "enter open  tab paste  esc cancel",
        "enter  tab  esc",
        "enter tab esc",
    };
    const google_manual_variants = [_][]const u8{
        "enter submit url  tab show browser  esc cancel",
        "enter submit  tab browser  esc cancel",
        "enter  tab  esc",
        "enter tab esc",
    };
    const variants: []const []const u8 = switch (view.stage) {
        .root => if (view.include_skip) &onboarding_variants else &root_variants,
        .connections => &connections_variants,
        .provider, .switch_credential, .change_team => &selection_variants,
        .sign_in => switch (view.sign_in_source) {
            .chatgpt_subscription => &codex_sign_in_variants,
            .grok_subscription => if (view.sign_in_code_visible)
                &grok_manual_variants
            else
                &grok_browser_variants,
            .google_subscription => if (view.sign_in_code_visible)
                &google_manual_variants
            else
                &google_browser_variants,
            else => return null,
        },
        .api_key => return null,
    };
    return fitHintLayout(variants, width);
}

/// Whether the footer draws the sign-in picker or its key field, so the hint
/// row names their keys. The footer decides it (`paint_plan`), never the hint
/// row on its own.
pub const SignInOnScreen = enum { hidden, shown };

pub fn composeHintRow(
    alloc: Allocator,
    approval_active: bool,
    ctx: RenderContext,
    sign_in: SignInOnScreen,
    width: u16,
) !std.ArrayList(u8) {
    var question_hint = if (ctx.question) |projection|
        try composeQuestionInteractionHint(alloc, projection, width)
    else
        null;
    defer if (question_hint) |*hint| hint.deinit(alloc);
    const auth_hint = if (sign_in == .shown)
        authPickerInteractionHint(ctx.auth_picker, width)
    else
        null;
    const danger_text = dangerStatusText(approval_active, ctx, width);
    if (auth_hint) |hint| {
        if (question_hint == null and !ctx.esc_interrupt_armed and !ctx.esc_clear_armed and danger_text.len == 0) {
            var row = try composeHintLayoutRow(alloc, width, ctx.ctrl_c_pending, hint);
            errdefer row.deinit(alloc);
            if (!ctx.ctrl_c_pending) try addStatusNote(alloc, &row, ctx, width, false);
            return row;
        }
    }
    var hint_buf: [max_status_line_len]u8 = undefined;
    const base_hint_line = buildModelHintLine(approval_active, ctx, width, &hint_buf);
    var hint_line = if (question_hint) |hint|
        hint.items
    else if (ctx.ctrl_c_pending)
        "press ctrl+c again to exit"
    else if (auth_hint) |hint|
        hint.text
    else
        base_hint_line;
    var hint_is_model_line = question_hint == null and !ctx.ctrl_c_pending and auth_hint == null;

    const width_usize: usize = width;
    // The armed interrupt hint shrinks through compact variants so narrow
    // terminals still show the confirming-press cue; when no variant fits
    // beside the left hint, the cue owns the whole row like ctrl+c does.
    const esc_interrupt_variants = [_][]const u8{ "esc again to interrupt", "again, interrupt" };
    var esc_interrupt_hint: []const u8 = "";
    if (ctx.esc_interrupt_armed) {
        const left_width = display_width.visibleWidthIgnoringAnsi(hint_line);
        for (esc_interrupt_variants) |candidate| {
            if (width_usize > left_width + display_width.visibleWidth(candidate)) {
                esc_interrupt_hint = candidate;
                break;
            }
        }
        if (esc_interrupt_hint.len == 0) {
            hint_line = esc_interrupt_variants[1];
            hint_is_model_line = false;
        }
    }
    // The right side reads status, then the background work, then the agent
    // indicator, as in "update ready: ctrl+g to reload · 1 subagent working ·
    // 1 monitor · fx 1/3 ↓". When the row is short the background work first
    // drops its verb, then gives way as one, so no count hides another. It
    // gives way before the status, which names a key to press.
    var note_buf: [max_status_line_len]u8 = undefined;
    const fitted_note = fitStatusNote(ctx.status_note, ctx.agent_label, width, &note_buf);
    const shows_note = ctx.waiting_note.len == 0 and ctx.upgrade_status.len == 0 and ctx.gate_status.len == 0 and
        ctx.hook_status.len == 0 and ctx.status_note.len > 0;
    const status_text = if (ctx.waiting_note.len > 0)
        ctx.waiting_note
    else if (ctx.upgrade_status.len > 0)
        ctx.upgrade_status
    else if (ctx.gate_status.len > 0)
        ctx.gate_status
    else if (ctx.hook_status.len > 0)
        ctx.hook_status
    else if (ctx.status_note.len > 0)
        fitted_note
    else if (ctx.trace_status.len > 0)
        ctx.trace_status
    else
        ctx.mcp_status;
    var visible_background = ctx.background;
    if (render_input.monitorWaitShown(ctx, approval_active)) visible_background.monitors = 0;
    var whole_background_buf: [max_background_note_len]u8 = undefined;
    const whole_background = backgroundNote(visible_background, .whole, &whole_background_buf);
    var short_background_buf: [max_background_note_len]u8 = undefined;
    const short_background = backgroundNote(visible_background, .short, &short_background_buf);
    var indicated_buf: [max_status_line_len + 192]u8 = undefined;
    const indicated_text = joinStatusParts(&indicated_buf, &.{ status_text, whole_background, ctx.agent_label });
    var short_buf: [max_status_line_len + 192]u8 = undefined;
    const with_short_background: ?[]const u8 = if (short_background.len < whole_background.len)
        joinStatusParts(&short_buf, &.{ status_text, short_background, ctx.agent_label })
    else
        null;
    var without_background_buf: [max_status_line_len + 192]u8 = undefined;
    const without_background: ?[]const u8 = if (status_text.len > 0 and whole_background.len > 0)
        joinStatusParts(&without_background_buf, &.{ status_text, ctx.agent_label })
    else
        null;
    // The armed clear indicator outranks the question suppression: a
    // freeform draft mid-question uses the same double-Esc contract as the
    // composer and needs the same cue. The armed interrupt indicator outranks
    // both: it guards an irreversible cancel of active work.
    const cue_shown = ctx.esc_interrupt_armed or ctx.esc_clear_armed;
    // A note can tell of input typed into a question or a sign-in key, such as an edit over the input limit, so on
    // those rows it shows beside the whole hint, as on a menu's row (`addStatusNote`), never cutting the hint. Their
    // right side holds no status, so the note shows whatever status the status line would hold.
    const side_note = ctx.status_note.len > 0 and !cue_shown and
        (question_hint != null or (auth_hint != null and !ctx.ctrl_c_pending and danger_text.len == 0));
    // A note's warning tone is only its color: like any status, it gives way to a cue and never cuts the model line
    // too far. Only the danger banner keeps its place.
    const red_note = shows_note and ctx.status_note_warns and fitted_note.len > 0;
    var right: HintRowRight = if (ctx.esc_interrupt_armed)
        .{ .text = esc_interrupt_hint, .kind = .cue }
    else if (ctx.esc_clear_armed)
        .{ .text = "esc again to clear", .kind = .cue }
    else if (question_hint != null or side_note)
        .{ .text = "", .kind = .cue }
    else if (danger_text.len > 0)
        .{ .text = danger_text, .kind = .danger, .red = true }
    else
        .{ .text = indicated_text, .kind = .status, .red = red_note };
    var beside_buf: [max_status_line_len]u8 = undefined;
    var layout = layoutHintRow(approval_active, ctx, hint_line, hint_is_model_line, right, width, &beside_buf);
    // The background work gives way first, whatever the tone of the status
    // beside it: it drops its verb before it cuts the model line. Beside a
    // status it never cuts the model line; alone, its last form may, as far
    // as `layoutHintRow` lets any status.
    if (right.kind == .status) {
        for ([_]?[]const u8{ with_short_background, without_background }) |fallback| {
            if (layout.right_shown and !layout.left_cut) break;
            right.text = fallback orelse continue;
            layout = layoutHintRow(approval_active, ctx, hint_line, hint_is_model_line, right, width, &beside_buf);
        }
    }

    const left_style = if (question_hint != null) ui_render.dim_style else ui_render.statusline_style;
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, left_style);
    try appendHintCut(alloc, &row, layout.left_text, layout.left_width, left_style);
    try row.appendSlice(alloc, ui_render.reset_style);

    if (layout.right_shown) {
        const tag_col: u16 = @intCast(width_usize - display_width.visibleWidth(right.text) + 1);
        try row_text.appendAbsoluteColumn(alloc, &row, tag_col);
        try row.appendSlice(alloc, if (right.red) ui_render.red_style else ui_render.dim_style);
        try row.appendSlice(alloc, right.text);
        try row.appendSlice(alloc, ui_render.reset_style);
    }
    if (side_note) try addStatusNote(alloc, &row, ctx, width, false);

    return row;
}

/// How the left hint and the right text share the hint row.
const HintRowLayout = struct {
    left_text: []const u8,
    left_width: u16,
    right_shown: bool,
    /// Whether the left hint is cut to fit beside the right text.
    left_cut: bool = false,
};

/// Joins the non-empty `parts` with " · " in `buf`. A join that does not fit
/// keeps the last part, the agent indicator, alone.
fn joinStatusParts(buf: []u8, parts: []const []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    for (parts) |part| {
        if (part.len == 0) continue;
        if (writer.end > 0) writer.writeAll(" · ") catch return parts[parts.len - 1];
        writer.writeAll(part) catch return parts[parts.len - 1];
    }
    return writer.buffered();
}

/// Three counts of up to 20 digits and their labels.
const max_background_note_len: usize = 112;

/// How the right side names the background work: whole, or without the
/// subagents' verb when the row is short.
const BackgroundForm = enum { whole, short };

/// The background work as the right side names it, such as "2 subagents
/// working · 1 monitor", or "2 subagents · 1 monitor" in its short form;
/// empty when nothing runs. `buf` holds the text.
fn backgroundNote(work: render_input.BackgroundWork, form: BackgroundForm, buf: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    if (work.working_subagents > 0) {
        writer.print("{d} subagent{s}", .{ work.working_subagents, if (work.working_subagents == 1) "" else "s" }) catch return "";
        if (form == .whole) writer.writeAll(" working") catch return "";
    }
    if (experiment_build.included and work.monitors > 0) {
        if (writer.end > 0) writer.writeAll(" · ") catch return "";
        writer.print("{d} monitor{s}", .{ work.monitors, if (work.monitors == 1) "" else "s" }) catch return "";
    }
    if (experiment_build.included and work.reminders > 0) {
        if (writer.end > 0) writer.writeAll(" · ") catch return "";
        writer.print("{d} reminder{s}", .{ work.reminders, if (work.reminders == 1) "" else "s" }) catch return "";
    }
    return writer.buffered();
}

/// Decides how `hint_line` and `right` share `width` columns. The right text
/// keeps one blank column before it, and the left hint gets the rest. The model
/// line is built again for that space in `beside_buf`, so the permission label
/// and the workspace give way before the model name. A status gives way when it
/// would cut a cue line, such as the ctrl+c one, or cut the model line to fewer
/// than `min_hint_columns`.
fn layoutHintRow(
    approval_active: bool,
    ctx: RenderContext,
    hint_line: []const u8,
    hint_is_model_line: bool,
    right: HintRowRight,
    width: u16,
    beside_buf: []u8,
) HintRowLayout {
    const whole_row: HintRowLayout = .{ .left_text = hint_line, .left_width = width, .right_shown = false };
    const width_usize: usize = width;
    const right_width = display_width.visibleWidth(right.text);
    const right_fits = right_width > 0 and switch (right.kind) {
        .danger, .cue => width_usize >= right_width,
        .status => width_usize > right_width,
    };
    if (!right_fits) return whole_row;

    const beside_width: u16 = if (width_usize > right_width) @intCast(width_usize - right_width - 1) else 0;
    const beside_text = if (hint_is_model_line)
        buildModelHintLine(approval_active, ctx, beside_width, beside_buf)
    else
        hint_line;
    const cut = !display_width.fitsWidthIgnoringAnsi(beside_text, beside_width);
    const cut_too_far = !hint_is_model_line or beside_width < min_hint_columns;
    if (right.kind == .status and cut and cut_too_far) return whole_row;
    return .{ .left_text = beside_text, .left_width = beside_width, .right_shown = true, .left_cut = cut };
}

/// A status note cut to the room the row leaves beside the model line's shortest form and the agent label after
/// it, ending in "…", so a long note, such as a path, still shows instead of giving way whole. The background
/// work is not counted: it gives way first. `buf` holds a cut note.
fn fitStatusNote(note: []const u8, agent_label: []const u8, width: u16, buf: []u8) []const u8 {
    const label_width = if (agent_label.len == 0) 0 else display_width.visibleWidth(agent_label) + display_width.visibleWidth(" · ");
    const taken = @as(usize, min_hint_columns) + 1 + label_width;
    const room: usize = if (width > taken) width - taken else 0;
    return cutNote(note, room, buf);
}

/// `note` cut with "…" to `room` columns, in `buf` when it is cut.
fn cutNote(note: []const u8, room: usize, buf: []u8) []const u8 {
    if (display_width.visibleWidth(note) <= room) return note;
    if (room < 2) return "";
    const ellipsis = "…";
    const kept = display_width.prefixByWidth(note, room - 1);
    const len = @min(kept.len, buf.len - ellipsis.len);
    @memcpy(buf[0..len], kept[0..len]);
    @memcpy(buf[len..][0..ellipsis.len], ellipsis);
    return buf[0 .. len + ellipsis.len];
}

/// The fewest columns a status note takes beside a menu's keys; with less room it takes the row's place.
const min_note_columns: usize = 16;
/// The columns between a menu's keys and a status note beside them.
const note_gap_columns: usize = 4;

/// Puts the status note at the right end of `row`, the hint row a menu or an approval draws in place of the status
/// line, so a note about input into the menu still shows. When the row has no room for it, the note takes the row's
/// place for its few seconds, unless `keep_row`: an approval's keys and a pending Ctrl+C's quit cue always stay.
pub fn addStatusNote(alloc: Allocator, row: *std.ArrayList(u8), ctx: RenderContext, width: u16, keep_row: bool) !void {
    if (ctx.status_note.len == 0) return;
    const width_usize: usize = width;
    const used = display_width.visibleWidthIgnoringAnsi(row.items);
    const style = if (ctx.status_note_warns) ui_render.red_style else ui_render.dim_style;
    var note_buf: [max_status_line_len]u8 = undefined;
    const needed_side_columns = if (ctx.status_note_replaces_hint)
        display_width.visibleWidth(ctx.status_note)
    else
        min_note_columns;
    if (used + note_gap_columns + needed_side_columns <= width_usize) {
        const note = cutNote(ctx.status_note, width_usize - used - note_gap_columns, &note_buf);
        try row_text.appendAbsoluteColumn(alloc, row, @intCast(width_usize - display_width.visibleWidth(note) + 1));
        try row.appendSlice(alloc, style);
        try row.appendSlice(alloc, note);
        try row.appendSlice(alloc, ui_render.reset_style);
        return;
    }
    if (keep_row) return;
    row.clearRetainingCapacity();
    try row.appendSlice(alloc, style);
    try row.appendSlice(alloc, cutNote(ctx.status_note, width_usize, &note_buf));
    try row.appendSlice(alloc, ui_render.reset_style);
}

/// A status on the right of the hint row gives way when it would cut the model
/// line to fewer columns than this, so the model name never shrinks to a
/// letter or two.
const min_hint_columns: u16 = 8;

/// The text on the right of the hint row, how it shares the row, and its tone.
/// A status, a note of either tone included, can give way to the left hint, and
/// an esc cue or the danger banner that fits the row never does.
const HintRowRight = struct {
    text: []const u8,
    kind: enum { cue, danger, status },
    red: bool = false,
};

fn buildModelHintLine(approval_active: bool, ctx: RenderContext, width: u16, out: []u8) []const u8 {
    return ui_render.buildHintLine(
        approval_active,
        ctx.has_api_key or (ctx.auth_picker.active and ctx.auth_picker.include_skip),
        ctx.model,
        ctx.permission_mode,
        ctx.fast_indicator_active,
        ctx.effort,
        ctx.model_supports_effort,
        ctx.statusline,
        width,
        out,
    );
}

/// Appends `text` cut to `width` columns. A cut ends in "…" in `style`, so a
/// color that the cut text leaves open does not tint it.
fn appendHintCut(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: u16, style: []const u8) !void {
    if (display_width.fitsWidthIgnoringAnsi(text, width)) return row_text.appendClipped(alloc, row, text, width);
    if (width == 0) return;
    try row_text.appendClipped(alloc, row, text, width - 1);
    try row.appendSlice(alloc, style);
    try row.appendSlice(alloc, "…");
}

pub fn dangerStatusText(
    approval_active: bool,
    ctx: RenderContext,
    width: u16,
) []const u8 {
    // Transient interaction hints own the whole row: the warning is placed at
    // an absolute column and would overwrite them on narrow terminals.
    if (approval_active or ctx.question != null or ctx.esc_clear_armed or ctx.esc_interrupt_armed or ctx.ctrl_c_pending) return "";
    if (ctx.danger_status.len > 0 and
        display_width.visibleWidth(ctx.danger_status) <= width)
    {
        return ctx.danger_status;
    }
    if (ctx.danger_status_compact.len > 0 and
        display_width.visibleWidth(ctx.danger_status_compact) <= width)
    {
        return ctx.danger_status_compact;
    }
    return "";
}

/// What a catalog menu can do right now, so its hint names only keys that
/// act: moving and choosing need items, and tab needs another tab to go to.
const CatalogHintState = struct {
    has_items: bool = true,
    can_tab: bool = true,
};

pub fn composeSkillsMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, state: CatalogHintState) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .source, state);
}

pub fn composeModelsMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, state: CatalogHintState) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .provider, state);
}

pub fn composeResumeMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .scope, .{});
}

/// fx's hint line: the widest of `variants` that fits, or the warning that
/// a second Ctrl+C exits.
pub fn composeVariantHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, variants: []const []const u8) !std.ArrayList(u8) {
    return composeHintLayoutRow(alloc, width, ctrl_c_pending, fitHintLayout(variants, width));
}

fn composeHintLayoutRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, layout: HintLayout) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (ctrl_c_pending) {
        try row.appendSlice(alloc, ui_render.statusline_style);
        try row_text.appendClipped(alloc, &row, "press ctrl+c again to exit", width);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    try row.appendSlice(alloc, ui_render.dim_style);
    var words: HintWords = .init(layout);
    var left = width;
    var key_colored = false;
    while (left > 0) {
        const segment = words.next() orelse break;
        const gap: u16 = @intCast(@min(segment.gap, left));
        try row.appendNTimes(alloc, ' ', gap);
        left -= gap;
        if (left == 0) break;
        const is_key = isMenuHintKeyGroup(segment.word);
        if (key_colored != is_key) {
            key_colored = is_key;
            try row.appendSlice(alloc, ui_render.reset_style);
            try row.appendSlice(alloc, if (is_key) ui_render.shortcut_key_style else ui_render.dim_style);
        }
        const scroll_key_prefix_width: u16 = "pgup/".len;
        if (std.mem.eql(u8, segment.word, "pgup/pgdn") and left >= scroll_key_prefix_width) {
            try row.appendSlice(alloc, "pgup");
            try row.appendSlice(alloc, ui_render.reset_style);
            try row.appendSlice(alloc, ui_render.dim_style);
            try row.append(alloc, '/');
            try row.appendSlice(alloc, ui_render.reset_style);
            try row.appendSlice(alloc, ui_render.shortcut_key_style);
            try row_text.appendClipped(alloc, &row, "pgdn", left - scroll_key_prefix_width);
        } else {
            try row_text.appendClipped(alloc, &row, segment.word, left);
        }
        left -= @intCast(@min(display_width.visibleWidth(segment.word), left));
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn isMenuHintKey(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, "1–")) {
        const end = word["1–".len..];
        if (end.len == 0) return false;
        for (end) |digit| if (!std.ascii.isDigit(digit)) return false;
        return true;
    }
    const keys = [_][]const u8{ "↑↓", "←→", "tab", "enter", "esc", "ctrl+r", "delete", "f", "n", "y", "pgup", "pgdn", "wheel" };
    for (keys) |key| if (std.mem.eql(u8, key, word)) return true;
    return false;
}

fn isMenuHintKeyGroup(text: []const u8) bool {
    if (std.mem.cutScalar(u8, text, '/')) |keys| {
        return isMenuHintKey(keys[0]) and isMenuHintKey(keys[1]);
    }
    return isMenuHintKey(text);
}

pub fn composeHelpMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool) !std.ArrayList(u8) {
    const variants = [_][]const u8{
        "↑↓ move     tab category     enter open     esc close",
        "↑↓ move  tab category  enter open  esc close",
        "↑↓ move  tab category  enter  esc",
        "tab category  enter open  esc",
        "tab enter esc",
    };
    return composeVariantHintRow(alloc, width, ctrl_c_pending, &variants);
}

pub fn composeEffortMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool) !std.ArrayList(u8) {
    return composeVariantHintRow(alloc, width, ctrl_c_pending, &use_hint_variants);
}

/// The keys of a menu whose Enter uses the highlighted entry, strictly widest to narrowest.
const use_hint_variants = [_][]const u8{
    "↑↓ move     enter use     esc close",
    "↑↓ move  enter use  esc close",
    "↑↓ move  enter use  esc",
    "enter use  esc close",
    "enter esc",
};

const HintLayout = struct {
    text: []const u8,
    group_gap: u8 = 2,

    fn cellWidth(self: HintLayout) usize {
        var words: HintWords = .init(self);
        var cells: usize = 0;
        while (words.next()) |segment| cells += segment.gap + display_width.visibleWidth(segment.word);
        return cells;
    }
};

const HintWords = struct {
    words: std.mem.TokenIterator(u8, .scalar),
    group_gap: u8,

    fn init(layout: HintLayout) HintWords {
        return .{ .words = std.mem.tokenizeScalar(u8, layout.text, ' '), .group_gap = layout.group_gap };
    }

    fn next(self: *HintWords) ?struct { word: []const u8, gap: usize } {
        const previous_end = self.words.index;
        const word = self.words.next() orelse return null;
        const gap = if (previous_end == 0) 0 else self.words.index - word.len - previous_end;
        return .{ .word = word, .gap = if (gap > 1) self.group_gap else gap };
    }
};

fn findFittingHintLayout(variants: []const []const u8, width: u16) ?HintLayout {
    if (variants.len == 0) return null;
    const wide: HintLayout = .{ .text = variants[0], .group_gap = 3 };
    if (wide.cellWidth() <= width) return wide;
    for (variants) |candidate| {
        const tight: HintLayout = .{ .text = candidate };
        if (tight.cellWidth() <= width) return tight;
    }
    return null;
}

fn fitHintLayout(variants: []const []const u8, width: u16) HintLayout {
    return findFittingHintLayout(variants, width) orelse .{
        .text = if (variants.len == 0) "" else variants[variants.len - 1],
    };
}

/// `models_open`: the model list under the Model row is open, and Tab
/// changes its provider tab.
pub fn composeSettingsMenuHintRow(
    alloc: Allocator,
    width: u16,
    ctrl_c_pending: bool,
    models_open: bool,
) !std.ArrayList(u8) {
    const variants: []const []const u8 = if (models_open) &.{
        "↑↓ move     tab provider     ←→ change     esc close",
        "↑↓ move  tab provider  ←→ change  esc close",
        "↑↓ move  tab provider  ←→ change  esc",
        "tab provider  ←→ change  esc",
        "tab ←→ esc",
    } else &.{
        "↑↓ move     tab category     ←→ change     esc close",
        "↑↓ move  tab category  ←→ change  esc close",
        "↑↓ move  tab category  ←→ change  esc",
        "tab category  ←→ change  esc",
        "tab ←→ esc",
    };
    return composeVariantHintRow(alloc, width, ctrl_c_pending, variants);
}

pub fn composeCompactCommandMenuHintRow(
    alloc: Allocator,
    width: u16,
    menu: render_input.CompactCommandMenuProjection,
) !std.ArrayList(u8) {
    const variants = switch (menu) {
        .statusline => [_][]const u8{
            "↑↓ move     ←→ change     esc close",
            "↑↓ move  ←→ change  esc",
            "←→ esc",
        },
        .info_panel => |panel| if (panel.overflows) [_][]const u8{
            "↑↓ scroll     esc close",
            "↑↓ scroll  esc",
            "↑↓ esc",
        } else [_][]const u8{
            "esc close",
            "esc close",
            "esc",
        },
        .workspace => [_][]const u8{
            "↑↓ move     enter use     esc close",
            "↑↓ move  enter use  esc",
            "enter esc",
        },
    };
    return composeVariantHintRow(alloc, width, false, &variants);
}

pub fn composeUsageMenuHintRow(
    alloc: Allocator,
    width: u16,
    ctrl_c_pending: bool,
    usage_menu: render_input.UsageMenuProjection,
) !std.ArrayList(u8) {
    const variants: []const []const u8 = if (!render_input.usageShowsTables(usage_menu)) &.{
        "esc close",
        "esc",
    } else if (render_input.usageCodexHasPeriods(usage_menu)) &.{
        "↑↓ move     tab period     ctrl+r refresh     esc close",
        "↑↓ move  tab period  ctrl+r  esc",
        "tab  ctrl+r  esc",
    } else if (render_input.usageIsPlan(usage_menu)) &.{
        "ctrl+r refresh     esc close",
        "ctrl+r  esc",
    } else if (usage_menu.detail) &.{
        "↑↓ move     esc back     ctrl+r refresh",
        "↑↓ move  esc back  ctrl+r",
        "↑↓  esc  ctrl+r",
    } else &.{
        "↑↓ move     tab period     enter detail     ctrl+r refresh     esc close",
        "↑↓ move  tab period  enter detail  ctrl+r  esc",
        "↑↓  enter  tab  ctrl+r  esc",
    };
    return composeVariantHintRow(alloc, width, ctrl_c_pending, variants);
}

const CatalogTabKind = enum {
    source,
    provider,
    scope,
};

fn composeCatalogMenuHintRow(
    alloc: Allocator,
    width: u16,
    ctrl_c_pending: bool,
    tab_kind: CatalogTabKind,
    state: CatalogHintState,
) !std.ArrayList(u8) {
    const variants: []const []const u8 = if (!state.has_items and !state.can_tab)
        &.{ "esc close", "esc" }
    else if (!state.has_items) switch (tab_kind) {
        .source => &.{ "tab source     esc close", "tab source  esc", "tab  esc" },
        .provider => &.{ "tab provider     esc close", "tab provider  esc", "tab  esc" },
        .scope => &.{ "tab scope     esc close", "tab scope  esc", "tab  esc" },
    } else if (!state.can_tab) switch (tab_kind) {
        .source, .provider => &catalog_use_hint_variants,
        .scope => &catalog_resume_hint_variants,
    } else switch (tab_kind) {
        .source => &catalog_source_hint_variants,
        .provider => &catalog_provider_hint_variants,
        .scope => &catalog_scope_hint_variants,
    };
    return composeVariantHintRow(alloc, width, ctrl_c_pending, variants);
}

const catalog_source_hint_variants = [_][]const u8{
    "↑↓ move     tab source     enter use     esc close",
    "↑↓ move  tab source  enter use  esc close",
    "↑↓ move  tab source  enter  esc",
    "enter use  esc close",
    "enter esc",
};
const catalog_provider_hint_variants = [_][]const u8{
    "↑↓ move     tab provider     enter use     esc close",
    "↑↓ move  tab provider  enter use  esc close",
    "↑↓ move  tab provider  enter  esc",
    "enter use  esc close",
    "enter esc",
};
const catalog_scope_hint_variants = [_][]const u8{
    "↑↓ move     tab scope     enter resume     esc close",
    "↑↓ move  tab scope  enter resume  esc close",
    "↑↓ move  tab scope  enter  esc",
    "enter resume  esc close",
    "enter esc",
};
const catalog_use_hint_variants = [_][]const u8{
    "↑↓ move     enter use     esc close",
    "↑↓ move  enter use  esc close",
    "↑↓ move  enter  esc",
    "enter use  esc close",
    "enter esc",
};
const catalog_resume_hint_variants = [_][]const u8{
    "↑↓ move     enter resume     esc close",
    "↑↓ move  enter resume  esc close",
    "↑↓ move  enter  esc",
    "enter resume  esc close",
    "enter esc",
};

pub fn composeSlashMenuHintRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    return composeVariantHintRow(alloc, width, false, &use_hint_variants);
}

test "shared menu hint draws regular-weight keys in the shortcut color and leaves actions dim" {
    const alloc = std.testing.allocator;
    const vt = @import("../../core/terminal/engine.zig");
    for ([_]u16{ 40, 56, 100 }) |width| {
        var grid = try vt.Grid.init(alloc, width, 3);
        defer grid.deinit();
        var skills = try composeSkillsMenuHintRow(alloc, width, false, .{});
        defer skills.deinit(alloc);
        var resume_hint = try composeResumeMenuHintRow(alloc, width, false);
        defer resume_hint.deinit(alloc);
        try grid.feed(ui_render.shortcut_key_style);
        try grid.feed("s" ++ ui_render.reset_style);
        try grid.feed("\x1b[2;1H");
        try grid.feed(skills.items);
        try grid.feed("\x1b[3;1H");
        try grid.feed(resume_hint.items);
        const shortcut = grid.cellAt(1, 1).?.style;
        for ([_]u16{ 2, 3 }) |line| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(alloc);
            try grid.rowTextTrimmed(line, &text);
            const tab = std.mem.find(u8, text.items, "tab ") orelse return error.TestUnexpectedResult;
            const col: u16 = @intCast(display_width.visibleWidth(text.items[0..tab]) + 1);
            const key = grid.cellAt(line, col).?;
            const action = grid.cellAt(line, col + 4).?;
            try std.testing.expectEqual(@as(u21, 't'), key.codepoint);
            try std.testing.expect(key.style.fg.eql(shortcut.fg));
            try std.testing.expect(!key.style.flags.bold);
            try std.testing.expectEqual(@as(u21, 's'), action.codepoint);
            try std.testing.expect(!action.style.flags.bold);
            try std.testing.expect(!action.style.fg.eql(shortcut.fg));
        }
    }
}

fn expectPlainMenuHint(row: []const u8, width: u16, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var grid = try @import("../../core/terminal/engine.zig").Grid.init(alloc, width, 1);
    defer grid.deinit();
    try grid.feed(row);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try grid.rowTextTrimmed(1, &text);
    try std.testing.expectEqualStrings(expected, text.items);
}

test "slash menu hint keeps navigation and selection controls width safe" {
    var wide = try composeSlashMenuHintRow(std.testing.allocator, 80);
    defer wide.deinit(std.testing.allocator);
    try expectPlainMenuHint(wide.items, 80, "↑↓ move   enter use   esc close");
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(wide.items) <= 80);

    var narrow = try composeSlashMenuHintRow(std.testing.allocator, 12);
    defer narrow.deinit(std.testing.allocator);
    try expectPlainMenuHint(narrow.items, 12, "enter esc");
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) <= 12);
}

test "slash and effort menu hints keep 'use' while it fits and reach every variant" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { width: u16, hint: []const u8 }{
        .{ .width = 31, .hint = "↑↓ move   enter use   esc close" },
        .{ .width = 30, .hint = "↑↓ move  enter use  esc close" },
        .{ .width = 29, .hint = "↑↓ move  enter use  esc close" },
        .{ .width = 28, .hint = "↑↓ move  enter use  esc" },
        .{ .width = 23, .hint = "↑↓ move  enter use  esc" },
        .{ .width = 22, .hint = "enter use  esc close" },
        .{ .width = 20, .hint = "enter use  esc close" },
        .{ .width = 19, .hint = "enter esc" },
    };
    for (cases) |case| {
        var slash = try composeSlashMenuHintRow(alloc, case.width);
        defer slash.deinit(alloc);
        var effort = try composeEffortMenuHintRow(alloc, case.width, false);
        defer effort.deinit(alloc);
        for ([_][]const u8{ slash.items, effort.items }) |row| {
            try expectPlainMenuHint(row, case.width, case.hint);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= case.width);
        }
    }
}

pub fn composeVisibleInputRows(
    alloc: Allocator,
    source: visual_layout.Source,
    window: visual_layout.VisibleWindow,
) !ComposedInputRows {
    var result = ComposedInputRows{};
    errdefer result.deinit(alloc);
    if (window.row_count == 0) return result;

    const end_row = window.first_row + window.row_count;
    var current: std.ArrayList(u8) = .empty;
    errdefer current.deinit(alloc);
    var row_started = false;
    var remaining_cells: usize = 0;
    var omitted_positive_unit = false;

    var it = visual_layout.iterator(source);
    while (it.next()) |event| switch (event) {
        .unit => |unit| {
            if (unit.row_index < window.first_row) continue;
            if (unit.row_index >= end_row) break;
            try startComposedInputRow(
                alloc,
                &current,
                source.terminal_cols,
                unit.row_index,
                unit.row_index == window.first_row and window.first_row > 0,
                &row_started,
                &remaining_cells,
            );
            try appendLayoutUnit(alloc, &current, source, unit, &remaining_cells, &omitted_positive_unit);
        },
        .row_end => |row| {
            if (row.index < window.first_row) continue;
            if (row.index >= end_row) break;
            try startComposedInputRow(
                alloc,
                &current,
                source.terminal_cols,
                row.index,
                row.index == window.first_row and window.first_row > 0,
                &row_started,
                &remaining_cells,
            );
            try finishComposedInputRow(alloc, &current, source.terminal_cols);
            try result.rows.append(alloc, current);
            current = .empty;
            row_started = false;
            remaining_cells = 0;
            omitted_positive_unit = false;
            if (row.index + 1 >= end_row) break;
        },
    };

    return result;
}

pub fn appendInlineCompletionSuffix(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    width: u16,
    suffix: []const u8,
) !void {
    if (suffix.len == 0) return;
    const used_cells = display_width.visibleWidthIgnoringAnsi(row.items);
    if (used_cells >= @as(usize, width)) return;

    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendClipped(
        alloc,
        row,
        suffix,
        @intCast(@as(usize, width) - used_cells),
    );
    try row.appendSlice(alloc, ui_render.reset_style);
}

fn startComposedInputRow(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    width: u16,
    row_index: usize,
    hidden_above: bool,
    started: *bool,
    remaining_cells: *usize,
) !void {
    if (started.*) return;
    started.* = true;
    const prefix = visual_layout.inputPrefix(row_index);
    try row.appendSlice(alloc, ui_render.hint_style);
    try row_text.appendClipped(alloc, row, if (hidden_above) "┃↑" else "┃", width);
    try row.appendSlice(alloc, ui_render.reset_style);
    if (!hidden_above and width > 1) try row_text.appendClipped(alloc, row, " ", width - 1);
    const width_usize: usize = width;
    remaining_cells.* = if (width_usize > prefix.cell_width) width_usize - prefix.cell_width else 0;
}

fn appendLayoutUnit(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    source: visual_layout.Source,
    unit: visual_layout.Unit,
    remaining_cells: *usize,
    omitted_positive_unit: *bool,
) !void {
    if (remaining_cells.* == 0) return;

    const selected = if (source.selection) |selection|
        unit.raw_start < selection.end and unit.raw_end > selection.start
    else
        false;
    if (selected) try row.appendSlice(alloc, "\x1b[7m");
    try appendLayoutUnitContent(
        alloc,
        row,
        source,
        unit,
        remaining_cells,
        omitted_positive_unit,
    );
    if (selected) {
        try row.appendSlice(alloc, ui_render.reset_style);
    }
}

fn appendLayoutUnitContent(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    source: visual_layout.Source,
    unit: visual_layout.Unit,
    remaining_cells: *usize,
    omitted_positive_unit: *bool,
) !void {
    switch (unit.kind) {
        .text => {
            if (unit.cell_width == 0) {
                if (!omitted_positive_unit.*) try text_utils.appendWithoutControls(alloc, row, source.input[unit.raw_start..unit.raw_end]);
                return;
            }
            if (unit.cell_width <= remaining_cells.*) {
                try text_utils.appendWithoutControls(alloc, row, source.input[unit.raw_start..unit.raw_end]);
                remaining_cells.* -= unit.cell_width;
                omitted_positive_unit.* = false;
            } else {
                omitted_positive_unit.* = true;
            }
        },
        .paste_placeholder => {
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            try row_text.appendClipped(
                alloc,
                row,
                source.input[unit.raw_start..unit.raw_end],
                @intCast(@min(emit_cells, std.math.maxInt(u16))),
            );
            remaining_cells.* -= emit_cells;
            omitted_positive_unit.* = emit_cells < unit.cell_width;
        },
        .tab => {
            if (unit.cell_width == 0) return;
            if (unit.cell_width <= remaining_cells.*) {
                try row.appendNTimes(alloc, ' ', unit.cell_width);
                remaining_cells.* -= unit.cell_width;
                omitted_positive_unit.* = false;
            } else {
                omitted_positive_unit.* = true;
            }
        },
        .skill_token => |token_index| {
            const token = source.skill_tokens[token_index];
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            if (emit_cells == 0) {
                omitted_positive_unit.* = unit.cell_width > 0;
                return;
            }
            try row.appendSlice(alloc, ui_render.tag_style);
            try row_text.appendClipped(alloc, row, token.name, @intCast(@min(emit_cells, std.math.maxInt(u16))));
            try row.appendSlice(alloc, ui_render.reset_style);
            remaining_cells.* -= emit_cells;
            omitted_positive_unit.* = unit.cell_width > emit_cells;
        },
        .image_badge => |badge| {
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            if (emit_cells == 0) {
                omitted_positive_unit.* = unit.cell_width > 0;
                return;
            }
            var writer = std.Io.Writer.Allocating.fromArrayList(alloc, row);
            // The writer holds the row's bytes, so a write that fails gives
            // them back.
            errdefer row.* = writer.toArrayList();
            const attachment = source.images[badge.attachment_index];
            try image_attachments.writeImageBadgeClipped(&writer.writer, attachment.id, attachment.path, emit_cells);
            row.* = writer.toArrayList();
            remaining_cells.* -= emit_cells;
            omitted_positive_unit.* = unit.cell_width > emit_cells;
        },
    }
}

fn finishComposedInputRow(alloc: Allocator, row: *std.ArrayList(u8), width: u16) !void {
    if (display_width.visibleWidthIgnoringAnsi(row.items) < @as(usize, width)) try row.appendSlice(alloc, "\x1b[K");
}

const input_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .presentation_category = .model, .has_args = true },
    .{ .kind = .resume_session, .command = "/resume", .help_entry = "/resume", .completion_description = "resume a session", .presentation_category = .session },
};
const input_test_slash_registry = command_specs.SlashRegistry.fromSpecs(input_test_slash_specs[0..]);

fn testRenderContext(input: *const InputRuntime) RenderContext {
    return .{
        .slash_registry = input_test_slash_registry,
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

test "composer badge labels a later-turn image with its own id" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast("/tmp/two.png"), .media_type = @constCast("image/png") },
    };
    const image_tokens = [_]visual_layout.ImageTokenSpan{.{
        .id = 2,
        .span = .{ .raw_start = 0, .raw_end = "[Image #2]".len },
    }};
    const source = visual_layout.Source{
        .input = "[Image #2]",
        .cursor = "[Image #2]".len,
        .terminal_cols = 40,
        .images = &images,
        .image_tokens = &image_tokens,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 4);
    var composed = try composeVisibleInputRows(alloc, source, window);
    defer composed.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), composed.rows.items.len);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "[Image 2]") != null);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "[Image 1]") == null);
}

test "composer rows that run out of memory while an image badge grows are freed" {
    // The badge hands the row to a writer, and a failed write must not leave
    // the writer holding the row's bytes.
    const path = "/tmp/" ++ text_utils.repeat("p", 300) ++ ".png";
    const images = [_]types.ImageAttachment{
        .{ .id = 2, .path = @constCast(path), .media_type = @constCast("image/png") },
    };
    const input = "before the badge [Image #2]";
    const image_tokens = [_]visual_layout.ImageTokenSpan{.{
        .id = 2,
        .span = .{ .raw_start = "before the badge ".len, .raw_end = input.len },
    }};
    const source = visual_layout.Source{
        .input = input,
        .cursor = input.len,
        .terminal_cols = 80,
        .images = &images,
        .image_tokens = &image_tokens,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 4);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        if (composeVisibleInputRows(failing.allocator(), source, window)) |composed| {
            var rows = composed;
            rows.deinit(failing.allocator());
        } else |err| {
            const any: anyerror = err;
            if (any != error.OutOfMemory and any != error.WriteFailed) return err;
        }
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(fail_index > 2);
}

test "composer skill token shows only its name" {
    const alloc = std.testing.allocator;
    const skill_tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = 0,
        .raw_end = "$review".len,
        .name = "review",
        .path = "/tmp/review",
        .display_source = .workspace_agents,
    }};
    const source = visual_layout.Source{
        .input = "$review",
        .cursor = "$review".len,
        .terminal_cols = 40,
        .skill_tokens = &skill_tokens,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
    var composed = try composeVisibleInputRows(alloc, source, window);
    defer composed.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), composed.rows.items.len);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "review") != null);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "workspace .codex") == null);
}

test "composer rows draw no control codepoint from the draft" {
    const alloc = std.testing.allocator;
    const source = visual_layout.Source{
        .input = "pre\u{85}post\u{9b}31m o\u{80}k \xff!",
        .cursor = 0,
        .terminal_cols = 60,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
    var composed = try composeVisibleInputRows(alloc, source, window);
    defer composed.deinit(alloc);
    const row = composed.rows.items[0].items;
    for ([_][]const u8{ "\u{85}", "\u{9b}", "\u{80}", "\xff" }) |unsafe| {
        try std.testing.expect(std.mem.find(u8, row, unsafe) == null);
    }
    try std.testing.expect(std.mem.find(u8, row, "prepost31m ok \u{fffd}!") != null);
}

test "composer rows cut at a narrow width or painted as a selection draw no control codepoint" {
    const alloc = std.testing.allocator;
    const input = "ab\u{85}漢\u{9b}漢\u{80}c d";
    for ([_]u16{ 4, 5, 7, 40 }) |cols| {
        for ([_]?visual_layout.RawRange{ null, .{ .start = 1, .end = input.len - 1 } }) |selection| {
            const source = visual_layout.Source{
                .input = input,
                .cursor = 0,
                .terminal_cols = cols,
                .selection = selection,
            };
            const summary = visual_layout.summarize(source, null);
            const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, summary.total_rows);
            var composed = try composeVisibleInputRows(alloc, source, window);
            defer composed.deinit(alloc);
            for (composed.rows.items) |row| {
                for ([_][]const u8{ "\u{85}", "\u{9b}", "\u{80}" }) |control| {
                    try std.testing.expect(std.mem.find(u8, row.items, control) == null);
                }
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= cols);
            }
        }
    }
}

test "composeVisibleInputRows avoids clear-to-eol after full-width input" {
    const alloc = std.testing.allocator;

    const full_source = visual_layout.Source{
        .input = "12345",
        .cursor = 5,
        .terminal_cols = 7,
    };
    const full_summary = visual_layout.summarize(full_source, null);
    const full_window = visual_layout.visibleWindow(full_summary.cursor.row_index, full_summary.total_rows, 1);
    var full = try composeVisibleInputRows(alloc, full_source, full_window);
    defer full.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), full.rows.items.len);
    try std.testing.expect(std.mem.find(u8, full.rows.items[0].items, "\x1b[K") == null);

    const short_source = visual_layout.Source{
        .input = "1234",
        .cursor = 4,
        .terminal_cols = 7,
    };
    const short_summary = visual_layout.summarize(short_source, null);
    const short_window = visual_layout.visibleWindow(short_summary.cursor.row_index, short_summary.total_rows, 1);
    var short = try composeVisibleInputRows(alloc, short_source, short_window);
    defer short.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), short.rows.items.len);
    try std.testing.expect(std.mem.find(u8, short.rows.items[0].items, "\x1b[K") != null);
}

test "composeVisibleInputRows paints selected input without changing visible width" {
    const alloc = std.testing.allocator;
    const source = visual_layout.Source{
        .input = "alpha beta",
        .cursor = "alpha".len,
        .terminal_cols = 20,
        .selection = .{ .start = 0, .end = "alpha".len },
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);

    var plain_rows = try composeVisibleInputRows(alloc, .{ .input = source.input, .cursor = source.cursor, .terminal_cols = source.terminal_cols }, window);
    defer plain_rows.deinit(alloc);

    var rows = try composeVisibleInputRows(alloc, source, window);
    defer rows.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, rows.rows.items[0].items, "\x1b[7ma") != null);
    try std.testing.expect(std.mem.find(u8, rows.rows.items[0].items, "\x1b[0m ") != null);
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(plain_rows.rows.items[0].items),
        display_width.visibleWidthIgnoringAnsi(rows.rows.items[0].items),
    );
}

test "inline completion suffix uses dim style and clips to the current row" {
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, "❯ explain $man\x1b[K");
    const used = display_width.visibleWidthIgnoringAnsi(row.items);

    try appendInlineCompletionSuffix(
        alloc,
        &row,
        @intCast(used + 4),
        "aged-menu",
    );

    try std.testing.expect(std.mem.find(u8, row.items, ui_render.dim_style) != null);
    try std.testing.expect(std.mem.find(u8, row.items, "aged") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "aged-") == null);
    try std.testing.expectEqual(used + 4, display_width.visibleWidthIgnoringAnsi(row.items));

    var full_row: std.ArrayList(u8) = .empty;
    defer full_row.deinit(alloc);
    try full_row.appendSlice(alloc, "❯ x $man");
    const full_width: u16 = @intCast(display_width.visibleWidthIgnoringAnsi(full_row.items));
    try appendInlineCompletionSuffix(
        alloc,
        &full_row,
        full_width,
        "aged-menu",
    );
    try std.testing.expect(std.mem.find(u8, full_row.items, ui_render.dim_style) == null);
    try std.testing.expect(std.mem.find(u8, full_row.items, "aged") == null);
}

test "clipped composer row marks hidden input above" {
    const alloc = std.testing.allocator;
    const input = "first line\nsecond line";
    const source = visual_layout.Source{
        .input = input,
        .cursor = input.len,
        .terminal_cols = 40,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
    var composed = try composeVisibleInputRows(alloc, source, window);
    defer composed.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), window.first_row);
    try std.testing.expectEqual(@as(usize, 1), composed.rows.items.len);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "┃↑") != null);
    try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "second line") != null);
    try std.testing.expectEqual(@as(u16, 14), visual_layout.terminalColumn(summary.cursor, source.terminal_cols));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(composed.rows.items[0].items) <= source.terminal_cols);
}

test "trailing empty clipped composer row remains visibly nonempty" {
    const alloc = std.testing.allocator;
    const input = "first line\nsecond line\n";
    const source = visual_layout.Source{
        .input = input,
        .cursor = input.len,
        .terminal_cols = 40,
    };
    const summary = visual_layout.summarize(source, null);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
    var rows = try composeVisibleInputRows(alloc, source, window);
    defer rows.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), window.first_row);
    try std.testing.expectEqual(@as(u16, 3), visual_layout.terminalColumn(summary.cursor, source.terminal_cols));
    try std.testing.expect(std.mem.find(u8, rows.rows.items[0].items, "┃↑") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(rows.rows.items[0].items) <= source.terminal_cols);
}

test "footer raw input row composition matches hard newlines and soft wraps" {
    const alloc = std.testing.allocator;
    var hard_input = InputRuntime{};
    defer hard_input.deinit(alloc);
    try hard_input.edit_state.input.appendSlice(alloc, "abcd\nefgh");
    hard_input.edit_state.cursor = hard_input.edit_state.input.items.len;

    var soft_input = InputRuntime{};
    defer soft_input.deinit(alloc);
    try soft_input.edit_state.input.appendSlice(alloc, "abcdefgh");
    soft_input.edit_state.cursor = soft_input.edit_state.input.items.len;

    const hard = measureRawInputGeometry(testRenderContext(&hard_input), 6, 20, true, false, false, false);
    const soft = measureRawInputGeometry(testRenderContext(&soft_input), 6, 20, true, false, false, false);
    try std.testing.expectEqual(@as(u16, 2), hard.total_lines);
    try std.testing.expectEqual(hard.total_lines, soft.total_lines);
}

test "footer tabs are modeled spaces and anchors use modeled columns" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "\t/model");
    input.edit_state.cursor = 1;
    var ctx = testRenderContext(&input);
    ctx.model_query_active = true;
    ctx.model_completion_anchor = 1;
    // The tab consumes 6 cells, leaving 4 on row 0; "/model" (6 cells) word
    // wraps whole onto row 1, so the anchor projects to column 3.
    const geometry = measureRawInputGeometry(ctx, 10, 20, true, false, true, false);
    try std.testing.expectEqual(@as(u16, 3), geometry.picker_start_col);
}

test "footer raw geometry windows capped input around the cursor" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, text_utils.repeat("x", 5000));
    input.edit_state.cursor = input.edit_state.input.items.len;
    const geometry = measureRawInputGeometry(testRenderContext(&input), 80, 8, true, false, false, false);
    try std.testing.expect(geometry.summary.total_rows > geometry.window.row_count);
    try std.testing.expect(geometry.window.first_row <= geometry.summary.cursor.row_index);
    try std.testing.expect(geometry.summary.cursor.row_index < geometry.window.first_row + geometry.window.row_count);
    try std.testing.expectEqual(geometry.window.row_count, geometry.total_lines);
}

test "footer image badges wrap atomically and close clipped OSC output" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 5, .path = @constCast("/tmp/five.png"), .media_type = @constCast("image/png") },
    };
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "a[Image #5]");
    try input.entities.image_tokens.append(alloc, .{
        .id = 5,
        .span = .{ .raw_start = "a".len, .raw_end = "a[Image #5]".len },
    });
    input.edit_state.cursor = input.edit_state.input.items.len;
    var ctx = testRenderContext(&input);
    ctx.pending_images = &images;
    ctx.file_query_active = true;
    ctx.file_completion_anchor = "a[Image #5]".len;

    const geometry = measureRawInputGeometry(ctx, 10, 20, true, false, false, true);
    try std.testing.expect(geometry.summary.total_rows > 1);
    try std.testing.expect(geometry.picker_start_col > 1);
}

test "footer unknown and overflowing placeholders stay literal" {
    const alloc = std.testing.allocator;
    const text = "[Image #6] [Image #999999999999999999999999999999999999]";
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, text);
    input.edit_state.cursor = input.edit_state.input.items.len;

    const geometry = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expectEqual(text.len, geometry.summary.cursor.raw_offset);
    try std.testing.expectEqual(@as(u16, 1), geometry.picker_start_col);
}

test "footer picker anchors project raw offsets before inside and after badges" {
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{
        .{ .id = 5, .path = @constCast("/tmp/five.png"), .media_type = @constCast("image/png") },
    };
    const input_text = "[Image #5] suffix";

    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, input_text);
    try input.entities.image_tokens.append(alloc, .{
        .id = 5,
        .span = .{ .raw_start = 0, .raw_end = "[Image #5]".len },
    });
    input.edit_state.cursor = "[Image #5]".len;
    var ctx = testRenderContext(&input);
    ctx.pending_images = &images;
    ctx.file_query_active = true;

    ctx.file_completion_anchor = 0;
    try std.testing.expectEqual(@as(u16, 3), measureRawInputGeometry(ctx, 80, 20, true, false, false, true).picker_start_col);
    ctx.file_completion_anchor = 3;
    try std.testing.expectEqual(@as(u16, 3), measureRawInputGeometry(ctx, 80, 20, true, false, false, true).picker_start_col);
    ctx.file_completion_anchor = "[Image #5]".len;
    try std.testing.expectEqual(@as(u16, 12), measureRawInputGeometry(ctx, 80, 20, true, false, false, true).picker_start_col);
}

test "footer model and file anchors on earlier soft rows project to cursor row start" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "abcdef");
    input.edit_state.cursor = 5;
    var ctx = testRenderContext(&input);
    ctx.model_query_active = true;
    ctx.model_completion_anchor = 1;
    try std.testing.expectEqual(@as(u16, 3), measureRawInputGeometry(ctx, 5, 20, true, false, true, false).picker_start_col);

    ctx.model_query_active = false;
    ctx.file_query_active = true;
    ctx.file_completion_anchor = 1;
    try std.testing.expectEqual(@as(u16, 3), measureRawInputGeometry(ctx, 5, 20, true, false, false, true).picker_start_col);
}

test "footer slash anchor contract handles top level and argument completions" {
    const alloc = std.testing.allocator;
    inline for (.{ "/", "/mo", "  /mo" }) |text| {
        var input = InputRuntime{};
        defer input.deinit(alloc);
        try input.edit_state.input.appendSlice(alloc, text);
        input.edit_state.cursor = input.edit_state.input.items.len;
        const geometry = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
        try std.testing.expect(geometry.summary.anchor == null);
        try std.testing.expectEqual(@as(u16, 1), geometry.picker_start_col);
    }

    var arg = InputRuntime{};
    defer arg.deinit(alloc);
    try arg.edit_state.input.appendSlice(alloc, "  /permissions ");
    arg.edit_state.cursor = arg.edit_state.input.items.len;
    const arg_geometry = measureRawInputGeometry(testRenderContext(&arg), 80, 20, true, false, false, false);
    try std.testing.expectEqual(@as(usize, 2 + "/permissions ".len), arg_geometry.summary.anchor.?.raw_offset);
    try std.testing.expectEqual(@as(usize, 2 + "/permissions ".len), arg_geometry.summary.anchor.?.content_column);
    try std.testing.expectEqual(@as(u16, 3 + 2 + "/permissions ".len), arg_geometry.picker_start_col);
}

test "footer slash completion remains active across capped input rows" {
    const alloc = std.testing.allocator;
    try std.testing.expect(command_specs.slashCompletionCount(input_test_slash_registry, "/mo") > 0);
    var suppressed = InputRuntime{};
    defer suppressed.deinit(alloc);
    try suppressed.edit_state.input.appendSlice(alloc, "/mo");
    suppressed.edit_state.cursor = suppressed.edit_state.input.items.len;
    try std.testing.expect(slashCompletionPickerCount(testRenderContext(&suppressed), false, false, false) > 0);

    var roomy = InputRuntime{};
    defer roomy.deinit(alloc);
    try roomy.edit_state.input.appendSlice(alloc, "       /mo");
    roomy.edit_state.cursor = roomy.edit_state.input.items.len;
    const roomy_geometry = measureRawInputGeometry(testRenderContext(&roomy), 8, 10, true, false, false, false);
    try std.testing.expect(roomy_geometry.input_extra > 0);
    try std.testing.expect(roomy_geometry.show_slash_query);
    try std.testing.expect(roomy_geometry.slash_completion_count > 0);

    const capped = cappedInputRows(3, 4, true);
    try std.testing.expectEqual(@as(usize, 1), capped.row_limit);
    try std.testing.expectEqual(@as(u16, 1), capped.total_lines);
    try std.testing.expectEqual(@as(u16, 0), capped.input_extra);

    const tiny_geometry = measureRawInputGeometry(testRenderContext(&roomy), 8, 4, true, false, false, false);
    try std.testing.expect(tiny_geometry.show_slash_query);
    try std.testing.expect(tiny_geometry.slash_completion_count > 0);
}

test "footer slash completion follows candidate visibility transitions" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    try input.textReplacementState().replace(alloc, "/mo");
    const matching = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expect(matching.show_slash_query);
    try std.testing.expect(matching.slash_completion_count > 0);

    try input.textReplacementState().replace(alloc, "/mozzzzz");
    const no_match = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expect(!no_match.show_slash_query);
    try std.testing.expectEqual(@as(usize, 0), no_match.slash_completion_count);

    try input.textReplacementState().replace(alloc, "/mo");
    const restored = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expect(restored.show_slash_query);
    try std.testing.expect(restored.slash_completion_count > 0);
}

test "footer slash completion preserves command argument ownership" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    try input.textReplacementState().replace(alloc, "/resume ");
    const no_args = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expect(!no_args.show_slash_query);
    try std.testing.expectEqual(@as(usize, 0), no_args.slash_completion_count);

    try input.textReplacementState().replace(alloc, "/permissions ");
    const arguments = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expect(arguments.show_slash_query);
    try std.testing.expectEqual(@as(usize, 6), arguments.slash_completion_count);
}

test "footer slash completion opens after multiline whitespace" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.textReplacementState().replace(alloc, "\n   /");

    const geometry = measureRawInputGeometry(testRenderContext(&input), 72, 12, true, false, false, false);
    try std.testing.expectEqual(@as(u16, 1), geometry.input_extra);
    try std.testing.expect(geometry.show_slash_query);
    try std.testing.expect(geometry.slash_completion_count > 0);
}

test "footer slash completion projection honors dismissed input state" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/mo");
    input.edit_state.cursor = input.edit_state.input.items.len;

    try std.testing.expect(slashCompletionPickerCount(testRenderContext(&input), false, false, false) > 0);
    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionPickerCount(testRenderContext(&input), false, false, false));

    const geometry = measureRawInputGeometry(testRenderContext(&input), 80, 20, true, false, false, false);
    try std.testing.expectEqual(@as(usize, 0), geometry.slash_completion_count);
    try std.testing.expect(!geometry.show_slash_query);
    try std.testing.expectEqualStrings("/mo", input.edit_state.input.items);
}

test "footer does not reinterpret dismissed model or file input as slash completion" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    try input.textReplacementState().replace(alloc, "/model ");
    input.picker.dismissInlinePicker(&input.edit_state, .model);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionPickerCount(testRenderContext(&input), false, false, false));

    try input.textReplacementState().replace(alloc, "/help @src");
    input.picker.dismissInlinePicker(&input.edit_state, .file);
    try std.testing.expectEqual(@as(usize, 0), slashCompletionPickerCount(testRenderContext(&input), false, false, false));
}

test "footer suppresses slash rows for streaming model-shaped input" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "model-helper",
        .description = "model helper",
        .path = "/tmp/model-helper/SKILL.md",
        .source = .global_fx,
    }};

    for ([_][]const u8{ "/model", "/model " }) |text| {
        var input = InputRuntime{};
        defer input.deinit(alloc);
        try input.edit_state.input.appendSlice(alloc, text);
        input.edit_state.cursor = input.edit_state.input.items.len;

        var ctx = testRenderContext(&input);
        ctx.skills_menu = .{ .items = &skills };
        ctx.stream = .{ .active = true };

        try std.testing.expectEqual(@as(usize, 0), slashCompletionPickerCount(ctx, false, false, false));
        const geometry = measureRawInputGeometry(ctx, 80, 20, true, false, false, false);
        try std.testing.expectEqual(@as(usize, 0), geometry.slash_completion_count);
        try std.testing.expect(!geometry.show_slash_query);
    }

    var generic = InputRuntime{};
    defer generic.deinit(alloc);
    try generic.edit_state.input.appendSlice(alloc, "/mo");
    generic.edit_state.cursor = generic.edit_state.input.items.len;
    var generic_ctx = testRenderContext(&generic);
    generic_ctx.skills_menu = .{ .items = &skills };
    generic_ctx.stream = .{ .active = true };
    try std.testing.expect(slashCompletionPickerCount(generic_ctx, false, false, false) > 0);
}

// The hint row reads its left text only up to its columns to see whether it
// fits, so a long hint costs a frame no more than a short one (R2.1).
test "the hint row reads its left text only up to the columns it has" {
    const alloc = std.testing.allocator;
    var reads: [2][2]usize = undefined;
    for ([_]usize{ 60, 600 }, 0..) |words, index| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (0..words) |_| try text.appendSlice(alloc, "word ");
        // The cut of a hint too wide for its columns.
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        var before = display_width.unitReadsForTest();
        try appendHintCut(alloc, &row, text.items, 20, "");
        reads[index][0] = display_width.unitReadsForTest() - before;
        try std.testing.expect(std.mem.endsWith(u8, row.items, "\u{2026}"));
        // The split of the row between that hint and the danger banner on its right.
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var beside: [256]u8 = undefined;
        before = display_width.unitReadsForTest();
        const layout = layoutHintRow(false, testRenderContext(&input), text.items, false, .{ .text = "warn", .kind = .danger, .red = true }, 40, &beside);
        reads[index][1] = display_width.unitReadsForTest() - before;
        try std.testing.expect(layout.right_shown and layout.left_cut);
    }
    errdefer std.debug.print("reads for 60 words {any}, for 600 {any}\n", .{ reads[0], reads[1] });
    try std.testing.expectEqual(reads[0], reads[1]);
}

test "compose hint row prioritizes the armed interrupt hint and shrinks it on narrow widths" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var ctx = testRenderContext(&input);
    ctx.esc_interrupt_armed = true;
    ctx.esc_clear_armed = true;
    ctx.danger_status = "danger";
    ctx.danger_status_compact = "danger";

    var wide = try composeHintRow(alloc, false, ctx, .hidden, 96);
    defer wide.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, wide.items, "esc again to interrupt") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "esc again to clear") == null);
    try std.testing.expect(std.mem.find(u8, wide.items, "danger") == null);

    // Narrow widths fall back to compact variants instead of dropping the cue.
    // The test context left hint is "ask · gpt-5.1" (13 columns).
    var compact = try composeHintRow(alloc, false, ctx, .hidden, 32);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.items, "again, interrupt") != null);

    var narrowest = try composeHintRow(alloc, false, ctx, .hidden, 18);
    defer narrowest.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrowest.items, "again, interrupt") != null);

    ctx.esc_interrupt_armed = false;
    var clear_only = try composeHintRow(alloc, false, ctx, .hidden, 96);
    defer clear_only.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, clear_only.items, "esc again to clear") != null);
}

test "compose hint row carries the Ultrafast marker projection" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "openai/gpt-6-astra",
        .effort = types.ReasoningEffort.literal("xhigh"),
        .model_supports_effort = true,
        .statusline = .{ .ultrafast_indicator_active = true },
        .input = &input,
    };
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, row.items, "gpt-6-astra · xhigh · \x1b[38;2;255;204;0m⚡︎") != null);
}

test "compose hint row keeps model in left hint text" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .fast_indicator_active = true,
        .input = &input,
    };

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 32);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, row.items, ui_render.statusline_style));
    try std.testing.expect(std.mem.find(u8, row.items, "gpt-5.1 · ⚡︎") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[14G") == null);
}

test "compose hint row replaces model status with setup navigation" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.auth_picker = .{
        .active = true,
        .available_sources = .empty,
        .selected_choice = .{ .action = .connections },
        .active_source = null,
        .include_skip = false,
    };

    var root = try composeHintRow(std.testing.allocator, false, ctx, .shown, 96);
    defer root.deinit(std.testing.allocator);
    try expectPlainMenuHint(root.items, 96, "↑↓ move   enter open   esc close");
    try std.testing.expect(std.mem.find(u8, root.items, "gpt-5.1") == null);

    // A picker that the footer does not draw keeps the model status.
    var hidden = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 96);
    defer hidden.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, hidden.items, "↑↓ move") == null);
    try std.testing.expect(std.mem.find(u8, hidden.items, "gpt-5.1") != null);

    ctx.auth_picker.stage = .connections;
    ctx.auth_picker.selected_choice = .{ .action = .login };
    var child = try composeHintRow(std.testing.allocator, false, ctx, .shown, 96);
    defer child.deinit(std.testing.allocator);
    try expectPlainMenuHint(child.items, 96, "↑↓ move   enter open   esc back");

    ctx.auth_picker.stage = .root;
    ctx.auth_picker.include_skip = true;
    var onboarding = try composeHintRow(std.testing.allocator, false, ctx, .shown, 96);
    defer onboarding.deinit(std.testing.allocator);
    try expectPlainMenuHint(onboarding.items, 96, "↑↓ move   enter open   esc dismiss");
}

test "compose hint row replaces model status with subscription sign-in controls" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        source: credentials.Source,
        manual_code_visible: bool,
        expected: []const u8,
    }{
        .{
            .source = .chatgpt_subscription,
            .manual_code_visible = false,
            .expected = "enter open   esc cancel",
        },
        .{
            .source = .grok_subscription,
            .manual_code_visible = false,
            .expected = "enter open   tab enter code   esc cancel",
        },
        .{
            .source = .grok_subscription,
            .manual_code_visible = true,
            .expected = "enter submit   tab show browser   esc cancel",
        },
        .{
            .source = .google_subscription,
            .manual_code_visible = false,
            .expected = "enter open   tab paste url   esc cancel",
        },
        .{
            .source = .google_subscription,
            .manual_code_visible = true,
            .expected = "enter submit url   tab show browser   esc cancel",
        },
    };

    for (cases) |case| {
        var input = InputRuntime{};
        defer input.deinit(alloc);
        var ctx = testRenderContext(&input);
        ctx.model = "model-status-sentinel";
        ctx.auth_picker = .{
            .active = true,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
            .stage = .sign_in,
            .sign_in_source = case.source,
            .sign_in_code_visible = case.manual_code_visible,
        };

        var row = try composeHintRow(alloc, false, ctx, .shown, 80);
        defer row.deinit(alloc);
        try expectPlainMenuHint(row.items, 80, case.expected);
        try std.testing.expect(std.mem.find(u8, row.items, "model-status-sentinel") == null);
    }
}

test "compose hint row keeps configured fast mode visible" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .fast_indicator_active = true,
        .input = &input,
    };

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 96);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "gpt-5.1 · ⚡︎") != null);
}

test "compose hint row does not advertise background terminals" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.shimmer_pos = 1;

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 96);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "gpt-5.1") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "background (") == null);
}

test "compose hint row right-aligns upgrade status" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .upgrade_status = "update ready: ctrl+g to reload",
        .statusline = .{
            .workspace_label = "/a/long/workspace/path/that/uses/the/statusline-tail",
        },
        .input = &input,
    };

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 48);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "gpt-5.1") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "update ready: ctrl+g to reload") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[19G") != null);
}

test "compose hint row right-aligns upgrade status after styled auto mode" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);

    const ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "openai/gpt-4o",
        .permission_mode = .auto,
        .upgrade_status = "update ready: ctrl+g to reload",
        .input = &input,
    };

    ui_render.initTheme(false, null);
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 56);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "auto") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "gpt-4o") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "update ready: ctrl+g to reload") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[27G") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 56);
}

/// Returns the text a hint row paints before it moves to its right-side
/// text, without styles, written into `buf`.
fn hintRowLeftText(row: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(row, i);
            if (row[end - 1] == 'G') break;
            i = end;
            continue;
        }
        buf[len] = row[i];
        len += 1;
        i += 1;
    }
    return buf[0..len];
}

/// Returns the column a hint row moves to for its right-side text, or null
/// when the row has no right-side text.
fn hintRowRightColumn(row: []const u8) ?usize {
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(row, i);
            if (row[end - 1] == 'G') return std.fmt.parseInt(usize, row[i + 2 .. end - 1], 10) catch null;
            i = end;
            continue;
        }
        i += 1;
    }
    return null;
}

test "compose hint row drops the permission label before it cuts the model for a status" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.permission_mode = .auto;
    ctx.upgrade_status = "update ready: ctrl+g to reload";

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 40);
    defer row.deinit(std.testing.allocator);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("gpt-5.1", hintRowLeftText(row.items, &buf));
    try std.testing.expectEqual(@as(?usize, 11), hintRowRightColumn(row.items));
    try std.testing.expect(std.mem.find(u8, row.items, "update ready: ctrl+g to reload") != null);
}

test "compose hint row ends a model name cut for a status in an ellipsis" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.model = "openai/gpt-6-astra";
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var buf: [256]u8 = undefined;

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 40);
    defer row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gpt-6-as…", hintRowLeftText(row.items, &buf));
    try std.testing.expectEqual(@as(?usize, 11), hintRowRightColumn(row.items));

    var narrower = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 39);
    defer narrower.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gpt-6-a…", hintRowLeftText(narrower.items, &buf));
    try std.testing.expectEqual(@as(?usize, 10), hintRowRightColumn(narrower.items));
}

test "compose hint row hides a status that leaves the model fewer than eight columns" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var buf: [256]u8 = undefined;

    // Seven columns hold "gpt-5.1" whole, so the status stays.
    var whole = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 38);
    defer whole.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gpt-5.1", hintRowLeftText(whole.items, &buf));
    try std.testing.expectEqual(@as(?usize, 9), hintRowRightColumn(whole.items));

    for ([_]u16{ 37, 32 }) |width| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("ask · gpt-5.1", hintRowLeftText(row.items, &buf));
        try std.testing.expectEqual(@as(?usize, null), hintRowRightColumn(row.items));
        try std.testing.expect(std.mem.find(u8, row.items, "update ready") == null);
    }

    ctx.model = "openai/gpt-6-astra";
    var long_model = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 38);
    defer long_model.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ask · gpt-6-astra", hintRowLeftText(long_model.items, &buf));
    try std.testing.expect(std.mem.find(u8, long_model.items, "update ready") == null);
}

test "compose hint row keeps the red warning and the esc cue beside a cut model" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var buf: [256]u8 = undefined;

    var danger_ctx = testRenderContext(&input);
    danger_ctx.permission_mode = .yolo;
    danger_ctx.danger_status = "Full access enabled: fx permission checks disabled";
    danger_ctx.danger_status_compact = "Full access";

    var danger = try composeHintRow(std.testing.allocator, false, danger_ctx, .hidden, 60);
    defer danger.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gpt-5.1", hintRowLeftText(danger.items, &buf));
    try std.testing.expectEqual(@as(?usize, 11), hintRowRightColumn(danger.items));
    try std.testing.expect(std.mem.find(u8, danger.items, danger_ctx.danger_status) != null);

    // The warning never gives way, even when it leaves one column.
    var tight = try composeHintRow(std.testing.allocator, false, danger_ctx, .hidden, 52);
    defer tight.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("…", hintRowLeftText(tight.items, &buf));
    try std.testing.expectEqual(@as(?usize, 3), hintRowRightColumn(tight.items));
    try std.testing.expect(std.mem.find(u8, tight.items, danger_ctx.danger_status) != null);

    var cue_ctx = testRenderContext(&input);
    cue_ctx.esc_clear_armed = true;
    var cue = try composeHintRow(std.testing.allocator, false, cue_ctx, .hidden, 24);
    defer cue.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gpt-…", hintRowLeftText(cue.items, &buf));
    try std.testing.expectEqual(@as(?usize, 7), hintRowRightColumn(cue.items));
    try std.testing.expect(std.mem.find(u8, cue.items, "esc again to clear") != null);
}

test "compose hint row gives the red warning and the esc cue a row they exactly fill" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var buf: [256]u8 = undefined;

    var cue_ctx = testRenderContext(&input);
    cue_ctx.esc_clear_armed = true;
    var cue = try composeHintRow(std.testing.allocator, false, cue_ctx, .hidden, 18);
    defer cue.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", hintRowLeftText(cue.items, &buf));
    try std.testing.expectEqual(@as(?usize, 1), hintRowRightColumn(cue.items));
    try std.testing.expect(std.mem.find(u8, cue.items, "esc again to clear") != null);

    var danger_ctx = testRenderContext(&input);
    danger_ctx.danger_status = "Full access enabled: fx permission checks disabled";
    var danger = try composeHintRow(std.testing.allocator, false, danger_ctx, .hidden, 50);
    defer danger.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", hintRowLeftText(danger.items, &buf));
    try std.testing.expectEqual(@as(?usize, 1), hintRowRightColumn(danger.items));
    try std.testing.expect(std.mem.find(u8, danger.items, danger_ctx.danger_status) != null);
}

test "compose hint row hides a status that would cut the ctrl+c cue" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.ctrl_c_pending = true;
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var buf: [256]u8 = undefined;

    var narrow = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 40);
    defer narrow.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("press ctrl+c again to exit", hintRowLeftText(narrow.items, &buf));
    try std.testing.expect(std.mem.find(u8, narrow.items, "update ready") == null);

    var wide = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 57);
    defer wide.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("press ctrl+c again to exit", hintRowLeftText(wide.items, &buf));
    try std.testing.expectEqual(@as(?usize, 28), hintRowRightColumn(wide.items));
}

test "compose hint row cuts a wide-character model name before a whole character" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.model = "vendor/测试模型名字";
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var buf: [256]u8 = undefined;

    // Ten columns hold four two-column characters and the ellipsis.
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 41);
    defer row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("测试模型…", hintRowLeftText(row.items, &buf));
    try std.testing.expectEqual(@as(?usize, 12), hintRowRightColumn(row.items));
}

test "compose hint row never paints wider than its width" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx: RenderContext = .{
        .stream = .{},
        .has_api_key = true,
        .model = "openai/gpt-6-astra",
        .permission_mode = .auto,
        .effort = types.ReasoningEffort.literal("xhigh"),
        .model_supports_effort = true,
        .statusline = .{ .ultrafast_indicator_active = true },
        .input = &input,
    };
    for ([_][]const u8{ "", "update ready: ctrl+g to reload" }) |status| {
        ctx.upgrade_status = status;
        for (0..64) |width| {
            var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, @intCast(width));
            defer row.deinit(std.testing.allocator);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

/// Returns the text a hint row paints after it moves to its right-side
/// column, without styles, written into `buf`; empty when it has none.
fn hintRowRightText(row: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    var right = false;
    while (i < row.len) {
        if (row[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(row, i);
            if (row[end - 1] == 'G') right = true;
            i = end;
            continue;
        }
        if (right) {
            buf[len] = row[i];
            len += 1;
        }
        i += 1;
    }
    return buf[0..len];
}

test "compose hint row keeps the subagent count beside the update notice when it fits" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 1 };
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;

    const both = "update ready: ctrl+g to reload · 1 subagent working · main ↓";
    const short = "update ready: ctrl+g to reload · 1 subagent · main ↓";
    const notice_only = "update ready: ctrl+g to reload · main ↓";
    const cases = [_]struct { width: u16, left: []const u8, right: []const u8 }{
        .{ .width = 200, .left = "ask · gpt-5.1", .right = both },
        .{ .width = 120, .left = "ask · gpt-5.1", .right = both },
        // The permission label gives way first, as it does for any status.
        .{ .width = 73, .left = "gpt-5.1", .right = both },
        .{ .width = 68, .left = "gpt-5.1", .right = both },
        // The count drops its verb before it would cut the model name.
        .{ .width = 67, .left = "ask · gpt-5.1", .right = short },
        .{ .width = 60, .left = "gpt-5.1", .right = short },
        // Then it gives way, and the update notice, which names its key, stays.
        .{ .width = 59, .left = "ask · gpt-5.1", .right = notice_only },
        .{ .width = 48, .left = "gpt-5.1", .right = notice_only },
        // Too short for the notice too: the model line has the row, as before.
        .{ .width = 40, .left = "ask · gpt-5.1", .right = "" },
    };
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    for (cases) |case| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.left, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(case.right, hintRowRightText(row.items, &right_buf));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }

    // Without the notice the count shows as it always has.
    ctx.upgrade_status = "";
    var count_only = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 200);
    defer count_only.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("1 subagent working · main ↓", hintRowRightText(count_only.items, &right_buf));

    // Without subagents the notice shows as it always has.
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    ctx.background = .{};
    var no_count = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 200);
    defer no_count.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(notice_only, hintRowRightText(no_count.items, &right_buf));

    // The count joins any other status the same way.
    ctx.upgrade_status = "";
    ctx.background = .{ .working_subagents = 2 };
    ctx.mcp_status = "connecting to 1 MCP server…";
    var mcp = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 200);
    defer mcp.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("connecting to 1 MCP server… · 2 subagents working · main ↓", hintRowRightText(mcp.items, &right_buf));

    // No width paints past the row.
    ctx.mcp_status = "";
    ctx.upgrade_status = "fx restarts for the update when the turn pauses; Ctrl+G cancels";
    for (0..220) |width| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, @intCast(width));
        defer row.deinit(std.testing.allocator);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
    }
}

test "compose hint row drops the subagent count before it cuts a long model name" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    // Eleven columns, wider than `min_hint_columns`, so a status may cut it.
    ctx.model = "openai/gpt-6-astra";
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 1 };
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;

    const both = "update ready: ctrl+g to reload · 1 subagent working · main ↓";
    const short = "update ready: ctrl+g to reload · 1 subagent · main ↓";
    const notice_only = "update ready: ctrl+g to reload · main ↓";
    const cases = [_]struct { width: u16, left: []const u8, right: []const u8 }{
        .{ .width = 72, .left = "gpt-6-astra", .right = both },
        // Ten columns beside both would cut the model name, so the count
        // drops its verb, then goes.
        .{ .width = 71, .left = "ask · gpt-6-astra", .right = short },
        .{ .width = 64, .left = "gpt-6-astra", .right = short },
        .{ .width = 63, .left = "ask · gpt-6-astra", .right = notice_only },
        .{ .width = 51, .left = "gpt-6-astra", .right = notice_only },
        // With no count left to drop, the notice may cut the model name.
        .{ .width = 50, .left = "gpt-6-ast…", .right = notice_only },
        .{ .width = 47, .left = "ask · gpt-6-astra", .right = "" },
    };
    for (cases) |case| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.left, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(case.right, hintRowRightText(row.items, &right_buf));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }
}

test "compose hint row joins the subagent count to hook and trace statuses and without an agent label" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.background = .{ .working_subagents = 1 };
    var right_buf: [256]u8 = undefined;

    const statuses = [_]struct { gate: []const u8, hook: []const u8, trace: []const u8 = "", shown: []const u8 }{
        .{ .gate = "Checking hooks for the model change… Esc twice stops it", .hook = "", .shown = "Checking hooks for the model change… Esc twice stops it · 1 subagent working" },
        .{ .gate = "", .hook = "Running /hook test… Esc twice stops it", .trace = "Preparing trace…", .shown = "Running /hook test… Esc twice stops it · 1 subagent working" },
        .{ .gate = "", .hook = "", .trace = "Preparing trace…", .shown = "Preparing trace… · 1 subagent working" },
        .{ .gate = "", .hook = "", .shown = "1 subagent working" },
    };
    for (statuses) |status| {
        ctx.gate_status = status.gate;
        ctx.hook_status = status.hook;
        ctx.trace_status = status.trace;
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 200);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(status.shown, hintRowRightText(row.items, &right_buf));
    }

    // With no agent label, the count still gives way first on a short row.
    ctx.gate_status = "";
    ctx.hook_status = "";
    ctx.trace_status = "";
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    var wide = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer wide.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("update ready: ctrl+g to reload · 1 subagent working", hintRowRightText(wide.items, &right_buf));
    var short = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 50);
    defer short.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("update ready: ctrl+g to reload", hintRowRightText(short.items, &right_buf));
}

test "the background note names the working subagents and the monitors, whole and short" {
    var buf: [max_background_note_len]u8 = undefined;
    const cases = [_]struct { work: render_input.BackgroundWork, whole: []const u8, short: []const u8 }{
        .{ .work = .{}, .whole = "", .short = "" },
        .{ .work = .{ .working_subagents = 1 }, .whole = "1 subagent working", .short = "1 subagent" },
        .{ .work = .{ .working_subagents = 3 }, .whole = "3 subagents working", .short = "3 subagents" },
        .{ .work = .{ .monitors = 1 }, .whole = "1 monitor", .short = "1 monitor" },
        .{ .work = .{ .monitors = 2 }, .whole = "2 monitors", .short = "2 monitors" },
        .{ .work = .{ .reminders = 1 }, .whole = "1 reminder", .short = "1 reminder" },
        .{ .work = .{ .monitors = 1, .reminders = 2 }, .whole = "1 monitor · 2 reminders", .short = "1 monitor · 2 reminders" },
        .{ .work = .{ .working_subagents = 2, .monitors = 1 }, .whole = "2 subagents working · 1 monitor", .short = "2 subagents · 1 monitor" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.whole, backgroundNote(case.work, .whole, &buf));
        try std.testing.expectEqualStrings(case.short, backgroundNote(case.work, .short, &buf));
    }

    // The largest counts still fit, whatever the width of `usize`.
    const most = std.math.maxInt(usize);
    var want_buf: [max_background_note_len]u8 = undefined;
    const largest: render_input.BackgroundWork = .{ .working_subagents = most, .monitors = most };
    try std.testing.expectEqualStrings(
        try std.mem.print(&want_buf, "{d} subagents working · {d} monitors", .{ most, most }),
        backgroundNote(largest, .whole, &buf),
    );
    try std.testing.expectEqualStrings(
        try std.mem.print(&want_buf, "{d} subagents · {d} monitors", .{ most, most }),
        backgroundNote(largest, .short, &buf),
    );
}

test "alone on the right, the counts drop their verb before they cut a model name wider than the floor" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    // Eleven columns, wider than `min_hint_columns`.
    ctx.model = "openai/gpt-6-astra";
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 1, .monitors = 1 };
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;

    const whole = "1 subagent working · 1 monitor · main ↓";
    const short = "1 subagent · 1 monitor · main ↓";
    const cases = [_]struct { width: u16, left: []const u8, right: []const u8 }{
        .{ .width = 57, .left = "ask · gpt-6-astra", .right = whole },
        .{ .width = 51, .left = "gpt-6-astra", .right = whole },
        // The whole counts would cut the model name, so they drop the verb.
        .{ .width = 50, .left = "ask · gpt-6-astra", .right = short },
        .{ .width = 43, .left = "gpt-6-astra", .right = short },
        // Only the short form may cut the model name, down to the floor.
        .{ .width = 42, .left = "gpt-6-ast…", .right = short },
        .{ .width = 40, .left = "gpt-6-a…", .right = short },
        .{ .width = 39, .left = "ask · gpt-6-astra", .right = "" },
    };
    for (cases) |case| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.left, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(case.right, hintRowRightText(row.items, &right_buf));
    }
}

test "the whole counts never cut the model line, with effort and context, at any width" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var left_buf: [512]u8 = undefined;
    var right_buf: [256]u8 = undefined;
    for ([_][]const u8{ "openai/gpt-5.1", "google/gemini-3.8-flash" }) |model| {
        var ctx = testRenderContext(&input);
        ctx.model = model;
        ctx.effort = types.ReasoningEffort.literal("high");
        ctx.model_supports_effort = true;
        ctx.statusline = .{ .context_used = 602_000, .context_total = 1_000_000 };
        ctx.agent_label = "main ↓";
        ctx.background = .{ .working_subagents = 2, .monitors = 1 };
        var shown_short = false;
        for (0..220) |width| {
            var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, @intCast(width));
            defer row.deinit(std.testing.allocator);
            const right = hintRowRightText(row.items, &right_buf);
            const cut = std.mem.endsWith(u8, hintRowLeftText(row.items, &left_buf), "…");
            if (std.mem.find(u8, right, "working") != null) try std.testing.expect(!cut);
            if (std.mem.startsWith(u8, right, "2 subagents · ")) shown_short = true;
        }
        try std.testing.expect(shown_short);
    }
}

test "compose hint row shows the monitors on the right beside the subagents, never in the model line" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;

    ctx.background = .{ .monitors = 2 };
    var alone = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer alone.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ask · gpt-5.1", hintRowLeftText(alone.items, &left_buf));
    try std.testing.expectEqualStrings("2 monitors", hintRowRightText(alone.items, &right_buf));

    // With both running, both show, and a short row first drops the verb.
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 2, .monitors = 1 };
    const whole = "2 subagents working · 1 monitor · main ↓";
    const short = "2 subagents · 1 monitor · main ↓";
    const cases = [_]struct { width: u16, left: []const u8, right: []const u8 }{
        .{ .width = 120, .left = "ask · gpt-5.1", .right = whole },
        .{ .width = 54, .left = "ask · gpt-5.1", .right = whole },
        .{ .width = 48, .left = "gpt-5.1", .right = whole },
        .{ .width = 47, .left = "ask · gpt-5.1", .right = short },
        .{ .width = 40, .left = "gpt-5.1", .right = short },
        // Too short for the short form too: the model line has the row, as before.
        .{ .width = 39, .left = "ask · gpt-5.1", .right = "" },
    };
    for (cases) |case| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.left, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(case.right, hintRowRightText(row.items, &right_buf));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }
}

test "compose hint row keeps both counts beside the update notice, shortens them, then lets them give way together" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.agent_label = "main ↓";
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    ctx.background = .{ .working_subagents = 2, .monitors = 1 };
    var left_buf: [256]u8 = undefined;
    var right_buf: [256]u8 = undefined;

    const whole = "update ready: ctrl+g to reload · 2 subagents working · 1 monitor · main ↓";
    const short = "update ready: ctrl+g to reload · 2 subagents · 1 monitor · main ↓";
    const notice_only = "update ready: ctrl+g to reload · main ↓";
    const cases = [_]struct { width: u16, left: []const u8, right: []const u8 }{
        .{ .width = 120, .left = "ask · gpt-5.1", .right = whole },
        .{ .width = 81, .left = "gpt-5.1", .right = whole },
        .{ .width = 80, .left = "ask · gpt-5.1", .right = short },
        .{ .width = 73, .left = "gpt-5.1", .right = short },
        .{ .width = 72, .left = "ask · gpt-5.1", .right = notice_only },
        .{ .width = 47, .left = "gpt-5.1", .right = notice_only },
        .{ .width = 46, .left = "ask · gpt-5.1", .right = "" },
    };
    for (cases) |case| {
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.left, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(case.right, hintRowRightText(row.items, &right_buf));
    }
}

test "compose hint row never shows one background count without the other, at any width" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var right_buf: [256]u8 = undefined;
    for ([_][]const u8{ "", "update ready: ctrl+g to reload" }) |notice| {
        for ([_][]const u8{ "", "main ↓" }) |label| {
            var ctx = testRenderContext(&input);
            ctx.upgrade_status = notice;
            ctx.agent_label = label;
            ctx.background = .{ .working_subagents = 1, .monitors = 3 };
            for (0..220) |width| {
                var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, @intCast(width));
                defer row.deinit(std.testing.allocator);
                const right = hintRowRightText(row.items, &right_buf);
                const subagents = std.mem.find(u8, right, "1 subagent") != null;
                const monitors = std.mem.find(u8, right, "3 monitors") != null;
                try std.testing.expectEqual(subagents, monitors);
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
            }
        }
    }
}

test "a hidden agent's waiting note takes the subagents' count's place and keeps the monitors beside it" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.agent_label = "main ↓";
    ctx.waiting_note = "helper needs approval";
    ctx.background = .{ .monitors = 1 };
    var right_buf: [256]u8 = undefined;
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("helper needs approval · 1 monitor · main ↓", hintRowRightText(row.items, &right_buf));
}

test "monitor activity: hint row omits duplicate monitor count while activity row shows monitor wait, and keeps it during turns, approvals, or reminders" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var right_buf: [256]u8 = undefined;

    // Idle with monitor wait row visible: no duplicate "1 monitor" on the status line.
    var ctx = testRenderContext(&input);
    ctx.background = .{ .monitors = 1 };
    ctx.subagent_wait = "• waiting on 1 monitor (12s) · ↓ to view";
    ctx.monitor_wait_active = true;
    var idle_row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer idle_row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", hintRowRightText(idle_row.items, &right_buf));

    // Mixed idle: subagent count stays on status line, monitor count is not duplicated.
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 1, .monitors = 1 };
    ctx.subagent_wait = "• waiting on 1 subagent and 1 monitor (12s) · ↓ to view";
    var mixed_row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer mixed_row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("1 subagent working · main ↓", hintRowRightText(mixed_row.items, &right_buf));

    // Foreground turn active: activity row shows the turn, so status line shows both counts.
    var busy_ctx = ctx;
    busy_ctx.stream.active = true;
    var busy_row = try composeHintRow(std.testing.allocator, false, busy_ctx, .hidden, 120);
    defer busy_row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("1 subagent working · 1 monitor · main ↓", hintRowRightText(busy_row.items, &right_buf));

    // Approval active: activity row is hidden, so status line keeps the monitor count.
    var approval_row = try composeHintRow(std.testing.allocator, true, ctx, .hidden, 120);
    defer approval_row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("1 subagent working · 1 monitor · main ↓", hintRowRightText(approval_row.items, &right_buf));

    // Reminder-only (monitor_wait_active = false): status line shows "1 monitor".
    var rem_ctx = testRenderContext(&input);
    rem_ctx.background = .{ .monitors = 1 };
    rem_ctx.monitor_wait_active = false;
    var rem_row = try composeHintRow(std.testing.allocator, false, rem_ctx, .hidden, 120);
    defer rem_row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("1 monitor", hintRowRightText(rem_row.items, &right_buf));
}

test "compose hint row shows a status note in place of the trace status, in red when it says something failed" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    var right_buf: [256]u8 = undefined;
    ctx.trace_status = "Preparing trace…";
    ctx.status_note = "Copied to clipboard.";
    var copied = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer copied.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Copied to clipboard.", hintRowRightText(copied.items, &right_buf));
    try std.testing.expect(std.mem.find(u8, copied.items, ui_render.red_style) == null);

    ctx.status_note = "Failed to copy to clipboard.";
    ctx.status_note_warns = true;
    var failed = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer failed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Failed to copy to clipboard.", hintRowRightText(failed.items, &right_buf));
    try std.testing.expect(std.mem.find(u8, failed.items, ui_render.red_style) != null);

    // A running /hook command keeps the row, and a gone note gives it back to the trace status.
    ctx.hook_status = "Running /hook test… Esc twice stops it";
    var hook = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer hook.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Running /hook test… Esc twice stops it", hintRowRightText(hook.items, &right_buf));
    try std.testing.expect(std.mem.find(u8, hook.items, ui_render.red_style) == null);
    ctx.hook_status = "";
    ctx.status_note = "";
    var gone = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer gone.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Preparing trace…", hintRowRightText(gone.items, &right_buf));
}

test "compose hint row cuts a status note that would not fit, and keeps the model name" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    var right_buf: [512]u8 = undefined;
    var left_buf: [512]u8 = undefined;
    ctx.status_note = "Trace saved at /Users/example/.fx/traces/fx-trace-2026-12-12-185952-cb5dae1b0061.jsonl. Review and redact it before sharing.";
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
    defer row.deinit(std.testing.allocator);
    const right = hintRowRightText(row.items, &right_buf);
    try std.testing.expect(std.mem.startsWith(u8, right, "Trace saved at /Users/example/.fx/traces/"));
    try std.testing.expect(std.mem.endsWith(u8, right, "…"));
    try std.testing.expect(hintRowLeftText(row.items, &left_buf).len > 0);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 80);
}

test "compose hint row cuts a status note to leave room for the agent label and gives way the subagents' count first" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    var right_buf: [512]u8 = undefined;
    ctx.status_note = "Trace saved at /Users/example/.fx/traces/fx-trace-2026-12-12-185952-cb5dae1b0061.jsonl. Review and redact it before sharing.";
    ctx.agent_label = "main ↓";
    ctx.background = .{ .working_subagents = 1 };
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer row.deinit(std.testing.allocator);
    const right = hintRowRightText(row.items, &right_buf);
    try std.testing.expect(std.mem.startsWith(u8, right, "Trace saved at /Users/example/.fx/traces/"));
    try std.testing.expect(std.mem.endsWith(u8, right, "… · main ↓"));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 120);
}

test "a warning status note shows while a subagent works: the subagents' count gives way, not the note" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    // A note too long to fit beside the count, and one that fits only by crushing the model line.
    const notes = [_][]const u8{
        "Copy target not found. Type /copy followed by a space to see targets.",
        "Failed to copy to clipboard. Paste it by hand from the reply.",
    };
    for (notes) |note| {
        var ctx = testRenderContext(&input);
        ctx.status_note = note;
        ctx.status_note_warns = true;
        ctx.agent_label = "main ↓";
        ctx.background = .{ .working_subagents = 1 };
        var left_buf: [256]u8 = undefined;
        var right_buf: [512]u8 = undefined;
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
        defer row.deinit(std.testing.allocator);
        const right = hintRowRightText(row.items, &right_buf);
        const shown_note = right[0 .. std.mem.find(u8, right, " · main ↓") orelse return error.TestUnexpectedResult];
        try std.testing.expect(shown_note.len > "Copy".len);
        try std.testing.expect(std.mem.startsWith(u8, note, std.mem.trimEnd(u8, shown_note, "…")));
        try std.testing.expect(std.mem.find(u8, right, "subagent working") == null);
        try std.testing.expect(std.mem.find(u8, row.items, ui_render.red_style) != null);
        // The model name stays whole.
        try std.testing.expect(std.mem.find(u8, hintRowLeftText(row.items, &left_buf), "gpt-5.1") != null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 80);
    }
}

/// The bytes after the move to a hint row's right-side text, which start with that text's style.
fn hintRowRightPart(row: []const u8) []const u8 {
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(row, i);
            if (row[end - 1] == 'G') return row[end..];
            i = end;
            continue;
        }
        i += 1;
    }
    return "";
}

test "a pending ctrl+c keeps its whole cue beside a warning note, with or without a subagent working" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    for ([_]usize{ 0, 1 }) |working| {
        var ctx = testRenderContext(&input);
        ctx.ctrl_c_pending = true;
        ctx.agent_label = "main ↓";
        ctx.background = .{ .working_subagents = working };
        ctx.status_note_warns = true;
        var left_buf: [256]u8 = undefined;
        var right_buf: [512]u8 = undefined;

        // A note too long to fit beside the cue gives way for the cue's few seconds.
        ctx.status_note = "Copy target not found. Type /copy followed by a space to see targets.";
        var long = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
        defer long.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("press ctrl+c again to exit", hintRowLeftText(long.items, &left_buf));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(long.items) <= 80);

        // A note that fits beside the whole cue shows there, in its warning tone.
        ctx.status_note = "Copy failed.";
        var short = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
        defer short.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("press ctrl+c again to exit", hintRowLeftText(short.items, &left_buf));
        try std.testing.expect(std.mem.startsWith(u8, hintRowRightText(short.items, &right_buf), "Copy failed."));
        try std.testing.expect(std.mem.startsWith(u8, hintRowRightPart(short.items), ui_render.red_style));
    }
}

test "a warning note cut to nothing leaves the agent label in its usual tone" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.agent_label = "main ↓";
    ctx.status_note = "Copy target not found. Type /copy followed by a space to see targets.";
    ctx.status_note_warns = true;
    var right_buf: [256]u8 = undefined;
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 19);
    defer row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("main ↓", hintRowRightText(row.items, &right_buf));
    try std.testing.expect(std.mem.startsWith(u8, hintRowRightPart(row.items), ui_render.dim_style));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 19);
}

test "a question row shows a status note while an update, a wait, a gate, or a hook holds the status" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const hint = "1–4 choose now   ↑↓ options   enter answer   esc cancel";
    const note = "No assistant reply to copy right now.";
    for (0..4) |held| {
        var ctx = testRenderContext(&input);
        ctx.question = prompt.projection();
        switch (held) {
            0 => ctx.upgrade_status = "update ready: ctrl+g to reload",
            1 => ctx.waiting_note = "waiting for 1 subagent",
            2 => ctx.gate_status = "gate: checking",
            else => ctx.hook_status = "hook: running",
        }
        ctx.status_note = note;
        var left_buf: [256]u8 = undefined;
        var right_buf: [256]u8 = undefined;
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(hint, hintRowLeftText(row.items, &left_buf));
        try std.testing.expectEqualStrings(note, hintRowRightText(row.items, &right_buf));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 120);
    }
}

test "a sign-in key row keeps its whole hint and shows a status note beside it, neutral or warning" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const hint = "enter save   esc cancel";
    const note = "Sign-in is unavailable until the current work finishes. Try again then.";
    for ([_]bool{ false, true }) |warns| {
        var ctx = testRenderContext(&input);
        ctx.agent_label = "main ↓";
        ctx.auth_picker = .{
            .active = true,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
            .stage = .api_key,
            .api_key_inline = true,
            .api_key_backend_label = "profile file",
        };
        ctx.status_note = note;
        ctx.status_note_warns = warns;
        var left_buf: [256]u8 = undefined;
        var right_buf: [256]u8 = undefined;
        var row = try composeHintRow(std.testing.allocator, false, ctx, .shown, 80);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(hint, hintRowLeftText(row.items, &left_buf));
        const right = hintRowRightText(row.items, &right_buf);
        try std.testing.expect(right.len > "Sign-in is".len);
        try std.testing.expect(std.mem.startsWith(u8, note, std.mem.trimEnd(u8, right, "…")));
        try std.testing.expectEqual(warns, std.mem.startsWith(u8, hintRowRightPart(row.items), ui_render.red_style));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 80);
    }
}

test "compose hint row prioritizes red yolo warning with compact fallback" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.danger_status = "Full access enabled: fx permission checks disabled";
    ctx.danger_status_compact = "Full access";

    var full = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
    defer full.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, full.items, ctx.danger_status) != null);
    try std.testing.expect(std.mem.find(u8, full.items, ui_render.red_style) != null);

    var compact = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 24);
    defer compact.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, compact.items, ctx.danger_status_compact) != null);
    try std.testing.expect(std.mem.find(u8, compact.items, ctx.danger_status) == null);

    ctx.esc_clear_armed = true;
    var suppressed = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
    defer suppressed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, suppressed.items, "esc again to clear") != null);
    try std.testing.expect(std.mem.find(u8, suppressed.items, "Full access") == null);
}

test "compose hint row yields the yolo warning to a pending ctrl+c quit hint" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.danger_status = "Full access enabled: fx permission checks disabled";
    ctx.danger_status_compact = "Full access";
    ctx.ctrl_c_pending = true;

    // Reported as unpainted so the warning's visible budget pauses.
    try std.testing.expectEqualStrings("", dangerStatusText(false, ctx, 60));

    var pending = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 60);
    defer pending.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, pending.items, "press ctrl+c again to exit") != null);
    try std.testing.expect(std.mem.find(u8, pending.items, "Full access") == null);

    ctx.ctrl_c_pending = false;
    try std.testing.expectEqualStrings(ctx.danger_status, dangerStatusText(false, ctx, 60));

    var resumed = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 60);
    defer resumed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, resumed.items, ctx.danger_status) != null);
    try std.testing.expect(std.mem.find(u8, resumed.items, "press ctrl+c again to exit") == null);
}

fn syncHintTestQuestion(prompt: *question_prompt.QuestionPrompt) !void {
    const opts = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &opts },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
}

test "question hint row excludes model and upgrade status at supported widths" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);

    const cases = [_]struct {
        width: u16,
        freeform: bool,
        hint: []const u8,
    }{
        .{ .width = 120, .freeform = false, .hint = "1–4 choose now   ↑↓ options   enter answer   esc cancel" },
        .{ .width = 60, .freeform = false, .hint = "1–4 choose now   ↑↓ options   enter answer   esc cancel" },
        .{ .width = 54, .freeform = false, .hint = "1–4 choose now  ↑↓ options  enter answer  esc cancel" },
        .{ .width = 40, .freeform = false, .hint = predefined_question_hints[0] },
        .{ .width = 30, .freeform = false, .hint = predefined_question_hints[1] },
        .{ .width = 120, .freeform = true, .hint = "type answer   ↑↓ move   enter choose   esc cancel" },
        .{ .width = 72, .freeform = true, .hint = "type answer   ↑↓ move   enter choose   esc cancel" },
        .{ .width = 32, .freeform = true, .hint = freeform_question_hints[2] },
    };

    for (cases) |case| {
        if (case.freeform) prompt.moveChoice(-1);
        defer if (case.freeform) prompt.moveChoice(1);

        var input = InputRuntime{};
        defer input.deinit(std.testing.allocator);
        var ctx = testRenderContext(&input);
        ctx.question = prompt.projection();
        ctx.model = "model-x";
        ctx.upgrade_status = "update ready: ctrl+g to reload";
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);

        try expectPlainMenuHint(row.items, case.width, case.hint);
        try std.testing.expect(std.mem.find(u8, row.items, "model-x") == null);
        try std.testing.expect(std.mem.find(u8, row.items, "update ready: ctrl+g to reload") == null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }
}

test "a menu's hint row shows a status note beside its keys, or in their place when they leave no room" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    const keys = "↑↓ move     enter use     esc close";
    const note = "the search takes only text, and the clipboard holds no text";

    var unchanged: std.ArrayList(u8) = .empty;
    defer unchanged.deinit(std.testing.allocator);
    try unchanged.appendSlice(std.testing.allocator, keys);
    try addStatusNote(std.testing.allocator, &unchanged, ctx, 120, false);
    try std.testing.expectEqualStrings(keys, unchanged.items);

    ctx.status_note = note;
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(std.testing.allocator);
    try wide.appendSlice(std.testing.allocator, keys);
    try addStatusNote(std.testing.allocator, &wide, ctx, 120, false);
    try std.testing.expect(std.mem.startsWith(u8, wide.items, keys));
    try std.testing.expect(std.mem.endsWith(u8, wide.items, note ++ ui_render.reset_style));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(wide.items) <= 120);

    var narrow: std.ArrayList(u8) = .empty;
    defer narrow.deinit(std.testing.allocator);
    try narrow.appendSlice(std.testing.allocator, keys);
    try addStatusNote(std.testing.allocator, &narrow, ctx, 50, false);
    try std.testing.expect(std.mem.find(u8, narrow.items, "esc close") == null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "the search takes only text") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) <= 50);

    // An approval's keys stay.
    var approval: std.ArrayList(u8) = .empty;
    defer approval.deinit(std.testing.allocator);
    try approval.appendSlice(std.testing.allocator, keys);
    try addStatusNote(std.testing.allocator, &approval, ctx, 50, true);
    try std.testing.expectEqualStrings(keys, approval.items);
}

test "question hint row shows a status note beside the hint" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.question = prompt.projection();
    ctx.status_note = "That edit exceeds the input limit and was not applied.";
    ctx.status_note_warns = true;
    var right_buf: [256]u8 = undefined;
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 160);
    defer row.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("That edit exceeds the input limit and was not applied.", hintRowRightText(row.items, &right_buf));
    try std.testing.expect(std.mem.find(u8, row.items, ui_render.red_style) != null);
    var left_buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, hintRowLeftText(row.items, &left_buf), "esc cancel"));
}

test "an 80-column question row keeps its whole hint and shows a status note beside it, neutral or warning" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const hint = "1–4 choose now   ↑↓ options   enter answer   esc cancel";
    const note = "No assistant reply to copy right now.";
    for ([_]bool{ false, true }) |warns| {
        var ctx = testRenderContext(&input);
        ctx.question = prompt.projection();
        ctx.agent_label = "main ↓";
        ctx.status_note = note;
        ctx.status_note_warns = warns;
        var left_buf: [256]u8 = undefined;
        var right_buf: [256]u8 = undefined;
        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 80);
        defer row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(hint, hintRowLeftText(row.items, &left_buf));
        const right = hintRowRightText(row.items, &right_buf);
        try std.testing.expect(right.len > "No assistant".len);
        try std.testing.expect(std.mem.startsWith(u8, note, std.mem.trimEnd(u8, right, "…")));
        try std.testing.expectEqual(warns, std.mem.find(u8, row.items, ui_render.red_style) != null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 80);
    }
}

test "a question row too narrow for its hint and a note gives the note the row for its few seconds" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.question = prompt.projection();
    ctx.status_note = "No assistant reply to copy right now.";
    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 40);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, row.items, "No assistant reply") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 40);
}

test "question hint row keeps batch progress while the hint narrows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    const opts = [_]types.QuestionOption{
        .{ .label = "Yes", .description = null },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "First?", .options = &opts },
        .{ .question = "Second?", .options = &opts },
        .{ .question = "Third?", .options = &opts },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);

    const cases = [_]struct {
        width: u16,
        freeform: bool,
        hint: []const u8,
        counter: []const u8,
    }{
        .{ .width = 120, .freeform = false, .hint = "1–3 choose now   ↑↓ options   tab questions   enter answer   esc cancel", .counter = "  Question 1 of 3" },
        .{ .width = 72, .freeform = false, .hint = predefined_batch_hints[0], .counter = "  Question 1 of 3" },
        .{ .width = 44, .freeform = false, .hint = predefined_batch_hints[2], .counter = "  Question 1 of 3" },
        .{ .width = 32, .freeform = false, .hint = predefined_batch_hints[2], .counter = "  1/3" },
        .{ .width = 26, .freeform = false, .hint = predefined_batch_hints[2], .counter = "" },
        .{ .width = 120, .freeform = true, .hint = "type answer   ↑↓ move   tab questions   enter choose   esc cancel", .counter = "  Question 1 of 3" },
        .{ .width = 100, .freeform = true, .hint = "type answer   ↑↓ move   tab questions   enter choose   esc cancel", .counter = "  Question 1 of 3" },
        .{ .width = 32, .freeform = true, .hint = freeform_batch_hints[3], .counter = "  1/3" },
    };
    for (cases) |case| {
        if (case.freeform) prompt.moveChoice(-1);
        defer if (case.freeform) prompt.moveChoice(1);
        ctx.question = prompt.projection();

        var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, case.width);
        defer row.deinit(std.testing.allocator);
        var plain_buf: [256]u8 = undefined;
        const plain = hintRowLeftText(row.items, &plain_buf);
        try std.testing.expect(std.mem.startsWith(u8, plain, case.hint));
        if (case.counter.len > 0) {
            try std.testing.expect(std.mem.endsWith(u8, plain, case.counter));
            try std.testing.expectEqual(@as(usize, case.width), display_width.visibleWidth(plain));
        } else {
            try std.testing.expectEqualStrings(case.hint, plain);
        }
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
    }
}

test "question hint gives the shared fitter only the space beside the asker" {
    const alloc = std.testing.allocator;
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(alloc);
    try syncHintTestQuestion(&prompt);
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var ctx = testRenderContext(&input);
    var projection = prompt.projection().?;
    projection.asker = "reviewer";
    ctx.question = projection;

    for ([_]struct { width: u16, expected: []const u8 }{
        .{ .width = 70, .expected = "1–4 choose now   ↑↓ options   enter answer   esc cancel  reviewer asks" },
        .{ .width = 67, .expected = "1–4 choose now  ↑↓ options  enter answer  esc cancel  reviewer asks" },
    }) |case| {
        var row = try composeHintRow(alloc, false, ctx, .hidden, case.width);
        defer row.deinit(alloc);
        try expectPlainMenuHint(row.items, case.width, case.expected);
        var grid = try @import("../../core/terminal/engine.zig").Grid.init(alloc, case.width, 1);
        defer grid.deinit();
        try grid.feed(row.items);
        const key = grid.cellAt(1, 1).?.style.fg;
        const action = grid.cellAt(1, 5).?.style.fg;
        const asker = grid.cellAt(1, case.width).?.style.fg;
        try std.testing.expect(!key.eql(action));
        try std.testing.expect(action.eql(asker));
    }
}

test "question hint names tab only for a batch of questions" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncHintTestQuestion(&prompt);

    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    ctx.question = prompt.projection();

    var row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, row.items, "tab") == null);

    const opts = [_]types.QuestionOption{
        .{ .label = "Yes", .description = null },
        .{ .label = "No", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "First?", .options = &opts },
        .{ .question = "Second?", .options = &opts },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
    ctx.question = prompt.projection();

    var batch_row = try composeHintRow(std.testing.allocator, false, ctx, .hidden, 120);
    defer batch_row.deinit(std.testing.allocator);
    var plain_buf: [256]u8 = undefined;
    const plain = hintRowLeftText(batch_row.items, &plain_buf);
    try std.testing.expect(std.mem.find(u8, plain, "tab questions") != null);
    try std.testing.expect(std.mem.find(u8, plain, "tab to choose") == null);
}
