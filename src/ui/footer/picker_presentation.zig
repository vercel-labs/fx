const std = @import("std");
const experiment_build = @import("../../core/config/experiment_build.zig");
const auth_runtime = @import("../../core/auth/auth_runtime.zig");
const credentials = @import("../../core/auth/credentials.zig");
const login_flow = @import("../../core/auth/login_flow.zig");
const picker_state = @import("../../core/input/picker_state.zig");
const mention_picker = @import("../../core/input/mention_picker.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const display_width = @import("../../core/shared/display_width.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const list_window = @import("../../core/shared/list_window.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const ui_render = @import("../render.zig");
const input_presentation = @import("input_presentation.zig");
const menu_frame = @import("menu_frame.zig");
const row_text = @import("row_text.zig");
const usage_presentation = @import("usage_presentation.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
pub const inline_picker_column_gap_width: usize = 4;
const team_query_prefix = "Vercel team · Search: ";
const compact_team_query_prefix = "Search: ";

const TeamQueryProjection = struct {
    prefix: []const u8,
    query: []const u8,

    fn cursorColumn(self: TeamQueryProjection, width: u16) u16 {
        const content_end = display_width.visibleWidth(self.prefix) +
            display_width.visibleWidth(self.query) + 1;
        return @intCast(@min(content_end, width));
    }
};

pub fn authPickerQueryCursorColumn(view: auth_runtime.PickerView, width: u16) ?u16 {
    if (view.stage != .change_team or width == 0) return null;
    return teamQueryProjection(view.team_query, width).cursorColumn(width);
}

fn teamQueryProjection(query: []const u8, width: u16) TeamQueryProjection {
    const available: usize = width;
    if (query.len == 0) return .{
        .prefix = display_width.prefixByWidth(team_query_prefix, available),
        .query = "",
    };

    const prefix = if (display_width.visibleWidth(team_query_prefix) < available)
        team_query_prefix
    else if (display_width.visibleWidth(compact_team_query_prefix) < available)
        compact_team_query_prefix
    else
        "";
    const query_width = available - display_width.visibleWidth(prefix);
    return .{
        .prefix = prefix,
        .query = display_width.suffixByWidth(query, query_width),
    };
}

fn authPickerRowCount(view: auth_runtime.PickerView) u16 {
    if (view.stage == .sign_in) {
        return switch (view.sign_in_source) {
            .chatgpt_subscription => 4,
            .grok_subscription, .google_subscription => if (view.sign_in_code_visible) 7 else 5,
            else => 7,
        };
    }
    if (view.stage == .api_key) return 4;
    if (view.stage == .root and view.include_skip) return 20;
    if (isSetupListStage(view.stage)) {
        const detail_count = view.selectedDetailLines().len;
        return @intCast(2 + @max(view.choiceCount(), 1) + if (detail_count > 0) 1 + detail_count else 0);
    }
    return @intCast(1 + @max(view.choiceCount(), 1));
}

fn isSetupListStage(stage: auth_runtime.PickerStage) bool {
    return switch (stage) {
        .root, .connections, .provider, .change_team, .switch_credential => true,
        .sign_in, .api_key => false,
    };
}

fn setupChoiceLabel(view: auth_runtime.PickerView, choice: auth_runtime.Choice) []const u8 {
    return switch (view.stage) {
        .root => switch (choice) {
            .action => |action| switch (action) {
                .connections => "Connections",
                .switch_provider => "Model provider",
                .change_team => "Vercel team",
                .switch_credential => "Credential source",
                .login, .chatgpt_login, .grok_login, .google_login, .gemini_api_key, .setup, .automatic => "",
            },
            .provider, .source, .team => "",
        },
        .connections => switch (choice) {
            .action => |action| switch (action) {
                .login => "Vercel account",
                .chatgpt_login => "Codex subscription",
                .grok_login => "Grok subscription",
                .google_login => view.googlePlanLabel(),
                .gemini_api_key => "Gemini API key",
                .setup => "AI Gateway API key",
                .connections, .change_team, .switch_credential, .switch_provider, .automatic => "",
            },
            .provider, .source, .team => "",
        },
        .provider, .change_team, .switch_credential => view.choiceLabel(choice),
        .sign_in, .api_key => "",
    };
}

fn setupChoiceValue(view: auth_runtime.PickerView, choice: auth_runtime.Choice) []const u8 {
    return switch (view.stage) {
        .root => switch (choice) {
            .action => |action| switch (action) {
                .connections => if (view.available_sources.count() > 0) "connected" else "not connected",
                .switch_provider => view.choiceLabel(.{ .provider = view.active_provider }),
                .change_team => changeTeamSetupValue(view),
                .switch_credential => if (view.active_source != null)
                    view.activeSourceLabel()
                else
                    "not connected",
                .login, .chatgpt_login, .grok_login, .google_login, .gemini_api_key, .setup, .automatic => "",
            },
            .provider, .source, .team => "",
        },
        .connections => switch (choice) {
            .action => |action| switch (action) {
                .login => if (view.fx_login_session_available) "connected" else "not connected",
                .chatgpt_login => if (view.available_sources.contains(.chatgpt_subscription)) "connected" else "not connected",
                .grok_login => if (view.available_sources.contains(.grok_subscription)) "connected" else "not connected",
                .google_login => if (view.available_sources.contains(.google_subscription)) "connected" else "not connected",
                .gemini_api_key => if (view.available_sources.contains(.gemini_api_key)) "connected" else "not connected",
                .setup => if (view.available_sources.contains(.stored_key))
                    "stored"
                else if (view.available_sources.contains(.ai_gateway_api_key))
                    "environment"
                else
                    "not configured",
                .connections, .change_team, .switch_credential, .switch_provider, .automatic => "",
            },
            .provider, .source, .team => "",
        },
        .provider, .change_team, .switch_credential => view.choiceDescription(choice),
        .sign_in, .api_key => "",
    };
}

fn changeTeamSetupValue(view: auth_runtime.PickerView) []const u8 {
    if (view.team_list_loading) return auth_runtime.team_list_loading_label;
    if (!view.fx_login_session_available) return "sign in to manage";
    return if (view.current_team != null) "selected" else "choose a team";
}

fn detailValueColumn(width: u16) usize {
    const width_usize: usize = width;
    const minimum = display_width.visibleWidth("  AI Gateway API key") + 2;
    return @min(width_usize, @max(width_usize * 2 / 3, minimum));
}

fn composeSetupChoiceRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    choice: auth_runtime.Choice,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0) return row;

    const selected = view.choiceIsSelected(choice);
    const enabled = view.choiceEnabled(choice);
    const style = if (selected and enabled) ui_render.selected_completion_style else ui_render.dim_style;
    try row.appendSlice(alloc, style);
    try row.appendSlice(alloc, if (selected and enabled) "› " else "  ");

    const value_col = detailValueColumn(width);
    const label_width = value_col -| 2;
    try row_text.appendSingleLineEllipsized(
        alloc,
        &row,
        setupChoiceLabel(view, choice),
        label_width,
    );
    try row.appendSlice(alloc, ui_render.reset_style);

    if (value_col < width) {
        try row_text.appendSpacesToColumn(alloc, &row, value_col);
        try row.appendSlice(alloc, style);
        try row_text.appendSingleLineEllipsized(
            alloc,
            &row,
            setupChoiceValue(view, choice),
            @as(usize, width) - value_col,
        );
        try row.appendSlice(alloc, ui_render.reset_style);
    }
    return row;
}

fn composeSetupHeaderRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (view.stage == .change_team) {
        const projection = teamQueryProjection(view.team_query, width);
        try row_text.appendClipped(alloc, &row, projection.prefix, width);
        const remaining: u16 = width -| @as(u16, @intCast(display_width.visibleWidth(projection.prefix)));
        const query = try text_utils.dupeWithoutControls(alloc, projection.query);
        defer alloc.free(query);
        try row_text.appendClipped(alloc, &row, query, remaining);
    } else {
        const heading = switch (view.stage) {
            .root => "Setup",
            .connections => "Connections",
            .provider => "Model provider",
            .switch_credential => "Credential source",
            .sign_in, .api_key, .change_team => unreachable,
        };
        try row_text.appendClipped(alloc, &row, heading, width);
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeSetupEmptyRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, switch (view.stage) {
        .provider => "  No providers available",
        .change_team => if (view.team_query.len == 0)
            "  No Vercel teams available"
        else
            "  No matching Vercel teams",
        .switch_credential => "  No credentials available",
        .root, .connections, .sign_in, .api_key => "",
    }, width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeSetupPickerRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    row_index: u16,
    row_count: u16,
    width: u16,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= row_count) return .empty;
    if (row_count == 1) {
        if (view.stage == .change_team) return composeSetupHeaderRow(alloc, view, width);
        const selected = view.selected_choice orelse return composeSetupEmptyRow(alloc, view, width);
        return composeSetupChoiceRow(alloc, view, selected, width);
    }
    if (row_index == 0) return composeSetupHeaderRow(alloc, view, width);

    const choice_start: u16 = if (row_count >= 3) 2 else 1;
    if (row_index < choice_start) return .empty;
    if (view.choiceCount() == 0) return composeSetupEmptyRow(alloc, view, width);

    const detail_lines = view.selectedDetailLines();
    const detail_reserved: u16 = if (detail_lines.len > 0 and row_count >= choice_start + 2 + detail_lines.len)
        @intCast(1 + detail_lines.len)
    else
        0;
    if (detail_reserved > 0 and row_index >= row_count - detail_reserved) {
        const detail_offset = row_index - (row_count - detail_reserved);
        if (detail_offset == 0) return .empty;
        return composeSetupDetailRow(alloc, detail_lines[detail_offset - 1], width);
    }

    const window = pickerWindow(
        view.choiceCount(),
        view.selectedIndex(),
        row_count - choice_start - detail_reserved,
    );
    const choice_index = window.start + row_index - choice_start;
    if (choice_index >= window.end) return .empty;
    const choice = view.choiceAt(choice_index) orelse return .empty;
    return composeSetupChoiceRow(alloc, view, choice, width);
}

fn composeSetupDetailRow(
    alloc: Allocator,
    detail: []const u8,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width <= 2) return row;
    try row.appendSlice(alloc, ui_render.dim_style);
    try row.appendSlice(alloc, "  ");
    try row_text.appendTerminalSafeSingleLine(alloc, &row, detail, @as(usize, width) - 2);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub noinline fn composeAuthPickerRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    row_index: u16,
    row_count: u16,
    width: u16,
) !std.ArrayList(u8) {
    if (view.stage == .sign_in) {
        const source_row_index = signInProjectedRowIndex(
            view.sign_in,
            view.sign_in_source,
            view.sign_in_code_visible,
            row_index,
            row_count,
        );
        return composeSignInPickerRow(
            alloc,
            view.sign_in,
            view.sign_in_source,
            view.sign_in_code_visible,
            view.sign_in_code_mask_count,
            source_row_index,
            width,
        );
    }
    if (view.stage == .api_key) {
        return composeApiKeyPickerRow(alloc, view, row_index, width);
    }
    if (view.stage == .root and view.include_skip) {
        return composeOnboardingPickerRow(alloc, view, row_index, row_count, width);
    }
    if (isSetupListStage(view.stage)) {
        return composeSetupPickerRow(alloc, view, row_index, row_count, width);
    }
    unreachable;
}

fn signInProjectedRowIndex(
    snapshot: login_flow.SignInSnapshot,
    source: credentials.Source,
    manual_code_visible: bool,
    row_index: u16,
    row_count: u16,
) u16 {
    const codex_priority = [_]u16{ 2, 0, 3, 1 };
    if (source == .chatgpt_subscription) {
        return prioritizedRowIndex(4, &codex_priority, row_index, row_count);
    }
    const browser_priority = [_]u16{ 2, 3, 0, 4, 1 };
    if ((source == .grok_subscription or source == .google_subscription) and !manual_code_visible) {
        return prioritizedRowIndex(5, &browser_priority, row_index, row_count);
    }

    const manual_code_priority = [_]u16{ 5, 4, 2, 0, 6, 3, 1 };
    const device_code_priority = [_]u16{ 2, 3, 6, 0, 5, 1, 4 };
    const priority = if (snapshot.accepts_manual_code)
        &manual_code_priority
    else
        &device_code_priority;
    return prioritizedRowIndex(7, priority, row_index, row_count);
}

fn prioritizedRowIndex(
    source_row_count: u16,
    priority: []const u16,
    row_index: u16,
    row_count: u16,
) u16 {
    if (row_count >= source_row_count) return row_index;
    var projected_index: u16 = 0;
    for (0..source_row_count) |source_row| {
        for (priority[0..@min(row_count, priority.len)]) |included_row| {
            if (source_row != included_row) continue;
            if (projected_index == row_index) return @intCast(source_row);
            projected_index += 1;
            break;
        }
    }
    return source_row_count -| 1;
}

const onboarding_note = "   ⚠︎ Note: fx is experimental and defaults to auto mode.";
const onboarding_note_link = onboarding_note ++ " \x1b]8;id=fx-onboarding;https://fx.sh/docs/stability\x1b\\\x1b[4mLearn more\x1b[24m\x1b]8;;\x1b\\";

fn onboardingProjectedRowIndex(view: auth_runtime.PickerView, row_index: u16, row_count: u16) u16 {
    if (row_count >= 20) return row_index;

    const selected_row: u16 = 8 + @as(u16, @intCast(view.selectedIndex()));
    const priority = [_]u16{ selected_row, 13, 9, 10, 11, 12, 8, 17, 7, 14, 5, 0, 2, 3, 6, 15, 16, 1, 4, 18, 19 };

    var projected_index: u16 = 0;
    for (0..20) |source_row| {
        for (priority[0..@min(row_count, priority.len)]) |included_row| {
            if (source_row != included_row) continue;
            if (projected_index == row_index) return @intCast(source_row);
            projected_index += 1;
            break;
        }
    }
    return 19;
}

fn composeOnboardingPickerRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    row_index: u16,
    row_count: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0) return row;

    const source_row_index = onboardingProjectedRowIndex(view, row_index, row_count);
    const maybe_choice_index: ?usize = switch (source_row_index) {
        8 => 0,
        9 => 1,
        10 => 2,
        11 => 3,
        12 => 4,
        13 => 5,
        else => null,
    };
    if (maybe_choice_index) |choice_index| {
        const choice = view.choiceAt(choice_index) orelse return row;
        const selected = view.choiceIsSelected(choice);
        try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
        var label_buf: [96]u8 = undefined;
        const label = std.mem.print(
            &label_buf,
            "{s}{s}",
            .{ if (selected) "   › " else "     ", view.choiceLabel(choice) },
        ) catch view.choiceLabel(choice);
        try row_text.appendClipped(alloc, &row, label, width);
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    try row.appendSlice(alloc, ui_render.hint_style);
    const label = switch (source_row_index) {
        0 => "   Welcome to fx",
        1 => "",
        2 => "   fx can access AI models with an account, subscription, or API key.",
        3 => "   Choose a sign-in option below, or add your own API key.",
        4 => "",
        5 => "   You can change this anytime with /provider.",
        6 => "",
        7 => "   Get started",
        14 => if (display_width.visibleWidthIgnoringAnsi(onboarding_note_link) <= width) onboarding_note_link else onboarding_note,
        15, 16 => "",
        17 => "   esc to set up later · explore all commands with /help",
        18, 19 => "",
        else => "",
    };
    try row_text.appendClipped(alloc, &row, label, width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The device page as a link, the way Codex and Grok open theirs; null when
/// the address can't be a link target, its link is longer than a terminal
/// grid reads, or the row is too narrow for it.
fn vercelOpenLabel(buf: []u8, url: []const u8, width: u16) ?[]const u8 {
    if (!text_utils.isLinkTarget(url) or !vt_emulator.linkFits("id=fx-vercel-auth", url)) return null;
    const label = std.mem.print(
        buf,
        "   Open   \x1b]8;id=fx-vercel-auth;{s}\x1b\\\x1b[4mAuthorize with Vercel\x1b[24m\x1b]8;;\x1b\\",
        .{url},
    ) catch return null;
    return if (display_width.visibleWidthIgnoringAnsi(label) <= width) label else null;
}

fn composeSignInPickerRow(
    alloc: Allocator,
    snapshot: login_flow.SignInSnapshot,
    source: credentials.Source,
    manual_code_visible: bool,
    manual_code_mask_count: usize,
    row_index: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0) return row;
    const accepts_manual_code = snapshot.accepts_manual_code;

    const subscription_source = source == .chatgpt_subscription or
        source == .grok_subscription or
        source == .google_subscription;
    if (subscription_source and row_index == 0) {
        try row.appendSlice(alloc, ui_render.dim_style);
        const value_col = detailValueColumn(width);
        const status = switch (snapshot.state) {
            .idle => "Preparing sign-in…",
            .polling => "Waiting for authorization…",
            .saving => "Saving sign-in…",
            .succeeded => "Authorization complete",
            .failed => "Sign-in failed",
            .cancelled => "Sign-in cancelled",
        };
        const status_col = @max(
            value_col,
            @as(usize, width) -| display_width.visibleWidth(status),
        );
        try row_text.appendSingleLineEllipsized(
            alloc,
            &row,
            switch (source) {
                .chatgpt_subscription => "Sign in with Codex",
                .grok_subscription => "Sign in with Grok",
                .google_subscription => "Sign in with Google (AI Ultra)",
                else => unreachable,
            },
            value_col,
        );
        if (status_col < width) {
            try row_text.appendSpacesToColumn(alloc, &row, status_col);
            try row_text.appendSingleLineEllipsized(
                alloc,
                &row,
                status,
                @as(usize, width) - status_col,
            );
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    if (subscription_source and row_index == 2) {
        try row.appendSlice(alloc, ui_render.selected_completion_style);
        const prefix = "  Open   ";
        try row_text.appendClipped(alloc, &row, prefix, width);
        const used: u16 = @intCast(@min(display_width.visibleWidth(prefix), width));
        const remaining = width -| used;
        if (remaining > 0) {
            const params: []const u8 = switch (source) {
                .chatgpt_subscription => "id=fx-codex-auth",
                .grok_subscription => "id=fx-grok-auth",
                .google_subscription => "id=fx-google-auth",
                else => unreachable,
            };
            // The provider's address is a link only when it can be a link
            // target and its link fits what a terminal grid reads; otherwise
            // the label is drawn as text.
            const uri = snapshot.verification_uri;
            const linked = text_utils.isLinkTarget(uri) and vt_emulator.linkFits(params, uri);
            if (linked) {
                try row.appendSlice(alloc, "\x1b]8;");
                try row.appendSlice(alloc, params);
                try row.append(alloc, ';');
                try row.appendSlice(alloc, uri);
                try row.appendSlice(alloc, "\x1b\\\x1b[4m");
            }
            try row_text.appendClipped(
                alloc,
                &row,
                switch (source) {
                    .chatgpt_subscription => "Authorize with Codex",
                    .grok_subscription => "Authorize with Grok",
                    .google_subscription => "Continue with Google",
                    else => unreachable,
                },
                remaining,
            );
            if (linked) try row.appendSlice(alloc, "\x1b[24m\x1b]8;;\x1b\\");
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    if ((source == .grok_subscription or source == .google_subscription) and !manual_code_visible) {
        try row.appendSlice(alloc, ui_render.dim_style);
        if (row_index == 3) {
            try row_text.appendClipped(
                alloc,
                &row,
                if (source == .google_subscription)
                    "  Browser didn't return? press tab to paste the callback URL"
                else
                    "  Browser didn't return? press tab to enter a code",
                width,
            );
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }

    try row.appendSlice(
        alloc,
        if ((accepts_manual_code and row_index == 5) or
            (!accepts_manual_code and (row_index == 2 or row_index == 3)))
            ui_render.selected_completion_style
        else
            ui_render.dim_style,
    );
    if ((source == .grok_subscription or source == .google_subscription) and manual_code_visible and row_index == 4) {
        try row_text.appendClipped(
            alloc,
            &row,
            if (source == .google_subscription)
                "  Paste the full callback URL from your browser"
            else
                "  Paste the code shown by xAI",
            width,
        );
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    if ((source == .grok_subscription or source == .google_subscription) and manual_code_visible and row_index == 5) {
        const prefix = "  ┃ ";
        try row_text.appendClipped(alloc, &row, prefix, width);
        const used: u16 = @intCast(@min(display_width.visibleWidth(prefix), width));
        if (manual_code_mask_count == 0) {
            try row.appendSlice(alloc, ui_render.dim_style);
            const placeholder = if (source == .google_subscription)
                "Paste the full callback URL (http://127.0.0.1:...)"
            else
                "Paste or type the code";
            try row_text.appendClipped(alloc, &row, placeholder, width -| used);
        } else {
            const visible_mask_count = @min(manual_code_mask_count, width -| used);
            for (0..visible_mask_count) |_| try row.appendSlice(alloc, "•");
        }
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    if ((source == .grok_subscription or source == .google_subscription) and manual_code_visible and row_index == 6) {
        try row.appendSlice(alloc, ui_render.reset_style);
        return row;
    }
    var label_buf: [512]u8 = undefined;
    // The address and the code come from the sign-in server, so as text they
    // draw with visible escapes and never reach the terminal as sequences
    // (RULES S8).
    const label = switch (row_index) {
        0 => if (source == .chatgpt_subscription)
            "   Sign in with Codex"
        else if (source == .grok_subscription)
            "   Sign in with Grok"
        else if (source == .google_subscription)
            "   Sign in with Google (AI Ultra)"
        else
            "   Sign in with Vercel",
        1, 4 => "",
        2 => if (snapshot.preparing) "" else vercelOpenLabel(&label_buf, snapshot.verification_uri, width) orelse std.mem.print(
            &label_buf,
            "   Open   {f}",
            .{text_utils.terminalSafe(snapshot.verification_uri)},
        ) catch if (source == .chatgpt_subscription)
            "   Open the Codex authorization page"
        else if (source == .grok_subscription)
            "   Open the Grok authorization page"
        else if (source == .google_subscription)
            "   Open the Google authorization page"
        else
            "   Open the Vercel device authorization page",
        3 => if (snapshot.user_code.len == 0)
            ""
        else
            std.mem.print(
                &label_buf,
                "   Code   {f}",
                .{text_utils.terminalSafe(snapshot.user_code)},
            ) catch "   Code unavailable",
        5 => if (snapshot.preparing) "   Preparing sign-in…" else switch (snapshot.state) {
            .idle => "   Preparing sign-in…",
            .polling => "   Waiting for authorization…",
            .saving => "   Saving sign-in…",
            .succeeded => "   Authorization complete",
            .failed => "   Sign-in failed",
            .cancelled => "   Sign-in cancelled",
        },
        6 => if (accepts_manual_code)
            "   enter submits or reopens browser · esc cancels"
        else
            "   enter reopens browser · esc cancels",
        else => "",
    };
    try row_text.appendClipped(alloc, &row, label, width);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn composeApiKeyPickerRow(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    row_index: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0) return row;

    try row.appendSlice(alloc, if (row_index == 1)
        ui_render.selected_completion_style
    else
        ui_render.dim_style);
    switch (row_index) {
        0 => try row_text.appendClipped(
            alloc,
            &row,
            if (view.api_key_target == .google)
                "   Paste your Gemini API key"
            else
                "   Paste your AI Gateway API key",
            width,
        ),
        1 => {
            try row_text.appendClipped(alloc, &row, "   ┃ ", width);
            if (view.api_key_mask_count == 0) {
                try row.appendSlice(alloc, ui_render.dim_style);
                try row_text.appendClipped(alloc, &row, "Paste or type a key", width -| 5);
            } else {
                for (0..@min(view.api_key_mask_count, width -| 5)) |_| try row.appendSlice(alloc, "•");
            }
        },
        2 => try row_text.appendClipped(alloc, &row, "   enter saves · esc cancels", width),
        3 => {
            var label_buf: [128]u8 = undefined;
            const label = std.mem.print(
                &label_buf,
                "   Saves to {s}",
                .{view.api_key_backend_label},
            ) catch "   Saves to configured credential store";
            try row_text.appendClipped(alloc, &row, label, width);
        },
        else => {},
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub fn activeListPickerReservedRows(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    const fixed_rows: u16 = 5 +| input_extra +| banner_rows;
    const available_rows = terminal_rows -| fixed_rows;
    if (available_rows == 0) return 1;
    return @min(input_presentation.max_model_picker_rows, available_rows);
}

/// The @ file picker grows past the list picker's six rows when the terminal
/// has room, because the file a user wants is often just below row 6.
const max_file_picker_rows: u16 = 10;

/// The @ file picker keeps the list picker's height, and grows up to
/// `max_file_picker_rows` while at least five transcript rows stay visible
/// above it.
pub fn filePickerReservedRows(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    const fixed_rows: u16 = 5 +| input_extra +| banner_rows;
    const minimum_transcript_rows: u16 = 5;
    const grown = @min(max_file_picker_rows, (terminal_rows -| fixed_rows) -| minimum_transcript_rows);
    return @max(activeListPickerReservedRows(terminal_rows, input_extra, banner_rows), grown);
}

/// File rows in a file picker of `picker_rows` rows; a status line, when
/// shown, takes the first row.
pub fn filePickerItemRows(picker_rows: u16, has_status: bool) u16 {
    return picker_rows -| @intFromBool(has_status and picker_rows > 1);
}

/// Flat-list agent and peer mention rows drawn beside the `@` file rows.
pub const MentionRows = struct {
    agents_before: []const mention_picker.AgentRow = &.{},
    agents_after: []const mention_picker.AgentRow = &.{},
    /// Highlighted mention row's flat place across `before` then `after`, or null.
    agent_selected: ?usize = null,
    /// Persisted first visible mention row when zero file rows match.
    window_start: usize = 0,
    /// True when the previously highlighted mention row disappeared, so file
    /// rows must not paint as selected while Tab/Enter will refuse them.
    stale_agent: bool = false,

    pub fn agentCount(self: MentionRows) usize {
        return self.agents_before.len + self.agents_after.len;
    }

    pub fn agentAt(self: MentionRows, place: usize) mention_picker.AgentRow {
        return if (place < self.agents_before.len)
            self.agents_before[place]
        else
            self.agents_after[place - self.agents_before.len];
    }
};

/// File rows remaining in a flat `@` list of `picker_rows` rows after its
/// optional status line and mention rows.
pub fn mentionFileRows(picker_rows: u16, has_status: bool, mention: MentionRows) u16 {
    const agent_rows: u16 = @intCast(@min(mention.agentCount(), picker_rows));
    return picker_rows -| @intFromBool(mentionShowsStatus(picker_rows, has_status)) -| agent_rows;
}

/// Whether the flat `@` list shows a status line above its rows: only when at
/// least one row remains for a result.
pub fn mentionShowsStatus(content_rows: u16, has_status: bool) bool {
    return has_status and content_rows > 1;
}

/// Starting 1-based column for the flat `@` list. Stays under `anchor` while
/// every visible file row, optional status row, and the fixed mention columns
/// (`agentRowCells`, excluding `title`) fit; otherwise shifts left to keep them
/// whole, never past column 1. Only `title` clips at the right edge.
pub fn mentionStartColumn(anchor: u16, items: []const file_index.SearchResult, status: ?[]const u8, agent_cells: usize, width: u16) u16 {
    var widest: usize = agent_cells;
    if (status) |text| widest = @max(widest, row_text.terminalSafeSingleLineWidth(text));
    for (items) |item| widest = @max(widest, filePickerLabelWidth(item));
    if (widest >= width) return 1;
    return @intCast(@min(anchor, width - widest + 1));
}

const agent_icon = "∴ ";
const peer_icon = "◇ ";
const full_access_badge = "full access";
const agent_column_gap = 2;
const max_agent_name_cells = 32;
const max_agent_folder_cells = 24;

/// Display-cell widths shared across all visible mention rows (4-column cap:
/// handle, folder, state with optional mismatch badge, and title).
const AgentColumns = struct {
    name: usize = 0,
    folder: usize = 0,
    state: usize = 0,
    badge: usize = 0,

    comptime {
        std.debug.assert(4 <= menu_frame.max_columns);
    }
};

fn displayMentionName(mention: []const u8) []const u8 {
    return if (mention.len >= 2 and mention[0] == '"' and mention[mention.len - 1] == '"') mention[1 .. mention.len - 1] else mention;
}

fn agentHandleSuffixWidth(agent: mention_picker.AgentRow) usize {
    if (!agent.kind.isPeer() or agent.handle.len == 0) return 0;
    return 2 + row_text.terminalSafeSingleLineWidth(agent.handle);
}

/// Computes shared column widths for `groups` after terminal-safe single-line
/// encoding (RULES S8).
pub fn agentColumns(groups: []const []const mention_picker.AgentRow) AgentColumns {
    var columns: AgentColumns = .{};
    for (groups) |rows| for (rows) |agent| {
        const base_name = @min(row_text.terminalSafeSingleLineWidth(displayMentionName(agent.mention)), max_agent_name_cells);
        columns.name = @max(columns.name, base_name + agentHandleSuffixWidth(agent));
        columns.folder = @max(columns.folder, @min(row_text.terminalSafeSingleLineWidth(agent.folder), max_agent_folder_cells));
        columns.state = @max(columns.state, row_text.terminalSafeSingleLineWidth(agent.state));
        if (agent.full_access_mismatch) columns.badge = full_access_badge.len;
    };
    return columns;
}

/// Shrinks `folder` first, then `name`, when the fixed mention columns exceed
/// `available` so `state` and the `full access` badge stay visible.
fn fitAgentColumns(columns: AgentColumns, available: usize) AgentColumns {
    var fitted = columns;
    if (agentRowCells(fitted) <= available) return fitted;
    if (fitted.folder > 0) {
        const excess = agentRowCells(fitted) - available;
        fitted.folder = if (excess < fitted.folder) fitted.folder - excess else 0;
    }
    if (agentRowCells(fitted) > available and fitted.name > 0) {
        fitted.name -|= agentRowCells(fitted) - available;
    }
    return fitted;
}

/// Composes one flat `@` mention row (4-column cap):
/// `◇ <handle>  <folder>  <state>  [full access]  <title>` (`∴` for subagents).
/// Every untrusted field is sanitized via `row_text.appendTerminalSafeSingleLine`
/// (RULES S8). The `full access` badge renders only on mismatch (`full_access_mismatch`).
pub fn composeAgentPickerOptionRow(alloc: Allocator, start_col: u16, agent: mention_picker.AgentRow, columns: AgentColumns, selected: bool, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0 or start_col == 0 or start_col > width) return row;
    if (start_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, start_col);
    const available: usize = width - (start_col - 1);
    const fitted = fitAgentColumns(columns, available);
    const style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
    const badge_style = if (selected) ui_render.selected_completion_style else ui_render.warning_style;
    const icon = if (agent.kind.isPeer()) peer_icon else agent_icon;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, style);
    try line.appendSlice(alloc, ui_render.bold_style);
    try line.appendSlice(alloc, icon);
    try line.appendSlice(alloc, ui_render.reset_style);

    const name_start = @max(display_width.visibleWidth(peer_icon), display_width.visibleWidth(agent_icon));
    if (fitted.name > 0) {
        try row_text.appendSpacesToColumn(alloc, &line, name_start);
        try line.appendSlice(alloc, style);
        const suffix_w = agentHandleSuffixWidth(agent);
        if (suffix_w > 0) {
            const handle_w = suffix_w - 2;
            const handle_style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;
            if (fitted.name > suffix_w) {
                try row_text.appendTerminalSafeSingleLine(alloc, &line, displayMentionName(agent.mention), fitted.name - suffix_w);
                try line.appendSlice(alloc, ui_render.reset_style);
                try line.appendSlice(alloc, handle_style);
                try line.appendSlice(alloc, " @");
                try row_text.appendTerminalSafeSingleLine(alloc, &line, agent.handle, handle_w);
            } else {
                // Keep the stable `@handle` visible when a narrow pane cannot fit both.
                try line.appendSlice(alloc, ui_render.reset_style);
                try line.appendSlice(alloc, handle_style);
                try line.append(alloc, '@');
                if (fitted.name > 1) {
                    try row_text.appendTerminalSafeSingleLine(alloc, &line, agent.handle, fitted.name - 1);
                }
            }
        } else {
            try row_text.appendTerminalSafeSingleLine(alloc, &line, displayMentionName(agent.mention), fitted.name);
        }
        try line.appendSlice(alloc, ui_render.reset_style);
    }

    const folder_start = name_start + fitted.name + agent_column_gap;
    if (fitted.folder > 0 and agent.folder.len > 0) {
        try appendAgentCell(alloc, &line, folder_start, agent.folder, fitted.folder, style);
    }
    const state_start = if (fitted.folder > 0) folder_start + fitted.folder + agent_column_gap else folder_start;
    if (agent.state.len > 0) {
        try appendAgentCell(alloc, &line, state_start, agent.state, fitted.state, style);
    }
    const badge_start = if (fitted.state > 0) state_start + fitted.state + agent_column_gap else state_start;
    if (agent.full_access_mismatch) {
        try appendAgentCell(alloc, &line, badge_start, full_access_badge, full_access_badge.len, badge_style);
    }
    if (agent.title.len > 0) {
        try appendAgentCell(alloc, &line, agentRowCells(fitted) + agent_column_gap, agent.title, row_text.terminalSafeSingleLineWidth(agent.title), style);
    }
    try row_text.appendClipped(alloc, &row, line.items, width - (start_col - 1));
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// Display cells of a mention row up through its state and optional `full access`
/// badge (excluding `title`, which clips at the viewport edge).
pub fn agentRowCells(columns: AgentColumns) usize {
    if (columns.name == 0 and columns.state == 0) return 0;
    const icon_cells = @max(display_width.visibleWidth(peer_icon), display_width.visibleWidth(agent_icon));
    var cells = icon_cells + columns.name;
    if (columns.folder > 0) cells += agent_column_gap + columns.folder;
    if (columns.state > 0) cells += agent_column_gap + columns.state;
    if (columns.badge > 0) cells += agent_column_gap + columns.badge;
    return cells;
}

fn appendAgentCell(alloc: Allocator, line: *std.ArrayList(u8), start: usize, text: []const u8, max_width: usize, style: []const u8) !void {
    try row_text.appendSpacesToColumn(alloc, line, start);
    try line.appendSlice(alloc, style);
    try row_text.appendTerminalSafeSingleLine(alloc, line, text, max_width);
    try line.appendSlice(alloc, ui_render.reset_style);
}

pub fn authPickerReservedRows(view: auth_runtime.PickerView, terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    if (view.stage == .sign_in or (view.stage == .root and view.include_skip)) {
        const available_rows = terminal_rows -| (5 +| input_extra +| banner_rows);
        return @min(authPickerRowCount(view), @max(available_rows, 1));
    }
    const list_budget = activeListPickerReservedRows(terminal_rows, input_extra, banner_rows);
    const detail_len = view.selectedDetailLines().len;
    if (detail_len > 0) {
        const available_rows = terminal_rows -| (5 +| input_extra +| banner_rows);
        const desired_budget = list_budget +| @as(u16, @intCast(1 + detail_len));
        return @min(authPickerRowCount(view), @max(@min(desired_budget, available_rows), 1));
    }
    return @min(authPickerRowCount(view), list_budget);
}

const PickerWindow = list_window.Window;

pub fn pickerWindow(count: usize, selected: usize, max_rows: u16) PickerWindow {
    return list_window.centered(count, selected, max_rows);
}

pub fn edgeScrollPickerWindowFromStart(count: usize, start: usize, max_rows: u16) PickerWindow {
    return list_window.edgeFromStart(count, start, max_rows);
}

pub fn updateEdgeScrollPickerWindowStart(current_start: usize, count: usize, selected: usize, max_rows: u16) usize {
    return list_window.updateEdgeStart(current_start, count, selected, max_rows);
}

pub const SlashMenuLayout = struct {
    row_count: u16,
    /// Rows under the header, including the `↓ N more` row.
    list_rows: u16,
    /// Rows that show items.
    selectable_rows: u16,
    selected: usize,
    command_count: usize,
    result_count: usize,
    window: PickerWindow,
};

pub fn preparedSlashMenuLayout(
    prepared: *const PreparedSlashMenu,
    selection_index: usize,
    current_window_start: usize,
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
) ?SlashMenuLayout {
    if (command_specs.argCompletionAnchor(prepared.prefix) != 0) return null;
    return slashMenuLayoutForCounts(
        prepared.commandCount(),
        prepared.resultCount(),
        selection_index,
        current_window_start,
        terminal_rows,
        input_extra,
        banner_rows,
    );
}

/// Rows that show slash completions, as the footer draws them: the menu
/// frame for commands and skills, or the plain list for argument
/// completions. Each gives a row to `↓ N more` when its list overflows.
pub fn slashCompletionVisibleRows(prefix: []const u8, result_count: usize, terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    if (command_specs.argCompletionAnchor(prefix) != 0) {
        return list_window.visibleRowsWithMore(result_count, activeListPickerReservedRows(terminal_rows, input_extra, banner_rows));
    }
    const layout = slashMenuLayoutForCounts(result_count, result_count, 0, 0, terminal_rows, input_extra, banner_rows) orelse return 0;
    return layout.selectable_rows;
}

fn slashMenuLayoutForCounts(
    command_count: usize,
    result_count: usize,
    selection_index: usize,
    current_window_start: usize,
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
) ?SlashMenuLayout {
    if (result_count == 0) return null;

    const row_budget = inlinePickerRowBudget(terminal_rows, input_extra, banner_rows);
    const list_cap = if (row_budget > 2) row_budget - 2 else row_budget;
    const selected = selection_index % result_count;
    const frame = menu_frame.listLayout(result_count, selected, current_window_start, list_cap, row_budget);

    return .{
        .row_count = frame.row_count,
        .list_rows = frame.list_rows,
        .selectable_rows = frame.visible_items,
        .selected = selected,
        .command_count = command_count,
        .result_count = result_count,
        .window = .{ .start = frame.window_start, .end = frame.window_start + frame.visible_items },
    };
}

pub fn inlinePickerRowBudget(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    return inlinePickerRowBudgetCapped(
        terminal_rows,
        input_extra,
        banner_rows,
        input_presentation.max_model_picker_rows + 2,
    );
}

pub fn inlinePickerRowBudgetCapped(
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
    max_picker_rows: u16,
) u16 {
    const fixed_rows: u16 = 5 +| input_extra +| banner_rows;
    const minimum_transcript_rows: u16 = 5;
    const available_picker_rows = (terminal_rows -| fixed_rows) -| minimum_transcript_rows;
    return @min(max_picker_rows, @max(available_picker_rows, 1));
}

pub noinline fn composePickerOptionRow(
    alloc: Allocator,
    kind: input_presentation.PickerKind,
    start_col: u16,
    item: []const u8,
    selected: bool,
    width: u16,
) !std.ArrayList(u8) {
    return composePickerOptionRowAnnotated(alloc, kind, start_col, item, "", 0, selected, width);
}

const picker_annotation_separator = " · ";

/// The widest visible label among the rows that have an annotation. The caller
/// passes it to every annotated row, so their separators share one column.
pub fn annotatedLabelColumnWidth(items: []const []const u8, annotations: []const []const u8) usize {
    var widest: usize = 0;
    for (items, 0..) |item, i| {
        if (i >= annotations.len or annotations[i].len == 0) continue;
        widest = @max(widest, row_text.terminalSafeSingleLineWidth(item));
    }
    return widest;
}

/// `label_column_width` pads the label before the separator. When the padded
/// label and annotation do not fit, the annotation is dropped and the label clips.
pub noinline fn composePickerOptionRowAnnotated(
    alloc: Allocator,
    kind: input_presentation.PickerKind,
    start_col: u16,
    item: []const u8,
    annotation: []const u8,
    label_column_width: usize,
    selected: bool,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0 or start_col == 0 or start_col > width) return row;

    if (start_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, start_col);
    // Model, provider, model-catalog, and effort pickers signal selection by
    // brightness alone, like the question panel; other pickers keep the filled row.
    // Exhaustive over PickerKind; `.usage` draws through composeAndPushUsageMenuRows.
    const selected_style = switch (kind) {
        .model_stage, .copy_stage, .provider_stage, .models, .effort, .usage => ui_render.selected_completion_style,
        .file, .slash, .skills, .help, .settings, .sessions, .fork, .agents, .mcp, .monitors, .auth => ui_render.approval_button_inactive_style,
    };
    const base_style = if (selected) selected_style else ui_render.dim_style;
    const available = width_usize - @as(usize, start_col - 1);
    // An item can be outside text, such as a catalog's model id, so it is
    // measured and drawn with its escapes shown as text (RULES S8).
    const item_width = row_text.terminalSafeSingleLineWidth(item);
    const annotation_width = if (annotation.len == 0)
        0
    else
        display_width.visibleWidth(picker_annotation_separator) + display_width.visibleWidth(annotation);
    const padded_label_width = @max(item_width, label_column_width);
    const show_annotation = annotation_width > 0 and
        available >= padded_label_width + annotation_width;
    const label_clip_width = if (show_annotation) item_width else available;

    try row.appendSlice(alloc, base_style);
    try row_text.appendTerminalSafeClipped(alloc, &row, item, @intCast(label_clip_width));
    if (show_annotation) {
        try row.appendNTimes(alloc, ' ', padded_label_width - item_width);
        try row.appendSlice(alloc, ui_render.reset_style);
        try row.appendSlice(alloc, ui_render.dim_style);
        try row.appendSlice(alloc, picker_annotation_separator);
        try row.appendSlice(alloc, annotation);
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub noinline fn composePickerDetailRow(
    alloc: Allocator,
    start_col: u16,
    detail: []const u8,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0 or start_col == 0 or start_col > width) return row;

    if (start_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, start_col);
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendTerminalSafeSingleLine(alloc, &row, detail, width_usize - @as(usize, start_col - 1));
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn filePickerLabelWidth(item: file_index.SearchResult) usize {
    return display_width.visibleWidth(item.path) +| @intFromBool(item.kind == .directory);
}

pub fn filePickerStartColumn(anchor: u16, items: []const file_index.SearchResult, status: ?[]const u8, width: u16) u16 {
    var widest: usize = if (status) |text| row_text.terminalSafeSingleLineWidth(text) else 0;
    for (items) |item| widest = @max(widest, filePickerLabelWidth(item));
    if (widest >= width) return 1;
    return @intCast(@min(anchor, width - widest + 1));
}

pub fn filePickerStatusLabel(loading: bool, failed: bool) []const u8 {
    return if (loading)
        "Indexing files..."
    else if (failed)
        "Unable to index files"
    else
        "No matching files";
}

pub fn composeFilePickerOptionRow(
    alloc: Allocator,
    start_col: u16,
    item: file_index.SearchResult,
    selected: bool,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0 or start_col == 0 or start_col > width) return row;

    if (start_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, start_col);
    const base_style = if (selected) ui_render.approval_button_inactive_style else ui_render.dim_style;
    try row.appendSlice(alloc, base_style);
    try appendFilePickerLabel(
        alloc,
        &row,
        item,
        @intCast(width_usize - @as(usize, start_col - 1)),
        base_style,
    );
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub fn composePickerStatusRowWithProvider(
    alloc: Allocator,
    kind: input_presentation.PickerKind,
    model_stage: picker_state.ModelPickerStage,
    provider_stage: picker_state.ProviderPickerStage,
    loading: bool,
    failed: bool,
    start_col: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0 or start_col == 0 or start_col > width) return row;

    if (start_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, start_col);
    try row.appendSlice(alloc, ui_render.dim_style);

    const label = switch (kind) {
        .model_stage => switch (model_stage) {
            .model => if (loading)
                "Loading models..."
            else if (failed)
                "Unable to load models"
            else
                "No matching models",
            .effort => "No matching effort",
            .fast => "No matching mode",
        },
        .copy_stage => if (failed) "Copy targets changed or unavailable; edit to refresh" else "No matching copy targets",
        .provider_stage => switch (provider_stage) {
            .provider => "No matching providers",
            .method => "No matching sign-in methods",
            .team => if (loading) auth_runtime.team_list_loading_label else if (failed) "Unable to load teams" else "No matching teams",
            .key_source => "No matching key sources",
            .api_key => "",
        },
        .models => "No models available",
        .effort => "No reasoning effort levels",
        .file => filePickerStatusLabel(loading, failed),
        .slash => unreachable,
        .skills => "No matching skills",
        .help => "No matching commands",
        .settings => "No matching settings",
        .sessions => "No matching sessions",
        .fork => "Nothing to fork yet",
        .agents => "No fx instances open",
        .mcp => "No MCP items available",
        .monitors => if (experiment_build.included) "No monitors are running." else "",
        .usage => usage_presentation.no_matching_models_text,
        .auth => "Authentication actions unavailable",
    };

    try row_text.appendClipped(alloc, &row, label, @intCast(width_usize - @as(usize, start_col - 1)));
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

fn appendFilePickerLabel(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    item: file_index.SearchResult,
    width: u16,
    base_style: []const u8,
) !void {
    const path = item.path;
    const width_usize: usize = width;
    const slash_width: usize = @intFromBool(item.kind == .directory);
    if (filePickerLabelWidth(item) <= width_usize) {
        try appendStyledPathRange(alloc, row, item, 0, path.len, base_style);
        if (item.kind == .directory) try row.append(alloc, '/');
        return;
    }

    const basename = std.Io.Dir.path.basename(path);
    const basename_start = @intFromPtr(basename.ptr) - @intFromPtr(path.ptr);
    const dirname = std.Io.Dir.path.dirname(path) orelse {
        try appendBasenameProjection(alloc, row, item, basename_start, width_usize, base_style);
        return;
    };
    const separator = "/";
    const separator_width = display_width.visibleWidth(separator);
    const minimum_segmented_width = 8;
    if (width_usize < minimum_segmented_width) {
        try appendBasenameProjection(alloc, row, item, basename_start, width_usize, base_style);
        return;
    }

    const directory_budget = @min(display_width.visibleWidth(dirname), @min(@max(width_usize / 3, 3), 12));
    const basename_budget = width_usize - directory_budget - separator_width - slash_width;

    try appendStyledEllipsizedRange(alloc, row, item, 0, dirname.len, directory_budget, .middle, base_style);
    try appendStyledPathRange(alloc, row, item, dirname.len, basename_start, base_style);
    try appendStyledEllipsizedRange(alloc, row, item, basename_start, path.len, basename_budget, .prefix_biased, base_style);
    if (item.kind == .directory) try row.append(alloc, '/');
}

const FileEllipsisPlacement = enum { middle, prefix_biased };

fn appendBasenameProjection(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    item: file_index.SearchResult,
    basename_start: usize,
    width: usize,
    base_style: []const u8,
) !void {
    if (item.kind == .directory) {
        if (width == 0) return;
        if (width > 1) {
            try appendStyledEllipsizedRange(alloc, row, item, basename_start, item.path.len, width - 1, .prefix_biased, base_style);
        }
        try row.append(alloc, '/');
        return;
    }
    try appendStyledEllipsizedRange(alloc, row, item, basename_start, item.path.len, width, .prefix_biased, base_style);
}

fn appendStyledEllipsizedRange(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    item: file_index.SearchResult,
    source_start: usize,
    source_end: usize,
    width: usize,
    placement: FileEllipsisPlacement,
    base_style: []const u8,
) !void {
    if (width == 0 or source_start >= source_end) return;
    const source = item.path[source_start..source_end];
    if (display_width.visibleWidth(source) <= width) {
        try appendStyledPathRange(alloc, row, item, source_start, source_end, base_style);
        return;
    }
    if (width == 1) {
        try row.appendSlice(alloc, "…");
        return;
    }

    const content_width = width - 1;
    const prefix_width, const suffix_width = switch (placement) {
        .middle => .{ (content_width + 1) / 2, content_width / 2 },
        .prefix_biased => .{ content_width - content_width / 4, content_width / 4 },
    };
    const prefix = display_width.prefixByWidth(source, prefix_width);
    const suffix = display_width.suffixByWidth(source, suffix_width);
    try appendStyledPathRange(alloc, row, item, source_start, source_start + prefix.len, base_style);
    try row.appendSlice(alloc, "…");
    try appendStyledPathRange(alloc, row, item, source_end - suffix.len, source_end, base_style);
}

fn appendStyledPathRange(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    item: file_index.SearchResult,
    source_start: usize,
    source_end: usize,
    base_style: []const u8,
) !void {
    var cursor = source_start;
    for (item.matched_spans) |span| {
        const match_start: usize = span.byte_start;
        const match_end: usize = span.byte_end;
        if (match_end <= source_start) continue;
        if (match_start >= source_end) break;

        const visible_start = @max(match_start, source_start);
        const visible_end = @min(match_end, source_end);
        if (cursor < visible_start) try row.appendSlice(alloc, item.path[cursor..visible_start]);
        try row.appendSlice(alloc, ui_render.bold_style);
        try row.appendSlice(alloc, item.path[visible_start..visible_end]);
        try row.appendSlice(alloc, ui_render.reset_style);
        try row.appendSlice(alloc, base_style);
        cursor = visible_end;
    }
    if (cursor < source_end) try row.appendSlice(alloc, item.path[cursor..source_end]);
}

const MixedSlashCompletionEntry = union(enum) {
    command: usize,
    skill: skill_runtime.Skill,
};

const PreparedSlashMenuEntry = union(enum) {
    command: usize,
    skill: *const skill_runtime.Skill,
};

pub const PreparedSlashMenu = struct {
    registry: command_specs.SlashRegistry = .{},
    prefix: []const u8 = "",
    command_count: usize = 0,
    skill_matches: std.ArrayList(*const skill_runtime.Skill) = .empty,

    pub fn deinit(self: *PreparedSlashMenu, alloc: Allocator) void {
        self.skill_matches.deinit(alloc);
        self.* = .{};
    }

    fn commandCount(self: *const PreparedSlashMenu) usize {
        return self.command_count;
    }

    pub fn resultCount(self: *const PreparedSlashMenu) usize {
        return self.command_count + self.skill_matches.items.len;
    }

    fn entryAt(self: *const PreparedSlashMenu, index: usize) ?PreparedSlashMenuEntry {
        if (index < self.command_count) return .{ .command = index };
        const skill_index = index - self.command_count;
        if (skill_index >= self.skill_matches.items.len) return null;
        return .{ .skill = self.skill_matches.items[skill_index] };
    }
};

pub fn prepareSlashMenu(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
) !PreparedSlashMenu {
    var prepared = PreparedSlashMenu{
        .registry = registry,
        .prefix = prefix,
        .command_count = command_specs.slashCompletionCount(registry, prefix),
    };
    errdefer prepared.deinit(alloc);

    if (!slashMenuListsSkills(registry, prefix) or skills.len == 0) return prepared;

    try prepared.skill_matches.resize(alloc, skills.len);
    const written = skill_runtime.fillSkillMenuRangeAtQuery(
        skills,
        .all,
        prefix[1..],
        0,
        prepared.skill_matches.items,
    );
    prepared.skill_matches.shrinkRetainingCapacity(written);
    return prepared;
}

pub fn mixedSlashCompletionCount(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill) usize {
    const command_count = command_specs.slashCompletionCount(registry, prefix);
    if (!slashMenuListsSkills(registry, prefix)) return command_count;
    return command_count + skill_runtime.skillMenuFilterQueryCount(skills, .all, prefix[1..]);
}

/// Skills join the slash menu only while the text can still name one: not
/// under a command's own argument completion, and not once a known command
/// and whitespace are typed, since the rest is that command's argument.
fn slashMenuListsSkills(registry: command_specs.SlashRegistry, prefix: []const u8) bool {
    if (prefix.len == 0 or prefix[0] != '/') return false;
    if (command_specs.argCompletionAnchor(prefix) != 0) return false;
    const command_end = std.mem.findAny(u8, prefix, " \t\r\n") orelse return true;
    return registry.lookup(prefix[0..command_end]) == null;
}

pub fn mixedSlashCompletionIsSkill(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) bool {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return false) {
        .command => false,
        .skill => true,
    };
}

pub fn nthMixedSlashCompletionSkill(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?skill_runtime.Skill {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => null,
        .skill => |skill| skill,
    };
}

pub fn nthMixedSlashCompletionText(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?[]const u8 {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => |match_idx| command_specs.nthSlashCompletion(registry, prefix, match_idx),
        .skill => |skill| skill.name,
    };
}

pub fn mixedSlashCompletionCommandColumnWidth(
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    window: PickerWindow,
) usize {
    var width: usize = 0;
    var match_idx = window.start;
    while (match_idx < window.end) : (match_idx += 1) {
        const label = mixedSlashCompletionLabel(registry, prefix, skills, match_idx) orelse continue;
        width = @max(width, display_width.visibleWidth(label));
    }
    return width + 2;
}

fn mixedSlashCompletionEntry(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?MixedSlashCompletionEntry {
    const command_count = command_specs.slashCompletionCount(registry, prefix);
    if (n < command_count) return .{ .command = n };
    if (!slashMenuListsSkills(registry, prefix)) return null;
    const skill = skill_runtime.skillMenuSkillAtQuery(skills, .all, prefix[1..], n - command_count) orelse return null;
    return .{ .skill = skill };
}

fn mixedSlashCompletionLabel(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?[]const u8 {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => |match_idx| command_specs.nthSlashCompletionLabel(registry, prefix, match_idx),
        .skill => |skill| skill.name,
    };
}

/// Column `column` of a command's row: 0 its name, 1 its description, and
/// 2 its category when categories are on.
fn slashCommandCell(registry: command_specs.SlashRegistry, prefix: []const u8, command_idx: usize, column: usize, include_metadata: bool) []const u8 {
    return switch (column) {
        0 => command_specs.nthSlashCompletionLabel(registry, prefix, command_idx) orelse "",
        1 => command_specs.nthSlashCompletionDescription(registry, prefix, command_idx) orelse "",
        else => if (!include_metadata)
            ""
        else if (command_specs.nthSlashCompletionCategory(registry, prefix, command_idx)) |category|
            category.label()
        else
            "",
    };
}

/// Column `column` of a skill's row: 0 its name, 1 its description, and 2
/// its source when categories are on.
fn slashSkillCell(skill: skill_runtime.Skill, column: usize, include_metadata: bool) []const u8 {
    return switch (column) {
        0 => skill.name,
        1 => skill.description,
        else => if (include_metadata) skill_runtime.skillSourceShortLabel(skill.source) else "",
    };
}

/// The slash menu's cells for the shared menu frame: the command or skill,
/// its description, and, when categories are on, its category or source.
pub const SlashMenuFrame = struct {
    prepared: ?*const PreparedSlashMenu = null,
    registry: command_specs.SlashRegistry = .{},
    prefix: []const u8 = "",
    skills: []const skill_runtime.Skill = &.{},
    include_metadata: bool,

    /// The frame asks for every cell of every item on each paint, so a cell
    /// looks up only its own column's text.
    fn cell(ctx: *const anyopaque, item: usize, column: usize, _: []u8) []const u8 {
        const self: *const SlashMenuFrame = @ptrCast(@alignCast(ctx));
        if (self.prepared) |prepared| {
            return switch (prepared.entryAt(item) orelse return "") {
                .command => |command_idx| slashCommandCell(prepared.registry, prepared.prefix, command_idx, column, self.include_metadata),
                .skill => |skill| slashSkillCell(skill.*, column, self.include_metadata),
            };
        }
        return switch (mixedSlashCompletionEntry(self.registry, self.prefix, self.skills, item) orelse return "") {
            .command => |command_idx| slashCommandCell(self.registry, self.prefix, command_idx, column, self.include_metadata),
            .skill => |skill| slashSkillCell(skill, column, self.include_metadata),
        };
    }

    pub fn spec(self: *const SlashMenuFrame, layout: SlashMenuLayout) menu_frame.Spec {
        return .{
            .title = if (layout.command_count == layout.result_count) "Commands" else "Results",
            .ctx = self,
            .item_count = layout.result_count,
            .column_count = if (self.include_metadata) 3 else 2,
            .cell = cell,
            .flex_column = 1,
            .selected = layout.selected,
            .window_start = layout.window.start,
            .list_cap = layout.list_rows,
        };
    }
};

fn composeSlashCompletionOptionRow(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    match_idx: usize,
    selected: bool,
    start_col: u16,
    command_width: usize,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0) return row;

    const label = command_specs.nthSlashCompletionLabel(registry, prefix, match_idx) orelse return row;
    const description = command_specs.nthSlashCompletionDescription(registry, prefix, match_idx) orelse "";
    const label_col: u16 = if (start_col > 1) start_col else 3;
    if (label_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, label_col);

    const before_label_width: usize = label_col - 1;
    if (before_label_width >= width_usize) return row;
    const remaining: u16 = @intCast(width_usize - before_label_width);

    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, label, remaining);
    try row.appendSlice(alloc, ui_render.reset_style);

    var visible = display_width.visibleWidth(label);
    while (visible < command_width and before_label_width + visible < width_usize) : (visible += 1) {
        try row.append(alloc, ' ');
    }

    if (description.len > 0 and before_label_width + visible < width_usize) {
        const select_description = selected and command_specs.nthSlashCompletionSelectsDescription(registry, prefix, match_idx);
        try row.appendSlice(alloc, if (select_description) ui_render.selected_completion_style else ui_render.dim_style);
        const desc_remaining: u16 = @intCast(width_usize - before_label_width - visible);
        try row_text.appendClipped(alloc, &row, description, desc_remaining);
        try row.appendSlice(alloc, ui_render.reset_style);
    }

    return row;
}

/// The plain list's last row when items follow the window: how many, in
/// the column the items start in.
pub fn composeListMoreRow(alloc: Allocator, start_col: u16, hidden_below: usize, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width == 0 or hidden_below == 0) return row;
    const label_col: u16 = if (start_col > 1) start_col else 3;
    const before_label_width: usize = label_col - 1;
    if (before_label_width >= width) return row;
    try row_text.appendAbsoluteColumn(alloc, &row, label_col);
    var buf: [48]u8 = undefined;
    const more = std.mem.print(&buf, "↓ {d} more", .{hidden_below}) catch "↓ more";
    try row.appendSlice(alloc, ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, more, @intCast(@as(usize, width) - before_label_width));
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub fn composeMixedSlashCompletionOptionRow(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    match_idx: usize,
    selected: bool,
    start_col: u16,
    command_width: usize,
    width: u16,
) !std.ArrayList(u8) {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, match_idx) orelse return .empty) {
        .command => |command_idx| composeSlashCompletionOptionRow(alloc, registry, prefix, command_idx, selected, start_col, command_width, width),
        .skill => |skill| composeSkillCompletionOptionRow(alloc, skill, selected, start_col, command_width, width),
    };
}

fn composeSkillCompletionOptionRow(
    alloc: Allocator,
    skill: skill_runtime.Skill,
    selected: bool,
    start_col: u16,
    command_width: usize,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_usize: usize = width;
    if (width_usize == 0) return row;

    const label_col: u16 = if (start_col > 1) start_col else 3;
    if (label_col > 1) try row_text.appendAbsoluteColumn(alloc, &row, label_col);

    const before_label_width: usize = label_col - 1;
    if (before_label_width >= width_usize) return row;
    const remaining: u16 = @intCast(width_usize - before_label_width);

    try row.appendSlice(alloc, if (selected) ui_render.selected_completion_style else ui_render.dim_style);
    try row_text.appendClipped(alloc, &row, skill.name, remaining);
    try row.appendSlice(alloc, ui_render.reset_style);

    var visible = display_width.visibleWidth(skill.name);
    while (visible < command_width and before_label_width + visible < width_usize) : (visible += 1) {
        try row.append(alloc, ' ');
    }

    const source = skill_runtime.skillSourceShortLabel(skill.source);
    if (before_label_width + visible < width_usize) {
        try row.appendSlice(alloc, ui_render.dim_style);
        const desc_remaining: u16 = @intCast(width_usize - before_label_width - visible);
        try row_text.appendClipped(alloc, &row, source, desc_remaining);
        try row.appendSlice(alloc, ui_render.reset_style);
    }

    return row;
}

const picker_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general },
    .{ .kind = .clear_screen, .command = "/clear", .help_entry = "/clear", .completion_description = "clear the terminal transcript", .presentation_category = .general },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .presentation_category = .model, .has_args = true },
    .{ .kind = .mcp, .command = "/mcp", .help_entry = "/mcp [list|resource|prompt|add|remove]", .completion_description = "manage MCP servers, resources, and prompts", .presentation_category = .extensions, .has_args = true },
    .{ .kind = .permissions, .command = "/permissions", .help_entry = "/permissions [ask|auto|remember|revoke|full-access|reset]", .completion_description = "choose permission behavior", .presentation_category = .security, .has_args = true },
    .{ .kind = .credits, .command = "/credits", .aliases = &.{"/balance"}, .help_entry = "/credits (/balance)", .completion_description = "show gateway credits balance", .presentation_category = .account },
    .{ .kind = .settings, .command = "/settings", .help_entry = "/settings", .completion_description = "configure fx", .presentation_category = .general },
};
const picker_test_slash_registry = command_specs.SlashRegistry.fromSpecs(picker_test_slash_specs[0..]);

test "a team search draws no control codepoint" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .change_team,
        .team_query = "te\u{85}am\u{9b}31m",
    };
    var row = try composeSetupHeaderRow(alloc, view, 60);
    defer row.deinit(alloc);
    for ([_][]const u8{ "\u{85}", "\u{9b}" }) |control| {
        try std.testing.expect(std.mem.find(u8, row.items, control) == null);
    }
    try std.testing.expect(std.mem.find(u8, row.items, "team31m") != null);
}

test "a team search cut to its end never starts with the mark of a character it left out" {
    // Too narrow for either prefix: the query's end takes the row.
    const narrow = teamQueryProjection("漢\u{301}abc", 3);
    try std.testing.expectEqualStrings("", narrow.prefix);
    try std.testing.expectEqualStrings("abc", narrow.query);
    const wide = teamQueryProjection("漢\u{301}abc", @intCast(display_width.visibleWidth(compact_team_query_prefix) + 4));
    try std.testing.expectEqualStrings(compact_team_query_prefix, wide.prefix);
    try std.testing.expectEqualStrings("abc", wide.query);
}

test "an argument list that overflows shows one row fewer and says how many follow" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(u16, 5), slashCompletionVisibleRows("/theme ", 11, 40, 0, 0));
    try std.testing.expectEqual(@as(u16, 4), slashCompletionVisibleRows("/theme ", 4, 40, 0, 0));
    var row = try composeListMoreRow(alloc, 8, 6, 80);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "↓ 6 more") != null);
    var none = try composeListMoreRow(alloc, 8, 0, 80);
    defer none.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}

test "an argument list's more row fits a narrow terminal" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 14, 10, 8 }) |width| {
        var row = try composeListMoreRow(alloc, 8, 9, width);
        defer row.deinit(alloc);
        // The row starts in column 8, so it has the rest of the width.
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width - 7);
    }
    var none = try composeListMoreRow(alloc, 8, 9, 7);
    defer none.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}

test "footer composes slash completions as vertical described rows" {
    const alloc = std.testing.allocator;
    const prefix = "/mo";
    const selected: usize = 0;
    const window = edgeScrollPickerWindowFromStart(command_specs.slashCompletionCount(picker_test_slash_registry, prefix), selected, 6);
    const command_width = mixedSlashCompletionCommandColumnWidth(picker_test_slash_registry, prefix, &.{}, window);

    var saw_model_row = false;
    var match_idx = window.start;
    while (match_idx < window.end) : (match_idx += 1) {
        var row = try composeSlashCompletionOptionRow(alloc, picker_test_slash_registry, prefix, match_idx, match_idx == selected, 1, command_width, 80);
        defer row.deinit(alloc);

        saw_model_row = saw_model_row or
            (std.mem.find(u8, row.items, "/model") != null and
                std.mem.find(u8, row.items, "choose what model and reasoning effort to use") != null);
    }
    try std.testing.expect(saw_model_row);
}

test "slash menu layout reserves a more row under its header" {
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/", &.{});
    defer prepared.deinit(std.testing.allocator);
    const first = preparedSlashMenuLayout(&prepared, 0, 0, 24, 0, 0).?;
    try std.testing.expectEqual(@as(u16, 8), first.row_count);
    try std.testing.expectEqual(@as(u16, 6), first.list_rows);
    try std.testing.expectEqual(@as(u16, 5), first.selectable_rows);
    try std.testing.expectEqual(@as(usize, 0), first.window.start);
    try std.testing.expectEqual(@as(usize, 5), first.window.end);

    const scrolled = preparedSlashMenuLayout(&prepared, 6, 0, 24, 0, 0).?;
    try std.testing.expectEqual(@as(usize, 2), scrolled.window.start);
    try std.testing.expectEqual(@as(usize, 7), scrolled.window.end);
}

test "file picker grows to ten rows while five transcript rows stay visible" {
    try std.testing.expectEqual(@as(u16, 10), filePickerReservedRows(40, 0, 0));
    try std.testing.expectEqual(@as(u16, 10), filePickerReservedRows(24, 0, 0));
    try std.testing.expectEqual(@as(u16, 8), filePickerReservedRows(18, 0, 0));
    // Short terminals keep the list picker's height.
    try std.testing.expectEqual(@as(u16, 6), filePickerReservedRows(16, 0, 0));
    try std.testing.expectEqual(@as(u16, 6), filePickerReservedRows(12, 0, 0));
    try std.testing.expectEqual(@as(u16, 1), filePickerReservedRows(6, 0, 0));
    try std.testing.expectEqual(@as(u16, 6), filePickerReservedRows(20, 2, 4));
}

test "inline picker row budget preserves six roomy choices and shrinks with height" {
    try std.testing.expectEqual(@as(u16, 8), inlinePickerRowBudget(24, 0, 0));
    try std.testing.expectEqual(@as(u16, 6), inlinePickerRowBudget(16, 0, 0));
    try std.testing.expectEqual(@as(u16, 2), inlinePickerRowBudget(16, 0, 4));
    try std.testing.expectEqual(@as(u16, 1), inlinePickerRowBudget(6, 0, 0));
}

test "slash menu layout prioritizes selection at short heights and excludes arguments" {
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/", &.{});
    defer prepared.deinit(std.testing.allocator);
    const compact = preparedSlashMenuLayout(&prepared, 5, 0, 16, 0, 0).?;
    try std.testing.expectEqual(@as(u16, 6), compact.row_count);
    try std.testing.expectEqual(@as(u16, 3), compact.selectable_rows);
    try std.testing.expectEqual(@as(usize, 3), compact.window.start);
    try std.testing.expectEqual(@as(usize, 6), compact.window.end);

    const short = preparedSlashMenuLayout(&prepared, 4, 0, 6, 0, 0).?;
    try std.testing.expectEqual(@as(u16, 1), short.row_count);
    try std.testing.expectEqual(@as(u16, 1), short.selectable_rows);
    try std.testing.expectEqual(@as(usize, 4), short.window.start);
    try std.testing.expectEqual(@as(usize, 5), short.window.end);
    var args_prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/permissions ", &.{});
    defer args_prepared.deinit(std.testing.allocator);
    try std.testing.expect(preparedSlashMenuLayout(&args_prepared, 0, 0, 24, 0, 0) == null);
}

fn testSlashMenuRow(source: *const SlashMenuFrame, layout: SlashMenuLayout, index: u16, width: u16) !std.ArrayList(u8) {
    const spec = source.spec(layout);
    return menu_frame.composePreparedRow(std.testing.allocator, spec, menu_frame.prepare(spec, width, layout.row_count), index);
}

test "slash menu shows a plain title and counts hidden commands below" {
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/", &.{});
    defer prepared.deinit(std.testing.allocator);
    const layout = preparedSlashMenuLayout(&prepared, 0, 0, 24, 0, 0).?;
    const source: SlashMenuFrame = .{ .registry = picker_test_slash_registry, .prefix = "/", .include_metadata = true };

    var title = try testSlashMenuRow(&source, layout, 0, 80);
    defer title.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, title.items, "Commands") != null);
    try std.testing.expect(std.mem.find(u8, title.items, "7") == null);
    try std.testing.expect(std.mem.find(u8, title.items, "type to filter") == null);

    var more = try testSlashMenuRow(&source, layout, layout.row_count - 1, 80);
    defer more.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, more.items, "↓ 2 more") != null);
}

test "slash menu rows align label, description, and category columns" {
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/m", &.{});
    defer prepared.deinit(std.testing.allocator);
    const layout = preparedSlashMenuLayout(&prepared, 0, 0, 24, 0, 0).?;
    const source: SlashMenuFrame = .{ .registry = picker_test_slash_registry, .prefix = "/m", .include_metadata = true };

    var wide = try testSlashMenuRow(&source, layout, 2, 100);
    defer wide.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, wide.items, ui_render.selected_completion_style));
    try std.testing.expect(std.mem.find(u8, wide.items, ui_render.dim_style) == null);
    try std.testing.expect(std.mem.find(u8, wide.items, "❯") == null);
    try std.testing.expect(std.mem.find(u8, wide.items, "/model") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "Model") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(wide.items) < 100);

    var extensions = try testSlashMenuRow(&source, layout, 3, 100);
    defer extensions.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, extensions.items, ui_render.dim_style));
    const model_offset = std.mem.find(u8, wide.items, "Model") orelse return error.TestExpectedMetadata;
    const extensions_offset = std.mem.find(u8, extensions.items, "Extensions") orelse return error.TestExpectedMetadata;
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(wide.items[0..model_offset]),
        display_width.visibleWidthIgnoringAnsi(extensions.items[0..extensions_offset]),
    );

    // Narrow: the category drops so the description stays readable.
    var narrow = try testSlashMenuRow(&source, layout, 2, 42);
    defer narrow.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, narrow.items, "/model") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "Model") == null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "…") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) < 42);
    try std.testing.expect(std.mem.findScalar(u8, narrow.items, '\n') == null);
}

test "slash menu hides metadata for commands and skills" {
    var command_prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/m", &.{});
    defer command_prepared.deinit(std.testing.allocator);
    const command_layout = preparedSlashMenuLayout(&command_prepared, 0, 0, 24, 0, 0).?;
    const commands: SlashMenuFrame = .{ .registry = picker_test_slash_registry, .prefix = "/m", .include_metadata = false };
    var command = try testSlashMenuRow(&commands, command_layout, 2, 60);
    defer command.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, command.items, "/model") != null);
    try std.testing.expect(std.mem.find(u8, command.items, "choose what model") != null);
    try std.testing.expect(std.mem.find(u8, command.items, "Model") == null);

    const skills = [_]skill_runtime.Skill{.{
        .name = "fx-test-strategy",
        .description = "choose focused regression coverage",
        .path = "/tmp/.agents/skills/fx-test-strategy",
        .source = .global_agents,
    }};
    var skill_prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/fx-test", &skills);
    defer skill_prepared.deinit(std.testing.allocator);
    const skill_layout = preparedSlashMenuLayout(&skill_prepared, 0, 0, 24, 0, 0).?;
    const skill_source: SlashMenuFrame = .{ .registry = picker_test_slash_registry, .prefix = "/fx-test", .skills = &skills, .include_metadata = false };
    var skill = try testSlashMenuRow(&skill_source, skill_layout, 2, 64);
    defer skill.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, skill.items, "choose focused regression coverage") != null);
    try std.testing.expect(std.mem.find(u8, skill.items, "agents") == null);
}

test "slash menu keeps matching skill source labels" {
    const skills = [_]skill_runtime.Skill{.{
        .name = "fx-test-strategy",
        .description = "choose focused regression coverage for the affected fx behavior",
        .path = "/tmp/.agents/skills/fx-test-strategy",
        .source = .global_agents,
    }};
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/fx-test", &skills);
    defer prepared.deinit(std.testing.allocator);
    const layout = preparedSlashMenuLayout(&prepared, 0, 0, 24, 0, 0).?;
    try std.testing.expectEqual(@as(usize, 0), layout.command_count);
    try std.testing.expectEqual(@as(usize, 1), layout.result_count);

    const source: SlashMenuFrame = .{ .registry = picker_test_slash_registry, .prefix = "/fx-test", .skills = &skills, .include_metadata = true };
    var title = try testSlashMenuRow(&source, layout, 0, 80);
    defer title.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, title.items, "Results") != null);

    var row = try testSlashMenuRow(&source, layout, 2, 64);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, row.items, "fx-test-strategy") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "choose focused") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "…") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "agents") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 63);
    try std.testing.expect(std.mem.findScalar(u8, row.items, '\n') == null);
}

test "slash completion option row clips styled descriptions safely" {
    const alloc = std.testing.allocator;
    var row = try composeSlashCompletionOptionRow(alloc, picker_test_slash_registry, "/mo", 0, true, 1, 8, 30);
    defer row.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, row.items, ui_render.selected_completion_style) != null);
    try std.testing.expect(std.mem.find(u8, row.items, ui_render.reset_style) != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 30);
    try std.testing.expect(std.mem.findScalar(u8, row.items, '\n') == null);
}

test "slash completion option row aligns argument labels without command prefix" {
    const alloc = std.testing.allocator;
    var row = try composeSlashCompletionOptionRow(alloc, picker_test_slash_registry, "/permissions ", 0, false, 12, 8, 40);
    defer row.deinit(alloc);

    try std.testing.expect(std.mem.startsWith(u8, row.items, "\x1b[12G"));
    try std.testing.expect(std.mem.find(u8, row.items, "ask") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "/permissions") == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 40);
}

test "mixed slash completion includes matching skills with source labels" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{
        .name = "fx-test-strategy",
        .description = "coverage help",
        .path = "/tmp/.agents/skills/fx-test-strategy",
        .source = .global_agents,
    }};

    try std.testing.expect(mixedSlashCompletionCount(picker_test_slash_registry, "/fx-test", &skills) > 0);
    const skill = nthMixedSlashCompletionSkill(picker_test_slash_registry, "/fx-test", &skills, 0) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("fx-test-strategy", skill.name);

    var row = try composeMixedSlashCompletionOptionRow(alloc, picker_test_slash_registry, "/fx-test", &skills, 0, true, 1, 8, 50);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "fx-test-strategy") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "agents") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 50);
}

test "mixed slash completion uses skill relevance order" {
    const skills = [_]skill_runtime.Skill{
        .{
            .name = "metadata-first",
            .description = "zig workflow",
            .path = "/tmp/.fx/skills/metadata-first",
            .source = .global_fx,
        },
        .{
            .name = "zig-best-practices",
            .description = "Zig guidance",
            .path = "/tmp/.agents/skills/zig-best-practices",
            .source = .global_agents,
        },
    };

    try std.testing.expectEqual(@as(usize, 2), mixedSlashCompletionCount(picker_test_slash_registry, "/zig", &skills));
    try std.testing.expectEqualStrings(
        "zig-best-practices",
        nthMixedSlashCompletionSkill(picker_test_slash_registry, "/zig", &skills, 0).?.name,
    );
    try std.testing.expectEqualStrings(
        "metadata-first",
        nthMixedSlashCompletionSkill(picker_test_slash_registry, "/zig", &skills, 1).?.name,
    );
}

test "mixed slash completion ranks substring commands before skill metadata" {
    const specs = [_]command_specs.SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename session", .presentation_category = .session },
    };
    const registry = command_specs.SlashRegistry.fromSpecs(specs[0..]);
    const skills = [_]skill_runtime.Skill{.{
        .name = "workflow-helper",
        .description = "manage named workflows",
        .path = "/tmp/.agents/skills/workflow-helper",
        .source = .global_agents,
    }};

    try std.testing.expectEqual(@as(usize, 2), mixedSlashCompletionCount(registry, "/name", &skills));
    try std.testing.expectEqualStrings("/rename", nthMixedSlashCompletionText(registry, "/name", &skills, 0).?);
    try std.testing.expect(nthMixedSlashCompletionSkill(registry, "/name", &skills, 0) == null);
    try std.testing.expectEqualStrings(
        "workflow-helper",
        nthMixedSlashCompletionSkill(registry, "/name", &skills, 1).?.name,
    );
}

test "prepared slash menu preserves command-first relevance order" {
    const specs = [_]command_specs.SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename session", .presentation_category = .session },
    };
    const registry = command_specs.SlashRegistry.fromSpecs(specs[0..]);
    const skills = [_]skill_runtime.Skill{.{
        .name = "workflow-helper",
        .description = "manage named workflows",
        .path = "/tmp/.agents/skills/workflow-helper",
        .source = .global_agents,
    }};

    var prepared = try prepareSlashMenu(std.testing.allocator, registry, "/name", &skills);
    defer prepared.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), prepared.commandCount());
    try std.testing.expectEqual(@as(usize, 2), prepared.resultCount());
    const layout = preparedSlashMenuLayout(&prepared, 0, 0, 24, 0, 0).?;
    const source: SlashMenuFrame = .{ .prepared = &prepared, .include_metadata = true };
    var command_row = try testSlashMenuRow(&source, layout, 2, 80);
    defer command_row.deinit(std.testing.allocator);
    var skill_row = try testSlashMenuRow(&source, layout, 3, 80);
    defer skill_row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, command_row.items, "/rename") != null);
    try std.testing.expect(std.mem.find(u8, skill_row.items, "workflow-helper") != null);
}

test "prepared slash menu keeps skills out of argument completions" {
    const skills = [_]skill_runtime.Skill{.{
        .name = "permissions-helper",
        .description = "permissions help",
        .path = "/tmp/.agents/skills/permissions-helper",
        .source = .global_agents,
    }};

    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, "/permissions ", &skills);
    defer prepared.deinit(std.testing.allocator);

    const command_count = command_specs.slashCompletionCount(picker_test_slash_registry, "/permissions ");
    try std.testing.expectEqual(command_count, prepared.commandCount());
    try std.testing.expectEqual(command_count, prepared.resultCount());
}

test "registry-aware mixed slash completion maps skills after injected commands" {
    const specs = [_]command_specs.SlashSpec{
        .{ .kind = .help, .command = "/alpha", .help_entry = "/alpha" },
    };
    const registry = command_specs.SlashRegistry.fromSpecs(specs[0..]);
    const skills = [_]skill_runtime.Skill{.{
        .name = "alpha-skill",
        .description = "injected registry coverage",
        .path = "/tmp/.agents/skills/alpha-skill",
        .source = .global_agents,
    }};

    try std.testing.expectEqual(
        @as(usize, 2),
        mixedSlashCompletionCount(registry, "/a", &skills),
    );
    try std.testing.expect(
        nthMixedSlashCompletionSkill(registry, "/a", &skills, 0) == null,
    );
    const skill = nthMixedSlashCompletionSkill(registry, "/a", &skills, 1) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("alpha-skill", skill.name);
}

test "registry-aware slash presentation preserves aliases" {
    try std.testing.expectEqual(
        @as(usize, 1),
        mixedSlashCompletionCount(picker_test_slash_registry, "/bal", &.{}),
    );
    try std.testing.expectEqualStrings(
        "/balance",
        nthMixedSlashCompletionText(picker_test_slash_registry, "/bal", &.{}, 0).?,
    );
}

test "mixed slash completion keeps skills out of argument completions" {
    const skills = [_]skill_runtime.Skill{.{
        .name = "permissions-helper",
        .description = "permissions help",
        .path = "/tmp/.agents/skills/permissions-helper",
        .source = .global_agents,
    }};

    const command_count = command_specs.slashCompletionCount(picker_test_slash_registry, "/permissions ");
    try std.testing.expect(command_count > 0);
    try std.testing.expectEqual(command_count, mixedSlashCompletionCount(picker_test_slash_registry, "/permissions ", &skills));
    try std.testing.expect(!mixedSlashCompletionIsSkill(picker_test_slash_registry, "/permissions ", &skills, command_count));
    try std.testing.expect(nthMixedSlashCompletionSkill(picker_test_slash_registry, "/permissions ", &skills, command_count) == null);
    try std.testing.expectEqualStrings("/permissions ask", nthMixedSlashCompletionText(picker_test_slash_registry, "/permissions ", &skills, 0).?);
}

test "edge-scroll picker window lets selection reach bottom before scrolling" {
    var start = updateEdgeScrollPickerWindowStart(0, 20, 0, 6);
    const first = edgeScrollPickerWindowFromStart(20, start, 6);
    try std.testing.expectEqual(@as(usize, 0), first.start);
    try std.testing.expectEqual(@as(usize, 6), first.end);

    start = updateEdgeScrollPickerWindowStart(start, 20, 5, 6);
    const bottom = edgeScrollPickerWindowFromStart(20, start, 6);
    try std.testing.expectEqual(@as(usize, 0), bottom.start);
    try std.testing.expectEqual(@as(usize, 6), bottom.end);

    start = updateEdgeScrollPickerWindowStart(start, 20, 6, 6);
    const scrolled = edgeScrollPickerWindowFromStart(20, start, 6);
    try std.testing.expectEqual(@as(usize, 1), scrolled.start);
    try std.testing.expectEqual(@as(usize, 7), scrolled.end);
}

test "compose model picker option row aligns bare effort values" {
    var row = try composePickerOptionRow(std.testing.allocator, .model_stage, 23, "high", true, 48);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[23G") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "high") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "[high]") == null);
}

test "file picker start column stays under the anchor until the widest row would be cut off" {
    const items = [_]file_index.SearchResult{
        .{ .path = "src", .kind = .directory, .matched_spans = &.{} },
        .{ .path = "src/main.zig", .kind = .file, .matched_spans = &.{} },
    };
    try std.testing.expectEqual(@as(u16, 30), filePickerStartColumn(30, &items, null, 80));
    try std.testing.expectEqual(@as(u16, 30), filePickerStartColumn(30, &items, null, 41));
    try std.testing.expectEqual(@as(u16, 29), filePickerStartColumn(30, &items, null, 40));
    try std.testing.expectEqual(@as(u16, 1), filePickerStartColumn(30, &items, null, 12));
    try std.testing.expectEqual(@as(u16, 1), filePickerStartColumn(30, &items, null, 5));
    try std.testing.expectEqual(@as(u16, 1), filePickerStartColumn(30, &items, null, 0));
    try std.testing.expectEqual(@as(u16, 30), filePickerStartColumn(30, &.{}, null, 80));
    try std.testing.expectEqual(@as(u16, 1), filePickerStartColumn(30, &.{}, null, 0));
}

test "file picker start column counts the status row as wide as it is drawn" {
    const items = [_]file_index.SearchResult{.{ .path = "a.zig", .kind = .file, .matched_spans = &.{} }};
    try std.testing.expectEqual(@as(u16, 30), filePickerStartColumn(30, &items, "indexing", 80));
    try std.testing.expectEqual(@as(u16, 21), filePickerStartColumn(30, &items, "indexing files...", 37));
    try std.testing.expectEqual(@as(u16, 21), filePickerStartColumn(30, &.{}, "indexing files...", 37));
    try std.testing.expectEqual(@as(u16, 1), filePickerStartColumn(30, &items, "indexing files...", 17));
    try std.testing.expectEqual(@as(u16, 13), filePickerStartColumn(30, &.{}, "索引失败", 20));
}

test "file picker rows keep distinguishing basename text when narrow" {
    const alloc = std.testing.allocator;
    const prefix = "deeply-nested-source-directory/";

    var first = try composeFilePickerOptionRow(
        alloc,
        3,
        .{ .path = prefix ++ "alpha-component-15-with-a-very-long-descriptive-name.zig", .kind = .file, .matched_spans = &.{} },
        true,
        40,
    );
    defer first.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, first.items, "alpha-component-15") != null);
    try std.testing.expect(std.mem.find(u8, first.items, prefix) == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(first.items) <= 40);

    var second = try composeFilePickerOptionRow(
        alloc,
        3,
        .{ .path = prefix ++ "alpha-component-16-with-a-very-long-descriptive-name.zig", .kind = .file, .matched_spans = &.{} },
        false,
        40,
    );
    defer second.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, second.items, "alpha-component-16") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(second.items) <= 40);
}

test "file picker rows retain directory identity for duplicate basenames when narrow" {
    const alloc = std.testing.allocator;
    const basename = "shared-component-id-with-a-very-long-name.zig";

    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(alloc);
    try appendFilePickerLabel(
        alloc,
        &first,
        .{ .path = "first-distinguishing-parent-with-long-name/" ++ basename, .kind = .file, .matched_spans = &.{} },
        38,
        "",
    );

    var second: std.ArrayList(u8) = .empty;
    defer second.deinit(alloc);
    try appendFilePickerLabel(
        alloc,
        &second,
        .{ .path = "second-distinguishing-parent-with-long-name/" ++ basename, .kind = .file, .matched_spans = &.{} },
        38,
        "",
    );

    try std.testing.expectEqualStrings("first-…-name/shared-component-i…me.zig", first.items);
    try std.testing.expectEqualStrings("second…-name/shared-component-i…me.zig", second.items);
}

test "file picker tiny rows keep basename context" {
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);

    try appendFilePickerLabel(
        alloc,
        &row,
        .{ .path = "first-distinguishing-parent/shared-component.zig", .kind = .file, .matched_spans = &.{} },
        4,
        "",
    );

    try std.testing.expectEqualStrings("sha…", row.items);
}

fn expectOrderedSubstrings(haystack: []const u8, needles: []const []const u8) !void {
    var offset: usize = 0;
    for (needles) |needle| {
        const relative = std.mem.find(u8, haystack[offset..], needle) orelse return error.TestUnexpectedResult;
        offset += relative + needle.len;
    }
}

test "typed file picker rows render directory slash and restore base styles around spans" {
    const alloc = std.testing.allocator;
    const spans = [_]file_index.MatchSpan{
        .{ .byte_start = 4, .byte_end = 5 },
        .{ .byte_start = 6, .byte_end = 7 },
    };
    const item: file_index.SearchResult = .{
        .path = "src/main",
        .kind = .directory,
        .matched_spans = &spans,
    };

    var unselected = try composeFilePickerOptionRow(alloc, 1, item, false, 40);
    defer unselected.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, unselected.items, "/" ++ ui_render.reset_style));
    try expectOrderedSubstrings(unselected.items, &.{ ui_render.bold_style, "m", ui_render.reset_style, ui_render.dim_style });
    const first_restore = std.mem.find(u8, unselected.items, ui_render.reset_style ++ "") orelse return error.TestUnexpectedResult;
    try expectOrderedSubstrings(unselected.items[first_restore + ui_render.reset_style.len ..], &.{ ui_render.bold_style, "i", ui_render.reset_style, ui_render.dim_style });
    try std.testing.expectEqual(display_width.visibleWidth(item.path) + 1, display_width.visibleWidthIgnoringAnsi(unselected.items));

    var selected = try composeFilePickerOptionRow(alloc, 1, item, true, 40);
    defer selected.deinit(alloc);
    try expectOrderedSubstrings(selected.items, &.{ ui_render.bold_style, "m", ui_render.reset_style, ui_render.approval_button_inactive_style });
    try std.testing.expectEqual(display_width.visibleWidth(item.path) + 1, display_width.visibleWidthIgnoringAnsi(selected.items));
}

test "typed file picker clipping maps spans to retained source segments" {
    const alloc = std.testing.allocator;
    const path = "first-distinguishing-parent/target-component-with-long-name.zig";
    const target_start = std.mem.find(u8, path, "target").?;
    const parent_span = [_]file_index.MatchSpan{.{ .byte_start = 0, .byte_end = 1 }};
    const basename_span = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(target_start),
        .byte_end = @intCast(target_start + 1),
    }};

    var parent = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &parent_span,
    }, false, 38);
    defer parent.deinit(alloc);
    try expectOrderedSubstrings(parent.items, &.{ ui_render.bold_style, "f" });
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(parent.items) <= 38);

    var basename = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &basename_span,
    }, false, 38);
    defer basename.deinit(alloc);
    try expectOrderedSubstrings(basename.items, &.{ ui_render.bold_style, "t" });
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(basename.items) <= 38);
}

test "typed file picker highlighting preserves Unicode display clusters" {
    const alloc = std.testing.allocator;
    const path = "docs/Cafe\u{0301}.txt";
    const cluster_start = std.mem.find(u8, path, "e").?;
    const spans = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(cluster_start),
        .byte_end = @intCast(cluster_start + "e\u{0301}".len),
    }};
    var row = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &spans,
    }, false, 40);
    defer row.deinit(alloc);

    try expectOrderedSubstrings(row.items, &.{ ui_render.bold_style, "e\u{0301}", ui_render.reset_style, ui_render.dim_style });
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
    try std.testing.expectEqual(display_width.visibleWidth(path), display_width.visibleWidthIgnoringAnsi(row.items));
}

test "typed file picker basename clipping does not detach combining continuations" {
    const alloc = std.testing.allocator;

    var clipped: std.ArrayList(u8) = .empty;
    defer clipped.deinit(alloc);
    try appendFilePickerLabel(
        alloc,
        &clipped,
        .{ .path = "zzabcd\u{0301}e", .kind = .file, .matched_spans = &.{} },
        6,
        "",
    );

    try std.testing.expectEqualStrings("zzab…e", clipped.items);
    try std.testing.expect(std.mem.find(u8, clipped.items, "…\u{0301}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped.items));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(clipped.items) <= 6);

    const highlighted_path = "xlongabcd\u{0301}e";
    const cluster_start = std.mem.find(u8, highlighted_path, "d").?;
    const spans = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(cluster_start),
        .byte_end = @intCast(cluster_start + "d\u{0301}".len),
    }};
    var highlighted: std.ArrayList(u8) = .empty;
    defer highlighted.deinit(alloc);
    try appendFilePickerLabel(
        alloc,
        &highlighted,
        .{ .path = highlighted_path, .kind = .file, .matched_spans = &spans },
        9,
        ui_render.dim_style,
    );

    try expectOrderedSubstrings(highlighted.items, &.{
        "xlonga…",
        ui_render.bold_style,
        "d\u{0301}",
        ui_render.reset_style,
        ui_render.dim_style,
        "e",
    });
    try std.testing.expect(std.unicode.utf8ValidateSlice(highlighted.items));
    try std.testing.expectEqual(@as(usize, 9), display_width.visibleWidthIgnoringAnsi(highlighted.items));
}

test "typed file picker parent directory clipping does not detach combining continuations" {
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);

    try appendFilePickerLabel(
        alloc,
        &row,
        .{ .path = "abcd\u{0301}e/target", .kind = .directory, .matched_spans = &.{} },
        8,
        "",
    );

    try std.testing.expectEqualStrings("a…e/ta…/", row.items);
    try std.testing.expect(std.mem.find(u8, row.items, "…\u{0301}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
    try std.testing.expectEqual(@as(usize, 8), display_width.visibleWidthIgnoringAnsi(row.items));
}

test "typed file picker tiny directory row retains kind identity" {
    var row = try composeFilePickerOptionRow(std.testing.allocator, 1, .{
        .path = "deeply/nested",
        .kind = .directory,
        .matched_spans = &.{},
    }, false, 1);
    defer row.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), display_width.visibleWidthIgnoringAnsi(row.items));
    try std.testing.expect(std.mem.find(u8, row.items, "/") != null);
}

fn separatorColumnForTest(text: []const u8) ?usize {
    const index = std.mem.find(u8, text, picker_annotation_separator) orelse return null;
    return display_width.visibleWidth(text[0..index]);
}

test "annotated picker rows align their separators to the widest labeled row" {
    const alloc = std.testing.allocator;
    const items = [_][]const u8{ "plan", "api-key" };
    const annotations = [_][]const u8{ "Sign in with Google (AI Ultra)", "Gemini API key" };
    const label_column = annotatedLabelColumnWidth(&items, &annotations);
    try std.testing.expectEqual(@as(usize, 7), label_column);

    var plan_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[0], annotations[0], label_column, false, 80);
    defer plan_row.deinit(alloc);
    var api_key_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[1], annotations[1], label_column, false, 80);
    defer api_key_row.deinit(alloc);

    const plan_text = try display_width.stripAnsiForTest(alloc, plan_row.items);
    defer alloc.free(plan_text);
    const api_key_text = try display_width.stripAnsiForTest(alloc, api_key_row.items);
    defer alloc.free(api_key_text);

    try std.testing.expectEqualStrings("plan    · Sign in with Google (AI Ultra)", plan_text);
    try std.testing.expectEqualStrings("api-key · Gemini API key", api_key_text);
    try std.testing.expectEqual(@as(?usize, 7), separatorColumnForTest(plan_text));
    try std.testing.expectEqual(separatorColumnForTest(plan_text), separatorColumnForTest(api_key_text));
}

test "annotated picker separators align by visible width for wide labels" {
    const alloc = std.testing.allocator;
    const items = [_][]const u8{ "設定", "api-key" };
    const annotations = [_][]const u8{ "Sign in", "Gemini API key" };
    const label_column = annotatedLabelColumnWidth(&items, &annotations);
    try std.testing.expectEqual(@as(usize, 7), label_column);

    var wide_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[0], annotations[0], label_column, false, 80);
    defer wide_row.deinit(alloc);
    var ascii_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[1], annotations[1], label_column, false, 80);
    defer ascii_row.deinit(alloc);

    const wide_text = try display_width.stripAnsiForTest(alloc, wide_row.items);
    defer alloc.free(wide_text);
    const ascii_text = try display_width.stripAnsiForTest(alloc, ascii_row.items);
    defer alloc.free(ascii_text);

    try std.testing.expectEqualStrings("設定    · Sign in", wide_text);
    try std.testing.expectEqualStrings("api-key · Gemini API key", ascii_text);
    try std.testing.expectEqual(@as(?usize, 7), separatorColumnForTest(wide_text));
    try std.testing.expectEqual(separatorColumnForTest(wide_text), separatorColumnForTest(ascii_text));
}

test "annotated picker row clips its label and drops the annotation when narrow" {
    const alloc = std.testing.allocator;
    const items = [_][]const u8{ "plan", "api-key" };
    const annotations = [_][]const u8{ "Sign in with Google (AI Ultra)", "Gemini API key" };
    const label_column = annotatedLabelColumnWidth(&items, &annotations);

    var plan_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[0], annotations[0], label_column, false, 5);
    defer plan_row.deinit(alloc);
    var api_key_row = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, items[1], annotations[1], label_column, false, 5);
    defer api_key_row.deinit(alloc);

    const plan_text = try display_width.stripAnsiForTest(alloc, plan_row.items);
    defer alloc.free(plan_text);
    const api_key_text = try display_width.stripAnsiForTest(alloc, api_key_row.items);
    defer alloc.free(api_key_text);

    try std.testing.expectEqualStrings("plan", plan_text);
    try std.testing.expectEqualStrings("api-k", api_key_text);
    try std.testing.expectEqual(@as(?usize, null), separatorColumnForTest(api_key_text));
}

test "annotated picker label column ignores rows without an annotation" {
    const items = [_][]const u8{ "a-very-long-unannotated-label", "plan", "api-key" };
    const annotations = [_][]const u8{ "", "Sign in with Google (AI Ultra)", "" };
    try std.testing.expectEqual(@as(usize, 4), annotatedLabelColumnWidth(&items, &annotations));
}

test "compose model picker rows render raw catalog model ids" {
    var codex = try composePickerOptionRow(std.testing.allocator, .model_stage, 1, "gpt-5.4", true, 80);
    defer codex.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, codex.items, "gpt-5.4") != null);

    var gateway = try composePickerOptionRow(std.testing.allocator, .model_stage, 1, "anthropic/claude-sonnet-4.6", false, 80);
    defer gateway.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, gateway.items, "anthropic/claude-sonnet-4.6") != null);
}

test "the model picker draws escapes in a catalog model id as text" {
    const alloc = std.testing.allocator;
    const id = "acme/\x1b[31mred\x1b]0;owned\x07";
    var row = try composePickerOptionRow(alloc, .model_stage, 1, id, true, 80);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "acme/\\x1b[31mred\\x1b]0;owned\\x07") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[31mred") == null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b]0;") == null);
    try std.testing.expect(std.mem.findScalar(u8, row.items, 0x07) == null);

    // The label column holds the id as drawn, so its annotation lines up.
    const items = [_][]const u8{ id, "plain" };
    const annotations = [_][]const u8{ "a", "b" };
    try std.testing.expectEqual(row_text.terminalSafeSingleLineWidth(id), annotatedLabelColumnWidth(&items, &annotations));
    var annotated = try composePickerOptionRowAnnotated(alloc, .provider_stage, 1, id, "a", annotatedLabelColumnWidth(&items, &annotations), false, 80);
    defer annotated.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, annotated.items, "acme/\\x1b[31mred\\x1b]0;owned\\x07") != null);
    try std.testing.expect(std.mem.findScalar(u8, annotated.items, 0x07) == null);
}

test "compose model picker status row aligns to active token" {
    var row = try composePickerStatusRowWithProvider(std.testing.allocator, .model_stage, .fast, .provider, false, false, 23, 48);
    defer row.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, row.items, "\x1b[23G") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "No matching mode") != null);
}

test "model picker status row says loading over a failure while a retry runs" {
    var loading = try composePickerStatusRowWithProvider(std.testing.allocator, .model_stage, .model, .provider, true, true, 1, 60);
    defer loading.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, loading.items, "Loading models...") != null);
    try std.testing.expect(std.mem.find(u8, loading.items, "Unable to load models") == null);

    var failed = try composePickerStatusRowWithProvider(std.testing.allocator, .model_stage, .model, .provider, false, true, 1, 60);
    defer failed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, failed.items, "Unable to load models") != null);
}

test "auth onboarding composes the welcome copy and setup choices" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = .{ .action = .login },
        .active_source = null,
        .include_skip = true,
    };

    try std.testing.expectEqual(@as(u16, 20), authPickerRowCount(view));
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..authPickerRowCount(view)) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), authPickerRowCount(view), 100);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
        try screen.append(alloc, '\n');
    }

    try std.testing.expect(std.mem.find(u8, screen.items, "Welcome to fx") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "fx can access AI models with an account, subscription, or API key") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "You can change this anytime with /provider.") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "⚠︎ Note: fx is experimental and defaults to auto mode. \x1b]8;id=fx-onboarding;https://fx.sh/docs/stability\x1b\\\x1b[4mLearn more\x1b[24m\x1b]8;;\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Learn more: https://") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Sign in with Vercel") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Gemini API key") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Add an API key") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "esc to set up later · explore all commands with /help") != null);

    var body_row = try composeAuthPickerRow(alloc, view, 2, authPickerRowCount(view), 100);
    defer body_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, body_row.items, "fx can access AI models") != null);

    var spacer_row = try composeAuthPickerRow(alloc, view, 6, authPickerRowCount(view), 100);
    defer spacer_row.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), display_width.visibleWidthIgnoringAnsi(spacer_row.items));

    var selected_row = try composeAuthPickerRow(alloc, view, 8, authPickerRowCount(view), 100);
    defer selected_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_row.items, "› Sign in with Vercel") != null);

    var google_plan_row = try composeAuthPickerRow(alloc, view, 9, authPickerRowCount(view), 100);
    defer google_plan_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, google_plan_row.items, "Sign in with Google (AI Ultra)") != null);

    var gemini_row = try composeAuthPickerRow(alloc, view, 10, authPickerRowCount(view), 100);
    defer gemini_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, gemini_row.items, "Gemini API key") != null);

    var chatgpt_row = try composeAuthPickerRow(alloc, view, 11, authPickerRowCount(view), 100);
    defer chatgpt_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, chatgpt_row.items, "Sign in with Codex") != null);

    var grok_row = try composeAuthPickerRow(alloc, view, 12, authPickerRowCount(view), 100);
    defer grok_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, grok_row.items, "Sign in with Grok") != null);

    var unselected_row = try composeAuthPickerRow(alloc, view, 13, authPickerRowCount(view), 100);
    defer unselected_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, unselected_row.items, "Add an API key") != null);

    var narrow_note = try composeAuthPickerRow(alloc, view, 14, authPickerRowCount(view), 58);
    defer narrow_note.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow_note.items, "https://fx.sh/docs/stability") == null);

    var compact_screen: std.ArrayList(u8) = .empty;
    defer compact_screen.deinit(alloc);
    for (0..3) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), 3, 100);
        defer row.deinit(alloc);
        try compact_screen.appendSlice(alloc, row.items);
        try compact_screen.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, compact_screen.items, "Sign in with Vercel") != null);
    try std.testing.expect(std.mem.find(u8, compact_screen.items, "Add an API key") != null);
    try std.testing.expect(std.mem.find(u8, compact_screen.items, "Sign in with Google (AI Ultra)") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Sign in with Grok") != null);
}

test "setup root shows prerequisites and active routing values" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initOne(.ai_gateway_api_key),
        .selected_choice = .{ .action = .switch_provider },
        .active_source = .ai_gateway_api_key,
        .include_skip = false,
    };
    const row_count = authPickerRowCount(view);
    try std.testing.expectEqual(@as(u16, 6), row_count);

    var header = try composeAuthPickerRow(alloc, view, 0, row_count, 80);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "Setup") != null);

    var provider = try composeAuthPickerRow(alloc, view, 3, row_count, 80);
    defer provider.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, provider.items, "Model provider") != null);
    try std.testing.expect(std.mem.find(u8, provider.items, "Vercel AI Gateway") != null);

    var team = try composeAuthPickerRow(alloc, view, 4, row_count, 80);
    defer team.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, team.items, "Vercel team") != null);
    try std.testing.expect(std.mem.find(u8, team.items, "sign in to manage") != null);

    var credential = try composeAuthPickerRow(alloc, view, 5, row_count, 80);
    defer credential.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, credential.items, "Credential source") != null);
    try std.testing.expect(std.mem.find(u8, credential.items, "AI_GATEWAY_API_KEY") != null);
}

test "setup root fits the inline picker with status and controls" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initMany(&.{ .chatgpt_subscription, .stored_key }),
        .selected_choice = .{ .action = .connections },
        .active_source = .stored_key,
        .active_provider = .codex,
        .include_skip = false,
    };
    const row_count = authPickerRowCount(view);
    try std.testing.expectEqual(@as(u16, 6), row_count);

    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..row_count) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), row_count, 100);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
        try screen.append(alloc, '\n');
    }

    try std.testing.expect(std.mem.find(u8, screen.items, "Connections") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Model provider") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Vercel team") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Credential source") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "enter open") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "esc close") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Routing") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Vercel account") == null);

    var gap = try composeAuthPickerRow(alloc, view, 1, row_count, 100);
    defer gap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), gap.items.len);

    var header = try composeAuthPickerRow(alloc, view, 0, row_count, 100);
    defer header.deinit(alloc);
    const heading_start = std.mem.find(u8, header.items, "Setup").?;
    try std.testing.expectEqual(
        @as(usize, 0),
        display_width.visibleWidthIgnoringAnsi(header.items[0..heading_start]),
    );

    var selected = try composeAuthPickerRow(alloc, view, 2, row_count, 100);
    defer selected.deinit(alloc);
    const marker_start = std.mem.find(u8, selected.items, "›").?;
    try std.testing.expectEqual(
        @as(usize, 0),
        display_width.visibleWidthIgnoringAnsi(selected.items[0..marker_start]),
    );
}

test "compact auth picker keeps the selected hub action visible" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login }),
        .selected_choice = .{ .action = .switch_credential },
        .active_source = .ai_gateway_api_key,
        .include_skip = false,
    };

    var row = try composeAuthPickerRow(alloc, view, 0, 1, 80);
    defer row.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, row.items, "Credential source") != null);
}

test "setup connections shows linked Google plan email, sign-out actions, manage access, and help links" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initOne(.google_subscription),
        .selected_choice = .{ .action = .google_login },
        .active_source = .google_subscription,
        .active_provider = .google,
        .include_skip = false,
        .stage = .connections,
        .google_plan_label = "Google AI Ultra plan · dev@example.com",
    };

    const row_count = authPickerReservedRows(view, 30, 0, 0);
    try std.testing.expectEqual(@as(u16, 11), row_count);

    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..row_count) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), row_count, 100);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
        try screen.append(alloc, '\n');
    }

    try std.testing.expect(std.mem.find(u8, screen.items, "Google AI Ultra plan · dev@example.com") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "connected") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Sign out on this device: /logout google") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Disconnect Google Account: /logout google --disconnect") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Manage access: https://myaccount.google.com/connections") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Help: https://ai.dev/connect") != null);
}

test "auth picker renders the staged switch and disabled team screens" {
    const alloc = std.testing.allocator;

    const provider_view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = .{ .provider = .gateway },
        .active_source = null,
        .active_provider = .gateway,
        .include_skip = false,
        .stage = .provider,
    };
    const provider_rows = authPickerRowCount(provider_view);
    try std.testing.expectEqual(@as(u16, 6), provider_rows);
    var google_row = try composeAuthPickerRow(alloc, provider_view, 3, provider_rows, 80);
    defer google_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, google_row.items, "Google") != null);
    try std.testing.expect(std.mem.find(u8, google_row.items, "Gemini API key") == null);
    try std.testing.expect(std.mem.find(u8, google_row.items, "available") != null);
    var provider_header = try composeAuthPickerRow(alloc, provider_view, 0, provider_rows, 80);
    defer provider_header.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, provider_header.items, ui_render.dim_style));
    const provider_heading = std.mem.find(u8, provider_header.items, "Model provider").?;
    try std.testing.expectEqual(
        @as(usize, 0),
        display_width.visibleWidthIgnoringAnsi(provider_header.items[0..provider_heading]),
    );
    var provider_gap = try composeAuthPickerRow(alloc, provider_view, 1, provider_rows, 80);
    defer provider_gap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), provider_gap.items.len);
    var provider_selected = try composeAuthPickerRow(alloc, provider_view, 2, provider_rows, 80);
    defer provider_selected.deinit(alloc);
    const provider_marker = std.mem.find(u8, provider_selected.items, "›").?;
    try std.testing.expectEqual(
        @as(usize, 0),
        display_width.visibleWidthIgnoringAnsi(provider_selected.items[0..provider_marker]),
    );
    try std.testing.expect(std.mem.find(u8, provider_selected.items, "current") != null);

    const switch_view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.initOne(.stored_key),
        .selected_choice = .{ .source = .stored_key },
        .active_source = .stored_key,
        .include_skip = false,
        .stage = .switch_credential,
    };
    const switch_rows = authPickerRowCount(switch_view);
    try std.testing.expectEqual(@as(u16, 4), switch_rows);
    var switch_header = try composeAuthPickerRow(alloc, switch_view, 0, switch_rows, 80);
    defer switch_header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, switch_header.items, "Credential source") != null);

    var switch_gap = try composeAuthPickerRow(alloc, switch_view, 1, switch_rows, 80);
    defer switch_gap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), switch_gap.items.len);

    var switch_source = try composeAuthPickerRow(alloc, switch_view, 2, switch_rows, 80);
    defer switch_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, switch_source.items, credentials.sourceLabel(.stored_key)) != null);
    try std.testing.expect(std.mem.find(u8, switch_source.items, "current") != null);

    const team_view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = .stored_key,
        .include_skip = false,
        .stage = .change_team,
    };
    const team_rows = authPickerRowCount(team_view);
    try std.testing.expectEqual(@as(u16, 3), team_rows);
    var team_header = try composeAuthPickerRow(alloc, team_view, 0, team_rows, 80);
    defer team_header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, team_header.items, "Vercel team · Search:") != null);

    var team_gap = try composeAuthPickerRow(alloc, team_view, 1, team_rows, 80);
    defer team_gap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), team_gap.items.len);

    var no_teams = try composeAuthPickerRow(alloc, team_view, 2, team_rows, 80);
    defer no_teams.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, no_teams.items, "No Vercel teams available") != null);

    var search_view = team_view;
    search_view.team_query = "play";
    var search_header = try composeAuthPickerRow(alloc, search_view, 0, team_rows, 80);
    defer search_header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, search_header.items, "Search: play") != null);

    search_view.team_query = "example-internal-team";
    var narrow_search_header = try composeAuthPickerRow(alloc, search_view, 0, team_rows, 20);
    defer narrow_search_header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow_search_header.items, "nternal-team") != null);
    try std.testing.expectEqual(
        @as(u16, 20),
        authPickerQueryCursorColumn(search_view, 20).?,
    );

    var no_matches = try composeAuthPickerRow(alloc, search_view, 2, team_rows, 80);
    defer no_matches.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, no_matches.items, "No matching Vercel teams") != null);
}

test "api key stage renders only a bounded mask and the configured backend label" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .api_key,
        .api_key_mask_count = 9,
    };

    try std.testing.expectEqual(@as(u16, 4), authPickerRowCount(view));
    var field = try composeAuthPickerRow(alloc, view, 1, 4, 80);
    defer field.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, field.items, "•"));
    try std.testing.expect(std.mem.find(u8, field.items, "FX_API_KEY_RENDER_SENTINEL") == null);

    var backend = try composeAuthPickerRow(alloc, view, 3, 4, 80);
    defer backend.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, backend.items, "Saves to") != null);
    try std.testing.expect(std.mem.find(u8, backend.items, view.api_key_backend_label) != null);

    const google_view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .api_key,
        .api_key_mask_count = 4,
        .api_key_target = .google,
        .api_key_backend_label = "profile file",
    };
    var google_title = try composeAuthPickerRow(alloc, google_view, 0, 4, 80);
    defer google_title.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, google_title.items, "Paste your Gemini API key") != null);
    var google_backend = try composeAuthPickerRow(alloc, google_view, 3, 4, 80);
    defer google_backend.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, google_backend.items, "Saves to profile file") != null);
}

test "api key field reads as a text field rather than a selectable row" {
    const alloc = std.testing.allocator;
    var view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .api_key,
        .api_key_mask_count = 0,
    };

    var empty = try composeAuthPickerRow(alloc, view, 1, 4, 80);
    defer empty.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, empty.items, "┃") != null);
    try std.testing.expect(std.mem.find(u8, empty.items, "›") == null);
    const placeholder = std.mem.find(u8, empty.items, "Paste or type a key").?;
    const dim = std.mem.find(u8, empty.items, ui_render.dim_style).?;
    try std.testing.expect(dim < placeholder);

    view.api_key_mask_count = 3;
    var typed = try composeAuthPickerRow(alloc, view, 1, 4, 80);
    defer typed.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, typed.items, "┃") != null);
    try std.testing.expect(std.mem.find(u8, typed.items, ui_render.dim_style) == null);
}

test "sign-in stage renders the complete device authorization screen" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in = .{
            .state = .polling,
            .verification_uri = "https://vercel.test/verify",
            .user_code = "TEST-CODE",
        },
    };

    try std.testing.expectEqual(@as(u16, 7), authPickerRowCount(view));
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..authPickerRowCount(view)) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), 7, 100);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
        try screen.append(alloc, '\n');
    }
    for ([_][]const u8{
        "Sign in with Vercel",
        // The device page is a link, not its address printed out.
        "Open   \x1b]8;id=fx-vercel-auth;https://vercel.test/verify\x1b\\\x1b[4mAuthorize with Vercel\x1b[24m\x1b]8;;\x1b\\",
        "Code   TEST-CODE",
        "Waiting for authorization",
        "enter reopens browser · esc cancels",
    }) |expected| {
        try std.testing.expect(std.mem.find(u8, screen.items, expected) != null);
    }
    try std.testing.expect(std.mem.find(u8, screen.items, "Open   https://") == null);

    // Too narrow for the link: the address, clipped, and no link left open.
    var narrow = try composeAuthPickerRow(alloc, view, 2, 7, 24);
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow.items, "Open   https://") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "\x1b]8;") == null);
}

test "sign-in stage shows a preparing flow without an empty device link" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in = .{ .state = .polling, .preparing = true },
    };

    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..authPickerRowCount(view)) |row_index| {
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), 7, 100);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
        try screen.append(alloc, '\n');
    }
    try std.testing.expect(std.mem.find(u8, screen.items, "Sign in with Vercel") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Preparing sign-in…") != null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Waiting for authorization") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Open") == null);
    try std.testing.expect(std.mem.find(u8, screen.items, "Code") == null);
}

test "Codex sign-in stage renders a bounded clickable authorization action" {
    const alloc = std.testing.allocator;
    const url = "https://auth.openai.test/oauth/authorize?response_type=code&client_id=test&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=full-state";
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .chatgpt_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
        },
    };

    var row = try composeAuthPickerRow(alloc, view, 2, authPickerRowCount(view), 40);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "  Open   ") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "Authorize with Codex") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b]8;") != null);
    try std.testing.expect(std.mem.find(u8, row.items, url) != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b]8;;\x1b\\") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 40);
}

test "a sign-in address too long for a terminal grid's link draws the action unlinked" {
    const alloc = std.testing.allocator;
    const url = "https://auth.openai.test/oauth/authorize?state=" ++ text_utils.repeat("x", vt_emulator.max_string_bytes);
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .chatgpt_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
        },
    };
    var row = try composeAuthPickerRow(alloc, view, 2, authPickerRowCount(view), 40);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "Authorize with Codex") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "\x1b]8;") == null);
    var grid = try vt_emulator.Grid.init(alloc, 40, 1);
    defer grid.deinit();
    try grid.feed(row.items);
}

/// The test address `head` followed by `x` up to `len` bytes. The caller owns it.
fn testLinkAddress(alloc: Allocator, head: []const u8, len: usize) ![]u8 {
    const url = try alloc.alloc(u8, len);
    @memcpy(url[0..head.len], head);
    @memset(url[head.len..], 'x');
    return url;
}

/// Checks a subscription's sign-in action row at 40 columns: its label shows,
/// and its action links `want_link`, or nothing when it is null. The row
/// goes through a grid that fails on a link it cannot read.
fn expectSignInAction(alloc: Allocator, source: credentials.Source, url: []const u8, label: []const u8, want_link: ?[]const u8) !void {
    var row = try composeSignInPickerRow(alloc, .{ .state = .polling, .verification_uri = url }, source, false, 0, 2, 40);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, label) != null);
    try std.testing.expectEqual(want_link != null, std.mem.find(u8, row.items, "\x1b]8;") != null);
    var grid = try vt_emulator.Grid.init(alloc, 40, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    // "  Open   " takes 9 cells, so the action starts at column 10.
    const link_id = grid.cellAt(1, 10).?.style.hyperlink_id;
    if (want_link) |link| {
        try std.testing.expect(link_id != 0);
        try std.testing.expectEqualStrings(link, grid.hyperlinkUrl(link_id).?);
    } else {
        try std.testing.expectEqual(@as(u32, 0), link_id);
    }
}

test "each subscription's sign-in action links its address only while a terminal grid reads the link" {
    const alloc = std.testing.allocator;
    const head = "https://auth.example/oauth/authorize?state=";
    const Provider = struct { source: credentials.Source, payload_head: []const u8, label: []const u8 };
    for ([_]Provider{
        // The engine reads `8;`, the parameters, `;`, and the address as one
        // payload.
        .{ .source = .chatgpt_subscription, .payload_head = "8;id=fx-codex-auth;", .label = "Authorize with Codex" },
        .{ .source = .grok_subscription, .payload_head = "8;id=fx-grok-auth;", .label = "Authorize with Grok" },
        .{ .source = .google_subscription, .payload_head = "8;id=fx-google-auth;", .label = "Continue with Google" },
    }) |provider| {
        const longest = vt_emulator.max_string_bytes - provider.payload_head.len;
        const Case = struct { len: usize, linked: bool };
        for ([_]Case{ .{ .len = longest, .linked = true }, .{ .len = longest + 1, .linked = false } }) |case| {
            const url = try testLinkAddress(alloc, head, case.len);
            defer alloc.free(url);
            try expectSignInAction(alloc, provider.source, url, provider.label, if (case.linked) url else null);
        }
        // An address that can't be a link target draws the action unlinked,
        // however short it is.
        for ([_][]const u8{ "", head ++ "a b", head ++ "a\x1b\\\x1b]8;;https://evil.example\x1b\\", head ++ "a\x07", head ++ "\xc3\xa9" }) |odd| {
            try expectSignInAction(alloc, provider.source, odd, provider.label, null);
        }
    }
}

test "a sign-in address or code drawn as text shows its escapes and starts no sequence" {
    // When the Vercel address cannot be a link, its row and the code row show
    // their escapes as text, so no sequence from the sign-in server reaches
    // the terminal (RULES S8).
    const alloc = std.testing.allocator;
    const sequences = "\x1b]8;;https://evil.example\x1b\\click\x1b]8;;\x1b\\\x07\x1b[2J";
    const snapshot: login_flow.SignInSnapshot = .{
        .state = .polling,
        .verification_uri = "https://vercel.com/oauth/device?user_code=a" ++ sequences,
        .user_code = "ABCD" ++ sequences,
    };
    const Row = struct { source: credentials.Source, index: u16, text: []const u8 };
    for ([_]Row{
        .{ .source = .fx_login, .index = 2, .text = "   Open   https://vercel.com/oauth/device?user_code=a\\x1b]8;;https://evil.example\\x1b\\click" },
        .{ .source = .fx_login, .index = 3, .text = "   Code   ABCD\\x1b]8;;https://evil.example\\x1b\\click" },
        // Codex draws its code on the same row.
        .{ .source = .chatgpt_subscription, .index = 3, .text = "   Code   ABCD\\x1b]8;;https://evil.example\\x1b\\click" },
    }) |case| {
        var row = try composeSignInPickerRow(alloc, snapshot, case.source, false, 0, case.index, 200);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b]") == null);
        try std.testing.expect(std.mem.findScalar(u8, row.items, 0x07) == null);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[2J") == null);
        var grid = try vt_emulator.Grid.init(alloc, 200, 1);
        defer grid.deinit();
        try grid.feed(row.items);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try grid.rowTextTrimmed(1, &text);
        try std.testing.expect(std.mem.startsWith(u8, text.items, case.text));
        for (1..201) |col| try std.testing.expectEqual(@as(u32, 0), grid.cellAt(1, @intCast(col)).?.style.hyperlink_id);
    }
}

test "the Vercel open label links an address only while a terminal grid reads the link" {
    const alloc = std.testing.allocator;
    // The buffer holds every label, so only the link's own rule decides.
    var buf: [vt_emulator.max_string_bytes + 256]u8 = undefined;
    const head = "https://vercel.com/oauth/device?user_code=";
    // The engine reads `8;`, the parameters, `;`, and the address as one
    // payload.
    const longest = vt_emulator.max_string_bytes - "8;id=fx-vercel-auth;".len;
    const Case = struct { len: usize, linked: bool };
    for ([_]Case{ .{ .len = longest, .linked = true }, .{ .len = longest + 1, .linked = false } }) |case| {
        const url = try testLinkAddress(alloc, head, case.len);
        defer alloc.free(url);
        const label = vercelOpenLabel(&buf, url, 200);
        try std.testing.expectEqual(case.linked, label != null);
        if (label) |linked| {
            var grid = try vt_emulator.Grid.init(alloc, 200, 1);
            defer grid.deinit();
            try grid.feed(linked);
            // "   Open   " takes 10 cells, so the link starts at column 11.
            const link_id = grid.cellAt(1, 11).?.style.hyperlink_id;
            try std.testing.expect(link_id != 0);
            try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(link_id).?);
        }
    }
    // An address that can't be a link target gets no label, however short.
    for ([_][]const u8{ "", head ++ "a b", head ++ "a\x1b\\\x1b]8;;https://evil.example\x1b\\", head ++ "a\x07", head ++ "\xc3\xa9" }) |odd| {
        try std.testing.expect(vercelOpenLabel(&buf, odd, 200) == null);
    }
    // The row must hold the whole label.
    const short = head ++ "ABCD";
    const label_width = "   Open   Authorize with Vercel".len;
    try std.testing.expect(vercelOpenLabel(&buf, short, label_width) != null);
    try std.testing.expect(vercelOpenLabel(&buf, short, label_width - 1) == null);
}

fn composeAuthPickerTestGrid(
    alloc: Allocator,
    view: auth_runtime.PickerView,
    width: u16,
) !vt_emulator.Grid {
    const row_count = authPickerRowCount(view);
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(alloc);
    for (0..row_count) |row_index| {
        if (row_index > 0) try screen.appendSlice(alloc, "\r\n");
        var row = try composeAuthPickerRow(alloc, view, @intCast(row_index), row_count, width);
        defer row.deinit(alloc);
        try screen.appendSlice(alloc, row.items);
    }

    var grid = try vt_emulator.Grid.init(alloc, width, row_count);
    errdefer grid.deinit();
    try grid.feed(screen.items);
    return grid;
}

test "Codex sign-in projects the compact aligned footer through the VT emulator" {
    const alloc = std.testing.allocator;
    const url = "https://issuer.test/oauth/authorize?state=codex-state";
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .chatgpt_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
        },
    };

    try std.testing.expectEqual(@as(u16, 4), authPickerRowCount(view));
    var grid = try composeAuthPickerTestGrid(alloc, view, 80);
    defer grid.deinit();

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try grid.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings(
        "Sign in with Codex                                    Waiting for authorization…",
        row.items,
    );
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("", row.items);
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(3, &row);
    try std.testing.expectEqualStrings("  Open   Authorize with Codex", row.items);
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(4, &row);
    try std.testing.expectEqualStrings("", row.items);

    const link_cell = grid.cellAt(3, 10).?;
    try std.testing.expect(link_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(link_cell.style.hyperlink_id).?);
}

test "Grok sign-in starts with the collapsed browser flow in the VT emulator" {
    const alloc = std.testing.allocator;
    const url = "https://auth.x.ai/oauth2/authorize?state=grok-state";
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .grok_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
            .accepts_manual_code = true,
        },
    };

    try std.testing.expectEqual(@as(u16, 5), authPickerRowCount(view));
    var grid = try composeAuthPickerTestGrid(alloc, view, 80);
    defer grid.deinit();

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    const expected_rows = [_][]const u8{
        "Sign in with Grok                                     Waiting for authorization…",
        "",
        "  Open   Authorize with Grok",
        "  Browser didn't return? press tab to enter a code",
        "",
    };
    for (expected_rows, 1..) |expected, row_index| {
        row.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(row_index), &row);
        try std.testing.expectEqualStrings(expected, row.items);
    }

    const link_cell = grid.cellAt(3, 10).?;
    try std.testing.expect(link_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(link_cell.style.hyperlink_id).?);
}

test "Grok manual fallback projects the approved expanded layout through the VT emulator" {
    const alloc = std.testing.allocator;
    const url = "https://auth.x.ai/oauth2/authorize?state=grok-manual-state";
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .grok_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
            .accepts_manual_code = true,
        },
        .sign_in_code_visible = true,
    };

    try std.testing.expectEqual(@as(u16, 7), authPickerRowCount(view));
    var grid = try composeAuthPickerTestGrid(alloc, view, 80);
    defer grid.deinit();

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    const expected_rows = [_][]const u8{
        "Sign in with Grok                                     Waiting for authorization…",
        "",
        "  Open   Authorize with Grok",
        "",
        "  Paste the code shown by xAI",
        "  ┃ Paste or type the code",
        "",
    };
    for (expected_rows, 1..) |expected, row_index| {
        row.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(row_index), &row);
        try std.testing.expectEqualStrings(expected, row.items);
    }

    const link_cell = grid.cellAt(3, 10).?;
    try std.testing.expect(link_cell.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(url, grid.hyperlinkUrl(link_cell.style.hyperlink_id).?);
}

test "compact subscription browser sign-in prioritizes the authorization action" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        source: credentials.Source,
        label: []const u8,
    }{
        .{ .source = .chatgpt_subscription, .label = "Authorize with Codex" },
        .{ .source = .grok_subscription, .label = "Authorize with Grok" },
        .{ .source = .google_subscription, .label = "Continue with Google" },
    };

    for (cases) |case| {
        const view = auth_runtime.PickerView{
            .active = true,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
            .stage = .sign_in,
            .sign_in_source = case.source,
            .sign_in = .{
                .state = .polling,
                .verification_uri = "https://issuer.test/authorize",
                .accepts_manual_code = case.source == .grok_subscription or case.source == .google_subscription,
            },
        };

        var row = try composeAuthPickerRow(alloc, view, 0, 1, 80);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, case.label) != null);
    }
}

test "compact Grok sign-in keeps masked code entry without duplicate controls" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .grok_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = "https://x.ai/authorize",
            .accepts_manual_code = true,
        },
        .sign_in_code_visible = true,
        .sign_in_code_mask_count = 3,
    };

    var row = try composeAuthPickerRow(alloc, view, 0, 1, 80);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "•••") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "enter submits") == null);
    try std.testing.expect(std.mem.find(u8, row.items, "esc cancels") == null);
    try std.testing.expect(std.mem.find(u8, row.items, ui_render.selected_completion_style) != null);
}

test "partially visible auth picker shows a source window without duplicates" {
    const alloc = std.testing.allocator;
    const view = auth_runtime.PickerView{
        .active = true,
        .available_sources = auth_runtime.SourceSet.full,
        .selected_choice = .{ .source = .fx_login },
        .active_source = .vercel_oidc_token,
        .include_skip = false,
        .stage = .switch_credential,
    };

    var first_source = try composeAuthPickerRow(alloc, view, 2, 4, 80);
    defer first_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, first_source.items, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, first_source.items, "fx login") == null);

    var selected_source = try composeAuthPickerRow(alloc, view, 3, 4, 80);
    defer selected_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_source.items, "fx login") != null);

    var scrolled_view = view;
    scrolled_view.selected_choice = .{ .source = .stored_key };
    var scrolled_first = try composeAuthPickerRow(alloc, scrolled_view, 2, 4, 80);
    defer scrolled_first.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, scrolled_first.items, "fx login") != null);

    var scrolled_selected = try composeAuthPickerRow(alloc, scrolled_view, 3, 4, 80);
    defer scrolled_selected.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, scrolled_selected.items, credentials.sourceLabel(.stored_key)) != null);
}

test "Google sign-in renders browser and manual callback URL entry modes" {
    const alloc = std.testing.allocator;
    const url = "https://accounts.google.com/o/oauth2/v2/auth?state=s1";
    const browser_view = auth_runtime.PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = null,
        .active_source = null,
        .include_skip = false,
        .stage = .sign_in,
        .sign_in_source = .google_subscription,
        .sign_in = .{
            .state = .polling,
            .verification_uri = url,
            .accepts_manual_code = true,
        },
        .sign_in_code_visible = false,
    };

    try std.testing.expectEqual(@as(u16, 5), authPickerRowCount(browser_view));
    var browser_grid = try composeAuthPickerTestGrid(alloc, browser_view, 80);
    defer browser_grid.deinit();

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    const expected_browser = [_][]const u8{
        "Sign in with Google (AI Ultra)                        Waiting for authorization…",
        "",
        "  Open   Continue with Google",
        "  Browser didn't return? press tab to paste the callback URL",
        "",
    };
    for (expected_browser, 1..) |expected, row_index| {
        row.clearRetainingCapacity();
        try browser_grid.rowTextTrimmed(@intCast(row_index), &row);
        try std.testing.expectEqualStrings(expected, row.items);
    }

    var manual_view = browser_view;
    manual_view.sign_in_code_visible = true;
    try std.testing.expectEqual(@as(u16, 7), authPickerRowCount(manual_view));
    var manual_grid = try composeAuthPickerTestGrid(alloc, manual_view, 80);
    defer manual_grid.deinit();

    const expected_manual = [_][]const u8{
        "Sign in with Google (AI Ultra)                        Waiting for authorization…",
        "",
        "  Open   Continue with Google",
        "",
        "  Paste the full callback URL from your browser",
        "  ┃ Paste the full callback URL (http://127.0.0.1:...)",
        "",
    };
    for (expected_manual, 1..) |expected, row_index| {
        row.clearRetainingCapacity();
        try manual_grid.rowTextTrimmed(@intCast(row_index), &row);
        try std.testing.expectEqualStrings(expected, row.items);
    }
}

fn composePickerRowsAndFree(alloc: Allocator, item: file_index.SearchResult, skills: []const skill_runtime.Skill) !void {
    var file_row = try composeFilePickerOptionRow(alloc, 3, item, true, 300);
    file_row.deinit(alloc);
    var status_row = try composePickerStatusRowWithProvider(alloc, .copy_stage, .model, .provider, false, true, 3, 300);
    status_row.deinit(alloc);
    var slash_row = try composeSlashCompletionOptionRow(alloc, picker_test_slash_registry, "/mo", 0, true, 3, 120, 300);
    slash_row.deinit(alloc);
    var skill_row = try composeMixedSlashCompletionOptionRow(alloc, picker_test_slash_registry, "/fx-test", skills, 0, true, 3, 120, 300);
    skill_row.deinit(alloc);
}

test "picker rows that run out of memory while they grow are freed" {
    // Rows long enough to grow more than once, so a later growth can fail
    // after an earlier one.
    const spans = [_]file_index.MatchSpan{ .{ .byte_start = 4, .byte_end = 5 }, .{ .byte_start = 40, .byte_end = 44 } };
    const item: file_index.SearchResult = .{ .path = "src/" ++ text_utils.repeat("deep/", 40) ++ "main", .kind = .directory, .matched_spans = &spans };
    const skills = [_]skill_runtime.Skill{.{
        .name = "fx-test-strategy",
        .description = text_utils.repeat("coverage help ", 12),
        .path = "/tmp/.agents/skills/fx-test-strategy",
        .source = .global_agents,
    }};
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, composePickerRowsAndFree, .{ item, @as([]const skill_runtime.Skill, &skills) });
}

test "composeAgentPickerOptionRow formats peer and subagent icons, drops agent label, and shows full access badge only on mismatch" {
    const alloc = std.testing.allocator;
    const rows = [_]mention_picker.AgentRow{
        .{ .id = "p1", .mention = "round-yak", .kind = .peer, .folder = "api", .state = "idle", .full_access_mismatch = true, .title = "Fix auth" },
        .{ .id = "p2", .mention = "brisk-owl", .kind = .peer, .folder = "web", .state = "working", .full_access_mismatch = false, .title = "Add button" },
        .{ .id = "c1", .mention = "reviewer", .kind = .child, .state = "working", .title = "Check diff" },
    };
    const cols = agentColumns(&.{&rows});

    var peer_mismatch = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 100);
    defer peer_mismatch.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, peer_mismatch.items, peer_icon) != null);
    try std.testing.expect(std.mem.find(u8, peer_mismatch.items, "full access") != null);
    try std.testing.expect(std.mem.find(u8, peer_mismatch.items, "yolo") == null);
    try std.testing.expect(std.mem.find(u8, peer_mismatch.items, "agent") == null);

    var peer_same = try composeAgentPickerOptionRow(alloc, 1, rows[1], cols, false, 100);
    defer peer_same.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, peer_same.items, "full access") == null);
    try std.testing.expect(std.mem.find(u8, peer_same.items, "yolo") == null);

    var sub_row = try composeAgentPickerOptionRow(alloc, 1, rows[2], cols, true, 100);
    defer sub_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, sub_row.items, agent_icon) != null);
    try std.testing.expect(std.mem.find(u8, sub_row.items, "agent") == null);
    try std.testing.expect(std.mem.find(u8, sub_row.items, "full access") == null);

    // Untrusted escape sequences and control bytes never reach the terminal.
    const hostile = [_]mention_picker.AgentRow{.{
        .id = "p3",
        .mention = "calm-fox",
        .kind = .peer,
        .folder = "dir\x1b[31m",
        .state = "idle",
        .title = "hi\x1b]0;owned\x07\nnext",
    }};
    var hostile_row = try composeAgentPickerOptionRow(alloc, 1, hostile[0], agentColumns(&.{&hostile}), false, 120);
    defer hostile_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, hostile_row.items, "\\x1b[31m") != null);
    try std.testing.expect(std.mem.find(u8, hostile_row.items, "\\x1b]0;owned\\x07") != null);
    try std.testing.expect(std.mem.find(u8, hostile_row.items, "\n") == null);
    try std.testing.expect(std.mem.find(u8, hostile_row.items, "\x07") == null);

    // `agentRowCells` includes up to badge and excludes title; `mentionStartColumn`
    // shifts left to keep fixed columns whole while clipping title only.
    const fixed = agentRowCells(cols);
    const start_col = mentionStartColumn(20, &.{}, null, fixed, @intCast(fixed + 4));
    try std.testing.expectEqual(@as(u16, 5), start_col);
    var clipped = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, @intCast(fixed + 5));
    defer clipped.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, clipped.items, "full access") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(clipped.items) <= fixed + 5);
}

test "agentColumns caps folder width and composeAgentPickerOptionRow preserves full access badge on narrow widths" {
    const alloc = std.testing.allocator;
    const long_folder = text_utils.repeat("segment-", 30);
    const rows = [_]mention_picker.AgentRow{
        .{ .id = "p1", .mention = "round-yak.22f7", .kind = .peer, .folder = long_folder, .state = "needs approval", .full_access_mismatch = true, .title = "Fix auth" },
    };
    const cols = agentColumns(&.{&rows});
    try std.testing.expectEqual(@as(usize, max_agent_folder_cells), cols.folder);

    var wide = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 80);
    defer wide.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, wide.items, "needs approval") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "full access") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(wide.items) <= 80);

    // On a narrow viewport (or shifted start_col), folder and name shrink so
    // `state` and `full access` stay whole instead of clipping off-screen.
    var narrow = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 45);
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow.items, "needs approval") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "full access") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) <= 45);

    var very_narrow = try composeAgentPickerOptionRow(alloc, 20, rows[0], cols, false, 59);
    defer very_narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, very_narrow.items, "needs approval") != null);
    try std.testing.expect(std.mem.find(u8, very_narrow.items, "full access") != null);
}

test "agentColumns and composeAgentPickerOptionRow strip surrounding quotes from mention names" {
    const alloc = std.testing.allocator;
    const rows = [_]mention_picker.AgentRow{
        .{ .id = "p1", .mention = "\"release notes\"", .kind = .peer, .folder = "api", .state = "idle" },
    };
    const cols = agentColumns(&.{&rows});
    try std.testing.expectEqual(@as(usize, "release notes".len), cols.name);
    var row = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 80);
    defer row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, row.items, "release notes") != null);
    try std.testing.expect(std.mem.findScalar(u8, row.items, '"') == null);
}

test "composeAgentPickerOptionRow keeps deterministic @handle visible beside mutable peer titles" {
    const alloc = std.testing.allocator;
    const rows = [_]mention_picker.AgentRow{
        .{ .id = "p1", .mention = "\"very long mutable peer title here\"", .handle = "round-yak", .kind = .peer, .folder = "", .state = "" },
    };
    const cols = agentColumns(&.{&rows});
    var wide = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 80);
    defer wide.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, wide.items, "very long mutable") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "@round-yak") != null);

    var narrow = try composeAgentPickerOptionRow(alloc, 1, rows[0], cols, false, 18);
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow.items, "@round-yak") != null);
}
