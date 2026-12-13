const std = @import("std");
const build_options = @import("build_options");
const io_mod = @import("../core/shared/io.zig");
const display_width = @import("../core/shared/display_width.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const theme_detection = @import("terminal/theme_detection.zig");
const theme_protocol = @import("terminal/theme_protocol.zig");
const shared_theme = @import("../core/shared/theme.zig");
const vt_emulator = @import("../core/terminal/engine.zig");
const visual_layout = @import("input/visual_layout.zig");
const output_contracts = @import("../core/output/output_contracts.zig");
const update_target = @import("../core/upgrade/update_target.zig");

pub const TerminalRgb = user_message_card.Rgb;
pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";
pub const ask_activity_label = "⏺ Asking";

const user_message_card = @import("assistant/user_message_card.zig");

pub const welcome_message_reserved_rows: u16 = 2;

pub var is_light: bool = false;
pub var divider_style: []const u8 = shared_theme.fx_dark.divider_style;
pub var hint_style: []const u8 = shared_theme.fx_dark.hint_style;
pub var statusline_style: []const u8 = shared_theme.fx_dark.statusline_style;
pub var tag_style: []const u8 = shared_theme.fx_dark.tag_style;
pub var subtitle_style: []const u8 = shared_theme.fx_dark.subtitle_style;
pub var system_notice_label_style: []const u8 = shared_theme.fx_dark.system_notice_label_style;
pub var system_notice_text_style: []const u8 = shared_theme.fx_dark.system_notice_text_style;
pub var dim_style: []const u8 = shared_theme.fx_dark.dim_style;
pub var warning_style: []const u8 = shared_theme.fx_dark.warning_style;
pub var green_style: []const u8 = shared_theme.fx_dark.green_style;
pub var red_style: []const u8 = shared_theme.fx_dark.red_style;
/// A failed tool call's ✗ and the words that say it failed: the red of a
/// named theme that sets its own, and dim under fx's themes, where a failure
/// the model works past stays quiet.
pub var failure_style: []const u8 = shared_theme.fx_dark.dim_style;
pub var diff_added_style: []const u8 = shared_theme.fx_dark.diff_added_style;
pub var diff_removed_style: []const u8 = shared_theme.fx_dark.diff_removed_style;
pub var diff_added_marker_style: []const u8 = "";
pub var diff_removed_marker_style: []const u8 = "";
pub var approval_button_inactive_style: []const u8 = shared_theme.fx_dark.approval_button_inactive_style;
pub var selected_completion_style: []const u8 = shared_theme.fx_dark.selected_completion_style;
// Statusbar permissions "auto": a step brighter than the statusline gray.
pub var permission_auto_style: []const u8 = shared_theme.fx_dark.permission_auto_style;
pub var accent_style: []const u8 = shared_theme.fx_dark.accent_style;
pub var diff_added_word_style: []const u8 = shared_theme.fx_dark.diff_added_word_style;
pub var diff_removed_word_style: []const u8 = shared_theme.fx_dark.diff_removed_word_style;
var active_terminal_background: ?TerminalRgb = null;

var truecolor_enabled: bool = true;

pub fn setTruecolorSupport(enabled: bool) void {
    truecolor_enabled = enabled;
}

/// A light|dark pin locks the variant. Startup records the pin that FX_THEME
/// or the settings "theme" key chose, and `/theme` replaces it, so the record
/// decides, not FX_THEME. Custom themes keep the live monitor so terminal
/// mode flips re-resolve the theme pair without a restart.
pub fn themeInputLocked() bool {
    return shared_theme.variantPinned();
}

test "a theme picked after an FX_THEME pin lets terminal mode updates in" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("FX_THEME", "dark");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer shared_theme.setSource(null, .none);

    shared_theme.setSource(null, .dark);
    try std.testing.expect(themeInputLocked());
    shared_theme.setSource("geist", .none);
    try std.testing.expect(!themeInputLocked());
}

pub fn truecolorIsEnabled() bool {
    return truecolor_enabled;
}

/// The mark for Fast mode, in the footer and beside each model in the Models menu.
pub const fast_marker = "⚡︎";

/// The yellow that turns `fast_marker` into the mark for Ultrafast mode.
pub fn ultrafastMarkerStyle() []const u8 {
    return if (truecolor_enabled) "\x1b[38;2;255;204;0m" else "\x1b[38;5;220m";
}

/// The failure style under `theme`: its own red when it is a named theme
/// that sets one, and its dim otherwise, since fx's themes have no red.
fn failureStyle(theme: shared_theme.Theme, named: bool) []const u8 {
    const base = shared_theme.builtin(theme.light);
    if (named and !std.mem.eql(u8, theme.red_style, base.red_style)) return theme.red_style;
    return theme.dim_style;
}

test "a failure is dim under fx's themes and red under a named theme that sets red" {
    try std.testing.expectEqualStrings(shared_theme.fx_dark.dim_style, failureStyle(shared_theme.fx_dark, false));
    try std.testing.expectEqualStrings(shared_theme.fx_light.dim_style, failureStyle(shared_theme.fx_light, false));
    // A named theme that keeps fx's red, which is not red, stays dim too.
    try std.testing.expectEqualStrings(shared_theme.fx_dark.dim_style, failureStyle(shared_theme.fx_dark, true));
    var named = shared_theme.fx_dark;
    named.red_style = "\x1b[38;2;227;70;113m";
    try std.testing.expectEqualStrings("\x1b[38;2;227;70;113m", failureStyle(named, true));
    // Without a name, the theme is fx's own.
    try std.testing.expectEqualStrings(named.dim_style, failureStyle(named, false));
}

pub fn initTheme(light: bool, terminal_bg: ?TerminalRgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?TerminalRgb) void {
    shared_theme.activate(theme);
    is_light = theme.light;
    active_terminal_background = terminal_bg;
    assistant_presentation.applyTheme(theme);
    divider_style = theme.divider_style;
    hint_style = theme.hint_style;
    statusline_style = theme.statusline_style;
    tag_style = theme.tag_style;
    subtitle_style = theme.subtitle_style;
    system_notice_label_style = theme.system_notice_label_style;
    system_notice_text_style = theme.system_notice_text_style;
    dim_style = theme.dim_style;
    warning_style = theme.warning_style;
    green_style = theme.green_style;
    red_style = theme.red_style;
    failure_style = failureStyle(theme, shared_theme.sourceName() != null);
    diff_added_style = theme.diff_added_style;
    diff_removed_style = theme.diff_removed_style;
    approval_button_inactive_style = theme.approval_button_inactive_style;
    selected_completion_style = theme.selected_completion_style;
    permission_auto_style = theme.permission_auto_style;
    accent_style = theme.accent_style;
    diff_added_word_style = theme.diff_added_word_style;
    diff_removed_word_style = theme.diff_removed_word_style;

    // Terminal-following defaults keep diff markers monochrome. An explicit
    // light/dark pin or named theme enables its green/red marker colors.
    const theme_selected = shared_theme.variantPinned() or shared_theme.sourceName() != null;
    if (!theme_selected) {
        diff_added_marker_style = "";
        diff_removed_marker_style = "";
    } else if (truecolor_enabled) {
        diff_added_marker_style = theme.diff_added_marker_truecolor;
        diff_removed_marker_style = theme.diff_removed_marker_truecolor;
    } else {
        diff_added_marker_style = theme.diff_added_marker_fallback;
        diff_removed_marker_style = theme.diff_removed_marker_fallback;
    }

    const shown_background = shownBackground(theme);
    shared_theme.noteShownBackground(if (shown_background != null) theme.light else null);
    user_message_card.applyTheme(theme, shown_background orelse terminal_bg, truecolor_enabled);
}

/// The background the frames give the terminal under `theme`: its own, which
/// the message fill then tints, or null when the terminal keeps its own, as
/// without colors.
fn shownBackground(theme: shared_theme.Theme) ?TerminalRgb {
    if (!vt_emulator.colors_enabled) return null;
    const rgb = theme.background orelse return null;
    return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
}

test "a theme's background is the one the message fill tints and the one programs are told of" {
    const saved = shared_theme.current();
    defer applyTheme(saved, null);
    defer shared_theme.resetTerminalModeForTest();
    var holly = shared_theme.fx_dark;
    holly.background = .{ .r = 0x0b, .g = 0x3d, .b = 0x0b };
    const light_terminal: TerminalRgb = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    shared_theme.noteTerminalMode(true);

    const alloc = std.testing.allocator;
    const was_filled = messageBackgroundEnabled();
    defer setMessageBackground(was_filled);
    setMessageBackground(true);

    user_message_card.applyTheme(holly, .{ .r = 0x0b, .g = 0x3d, .b = 0x0b }, truecolor_enabled);
    const on_holly = try user_message_card.buildUserPromptCard(alloc, "merry", &.{}, 40);
    defer alloc.free(on_holly);
    user_message_card.applyTheme(holly, light_terminal, truecolor_enabled);
    const on_terminal = try user_message_card.buildUserPromptCard(alloc, "merry", &.{}, 40);
    defer alloc.free(on_terminal);
    try std.testing.expect(!std.mem.eql(u8, on_holly, on_terminal));

    applyTheme(holly, light_terminal);
    try std.testing.expectEqual(@as(?bool, false), shared_theme.backgroundLight());
    try std.testing.expectEqual(light_terminal, activeTerminalBackground().?);
    const card = try user_message_card.buildUserPromptCard(alloc, "merry", &.{}, 40);
    defer alloc.free(card);
    try std.testing.expectEqualStrings(on_holly, card);

    applyTheme(shared_theme.fx_light, light_terminal);
    try std.testing.expectEqual(@as(?bool, true), shared_theme.backgroundLight());
}

/// The background color the active theme was applied with.
pub fn activeTerminalBackground() ?TerminalRgb {
    return active_terminal_background;
}

/// The `message_background` setting: whether sent and queued messages draw
/// on a fill. Off draws them with the rail only.
pub fn setMessageBackground(enabled: bool) void {
    user_message_card.setFillEnabled(enabled);
}

pub fn messageBackgroundEnabled() bool {
    return user_message_card.fillEnabled();
}

/// The terminal's own light or dark mode, last detected at startup or told
/// by a terminal theme notification, which `shared_theme` keeps so the
/// programs an agent starts get it too. Null when fx never detected it, as
/// when it started with the theme pinned to light or dark. The applied
/// theme's mode can differ from it, so `/theme` reads this, not `is_light`.
pub fn noteTerminalMode(light: bool) void {
    shared_theme.noteTerminalMode(light);
}

/// Test-only: forgets the detected mode, as a process that never asked the
/// terminal has none.
pub fn resetTerminalModeForTest() void {
    if (comptime !@import("builtin").is_test) @compileError("resetTerminalModeForTest is test-only");
    shared_theme.resetTerminalModeForTest();
}

/// The terminal's mode for resolving a theme: the last one fx detected, or
/// the applied theme's when fx never detected one, as when it started
/// pinned.
pub fn themeModeLight() bool {
    return shared_theme.terminalLight() orelse is_light;
}

/// Whether a terminal now in mode `light`, on `terminal_bg` when it said,
/// needs the theme resolved and drawn again. A theme with its own background
/// keeps its type in a terminal of either mode, so for it only a change of
/// the terminal's mode counts. Call it before `noteTerminalMode`.
pub fn themeNeedsUpdate(light: bool, terminal_bg: ?TerminalRgb) bool {
    const resolved_for = if (shared_theme.current().background != null) themeModeLight() else is_light;
    if (light != resolved_for) return true;
    const background = terminal_bg orelse return false;
    const current = active_terminal_background orelse return true;
    return current.r != background.r or current.g != background.g or current.b != background.b;
}

// Explicit theme overrides skip OSC 11, leaving `rgb` null for fallback shading.
pub const explicitThemeOverride = theme_detection.explicitThemeOverride;
pub const detectTheme = theme_detection.detectTheme;
pub const environmentTerminalMode = theme_detection.environmentMode;
pub const parseOsc11Response = theme_protocol.parseOsc11Response;
pub const truecolorSupportedForValues = theme_protocol.truecolorSupportedForValues;

pub const InputLineView = struct {
    line: []const u8,
    cursor_col: u16,
};

pub const MultilineInfo = struct {
    total_lines: u16,
    cursor_line: u16,
};

pub fn countMultilineInfo(input: []const u8, cursor: usize, width: u16) MultilineInfo {
    const summary = visual_layout.summarize(.{ .input = input, .cursor = cursor, .terminal_cols = width }, null);
    return .{
        .total_lines = @intCast(@min(summary.total_rows, std.math.maxInt(u16))),
        .cursor_line = @intCast(@min(summary.cursor.row_index, std.math.maxInt(u16))),
    };
}

pub fn buildInputLineForRow(input: []const u8, cursor: usize, line_index: usize, total_lines: usize, width: u16, out: []u8) InputLineView {
    if (width == 0 or out.len == 0) return .{ .line = "", .cursor_col = 1 };

    const source = visual_layout.Source{ .input = input, .cursor = cursor, .terminal_cols = width };
    const summary = visual_layout.summarize(source, null);
    const visible_rows = @max(total_lines, 1);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, visible_rows);
    const actual_row = window.first_row + line_index;
    const line = copyVisualRowToBuffer(source, actual_row, out);
    return .{
        .line = line,
        .cursor_col = if (summary.cursor.row_index == actual_row) visual_layout.terminalColumn(summary.cursor, width) else 0,
    };
}

const build_channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
const welcome_build_label_bytes: usize = 96;
/// Dev builds ship on every merged PR, so the version alone cannot identify the
/// binary: the header carries the commit and a brighter `[dev]` tag.
fn writeBuildLabel(
    out: []u8,
    channel: update_target.Channel,
    version_text: []const u8,
    revision: []const u8,
) ![]const u8 {
    if (channel != .dev) return std.mem.print(out, "v{s}", .{version_text});
    if (update_target.displayRevision(revision)) |display| {
        return std.mem.print(out, "v{s}-{s} {s}[dev]{s}", .{
            version_text,
            display,
            hint_style,
            dim_style,
        });
    }
    return std.mem.print(out, "v{s} {s}[dev]{s}", .{ version_text, hint_style, dim_style });
}

pub const AskHeader = struct {
    model: []const u8 = "",
    effort: []const u8 = "",
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
};

/// Caller owns the returned slice.
pub fn askHeaderMessage(alloc: std.mem.Allocator, header: AskHeader) ![]u8 {
    var label_buf: [output_contracts.plain_build_label_bytes]u8 = undefined;
    const build_label = try output_contracts.writePlainBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // The mark keeps the terminal's own foreground in every theme, as in
    // `welcomeMessage`.
    try out.writer.print(
        "{s}𝒇x{s} {s}{s}{s}{s}",
        .{ bold_style, reset_style, hint_style, build_label, reset_style, dim_style },
    );
    if (header.model.len > 0) {
        try out.writer.print(" · {f}", .{text_utils.terminalSafe(header.model)});
        if (header.effort.len > 0) {
            try out.writer.print(" · {f}", .{text_utils.terminalSafe(header.effort)});
        }
        if (header.ultrafast_mode) {
            try out.writer.writeAll(" · ultrafast");
        } else if (header.fast_mode) {
            try out.writer.writeAll(" · fast");
        }
    }
    try out.writer.writeAll(" · fx ask --help" ++ reset_style ++ "\n\n");
    return out.toOwnedSlice();
}

pub fn welcomeMessage(alloc: std.mem.Allocator) ![]u8 {
    var label_buf: [welcome_build_label_bytes]u8 = undefined;
    const build_label = try writeBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    // The mark keeps the terminal's own foreground in every theme.
    return alloc.print(
        "{s}𝒇x{s}{s} {s} · Run /help for commands" ++ reset_style ++ "\n\n",
        .{ bold_style, reset_style, dim_style, build_label },
    );
}

pub const StatuslineItems = struct {
    ultrafast_indicator_active: bool = false,
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
    context_used: u64 = 0,
    context_total: ?u32 = null,
    session_title: ?[]const u8 = null,
    /// The shown instance's running monitors, shown as "1 monitor" or "2 monitors".
    monitor_count: usize = 0,
    routed_model: ?[]const u8 = null,
};

/// Cell budget for the session title segment. The title is capped at 8 words
/// upstream, so this only bounds pathological single-word titles.
const max_session_title_cells: usize = 32;

/// A model id as the status line names it: without its provider, and
/// a Claude model as "opus 4-7". May use `out`.
pub fn compactModelLabel(model: []const u8, out: []u8) []const u8 {
    var start: usize = 0;
    for (model, 0..) |byte, i| {
        if (byte == '/') start = i + 1;
    }
    const bare = model[start..];

    const claude_prefix = "claude-";
    if (!std.mem.startsWith(u8, bare, claude_prefix)) return bare;
    const claude_name = bare[claude_prefix.len..];

    inline for (&.{
        .{ "opus-", "opus " },
        .{ "sonnet-", "sonnet " },
        .{ "haiku-", "haiku " },
    }) |mapping| {
        const prefix = mapping[0];
        const label = mapping[1];
        if (std.mem.startsWith(u8, claude_name, prefix)) {
            return std.mem.print(out, "{s}{s}", .{ label, claude_name[prefix.len..] }) catch bare;
        }
    }

    return claude_name;
}

/// `compactModelLabel` as the status line draws it: a catalog's model id is
/// outside text, so its escapes show as text (R4.6). Uses `compact_buf` and
/// `out`.
fn statusModelLabel(model: []const u8, routed: ?[]const u8, compact_buf: []u8, routed_buf: []u8, out: []u8) []const u8 {
    const requested = text_utils.writeTerminalSafePrefix(out, compactModelLabel(model, compact_buf));
    const routed_model = routed orelse return requested;
    const arrow = " → ";
    if (requested.len + arrow.len >= out.len) return requested;
    const served = text_utils.writeTerminalSafePrefix(out[requested.len + arrow.len ..], compactModelLabel(routed_model, routed_buf));
    if (served.len == 0 or std.mem.eql(u8, requested, served)) return requested;
    @memcpy(out[requested.len..][0..arrow.len], arrow);
    return out[0 .. requested.len + arrow.len + served.len];
}

fn permissionModeStatusLabel(mode: types.PermissionMode, out: []u8) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => std.mem.print(out, "{s}auto{s}", .{ permission_auto_style, statusline_style }) catch "auto",
        .yolo => std.mem.print(out, "{s}full access{s}", .{ permission_auto_style, statusline_style }) catch "full access",
    };
}

fn appendStatusSegment(out: []u8, end: *usize, segment: []const u8) void {
    if (segment.len == 0) return;
    const sep = " · ";
    const sep_len = if (end.* > 0) sep.len else 0;
    if (end.* + sep_len + segment.len > out.len) return;

    if (sep_len > 0) {
        @memcpy(out[end.* .. end.* + sep.len], sep);
        end.* += sep.len;
    }
    @memcpy(out[end.* .. end.* + segment.len], segment);
    end.* += segment.len;
}

const statusline_separator = " · ";

fn leadingPermissionModeFits(
    limit: usize,
    permission_label: []const u8,
    model_label: []const u8,
) bool {
    if (limit == 0) return false;
    return display_width.visibleWidthIgnoringAnsi(permission_label) +
        display_width.visibleWidth(statusline_separator) +
        display_width.visibleWidth(model_label) <= limit;
}

const ClippedSegment = struct {
    bytes: []const u8,
    marker_before: bool = false,
    marker_after: bool = false,
};

fn clippedWorkspaceSuffix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_before = max_width == 1 };
    return .{
        .bytes = text_utils.suffixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_before = true,
    };
}

fn clippedBranchPrefix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_after = max_width == 1 };
    return .{
        .bytes = text_utils.prefixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_after = true,
    };
}

fn appendIdentityBytes(out: []u8, end: *usize, bytes: []const u8) bool {
    if (end.* + bytes.len > out.len) return false;
    @memcpy(out[end.* .. end.* + bytes.len], bytes);
    end.* += bytes.len;
    return true;
}

fn appendClippedIdentityPart(
    out: []u8,
    end: *usize,
    clipped: ClippedSegment,
) bool {
    if (clipped.marker_before and !appendIdentityBytes(out, end, "…")) return false;
    if (!appendIdentityBytes(out, end, clipped.bytes)) return false;
    if (clipped.marker_after and !appendIdentityBytes(out, end, "…")) return false;
    return true;
}

fn composeWorkspaceIdentity(
    statusline: StatuslineItems,
    max_width: usize,
    out: []u8,
) ?[]const u8 {
    if (statusline.workspace_label.len == 0 or max_width == 0) return null;

    var width_budget = @min(max_width, out.len);
    while (width_budget > 0) : (width_budget -= 1) {
        var end: usize = 0;
        if (statusline.git_branch) |branch| {
            if (branch.len > 0) {
                // Below seven cells, showing fragments of both values is less
                // useful than retaining the working-directory tail alone.
                if (width_budget >= 7) {
                    const branch_width = display_width.visibleWidth(branch);
                    const max_branch_width = width_budget - 4;
                    const branch_budget = @min(
                        branch_width,
                        @min(max_branch_width, @max(@as(usize, 4), width_budget / 2)),
                    );
                    const path_budget = width_budget - 3 - branch_budget;
                    const path = clippedWorkspaceSuffix(statusline.workspace_label, path_budget);
                    const branch_label = clippedBranchPrefix(branch, branch_budget);
                    if (appendClippedIdentityPart(out, &end, path) and
                        appendIdentityBytes(out, &end, " (") and
                        appendClippedIdentityPart(out, &end, branch_label) and
                        appendIdentityBytes(out, &end, ")"))
                    {
                        return out[0..end];
                    }
                    continue;
                }
            }
        }

        const path = clippedWorkspaceSuffix(statusline.workspace_label, width_budget);
        if (appendClippedIdentityPart(out, &end, path)) return out[0..end];
    }
    return null;
}

fn appendWorkspaceIdentity(
    out: []u8,
    end: *usize,
    status_limit: usize,
    statusline: StatuslineItems,
) void {
    if (statusline.workspace_label.len == 0) return;
    const used_width = display_width.visibleWidthIgnoringAnsi(out[0..end.*]);
    const separator_width = if (end.* > 0)
        display_width.visibleWidth(statusline_separator)
    else
        0;
    if (used_width + separator_width >= status_limit) return;

    const separator_bytes = if (end.* > 0) statusline_separator.len else 0;
    if (end.* + separator_bytes >= out.len) return;
    const available_width = status_limit - used_width - separator_width;
    const available_bytes = out.len - end.* - separator_bytes;
    var identity_buf: [512]u8 = undefined;
    const identity = composeWorkspaceIdentity(
        statusline,
        available_width,
        identity_buf[0..@min(identity_buf.len, available_bytes)],
    ) orelse return;
    appendStatusSegment(out, end, identity);
}

fn appendSessionStatusSegments(
    out: []u8,
    end: *usize,
    status_limit: usize,
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    fast_indicator_active: bool,
    statusline: StatuslineItems,
) void {
    var model_buf: [96]u8 = undefined;
    var routed_model_buf: [96]u8 = undefined;
    var safe_model_buf: [256]u8 = undefined;
    appendStatusSegment(out, end, statusModelLabel(model, statusline.routed_model, &model_buf, &routed_model_buf, &safe_model_buf));
    if (model_supports_effort and !effort.isDefault()) {
        appendStatusSegment(out, end, effort.displayLabel());
    }
    if (statusline.ultrafast_indicator_active) {
        var marker_buf: [64]u8 = undefined;
        const marker = std.mem.print(&marker_buf, "{s}{s}{s}", .{ ultrafastMarkerStyle(), fast_marker, statusline_style }) catch fast_marker;
        appendStatusSegment(out, end, marker);
    } else if (fast_indicator_active) {
        appendStatusSegment(out, end, fast_marker);
    }
    if (statusline.monitor_count > 0) {
        var monitor_buf: [32]u8 = undefined;
        appendStatusSegment(out, end, monitorCountLabel(statusline.monitor_count, &monitor_buf));
    }
    if (statusline.session_title) |title| {
        appendStatusSegment(out, end, display_width.prefixByWidth(title, max_session_title_cells));
    }
    if (statusline.context_used > 0) {
        if (statusline.context_total) |total| {
            const used_k = statusline.context_used / 1000;
            const total_k: u64 = @as(u64, total) / 1000;
            const pct = if (total > 0) (statusline.context_used * 100) / @as(u64, total) else 0;
            var ctx_buf: [48]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k/{d}k {d}%", .{ used_k, total_k, pct }) catch "");
        } else {
            const used_k = statusline.context_used / 1000;
            var ctx_buf: [32]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k", .{used_k}) catch "");
        }
    }
    appendWorkspaceIdentity(out, end, status_limit, statusline);
}

fn monitorCountLabel(count: usize, out: []u8) []const u8 {
    return std.mem.print(out, "{d} {s}", .{ count, if (count == 1) "monitor" else "monitors" }) catch "";
}

pub const subagent_status_width: u16 = 200;

pub fn buildSessionStatusLine(
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var end: usize = 0;
    const status_limit = @min(@as(usize, width), out.len);
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, false, statusline);
    if (width == 0) return "";
    // A cut leaves out the sequences of the first character it leaves out,
    // so the Ultrafast marker's color does not open with nothing after it.
    // A cut right after the marker leaves out the status style that the
    // marker ends with, too, so the line ends with it again.
    const kept = display_width.cutPrefixIgnoringAnsi(out[0..end], width);
    if (kept.len == end or statusline_style.len == 0) return kept;
    const last_escape = std.mem.findScalarLast(u8, kept, 0x1b) orelse return kept;
    if (std.mem.findLast(u8, kept, statusline_style)) |at| {
        if (last_escape >= at and last_escape < at + statusline_style.len) return kept;
    }
    if (kept.len + statusline_style.len > out.len) return kept;
    @memcpy(out[kept.len..][0..statusline_style.len], statusline_style);
    return out[0 .. kept.len + statusline_style.len];
}

/// Builds the hint line from the segments that suit `width` columns. It is not
/// cut to `width`: the caller cuts it, so it can mark the cut.
pub fn buildHintLine(
    awaiting_permission: bool,
    has_api_key: bool,
    model: []const u8,
    permission_mode: types.PermissionMode,
    fast_indicator_active: bool,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var model_buf: [96]u8 = undefined;
    var routed_model_buf: [96]u8 = undefined;
    var safe_model_buf: [256]u8 = undefined;
    const model_label = statusModelLabel(model, statusline.routed_model, &model_buf, &routed_model_buf, &safe_model_buf);
    var permission_buf: [64]u8 = undefined;
    const permission_label = permissionModeStatusLabel(permission_mode, &permission_buf);

    var end: usize = 0;
    if (!awaiting_permission and !has_api_key) {
        appendStatusSegment(out, &end, "run /login");
    }
    const status_limit = @min(@as(usize, width), out.len);
    if (leadingPermissionModeFits(status_limit, permission_label, model_label)) {
        appendStatusSegment(out, &end, permission_label);
    }
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, fast_indicator_active, statusline);
    return out[0..end];
}

pub fn buildInputLine(input: []const u8, cursor: usize, width: u16, out: []u8) InputLineView {
    const ml = countMultilineInfo(input, cursor, width);
    return buildInputLineForRow(input, cursor, ml.cursor_line, ml.total_lines, width, out);
}

pub fn inputColumnForIndex(input: []const u8, cursor: usize, target: usize, width: u16) u16 {
    const summary = visual_layout.summarize(.{ .input = input, .cursor = cursor, .terminal_cols = width }, target);
    return visual_layout.projectedAnchorColumn(summary, width);
}

fn copyVisualRowToBuffer(source: visual_layout.Source, target_row: usize, out: []u8) []const u8 {
    if (source.terminal_cols == 0 or out.len == 0) return "";

    var len: usize = 0;
    var row_started = false;
    var remaining_cells: usize = 0;
    var omitted_positive_unit = false;
    var it = visual_layout.iterator(source);
    while (it.next()) |event| switch (event) {
        .unit => |unit| {
            if (unit.row_index < target_row) continue;
            if (unit.row_index > target_row) break;
            startVisualRow(source.terminal_cols, target_row, out, &len, &row_started, &remaining_cells);
            if (remaining_cells == 0) continue;
            switch (unit.kind) {
                .text => {
                    if (unit.cell_width == 0) {
                        if (!omitted_positive_unit) appendBytesToBuffer(out, &len, source.input[unit.raw_start..unit.raw_end]);
                    } else if (unit.cell_width <= remaining_cells) {
                        appendBytesToBuffer(out, &len, source.input[unit.raw_start..unit.raw_end]);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else {
                        omitted_positive_unit = true;
                    }
                },
                .paste_placeholder => {
                    const visible = display_width.prefixByWidth(
                        source.input[unit.raw_start..unit.raw_end],
                        remaining_cells,
                    );
                    appendBytesToBuffer(out, &len, visible);
                    const emitted_width = display_width.visibleWidth(visible);
                    remaining_cells -= emitted_width;
                    omitted_positive_unit = emitted_width < unit.cell_width;
                },
                .tab => {
                    if (unit.cell_width > 0 and unit.cell_width <= remaining_cells) {
                        appendSpacesToBuffer(out, &len, unit.cell_width);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else if (unit.cell_width > 0) {
                        omitted_positive_unit = true;
                    }
                },
                .skill_token => |token_index| {
                    const token = source.skill_tokens[token_index];
                    if (unit.cell_width <= remaining_cells) {
                        appendBytesToBuffer(out, &len, token.name);
                        remaining_cells -= unit.cell_width;
                        omitted_positive_unit = false;
                    } else {
                        omitted_positive_unit = true;
                    }
                },
                .image_badge => {},
            }
        },
        .row_end => |row| {
            if (row.index < target_row) continue;
            if (row.index == target_row) startVisualRow(source.terminal_cols, target_row, out, &len, &row_started, &remaining_cells);
            break;
        },
    };
    return out[0..len];
}

fn startVisualRow(width: u16, row_index: usize, out: []u8, len: *usize, started: *bool, remaining_cells: *usize) void {
    if (started.*) return;
    started.* = true;
    const prefix = visual_layout.inputPrefix(row_index);
    const clipped = display_width.prefixByWidth(prefix.bytes, width);
    appendBytesToBuffer(out, len, clipped);
    const width_usize: usize = width;
    remaining_cells.* = if (width_usize > prefix.cell_width) width_usize - prefix.cell_width else 0;
}

fn appendBytesToBuffer(out: []u8, len: *usize, bytes: []const u8) void {
    if (bytes.len > out.len - len.*) return;
    @memcpy(out[len.* .. len.* + bytes.len], bytes);
    len.* += bytes.len;
}

fn appendSpacesToBuffer(out: []u8, len: *usize, count: usize) void {
    var i: usize = 0;
    while (i < count and len.* < out.len) : (i += 1) {
        out[len.*] = ' ';
        len.* += 1;
    }
}

test "input line wraps to the cursor row" {
    var buf: [64]u8 = undefined;
    const view = buildInputLine("abcdefghijklmnopqrstuvwxyz", 26, 16, &buf);
    try std.testing.expectEqualStrings("  opqrstuvwxyz", view.line);
    try std.testing.expectEqual(@as(u16, 15), view.cursor_col);
}

test "input line wraps without cutting emoji bytes" {
    var buf: [64]u8 = undefined;
    const view = buildInputLine("a😀b", "a😀b".len, 5, &buf);
    try std.testing.expectEqualStrings("  b", view.line);
    try std.testing.expectEqual(@as(u16, 4), view.cursor_col);
}

test "wrapped input row builder exposes all visual rows" {
    var buf: [64]u8 = undefined;
    const input = "abcdefgh";
    const ml = countMultilineInfo(input, input.len, 6);
    try std.testing.expectEqual(@as(u16, 2), ml.total_lines);
    try std.testing.expectEqual(@as(u16, 1), ml.cursor_line);

    const first = buildInputLineForRow(input, input.len, 0, ml.total_lines, 6, &buf);
    try std.testing.expectEqualStrings("❯ abcd", first.line);
    try std.testing.expectEqual(@as(u16, 0), first.cursor_col);

    const second = buildInputLineForRow(input, input.len, 1, ml.total_lines, 6, &buf);
    try std.testing.expectEqualStrings("  efgh", second.line);
    try std.testing.expectEqual(@as(u16, 6), second.cursor_col);
}

test "hard newline keeps cursor at end of previous row" {
    var buf: [64]u8 = undefined;
    const input = "abc\ndef";
    const view = buildInputLine(input, 3, 20, &buf);
    try std.testing.expectEqualStrings("❯ abc", view.line);
    try std.testing.expectEqual(@as(u16, 6), view.cursor_col);
}

test "inputColumnForIndex aligns active token under input" {
    const input = "/model openai/gpt-5 high";
    const col = inputColumnForIndex(input, input.len, "/model openai/gpt-5 ".len, 80);
    try std.testing.expectEqual(@as(u16, 23), col);
}

test "render geometry wrappers match visual layout projections" {
    const input = "abc\ndefgh";
    const source = visual_layout.Source{ .input = input, .cursor = input.len, .terminal_cols = 6 };
    const summary = visual_layout.summarize(source, "abc\n".len + 1);
    const ml = countMultilineInfo(input, input.len, 6);
    try std.testing.expectEqual(@as(u16, @intCast(summary.total_rows)), ml.total_lines);
    try std.testing.expectEqual(@as(u16, @intCast(summary.cursor.row_index)), ml.cursor_line);
    try std.testing.expectEqual(visual_layout.projectedAnchorColumn(summary, 6), inputColumnForIndex(input, input.len, "abc\n".len + 1, 6));

    try std.testing.expectEqual(@as(u16, 3), visual_layout.terminalColumn(.{ .raw_offset = 0, .row_index = 0, .content_column = 0 }, 80));
    try std.testing.expectEqual(@as(u16, 3), visual_layout.terminalColumn(.{ .raw_offset = 0, .row_index = 1, .content_column = 0 }, 80));
    try std.testing.expectEqual(@as(u16, 6), visual_layout.terminalColumn(.{ .raw_offset = 3, .row_index = 0, .content_column = 3 }, 80));
}

test "render row window stays cursor-containing for direct and restored input" {
    var buf: [128]u8 = undefined;
    inline for (.{ text_utils.repeat("x", 4096), text_utils.repeat("y", 5000) }) |input| {
        const summary = visual_layout.summarize(.{ .input = input, .cursor = input.len, .terminal_cols = 80 }, null);
        const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 4);
        try std.testing.expect(window.first_row <= summary.cursor.row_index);
        try std.testing.expect(summary.cursor.row_index < window.first_row + window.row_count);

        const view = buildInputLineForRow(input, input.len, 3, 4, 80, &buf);
        try std.testing.expect(std.mem.startsWith(u8, view.line, "  "));
        try std.testing.expect(view.cursor_col > 0);
    }
}

test "render soft-wrap boundary and earlier anchors use cursor row columns" {
    var buf: [64]u8 = undefined;
    const input = "abcd";
    const view = buildInputLine(input, 3, 5, &buf);
    try std.testing.expectEqualStrings("  d", view.line);
    try std.testing.expectEqual(@as(u16, 3), view.cursor_col);

    const earlier_anchor_col = inputColumnForIndex("abcdef", 5, 1, 5);
    try std.testing.expectEqual(@as(u16, 3), earlier_anchor_col);
}

test "render tabs use visual layout absolute tab stops" {
    const input = "\tX";
    const summary = visual_layout.summarize(.{ .input = input, .cursor = 1, .terminal_cols = 10 }, 1);
    try std.testing.expectEqual(@as(u16, 9), visual_layout.projectedAnchorColumn(summary, 10));
    try std.testing.expectEqual(@as(u16, 9), inputColumnForIndex(input, 1, 1, 10));

    const wrapped = "aaaaaa\tXY";
    const wrapped_summary = visual_layout.summarize(.{ .input = wrapped, .cursor = wrapped.len, .terminal_cols = 10 }, wrapped.len - 1);
    try std.testing.expectEqual(visual_layout.projectedAnchorColumn(wrapped_summary, 10), inputColumnForIndex(wrapped, wrapped.len, wrapped.len - 1, 10));
}

test "render width zero emits no row bytes and first cursor column" {
    var buf: [8]u8 = undefined;
    const view = buildInputLine("abc", 3, 0, &buf);
    try std.testing.expectEqualStrings("", view.line);
    try std.testing.expectEqual(@as(u16, 1), view.cursor_col);
}

// OSC 0 sets both icon/tab title and window title (OSC 2 only sets the window
// title and is ignored by iTerm2 tabs and some tab strips). Terminating with
// ST (`ESC \`) matches fx's other OSC sequences and avoids emitting stray BEL
// (`0x07`) bytes.
const terminal_title_osc_prefix = "\x1b]0;";
const terminal_title_osc_suffix = "\x1b\\";
pub const terminal_title_clear_sequence = terminal_title_osc_prefix ++ terminal_title_osc_suffix;
const terminal_title_max_content_bytes: usize = 128;
const terminal_title_max_label_bytes = terminal_title_max_content_bytes;

fn sanitizedTerminalTitleLabel(raw: []const u8, buffer: *[terminal_title_max_label_bytes]u8) []const u8 {
    const marker = "...";
    var source_index: usize = 0;
    var written: usize = 0;
    while (source_index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[source_index]) catch {
            source_index += 1;
            continue;
        };
        if (raw.len - source_index < sequence_len) break;
        const sequence = raw[source_index .. source_index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            source_index += 1;
            continue;
        };
        source_index += sequence_len;
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) continue;
        if (written + sequence_len > buffer.len) {
            written = text_utils.utf8BackwardBoundary(buffer[0..written], buffer.len - marker.len);
            @memcpy(buffer[written .. written + marker.len], marker);
            written += marker.len;
            break;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return buffer[0..written];
}

pub const TerminalTitleBuffer = [terminal_title_osc_prefix.len + terminal_title_max_content_bytes + terminal_title_osc_suffix.len]u8;

/// The OSC 0 sequence that sets the title to `label`, sanitized and bounded.
pub fn terminalTitleSequence(buffer: *TerminalTitleBuffer, label: []const u8) []const u8 {
    var label_buffer: [terminal_title_max_label_bytes]u8 = undefined;
    const sanitized = sanitizedTerminalTitleLabel(label, &label_buffer);
    var sequence: std.Io.Writer = .fixed(buffer);
    sequence.writeAll(terminal_title_osc_prefix) catch unreachable;
    sequence.writeAll(sanitized) catch unreachable;
    sequence.writeAll(terminal_title_osc_suffix) catch unreachable;
    return sequence.buffered();
}

test "terminal title sets the label with OSC 0 and ST" {
    var buffer: TerminalTitleBuffer = undefined;
    try std.testing.expectEqualStrings(
        "\x1b]0;fx v" ++ build_options.app_version ++ " | fx\x1b\\",
        terminalTitleSequence(&buffer, "fx v" ++ build_options.app_version ++ " | fx"),
    );
}

test "terminal title sanitizes and bounds untrusted labels" {
    var buffer: TerminalTitleBuffer = undefined;
    const written = terminalTitleSequence(&buffer, "safe\x07\x1b]2;owned\xc2\x9b" ++ text_utils.repeat("é", 80));
    try std.testing.expect(written.len <= terminal_title_osc_prefix.len + terminal_title_max_content_bytes + terminal_title_osc_suffix.len);
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]0;safe]2;owned"));
    try std.testing.expect(std.mem.endsWith(u8, written, "...\x1b\\"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, written, "\x07"));
    const body = written[terminal_title_osc_prefix.len .. written.len - terminal_title_osc_suffix.len];
    try std.testing.expect(std.mem.find(u8, body, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, written, "\xc2\x9b") == null);
}

test "terminal title clear restores a predictable empty state" {
    try std.testing.expectEqualStrings("\x1b]0;\x1b\\", terminal_title_clear_sequence);
}

/// What opens and closes the exit's own lines, the resume line and the
/// stopping line, drawn with `dim`. They go to stdout directly, not through
/// the grid that drops the frames' colors, so with NO_COLOR
/// (`vt_emulator.colors_enabled`) they are plain text here.
fn exitLineStyle(dim: []const u8) struct { open: []const u8, close: []const u8 } {
    if (!vt_emulator.colors_enabled) return .{ .open = "", .close = "" };
    return .{ .open = dim, .close = reset_style };
}

/// The command gets a line to itself, so selecting that line copies only the
/// command.
pub fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
    const style = exitLineStyle(dim_style);
    return std.mem.print(
        buffer,
        "{s}Resume this session with:\nfx --resume {s}{s}\n",
        .{ style.open, session_id, style.close },
    );
}

/// The resume line in fx's own theme for the terminal's mode, as the exit
/// prints it once it released a named theme: for the line a cut of the exit
/// writes, kept before that release.
pub fn formatOwnResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
    const style = exitLineStyle(shared_theme.builtin(is_light).dim_style);
    return std.mem.print(
        buffer,
        "{s}Resume this session with:\nfx --resume {s}{s}\n",
        .{ style.open, session_id, style.close },
    );
}

/// What a slow exit shows where the footer was once it gave the terminal
/// back, longest first: the exit writes the first form narrower than the
/// terminal, so the line never wraps where it is written. Another Ctrl+C cuts
/// the exit's waits (`closer.signal_cut_waits_ms`).
pub const stopping_line_forms = [_][]const u8{ "Stopping fx · ctrl+c to stop waiting", "Stopping fx" };

/// The index of the stopping line's form for a terminal `columns` wide, or
/// null when even the shortest does not fit, or the width is unknown. A form
/// fits when it leaves the last column free, so the cursor never waits to
/// wrap at the edge.
pub fn stoppingLineForm(columns: ?usize) ?usize {
    const width = columns orelse return null;
    inline for (stopping_line_forms, 0..) |form, index| {
        if (stoppingLineColumns(form) < width) return index;
    }
    return null;
}

/// Every character of the stopping line's forms is one column wide.
fn stoppingLineColumns(comptime form: []const u8) usize {
    return comptime std.unicode.utf8CountCodepoints(form) catch unreachable;
}

/// The stopping line's form `index` in fx's own theme, with no newline, so
/// the exit erases it before its last words.
pub fn formatOwnStoppingLine(buffer: []u8, index: usize) ![]const u8 {
    const style = exitLineStyle(shared_theme.builtin(is_light).dim_style);
    return std.mem.print(buffer, "{s}{s}{s}", .{ style.open, stopping_line_forms[index], style.close });
}

test "with NO_COLOR the resume line and the stopping line are plain text" {
    defer vt_emulator.colors_enabled = true;
    var buffer: [256]u8 = undefined;
    for ([_]bool{ true, false }) |colors| {
        vt_emulator.colors_enabled = colors;
        const lines = [_][]const u8{
            try formatResumeHandoff(buffer[0..128], "session-123"),
            try formatOwnResumeHandoff(buffer[128..], "session-123"),
        };
        for (lines) |line| {
            try std.testing.expectEqual(colors, std.mem.find(u8, line, "\x1b") != null);
            try std.testing.expect(std.mem.find(u8, line, "Resume this session with:\nfx --resume session-123") != null);
        }
        for (0..stopping_line_forms.len) |index| {
            const line = try formatOwnStoppingLine(&buffer, index);
            if (colors) {
                try std.testing.expect(std.mem.find(u8, line, "\x1b") != null);
            } else {
                try std.testing.expectEqualStrings(stopping_line_forms[index], line);
            }
        }
    }
}

test "the stopping line takes the longest form that leaves the last column free" {
    try std.testing.expectEqual(@as(usize, 36), stoppingLineColumns(stopping_line_forms[0]));
    try std.testing.expectEqual(@as(usize, 11), stoppingLineColumns(stopping_line_forms[1]));
    try std.testing.expectEqual(@as(?usize, null), stoppingLineForm(null));
    try std.testing.expectEqual(@as(?usize, null), stoppingLineForm(0));
    try std.testing.expectEqual(@as(?usize, null), stoppingLineForm(11));
    try std.testing.expectEqual(@as(?usize, 1), stoppingLineForm(12));
    try std.testing.expectEqual(@as(?usize, 1), stoppingLineForm(20));
    try std.testing.expectEqual(@as(?usize, 1), stoppingLineForm(36));
    try std.testing.expectEqual(@as(?usize, 0), stoppingLineForm(37));
    try std.testing.expectEqual(@as(?usize, 0), stoppingLineForm(500));
}

test "diff markers are monochrome by default and colored for selected themes" {
    const saved_truecolor = truecolorIsEnabled();
    defer {
        shared_theme.setSource(null, .none);
        setTruecolorSupport(saved_truecolor);
        initTheme(false, null);
    }

    shared_theme.setSource(null, .none);
    setTruecolorSupport(true);
    initTheme(false, null);
    try std.testing.expectEqualStrings("", diff_added_marker_style);
    try std.testing.expectEqualStrings("", diff_removed_marker_style);
    initTheme(true, null);
    try std.testing.expectEqualStrings("", diff_added_marker_style);
    try std.testing.expectEqualStrings("", diff_removed_marker_style);

    // Explicit builtin pins are configured themes even though they use the
    // same palette as the terminal-following default.
    shared_theme.setSource(null, .dark);
    initTheme(false, null);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.diff_added_marker_truecolor, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.diff_removed_marker_truecolor, diff_removed_marker_style);
    setTruecolorSupport(false);
    initTheme(true, null);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_added_marker_fallback, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_removed_marker_fallback, diff_removed_marker_style);

    // A named theme remains explicitly selected when its file is missing and
    // startup falls back to the builtin variant.
    shared_theme.setSource("missing-light", .none);
    initTheme(true, null);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_added_marker_fallback, diff_added_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_light.diff_removed_marker_fallback, diff_removed_marker_style);

    var custom = shared_theme.fx_dark;
    custom.diff_added_marker_fallback = "[custom-add]";
    custom.diff_removed_marker_fallback = "[custom-remove]";
    applyTheme(custom, null);
    try std.testing.expectEqualStrings("[custom-add]", diff_added_marker_style);
    try std.testing.expectEqualStrings("[custom-remove]", diff_removed_marker_style);
}

test "initTheme sets light mode styles" {
    initTheme(true, null);
    try std.testing.expect(is_light);
    try std.testing.expect(!std.mem.eql(u8, subtitle_style, shared_theme.fx_dark.subtitle_style));

    initTheme(false, null);
    try std.testing.expect(!is_light);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.subtitle_style, subtitle_style);
}

test "resume handoff puts the command alone on the line under its label" {
    initTheme(false, null);
    defer initTheme(false, null);

    var buffer: [128]u8 = undefined;
    const message = try formatResumeHandoff(&buffer, "session-123");
    try std.testing.expectEqualStrings(
        shared_theme.fx_dark.dim_style ++ "Resume this session with:\nfx --resume session-123\x1b[0m\n",
        message,
    );
}

test "resume handoff follows the active muted theme shade" {
    initTheme(true, null);
    defer initTheme(false, null);

    var buffer: [128]u8 = undefined;
    const message = try formatResumeHandoff(&buffer, "session-123");
    try std.testing.expectEqualStrings(
        "\x1b[38;5;247mResume this session with:\nfx --resume session-123\x1b[0m\n",
        message,
    );
}

test "a theme with its own background is drawn again only when the terminal's mode changes" {
    const saved = shared_theme.current();
    defer applyTheme(saved, null);
    defer shared_theme.resetTerminalModeForTest();
    var holly = shared_theme.fx_dark;
    holly.background = .{ .r = 0x0b, .g = 0x3d, .b = 0x0b };
    applyTheme(holly, null);
    shared_theme.noteTerminalMode(true);
    // A dark theme on a light terminal: another light report changes nothing.
    try std.testing.expect(!themeNeedsUpdate(true, null));
    try std.testing.expect(themeNeedsUpdate(false, null));
    var plain = shared_theme.fx_dark;
    plain.background = null;
    applyTheme(plain, null);
    try std.testing.expect(themeNeedsUpdate(true, null));
}

test "themeNeedsUpdate compares the active terminal background" {
    initTheme(false, .{ .r = 20, .g = 21, .b = 22 });
    defer initTheme(false, null);

    try std.testing.expect(!themeNeedsUpdate(false, null));
    try std.testing.expect(!themeNeedsUpdate(false, .{ .r = 20, .g = 21, .b = 22 }));
    try std.testing.expect(themeNeedsUpdate(false, .{ .r = 21, .g = 21, .b = 22 }));
    try std.testing.expect(themeNeedsUpdate(true, null));
}

test "initTheme selects the light inline code foreground" {
    const alloc = std.testing.allocator;
    assistant_presentation.setInlineCodeTheme(false);
    defer initTheme(false, null);

    initTheme(true, null);

    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "run `zig build` now\n", &out);
    try std.testing.expectEqualStrings("run " ++ shared_theme.fx_light.inline_code_open ++ "zig build\x1b[39m now\n", out.items);
}

test "welcomeMessage shows version and help hint" {
    const message = try welcomeMessage(std.testing.allocator);
    defer std.testing.allocator.free(message);

    try std.testing.expect(std.mem.find(u8, message, "𝒇x") != null);
    try std.testing.expect(std.mem.find(u8, message, build_options.app_version) != null);
    try std.testing.expect(std.mem.find(u8, message, "/help") != null);
}

test "welcomeMessage keeps only the app name bright" {
    initTheme(false, null);
    const message = try welcomeMessage(std.testing.allocator);
    defer std.testing.allocator.free(message);

    var label_buf: [welcome_build_label_bytes]u8 = undefined;
    const build_label = try writeBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    const expected = try std.testing.allocator.print(
        "{s}𝒇x{s}{s} {s} · Run /help for commands" ++ reset_style ++ "\n\n",
        .{ bold_style, reset_style, dim_style, build_label },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, message);
}

test "build label stays bare on the stable channel" {
    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .stable, "0.0.4", "abcdef123456");
    try std.testing.expectEqualStrings("v0.0.4", label);
}

test "dev build label carries the commit and restores the dim run after the tag" {
    initTheme(false, null);

    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .dev, "0.0.5", "abcdef123456");

    const expected = try std.testing.allocator.print(
        "v0.0.5-abcdef1 {s}[dev]{s}",
        .{ hint_style, dim_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, label);
}

test "dev build label drops an unresolved revision" {
    initTheme(false, null);

    var buf: [welcome_build_label_bytes]u8 = undefined;
    const label = try writeBuildLabel(&buf, .dev, "0.0.5", "unknown");

    const expected = try std.testing.allocator.print(
        "v0.0.5 {s}[dev]{s}",
        .{ hint_style, dim_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, label);
}

test "askHeaderMessage shows white version and muted model settings" {
    initTheme(false, null);
    const alloc = std.testing.allocator;

    var label_buf: [output_contracts.plain_build_label_bytes]u8 = undefined;
    const build_label = try output_contracts.writePlainBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );

    const fast = try askHeaderMessage(alloc, .{
        .model = "anthropic/claude-sonnet-5.5",
        .effort = "high",
        .fast_mode = true,
    });
    defer alloc.free(fast);
    const expected_fast = try alloc.print(
        "{s}𝒇x{s} {s}{s}{s}{s} · anthropic/claude-sonnet-5.5 · high · fast · fx ask --help{s}\n\n",
        .{ bold_style, reset_style, hint_style, build_label, reset_style, dim_style, reset_style },
    );
    defer alloc.free(expected_fast);
    try std.testing.expectEqualStrings(expected_fast, fast);
    try std.testing.expect(std.mem.find(u8, fast, "Run /help for commands") == null);

    const ultrafast = try askHeaderMessage(alloc, .{
        .model = "openai/gpt-6-astra",
        .fast_mode = true,
        .ultrafast_mode = true,
    });
    defer alloc.free(ultrafast);
    try std.testing.expect(std.mem.find(u8, ultrafast, " · openai/gpt-6-astra · ultrafast · fx ask --help") != null);
    try std.testing.expect(std.mem.find(u8, ultrafast, " · fast") == null);
}

test "askHeaderMessage shows help hint without empty model separator" {
    initTheme(false, null);
    const alloc = std.testing.allocator;

    var label_buf: [output_contracts.plain_build_label_bytes]u8 = undefined;
    const build_label = try output_contracts.writePlainBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    const message = try askHeaderMessage(alloc, .{});
    defer alloc.free(message);
    const expected = try alloc.print(
        "{s}𝒇x{s} {s}{s}{s}{s} · fx ask --help{s}\n\n",
        .{ bold_style, reset_style, hint_style, build_label, reset_style, dim_style, reset_style },
    );
    defer alloc.free(expected);

    try std.testing.expectEqualStrings(expected, message);
    try std.testing.expect(std.mem.find(u8, message, " ·  · ") == null);
    try std.testing.expect(std.mem.find(u8, message, "Run /help for commands") == null);
}

test "askHeaderMessage sanitizes escape sequences in model and effort" {
    initTheme(false, null);
    const alloc = std.testing.allocator;

    const message = try askHeaderMessage(alloc, .{
        .model = "evil/\x1b[31mred\x1b]0;title\x07",
        .effort = "hi\x1b[2Jgh",
    });
    defer alloc.free(message);

    try std.testing.expect(std.mem.find(u8, message, "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, message, "\x1b]0;") == null);
    try std.testing.expect(std.mem.find(u8, message, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, message, "evil/") != null);
}

test "buildHintLine does not advertise queue or alternate steering shortcuts" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{}, 120, &buf);
    try std.testing.expect(std.mem.find(u8, line, "enter queue") == null);
    try std.testing.expect(std.mem.find(u8, line, "ctrl+enter steer") == null);
}

test "buildHintLine hides effort when it is auto" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.7", .ask, false, .auto, true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.7", line);
}

test "buildHintLine hides effort for models without effort support" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .ask, false, .auto, false, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-4o", line);
}

test "the hint and status lines draw escapes in the model id as text" {
    const model = "acme/\x1b[31mred\x1b]0;owned\x07";
    var hint_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ask · \\x1b[31mred\\x1b]0;owned\\x07",
        buildHintLine(false, true, model, .ask, false, .auto, false, .{}, 120, &hint_buf),
    );
    var status_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\\x1b[31mred\\x1b]0;owned\\x07",
        buildSessionStatusLine(model, .auto, false, .{}, 120, &status_buf),
    );
}

test "buildHintLine uses a monochrome lightning marker for fast mode" {
    initTheme(false, null);
    defer initTheme(false, null);

    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .ask, true, types.ReasoningEffort.literal("low"), true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.8 · low · ⚡︎", line);
    try std.testing.expectEqual(@as(usize, 25), display_width.visibleWidthIgnoringAnsi(line));
}

test "buildHintLine uses one vivid yellow lightning marker for Ultrafast in both themes" {
    const terminal_engine = @import("../core/terminal/engine.zig");
    defer initTheme(false, null);
    defer setTruecolorSupport(true);
    for ([_]bool{ false, true }) |light| {
        initTheme(light, null);
        for ([_]bool{ true, false }) |truecolor| {
            setTruecolorSupport(truecolor);
            var buf: [128]u8 = undefined;
            const line = buildHintLine(false, true, "openai/gpt-6-astra", .auto, true, types.ReasoningEffort.literal("xhigh"), true, .{ .ultrafast_indicator_active = true }, 80, &buf);
            var expected_buf: [128]u8 = undefined;
            const yellow = if (truecolor) "\x1b[38;2;255;204;0m" else "\x1b[38;5;220m";
            const expected = try std.mem.print(&expected_buf, "{s}auto{s} · gpt-6-astra · xhigh · {s}⚡︎{s}", .{ permission_auto_style, statusline_style, yellow, statusline_style });
            try std.testing.expectEqualStrings(expected, line);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "⚡︎"));
            try std.testing.expectEqual(@as(usize, 31), display_width.visibleWidthIgnoringAnsi(line));
            var grid = try terminal_engine.Grid.init(std.testing.allocator, 80, 1);
            defer grid.deinit();
            try grid.feed(line);
            const marker_color: terminal_engine.Color = if (truecolor) .{ .rgb = .{ .r = 255, .g = 204, .b = 0 } } else .{ .indexed = 220 };
            var markers: usize = 0;
            for (grid.cells) |cell| {
                if (cell.codepoint != 0x26a1) continue;
                markers += 1;
                try std.testing.expect(cell.style.fg.eql(marker_color));
                try std.testing.expect(!cell.style.flags.dim);
            }
            try std.testing.expectEqual(@as(usize, 1), markers);
            try std.testing.expect(grid.current_style.fg.eql(.{ .indexed = if (light) 241 else 245 }));
        }
    }
}

test "buildHintLine shows effort when active" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, types.ReasoningEffort.literal("high"), true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5 · high", line);
}

test "buildHintLine shows full context usage" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .ask, false, .auto, true, .{
        .context_used = 43_000,
        .context_total = 1_000_000,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.8 · 43k/1000k 4%", line);
}

test "buildHintLine shows context usage without a known total" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .context_used = 163_000,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5 · 163k", line);
}

test "buildHintLine shows the session title" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = "add a session name display",
    }, 200, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · add a session name display",
        line,
    );
}

test "buildHintLine clips an overlong session title on a character boundary" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = "ααααααααααααααααααααααααααααααααααααααααα",
    }, 200, &buf);
    try std.testing.expect(std.mem.startsWith(u8, line, "ask · gpt-5 · "));
    const title = line["ask · gpt-5 · ".len..];
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));
    try std.testing.expectEqual(@as(usize, 32), display_width.visibleWidth(title));
}

test "buildHintLine counts the running monitors, and shows none when no monitor runs" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · 1 monitor",
        buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{ .monitor_count = 1 }, 80, &buf),
    );
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · 3 monitors · fix the build",
        buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{ .monitor_count = 3, .session_title = "fix the build" }, 80, &buf),
    );
    try std.testing.expectEqualStrings(
        "ask · gpt-5",
        buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{ .monitor_count = 0 }, 80, &buf),
    );
}

test "buildHintLine omits the session segment when no title is cached" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .session_title = null,
    }, 80, &buf);
    try std.testing.expectEqualStrings("ask · gpt-5", line);
}

test "buildHintLine shows the workspace and Git branch" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/workspace/code/fx",
        .git_branch = "feature/statusline",
    }, 100, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /workspace/code/fx (feature/statusline)",
        line,
    );
}

test "buildHintLine keeps workspace and branch readable at narrow widths" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/a/very/long/path/to/fx-repo",
        .git_branch = "feature/statusline",
    }, 36, &buf);
    try std.testing.expectEqual(@as(usize, 36), display_width.visibleWidthIgnoringAnsi(line));
    try std.testing.expect(std.mem.startsWith(u8, line, "ask · gpt-5 · "));
    try std.testing.expect(std.mem.find(u8, line, "fx-repo") != null);
    try std.testing.expect(std.mem.find(u8, line, "feature/") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "…)"));
}

test "buildHintLine workspace identity does not displace existing status segments" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .auto, true, types.ReasoningEffort.literal("xhigh"), true, .{
        .workspace_label = "/a/very/long/path/to/the/active/workspace",
        .git_branch = "feature/statusline",
        .context_used = 1_000,
        .context_total = 100_000,
    }, 60, &buf);
    try std.testing.expect(std.mem.find(u8, line, "xhigh") != null);
    try std.testing.expect(std.mem.find(u8, line, "⚡︎") != null);
    try std.testing.expect(std.mem.find(u8, line, "1k/100k 1%") != null);
}

test "buildHintLine shows a non-Git workspace without branch punctuation" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/tmp/plain-workspace",
    }, 80, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /tmp/plain-workspace",
        line,
    );
}

test "buildHintLine labels detached HEAD" {
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{
        .workspace_label = "/tmp/fx",
        .git_branch = "detached:0123456789ab",
    }, 80, &buf);
    try std.testing.expectEqualStrings(
        "ask · gpt-5 · /tmp/fx (detached:0123456789ab)",
        line,
    );
}

test "buildHintLine keeps system labels and dot separators" {
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, false, "anthropic/claude-opus-4.8", .auto, true, types.ReasoningEffort.literal("low"), true, .{
        .context_used = 43_000,
        .context_total = 1_000_000,
    }, 256, &buf);
    const expected = try std.testing.allocator.print(
        "run /login · {s}auto{s} · opus 4.8 · low · ⚡︎ · 43k/1000k 4%",
        .{ permission_auto_style, statusline_style },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(
        expected,
        line,
    );
}

test "buildHintLine skips an over-capacity segment without a dangling dot" {
    var buf: [16]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.7", .ask, true, .auto, true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask · opus 4.7", line);
}

test "buildHintLine colors auto mode with theme accent" {
    initTheme(false, null);
    const dark_accent = permission_auto_style;
    const dark_status = statusline_style;
    var dark_buf: [128]u8 = undefined;
    const dark_line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 80, &dark_buf);
    const dark_expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ dark_accent, dark_status });
    defer std.testing.allocator.free(dark_expected);
    try std.testing.expectEqualStrings(dark_expected, dark_line);

    initTheme(true, null);
    defer initTheme(false, null);
    try std.testing.expect(!std.mem.eql(u8, permission_auto_style, dark_accent));
    var light_buf: [128]u8 = undefined;
    const light_line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 80, &light_buf);
    const light_expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ permission_auto_style, statusline_style });
    defer std.testing.allocator.free(light_expected);
    try std.testing.expectEqualStrings(light_expected, light_line);
}

test "buildHintLine renders full access with subdued permission styling" {
    initTheme(false, null);
    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .yolo, false, .auto, false, .{}, 80, &buf);
    const expected = try std.testing.allocator.print(
        "{s}full access{s} · gpt-4o",
        .{ permission_auto_style, statusline_style },
    );
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, line);
}

test "buildHintLine fits styled auto mode by visible width" {
    initTheme(false, null);
    defer initTheme(false, null);

    var buf: [128]u8 = undefined;
    const line = buildHintLine(false, true, "openai/gpt-4o", .auto, false, .auto, false, .{}, 13, &buf);
    const expected = try std.testing.allocator.print("{s}auto{s} · gpt-4o", .{ permission_auto_style, statusline_style });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, line);
    try std.testing.expectEqual(@as(usize, 13), display_width.visibleWidthIgnoringAnsi(line));
    try std.testing.expect(std.mem.endsWith(u8, line, "gpt-4o"));
}

test "the hint line cuts a workspace name without the marks of the character it leaves out" {
    // From #4651's deep review: the cut workspace name started with the
    // accent of the character it left out, which joined the "…" before it.
    var buf: [256]u8 = undefined;
    const line = buildHintLine(false, true, "m", .ask, false, .auto, false, .{ .workspace_label = "\u{6f22}\u{0301}Z" }, 12, &buf);
    try std.testing.expectEqualStrings("ask · m · …Z", line);
}

test "the hint and status lines name the model an alias was routed to after the model" {
    var buf: [256]u8 = undefined;
    const routed: StatuslineItems = .{ .routed_model = "anthropic/claude-sonnet-4.5" };
    try std.testing.expectEqualStrings("ask · team-alias → sonnet 4.5", buildHintLine(false, true, "vmc/team-alias", .ask, false, .auto, false, routed, 80, &buf));
    try std.testing.expectEqualStrings("team-alias → sonnet 4.5", buildSessionStatusLine("vmc/team-alias", .auto, false, routed, 80, &buf));
    try std.testing.expectEqualStrings("team-alias", buildSessionStatusLine("vmc/team-alias", .auto, false, .{}, 80, &buf));
    try std.testing.expectEqualStrings("gpt-5", buildSessionStatusLine("vmc/gpt-5", .auto, false, .{ .routed_model = "openai/gpt-5" }, 80, &buf));
    try std.testing.expectEqualStrings("team-alias → gpt-5\\x1b[2J", buildSessionStatusLine("vmc/team-alias", .auto, false, .{ .routed_model = "openai/gpt-5\x1b[2J" }, 80, &buf));
    try std.testing.expectEqualStrings("team-alias → sonnet 4.5", buildHintLine(false, true, "vmc/team-alias", .ask, false, .auto, false, routed, 24, &buf));
}

test "buildSessionStatusLine reuses model effort and context formatting" {
    var buf: [128]u8 = undefined;
    const line = buildSessionStatusLine(
        "google/gemini-3.8-flash",
        types.ReasoningEffort.literal("high"),
        true,
        .{ .context_used = 12_000, .context_total = 100_000 },
        100,
        &buf,
    );
    try std.testing.expectEqualStrings("gemini-3.8-flash · high · 12k/100k 12%", line);
}

test "buildSessionStatusLine cuts at the Ultrafast marker without leaving its color open" {
    const terminal_engine = @import("../core/terminal/engine.zig");
    defer initTheme(false, null);
    defer setTruecolorSupport(true);
    initTheme(false, null);
    setTruecolorSupport(false);
    const yellow = "\x1b[38;5;220m";
    const status_fg: terminal_engine.Color = .{ .indexed = 245 };
    const items: StatuslineItems = .{ .ultrafast_indicator_active = true, .monitor_count = 1 };

    var want_buf: [128]u8 = undefined;
    const Case = struct { width: u16, want: []const u8, fg: terminal_engine.Color };
    const cases = [_]Case{
        // The cut comes right before the marker: its color stays out.
        .{ .width = 22, .want = "gpt-6-astra · xhigh · ", .fg = .default },
        .{ .width = 23, .want = "gpt-6-astra · xhigh · ", .fg = .default },
        // The cut comes right after the marker: the status style comes back.
        .{
            .width = 24,
            .want = try std.mem.print(want_buf[0..64], "gpt-6-astra · xhigh · {s}⚡︎{s}", .{ yellow, statusline_style }),
            .fg = status_fg,
        },
        // Past the marker, the status style it ends with is there once.
        .{
            .width = 26,
            .want = try std.mem.print(want_buf[64..], "gpt-6-astra · xhigh · {s}⚡︎{s} ·", .{ yellow, statusline_style }),
            .fg = status_fg,
        },
    };
    for (cases) |case| {
        var buf: [256]u8 = undefined;
        const line = buildSessionStatusLine("openai/gpt-6-astra", types.ReasoningEffort.literal("xhigh"), true, items, case.width, &buf);
        try std.testing.expectEqualStrings(case.want, line);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= case.width);
        var grid = try terminal_engine.Grid.init(std.testing.allocator, 80, 1);
        defer grid.deinit();
        try grid.feed(line);
        try std.testing.expect(grid.current_style.fg.eql(case.fg));
    }
}
