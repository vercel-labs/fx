const std = @import("std");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const activity_overlay = @import("activity_overlay.zig");
const frame_layout = @import("frame_layout.zig");

pub fn resolve(
    projection: activity_runtime.ActivityProjection,
    activity: frame_layout.ActivityState,
    layout: frame_layout.FrameLayout,
) activity_overlay.ActivityPlacement {
    return switch (projection) {
        .none => .none,
        .turn_thinking => resolveTransient(activity, layout),
    };
}

fn resolveTransient(
    activity: frame_layout.ActivityState,
    layout: frame_layout.FrameLayout,
) activity_overlay.ActivityPlacement {
    return switch (activity) {
        .thinking => |thinking| if (layout.activity_row) |row|
            .{ .transient_row = .{
                .row = row,
                .row_count = @max(layout.activity_rows, 1),
                .gap_above_rows = thinking.gap_above_activity,
                .footer_clearance_rows = thinking.footer_gap_after_activity,
            } }
        else
            .none,
        .none => .none,
    };
}

fn testLayout() frame_layout.FrameLayout {
    return frame_layout.solve(.{
        .terminal = .{
            .rows = 12,
            .cols = 80,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
        },
        .owned_top = 1,
        .footer = .{ .natural_rows = 4, .min_rows = 1, .max_rows = 4 },
        .transcript = .{ .natural_visual_rows = 5 },
        .activity = .{ .thinking = .{ .gap_above_activity = 1 } },
    });
}

test "activity placement maps projection only through solved layout" {
    const layout = testLayout();

    try std.testing.expectEqual(
        activity_overlay.ActivityPlacement.none,
        resolve(.none, .none, layout),
    );
    switch (resolve(
        .{ .turn_thinking = .{ .label = "thinking" } },
        .{ .thinking = .{ .gap_above_activity = 1, .footer_gap_after_activity = 1 } },
        layout,
    )) {
        .transient_row => |activity| {
            try std.testing.expectEqual(layout.activity_row.?, activity.row);
            try std.testing.expectEqual(@as(u16, 1), activity.gap_above_rows);
            try std.testing.expectEqual(@as(u16, 1), activity.footer_clearance_rows);
        },
        .none => return error.TestUnexpectedResult,
    }
}
