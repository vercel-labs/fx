//! What the engine gives the host's automatic reviewer for one call
//! (`Socket.request_tool_permission`): the turn the call came from, the
//! user's hook answers, and where a review that waits shows it. The review
//! itself is the host's (`src/host/permissions/auto_classifier.zig`).

const std = @import("std");
const observation = @import("observation.zig");
const types = @import("shared").types;

pub const ReviewOrigin = enum {
    root,
    subagent,
};

/// What a user's PreToolUse hook asked of the permission check for one call.
pub const HookPermission = enum { none, allow, ask };

/// What a user's PermissionRequest hook answered in place of a person.
pub const PermissionRequestVerdict = union(enum) {
    allow,
    /// The reason fx gives the model.
    deny: []const u8,
    /// A hook that changed since it was trusted did not run, so it did not deny the request: fx stops the
    /// request. The reason fx gives the model.
    stopped: []const u8,
};

/// Asks the user's hooks about one permission prompt before a person sees it.
pub const PermissionRequestHook = struct {
    context: *anyopaque,
    /// Null means no hook answered; fx then asks the person. Memory comes from `arena`.
    run: *const fn (context: *anyopaque, arena: std.mem.Allocator, call: types.ToolCall, label: []const u8) ?PermissionRequestVerdict,
};

/// Borrowed view of the successful model turn. Every referenced slice must
/// remain valid until `Reviewer.review` returns.
pub const ReviewTurnContext = struct {
    observer: ?*observation.Observer = null,
    model: []const u8,
    pending_assistant: types.ChatMessage,
    target_call_id: []const u8,
    origin: ReviewOrigin,
    /// Host-owned current-turn I/O gate. False short-circuits only if
    /// deterministic admission reaches remote model review.
    review_attempt_available: bool = true,
    /// The PreToolUse hook's answer for this call; `none` when no hook answered.
    hook_permission: HookPermission = .none,
    /// The user's PermissionRequest hooks for this call, or null when none can run.
    permission_request_hook: ?PermissionRequestHook = null,
    /// Where the review shows that it waits to try again, or null when no
    /// one sees it.
    wait_status: ?WaitStatus = null,
    credential: types.CredentialLease = .{ .direct = .{} },
    /// Canonical root-user context for contextual security review. Assistant,
    /// tool, repository, attachment, and permission-feedback text never become
    /// authority.
    trusted_root_context: []const u8 = "",
    /// Borrowed current-turn messages used only to derive compact host
    /// provenance before provider review. Their content is never serialized.
    current_turn_untrusted_messages: []const types.ChatMessage = &.{},
};

/// Where a review that waits to try again shows it, such as the TUI's
/// status line. fx calls it on the thread that runs the review.
pub const WaitStatus = struct {
    context: *anyopaque,
    /// Shows `text` while the review waits for try `try_number`.
    show_fn: *const fn (context: *anyopaque, text: []const u8, try_number: usize) void,
    /// Removes the text when the review ends.
    clear_fn: *const fn (context: *anyopaque) void,
};
