const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const domain = @import("domain.zig");
const durable_model = @import("../shared/durable_model.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const types = @import("../shared/types.zig");
const profiles = @import("../profiles/profiles.zig");
const reports = @import("reports.zig");
const child_state = @import("child_state.zig");
const model_score = @import("model_score.zig");
const tool_projection = @import("../tooling/tool_projection.zig");

const Allocator = std.mem.Allocator;

const max_error_code_bytes: usize = 64;

/// Catalog candidates surfaced for ambiguous or unknown model overrides.
pub const max_model_match_candidates: usize = 4;

/// Outcome of matching a requested model override against the cached catalog.
/// Returned slices are allocated from the allocator passed to
/// `matchCatalogModel`; the caller owns them.
pub const ModelCatalogMatch = union(enum) {
    /// No catalog entries were available; the override passes through unchanged.
    no_catalog,
    /// Exactly one catalog entry is the best match.
    matched: []const u8,
    /// Several entries tie as the best confident match.
    ambiguous: []const []const u8,
    /// No confident match; carries close but inconclusive entries (may be empty).
    unknown: []const []const u8,
};

/// Matches a model override against catalog IDs using the same scoring as
/// interactive `/model` selection. Exact (case-insensitive) IDs and unique
/// confident matches resolve; confident ties and weak matches do not.
pub fn matchCatalogModel(
    alloc: Allocator,
    ids: []const []const u8,
    query: []const u8,
) Allocator.Error!ModelCatalogMatch {
    if (ids.len == 0) return .no_catalog;
    for (ids) |id| {
        if (std.ascii.eqlIgnoreCase(id, query)) {
            return .{ .matched = try alloc.dupe(u8, id) };
        }
    }
    // Confident matches contain the query verbatim (case-insensitive). Every
    // fuzzyModelScore band that may resolve (prefix, substring, suffix after
    // the provider slash) requires substring membership, while its weaker
    // token and subsequence bands can reach the same numeric scores without
    // it, so a score threshold alone would let scrambled paraphrases resolve.
    var confident_best: i32 = 0;
    var confident_count: usize = 0;
    var confident_id: ?[]const u8 = null;
    var weak_best: i32 = 0;
    for (ids) |id| {
        const score = model_score.fuzzyModelScore(id, query);
        if (containsIgnoreCase(id, query)) {
            if (confident_id == null or score > confident_best) {
                confident_best = score;
                confident_count = 1;
                confident_id = id;
            } else if (score == confident_best) {
                confident_count += 1;
            }
        } else if (score > weak_best) {
            weak_best = score;
        }
    }
    if (confident_id) |id| {
        if (confident_count == 1) return .{ .matched = try alloc.dupe(u8, id) };
        return .{ .ambiguous = try collectScoredMatches(alloc, ids, query, confident_best, true) };
    }
    if (weak_best == 0) return .{ .unknown = &.{} };
    return .{ .unknown = try collectScoredMatches(alloc, ids, query, weak_best, false) };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Collects up to `max_model_match_candidates` IDs at the target score,
/// optionally restricted to substring matches. Returned slices are owned by
/// the caller.
fn collectScoredMatches(
    alloc: Allocator,
    ids: []const []const u8,
    query: []const u8,
    target_score: i32,
    require_substring: bool,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }
    for (ids) |id| {
        if (out.items.len == max_model_match_candidates) break;
        if (require_substring and !containsIgnoreCase(id, query)) continue;
        if (model_score.fuzzyModelScore(id, query) != target_score) continue;
        try out.append(alloc, try alloc.dupe(u8, id));
    }
    return out.toOwnedSlice(alloc);
}

pub const Action = enum { message, wait, status, stop, close, approve, deny };

/// The name a subagent gives its own parent in `message{agent}`. No child
/// can be named it.
pub const parent_agent = "parent";
pub const max_message_bytes = domain.max_message_bytes;

pub const MessageInput = struct {
    agent: []const u8,
    instructions: ?[]const u8 = null,
    message: []const u8,
    report: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    profile: ?[]const u8 = null,
};
const CloseInput = struct {
    agent: ?[]const u8 = null,
    agents: ?[]const []const u8 = null,
};

pub const CloseRequest = union(enum) {
    one: []u8,
    many: [][]u8,
};

pub const RequestInput = union(Action) {
    message: MessageInput,
    wait,
    status: struct { agent: ?[]const u8 = null },
    stop: struct { agent: []const u8 },
    close: CloseInput,
    approve: struct { agent: []const u8 },
    deny: struct { agent: []const u8, message: ?[]const u8 = null },
};

/// Creation-time overrides carried by a request. Model and effort default to
/// the profile's, then the parent's; without a profile the child gets the
/// parent's tools and settings.
/// Overrides apply only when a child session is created.
pub const Override = struct {
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    profile: ?[]const u8 = null,

    pub fn present(self: Override) bool {
        return self.model != null or self.effort != null or self.profile != null;
    }
};

pub const Request = union(Action) {
    /// Starts a subagent, or sends one a message. Returns at once; the
    /// subagent reports back on its own.
    message: struct {
        agent: []u8,
        instructions: ?[]u8 = null,
        message: []u8,
        /// When the subagent reports back on its own; null keeps its rule.
        report: ?reports.Rule = null,
        model: ?[]u8 = null,
        effort: ?types.ReasoningEffort = null,
        profile: ?[]u8 = null,
    },
    /// Waits until a report or a message arrives.
    wait,
    /// Lists the caller's subagents, or one of them.
    status: struct { agent: ?[]u8 = null },
    /// Ends a subagent's running turn and drops what waits for it.
    stop: struct { agent: []u8 },
    /// Stops one or several subagents and removes them for good, with their conversations.
    close: CloseRequest,
    /// Allows the approval request the subagent waits on, once.
    approve: struct { agent: []u8 },
    /// Refuses the approval request the subagent waits on; `message` tells it why.
    deny: struct { agent: []u8, message: ?[]u8 = null },

    pub fn deinit(self: *Request, alloc: Allocator) void {
        switch (self.*) {
            .message => |value| {
                alloc.free(value.agent);
                if (value.instructions) |instructions| alloc.free(instructions);
                alloc.free(value.message);
                if (value.model) |model| alloc.free(model);
                if (value.profile) |profile| alloc.free(profile);
            },
            .wait => {},
            .status => |value| if (value.agent) |agent| alloc.free(agent),
            .stop => |value| alloc.free(value.agent),
            .close => |value| switch (value) {
                .one => |agent| alloc.free(agent),
                .many => |agents| {
                    for (agents) |agent| alloc.free(agent);
                    alloc.free(agents);
                },
            },
            .approve => |value| alloc.free(value.agent),
            .deny => |value| {
                alloc.free(value.agent);
                if (value.message) |message| alloc.free(message);
            },
        }
        self.* = undefined;
    }

    pub fn action(self: Request) Action {
        return std.meta.activeTag(self);
    }

    pub fn agentName(self: Request) ?[]const u8 {
        return switch (self) {
            .message => |value| value.agent,
            .wait => null,
            .status => |value| value.agent,
            .stop => |value| value.agent,
            .close => |value| switch (value) {
                .one => |agent| agent,
                .many => null,
            },
            .approve => |value| value.agent,
            .deny => |value| value.agent,
        };
    }

    /// Whether the request messages the caller's own parent.
    pub fn toParent(self: Request) bool {
        return self == .message and std.mem.eql(u8, self.message.agent, parent_agent);
    }

    /// Borrows from the request; the request must outlive the returned value.
    pub fn override(self: Request) Override {
        return switch (self) {
            .message => |value| .{ .model = value.model, .effort = value.effort, .profile = value.profile },
            .wait, .status, .stop, .close, .approve, .deny => .{},
        };
    }
};

pub const ValidationError = error{
    OutOfMemory,
    InvalidAgent,
    /// `close` with `agents: []` or without `agent`/`agents`.
    EmptyAgentList,
    /// `close` with `agents` longer than `child_state.max_children`.
    TooManyAgents,
    /// `stop`, `close`, `approve` or `deny` named "parent", which is no subagent of the caller's.
    InvalidParentTarget,
    InvalidInstructions,
    InvalidMessage,
    InvalidReport,
    InvalidModel,
    InvalidEffort,
    InvalidProfile,
    /// A message to the parent names only the message.
    InvalidParentMessage,
};

pub fn validateRequest(
    alloc: Allocator,
    input: RequestInput,
) ValidationError!Request {
    return switch (input) {
        .message => |value| blk: {
            if (!domain.validAgentName(value.agent)) return error.InvalidAgent;
            if (std.mem.eql(u8, value.agent, parent_agent) and (value.instructions != null or value.report != null or
                value.model != null or value.effort != null or value.profile != null))
            {
                return error.InvalidParentMessage;
            }
            if (value.instructions) |instructions| {
                if (instructions.len == 0 or
                    !domain.validInstructions(instructions))
                {
                    return error.InvalidInstructions;
                }
            }
            try validateText(value.message, domain.max_message_bytes, error.InvalidMessage);
            const report: ?reports.Rule = if (value.report) |raw|
                std.meta.stringToEnum(reports.Rule, raw) orelse return error.InvalidReport
            else
                null;
            const effort = try validateOverrideText(value.model, value.effort);
            try validateProfile(value.profile);
            const agent = try alloc.dupe(u8, value.agent);
            errdefer alloc.free(agent);
            const instructions = if (value.instructions) |instructions|
                try alloc.dupe(u8, instructions)
            else
                null;
            errdefer if (instructions) |owned| alloc.free(owned);
            const message = try alloc.dupe(u8, value.message);
            errdefer alloc.free(message);
            const model = try dupeOptional(alloc, value.model);
            errdefer if (model) |owned| alloc.free(owned);
            break :blk .{ .message = .{
                .agent = agent,
                .instructions = instructions,
                .message = message,
                .report = report,
                .model = model,
                .effort = effort,
                .profile = try dupeOptional(alloc, value.profile),
            } };
        },
        .wait => .wait,
        .status => |value| blk: {
            if (value.agent) |agent| if (!domain.validAgentName(agent)) return error.InvalidAgent;
            break :blk .{ .status = .{ .agent = try dupeOptional(alloc, value.agent) } };
        },
        .stop => |value| blk: {
            if (!domain.validAgentName(value.agent)) return error.InvalidAgent;
            if (std.mem.eql(u8, value.agent, parent_agent)) return error.InvalidParentTarget;
            break :blk .{ .stop = .{ .agent = try alloc.dupe(u8, value.agent) } };
        },
        .close => |value| blk: {
            if (value.agent != null and value.agents != null) return error.InvalidAgent;
            if (value.agents) |raw_agents| {
                break :blk .{ .close = .{ .many = try validateUniqueCloseAgents(alloc, raw_agents) } };
            }
            const agent = value.agent orelse return error.EmptyAgentList;
            try validateChildTarget(agent);
            break :blk .{ .close = .{ .one = try alloc.dupe(u8, agent) } };
        },
        .approve => |value| blk: {
            if (!domain.validAgentName(value.agent)) return error.InvalidAgent;
            if (std.mem.eql(u8, value.agent, parent_agent)) return error.InvalidParentTarget;
            break :blk .{ .approve = .{ .agent = try alloc.dupe(u8, value.agent) } };
        },
        .deny => |value| blk: {
            if (!domain.validAgentName(value.agent)) return error.InvalidAgent;
            if (std.mem.eql(u8, value.agent, parent_agent)) return error.InvalidParentTarget;
            if (value.message) |message| try validateText(message, domain.max_message_bytes, error.InvalidMessage);
            const agent = try alloc.dupe(u8, value.agent);
            errdefer alloc.free(agent);
            break :blk .{ .deny = .{
                .agent = agent,
                .message = try dupeOptional(alloc, value.message),
            } };
        },
    };
}

/// Validates override text without allocating. Returns the parsed effort.
fn validateOverrideText(
    model: ?[]const u8,
    effort: ?[]const u8,
) ValidationError!?types.ReasoningEffort {
    // The child saves its model, so it is held to the saved model rule here, before any child session exists.
    if (model) |raw| durable_model.validate(raw) catch return error.InvalidModel;
    if (effort) |raw| {
        return types.ReasoningEffort.parse(raw) orelse error.InvalidEffort;
    }
    return null;
}

fn validateProfile(profile: ?[]const u8) ValidationError!void {
    if (profile) |name| if (!profiles.validName(name)) return error.InvalidProfile;
}

fn validateChildTarget(agent: []const u8) ValidationError!void {
    if (!domain.validAgentName(agent)) return error.InvalidAgent;
    if (std.mem.eql(u8, agent, parent_agent)) return error.InvalidParentTarget;
}

fn validateUniqueCloseAgents(alloc: Allocator, raw_agents: []const []const u8) ValidationError![][]u8 {
    if (raw_agents.len == 0) return error.EmptyAgentList;
    if (raw_agents.len > child_state.max_children) return error.TooManyAgents;
    var unique: std.ArrayList([]u8) = .empty;
    errdefer {
        for (unique.items) |item| alloc.free(item);
        unique.deinit(alloc);
    }
    for (raw_agents) |agent| {
        try validateChildTarget(agent);
        if (tool_projection.containsName(@ptrCast(unique.items), agent)) continue;
        const copy = try alloc.dupe(u8, agent);
        errdefer alloc.free(copy);
        try unique.append(alloc, copy);
    }
    return try unique.toOwnedSlice(alloc);
}

/// Returns an owned copy the caller frees, or null. Never fails on null.
fn dupeOptional(alloc: Allocator, value: ?[]const u8) ValidationError!?[]u8 {
    return if (value) |raw| try alloc.dupe(u8, raw) else null;
}

fn validateText(
    value: []const u8,
    max_bytes: usize,
    invalid: ValidationError,
) ValidationError!void {
    if (value.len == 0 or value.len > max_bytes or
        !std.unicode.utf8ValidateSlice(value) or
        std.mem.findScalar(u8, value, 0) != null)
    {
        return invalid;
    }
}

pub const Kind = enum { one_off, persistent };
pub const Phase = @import("child_state.zig").Phase;
pub const Snapshot = struct {
    kind: Kind,
    phase: Phase,
};

pub const RejectCode = enum {
    child_unavailable,
    child_busy,
    child_not_persistent,
};

pub const Plan = union(enum) {
    create_persistent,
    continue_persistent,
    /// The child is working: the message joins its turn, or waits for its
    /// next one.
    steer_persistent,
    reject: RejectCode,
};

/// What a `message` to an agent with `snapshot`, or none, does. A one-off
/// child from an older session can still be listed but takes no messages.
pub fn plan(request: Request, snapshot: ?Snapshot) Plan {
    std.debug.assert(request == .message);
    const child = snapshot orelse return .create_persistent;
    return switch (child.kind) {
        .one_off => .{ .reject = .child_not_persistent },
        .persistent => switch (child.phase) {
            .idle, .interrupted => .continue_persistent,
            .running, .awaiting_approval => if (request.message.instructions != null)
                .{ .reject = .child_busy }
            else
                .steer_persistent,
            .finished => .{ .reject = .child_unavailable },
        },
    };
}

pub fn requestFingerprint(request: Request) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.request.v1\x00");
    hash.update(@tagName(request.action()));
    hash.update("\x00");
    switch (request) {
        .wait, .status, .stop, .close, .approve, .deny => return hash.finalResult(),
        .message => |value| {
            hash.update(value.agent);
            hash.update("\x00");
            if (value.instructions) |instructions| {
                hash.update("\x01");
                hash.update(instructions);
            } else {
                hash.update("\x00");
            }
            hash.update("\x00");
            hash.update(value.message);
        },
    }
    // Overrides extend the identity only when present so that override-less
    // requests keep their pre-override fingerprints in persisted registries.
    // The leading NUL is unambiguous: validated request text never contains
    // NUL, so the override section cannot be confused with task or message
    // content.
    const override = request.override();
    if (override.present()) {
        hash.update("\x00\x01");
        if (override.model) |model| {
            hash.update("\x01");
            hash.update(model);
        } else {
            hash.update("\x00");
        }
        hash.update("\x00");
        if (override.effort) |effort| {
            hash.update("\x01");
            hash.update(effort.label());
        } else {
            hash.update("\x00");
        }
        // A profile adds its own section, so a request without one keeps the
        // fingerprint it had before profiles existed.
        if (override.profile) |profile| {
            hash.update("\x00\x02");
            hash.update(profile);
        }
    }
    // A report rule adds its own section, as a profile does.
    if (request.message.report) |rule| {
        hash.update("\x00\x03");
        hash.update(@tagName(rule));
    }
    return hash.finalResult();
}

pub const Result = struct {
    ok: bool,
    pending: bool = false,
    result: ?[]const u8 = null,
    error_code: ?[]const u8 = null,
    delivery: ?types.SteeringDelivery = null,
    /// The subagents a call that concerns them all was about: those a
    /// `wait` waited for, or those a `status` that names none listed, so
    /// its row can name them, live and after a resume.
    subagents: ?[]const []const u8 = null,
};

/// What an answer says of a subagent whose report rule is never: only a
/// failure reports back (`reports.reportable`), so no answer promises a
/// report on success (FXC-4563).
pub const never_reports = "Its report rule is never, so only a failure reports back";

/// A message's answer once the subagent's running turn has it, under the
/// subagent's report `rule`.
pub fn feedbackResult(delivery: types.SteeringDelivery, rule: reports.Rule) Result {
    return .{
        .ok = delivery != .not_applied,
        .delivery = delivery,
        .result = switch (delivery) {
            .queued => if (rule == .never)
                "Sent into the subagent's running turn. " ++ never_reports ++ "."
            else
                "Sent into the subagent's running turn. Its report arrives on its own when its work ends.",
            .applied => "The subagent took the message into its running turn. This is not its report.",
            .not_applied => "The message was not taken in before the subagent stopped.",
        },
        .error_code = if (delivery == .not_applied) "feedback_not_applied" else null,
    };
}

pub fn encodeResultAlloc(alloc: Allocator, result: Result) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // An allocating writer fails only when it cannot grow.
    encodeResultWriter(&out.writer, result) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encodeResultWriter(writer: *std.Io.Writer, result: Result) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "{{\"ok\":{s},\"result\":", .{
        if (result.ok) "true" else "false",
    });
    try writeOptionalString(writer, result.result);
    try writer.writeAll(",\"error_code\":");
    try writeOptionalString(
        writer,
        if (result.error_code) |code| code[0..@min(code.len, max_error_code_bytes)] else null,
    );
    if (result.pending) try writer.writeAll(",\"pending\":true");
    if (result.delivery) |delivery| try fmt_rt.print(writer, ",\"delivery\":\"{s}\"", .{@tagName(delivery)});
    if (result.subagents) |names| if (names.len > 0) {
        try writer.writeAll(",\"subagents\":[");
        for (names, 0..) |name, index| {
            if (index > 0) try writer.writeByte(',');
            try text_utils.writeJsonCompact(name, writer);
        }
        try writer.writeByte(']');
    };
    try writer.writeByte('}');
}

fn writeOptionalString(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |text| {
        try text_utils.writeJsonCompact(text, writer);
    } else {
        try writer.writeAll("null");
    }
}

test "minimal request validation owns each action's intent" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 7), @typeInfo(Action).@"enum".field_names.len);
    var wait = try validateRequest(alloc, .wait);
    defer wait.deinit(alloc);
    try std.testing.expectEqual(Action.wait, wait.action());
    var status = try validateRequest(alloc, .{ .status = .{} });
    defer status.deinit(alloc);
    try std.testing.expect(status.agentName() == null);
    var stop = try validateRequest(alloc, .{ .stop = .{ .agent = "reviewer" } });
    defer stop.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", stop.agentName().?);
    try std.testing.expectError(error.InvalidParentTarget, validateRequest(alloc, .{ .stop = .{ .agent = "parent" } }));
    var close = try validateRequest(alloc, .{ .close = .{ .agent = "reviewer" } });
    defer close.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", close.agentName().?);
    try std.testing.expectError(error.InvalidParentTarget, validateRequest(alloc, .{ .close = .{ .agent = "parent" } }));
    try std.testing.expectError(error.EmptyAgentList, validateRequest(alloc, .{ .close = .{ .agents = &.{} } }));
    try std.testing.expectError(error.InvalidAgent, validateRequest(alloc, .{ .close = .{ .agent = "a", .agents = &.{"b"} } }));
    try std.testing.expectError(error.InvalidParentTarget, validateRequest(alloc, .{ .close = .{ .agents = &.{ "alpha", "parent" } } }));
    var batch = try validateRequest(alloc, .{ .close = .{ .agents = &.{ "alpha", "beta", "alpha" } } });
    defer batch.deinit(alloc);
    try std.testing.expect(batch.agentName() == null);
    try std.testing.expectEqual(@as(usize, 2), batch.close.many.len);
    try std.testing.expectEqualStrings("alpha", batch.close.many[0]);
    try std.testing.expectEqualStrings("beta", batch.close.many[1]);
    try std.testing.expectError(error.InvalidAgent, validateRequest(alloc, .{ .status = .{ .agent = "Bad Name" } }));

    var message = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review strictly.",
        .message = "review this",
    } });
    defer message.deinit(alloc);
    try std.testing.expectEqual(Action.message, message.action());
    try std.testing.expectEqual(Plan.create_persistent, plan(message, null));
    try std.testing.expectEqualStrings(
        "Review strictly.",
        message.message.instructions.?,
    );
    try std.testing.expectError(
        error.InvalidInstructions,
        validateRequest(alloc, .{ .message = .{
            .agent = "reviewer",
            .instructions = "",
            .message = "review this",
        } }),
    );
}

test "validateRequest frees duplicated batch close names when list append fails" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        validateRequest(failing.allocator(), .{ .close = .{ .agents = &.{"alpha"} } }),
    );
}

test "a subagent request model of exactly the durable model bound is accepted" {
    const alloc = std.testing.allocator;
    const bound_model: [1024]u8 = @splat('m');
    var request = try validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = &bound_model } });
    defer request.deinit(alloc);
}

test "a subagent request model up to the durable model bound is accepted and a longer one is refused" {
    const alloc = std.testing.allocator;
    const accepted_model: [300]u8 = @splat('m');
    var request = try validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = &accepted_model } });
    defer request.deinit(alloc);
    const refused_model: [1025]u8 = @splat('m');
    try std.testing.expectError(error.InvalidModel, validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = &refused_model } }));
}

test "a subagent request model is held to the saved model rule, so a control byte or an untrimmed id is refused" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "x\r\ny", "x\ty", "x\x1by", "x\x7fy", " openai/gpt-5", "openai/gpt-5\n" }) |model| {
        std.testing.expectError(
            error.InvalidModel,
            validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = model } }),
        ) catch |err| {
            std.debug.print("model {f}\n", .{std.zig.fmtString(model)});
            return err;
        };
    }
    var request = try validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = "openai/gpt-5 mini" } });
    defer request.deinit(alloc);
}

test "an empty optional string is refused here, so only the decoder treats one as absent" {
    const alloc = std.testing.allocator;
    const plain: MessageInput = .{ .agent = "reviewer", .message = "review this" };
    var instructions = plain;
    instructions.instructions = "";
    try std.testing.expectError(error.InvalidInstructions, validateRequest(alloc, .{ .message = instructions }));
    var report = plain;
    report.report = "";
    try std.testing.expectError(error.InvalidReport, validateRequest(alloc, .{ .message = report }));
    var model = plain;
    model.model = "";
    try std.testing.expectError(error.InvalidModel, validateRequest(alloc, .{ .message = model }));
    var effort = plain;
    effort.effort = "";
    try std.testing.expectError(error.InvalidEffort, validateRequest(alloc, .{ .message = effort }));
    var profile = plain;
    profile.profile = "";
    try std.testing.expectError(error.InvalidProfile, validateRequest(alloc, .{ .message = profile }));
    // The same holds for an agent: status takes one but does not need it, and
    // stop and close do need it, so none of the three accepts an empty one here.
    try std.testing.expectError(error.InvalidAgent, validateRequest(alloc, .{ .status = .{ .agent = "" } }));
    try std.testing.expectError(error.InvalidAgent, validateRequest(alloc, .{ .stop = .{ .agent = "" } }));
    try std.testing.expectError(error.InvalidAgent, validateRequest(alloc, .{ .close = .{ .agent = "" } }));
}

test "a message with no optional fields is planned on every path, and a present one is not" {
    const alloc = std.testing.allocator;
    var plain = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "next" } });
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.override().present());
    try std.testing.expectEqual(Plan.create_persistent, plan(plain, null));
    try std.testing.expectEqual(Plan.continue_persistent, plan(plain, .{ .kind = .persistent, .phase = .idle }));
    try std.testing.expectEqual(Plan.continue_persistent, plan(plain, .{ .kind = .persistent, .phase = .interrupted }));
    try std.testing.expectEqual(Plan.steer_persistent, plan(plain, .{ .kind = .persistent, .phase = .running }));
    try std.testing.expectEqual(Plan.steer_persistent, plan(plain, .{ .kind = .persistent, .phase = .awaiting_approval }));

    // What the decoder keeps out of a message that asked for nothing: a child
    // at work refuses instructions, and an existing child refuses an override
    // (`Runtime.admitManagedWork`).
    var instructed = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "next", .instructions = "Review strictly." } });
    defer instructed.deinit(alloc);
    try std.testing.expectEqual(Plan{ .reject = .child_busy }, plan(instructed, .{ .kind = .persistent, .phase = .running }));
    var routed = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "next", .model = "gpt-5.6-sol-fast" } });
    defer routed.deinit(alloc);
    try std.testing.expect(routed.override().present());
}

test "persistent instruction updates participate in operation identity" {
    const alloc = std.testing.allocator;
    var inherited = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "review this",
    } });
    defer inherited.deinit(alloc);
    var strict = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review strictly.",
        .message = "review this",
    } });
    defer strict.deinit(alloc);
    var security = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .instructions = "Review security.",
        .message = "review this",
    } });
    defer security.deinit(alloc);
    const inherited_fingerprint = requestFingerprint(inherited);
    const strict_fingerprint = requestFingerprint(strict);
    const security_fingerprint = requestFingerprint(security);
    try std.testing.expect(!std.mem.eql(
        u8,
        &inherited_fingerprint,
        &strict_fingerprint,
    ));
    try std.testing.expect(!std.mem.eql(
        u8,
        &strict_fingerprint,
        &security_fingerprint,
    ));
}

test "creation overrides validate and participate in operation identity" {
    const alloc = std.testing.allocator;
    var plain = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "review this" } });
    defer plain.deinit(alloc);
    var routed = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "review this",
        .model = "gpt-5.6-sol-fast",
        .effort = "medium",
    } });
    defer routed.deinit(alloc);
    try std.testing.expectEqualStrings("gpt-5.6-sol-fast", routed.message.model.?);
    try std.testing.expectEqualStrings("medium", routed.message.effort.?.label());
    try std.testing.expect(plain.override().present() == false);
    try std.testing.expect(routed.override().present());
    // A message without overrides or a report rule keeps the fingerprint
    // older sessions saved for it.
    const plain_digest = requestFingerprint(plain);
    const expected_plain = comptime blk: {
        @setEvalBranchQuota(100_000);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("fx.subagent.request.v1\x00");
        hash.update("message");
        hash.update("\x00");
        hash.update("reviewer");
        hash.update("\x00");
        hash.update("\x00");
        hash.update("\x00");
        hash.update("review this");
        break :blk hash.finalResult();
    };
    try std.testing.expectEqual(expected_plain, plain_digest);
    const routed_digest = requestFingerprint(routed);
    try std.testing.expect(!std.mem.eql(u8, &plain_digest, &routed_digest));

    var rerouted = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "review this",
        .effort = "high",
    } });
    defer rerouted.deinit(alloc);
    try std.testing.expect(rerouted.message.model == null);
    try std.testing.expectEqualStrings("high", rerouted.message.effort.?.label());

    try std.testing.expectError(
        error.InvalidModel,
        validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .model = "" } }),
    );
    try std.testing.expectError(
        error.InvalidEffort,
        validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "t", .effort = "not an effort!" } }),
    );
}

test "a report rule validates and changes the fingerprint only when present" {
    const alloc = std.testing.allocator;
    var plain = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "go" } });
    defer plain.deinit(alloc);
    var every = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "go", .report = "every_turn" } });
    defer every.deinit(alloc);
    try std.testing.expect(plain.message.report == null);
    try std.testing.expectEqual(reports.Rule.every_turn, every.message.report.?);
    try std.testing.expect(!std.mem.eql(u8, &requestFingerprint(plain), &requestFingerprint(every)));
    try std.testing.expectError(error.InvalidReport, validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "go", .report = "sometimes" } }));
}

test "a message to the parent names only the message" {
    const alloc = std.testing.allocator;
    var up = try validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "found it" } });
    defer up.deinit(alloc);
    try std.testing.expect(up.toParent());
    try std.testing.expectError(error.InvalidParentMessage, validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "x", .report = "never" } }));
    try std.testing.expectError(error.InvalidParentMessage, validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "x", .instructions = "Be brief." } }));
    var down = try validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "x" } });
    defer down.deinit(alloc);
    try std.testing.expect(!down.toParent());
}

test "model override catalog matching resolves, rejects, and suggests" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{
        "anthropic/claude-fable-5.1",
        "openai/gpt-5.6-terra",
        "openai/gpt-5.6-terra-fast",
        "openai/gpt-6-astra",
    };

    try std.testing.expectEqual(ModelCatalogMatch.no_catalog, try matchCatalogModel(alloc, &.{}, "terra"));

    const exact = try matchCatalogModel(alloc, &ids, "OpenAI/GPT-6-ASTRA");
    try std.testing.expectEqualStrings("openai/gpt-6-astra", exact.matched);
    alloc.free(exact.matched);

    const unique = try matchCatalogModel(alloc, &ids, "gpt-5.6-terra-fast");
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", unique.matched);
    alloc.free(unique.matched);

    const ambiguous = try matchCatalogModel(alloc, &ids, "terra");
    try std.testing.expectEqual(@as(usize, 2), ambiguous.ambiguous.len);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra", ambiguous.ambiguous[0]);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", ambiguous.ambiguous[1]);
    for (ambiguous.ambiguous) |item| alloc.free(item);
    alloc.free(ambiguous.ambiguous);

    const unknown = try matchCatalogModel(alloc, &ids, "skldjf");
    try std.testing.expectEqual(@as(usize, 0), unknown.unknown.len);
}

test "model override catalog matching never resolves token-only paraphrases" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "openai/gpt-5.6-terra-fast", "anthropic/claude-fable-5.1" };
    // Every query token appears in the target ID, but the query is not a
    // substring of it: token-band scores must not resolve silently.
    const result = try matchCatalogModel(alloc, &ids, "gpt 5.6 terra fast");
    try std.testing.expectEqual(@as(usize, 1), result.unknown.len);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", result.unknown[0]);
    for (result.unknown) |item| alloc.free(item);
    alloc.free(result.unknown);
}

test "model override catalog matching keeps weak matches as suggestions" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "openai/gpt-6-astra", "openai/gpt-5.6-terra" };
    // Subsequence-only scores never resolve silently; they become suggestions.
    const result = try matchCatalogModel(alloc, &ids, "ogpt");
    try std.testing.expectEqual(@as(usize, 2), result.unknown.len);
    try std.testing.expectEqualStrings("openai/gpt-6-astra", result.unknown[0]);
    for (result.unknown) |item| alloc.free(item);
    alloc.free(result.unknown);
}

test "persistent planning derives continuation steering and busy overlay changes" {
    const alloc = std.testing.allocator;
    var message = try validateRequest(alloc, .{ .message = .{
        .agent = "reviewer",
        .message = "continue",
    } });
    defer message.deinit(alloc);
    try std.testing.expectEqual(
        Plan.continue_persistent,
        plan(message, .{ .kind = .persistent, .phase = .idle }),
    );
    const busy = plan(message, .{ .kind = .persistent, .phase = .running });
    try std.testing.expect(busy == .steer_persistent);
    message.message.instructions = try alloc.dupe(u8, "new overlay");
    try std.testing.expectEqual(RejectCode.child_busy, plan(message, .{ .kind = .persistent, .phase = .running }).reject);
}

test "terminal result omits scheduler identities and phases" {
    const alloc = std.testing.allocator;
    const encoded = try encodeResultAlloc(alloc, .{
        .ok = true,
        .result = "review complete",
    });
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "\"result\":\"review complete\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded, "retryable") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "requested") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "cursor") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "operation_id") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "child_id") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "status") == null);
}

test "a result lists the subagents it concerns only when there are some" {
    const alloc = std.testing.allocator;
    const listed = try encodeResultAlloc(alloc, .{ .ok = true, .result = "done", .subagents = &.{ "reviewer", "a\"b" } });
    defer alloc.free(listed);
    try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"done\",\"error_code\":null,\"subagents\":[\"reviewer\",\"a\\\"b\"]}", listed);
    const empty = try encodeResultAlloc(alloc, .{ .ok = true, .result = "done", .subagents = &.{} });
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"done\",\"error_code\":null}", empty);
}

test "a subagent request's profile is checked and changes its fingerprint only when present" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidProfile, validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "review", .profile = "Bad Name" } }));
    var plain = try validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "review" } });
    defer plain.deinit(alloc);
    var profiled = try validateRequest(alloc, .{ .message = .{ .agent = "a", .message = "review", .profile = "reviewer" } });
    defer profiled.deinit(alloc);
    var named = try validateRequest(alloc, .{ .message = .{ .agent = "lead", .message = "go", .profile = "reviewer" } });
    defer named.deinit(alloc);
    try std.testing.expect(!plain.override().present());
    try std.testing.expectEqualStrings("reviewer", profiled.override().profile.?);
    try std.testing.expectEqualStrings("reviewer", named.override().profile.?);
    try std.testing.expect(!std.mem.eql(u8, &requestFingerprint(plain), &requestFingerprint(profiled)));
}

test "FXC-1882: encodeResultAlloc returns OutOfMemory instead of WriteFailed on writer OOM" {
    const alloc = testing_allocator.no_resize;
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (encodeResultAlloc(failing.allocator(), .{
            .ok = true,
            .result = "done",
            .error_code = "none",
            .pending = true,
            .delivery = .queued,
            .subagents = &.{ "alpha", "beta" },
        })) |encoded| {
            alloc.free(encoded);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}
