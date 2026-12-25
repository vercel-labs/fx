const std = @import("std");
const activity_runtime = @import("activity_runtime.zig");
const types = @import("../shared/types.zig");

/// The warning sign before a waiting or "needs you" status.
const warning_sign = "⚠ ";
/// The thinking row's bullet, before a request that is on the wire again.
const live_bullet = "• ";
const label_capacity = types.RouteRecoveryStatus.label_max_bytes + @max(warning_sign.len, live_bullet.len);

/// The status row for a route recovery status. A recovery-module status shows
/// its `text`, or its `short` form when the row is narrower than `text`,
/// behind the sign its tone calls for. The module refreshes its own countdown
/// once a second, so the row never computes time itself.
const RouteRecoveryStatus = struct {
    status: types.RouteRecoveryStatus,
    label: [label_capacity]u8 = undefined,
    label_len: usize = 0,
    short: [label_capacity]u8 = undefined,
    short_len: usize = 0,

    fn init(status: types.RouteRecoveryStatus) RouteRecoveryStatus {
        var result = RouteRecoveryStatus{ .status = status };
        if (status.fromModule()) {
            const sign = switch (status.tone()) {
                .live => live_bullet,
                .warning, .success, .danger => warning_sign,
            };
            result.label_len = signed(&result.label, sign, status.text.slice());
            if (status.short.len > 0) result.short_len = signed(&result.short, sign, status.short.slice());
        } else {
            const label = status.label(&result.label);
            store_label(result.label[0..], &result.label_len, label);
        }
        return result;
    }

    fn signed(buf: *[label_capacity]u8, sign: []const u8, text: []const u8) usize {
        @memcpy(buf[0..sign.len], sign);
        const len = @min(text.len, buf.len - sign.len);
        @memcpy(buf[sign.len..][0..len], text[0..len]);
        return sign.len + len;
    }

    fn projection(self: *const RouteRecoveryStatus) activity_runtime.ActivityProjection {
        return .{ .turn_thinking = .{
            .label = self.label[0..self.label_len],
            .short_label = if (self.short_len > 0) self.short[0..self.short_len] else null,
            .tone = switch (self.status.tone()) {
                .live => .live,
                .warning => .warning,
                .success => .success,
                .danger => .danger,
            },
        } };
    }
};

const ApiStatus = struct {
    label: [512]u8 = undefined,
    label_len: usize = 0,
    tone: activity_runtime.ActivityProjection.Tone = .danger,

    fn init(label: []const u8, tone: activity_runtime.ActivityProjection.Tone) ApiStatus {
        var result = ApiStatus{ .tone = tone };
        store_label(result.label[0..], &result.label_len, label);
        return result;
    }

    fn projection(self: *const ApiStatus) activity_runtime.ActivityProjection {
        return .{ .turn_thinking = .{
            .label = self.label[0..self.label_len],
            .tone = self.tone,
        } };
    }
};

pub const State = union(enum) {
    none,
    route_recovery: RouteRecoveryStatus,
    api: ApiStatus,

    pub fn projection(self: *const State) ?activity_runtime.ActivityProjection {
        return switch (self.*) {
            .none => null,
            .route_recovery => |*status| status.projection(),
            .api => |*status| status.projection(),
        };
    }

    pub fn set_route_recovery(self: *State, status: types.RouteRecoveryStatus) void {
        self.* = .{ .route_recovery = RouteRecoveryStatus.init(status) };
    }

    pub fn set_api(
        self: *State,
        label: []const u8,
        tone: activity_runtime.ActivityProjection.Tone,
    ) void {
        self.* = .{ .api = ApiStatus.init(label, tone) };
    }

    /// Whether the status shown is a request waiting for the user, which one
    /// Esc ends. Enter on an empty composer continues it only when it takes a
    /// resend (`takesContinue`).
    pub fn waitsForUser(self: *const State) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.status.kind == .need_user,
            .none, .api => false,
        };
    }

    /// Live recovery state for the shown status row, excluding `safety_review`.
    pub noinline fn liveRecovery(self: *const State) ?types.LiveRecovery {
        return if (self.* == .route_recovery) types.LiveRecovery.fromStatus(&self.route_recovery.status) else null;
    }

    /// Whether the status shown is a timed retry countdown after a failed model
    /// request, which one Esc cancels (`stopsFailedRequest`). Safety review
    /// waits stay active work.
    pub fn waitsForRetry(self: *const State) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.status.kind == .waiting and !status.status.safety_review,
            .none, .api => false,
        };
    }

    /// Whether Enter on an empty composer answers the wait shown, which
    /// resends the request. A daily limit or monthly allowance takes no
    /// resend: only its own picker, a switch, or Esc ends it
    /// (`recovery.Status.Need.takesContinue`).
    pub fn takesContinue(self: *const State) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.status.kind == .need_user and
                if (status.status.need) |need| need.takesContinue() else true,
            .none, .api => false,
        };
    }

    /// What a turn's "Cancelled" line asks when the person cancels it now:
    /// nothing when the cancel stops a model request that failed.
    pub fn cancelQuestion(self: *const State) types.CancelQuestion {
        return if (self.showsFailedRequest()) .none else .ask;
    }

    /// Whether a cancel now stops a model request that failed
    /// (`types.RouteRecoveryStatus.stopsFailedRequest`).
    fn showsFailedRequest(self: *const State) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.status.stopsFailedRequest(),
            .none, .api => false,
        };
    }

    /// Whether the status shown is a request waiting for the user to sign in.
    pub fn waitsForSignIn(self: *const State) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.status.kind == .need_user and
                if (status.status.need) |need| need == .sign_in else false,
            .none, .api => false,
        };
    }

    /// Whether the status shown is a request waiting for the user to answer
    /// a failure other than an expired sign-in, such as a refusal or running
    /// out of credits.
    pub fn waitsForAnswer(self: *const State) bool {
        return self.waitsForUser() and !self.waitsForSignIn();
    }

    pub fn clear_route_recovery(self: *State) bool {
        return switch (self.*) {
            .route_recovery => blk: {
                self.* = .none;
                break :blk true;
            },
            .none, .api => false,
        };
    }

    pub fn clear(self: *State) bool {
        return switch (self.*) {
            .none => false,
            .route_recovery, .api => blk: {
                self.* = .none;
                break :blk true;
            },
        };
    }

    pub fn reset(self: *State) void {
        self.* = .none;
    }
};

fn store_label(buffer: []u8, len: *usize, label: []const u8) void {
    if (label.ptr != buffer.ptr) {
        const copied_len = @min(label.len, buffer.len);
        @memcpy(buffer[0..copied_len], label[0..copied_len]);
        len.* = copied_len;
        return;
    }
    len.* = label.len;
}

const testText = types.testRecoveryText;

fn expectLabel(state: *const State, label: []const u8, short: ?[]const u8, tone: activity_runtime.ActivityProjection.Tone) !void {
    switch (state.projection().?) {
        .turn_thinking => |projection| {
            try std.testing.expectEqualStrings(label, projection.label);
            if (short) |expected| {
                try std.testing.expectEqualStrings(expected, projection.short_label.?);
            } else {
                try std.testing.expect(projection.short_label == null);
            }
            try std.testing.expectEqual(tone, projection.tone);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "worker status shows the recovery module's text behind the sign its kind calls for" {
    var state: State = .none;
    state.set_route_recovery(.{
        .kind = .waiting,
        .text = testText("Connection lost · retrying in 4s (try 3) · 12s"),
        .attempt = 2,
    });
    try expectLabel(&state, "⚠ Connection lost · retrying in 4s (try 3) · 12s", null, .warning);

    // A resend wears the thinking row's bullet in its live tone. Each refresh
    // from the module replaces the row; nothing counts locally.
    state.set_route_recovery(.{
        .kind = .retrying,
        .text = testText("Connection lost · retrying (try 2) · 14s"),
        .attempt = 2,
    });
    try expectLabel(&state, "• Connection lost · retrying (try 2) · 14s", null, .live);

    state.set_route_recovery(.{
        .kind = .need_user,
        .need = .content_filter,
        .text = testText("Blocked by the content filter · press Esc and rephrase"),
        .short = testText("Blocked by content filter · Esc, then rephrase"),
    });
    try expectLabel(
        &state,
        "⚠ Blocked by the content filter · press Esc and rephrase",
        "⚠ Blocked by content filter · Esc, then rephrase",
        .warning,
    );

    try std.testing.expect(state.clear_route_recovery());
    try std.testing.expect(state.projection() == null);
}

test "worker status keeps fx's wording for terminal outcomes" {
    var state: State = .none;
    state.set_route_recovery(.{
        .kind = .terminal_provider_error,
        .attempt = 3,
        .cause = .response_interrupted,
    });
    try expectLabel(&state, "⚠ Response ended early · stopped after 3 attempts", null, .danger);
}

test "worker status API state is sticky until explicitly cleared" {
    var state: State = .none;
    state.set_api("⚠ API access denied · HTTP 403 · Provider: wafer", .danger);

    try std.testing.expect(!state.clear_route_recovery());
    try expectLabel(&state, "⚠ API access denied · HTTP 403 · Provider: wafer", null, .danger);
    try std.testing.expect(state.clear());
    try std.testing.expect(state.projection() == null);
}

test "Enter answers a wait for the user, but not a daily limit, which takes no resend" {
    const Case = struct { status: ?types.RouteRecoveryStatus, takes: bool };
    const cases = [_]Case{
        .{ .status = null, .takes = false },
        .{ .status = .{ .kind = .retrying, .attempt = 2 }, .takes = false },
        .{ .status = .{ .kind = .need_user }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .rejected }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .quota }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .sign_in }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .content_filter }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .too_long }, .takes = true },
        .{ .status = .{ .kind = .need_user, .need = .daily_limit }, .takes = false },
    };
    for (cases) |case| {
        var state: State = .none;
        if (case.status) |status| state.set_route_recovery(status);
        try std.testing.expectEqual(case.takes, state.takesContinue());
        // Esc still ends every wait for the user.
        try std.testing.expectEqual(case.status != null and case.status.?.kind == .need_user, state.waitsForUser());
    }

    var retry_state: State = .none;
    retry_state.set_route_recovery(.{ .kind = .waiting, .attempt = 1 });
    try std.testing.expect(retry_state.waitsForRetry());
    try std.testing.expect(!retry_state.waitsForUser());
    retry_state.set_route_recovery(.{ .kind = .waiting, .attempt = 1, .safety_review = true });
    try std.testing.expect(!retry_state.waitsForRetry());
    retry_state.set_route_recovery(.{ .kind = .retrying, .attempt = 2, .own_resend = true });
    try std.testing.expect(!retry_state.waitsForRetry());
    retry_state.set_route_recovery(.{ .kind = .need_user, .need = .quota });
    try std.testing.expect(!retry_state.waitsForRetry());
}

test "live retrying: State.liveRecovery tracks retrying/need_user while keeping waitsForUser narrow" {
    var state: State = .none;
    try std.testing.expect(state.liveRecovery() == null);
    state.set_route_recovery(.{ .kind = .waiting, .failure = .server });
    try std.testing.expect(!state.waitsForUser());
    try std.testing.expectEqualStrings("Gateway error", state.liveRecovery().?.retrying.slice());

    state.set_route_recovery(.{ .kind = .waiting, .safety_review = true, .failure = .server });
    try std.testing.expect(!state.waitsForUser());
    try std.testing.expect(state.liveRecovery() == null);

    state.set_route_recovery(.{ .kind = .need_user, .need = .rejected });
    try std.testing.expect(state.waitsForUser());
    try std.testing.expectEqual(types.LiveRecovery.need_user, state.liveRecovery().?);
}
