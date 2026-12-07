//! The automatic reviewer's verdict on one action: its risk, its decision, its
//! rationale, and why a review was not available. The host's reviewer
//! (`src/host/permissions/auto_classifier.zig`) makes it; the engine reads it.

const std = @import("std");

pub const Risk = enum {
    low,
    medium,
    high,
    critical,
};

pub const Decision = enum {
    clear,
    caution,
};

/// Owns `rationale`; call `deinit` or transfer it to the allocator's lifetime.
pub const Result = struct {
    risk: Risk,
    decision: Decision,
    rationale: []const u8,

    pub fn deinit(self: *Result, alloc: std.mem.Allocator) void {
        alloc.free(self.rationale);
        self.* = undefined;
    }
};

pub const InvalidReason = enum {
    reviewer_unconfigured,
    override_context_missing,
    override_failed,
    transport_unconfigured,
    invalid_context,
    construction_timed_out,
    construction_failed,
    transport_call_failed,
    transport_transient,
    transport_permanent,
    transport_timed_out,
    turn_review_budget_exhausted,
    provider_context_missing,
    provider_failed,
    completion_text,
    completion_tool_call_count,
    completion_tool_name,
    completion_argument_integrity,
    arguments_json,
    arguments_shape,
    arguments_decision,
    /// The review cleared an action, but its reviewer did not read the whole
    /// of the user's stored answers to an earlier question (`StoredReads`).
    stored_answers_unread,

    pub fn is_malformed_completion(self: InvalidReason) bool {
        return switch (self) {
            .completion_text, .completion_tool_call_count, .completion_tool_name, .completion_argument_integrity, .arguments_json, .arguments_shape, .arguments_decision => true,
            else => false,
        };
    }
};
