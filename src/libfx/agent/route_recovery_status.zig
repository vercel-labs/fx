//! The route recovery status a turn shows while its request waits, retries,
//! asks the person or stops: the recovery module's status (`recovery.Status`)
//! with fx's labels, tones and the report that fx ask and ACP share. It is
//! engine behavior, so it lives in libfx and hosts reach it through
//! `lib.zig`.

const std = @import("std");
const types = @import("../../core/shared/types.zig");
const recovery = @import("../recovery/recovery.zig");

pub const RouteRecoveryStatusTone = enum {
    /// The thinking row's own bullet and color, held still: a request that is
    /// on the wire again. Animating it belongs to the status line.
    live,
    warning,
    success,
    danger,
};

pub const RouteRecoveryStatus = struct {
    pub const label_max_bytes: usize = 512;

    pub const Kind = enum {
        // The recovery module's status kinds (`src/libfx/recovery/recovery.zig`
        // `Status.Kind`). Its `clear` reaches hosts as the
        // `clear_route_recovery_status` event instead of a status.
        waiting,
        retrying,
        need_user,
        /// The request succeeded after the module showed a status. It
        /// carries the attempt that succeeded and the last failure fx
        /// retried. Hosts that report a result show it; the TUI clears its
        /// status line.
        recovered,
        /// The request ended on an error after the module showed a status,
        /// with no terminal status of fx's own. It carries the last attempt
        /// and the last failure fx retried; the error reaches the host its
        /// usual way. Hosts that report a result show it; the TUI clears its
        /// status line.
        failed,
        // Terminal outcomes fx reports itself.
        terminal_provider_error,
        unsafe_assistant_output,
        unsafe_tool_start,
        content_filter,
    };

    kind: Kind,
    /// Set with `need_user`: the prompt the module asks fx to show.
    need: ?recovery.Status.Need = null,
    /// The module's wording, shared by every host. Empty for `recovered` and
    /// for terminal outcomes.
    text: recovery.Text = .{},
    /// A form of `text` that fits 46 columns; empty when `text` already does.
    short: recovery.Text = .{},
    /// Sends of the request so far, including the first.
    attempt: usize = 0,
    /// The kind of the last failure the recovery module handled for this
    /// request: why it waits, resends, or needs the user. `recovered` and
    /// `failed` keep it; the error that ends a failed request reaches the
    /// host its usual way. Null when no send failed. Reported as `cause`;
    /// not the same as `cause` below, the checkpoint's `types.ModelRecoveryCause`.
    failure: ?recovery.Failure.Kind = null,
    cause: ?types.ModelRecoveryCause = null,
    diagnostic: ?types.ModelFailureDiagnostic = null,

    /// Null for `clear`, which hosts receive as the clear event.
    pub fn fromRecovery(status: recovery.Status, attempt: usize) ?RouteRecoveryStatus {
        const kind: Kind = switch (status.kind) {
            .clear => return null,
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
        };
        return .{
            .kind = kind,
            .need = status.need,
            .text = status.text,
            .short = status.short,
            .attempt = attempt,
        };
    }

    /// A status the recovery module produced, as opposed to one fx composed.
    pub fn fromModule(self: RouteRecoveryStatus) bool {
        return switch (self.kind) {
            .waiting, .retrying, .need_user => true,
            .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => false,
        };
    }

    /// What `fx ask --json` reports as `recovery` and ACP as
    /// `sh.fx/modelResponseRecovery`. Every key is one word, so both
    /// spell them the same way, and `need` keeps the module's snake_case
    /// tags.
    pub const Report = struct {
        state: ReportedState,
        attempt: usize,
        /// The status's `failure`, by its tag name.
        cause: ?recovery.Failure.Kind = null,
        need: ?recovery.Status.Need = null,
        /// Omitted when the status has no wording: `recovered` and
        /// `failed` report only the attempt and the cause.
        message: ?[]const u8 = null,

        pub fn writeJson(self: Report, writer: *std.Io.Writer) !void {
            try writer.writeAll("{\"state\":");
            try std.json.Stringify.value(@tagName(self.state), .{}, writer);
            try writer.print(",\"attempt\":{d}", .{self.attempt});
            if (self.cause) |cause| {
                try writer.writeAll(",\"cause\":");
                try std.json.Stringify.value(@tagName(cause), .{}, writer);
            }
            if (self.need) |need| {
                try writer.writeAll(",\"need\":");
                try std.json.Stringify.value(@tagName(need), .{}, writer);
            }
            if (self.message) |message| {
                try writer.writeAll(",\"message\":");
                try std.json.Stringify.value(message, .{}, writer);
            }
            try writer.writeByte('}');
        }
    };

    /// This status as hosts report it. The message lives in `buf`. These
    /// hosts have no keys, so a resume question is reported without the keys
    /// the TUI's status names (`recovery.resumeQuestionText`).
    pub fn report(self: RouteRecoveryStatus, buf: []u8) Report {
        const need = if (self.kind == .need_user) self.need else null;
        const question = if (need) |asked| recovery.resumeQuestionText(asked) else null;
        const message = question orelse self.label(buf);
        return .{
            .state = self.reportedState(),
            .attempt = self.attempt,
            .cause = self.failure,
            .need = self.need,
            .message = if (message.len == 0) null else message,
        };
    }

    /// The `state` that `fx ask --json` and ACP report, written as its tag.
    pub const ReportedState = enum {
        waiting,
        retrying,
        need_user,
        recovered,
        /// fx's terminal outcomes.
        failed,
        /// A request an earlier fx process was running when it stopped, as
        /// its saved recovery checkpoint reports it. No live status maps
        /// here: ACP reports it on session load.
        interrupted,
    };

    fn reportedState(self: RouteRecoveryStatus) ReportedState {
        return switch (self.kind) {
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
            .recovered => .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .failed,
        };
    }

    /// Waiting and "needs you" rows warn; a resend shows the thinking row's
    /// live style, so a request back on the wire never reads as an alarm.
    pub fn tone(self: RouteRecoveryStatus) RouteRecoveryStatusTone {
        return switch (self.kind) {
            .retrying => .live,
            .waiting, .need_user => .warning,
            .recovered => .success,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .danger,
        };
    }

    /// The module's `text` when set; otherwise fx's own wording for a
    /// terminal outcome. The result lives in `buf`.
    pub fn label(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        if (self.text.len > 0) {
            const len = @min(self.text.len, buf.len);
            @memcpy(buf[0..len], self.text.bytes[0..len]);
            return buf[0..len];
        }
        return switch (self.kind) {
            .waiting, .retrying, .need_user, .recovered, .failed => "",
            .terminal_provider_error => self.terminalLabel(buf),
            .unsafe_assistant_output => self.fixedFailureLabel(
                buf,
                "Response interrupted",
                "partial output preserved",
            ),
            .unsafe_tool_start => self.fixedFailureLabel(
                buf,
                "Tool state needs review",
                "context preserved",
            ),
            .content_filter => self.fixedFailureLabel(buf, "blocked", "content filter"),
        };
    }

    fn fixedFailureLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        cause: []const u8,
        action: []const u8,
    ) []const u8 {
        if (self.diagnostic) |diagnostic| {
            var words: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s}",
                .{ cause, diagnostic.humanText(&words), action },
            ) catch "⚠ Model response failed";
        }
        return std.mem.print(buf, "⚠ {s} · {s}", .{ cause, action }) catch "⚠ Model response failed";
    }

    fn causeDisplayName(cause: types.ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "Network interrupted",
            .connectivity_lost => "Connection lost",
            .response_interrupted => "Response ended early",
            .provider_stream_timeout => "Gateway stream timed out",
            .provider_unavailable => "Provider unavailable",
            .rate_limited => "Rate limited",
            .authentication => "Authentication expired",
            .request_limit_reached => "Provider request limit reached",
            .compaction_prepared => "Saved compaction",
        };
    }

    fn terminalLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        const name = if (self.cause) |cause| causeDisplayName(cause) else "Provider unavailable";
        const plural: []const u8 = if (self.attempt == 1) "" else "s";
        if (self.diagnostic) |diagnostic| {
            var words: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · stopped after {d} attempt{s}",
                .{ name, diagnostic.humanText(&words), self.attempt, plural },
            ) catch "⚠ Model response recovery ended";
        }
        return std.mem.print(
            buf,
            "⚠ {s} · stopped after {d} attempt{s}",
            .{ name, self.attempt, plural },
        ) catch "⚠ Model response recovery ended";
    }
};

/// Tests build module status text with this. A string longer than
/// `recovery.Text` holds fails to compile.
pub fn testRecoveryText(comptime value: []const u8) recovery.Text {
    if (value.len > recovery.Text.capacity) {
        @compileError("recovery text is longer than recovery.Text.capacity: " ++ value);
    }
    var text: recovery.Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

test "route recovery status carries the module's status and labels with its text" {
    const module: recovery.Status = .{
        .kind = .need_user,
        .need = .content_filter,
        .text = testRecoveryText("Blocked by the content filter · press Esc and rephrase"),
        .short = testRecoveryText("Blocked by content filter · Esc, then rephrase"),
    };
    const status = RouteRecoveryStatus.fromRecovery(module, 3).?;
    try std.testing.expectEqual(RouteRecoveryStatus.Kind.need_user, status.kind);
    try std.testing.expectEqual(recovery.Status.Need.content_filter, status.need.?);
    try std.testing.expectEqual(@as(usize, 3), status.attempt);
    try std.testing.expect(status.fromModule());
    try std.testing.expectEqualStrings("Blocked by content filter · Esc, then rephrase", status.short.slice());

    // The label is copied into the caller's buffer, so it outlives the
    // by-value status it came from.
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    const label = status.label(&label_buf);
    try std.testing.expectEqualStrings("Blocked by the content filter · press Esc and rephrase", label);
    try std.testing.expectEqual(@intFromPtr(&label_buf), @intFromPtr(label.ptr));

    try std.testing.expect(RouteRecoveryStatus.fromRecovery(.{ .kind = .clear }, 3) == null);
}

test "route recovery terminal label names the cause, diagnostic, and attempts" {
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "⚠ Provider unavailable · HTTP 503 · no_available_providers: No providers are currently available · stopped after 4 attempts",
        (RouteRecoveryStatus{
            .kind = .terminal_provider_error,
            .attempt = 4,
            .cause = .provider_unavailable,
            .diagnostic = types.ModelFailureDiagnostic.init(
                "HTTP 503 · no_available_providers: No providers are currently available",
            ),
        }).label(&label_buf),
    );
    try std.testing.expectEqualStrings(
        "⚠ Response ended early · stream interrupted · stopped after 1 attempt",
        (RouteRecoveryStatus{
            .kind = .terminal_provider_error,
            .attempt = 1,
            .cause = .response_interrupted,
            .diagnostic = types.ModelFailureDiagnostic.init("StreamInterrupted"),
        }).label(&label_buf),
    );
    try std.testing.expectEqualStrings(
        "⚠ Tool state needs review · context preserved",
        (RouteRecoveryStatus{ .kind = .unsafe_tool_start }).label(&label_buf),
    );
}

test "recovery reports write the shape fx ask and ACP share" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;

    const cases = [_]struct { status: RouteRecoveryStatus, json: []const u8 }{
        .{
            .status = .{ .kind = .waiting, .text = testRecoveryText("Gateway error · next try in 2s · attempt 1 · 0s"), .attempt = 1 },
            .json = "{\"state\":\"waiting\",\"attempt\":1,\"message\":\"Gateway error · next try in 2s · attempt 1 · 0s\"}",
        },
        .{
            .status = .{ .kind = .need_user, .need = .content_filter, .text = testRecoveryText("Blocked by the content filter · press Esc and rephrase"), .attempt = 2 },
            .json = "{\"state\":\"need_user\",\"attempt\":2,\"need\":\"content_filter\",\"message\":\"Blocked by the content filter · press Esc and rephrase\"}",
        },
        // A resume question is reported without the TUI's keys.
        .{
            .status = .{ .kind = .need_user, .need = .crash_loop, .text = testRecoveryText("This request crashed fx twice · Enter to retry, Esc to cancel"), .attempt = 1 },
            .json = "{\"state\":\"need_user\",\"attempt\":1,\"need\":\"crash_loop\",\"message\":\"This request crashed fx twice\"}",
        },
        .{
            .status = .{ .kind = .need_user, .need = .stale, .text = testRecoveryText("Interrupted more than a day ago · Enter to resume, Esc to cancel"), .attempt = 1 },
            .json = "{\"state\":\"need_user\",\"attempt\":1,\"need\":\"stale\",\"message\":\"Interrupted more than a day ago\"}",
        },
        .{ .status = .{ .kind = .recovered, .attempt = 3 }, .json = "{\"state\":\"recovered\",\"attempt\":3}" },
        .{
            .status = .{ .kind = .recovered, .attempt = 3, .failure = .rate_limited },
            .json = "{\"state\":\"recovered\",\"attempt\":3,\"cause\":\"rate_limited\"}",
        },
        .{ .status = .{ .kind = .failed, .attempt = 2 }, .json = "{\"state\":\"failed\",\"attempt\":2}" },
        .{
            .status = .{ .kind = .unsafe_tool_start, .attempt = 1 },
            .json = "{\"state\":\"failed\",\"attempt\":1,\"message\":\"⚠ Tool state needs review · context preserved\"}",
        },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try case.status.report(&label_buf).writeJson(&out.writer);
        try std.testing.expectEqualStrings(case.json, out.written());
    }

    out.clearRetainingCapacity();
    try (RouteRecoveryStatus.Report{ .state = .interrupted, .attempt = 4, .message = "Interrupted turn" }).writeJson(&out.writer);
    try std.testing.expectEqualStrings("{\"state\":\"interrupted\",\"attempt\":4,\"message\":\"Interrupted turn\"}", out.written());
}
