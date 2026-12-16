const std = @import("std");
const observation = @import("../agent/runtime/observation.zig");
const diff_mod = @import("../output/diff.zig");
const permission_request = @import("permission_request.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// Transport-neutral permission prompt capability. Policy evaluation and
/// grant construction stay in tool admission; transports present the request,
/// return the selected response, and may retain grants in session-owned state.
pub const Prompter = struct {
    observer: ?*observation.Observer = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    /// A person answers this prompter, as in the terminal or an ACP client.
    /// False when no one may be watching, as in `fx ask`.
    person_answers: bool = false,
    /// The subagent's parent answers this prompter, and only through its own
    /// permission check: its approval runs the exact call through that check,
    /// which a fresh review or a person must pass, and a refusal is always
    /// final (`tests/tla/subagent/ParentApproval.tla`). Only a person or a
    /// fresh check may let an action whose safety review gave no decision
    /// run, so `person_answers` or this lets fx ask about it, and otherwise
    /// the review's hold stands
    /// (`tests/tla/auto_classifier/ReviewWait.tla` OnlyPersonOrParentAsked).
    parent_checks: bool = false,
    /// With `parent_checks`: a person answers the prompts at the root of the
    /// subagent tree, as in the terminal or an ACP client, so the parents'
    /// checks can ask one. False under `fx ask`, where no one may be watching.
    person_at_root: bool = false,
    context: *anyopaque,
    request_fn: *const fn (
        *anyopaque,
        Allocator,
        permission_request.PermissionRequest,
        types.ToolCall,
        ?*const diff_mod.FileReview,
        ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse,
    retain_grant_fn: ?*const fn (*anyopaque, []const u8, []const u8, u64) anyerror!void = null,

    pub fn request(
        self: Prompter,
        alloc: Allocator,
        request_value: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const diff_mod.FileReview,
        grant_offer: ?[]const types.PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const wait = if (self.observer) |observer| observer.beginWait(.{ .kind = .approval, .call_id = call.id, .external_id = if (request_value.id == 0) null else request_value.id, .prompt = request_value.label }) else null;
        const response = self.request_fn(
            self.context,
            alloc,
            request_value,
            call,
            review,
            grant_offer,
        ) catch |err| {
            if (wait) |value| value.end(if (err == error.Cancelled) .cancelled else .failed, &.{}, @errorName(err));
            return err;
        };
        if (wait) |value| value.end(if (self.cancel_flag != null and self.cancel_flag.?.load(.seq_cst)) .cancelled else if (response.decision.isDenied()) .denied else .accepted, if (response.feedback) |feedback| &.{feedback} else &.{}, null);
        return response;
    }

    /// Whether a person or a parent's own check answers this prompt: who may
    /// let an action whose safety review gave no decision run.
    pub fn reachesCheck(self: Prompter) bool {
        return self.person_answers or self.parent_checks;
    }

    /// Whether a person answers this prompt, at once or through the parents'
    /// checks. Only a person allows a change to fx's control files
    /// (`control_file_targets.zig`).
    pub fn reachesPerson(self: Prompter) bool {
        return self.person_answers or (self.parent_checks and self.person_at_root);
    }

    pub fn retainGrant(self: Prompter, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!bool {
        const retain = self.retain_grant_fn orelse return false;
        try retain(self.context, tool_name, target_path, shell_epoch);
        return true;
    }
};

test "approval observer pairs actual prompt attempts without changing their decisions" {
    const Fixture = struct {
        decision: types.ToolPermissionDecision = .once,
        failure: bool = false,
        fn request(raw: *anyopaque, alloc: Allocator, _: permission_request.PermissionRequest, _: types.ToolCall, _: ?*const diff_mod.FileReview, _: ?[]const types.PermissionGrant) !permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.failure) return error.Cancelled;
            return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
        }
    };
    var capture: @import("../agent/runtime/observation_testing.zig").Capture = .{ .expected_call = "approval-call" };
    var observer = capture.observer();
    var fixture: Fixture = .{};
    const prompter = Prompter{ .context = &fixture, .request_fn = Fixture.request, .observer = &observer };
    const call = types.ToolCall{ .id = "approval-call", .name = "shell", .arguments_json = "{}" };
    for ([_]types.ToolPermissionDecision{ .once, .deny }) |decision| {
        fixture.decision = decision;
        var response = try prompter.request(std.testing.allocator, .{ .id = 42, .label = "Allow?" }, call, null, null);
        defer response.deinit();
        try std.testing.expectEqual(decision, response.decision);
    }
    fixture.failure = true;
    try std.testing.expectError(error.Cancelled, prompter.request(std.testing.allocator, .{ .label = "Allow?" }, call, null, null));
    try std.testing.expectEqual(@as(usize, 3), capture.count(.wait_start));
    try std.testing.expectEqual(capture.count(.wait_start), capture.count(.wait_end));
    try std.testing.expect(!capture.invalid);
}
