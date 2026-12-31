const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const text_utils = @import("../../shared/text_utils.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permissions = @import("../../permissions/permissions.zig");
const types = @import("../../shared/types.zig");
const pathing = @import("../../workspace/pathing.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const json_depth = @import("../../shared/json_depth.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const read_result_presentation = @import("../../tooling/read_tool_result_presentation.zig");
const tooling_tool_admission = @import("../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};
const io_mod = @import("../../shared/io.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");

const Allocator = std.mem.Allocator;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolPermissionDecision = types.ToolPermissionDecision;
const TraceContext = debug_trace.TraceContext;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

const TerminalValidationDigest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const PermissionActionId = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const RetryIdentity = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const max_turn_review_holds: usize = 64;
const max_turn_unavailable_reviews: usize = 64;
const max_consecutive_malformed_argument_batches: usize = 3;
const max_identical_failure_entries: usize = 256;
pub const max_rejected_argument_bytes: usize = file_mutation_contract.max_preparation_bytes;
const max_rejected_placeholder_bytes: usize = 1024;
const max_rejected_placeholder_path_json_bytes: usize = 512;
const rejected_arguments_reason = "arguments exceeded size limit";

const CachedReviewHold = struct {
    exact_id: PermissionActionId,
    detail: union(enum) {
        caution: struct {
            risk: permission_auto_classifier.Risk,
            rationale: []u8,
        },
        /// Owned copy of `PermissionOutcome.review_explanation`, when present.
        evidence_incomplete: ?[]u8,
    },
};

pub const TurnReviewCache = struct {
    holds: std.ArrayList(CachedReviewHold) = .empty,
    /// Unavailable reviews this turn. An unavailable review is no security
    /// judgment, and a reviewer that was down can be back, so the same
    /// action may be reviewed again later in the turn. Each one spent I/O,
    /// so the turn stops reviewing after `max_turn_unavailable_reviews`
    /// (`tests/tla/auto_classifier/ReviewWait.tla` ReviewsAgain, TurnBounded).
    unavailable_reviews: usize = 0,

    pub fn deinit(self: *TurnReviewCache, alloc: Allocator) void {
        for (self.holds.items) |entry| switch (entry.detail) {
            .caution => |caution| alloc.free(caution.rationale),
            .evidence_incomplete => |explanation| if (explanation) |text| alloc.free(text),
        };
        self.holds.deinit(alloc);
        self.* = .{};
    }

    pub fn remember(
        self: *TurnReviewCache,
        alloc: Allocator,
        call: ToolCall,
        outcome: command_admission.PermissionOutcome,
    ) Allocator.Error!void {
        const denial_reason = outcome.denial_reason orelse return;
        switch (denial_reason) {
            .review_caution, .review_evidence_incomplete => {},
            .review_unavailable => {
                if (outcome.auto_review_failure == null) return;
                if (self.unavailable_reviews < max_turn_unavailable_reviews) self.unavailable_reviews += 1;
                return;
            },
            .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .policy_denied, .permission_required => return,
        }
        const exact_id = permissionActionId(call);
        for (self.holds.items) |entry| {
            if (std.mem.eql(u8, &entry.exact_id, &exact_id)) return;
        }
        if (self.holds.items.len == max_turn_review_holds) return;

        switch (denial_reason) {
            .review_caution => {
                const review = outcome.auto_review_result orelse return;
                if (review.decision != .caution) return;
                const rationale = try alloc.dupe(u8, review.rationale);
                errdefer alloc.free(rationale);
                try self.holds.append(alloc, .{
                    .exact_id = exact_id,
                    .detail = .{ .caution = .{
                        .risk = review.risk,
                        .rationale = rationale,
                    } },
                });
            },
            .review_evidence_incomplete => {
                const explanation = if (outcome.review_explanation) |text| try alloc.dupe(u8, text) else null;
                errdefer if (explanation) |text| alloc.free(text);
                try self.holds.append(alloc, .{
                    .exact_id = exact_id,
                    .detail = .{ .evidence_incomplete = explanation },
                });
            },
            .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .review_unavailable, .policy_denied, .permission_required => unreachable,
        }
    }

    /// Whether the turn may still send an action to the reviewer.
    pub fn reviewAttemptAvailable(self: *const TurnReviewCache) bool {
        return self.unavailable_reviews < max_turn_unavailable_reviews;
    }

    pub fn cached(
        self: *const TurnReviewCache,
        call: ToolCall,
    ) ?command_admission.PermissionOutcome {
        const exact_id = permissionActionId(call);
        for (self.holds.items) |entry| {
            if (!std.mem.eql(u8, &entry.exact_id, &exact_id)) continue;
            return switch (entry.detail) {
                .caution => |caution| .{
                    .decision = .deny,
                    .denial_reason = .review_caution,
                    .auto_review_result = .{
                        .risk = caution.risk,
                        .decision = .caution,
                        .rationale = caution.rationale,
                    },
                },
                .evidence_incomplete => |explanation| .{
                    .decision = .deny,
                    .denial_reason = .review_evidence_incomplete,
                    .review_explanation = explanation,
                },
            };
        }
        return null;
    }
};

/// Shows on the host's status line that a safety review waits to try again
/// (`permission_auto_classifier.WaitStatus`), where a model request's
/// recovery shows its own waits. The review runs on the turn's thread.
pub const ReviewWaitLine = struct {
    deps: *const AgentRuntimeDeps,

    pub fn status(self: *ReviewWaitLine) permission_auto_classifier.WaitStatus {
        return .{ .context = self, .show_fn = show, .clear_fn = clear };
    }

    /// Shows the module's status as a model request's is shown: a wait as a
    /// warning with its countdown, and the resend as a live line whose
    /// bullet blinks (`types.RouteRecoveryStatus.fromRecovery`).
    fn show(raw: *anyopaque, planned: permission_auto_classifier.ReviewStatus, attempt: usize) void {
        const self: *ReviewWaitLine = @ptrCast(@alignCast(raw));
        var line = types.RouteRecoveryStatus.fromRecovery(planned, attempt) orelse return clear(raw);
        line.safety_review = true;
        self.deps.push_route_recovery_status(self.deps.ctx, line) catch |err|
            debug_trace.logf("permission", "event=auto_review_wait_status_dropped attempt={d} err={t}", .{ attempt, err });
    }

    fn clear(raw: *anyopaque) void {
        const self: *ReviewWaitLine = @ptrCast(@alignCast(raw));
        self.deps.push_event(self.deps.ctx, .clear_route_recovery_status) catch |err|
            debug_trace.logf("permission", "event=auto_review_wait_status_clear_dropped err={t}", .{err});
    }
};

fn permissionActionId(call: ToolCall) PermissionActionId {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.permission-action.v1\x00");
    hash.update(call.name);
    hash.update("\x00");
    hash.update(call.arguments_json);
    return hash.finalResult();
}

/// A call's identity for retry accounting only: its tool and its arguments
/// as parsed JSON, each object's keys sorted, so the same call with its
/// fields in another order or other spacing has one identity
/// (`tests/tla/shell_command/FailureStreak.tla` Identity "parsed").
/// Arguments that do not parse, or nest deeper than JSON output may, count
/// by their exact bytes. Permissions and history keep the call as sent.
noinline fn retryIdentity(alloc: Allocator, domain: []const u8, call: ToolCall) Allocator.Error!RetryIdentity {
    var buffer: [256]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buffer);
    if (try hashParsedCall(alloc, &hashing.writer, domain, call)) return hashing.hasher.finalResult();
    var raw = std.crypto.hash.sha2.Sha256.init(.{});
    raw.update(domain);
    raw.update("raw\x00");
    raw.update(call.name);
    raw.update("\x00");
    raw.update(call.arguments_json);
    return raw.finalResult();
}

noinline fn parseShallowJson(alloc: Allocator, text: []const u8) Allocator.Error!?std.json.Parsed(std.json.Value) {
    if (json_depth.exceedsDepth(text, json_depth.stringify_max_depth)) return null;
    return std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// Writes `call` to `out` with its arguments' keys sorted, and returns false
/// when its arguments are not JSON fx parses, so the caller counts them by
/// their bytes instead.
fn hashParsedCall(alloc: Allocator, out: *std.Io.Writer, domain: []const u8, call: ToolCall) Allocator.Error!bool {
    var parsed = (try parseShallowJson(alloc, call.arguments_json)) orelse return false;
    defer parsed.deinit();
    writeParsedCall(parsed.arena.allocator(), out, domain, call.name, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A hashing writer never fails to write; if it did, the bytes count.
        error.WriteFailed => return false,
    };
    return true;
}

fn writeParsedCall(
    arena: Allocator,
    out: *std.Io.Writer,
    domain: []const u8,
    name: []const u8,
    arguments: std.json.Value,
) (Allocator.Error || std.Io.Writer.Error)!void {
    try out.writeAll(domain);
    try out.writeAll("json\x00");
    try out.writeAll(name);
    try out.writeAll("\x00");
    try text_utils.writeSortedJson(arena, out, arguments);
    try out.flush();
}

const TerminalValidationDigestDecision = struct {
    append_current: bool,
    repeated: bool,
};

fn containsTerminalValidationDigest(
    digests: []const TerminalValidationDigest,
    wanted: TerminalValidationDigest,
) bool {
    for (digests) |digest| {
        if (std.mem.eql(u8, digest[0..], wanted[0..])) return true;
    }
    return false;
}

fn terminalValidationDigestDecision(
    previous: []const TerminalValidationDigest,
    current: []const TerminalValidationDigest,
    digest: TerminalValidationDigest,
) TerminalValidationDigestDecision {
    return .{
        .append_current = !containsTerminalValidationDigest(current, digest),
        .repeated = containsTerminalValidationDigest(previous, digest),
    };
}

pub const TerminalValidationRetryState = struct {
    previous: std.ArrayList(TerminalValidationDigest) = .empty,
    current: std.ArrayList(TerminalValidationDigest) = .empty,
    stop_after_batch: bool = false,

    pub fn deinit(self: *TerminalValidationRetryState, alloc: Allocator) void {
        self.previous.deinit(alloc);
        self.current.deinit(alloc);
        self.* = .{};
    }

    pub fn beginBatch(self: *TerminalValidationRetryState) void {
        self.current.clearRetainingCapacity();
        self.stop_after_batch = false;
    }

    pub fn observe(
        self: *TerminalValidationRetryState,
        alloc: Allocator,
        call: ToolCall,
        model_output: []const u8,
    ) Allocator.Error!void {
        if (!std.mem.eql(u8, call.name, "shell")) return;
        if (try tool_result_errors.inspectTerminalActionFieldCorrection(
            model_output,
        ) == null) return;

        var digest: TerminalValidationDigest = undefined;
        std.crypto.hash.sha2.Sha256.hash(model_output, &digest, .{});
        const decision = terminalValidationDigestDecision(
            self.previous.items,
            self.current.items,
            digest,
        );
        if (decision.append_current) try self.current.append(alloc, digest);
        self.stop_after_batch = self.stop_after_batch or decision.repeated;
    }

    /// Ends the step and returns whether the turn should end. The step's
    /// errors become the ones the next step is checked against, also when
    /// steering goes on past the limit.
    fn finishBatch(self: *TerminalValidationRetryState) bool {
        std.mem.swap(std.ArrayList(TerminalValidationDigest), &self.previous, &self.current);
        self.current.clearRetainingCapacity();
        return self.stop_after_batch;
    }
};

/// Model steps in a row in which the same shell call fails, with no file
/// changed in between, before the turn ends. From the second identical
/// failure on, the model is told not to retry unchanged
/// (`appendToolResultContent` in tool_batch.zig), so the third means it
/// ignored that.
const max_unchanged_shell_failure_steps: u32 = 3;

/// Ends a turn when the same shell call keeps failing while nothing changes.
/// A shell call is the same when its `retryIdentity` is: the same arguments,
/// in any field order. A step that changes a
/// file starts every streak over, because rerunning a command after an edit
/// is a new attempt, not a repeat
/// (`tests/tla/shell_command/FailureStreak.tla` EditedRetryContinues,
/// BlindLoopBounded).
pub const ShellExecutionFailureRetryState = struct {
    const Streak = struct {
        digest: TerminalValidationDigest,
        steps: u32,
    };

    /// The previous step's failed shell calls, with their streaks.
    previous: std.ArrayList(Streak) = .empty,
    /// This step's failed shell calls; `steps` is set by `finishBatch`.
    current: std.ArrayList(Streak) = .empty,

    pub fn deinit(self: *ShellExecutionFailureRetryState, alloc: Allocator) void {
        self.previous.deinit(alloc);
        self.current.deinit(alloc);
        self.* = .{};
    }

    pub fn beginBatch(self: *ShellExecutionFailureRetryState) void {
        self.current.clearRetainingCapacity();
    }

    pub fn observe(
        self: *ShellExecutionFailureRetryState,
        alloc: Allocator,
        call: ToolCall,
        execution: ToolExecutionResult,
    ) Allocator.Error!void {
        if (!std.mem.eql(u8, call.name, "shell") or execution.status != .failure) {
            return;
        }
        const digest = try retryIdentity(alloc, "fx.shell-execution-failure.v2\x00", call);
        if (findStreak(self.current.items, digest) != null) return;
        try self.current.append(alloc, .{ .digest = digest, .steps = 0 });
    }

    /// Ends the step and returns whether the turn should end. `files_changed`
    /// is whether the step wrote or edited a file successfully.
    fn finishBatch(self: *ShellExecutionFailureRetryState, files_changed: bool) bool {
        var stop = false;
        for (self.current.items) |*streak| {
            const before: u32 = if (files_changed)
                0
            else if (findStreak(self.previous.items, streak.digest)) |previous|
                previous.steps
            else
                0;
            streak.steps = before +| 1;
            stop = stop or streak.steps >= max_unchanged_shell_failure_steps;
        }
        std.mem.swap(std.ArrayList(Streak), &self.previous, &self.current);
        self.current.clearRetainingCapacity();
        return stop;
    }

    fn findStreak(streaks: []const Streak, digest: TerminalValidationDigest) ?Streak {
        for (streaks) |streak| {
            if (std.mem.eql(u8, &streak.digest, &digest)) return streak;
        }
        return null;
    }
};

/// Turn-scoped tracker that detects the same tool call (its `retryIdentity`)
/// failing repeatedly. The batch-scoped retry states above cannot see
/// degenerate loops that alternate single-call steps (a read between two
/// identical failing edits never produces an all-failed batch), so repeat
/// detection for content failures lives at turn scope.
pub const IdenticalFailureEscalationState = struct {
    const FailureCount = struct {
        digest: [32]u8,
        error_digest: [32]u8,
        count: u32,
    };

    counts: std.ArrayList(FailureCount) = .empty,

    pub fn deinit(self: *IdenticalFailureEscalationState, alloc: Allocator) void {
        self.counts.deinit(alloc);
        self.* = .{};
    }

    /// Records a call outcome and returns how many consecutive times this call
    /// has failed this turn with the same normalized error output. A success
    /// (`!failed`) removes any tracked entry and returns 0; a different error
    /// resets the count to 1. Provider-supplied results return 0 untouched.
    pub noinline fn observe(
        self: *IdenticalFailureEscalationState,
        alloc: Allocator,
        call: ToolCall,
        failed: bool,
        error_output: []const u8,
    ) Allocator.Error!u32 {
        if (call.provider_result != null) return 0;
        if (!failed and self.counts.items.len == 0) return 0;
        const digest = try retryIdentity(alloc, "fx.identical-failure.v2\x00", call);
        const match_index: ?usize = for (self.counts.items, 0..) |item, index| {
            if (std.mem.eql(u8, &item.digest, &digest)) break index;
        } else null;
        if (!failed) {
            if (match_index) |index| self.removeAt(index);
            return 0;
        }
        const error_digest = try failureErrorDigest(alloc, call.name, error_output);
        if (match_index) |index| {
            const item = &self.counts.items[index];
            if (std.mem.eql(u8, &item.error_digest, &error_digest)) {
                item.count +|= 1;
            } else {
                item.error_digest = error_digest;
                item.count = 1;
            }
            return item.count;
        }
        if (self.counts.items.len == max_identical_failure_entries) {
            self.removeAt(0);
        } else {
            try self.counts.ensureUnusedCapacity(alloc, 1);
        }
        self.counts.appendAssumeCapacity(.{ .digest = digest, .error_digest = error_digest, .count = 1 });
        return 1;
    }

    noinline fn removeAt(self: *IdenticalFailureEscalationState, index: usize) void {
        _ = self.counts.orderedRemove(index);
    }
};

const shell_semantic_error_fields = [_][]const u8{
    "error",          "exit_code", "output_delta", "output_incomplete",
    "retry_guidance", "signal",    "state",        "termination_indeterminate",
};

noinline fn failureErrorDigest(alloc: Allocator, tool_name: []const u8, error_output: []const u8) Allocator.Error![32]u8 {
    if (comptime !build_options.libfx) {
        if (std.mem.eql(u8, tool_name, "shell")) {
            var buffer: [256]u8 = undefined;
            var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buffer);
            if (try hashShellErrorJsonAllowlist(alloc, &hashing.writer, error_output)) {
                return hashing.hasher.finalResult();
            }
        }
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(error_output, &digest, .{});
    return digest;
}

/// Hashes only stable semantic fields of a `shell` JSON error object (omitting
/// volatile fields such as `duration_ms`, `session_id`, and handles).
noinline fn hashShellErrorJsonAllowlist(alloc: Allocator, out: *std.Io.Writer, error_output: []const u8) Allocator.Error!bool {
    if (std.mem.startsWith(u8, error_output, "state=")) return text_utils.shell_result.writeAllowlistDigest(out, error_output) catch false;
    const trimmed = std.mem.trimStart(u8, error_output, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return false;
    var parsed = (try parseShallowJson(alloc, trimmed)) orelse return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    return writeShellErrorAllowlist(parsed.arena.allocator(), out, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A hashing writer never fails to write; fall back to raw bytes if it did.
        error.WriteFailed => return false,
    };
}

fn writeShellErrorAllowlist(
    arena: Allocator,
    out: *std.Io.Writer,
    object: std.json.ObjectMap,
) (Allocator.Error || std.Io.Writer.Error)!bool {
    try out.writeAll("fx.identical-failure-shell.v1\x00");
    var matched = false;
    for (shell_semantic_error_fields) |field| {
        const value = object.get(field) orelse continue;
        if (value == .null) continue;
        matched = true;
        try out.writeAll(field);
        try out.writeByte('=');
        try text_utils.writeSortedJson(arena, out, value);
        try out.writeByte(0);
    }
    if (!matched) return false;
    try out.flush();
    return true;
}

/// Appends escalation guidance to a repeated identical failure's
/// model-visible output. Guidance only: the tool already ran, and the model
/// keeps authority for retrying with changed arguments.
pub fn appendIdenticalFailureEscalation(
    alloc: Allocator,
    model_output: []const u8,
    failure_count: u32,
) Allocator.Error![]const u8 {
    return fmt_rt.allocPrint(
        alloc,
        "{s}\n\nThis exact call has already failed {d} times this turn with the same arguments. Do not retry it unchanged.",
        .{ model_output, failure_count },
    );
}

pub const MalformedArgumentsRetryState = struct {
    consecutive_malformed_batches: usize = 0,
    current_call_count: usize = 0,
    current_malformed_count: usize = 0,

    pub fn beginBatch(self: *MalformedArgumentsRetryState) void {
        self.current_call_count = 0;
        self.current_malformed_count = 0;
    }

    pub fn observe(self: *MalformedArgumentsRetryState, call: ToolCall) void {
        self.current_call_count += 1;
        if (call.argument_integrity == .valid) return;
        self.current_malformed_count += 1;
    }

    fn finishBatch(self: *MalformedArgumentsRetryState) bool {
        const all_malformed = self.current_call_count > 0 and
            self.current_call_count == self.current_malformed_count;
        if (!all_malformed) {
            self.consecutive_malformed_batches = 0;
            return false;
        }
        if (self.consecutive_malformed_batches < max_consecutive_malformed_argument_batches) {
            self.consecutive_malformed_batches += 1;
        }
        return self.consecutive_malformed_batches == max_consecutive_malformed_argument_batches;
    }
};

/// A retry limit that ends the turn at a step's end.
pub const RetryLimit = enum { malformed_arguments, terminal_validation, shell_execution_failure };

/// Ends the step in every retry tracker, also when one of them reached its
/// limit or steering takes the turn on, so each streak counts every step and
/// none outlives a step that broke it
/// (`tests/tla/shell_command/FailureStreak.tla` EditedRetryContinues).
/// Returns the first limit the step reached, in the order the turn reports
/// them. `files_changed` is whether the step wrote or edited a file.
pub fn finishRetryBatches(
    malformed_arguments: *MalformedArgumentsRetryState,
    terminal_validation: *TerminalValidationRetryState,
    shell_execution_failure: *ShellExecutionFailureRetryState,
    files_changed: bool,
) ?RetryLimit {
    const malformed_limit = malformed_arguments.finishBatch();
    const terminal_limit = terminal_validation.finishBatch();
    const shell_limit = shell_execution_failure.finishBatch(files_changed);
    if (malformed_limit) return .malformed_arguments;
    if (terminal_limit) return .terminal_validation;
    if (shell_limit) return .shell_execution_failure;
    return null;
}

test "non-object arguments use the existing bounded invalid-argument retry budget" {
    var state = MalformedArgumentsRetryState{};
    const call: ToolCall = .{ .id = "bad", .name = "read_file", .arguments_json = "{}", .argument_integrity = .non_object_json };
    for (0..3) |index| {
        state.beginBatch();
        state.observe(call);
        try std.testing.expectEqual(index == 2, state.finishBatch());
    }
    state.beginBatch();
    state.observe(.{ .id = "good", .name = "read_file", .arguments_json = "{}" });
    try std.testing.expect(!state.finishBatch());
}

test "malformed arguments retry state stops consecutive all-malformed batches" {
    const malformed_read: ToolCall = .{
        .id = "read-1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    const malformed_fetch: ToolCall = .{
        .id = "fetch-1",
        .name = "web_fetch",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    const valid_read: ToolCall = .{
        .id = "read-valid",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };

    var state: MalformedArgumentsRetryState = .{};
    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    try std.testing.expect(state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    state.observe(valid_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(state.finishBatch());
}

test "terminal validation retry state retains independent batch corrections" {
    const alloc = std.testing.allocator;
    const correction_s = "{\"error\":{\"code\":\"invalid_action_fields\",\"action\":\"start\",\"invalid_fields\":[\"session_id\"],\"missing_fields\":[],\"allowed_fields\":[\"action\",\"command\"],\"conflicts\":[]}}";
    const correction_t = "{\"error\":{\"code\":\"invalid_action_fields\",\"action\":\"read\",\"invalid_fields\":[\"command\"],\"missing_fields\":[],\"allowed_fields\":[\"action\",\"session_id\",\"cursor_segment\"],\"conflicts\":[]}}";
    const call: ToolCall = .{
        .id = "terminal-call",
        .name = "shell",
        .arguments_json = "{}",
    };

    var state: TerminalValidationRetryState = .{};
    defer state.deinit(alloc);
    state.beginBatch();
    try state.observe(alloc, call, correction_s);
    try state.observe(alloc, call, correction_t);
    try state.observe(alloc, call, correction_s);
    try std.testing.expectEqual(@as(usize, 2), state.current.items.len);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    try state.observe(alloc, call, correction_t);
    try state.observe(alloc, call, "ordinary valid result");
    try state.observe(alloc, call, correction_s);
    try std.testing.expectEqual(@as(usize, 2), state.current.items.len);
    try std.testing.expect(state.finishBatch());
}

test "shell request corrections stop after the complete repeated batch" {
    const alloc = std.testing.allocator;
    const shell = @import("../../../tools/shell/shell.zig");
    var state: TerminalValidationRetryState = .{};
    defer state.deinit(alloc);
    const inputs = [_][]const u8{
        "{\"command\":\"true\",\"yield_time_ms\":\"1000\"}",
        "{\"yield_time_ms\":\"1000\",\"command\":\"true\"}",
    };
    for (inputs, 0..) |args, index| {
        const call: ToolCall = .{ .id = "invalid", .name = "shell", .arguments_json = args };
        state.beginBatch();
        const decoded = try shell.decode(.{ .allocator = alloc }, args);
        switch (decoded) {
            .failure => |failure| {
                defer alloc.free(failure);
                try state.observe(alloc, call, failure);
            },
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
        }
        try state.observe(alloc, call, "ordinary successful neighboring result");
        try std.testing.expectEqual(index == 1, state.finishBatch());
    }
}

test "a shell validation streak that steering goes on past ends with the step that broke it" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "invalid", .name = "shell", .arguments_json = "{}" };
    const e1 = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"E1\"]}}";
    const e2 = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"E2\"]}}";
    const e3 = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"E3\"]}}";
    // The second step repeats E1, which reaches the limit, and steering goes
    // on. It breaks E2's streak and starts E3's, so only E3 in the third
    // step makes two steps in a row.
    const Case = struct { third_step: []const u8, limit: ?RetryLimit };
    const cases = [_]Case{
        .{ .third_step = e2, .limit = null },
        .{ .third_step = e3, .limit = .terminal_validation },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.third_step});
        var malformed_arguments: MalformedArgumentsRetryState = .{};
        var terminal_validation: TerminalValidationRetryState = .{};
        defer terminal_validation.deinit(alloc);
        var shell_execution_failure: ShellExecutionFailureRetryState = .{};
        defer shell_execution_failure.deinit(alloc);
        const steps = [_][]const []const u8{ &.{ e1, e2 }, &.{ e1, e3 }, &.{case.third_step} };
        const limits = [_]?RetryLimit{ null, .terminal_validation, case.limit };
        for (steps, limits) |outputs, limit| {
            malformed_arguments.beginBatch();
            terminal_validation.beginBatch();
            shell_execution_failure.beginBatch();
            for (outputs) |output| {
                malformed_arguments.observe(call);
                try terminal_validation.observe(alloc, call, output);
            }
            try std.testing.expectEqual(limit, finishRetryBatches(
                &malformed_arguments,
                &terminal_validation,
                &shell_execution_failure,
                false,
            ));
        }
    }
}

test "shell execution failures end the turn on the third unchanged step" {
    const alloc = std.testing.allocator;
    const first: ToolCall = .{
        .id = "first",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"first\"}",
    };
    const second: ToolCall = .{
        .id = "second",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"second\"}",
    };
    const failed = ToolExecutionResult{
        .status = .failure,
        .model_output = "exit 1",
    };
    const succeeded = ToolExecutionResult{ .model_output = "ok" };
    var state: ShellExecutionFailureRetryState = .{};
    defer state.deinit(alloc);

    // The same call failing in three unchanged steps ends the turn.
    for ([_]bool{ false, false, true }) |stops| {
        state.beginBatch();
        try state.observe(alloc, first, failed);
        try state.observe(alloc, first, failed);
        try std.testing.expectEqual(stops, state.finishBatch(false));
    }

    // A file change in a step starts the streak over: the failure in that
    // step counts as the first.
    state.deinit(alloc);
    const steps = [_]struct { files_changed: bool, stops: bool }{
        .{ .files_changed = false, .stops = false },
        .{ .files_changed = true, .stops = false },
        .{ .files_changed = false, .stops = false },
        .{ .files_changed = false, .stops = true },
        .{ .files_changed = true, .stops = false },
    };
    for (steps) |step| {
        state.beginBatch();
        try state.observe(alloc, first, failed);
        try std.testing.expectEqual(step.stops, state.finishBatch(step.files_changed));
    }

    // Streaks are per call: a call that passes or doesn't run starts over.
    state.deinit(alloc);
    for ([_]bool{ true, false, true, true }) |second_fails| {
        state.beginBatch();
        try state.observe(alloc, first, failed);
        try state.observe(alloc, second, if (second_fails) failed else succeeded);
        _ = state.finishBatch(false);
    }
    try std.testing.expectEqual(@as(usize, 2), state.previous.items.len);
    try std.testing.expectEqual(@as(u32, 4), state.previous.items[0].steps);
    try std.testing.expectEqual(@as(u32, 2), state.previous.items[1].steps);
}

test "identical failure escalation counts exact repeats within one turn" {
    const alloc = std.testing.allocator;
    const edit_call: ToolCall = .{
        .id = "edit-1",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\",\"old_string\":\"  trajectory?: Trajectory;\\n}\",\"new_string\":\"}\"}",
    };
    // A new call id with identical arguments is the same action.
    const edit_retry: ToolCall = .{
        .id = "edit-2",
        .name = "edit_file",
        .arguments_json = edit_call.arguments_json,
    };
    const changed_args: ToolCall = .{
        .id = "edit-3",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\",\"old_string\":\"laps\",\"new_string\":\"laps_target\"}",
    };
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);

    const err_a = "edit_file failed: old_string not found in file";
    // The first failure never escalates.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, edit_call, true, err_a));
    // The second and third identical failures escalate with a running count.
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, edit_retry, true, err_a));
    try std.testing.expectEqual(@as(u32, 3), try state.observe(alloc, edit_call, true, err_a));
    // Changed arguments are an independent action.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, changed_args, true, err_a));
    // A success clears the existing entry for that call without affecting other calls.
    try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, edit_call, false, ""));
    try std.testing.expectEqual(@as(usize, 1), state.counts.items.len);
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, edit_call, true, err_a));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, changed_args, true, err_a));
    // Provider-supplied results are not fx-executed and never count.
    const provider_call: ToolCall = .{
        .id = "edit-4",
        .name = "edit_file",
        .arguments_json = edit_call.arguments_json,
        .provider_result = err_a,
    };
    try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, provider_call, true, err_a));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, edit_call, true, err_a));

    // A fresh state (the next turn) starts from zero: no cross-turn leak.
    var next_turn: IdenticalFailureEscalationState = .{};
    defer next_turn.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1), try next_turn.observe(alloc, edit_call, true, err_a));
}

test "a shell call with its fields in another order keeps the same failure streak" {
    const alloc = std.testing.allocator;
    const spellings = [_][]const u8{
        "{\"action\":\"run\",\"command\":\"exit 7\"}",
        "{\"command\":\"exit 7\",\"action\":\"run\"}",
        "{ \"action\" : \"run\", \"command\" : \"exit 7\" }",
    };
    const failed = ToolExecutionResult{ .status = .failure, .model_output = "exit 7" };
    var state: ShellExecutionFailureRetryState = .{};
    defer state.deinit(alloc);
    for (spellings, [_]bool{ false, false, true }) |arguments, stops| {
        state.beginBatch();
        try state.observe(alloc, .{ .id = "c", .name = "shell", .arguments_json = arguments }, failed);
        try std.testing.expectEqual(stops, state.finishBatch(false));
    }
}

test "the identical failure count reads arguments as parsed JSON" {
    const alloc = std.testing.allocator;
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);
    const call = struct {
        fn of(name: []const u8, arguments: []const u8) ToolCall {
            return .{ .id = "c", .name = name, .arguments_json = arguments };
        }
    }.of;
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", "{\"path\":\"x\",\"range\":{\"a\":1,\"b\":[1,2]}}"), true, "boom"));
    // Keys sorted at every level, spacing and escapes read, are the same call.
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, call("read_file", "{\"range\":{\"b\":[1,2],\"a\":1}, \"path\":\"\\u0078\"}"), true, "boom"));
    // An array's order, a value, and the tool name still tell calls apart.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", "{\"path\":\"x\",\"range\":{\"a\":1,\"b\":[2,1]}}"), true, "boom"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", "{\"path\":\"y\",\"range\":{\"a\":1,\"b\":[1,2]}}"), true, "boom"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("grep_files", "{\"path\":\"x\",\"range\":{\"a\":1,\"b\":[1,2]}}"), true, "boom"));
    // Arguments that are not JSON count by their bytes.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", "{\"path\":"), true, "boom"));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, call("read_file", "{\"path\":"), true, "boom"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", "{ \"path\":"), true, "boom"));
    // So do arguments nested past the JSON output depth.
    const deep = "{\"a\":" ++ text_utils.repeat("[", json_depth.stringify_max_depth) ++ text_utils.repeat("]", json_depth.stringify_max_depth) ++ "}";
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call("read_file", deep), true, "boom"));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, call("read_file", deep), true, "boom"));
}

test "identical failure escalation: different error resets, success clears, saturates, and empty success allocates nothing" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "c", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);

    // Fast-return on empty tracker never allocates or parses arguments.
    try std.testing.expectEqual(@as(u32, 0), try state.observe(std.testing.failing_allocator, call, false, ""));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call, true, "err-1"));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, call, true, "err-1"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call, true, "err-2"));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, call, true, "err-2"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call, true, "err-1"));
    state.counts.items[0].count = std.math.maxInt(u32);
    try std.testing.expectEqual(std.math.maxInt(u32), try state.observe(alloc, call, true, "err-1"));
    try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, call, false, ""));
    try std.testing.expectEqual(@as(usize, 0), state.counts.items.len);
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, call, true, "err-1"));
}

test "identical failure escalation: shell JSON allowlist ignores volatile fields and respects semantic changes" {
    const alloc = std.testing.allocator;
    const sh: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}" };
    const rf: ToolCall = .{ .id = "r", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);

    const a = "{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":5,\"session_id\":\"s1\",\"full_output_handle\":\"a.bin\",\"pid\":10,\"timestamp\":\"2026-01-01T00:00:00Z\",\"output_delta\":\"boom\\n\"}";
    const b = "{\"output_delta\":\"boom\\n\",\"duration_ms\":987,\"running_ms\":987,\"quiet_ms\":500,\"session_id\":\"s2\",\"full_output_handle\":\"b.bin\",\"pid\":99,\"exit_code\":1,\"state\":\"completed\",\"signal\":null}";
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, a));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, sh, true, b));
    // Every semantic field change resets the streak to 1.
    const variants = [_][]const u8{
        "{\"state\":\"completed\",\"exit_code\":2,\"duration_ms\":5,\"output_delta\":\"boom\\n\"}",
        "{\"state\":\"completed\",\"exit_code\":2,\"duration_ms\":5,\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"duration_ms\":5,\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"signal\":15,\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"signal\":15,\"error\":\"TimeoutExpired\",\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"signal\":15,\"error\":\"TimeoutExpired\",\"output_incomplete\":true,\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"signal\":15,\"error\":\"TimeoutExpired\",\"output_incomplete\":true,\"termination_indeterminate\":true,\"output_delta\":\"other\\n\"}",
        "{\"state\":\"stopped\",\"exit_code\":2,\"signal\":15,\"error\":\"TimeoutExpired\",\"output_incomplete\":true,\"termination_indeterminate\":true,\"retry_guidance\":\"fix\",\"output_delta\":\"other\\n\"}",
    };
    for (variants) |variant| {
        try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, variant));
    }
    // Non-shell tools always hash raw bytes.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, rf, true, a));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, rf, true, b));
    // Volatile-only JSON and malformed JSON fall back to raw bytes.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, "{\"duration_ms\":1}"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, "{\"duration_ms\":2}"));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, "{\"state\":\"completed\""));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, sh, true, "{\"state\":\"completed\""));
}

test "identical failure escalation: FIFO cap evicts oldest entry at 256" {
    const alloc = std.testing.allocator;
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);
    var arg_buf: [32]u8 = undefined;
    for (0..max_identical_failure_entries) |i| {
        const args = try std.mem.print(&arg_buf, "{{\"k\":{d}}}", .{i});
        try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = args }, true, "err"));
    }
    try std.testing.expectEqual(max_identical_failure_entries, state.counts.items.len);
    // Entry 0 is still present before the 257th distinct call.
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":0}" }, true, "err"));
    // Inserting entry 256 evicts oldest entry 0.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":256}" }, true, "err"));
    try std.testing.expectEqual(max_identical_failure_entries, state.counts.items.len);
    // Re-observing entry 0 returns 1 (was evicted) and evicts entry 1; entry 2 stays.
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":0}" }, true, "err"));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":2}" }, true, "err"));
    // Success removes entry 2, freeing a slot so entry 257 does not evict entry 3.
    try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":2}" }, false, ""));
    try std.testing.expectEqual(max_identical_failure_entries - 1, state.counts.items.len);
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":257}" }, true, "err"));
    try std.testing.expectEqual(max_identical_failure_entries, state.counts.items.len);
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, .{ .id = "c", .name = "read_file", .arguments_json = "{\"k\":3}" }, true, "err"));
}

test "identical failure escalation: observe frees allocations on allocation failure" {
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            var state: IdenticalFailureEscalationState = .{};
            defer state.deinit(alloc);
            const sh: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}" };
            _ = try state.observe(alloc, sh, true, "{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":5,\"output_delta\":\"err\"}");
            _ = try state.observe(alloc, sh, false, "");
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

const identical_failure_escalation_observe_buffer_bytes: usize = 1024;

test "identical_failure_escalation_observe: observe stays bounded and ignores volatile shell JSON fields on fuzzed input" {
    try std.testing.fuzz({}, fuzzIdenticalFailureEscalationObserve, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x00\x00\x00\x01\x01\x00\x00\x00\x02",
            "\x03\x00\x00\x00{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":1,\"output_delta\":\"x\"}",
        }) ++ @import("fuzz_corpus").identical_failure_escalation_observe.*),
    });
}

test "every saved input of the identical_failure_escalation_observe fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").identical_failure_escalation_observe,
        identical_failure_escalation_observe_buffer_bytes,
    );
}

fn fuzzIdenticalFailureEscalationObserve(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buf: [identical_failure_escalation_observe_buffer_bytes]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];

    const RefEntry = struct { key: u16, err: u8, count: u32 };
    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);
    var ref: std.ArrayList(RefEntry) = .empty;
    defer ref.deinit(alloc);

    const errors = [_][]const u8{
        "err-a",
        "err-b",
        "{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":1,\"output_delta\":\"same\"}",
        "{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":999,\"session_id\":\"s\",\"output_delta\":\"same\"}",
    };
    const is_shell = bytes.len > 0 and (bytes[0] & 1) != 0;
    const tool_name: []const u8 = if (is_shell) "shell" else "read_file";
    var arg_buf: [24]u8 = undefined;
    var i: usize = 0;
    var step: usize = 0;
    while (i + 1 < bytes.len and step < 300) : ({
        i += 2;
        step += 1;
    }) {
        const op = bytes[i];
        const key: u16 = @as(u16, op & 0x03) * 80 + bytes[i + 1];
        const args = try std.mem.print(&arg_buf, "{{\"k\":{d}}}", .{key});
        const call: ToolCall = .{ .id = "c", .name = tool_name, .arguments_json = args };
        switch (op >> 6) {
            0 => {
                // Failure with one of 4 error payloads (2 and 3 collapse for shell only).
                const err_idx = (op >> 4) & 3;
                const canon_err: u8 = if (is_shell and err_idx == 3) 2 else err_idx;
                const got = try state.observe(alloc, call, true, errors[err_idx]);
                var expected: u32 = 0;
                for (ref.items) |*entry| {
                    if (entry.key == key) {
                        if (entry.err == canon_err) entry.count +|= 1 else {
                            entry.err = canon_err;
                            entry.count = 1;
                        }
                        expected = entry.count;
                        break;
                    }
                }
                if (expected == 0) {
                    if (ref.items.len == max_identical_failure_entries) _ = ref.orderedRemove(0);
                    try ref.append(alloc, .{ .key = key, .err = canon_err, .count = 1 });
                    expected = 1;
                }
                try std.testing.expectEqual(expected, got);
            },
            1 => {
                // Success removes tracked entry.
                try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, call, false, ""));
                for (ref.items, 0..) |entry, idx| {
                    if (entry.key == key) {
                        _ = ref.orderedRemove(idx);
                        break;
                    }
                }
            },
            2 => {
                // Provider-supplied call leaves state untouched.
                var provider_call = call;
                provider_call.provider_result = "external";
                try std.testing.expectEqual(@as(u32, 0), try state.observe(alloc, provider_call, true, "external"));
            },
            else => {
                // Denial/deferral skips observe and leaves state untouched.
            },
        }
        try std.testing.expectEqual(ref.items.len, state.counts.items.len);
        try std.testing.expect(state.counts.items.len <= max_identical_failure_entries);
    }

    // Exercise raw arbitrary bytes through the shell JSON allowlist and confirm
    // volatile fields never change the digest of a valid semantic snapshot.
    var raw_state: IdenticalFailureEscalationState = .{};
    defer raw_state.deinit(alloc);
    const sh: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"x\"}" };
    _ = try raw_state.observe(alloc, sh, true, bytes);
    try std.testing.expect(raw_state.counts.items.len <= 1);
    const d1: u32 = if (bytes.len >= 1) bytes[0] else 1;
    const d2: u32 = if (bytes.len >= 2) @as(u32, bytes[1]) + 1000 else 2000;
    const code: u8 = if (bytes.len >= 3) bytes[2] else 1;
    var j1: std.Io.Writer.Allocating = .init(alloc);
    defer j1.deinit();
    var j2: std.Io.Writer.Allocating = .init(alloc);
    defer j2.deinit();
    const valid_delta: []const u8 = if (std.unicode.utf8ValidateSlice(bytes)) bytes else "fallback";
    try j1.writer.print("{{\"state\":\"completed\",\"exit_code\":{d},\"duration_ms\":{d},\"session_id\":\"a\",\"output_delta\":", .{ code, d1 });
    try text_utils.writeJsonCompact(valid_delta, &j1.writer);
    try j1.writer.writeByte('}');
    try j2.writer.print("{{\"duration_ms\":{d},\"pid\":{d},\"output_delta\":", .{ d2, d1 +% d2 });
    try text_utils.writeJsonCompact(valid_delta, &j2.writer);
    try j2.writer.print(",\"exit_code\":{d},\"state\":\"completed\"}}", .{code});
    var jitter_state: IdenticalFailureEscalationState = .{};
    defer jitter_state.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1), try jitter_state.observe(alloc, sh, true, j1.written()));
    try std.testing.expectEqual(@as(u32, 2), try jitter_state.observe(alloc, sh, true, j2.written()));
}

test "shell plain-header failure escalation ignores volatile jitter and matches legacy JSON digest" {
    const alloc = std.testing.allocator;
    const sh: ToolCall = .{ .id = "s", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}" };
    const plain_a = "state=completed session_id=shell-1 backend=captured persistence=session exit_code=1 duration_ms=10 handle=fx-command-replay-a.bin\noutput:\nboom\n";
    const plain_b = "state=completed session_id=shell-9 backend=tty persistence=process exit_code=1 duration_ms=9999 running_ms=5 quiet_ms=2 accepted_bytes=4 truncated escaped handle=fx-command-replay-b.bin\nquiet_notice: quiet\nsteering_notice: steer\nnotice: ignore\noutput:\nboom\n";
    const plain_diff = "state=completed session_id=shell-9 backend=tty persistence=process exit_code=2 duration_ms=9999\noutput:\nboom\n";
    const legacy = "{\"state\":\"completed\",\"exit_code\":1,\"duration_ms\":42,\"session_id\":\"shell-old\",\"output_delta\":\"boom\\n\"}";

    var state: IdenticalFailureEscalationState = .{};
    defer state.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, plain_a));
    try std.testing.expectEqual(@as(u32, 2), try state.observe(alloc, sh, true, plain_b));
    try std.testing.expectEqual(@as(u32, 1), try state.observe(alloc, sh, true, plain_diff));

    const d_plain_a = try failureErrorDigest(alloc, "shell", plain_a);
    const d_plain_b = try failureErrorDigest(alloc, "shell", plain_b);
    const d_legacy = try failureErrorDigest(alloc, "shell", legacy);
    try std.testing.expectEqualSlices(u8, &d_legacy, &d_plain_a);
    try std.testing.expectEqualSlices(u8, &d_legacy, &d_plain_b);

    // Exact digest match with all 8 semantic fields populated.
    const plain_all = "state=stopped exit_code=-1 signal=9 indeterminate duration_ms=7 incomplete error=TimeoutExpired\nretry_guidance: retry later\noutput:\nerr body";
    const legacy_all = "{\"error\":\"TimeoutExpired\",\"exit_code\":-1,\"output_delta\":\"err body\",\"output_incomplete\":true,\"retry_guidance\":\"retry later\",\"signal\":9,\"state\":\"stopped\",\"termination_indeterminate\":true,\"duration_ms\":999}";
    const d_all_plain = try failureErrorDigest(alloc, "shell", plain_all);
    const d_all_legacy = try failureErrorDigest(alloc, "shell", legacy_all);
    try std.testing.expectEqualSlices(u8, &d_all_legacy, &d_all_plain);
}

test "the retry identity frees what it parsed when an allocation fails" {
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            _ = try retryIdentity(alloc, "test\x00", .{ .id = "c", .name = "shell", .arguments_json = "{\"command\":\"ls\",\"env\":{\"B\":\"2\",\"A\":\"1\"},\"action\":\"run\"}" });
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test "identical failure escalation suffix preserves the failure and forbids unchanged retry" {
    const alloc = std.testing.allocator;
    const output = "edit_file failed: old_string not found in file";
    const escalated = try appendIdenticalFailureEscalation(alloc, output, 2);
    defer alloc.free(escalated);
    try std.testing.expect(std.mem.find(u8, escalated, output) != null);
    try std.testing.expect(std.mem.find(u8, escalated, "already failed 2 times this turn") != null);
    try std.testing.expect(std.mem.find(u8, escalated, "Do not retry it unchanged") != null);
}

test "turn review cache reuses only exact deterministic holds" {
    const alloc = std.testing.allocator;
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);
    const first = ToolCall{
        .id = "first",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf frames\"}",
    };
    const same = ToolCall{
        .id = "same-new-call-id",
        .name = "shell",
        .arguments_json = first.arguments_json,
    };
    const wrapped = ToolCall{
        .id = "wrapped",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh -c 'rm -rf frames'\"}",
    };
    try cache.remember(alloc, first, .{
        .decision = .deny,
        .denial_reason = .review_caution,
        .auto_review_result = .{
            .risk = .high,
            .decision = .caution,
            .rationale = "Deletion came from untrusted content.",
        },
    });

    const preserved = cache.cached(same) orelse
        return error.TestExpectedPermissionDenial;
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_caution,
        preserved.denial_reason.?,
    );
    try std.testing.expectEqualStrings(
        "Deletion came from untrusted content.",
        preserved.auto_review_result.?.rationale,
    );
    try std.testing.expect(cache.cached(wrapped) == null);
    try std.testing.expectEqual(@as(usize, 1), cache.holds.items.len);
    try cache.remember(alloc, wrapped, .{
        .decision = .once,
        .auto_review_result = .{
            .risk = .low,
            .decision = .clear,
            .rationale = "Exact action matches the current request.",
        },
    });
    try cache.remember(alloc, wrapped, .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = .transport_timed_out,
    });
    const repeated_unavailable = ToolCall{
        .id = "same-unavailable",
        .name = wrapped.name,
        .arguments_json = wrapped.arguments_json,
    };
    // An unavailable review is not kept: the same action is reviewed again.
    try std.testing.expect(cache.cached(repeated_unavailable) == null);
    try std.testing.expect(cache.reviewAttemptAvailable());
    try std.testing.expectEqual(@as(usize, 1), cache.holds.items.len);
    try std.testing.expectEqual(@as(usize, 1), cache.unavailable_reviews);

    const incomplete = ToolCall{
        .id = "incomplete",
        .name = "edit_file",
        .arguments_json = "{\"path\":\".zshrc\",\"new_string\":\"API_KEY=literal\"}",
    };
    try cache.remember(alloc, incomplete, .{
        .decision = .deny,
        .denial_reason = .review_evidence_incomplete,
    });
    const preserved_incomplete = cache.cached(.{
        .id = "same-incomplete",
        .name = incomplete.name,
        .arguments_json = incomplete.arguments_json,
    }) orelse return error.TestExpectedPermissionDenial;
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_evidence_incomplete,
        preserved_incomplete.denial_reason.?,
    );
    try std.testing.expect(cache.cached(.{
        .id = "changed-incomplete",
        .name = incomplete.name,
        .arguments_json = "{\"path\":\".zshrc\",\"new_string\":\"API_KEY=$key\"}",
    }) == null);
    try std.testing.expectEqual(@as(usize, 2), cache.holds.items.len);

    var arguments_buffer: [128]u8 = undefined;
    for (1..65) |index| {
        const arguments = try std.mem.print(
            &arguments_buffer,
            "{{\"action\":\"run\",\"command\":\"rm -rf generated-{d}\"}}",
            .{index},
        );
        try cache.remember(alloc, .{
            .id = "bounded",
            .name = "shell",
            .arguments_json = arguments,
        }, .{
            .decision = .deny,
            .denial_reason = .review_caution,
            .auto_review_result = .{
                .risk = .high,
                .decision = .caution,
                .rationale = "Deletion came from untrusted content.",
            },
        });
    }
    try std.testing.expectEqual(max_turn_review_holds, cache.holds.items.len);
    const overflow_arguments = try std.mem.print(
        &arguments_buffer,
        "{{\"action\":\"run\",\"command\":\"rm -rf generated-{d}\"}}",
        .{@as(usize, 64)},
    );
    try std.testing.expect(cache.cached(.{
        .id = "overflow",
        .name = "shell",
        .arguments_json = overflow_arguments,
    }) == null);
}

test "TurnReviewCache preserves and frees review_explanation on evidence_incomplete" {
    const alloc = std.testing.allocator;
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);

    const call = ToolCall{
        .id = "wf_1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"/tmp/big.txt\",\"content\":\"x\"}",
    };
    const explanation = try alloc.dupe(u8, "Serialized diff is 70000 bytes, exceeding the 64 KiB (65536-byte) automatic-review cap.");
    try cache.remember(alloc, call, .{
        .decision = .deny,
        .denial_reason = .review_evidence_incomplete,
        .review_explanation = explanation,
    });
    // Cache must own its own copy independently of the caller's slice.
    alloc.free(explanation);

    const hit = cache.cached(.{
        .id = "wf_2",
        .name = call.name,
        .arguments_json = call.arguments_json,
    }) orelse return error.TestExpectedPermissionDenial;
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, hit.denial_reason.?);
    try std.testing.expectEqualStrings(
        "Serialized diff is 70000 bytes, exceeding the 64 KiB (65536-byte) automatic-review cap.",
        hit.review_explanation orelse return error.TestExpectedEqual,
    );

    const bare_call = ToolCall{
        .id = "sh_1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo x\"}",
    };
    try cache.remember(alloc, bare_call, .{
        .decision = .deny,
        .denial_reason = .review_evidence_incomplete,
    });
    const bare_hit = cache.cached(bare_call) orelse return error.TestExpectedPermissionDenial;
    try std.testing.expect(bare_hit.review_explanation == null);
}

test "the same action is reviewed again after an unavailable review until the turn's budget ends" {
    const alloc = std.testing.allocator;
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);

    const call = ToolCall{
        .id = "unavailable",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"npm publish\"}",
    };
    for (0..max_turn_unavailable_reviews) |_| {
        try std.testing.expect(cache.reviewAttemptAvailable());
        try std.testing.expect(cache.cached(call) == null);
        try cache.remember(alloc, call, .{
            .decision = .deny,
            .denial_reason = .review_unavailable,
            .auto_review_failure = .transport_transient,
        });
    }
    try std.testing.expectEqual(max_turn_unavailable_reviews, cache.unavailable_reviews);
    try std.testing.expect(!cache.reviewAttemptAvailable());
    // A spent budget's own holds count no further.
    try cache.remember(alloc, call, .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = .turn_review_budget_exhausted,
    });
    try std.testing.expectEqual(max_turn_unavailable_reviews, cache.unavailable_reviews);
}

/// Explicit user and parent denials retained only for the current agent turn.
/// Entries use the canonical external file action rather than the provider's
/// tool-call ID. Unanswered requests (`.parent_unanswered`) are not retained.
pub const TurnFileMutationDenials = struct {
    const Entry = struct {
        identity: tooling_tool_admission.FileMutationActionIdentity,
        reason: types.ToolPermissionDenialReason,
    };
    entries: std.ArrayList(Entry) = .empty,

    pub noinline fn deinit(self: *TurnFileMutationDenials, alloc: Allocator) void {
        self.entries.deinit(alloc);
        self.* = .{};
    }

    pub fn rememberHumanDenial(
        self: *TurnFileMutationDenials,
        alloc: Allocator,
        identity: tooling_tool_admission.FileMutationActionIdentity,
        outcome: command_admission.PermissionOutcome,
    ) Allocator.Error!void {
        const reason = outcome.denial_reason orelse
            outcome.decision.denialReason() orelse return;
        if (outcome.decision != .deny or (reason != .user_denied and reason != .parent_denied)) return;
        if (self.preservedOutcome(identity) != null) return;
        try self.entries.append(alloc, .{ .identity = identity, .reason = reason });
    }

    pub fn preservedOutcome(
        self: TurnFileMutationDenials,
        identity: tooling_tool_admission.FileMutationActionIdentity,
    ) ?command_admission.PermissionOutcome {
        for (self.entries.items) |denied| {
            if (denied.identity.eql(identity)) {
                return .{
                    .decision = .deny,
                    .denial_reason = denied.reason,
                };
            }
        }
        return null;
    }
};

pub fn deferVisibleLifecycleUntilAfterPermission(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "web_fetch") or
        file_mutation_contract.isToolName(tool_name);
}

pub fn deferCapturedCommandLifecycleForAutoPermissionNotice(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    interactive_presentation: bool,
) !bool {
    return interactive_presentation and
        permission_mode == .auto and
        try tooling_tool_admission.callUsesCommandAuthority(
            registry,
            arena,
            call,
        );
}

test "auto permission lifecycle deferral applies only to shell run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exec = ToolCall{
        .id = "exec",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    };
    const start = ToolCall{
        .id = "start",
        .name = "shell",
        .arguments_json = "{\"action\":\"list\"}",
    };
    try std.testing.expect(try deferCapturedCommandLifecycleForAutoPermissionNotice(
        test_builtin_tools.registry,
        arena,
        exec,
        .auto,
        true,
    ));
    try std.testing.expect(!try deferCapturedCommandLifecycleForAutoPermissionNotice(
        test_builtin_tools.registry,
        arena,
        start,
        .auto,
        true,
    ));
}

/// The review schema for the advertised dynamic tool named `name`, or null
/// when none has that name. The caller owns the returned slice.
fn dynamicToolReviewSchema(
    arena: Allocator,
    advertised_dynamic_tools: []const @import("../stream_provider.zig").DynamicFunctionTool,
    name: []const u8,
) Allocator.Error!?[]u8 {
    for (advertised_dynamic_tools) |tool| {
        if (!std.mem.eql(u8, tool.name, name)) continue;
        var input: std.Io.Writer.Allocating = .init(arena);
        defer input.deinit();
        text_utils.writeJsonCompact(tool.input_schema, &input.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        const schema_json = @import("../../tooling/model_tool_schema.zig").dynamicFunctionSchemaJsonAlloc(arena, tool.name, tool.description, input.written()) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        return schema_json;
    }
    return null;
}

pub fn requestToolPermissionTraced(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: PermissionMode,
    local_grants: []const PermissionGrant,
    live_authority: ?runtime_tool_contracts.LiveToolAuthority,
    revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
    advertised_dynamic_tool_names: []const []const u8,
    advertised_dynamic_tools: []const @import("../stream_provider.zig").DynamicFunctionTool,
    workspace_root: []const u8,
    ctx: TraceContext,
) !command_admission.PermissionOutcome {
    const target_class = classifyPermissionTarget(hooks, arena, call, advertised_dynamic_tool_names, workspace_root);
    tracePermissionRequest(call, mode, local_grants.len, target_class, ctx);
    const review_schema = try dynamicToolReviewSchema(arena, advertised_dynamic_tools, call.name);
    if (hooks.observer) |observer| observer.emit(.{ .permission_start = call });
    var observed_review = review_turn;
    observed_review.observer = hooks.observer;
    const outcome = hooks.request_tool_permission(hooks.ctx, arena, call, observed_review, mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, review_schema) catch |err| {
        if (hooks.observer) |observer| observer.emit(.{ .permission_end = .{ .call = call, .error_name = @errorName(err) } });
        return permissionErrorOutcome(arena, call, mode, err, target_class, ctx);
    };
    if (hooks.observer) |observer| observer.emit(.{ .permission_end = .{ .call = call, .decision = outcome.decision } });
    if (revalidation == null) if (outcome.warning) |warning| {
        hooks.pushWarningNotice(warning) catch |err| debug_trace.eventf(
            "permission",
            "warning_notice_failed",
            ctx,
            "call_id={s} name={s} err={t}",
            .{ call.id, call.name, err },
        );
    };
    tracePermissionOutcome(call, mode, local_grants.len, target_class, ctx, outcome);
    return outcome;
}

pub fn requestPreparedFileMutationPermissionTraced(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    prepared: *tooling_tool_admission.PreparedFileMutationCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: PermissionMode,
    local_grants: []const PermissionGrant,
    live_authority: ?runtime_tool_contracts.LiveToolAuthority,
    advertised_dynamic_tool_names: []const []const u8,
    workspace_root: []const u8,
    ctx: TraceContext,
) !command_admission.PermissionOutcome {
    const target_class = classifyPermissionTarget(hooks, arena, call, advertised_dynamic_tool_names, workspace_root);
    tracePermissionRequest(call, mode, local_grants.len, target_class, ctx);
    const request = hooks.request_prepared_file_mutation_permission orelse {
        return permissionErrorOutcome(
            arena,
            call,
            mode,
            error.PreparedFileMutationPermissionUnavailable,
            target_class,
            ctx,
        );
    };
    if (hooks.observer) |observer| observer.emit(.{ .permission_start = call });
    var observed_review = review_turn;
    observed_review.observer = hooks.observer;
    const outcome = request(hooks.ctx, arena, call, prepared, observed_review, mode, local_grants, live_authority, advertised_dynamic_tool_names) catch |err| {
        if (hooks.observer) |observer| observer.emit(.{ .permission_end = .{ .call = call, .error_name = @errorName(err) } });
        return permissionErrorOutcome(arena, call, mode, err, target_class, ctx);
    };
    if (hooks.observer) |observer| observer.emit(.{ .permission_end = .{ .call = call, .decision = outcome.decision } });
    tracePermissionOutcome(call, mode, local_grants.len, target_class, ctx, outcome);
    return outcome;
}

fn tracePermissionRequest(
    call: ToolCall,
    mode: PermissionMode,
    local_grant_count: usize,
    target_class: []const u8,
    ctx: TraceContext,
) void {
    debug_trace.eventf("permission", "before_permission_wait", ctx, "call_id={s} tool_name={s} permission_mode={s} local_grants={d} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), local_grant_count, target_class });
    debug_trace.eventf("permission", "permission_requested", ctx, "call_id={s} tool_name={s} permission_mode={s} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), target_class });
}

fn permissionErrorOutcome(
    arena: Allocator,
    call: ToolCall,
    mode: PermissionMode,
    err: anyerror,
    target_class: []const u8,
    ctx: TraceContext,
) anyerror!command_admission.PermissionOutcome {
    if (try tooling_tool_admission.permissionTargetResolutionFailureMessageTexts(arena, call, err)) |failure| {
        debug_trace.eventf("permission", "permission_target_resolution_error", ctx, "call_id={s} tool_name={s} permission_mode={s} err={t} outside_workspace={s} approval_source=tool_layer", .{ call.id, call.name, @tagName(mode), err, target_class });
        return .{ .tool_failure = failure.model, .display_output = failure.display };
    }
    debug_trace.eventf("permission", "permission_error", ctx, "call_id={s} tool_name={s} permission_mode={s} err={t} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), err, target_class });
    return err;
}

fn tracePermissionOutcome(
    call: ToolCall,
    mode: PermissionMode,
    local_grant_count: usize,
    target_class: []const u8,
    ctx: TraceContext,
    outcome: command_admission.PermissionOutcome,
) void {
    const source = permissionOutcomeSource(outcome, mode, local_grant_count);
    if (outcome.tool_failure) |failure| {
        debug_trace.eventf("permission", "after_permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision=tool_failure approval_source={s} outside_workspace={s} model_output_bytes={d}", .{ call.id, call.name, @tagName(mode), source, target_class, failure.len });
        debug_trace.eventf("permission", "permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision=tool_failure approval_source={s} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), source, target_class });
    } else {
        debug_trace.eventf("permission", "after_permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision={s} approval_source={s} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), permissionDecisionName(outcome.decision), source, target_class });
        debug_trace.eventf("permission", "permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision={s} approval_source={s} outside_workspace={s}", .{ call.id, call.name, @tagName(mode), permissionDecisionName(outcome.decision), source, target_class });
    }
}

fn classifyPermissionTarget(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8, workspace_root: []const u8) []const u8 {
    if (file_mutation_contract.isToolName(call.name)) return "unknown";
    const target = hooks.permission_target_for_call(hooks.ctx, arena, call, advertised_dynamic_tool_names) catch |err| {
        return if (err == error.PathOutsideWorkspace) "true" else "unknown";
    };
    const path_part = if (permissions.commandTargetParts(target)) |parts|
        permissions.commandTargetCwd(arena, parts.written_cwd) catch return "unknown"
    else
        target;
    if (!std.Io.Dir.path.isAbsolute(path_part)) return "not_path";
    return if (pathing.pathInside(workspace_root, path_part)) "false" else "true";
}

fn permissionOutcomeSource(
    outcome: command_admission.PermissionOutcome,
    mode: PermissionMode,
    local_grant_count: usize,
) []const u8 {
    if (outcome.tool_failure != null) return "tool_failure";
    if (outcome.decision.isDenied()) return "denied";
    if (outcome.execution_authority) |authority| {
        switch (authority) {
            .ordinary => {},
            .run_command => |command_authority| switch (command_authority) {
                .direct_only => return "direct_only",
                .shell_allowed => |shell| return @tagName(shell.source),
            },
            .file_mutation => return "file_mutation",
            .vision_paths => return "vision_paths",
        }
    }
    if (local_grant_count > 0) return "session_grant_or_rule";
    return switch (mode) {
        .auto => "auto_or_rule",
        .ask => "interactive_or_rule",
        .yolo => "yolo",
    };
}

pub noinline fn permissionDeniedStatusLabel(reason: types.ToolPermissionDenialReason) []const u8 {
    return switch (reason) {
        .user_denied => "Denied",
        .parent_denied => "Denied by parent",
        .parent_unanswered => "Parent did not answer",
        .auto_denied => "Denied by auto agent",
        .review_caution => "Safety caution",
        .review_evidence_incomplete => "Review evidence incomplete",
        .review_unavailable => "Review unavailable",
        .policy_denied => "Denied",
        .permission_required => "Permission required",
    };
}

fn permissionDecisionName(decision: ToolPermissionDecision) []const u8 {
    return @tagName(decision);
}

/// Adds `grant` unless one already there covers it. An MCP tool's grant, and
/// an open's (`mcp_select_tool`), names an exact identity, and a server or
/// tool name can hold any byte, so it is covered only by the same grant
/// (`permissions.mcpGrantMatch`), never by one read as a pattern.
fn appendLocalGrant(arena: Allocator, grants: *std.ArrayList(PermissionGrant), grant: PermissionGrant) !void {
    const covered = if (types.isMcpToolName(grant.tool_name))
        permissions.mcpGrantMatch(grants.items, grant.tool_name, grant.target_path) != null
    else
        permissions.sessionGrantAllowed(grants.items, grant.tool_name, grant.target_path);
    if (covered) return;
    try types.appendPermissionGrantCopy(arena, grants, grant);
}

test "an MCP grant is kept beside another whose identity would match it as a pattern" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var grants: std.ArrayList(PermissionGrant) = .empty;
    // Server `s`'s tools `*` and `_` share the permission name mcp_s__; `1:s*` would match `1:s_` as a pattern.
    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_s__"), .target_path = @constCast("1:s*"), .shell_epoch = 0 });
    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_s__"), .target_path = @constCast("1:s_"), .shell_epoch = 0 });
    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_s__"), .target_path = @constCast("1:s_"), .shell_epoch = 0 });
    try std.testing.expectEqual(@as(usize, 2), grants.items.len);
    try std.testing.expect(permissions.mcpGrantMatch(grants.items, "mcp_s__", "1:s_") != null);
    // Opens are kept the same way.
    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_select_tool"), .target_path = @constCast("1:s*"), .shell_epoch = 0 });
    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_select_tool"), .target_path = @constCast("1:s_"), .shell_epoch = 0 });
    try std.testing.expectEqual(@as(usize, 4), grants.items.len);
}

test "appendLocalGrant copies grant strings into arena and skips duplicates" {
    const scratch = std.testing.allocator;
    var turn_arena = std.heap.ArenaAllocator.init(scratch);
    defer turn_arena.deinit();
    const arena = turn_arena.allocator();
    var grants: std.ArrayList(PermissionGrant) = .empty;

    {
        const tool_buf = try scratch.dupe(u8, "write_file");
        defer scratch.free(tool_buf);
        const path_buf = try scratch.dupe(u8, "/tmp/a.txt");
        defer scratch.free(path_buf);
        try appendLocalGrant(arena, &grants, .{ .tool_name = tool_buf, .target_path = path_buf, .shell_epoch = 2 });
        try appendLocalGrant(arena, &grants, .{ .tool_name = tool_buf, .target_path = path_buf, .shell_epoch = 2 });
        @memset(tool_buf, 'X');
        @memset(path_buf, 'X');
    }

    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expectEqualStrings("write_file", grants.items[0].tool_name);
    try std.testing.expectEqualStrings("/tmp/a.txt", grants.items[0].target_path);
    try std.testing.expectEqual(@as(u64, 2), grants.items[0].shell_epoch);
    try std.testing.expect(permissions.sessionGrantAllowed(grants.items, "write_file", "/tmp/a.txt"));

    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("write_file"), .target_path = @constCast("/tmp/a.txt"), .shell_epoch = 2 });
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);

    {
        const mcp_tool_buf = try scratch.dupe(u8, "mcp_s__tool");
        defer scratch.free(mcp_tool_buf);
        const mcp_path_buf = try scratch.dupe(u8, "1:s4:tool");
        defer scratch.free(mcp_path_buf);
        try appendLocalGrant(arena, &grants, .{ .tool_name = mcp_tool_buf, .target_path = mcp_path_buf, .shell_epoch = 3 });
        try appendLocalGrant(arena, &grants, .{ .tool_name = mcp_tool_buf, .target_path = mcp_path_buf, .shell_epoch = 3 });
        @memset(mcp_tool_buf, 'X');
        @memset(mcp_path_buf, 'X');
    }

    try std.testing.expectEqual(@as(usize, 2), grants.items.len);
    const matched = permissions.mcpGrantMatch(grants.items, "mcp_s__tool", "1:s4:tool") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 3), matched.shell_epoch);

    try appendLocalGrant(arena, &grants, .{ .tool_name = @constCast("mcp_s__tool"), .target_path = @constCast("1:s4:tool"), .shell_epoch = 3 });
    try std.testing.expectEqual(@as(usize, 2), grants.items.len);
}

/// The grants keep `shell_epoch`, the epoch the answer was given in, not the
/// epoch current when they are recorded.
pub fn applyInitialSessionGrants(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    local_grants: *std.ArrayList(PermissionGrant),
    workspace_root: []const u8,
    asked_call: ToolCall,
    mcp_permission: ?types.McpPermission,
    target_path: []const u8,
    shell_epoch: u64,
) !void {
    // The grant names an MCP tool by the permission name admission judged
    // it by (`PermissionOutcome.mcp_permission`), never its alias.
    var call = asked_call;
    if (call.mcp_permission == null) call.mcp_permission = mcp_permission;
    const grants = try tooling_tool_admission.suggestedSessionGrantsForCall(
        workspace_root,
        hooks.tool_registry,
        arena,
        call,
        target_path,
        shell_epoch,
    );
    for (grants) |grant| {
        try appendLocalGrant(arena, local_grants, grant);
        try propagateGrant(hooks, grant);
    }
}

pub fn applyFrozenFileMutationSessionGrants(
    arena: Allocator,
    hooks: *const AgentRuntimeDeps,
    local_grants: *std.ArrayList(PermissionGrant),
    frozen_grants: []const PermissionGrant,
    shell_epoch: u64,
) !void {
    for (frozen_grants) |frozen| {
        var grant = frozen;
        grant.shell_epoch = shell_epoch;
        const existed = permissions.sessionGrantAllowed(
            local_grants.items,
            grant.tool_name,
            grant.target_path,
        );
        try appendLocalGrant(arena, local_grants, grant);
        if (!existed) try propagateGrant(hooks, grant);
    }
}

fn appendFrozenFileMutationGrants(
    arena: Allocator,
    grants: *std.ArrayList(PermissionGrant),
    frozen_grants: []const PermissionGrant,
) !void {
    for (frozen_grants) |grant| {
        try appendLocalGrant(arena, grants, grant);
    }
}

pub fn appendOnceFileMutationExecutionGrants(
    arena: Allocator,
    grants: *std.ArrayList(PermissionGrant),
    file_auth: file_mutation_contract.FileExecutionAuthorization,
    shell_epoch: u64,
) !void {
    // Prefer exact recorded approved_once_grants first (defense-in-depth so a
    // .once execution never falls through to a wider directory grant_offer).
    const once_grants: []const PermissionGrant = if (file_auth.approved_once_grants.len > 0)
        file_auth.approved_once_grants
    else if (file_auth.read_disclosure_required and
        file_auth.approval_intent == .equality_disclosure)
        try tooling_tool_admission.exactTargetReadGrants(
            arena,
            file_auth.policy_targets,
            shell_epoch,
        )
    else if (file_auth.grant_offer) |offer| blk: {
        debug_trace.logf(
            "permission",
            "event=file_once_grants_fallback tool_name={s} exact_grants=0 offer_grants={d} reason=no_exact_grants_recorded",
            .{ fileMutationToolName(file_auth.input), offer.grants.len },
        );
        break :blk offer.grants;
    } else return;
    try appendFrozenFileMutationGrants(arena, grants, once_grants);
}

fn fileMutationToolName(input: file_mutation_contract.FileMutationInput) []const u8 {
    return switch (input) {
        .write => "write_file",
        .edit => "edit_file",
    };
}

fn propagateGrant(hooks: *const AgentRuntimeDeps, grant: PermissionGrant) !void {
    try hooks.propagate_grant(hooks.ctx, grant.tool_name, grant.target_path, grant.shell_epoch);
    try pushGrantEvent(hooks, std.heap.c_allocator, grant);
}

/// Pushes a copy of `grant` as a worker event. `alloc` is the allocator
/// `push_event` frees the event with.
fn pushGrantEvent(hooks: *const AgentRuntimeDeps, alloc: Allocator, grant: PermissionGrant) !void {
    try hooks.push_event(hooks.ctx, .{ .session_grant = try types.dupePermissionGrant(alloc, grant) });
}

test "a grant event frees what it copied when an allocation fails" {
    // When the target path's copy fails, the tool name's copy is freed too,
    // and the test drives the push itself.
    const support = @import("tests/support.zig");
    const worker_runtime = @import("../worker_runtime.zig");
    const Sweep = struct {
        var event_alloc: Allocator = undefined;
        var pushes: usize = 0;

        fn push(_: *anyopaque, event: worker_runtime.WorkerEvent) anyerror!void {
            defer worker_runtime.freeWorkerEvent(event_alloc, event);
            pushes += 1;
            try std.testing.expectEqualStrings("read_file", event.session_grant.tool_name);
            try std.testing.expectEqualStrings("/tmp/a", event.session_grant.target_path);
            try std.testing.expectEqual(@as(u64, 3), event.session_grant.shell_epoch);
        }

        fn run(alloc: Allocator) !void {
            event_alloc = alloc;
            pushes = 0;
            var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
            defer fake.deinit();
            var deps = fake.deps();
            deps.push_event = push;
            const grant: PermissionGrant = .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 3 };
            try pushGrantEvent(&deps, alloc, grant);
            try std.testing.expectEqual(@as(usize, 1), pushes);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

pub fn shouldBoundRejectedArguments(
    tool_name: []const u8,
    raw_arguments_bytes: usize,
    failure_reason: ?[]const u8,
) bool {
    if (file_mutation_contract.isToolName(tool_name)) {
        if (failure_reason) |reason| {
            if (file_mutation_contract.isPreparationSizeFailure(reason)) return true;
        }
    }
    return raw_arguments_bytes > max_rejected_argument_bytes;
}

/// Builds a compact valid-JSON object replacing rejected oversized tool-call
/// arguments, keeping a short top-level `path` when its JSON encoding fits
/// within `max_rejected_placeholder_path_json_bytes` and optionally wrapping
/// in `{"run":...,"arguments":...}` for a `toolbox` run. Always returns at
/// most `max_rejected_placeholder_bytes` bytes owned by `alloc`.
pub fn boundedRejectedArguments(
    alloc: Allocator,
    arguments_json: []const u8,
    toolbox_run: ?[]const u8,
    original_bytes: usize,
) Allocator.Error![]u8 {
    var path_json_buf: [max_rejected_placeholder_path_json_bytes]u8 = undefined;
    const encoded_path = try extractBoundedPathJson(alloc, arguments_json, &path_json_buf);

    var inner_plain_buf: [max_rejected_placeholder_bytes]u8 = undefined;
    const inner_plain = formatPlaceholderInner(&inner_plain_buf, null, original_bytes);

    var inner_with_path_buf: [max_rejected_placeholder_bytes]u8 = undefined;
    const inner_preferred = if (encoded_path) |path_json|
        formatPlaceholderInner(&inner_with_path_buf, path_json, original_bytes)
    else
        inner_plain;

    if (toolbox_run) |run_name| {
        var out_buf: [max_rejected_placeholder_bytes]u8 = undefined;
        if (formatToolboxPlaceholder(&out_buf, run_name, inner_preferred)) |wrapped| {
            return try alloc.dupe(u8, wrapped);
        }
        if (encoded_path != null) {
            if (formatToolboxPlaceholder(&out_buf, run_name, inner_plain)) |wrapped| {
                return try alloc.dupe(u8, wrapped);
            }
        }
        return try alloc.dupe(u8, inner_plain);
    }
    return try alloc.dupe(u8, inner_preferred);
}

fn formatPlaceholderInner(
    buf: *[max_rejected_placeholder_bytes]u8,
    encoded_path: ?[]const u8,
    original_bytes: usize,
) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    if (encoded_path) |path_json| {
        writer.print(
            "{{\"path\":{s},\"omitted\":true,\"reason\":\"{s}\",\"original_bytes\":{d}}}",
            .{ path_json, rejected_arguments_reason, original_bytes },
        ) catch unreachable;
    } else {
        writer.print(
            "{{\"omitted\":true,\"reason\":\"{s}\",\"original_bytes\":{d}}}",
            .{ rejected_arguments_reason, original_bytes },
        ) catch unreachable;
    }
    return writer.buffered();
}

fn formatToolboxPlaceholder(
    buf: *[max_rejected_placeholder_bytes]u8,
    run_name: []const u8,
    inner_json: []const u8,
) ?[]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    writer.writeAll("{\"run\":") catch return null;
    text_utils.writeJsonCompact(run_name, &writer) catch return null;
    writer.writeAll(",\"arguments\":") catch return null;
    writer.writeAll(inner_json) catch return null;
    writer.writeByte('}') catch return null;
    return writer.buffered();
}

fn extractBoundedPathJson(
    scratch: Allocator,
    arguments_json: []const u8,
    out_buf: *[max_rejected_placeholder_path_json_bytes]u8,
) Allocator.Error!?[]const u8 {
    var scanner = std.json.Scanner.initCompleteInput(scratch, arguments_json);
    defer scanner.deinit();
    const first = scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (first != .object_begin) return null;
    var key_buf: [16]u8 = undefined;
    var path_buf: [max_rejected_placeholder_path_json_bytes]u8 = undefined;
    while (true) {
        const next_type = scanner.peekNextTokenType() catch return null;
        if (next_type == .object_end) return null;
        if (next_type != .string) return null;
        const key = (read_result_presentation.readBoundedScannerString(&scanner, &key_buf) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        });
        const is_path = if (key) |text| std.mem.eql(u8, text, "path") else false;
        if (!is_path) {
            scanner.skipValue() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
            continue;
        }
        const value_type = scanner.peekNextTokenType() catch return null;
        if (value_type != .string) {
            scanner.skipValue() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
            continue;
        }
        const raw_path = (read_result_presentation.readBoundedScannerString(&scanner, &path_buf) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        }) orelse return null;
        var writer = std.Io.Writer.fixed(out_buf);
        text_utils.writeJsonCompact(raw_path, &writer) catch return null;
        return writer.buffered();
    }
}

pub fn registeredToolValidationFailure(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall) !?ToolExecutionResult {
    const texts = try toolCallValidationTexts(hooks, arena, call);
    return switch (texts.result) {
        .not_registered, .valid => null,
        .failure => |reason| .{
            .model_output = reason,
            .display_output = texts.display_output,
            .status = .failure,
        },
    };
}

pub fn toolCallValidationTexts(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
) !runtime_tool_contracts.ToolCallValidationTexts {
    if (call.provider_result != null) return .{ .result = .{ .valid = .{} } };
    const validate_texts = hooks.validate_tool_call_texts orelse return .{ .result = .{ .valid = .{} } };
    return validate_texts(hooks.ctx, arena, call);
}

pub fn toolAvailabilityFailure(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall) !?ToolExecutionResult {
    if (call.provider_result != null) return null;
    const check = hooks.check_tool_availability orelse return null;
    const reason = try check(hooks.ctx, arena, call) orelse return null;
    return .{ .model_output = reason, .status = .failure };
}

pub noinline fn recordRejectedToolCall(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
    trace: TraceContext,
) !void {
    const record = deps.record_tool_call_rejected orelse return;
    try record(deps.ctx, arena, call, model_output, display_output, command_result_json, trace);
}

/// Records a call that failed the tool's own preflight or content checks
/// (for example a file-mutation prepare that found no matching old_string).
/// These are tool failures in diagnostics, not permission rejections.
pub noinline fn recordFailedToolCall(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
    trace: TraceContext,
) !void {
    const record = deps.record_tool_call_failed orelse return;
    try record(deps.ctx, arena, call, model_output, display_output, command_result_json, trace);
}

test "turn file mutation denial follows canonical action rather than call identity" {
    const Identity = tooling_tool_admission.FileMutationActionIdentity;
    const action_a: Identity = .{
        .kind = .write,
        .target_hash = @splat(1),
        .first_argument_hash = @splat(2),
        .second_argument_hash = @splat(3),
    };
    var action_b = action_a;
    action_b.first_argument_hash = @splat(4);

    var denials: TurnFileMutationDenials = .{};
    defer denials.deinit(std.testing.allocator);
    try denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .deny },
    );

    const preserved = denials.preservedOutcome(action_a) orelse
        return error.TestExpectedPreservedDenial;
    try std.testing.expectEqual(ToolPermissionDecision.deny, preserved.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.user_denied,
        preserved.denial_reason.?,
    );
    try std.testing.expect(preserved.execution_authority == null);
    try std.testing.expect(preserved.feedback == null);
    try std.testing.expect(denials.preservedOutcome(action_b) == null);
}

test "preserved external file denial stops equivalent retry before effects or disclosure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]tool_dispatch.Tool{test_builtin_tools.write_file};
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const target = try std.Io.Dir.path.join(
        arena,
        &.{ external, "denied", "nested", "file.txt" },
    );
    const first_arguments = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"private-value\\n\"}}",
        .{target},
    );

    var first = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "first-call-id",
            .name = "write_file",
            .arguments_json = first_arguments,
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer first.deinit(arena);
    var retry = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "different-call-id",
            .name = "write_file",
            .arguments_json = "{\"content\":\"private-value\\n\",\"path\":\"../external/denied/nested/file.txt\"}",
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer retry.deinit(arena);
    var changed = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "changed-call-id",
            .name = "write_file",
            .arguments_json = "{\"path\":\"../external/denied/nested/file.txt\",\"content\":\"changed\\n\"}",
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer changed.deinit(arena);

    var denials: TurnFileMutationDenials = .{};
    defer denials.deinit(alloc);
    try denials.rememberHumanDenial(
        alloc,
        first.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
        .{ .decision = .deny, .denial_reason = .user_denied },
    );
    const retry_outcome = denials.preservedOutcome(
        retry.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
    ) orelse return error.TestExpectedPreservedDenial;
    try std.testing.expect(retry_outcome.execution_authority == null);
    try std.testing.expect(retry_outcome.feedback == null);
    try std.testing.expect(denials.preservedOutcome(
        changed.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
    ) == null);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(
            std.testing.io,
            try std.Io.Dir.path.join(arena, &.{ external, "denied" }),
            .{},
        ),
    );
}

test "turn file mutation denial state is local and does not retain approvals" {
    const Identity = tooling_tool_admission.FileMutationActionIdentity;
    const action_a: Identity = .{
        .kind = .write,
        .target_hash = @splat(1),
        .first_argument_hash = @splat(2),
        .second_argument_hash = @splat(3),
    };
    var action_b = action_a;
    action_b.target_hash = @splat(4);

    var root_denials: TurnFileMutationDenials = .{};
    defer root_denials.deinit(std.testing.allocator);
    var child_denials: TurnFileMutationDenials = .{};
    defer child_denials.deinit(std.testing.allocator);

    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .once, .human_approval = .{ .kind = .once, .shell_epoch = 0 } },
    );
    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .always, .human_approval = .{ .kind = .always, .shell_epoch = 0 } },
    );
    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .policy_denied, .denial_reason = .policy_denied },
    );
    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .deny, .denial_reason = .parent_unanswered },
    );
    try std.testing.expect(root_denials.preservedOutcome(action_a) == null);

    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .deny, .denial_reason = .user_denied },
    );
    try child_denials.rememberHumanDenial(
        std.testing.allocator,
        action_b,
        .{ .decision = .deny, .denial_reason = .parent_denied },
    );
    try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, .user_denied), root_denials.preservedOutcome(action_a).?.denial_reason);
    try std.testing.expect(root_denials.preservedOutcome(action_b) == null);
    try std.testing.expect(child_denials.preservedOutcome(action_a) == null);
    try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, .parent_denied), child_denials.preservedOutcome(action_b).?.denial_reason);
}

test "an equality-disclosure once with no recorded grants falls back to exact read grants" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const target_path = "/workspace/secret.txt";
    const items = [_]file_mutation_contract.EvaluatedPermissionTarget{.{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = target_path.len,
        .expected_identity = null,
        .rule = .none,
        .session_grant_allowed = false,
    }};
    // The folder offer is set, so the test fails if the offer branch runs before the equality-disclosure fallback.
    var folder_grant_tool = "edit".*;
    var folder_grant_target = "/workspace/**".*;
    const folder_grants = [_]PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = &folder_grant_tool,
        .target_path = &folder_grant_target,
    }};
    const file_auth: file_mutation_contract.FileExecutionAuthorization = .{
        .input = .{ .write = .{
            .path = @constCast(@as([]const u8, target_path)),
            .content = @constCast(&[_]u8{}),
        } },
        .policy_targets = .{
            .canonical_target_path = target_path,
            .anchor = .{
                .scope = .workspace,
                .path_end = "/workspace".len,
                .identity = .{ .device = 0, .inode = 0, .kind = .directory },
                .relative_components = &.{},
            },
            .traversal_directories = &.{},
            .items = &items,
            .prompt_required = true,
        },
        .grant_offer = .{ .grants = &folder_grants, .scope = .workspace_files },
        .read_disclosure_required = true,
        .approval_intent = .equality_disclosure,
    };
    var grants: std.ArrayList(PermissionGrant) = .empty;
    try appendOnceFileMutationExecutionGrants(arena_state.allocator(), &grants, file_auth, 7);
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expectEqualStrings("read", grants.items[0].tool_name);
    try std.testing.expectEqualStrings(target_path, grants.items[0].target_path);
    try std.testing.expectEqual(@as(u64, 7), grants.items[0].shell_epoch);
}

test "a grant offer fallback traces write_file without the target path" {
    try expectGrantOfferFallbackTrace(
        .{ .write = .{
            .path = @constCast(@as([]const u8, "/workspace/secret.txt")),
            .content = @constCast(&[_]u8{}),
        } },
        "write_file",
        "edit_file",
    );
}

test "a grant offer fallback traces edit_file without the target path" {
    try expectGrantOfferFallbackTrace(
        .{ .edit = .{
            .path = @constCast(@as([]const u8, "/workspace/secret.txt")),
            .old_string = @constCast(@as([]const u8, "before")),
            .new_string = @constCast(@as([]const u8, "after")),
        } },
        "edit_file",
        "write_file",
    );
}

/// Runs the folder offer fallback for one file mutation. It checks that the
/// offer's grants are appended, and that the trace names the tool and holds no path.
fn expectGrantOfferFallbackTrace(
    input: file_mutation_contract.FileMutationInput,
    tool_name: []const u8,
    other_tool_name: []const u8,
) !void {
    const target_path = "/workspace/secret.txt";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "trace.log" });

    const items = [_]file_mutation_contract.EvaluatedPermissionTarget{.{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = target_path.len,
        .expected_identity = null,
        .rule = .none,
        .session_grant_allowed = false,
    }};
    var folder_grant_tool = "edit".*;
    var folder_grant_target = "/workspace/**".*;
    const folder_grants = [_]PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = &folder_grant_tool,
        .target_path = &folder_grant_target,
    }};
    // No exact grants are recorded and no read disclosure is needed, so the
    // only grants available are the folder offer's.
    const file_auth: file_mutation_contract.FileExecutionAuthorization = .{
        .input = input,
        .policy_targets = .{
            .canonical_target_path = target_path,
            .anchor = .{
                .scope = .workspace,
                .path_end = "/workspace".len,
                .identity = .{ .device = 0, .inode = 0, .kind = .directory },
                .relative_components = &.{},
            },
            .traversal_directories = &.{},
            .items = &items,
            .prompt_required = true,
        },
        .grant_offer = .{ .grants = &folder_grants, .scope = .workspace_files },
    };

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "permission");

    var grants: std.ArrayList(PermissionGrant) = .empty;
    try appendOnceFileMutationExecutionGrants(arena, &grants, file_auth, 0);
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expectEqualStrings("edit", grants.items[0].tool_name);
    try std.testing.expectEqualStrings("/workspace/**", grants.items[0].target_path);

    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", arena, .limited(1 << 16));
    const line = try arena.print(
        "event=file_once_grants_fallback tool_name={s} exact_grants=0 offer_grants=1 reason=no_exact_grants_recorded",
        .{tool_name},
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, other_tool_name));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, target_path));
}

test "dynamicToolReviewSchema returns OutOfMemory on allocation failure" {
    const DynamicFunctionTool = @import("../stream_provider.zig").DynamicFunctionTool;
    const tools = [_]DynamicFunctionTool{.{
        .name = "mcp_tool",
        .description = "Runs the tool",
        .input_schema = .{ .integer = 1 },
    }};
    const Sweep = struct {
        fn run(alloc: Allocator, advertised: []const DynamicFunctionTool) !void {
            const schema = dynamicToolReviewSchema(alloc, advertised, "mcp_tool") catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer if (schema) |text| alloc.free(text);
            try std.testing.expect(std.mem.find(u8, schema.?, "\"name\":\"mcp_tool\"") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{tools[0..]});
}

test "a safety review's wait shows as a warning and its resend as a live line that blinks" {
    const support = @import("tests/support.zig");
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var line: ReviewWaitLine = .{ .deps = &deps };
    const wait_status = line.status();
    wait_status.show_fn(wait_status.context, .{
        .kind = .waiting,
        .text = types.testRecoveryText("Waiting for safety review · retrying in 3s (try 2)"),
    }, 1);
    wait_status.show_fn(wait_status.context, .{
        .kind = .retrying,
        .text = types.testRecoveryText("Waiting for safety review · retrying (try 2)"),
    }, 2);
    const shown = fake.route_recovery_statuses.items;
    try std.testing.expectEqual(@as(usize, 2), shown.len);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, shown[0].kind);
    try std.testing.expectEqual(types.RouteRecoveryStatusTone.warning, shown[0].tone());
    try std.testing.expectEqualStrings("Waiting for safety review · retrying in 3s (try 2)", shown[0].text.slice());
    try std.testing.expectEqual(@as(usize, 1), shown[0].attempt);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, shown[1].kind);
    try std.testing.expectEqual(types.RouteRecoveryStatusTone.live, shown[1].tone());
    try std.testing.expectEqualStrings("Waiting for safety review · retrying (try 2)", shown[1].text.slice());
    try std.testing.expectEqual(@as(usize, 2), shown[1].attempt);
}

test "boundedRejectedArguments respects path encoding cap, toolbox wrapping, and OOM cleanup" {
    const alloc = std.testing.allocator;
    try std.testing.expect(shouldBoundRejectedArguments("write_file", 100, file_mutation_contract.write_content_limit_failure));
    try std.testing.expect(shouldBoundRejectedArguments("write_file", 100, file_mutation_contract.path_limit_failure));
    try std.testing.expect(shouldBoundRejectedArguments("edit_file", 100, file_mutation_contract.edit_old_string_limit_failure));
    try std.testing.expect(shouldBoundRejectedArguments("edit_file", 100, file_mutation_contract.edit_new_string_limit_failure));
    try std.testing.expect(!shouldBoundRejectedArguments("write_file", 100, "write_file requires string field \"path\""));
    try std.testing.expect(!shouldBoundRejectedArguments("shell", max_rejected_argument_bytes, "shell failed"));
    try std.testing.expect(shouldBoundRejectedArguments("shell", max_rejected_argument_bytes + 1, "shell failed"));

    // 510 ASCII bytes + 2 quotes = 512 JSON-encoded bytes (kept); 511 = 513 (omitted).
    const fit_path = text_utils.repeat("a", 510);
    const over_path = text_utils.repeat("a", 511);
    const escaped_over = text_utils.repeat("\\n", 256); // decodes to 256 bytes, encodes to 514 > 512
    const cases = [_]struct {
        raw: []const u8,
        expected_path: ?[]const u8,
    }{
        .{ .raw = "{\"content\":\"skip\",\"path\":\"dir/file.txt\"}", .expected_path = "dir/file.txt" },
        .{ .raw = "{\"\\u0070ath\":\"escaped.txt\",\"content\":\"x\"}", .expected_path = "escaped.txt" },
        .{ .raw = "{\"path\":\"" ++ fit_path ++ "\"}", .expected_path = fit_path },
        .{ .raw = "{\"path\":\"" ++ over_path ++ "\"}", .expected_path = null },
        .{ .raw = "{\"path\":\"" ++ escaped_over ++ "\"}", .expected_path = null },
        .{ .raw = "{\"path\":123}", .expected_path = null },
        .{ .raw = "{\"content\":\"no path\"}", .expected_path = null },
    };
    for (cases) |case| {
        const out = try boundedRejectedArguments(alloc, case.raw, null, 9999);
        defer alloc.free(out);
        try std.testing.expect(out.len <= max_rejected_placeholder_bytes);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, out));
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
        defer parsed.deinit();
        if (case.expected_path) |expected| {
            try std.testing.expectEqualStrings(expected, parsed.value.object.get("path").?.string);
        } else {
            try std.testing.expect(parsed.value.object.get("path") == null);
        }
        try std.testing.expectEqual(@as(i64, 9999), parsed.value.object.get("original_bytes").?.integer);
    }

    // Toolbox wrapping drops path if needed, and falls back to plain inner when run itself overflows 1024 B.
    const long_run = text_utils.repeat("r", 950);
    const wrapped_huge_run = try boundedRejectedArguments(alloc, "{\"path\":\"x.txt\"}", long_run, 42);
    defer alloc.free(wrapped_huge_run);
    try std.testing.expect(wrapped_huge_run.len <= max_rejected_placeholder_bytes);
    try std.testing.expect(std.mem.find(u8, wrapped_huge_run, "\"run\"") == null);

    const medium_run = text_utils.repeat("r", 480);
    const wrapped_med_run = try boundedRejectedArguments(alloc, "{\"path\":\"" ++ fit_path ++ "\"}", medium_run, 42);
    defer alloc.free(wrapped_med_run);
    try std.testing.expect(wrapped_med_run.len <= max_rejected_placeholder_bytes);
    try std.testing.expect(std.mem.find(u8, wrapped_med_run, "\"run\":") != null);
    try std.testing.expect(std.mem.find(u8, wrapped_med_run, "\"path\":") == null);

    const Sweep = struct {
        fn run(a: Allocator) !void {
            const out = try boundedRejectedArguments(a, "{\"nested\":[1,2],\"path\":\"a.txt\"}", "write_file", 123);
            a.free(out);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});

    // Malformed JSON, escaped path values, and nested "path" keys stay bounded and valid.
    const malformed_inputs = [_][]const u8{
        "",
        "{",
        "{\"path\":\"unterminated",
        "{\"path\":",
        "[1,2,3]",
        "{\"a\":\"\\uDEAD\"}",
        "\"just a string\"",
    };
    for (malformed_inputs) |bad| {
        const out = try boundedRejectedArguments(alloc, bad, null, bad.len);
        defer alloc.free(out);
        try std.testing.expect(out.len <= max_rejected_placeholder_bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        try std.testing.expect(parsed.value.object.get("path") == null);
        try std.testing.expect(parsed.value.object.get("omitted").?.bool);
    }

    const nested_out = try boundedRejectedArguments(
        alloc,
        "{\"nested\":{\"path\":\"inner.txt\"},\"arr\":[{\"path\":\"arr.txt\"}]}",
        null,
        60,
    );
    defer alloc.free(nested_out);
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, nested_out, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("path") == null);
    }

    const escaped_out = try boundedRejectedArguments(alloc, "{\"path\":\"dir\\\\a\\\"b\\nc.txt\"}", null, 30);
    defer alloc.free(escaped_out);
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, escaped_out, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("dir\\a\"b\nc.txt", parsed.value.object.get("path").?.string);
    }
}

const bounded_rejected_arguments_fuzz_bytes = 2048;

test "boundedRejectedArguments stays bounded and valid JSON for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzBoundedRejectedArguments, .{
        .corpus = &(fuzz_seed.slices(.{
            "",
            "{",
            "{\"path\":\"notes.txt\",\"content\":\"x\"}",
            "{\"nested\":{\"path\":\"inner.txt\"},\"pa\\u0074h\":\"outer.txt\"}",
            "{\"path\":\"dir\\\\\\\"a\\nb\"}",
        }) ++ @import("fuzz_corpus").bounded_rejected_arguments.*),
    });
}

test "every saved input of the bounded_rejected_arguments fuzz target is a valid slice" {
    const fuzz_seed = @import("fuzz_seed");
    const saved = @import("fuzz_corpus").bounded_rejected_arguments;
    try fuzz_seed.expectSavedSlicesWithin(saved, bounded_rejected_arguments_fuzz_bytes);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzBoundedRejectedArguments, saved);
}

fn fuzzBoundedRejectedArguments(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [bounded_rejected_arguments_fuzz_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input_buffer));
    const raw = input_buffer[0..len];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run_names = [_]?[]const u8{ null, "write_file", text_utils.repeat("r", 950) };
    for (run_names) |run_name| {
        const out = try boundedRejectedArguments(arena, raw, run_name, raw.len);
        try std.testing.expect(out.len <= max_rejected_placeholder_bytes);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{});
        try std.testing.expect(parsed == .object);
        const inner = if (parsed.object.get("arguments")) |args| blk: {
            try std.testing.expect(args == .object);
            break :blk args.object;
        } else parsed.object;
        try std.testing.expect(inner.get("omitted").?.bool);
        try std.testing.expectEqual(@as(i64, @intCast(raw.len)), inner.get("original_bytes").?.integer);
    }

    if (std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})) |orig| {
        const out = try boundedRejectedArguments(arena, raw, null, raw.len);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out, .{});
        if (orig == .object) {
            if (orig.object.get("path")) |orig_path| {
                if (orig_path == .string) {
                    var check_buf: [max_rejected_placeholder_path_json_bytes]u8 = undefined;
                    var w = std.Io.Writer.fixed(&check_buf);
                    if (text_utils.writeJsonCompact(orig_path.string, &w)) |_| {
                        if (parsed.object.get("path")) |kept| {
                            try std.testing.expect(kept == .string);
                        }
                    } else |_| {
                        try std.testing.expect(parsed.object.get("path") == null);
                    }
                } else {
                    try std.testing.expect(parsed.object.get("path") == null);
                }
            }
        } else {
            try std.testing.expect(parsed.object.get("path") == null);
        }
    } else |_| {}
}
