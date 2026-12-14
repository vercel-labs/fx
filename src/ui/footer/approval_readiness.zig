const std = @import("std");
const permission_request = @import("../../core/permissions/permission_request.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const interaction_state = @import("interaction_state.zig");
const resize_runtime = @import("../resize_runtime.zig");

const ApprovalProjection = approval_prompt.Projection;

pub const SettledFileApproval = struct {
    request_id: u64,
    file_request: permission_request.FileApprovalRequest,
    rows: u16,
    cols: u16,
};

pub fn settledFileApproval(
    shell: anytype,
    approval: ApprovalProjection,
) ?SettledFileApproval {
    const Shell = @TypeOf(shell.*);
    if (comptime !(@hasField(Shell, "render_requests") and
        @hasField(Shell, "layout") and
        @hasField(Shell, "terminal_dimensions_invalid") and
        @hasField(Shell, "pending_resize_observation")))
    {
        return null;
    } else {
        const request = approval.request;
        const file_request = request.file orelse return null;
        if (!shell.render_requests.settledForApproval()) return null;
        if (!resize_runtime.lifecycleIdle(shell)) return null;
        if (shell.layout.rows == 0 or shell.layout.cols == 0) return null;
        return .{
            .request_id = request.id,
            .file_request = file_request,
            .rows = shell.layout.rows,
            .cols = shell.layout.cols,
        };
    }
}

/// An approval that a yes could answer now: the terminal's size is settled.
/// `shown_choice` is the choice the prompt held when the key came, which a
/// frame must have shown selected; `choice_index` is the choice the key picks,
/// whose label a frame must have shown whole. A digit picks another choice in
/// the same key; Enter picks the shown one.
pub const SettledApproval = struct {
    request_id: u64,
    file: bool,
    rows: u16,
    cols: u16,
    shown_choice: u8,
    choice_index: u8,
};

pub fn settledApproval(
    shell: anytype,
    approval: ApprovalProjection,
) ?SettledApproval {
    const Shell = @TypeOf(shell.*);
    if (comptime !(@hasField(Shell, "render_requests") and
        @hasField(Shell, "layout") and
        @hasField(Shell, "terminal_dimensions_invalid") and
        @hasField(Shell, "pending_resize_observation")))
    {
        return null;
    } else {
        if (!shell.render_requests.settledForApproval()) return null;
        if (!resize_runtime.lifecycleIdle(shell)) return null;
        if (shell.layout.rows == 0 or shell.layout.cols == 0) return null;
        return .{
            .request_id = approval.request.id,
            .file = approval.request.file != null,
            .rows = shell.layout.rows,
            .cols = shell.layout.cols,
            .shown_choice = approval.choice_index,
            .choice_index = approval.choice_index,
        };
    }
}

fn identityObservedAt(screen_state: *const interaction_state.ApprovalScreenState, settled: SettledApproval) bool {
    if (screen_state.observed_request_id != settled.request_id) return false;
    const size = screen_state.identity_observed_at orelse return false;
    return size[0] == settled.rows and size[1] == settled.cols;
}

pub fn committedFooterApprovalRows(shell: anytype) ?u16 {
    const Shell = @TypeOf(shell.*);
    if (comptime !(@hasField(Shell, "layout") and
        @hasField(Shell, "footer_viewport")))
    {
        return null;
    } else {
        if (!shell.footer_viewport.has_frame or
            shell.footer_viewport.externally_invalidated)
        {
            return null;
        }

        const geometry = shell.footer_viewport.geometry;
        if (geometry.top_divider == 0 or
            geometry.hint < geometry.top_divider or
            geometry.hint > shell.layout.rows)
        {
            return null;
        }
        return geometry.hint - geometry.top_divider + 1;
    }
}

/// An approval answer needs a committed frame that showed that approval: a
/// yes grants only what the person saw, the request's identity and the whole
/// label of the choice they picked, at the size the terminal has now. A file
/// also needs every choice and its change shown, and its path in that frame.
pub fn screenCommitSupportsAffirmative(
    settled: SettledApproval,
    screen_state: *const interaction_state.ApprovalScreenState,
) bool {
    const commit = screen_state.screen_commit orelse return false;
    if (commit.request_id != settled.request_id) return false;
    if (commit.rows != settled.rows or commit.cols != settled.cols) return false;
    if (commit.choice_index != settled.shown_choice) return false;
    if (settled.choice_index >= commit.choice_labels_whole.len) return false;
    if (!commit.choice_labels_whole[settled.choice_index]) return false;
    if (!settled.file) return commit.identity_visible or identityObservedAt(screen_state, settled);
    const change_seen = commit.changed_or_notice_visible or
        (screen_state.changed_or_notice_observed and screen_state.observed_request_id == settled.request_id);
    return commit.identity_visible and commit.all_decision_controls_visible and change_seen;
}

fn commandCommitForTest(overrides: struct {
    request_id: u64 = 7,
    rows: u16 = 24,
    cols: u16 = 80,
    identity_visible: bool = true,
    choice_index: u8 = 0,
    choice_labels_whole: [3]bool = @splat(true),
}) interaction_state.ApprovalScreenCommit {
    return .{
        .request_id = overrides.request_id,
        .rows = overrides.rows,
        .cols = overrides.cols,
        .identity_visible = overrides.identity_visible,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = false,
        .choice_index = overrides.choice_index,
        .choice_labels_whole = overrides.choice_labels_whole,
    };
}

test "a command yes needs a committed frame that showed the command and the whole label of the choice it grants" {
    const settled: SettledApproval = .{ .request_id = 7, .file = false, .rows = 24, .cols = 80, .shown_choice = 0, .choice_index = 0 };
    var state: interaction_state.ApprovalScreenState = .{};
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    state.recordScreenCommit(7, commandCommitForTest(.{}));
    try std.testing.expect(screenCommitSupportsAffirmative(settled, &state));

    // Another request's frame, or a frame at another size, shows nothing of this one.
    state = .{};
    state.recordScreenCommit(8, commandCommitForTest(.{ .request_id = 8 }));
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));
    state = .{};
    state.recordScreenCommit(7, commandCommitForTest(.{ .rows = 5 }));
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    // Enter grants the selected choice, so the frame must have shown it selected.
    state = .{};
    state.recordScreenCommit(7, commandCommitForTest(.{ .choice_index = 1 }));
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    // A digit picks another choice in the same key: the frame showed the
    // prompt as it was, and the picked choice's label whole.
    state = .{};
    state.recordScreenCommit(7, commandCommitForTest(.{ .choice_labels_whole = .{ true, false, true } }));
    var digit = settled;
    digit.choice_index = 1;
    try std.testing.expect(!screenCommitSupportsAffirmative(digit, &state));
    digit.choice_index = 2;
    try std.testing.expect(screenCommitSupportsAffirmative(digit, &state));
}

test "a command yes after the command scrolled away needs the command shown at the same size" {
    const settled: SettledApproval = .{ .request_id = 7, .file = false, .rows = 24, .cols = 80, .shown_choice = 0, .choice_index = 0 };
    var state: interaction_state.ApprovalScreenState = .{};
    state.recordScreenCommit(7, commandCommitForTest(.{ .identity_visible = false }));
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    // Seen at this size, then scrolled past its first row: still seen.
    state.recordScreenCommit(7, commandCommitForTest(.{}));
    state.recordScreenCommit(7, commandCommitForTest(.{ .identity_visible = false }));
    try std.testing.expect(screenCommitSupportsAffirmative(settled, &state));

    // Seen at another size, hidden at this one: a new size must show it again.
    state = .{};
    state.recordScreenCommit(7, commandCommitForTest(.{ .rows = 40, .cols = 120 }));
    state.recordScreenCommit(7, commandCommitForTest(.{ .identity_visible = false }));
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));
}

test "a file yes still needs its path in the frame, every choice whole, and its change seen" {
    const settled: SettledApproval = .{ .request_id = 7, .file = true, .rows = 24, .cols = 80, .shown_choice = 0, .choice_index = 0 };
    var state: interaction_state.ApprovalScreenState = .{};
    var commit = commandCommitForTest(.{});
    commit.changed_or_notice_visible = true;
    state.recordScreenCommit(7, commit);
    try std.testing.expect(screenCommitSupportsAffirmative(settled, &state));

    commit.all_decision_controls_visible = false;
    state.recordScreenCommit(7, commit);
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    // A file's path seen earlier does not stand in for the path in this frame.
    commit.all_decision_controls_visible = true;
    commit.identity_visible = false;
    state.recordScreenCommit(7, commit);
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));
}

test "what a frame showed of one request says nothing about another with the same size" {
    var state: interaction_state.ApprovalScreenState = .{};
    // Request 7's command showed at 24x80, then request 8's did not.
    state.recordScreenCommit(7, commandCommitForTest(.{}));
    state.recordScreenCommit(8, commandCommitForTest(.{ .request_id = 8, .identity_visible = false }));
    const settled: SettledApproval = .{ .request_id = 8, .file = false, .rows = 24, .cols = 80, .shown_choice = 0, .choice_index = 0 };
    try std.testing.expect(!screenCommitSupportsAffirmative(settled, &state));

    // A file's change seen for request 7 is not seen for request 8.
    var file_state: interaction_state.ApprovalScreenState = .{};
    var seen = commandCommitForTest(.{});
    seen.changed_or_notice_visible = true;
    file_state.recordScreenCommit(7, seen);
    file_state.recordScreenCommit(8, commandCommitForTest(.{ .request_id = 8 }));
    var file_settled = settled;
    file_settled.file = true;
    try std.testing.expect(!screenCommitSupportsAffirmative(file_settled, &file_state));
}
