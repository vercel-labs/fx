//! Contract tests pinning the rules in `src/ui/DESIGN.md` and `src/ui/design/*.md`
//! directly against the real fx presentation, layout, and theme modules.

const std = @import("std");
const activity_status = @import("../core/output/activity_status.zig");
const command_specs = @import("../core/slash_commands/command_specs.zig");
const display_width = @import("../core/shared/display_width.zig");
const shared_theme = @import("../core/shared/theme.zig");
const types = @import("../core/shared/types.zig");
const input_presentation = @import("footer/input_presentation.zig");
const render_input = @import("footer/render_input.zig");
const InputRuntime = @import("../core/input/runtime.zig").Runtime;
const ui_render = @import("render.zig");
const frame_layout = @import("render_engine/frame_layout.zig");
const transcript_blocks = @import("render_engine/transcript_blocks.zig");

const contract_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .presentation_category = .model, .has_args = true },
};
const contract_slash_registry = command_specs.SlashRegistry.fromSpecs(contract_slash_specs[0..]);

fn contractRenderContext(input: *const InputRuntime) render_input.RenderContext {
    return .{
        .slash_registry = contract_slash_registry,
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

fn stripAnsi(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(input, i);
            if (end > i) {
                i = end;
                continue;
            }
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "UI-N0.1 UI-N1.1 UI-N2.1 notice glyphs, topic weight, empty topic, and detail indent" {
    const alloc = std.testing.allocator;

    try std.testing.expectEqualStrings("»", types.noticeGlyph(.neutral));
    try std.testing.expectEqualStrings("i", types.noticeGlyph(.information));
    try std.testing.expectEqualStrings("✓", types.noticeGlyph(.success));
    try std.testing.expectEqualStrings("!", types.noticeGlyph(.warning));
    try std.testing.expectEqualStrings("✗", types.noticeGlyph(.@"error"));
    try std.testing.expectEqualStrings("⊘", types.noticeGlyph(.cancelled));

    const styles: transcript_blocks.Styles = .{
        .system_notice_label_style = "\x1b[1;37m",
        .system_notice_text_style = "\x1b[37m",
        .reset_style = "\x1b[0m",
        .dim_style = "\x1b[2m",
        .notice_warning_style = "\x1b[33m",
    };
    const rendered = try transcript_blocks.renderSemanticNotice(alloc, .{
        .topic = "skills",
        .tone = .warning,
        .body = "1 discovery issue",
        .detail = "Check SKILL.md.\n└ bad frontmatter",
        .detail_visibility = .compact_and_full,
    }, styles, 60);
    defer alloc.free(rendered);

    // Bold glyph followed by normal-weight topic in the tone's own slot.
    try std.testing.expect(std.mem.find(u8, rendered, "\x1b[33m\x1b[1m! \x1b[0m\x1b[33m\x1b[22mskills:\x1b[0m") != null);

    const plain = try stripAnsi(alloc, rendered);
    defer alloc.free(plain);
    var lines = std.mem.splitScalar(u8, plain, '\n');
    try std.testing.expectEqualStrings("! skills: 1 discovery issue", lines.next().?);
    try std.testing.expectEqualStrings("  Check SKILL.md.", lines.next().?);
    // Tree detail rows stay flush at column 0.
    try std.testing.expectEqualStrings("└ bad frontmatter", lines.next().?);
    try std.testing.expect(lines.next() == null);

    // Empty topic omits the colon and renders the body directly after the glyph.
    const no_topic = try transcript_blocks.renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .cancelled,
        .body = "Cancelled",
    }, styles, 40);
    defer alloc.free(no_topic);
    const plain_no_topic = try stripAnsi(alloc, no_topic);
    defer alloc.free(plain_no_topic);
    try std.testing.expectEqualStrings("⊘ Cancelled", plain_no_topic);
}

test "UI-F4.1 UI-F4.2 UI-F4.3 UI-F4.6 status line keeps mode before model on one row with strict priority" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);

    var hint_buf: [256]u8 = undefined;
    const ask_left = ui_render.buildHintLine(false, true, "gpt-5.1", .ask, false, .auto, false, .{}, 80, &hint_buf);
    const ask_plain = try stripAnsi(alloc, ask_left);
    defer alloc.free(ask_plain);
    try std.testing.expectEqualStrings("ask · gpt-5.1", ask_plain);

    const auto_left = ui_render.buildHintLine(false, true, "gpt-5.1", .auto, false, .auto, false, .{}, 80, &hint_buf);
    const auto_plain = try stripAnsi(alloc, auto_left);
    defer alloc.free(auto_plain);
    try std.testing.expectEqualStrings("auto · gpt-5.1", auto_plain);

    // Full access replaces auto before the model on the left, not on the right.
    const yolo_left = ui_render.buildHintLine(false, true, "gpt-5.1", .yolo, false, .auto, false, .{}, 80, &hint_buf);
    const yolo_plain = try stripAnsi(alloc, yolo_left);
    defer alloc.free(yolo_plain);
    try std.testing.expectEqualStrings("full access · gpt-5.1", yolo_plain);

    var ctx = contractRenderContext(&input);
    ctx.permission_mode = .yolo;
    ctx.upgrade_status = "update ready: ctrl+g to reload";
    ctx.mcp_status = "mcp: 1 server";

    var steady = try input_presentation.composeHintRow(alloc, false, ctx, .hidden, 80);
    defer steady.deinit(alloc);
    try std.testing.expect(std.mem.findScalar(u8, steady.items, '\n') == null);
    const steady_plain = try stripAnsi(alloc, steady.items);
    defer alloc.free(steady_plain);
    try std.testing.expect(std.mem.startsWith(u8, steady_plain, "full access · gpt-5.1"));
    try std.testing.expect(std.mem.find(u8, steady_plain, "update ready: ctrl+g to reload") != null);
    // Higher-priority upgrade status suppresses lower-priority mcp status.
    try std.testing.expect(std.mem.find(u8, steady_plain, "mcp: 1 server") == null);

    // Armed clear cue outranks ordinary status.
    ctx.esc_clear_armed = true;
    var clear_row = try input_presentation.composeHintRow(alloc, false, ctx, .hidden, 80);
    defer clear_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, clear_row.items, "esc again to clear") != null);
    try std.testing.expect(std.mem.find(u8, clear_row.items, "update ready") == null);

    // Armed interrupt outranks armed clear.
    ctx.esc_interrupt_armed = true;
    var interrupt_row = try input_presentation.composeHintRow(alloc, false, ctx, .hidden, 80);
    defer interrupt_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, interrupt_row.items, "esc again to interrupt") != null);
    try std.testing.expect(std.mem.find(u8, interrupt_row.items, "esc again to clear") == null);

    // Armed quit owns the row.
    ctx.ctrl_c_pending = true;
    var quit_row = try input_presentation.composeHintRow(alloc, false, ctx, .hidden, 80);
    defer quit_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, quit_row.items, "press ctrl+c again to exit") != null);
}

test "UI-A1.2 UI-A1.3 UI-A1.4 UI-A1.5 UI-A1.6 activity phases, clock blink lock, wait freeze, and burst stability" {
    try std.testing.expectEqualStrings("• Working", activity_status.markedTurnPhaseLabel(.working));
    try std.testing.expectEqualStrings("• Thinking", activity_status.markedTurnPhaseLabel(.thinking));
    try std.testing.expectEqualStrings("• Generating", activity_status.markedTurnPhaseLabel(.generating));
    try std.testing.expectEqualStrings("• Running", activity_status.markedTurnPhaseLabel(.running));

    // Burst stability: Running does not flicker back to Working between tool calls.
    try std.testing.expectEqual(types.TurnPhase.running, activity_status.shownTurnPhase(.running, .working));
    try std.testing.expectEqual(types.TurnPhase.thinking, activity_status.shownTurnPhase(.running, .thinking));

    var buf: [128]u8 = undefined;
    var stream: types.StreamState = .{
        .active = true,
        .phase = .thinking,
        .turn_started_ms = 1_000,
        .token_progress = .{ .input_tokens = 1_200, .output_tokens = 450 },
    };
    try std.testing.expectEqualStrings("• Thinking (5s) (↑1.2k ↓450)", activity_status.buildTurnLabel(&buf, stream, 6_000).?);

    // Clock-locked 500ms blink: lit on the first half of each second, dark on the second half.
    try std.testing.expectEqual(@as(?bool, true), activity_status.activityBlinkVisible(stream, 6_000));
    try std.testing.expectEqual(@as(?bool, false), activity_status.activityBlinkVisible(stream, 6_500));
    try std.testing.expectEqual(@as(?bool, true), activity_status.activityBlinkVisible(stream, 7_000));

    // Waiting freezes the clock and keeps the marker steady-on; wait duration is excluded afterward.
    activity_status.syncWaitingClock(&stream, true, 6_000);
    try std.testing.expectEqual(@as(?bool, true), activity_status.activityBlinkVisible(stream, 9_500));
    try std.testing.expectEqual(@as(?i64, 5), activity_status.turnSeconds(stream, 9_500));
    activity_status.syncWaitingClock(&stream, false, 16_000);
    try std.testing.expectEqual(@as(?i64, 5), activity_status.turnSeconds(stream, 16_000));
}

test "UI-G1.2 UI-G1.3 frame layout follows short content with no phantom activity reservation" {
    const solved = frame_layout.solve(.{
        .terminal = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top = 4,
        .transcript = .{
            .natural_visual_rows = 3,
            .footer_boundary_gap_rows = 1,
        },
        .footer = .{
            .natural_rows = 3,
            .min_rows = 3,
            .max_rows = 6,
            .input_rows = 1,
        },
        .activity = .none,
    });

    // Preserved shell occupies rows 1..3; transcript starts at row 4; footer follows immediately after G2.
    try std.testing.expectEqual(@as(u16, 4), solved.transcript_area.top);
    try std.testing.expectEqual(@as(u16, 6), solved.transcript_area.bottom);
    try std.testing.expect(solved.activity_row == null);
    try std.testing.expectEqual(@as(u16, 0), solved.activity_rows);
    try std.testing.expectEqual(@as(u16, 7), solved.blank_area.top);
    try std.testing.expect(solved.footer_gap_area.isEmpty());
    try std.testing.expectEqual(@as(u16, 8), solved.footer_area.top);
    try std.testing.expectEqual(@as(u16, 10), solved.footer_area.bottom);
    // Compact layout: does not pad to row 24 in a short conversation.
    try std.testing.expect(solved.footer_area.bottom < 24);

    // With active thinking, G1 separates transcript from A1 and G2 separates A1 from the footer.
    const active = frame_layout.solve(.{
        .terminal = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top = 4,
        .transcript = .{
            .natural_visual_rows = 3,
            .footer_boundary_gap_rows = 1,
        },
        .footer = .{
            .natural_rows = 3,
            .min_rows = 3,
            .max_rows = 6,
            .input_rows = 1,
        },
        .activity = frame_layout.ActivityState.thinkingAfterUserTurn(),
    });
    try std.testing.expectEqual(@as(u16, 7), active.blank_area.top);
    try std.testing.expectEqual(@as(?u16, 8), active.activity_row);
    try std.testing.expectEqual(@as(u16, 9), active.footer_gap_area.top);
    try std.testing.expectEqual(@as(u16, 10), active.footer_area.top);
    try std.testing.expect(active.footer_area.bottom < 24);
}

test "UI-TOK.2 theme defaults stay monochrome-first and ship all four named themes" {
    try std.testing.expectEqual(@as(usize, 4), shared_theme.named_themes.len);
    try std.testing.expect(shared_theme.namedTheme("geist") != null);
    try std.testing.expect(shared_theme.namedTheme("breadbin") != null);
    try std.testing.expect(shared_theme.namedTheme("dotmatrix") != null);
    try std.testing.expect(shared_theme.namedTheme("beige") != null);

    // Default terminal-following themes keep diff markers monochrome and failures dim.
    shared_theme.setSource(null, .none);
    defer shared_theme.setSource(null, .none);
    ui_render.initTheme(false, null);
    try std.testing.expectEqualStrings("", ui_render.diff_added_marker_style);
    try std.testing.expectEqualStrings("", ui_render.diff_removed_marker_style);
    try std.testing.expectEqualStrings(shared_theme.fx_dark.dim_style, ui_render.failure_style);
}
