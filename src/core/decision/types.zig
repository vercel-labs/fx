//! Core types for fx's first-class Decision Model abstraction.
//!
//! Models the AI SDK Decisions pattern: one shared `State` (text, JSON, or
//! ordered multimodal parts) evaluated against one or more typed `Question`s
//! (`choice`, `score`, `box`, `boolean`) to produce keyed `Answer`s with
//! optional probability distributions, rounding metadata, and token usage.
//!
//! Follows fx's `Provider` vtable idiom (`stream_provider.Provider`,
//! `auto_classifier.Provider`) so concrete transports plug into
//! `provider_set.Bundle`.

const std = @import("std");
const shared_types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// Default per-call deadline in milliseconds (R2.3).
pub const default_timeout_ms: u32 = 30_000;

/// Maximum decimal places a provider may declare in `Rounding`.
pub const max_rounding_decimals: u8 = 15;

pub const Usage = shared_types.Usage;

/// Total tokens when both input and output counts are known, or null otherwise.
pub fn totalTokens(usage: Usage) ?u64 {
    const input = usage.input_tokens orelse return null;
    const output = usage.output_tokens orelse return null;
    return std.math.add(u64, input, output) catch std.math.maxInt(u64);
}

pub const QuestionType = enum {
    choice,
    score,
    box,
    boolean,
};

pub const QuestionTypeSet = std.EnumSet(QuestionType);

pub const all_question_types: QuestionTypeSet = .full;
pub const choice_score_boolean_types: QuestionTypeSet = QuestionTypeSet.initMany(&.{
    .choice,
    .score,
    .boolean,
});

pub const FileData = union(enum) {
    bytes: []const u8,
    base64: []const u8,
    url: []const u8,
};

pub const FilePart = struct {
    media_type: []const u8,
    data: FileData,
};

pub const StatePart = union(enum) {
    text: []const u8,
    /// Pre-serialized JSON value.
    json: []const u8,
    file: FilePart,
};

/// Shared input state evaluated by every question in a `Request`.
pub const State = union(enum) {
    text: []const u8,
    /// Pre-serialized JSON object or value.
    json: []const u8,
    parts: []const StatePart,
};

pub const ChoiceCriterion = struct {
    key: []const u8,
    description: ?[]const u8 = null,
};

pub const ChoiceQuestion = struct {
    instructions: ?[]const u8 = null,
    /// Non-empty map of option keys to optional descriptions.
    criteria: []const ChoiceCriterion,
};

pub const ScoreQuestion = struct {
    instructions: ?[]const u8 = null,
    /// Non-empty ordered level descriptions, indexed `0..criteria.len - 1`.
    criteria: []const ?[]const u8,
};

pub const BoxQuestion = struct {
    instructions: ?[]const u8 = null,
};

pub const BooleanCriteria = struct {
    true_description: ?[]const u8 = null,
    false_description: ?[]const u8 = null,
};

pub const BooleanQuestion = struct {
    instructions: ?[]const u8 = null,
    /// When `instructions` is omitted or empty, at least one of
    /// `true_description` or `false_description` must be present.
    criteria: ?BooleanCriteria = null,
};

pub const Question = union(enum) {
    choice: ChoiceQuestion,
    score: ScoreQuestion,
    box: BoxQuestion,
    boolean: BooleanQuestion,

    pub fn kind(self: Question) QuestionType {
        return switch (self) {
            .choice => .choice,
            .score => .score,
            .box => .box,
            .boolean => .boolean,
        };
    }
};

pub const NamedQuestion = struct {
    id: []const u8,
    question: Question,
};

pub const ChoiceProbability = struct {
    key: []const u8,
    probability: f64,
};

pub const ChoiceAnswer = struct {
    choice: []const u8,
    /// Optional full distribution over every option in the question's criteria.
    probabilities: ?[]const ChoiceProbability = null,

    /// Returns the probability of the selected `choice` when a distribution
    /// was supplied, or null otherwise.
    pub fn selectedProbability(self: ChoiceAnswer) ?f64 {
        const dist = self.probabilities orelse return null;
        for (dist) |entry| {
            if (std.mem.eql(u8, entry.key, self.choice)) return entry.probability;
        }
        return null;
    }
};

pub const ScoreAnswer = struct {
    /// Fractional score in `[0, criteria.len - 1]`.
    score: f64,
    /// Optional distribution over zero-based level indices `0..criteria.len - 1`.
    probabilities: ?[]const f64 = null,
};

pub const BoxAnswer = struct {
    /// Normalized image edges in `[0, 1]` with `top <= bottom` and `left <= right`.
    top: f64,
    bottom: f64,
    left: f64,
    right: f64,
};

pub const BooleanAnswer = struct {
    /// Model-estimated P(true) in `[0, 1]`.
    probability: f64,
};

pub const Answer = union(enum) {
    choice: ChoiceAnswer,
    score: ScoreAnswer,
    box: BoxAnswer,
    boolean: BooleanAnswer,

    pub fn kind(self: Answer) QuestionType {
        return switch (self) {
            .choice => .choice,
            .score => .score,
            .box => .box,
            .boolean => .boolean,
        };
    }
};

pub const NamedAnswer = struct {
    id: []const u8,
    answer: Answer,
};

/// Rounding precision declared by providers that round probabilities or scores.
/// Valid values are `0..=15` (`max_rounding_decimals`).
pub const Rounding = struct {
    probability_decimals: ?u8 = null,
    score_decimals: ?u8 = null,
};

/// Borrowed runtime inputs for one provider-backed decision call, matching
/// `auto_classifier.ProviderInput`. Every referenced slice and pointer must
/// remain valid until `decide` returns.
pub const ProviderInput = struct {
    credential: []const u8 = "",
    credential_source: ?shared_types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    tenant: ?[]const u8 = null,
    endpoint: []const u8 = "",
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const Request = struct {
    /// Provider-scoped model identifier (for example `typesafe-ai/jev`,
    /// `gpt-6-luna`, or `gemini-decision-1`).
    model: []const u8,
    state: State,
    questions: []const NamedQuestion,
    timeout_ms: u32 = default_timeout_ms,
    /// Optional provider-specific JSON object forwarded to the transport adapter.
    provider_options_json: ?[]const u8 = null,
};

/// Successful decision response. Owns provider-backed storage released by `deinit`.
pub const Response = struct {
    answers: []const NamedAnswer,
    rounding: Rounding = .{},
    usage: Usage = .{},
    warnings: []const []const u8 = &.{},
    /// Optional provider-specific metadata JSON (for example provider confidence
    /// statistics or score legends).
    provider_metadata_json: ?[]const u8 = null,
    model_id: ?[]const u8 = null,
    deinit_ctx: ?*anyopaque = null,
    deinit_fn: ?*const fn (*anyopaque, Allocator) void = null,

    pub fn get(self: Response, question_id: []const u8) ?Answer {
        for (self.answers) |entry| {
            if (std.mem.eql(u8, entry.id, question_id)) return entry.answer;
        }
        return null;
    }

    pub fn deinit(self: *Response, alloc: Allocator) void {
        if (self.deinit_fn) |deinit_fn| {
            if (self.deinit_ctx) |ctx| deinit_fn(ctx, alloc);
        }
        self.* = undefined;
    }
};

/// Model refusal of one or more questions. Refusals are terminal and never retried.
pub const Refusal = struct {
    question_ids: []const []const u8,
    reason: ?[]const u8 = null,
    deinit_ctx: ?*anyopaque = null,
    deinit_fn: ?*const fn (*anyopaque, Allocator) void = null,

    pub fn deinit(self: *Refusal, alloc: Allocator) void {
        if (self.deinit_fn) |deinit_fn| {
            if (self.deinit_ctx) |ctx| deinit_fn(ctx, alloc);
        }
        self.* = undefined;
    }
};

pub const FailureKind = enum {
    invalid_request,
    unsupported_model,
    unsupported_question_type,
    invalid_response,
    unconfigured,
    cancelled,
    timed_out,
    transient,
    permanent,
};

pub const Failure = struct {
    kind: FailureKind,
    /// Static diagnostic label for logs and traces.
    detail: []const u8 = "",
};

pub const Outcome = union(enum) {
    ok: Response,
    refused: Refusal,
    failed: Failure,

    pub fn deinit(self: *Outcome, alloc: Allocator) void {
        switch (self.*) {
            .ok => |*response| response.deinit(alloc),
            .refused => |*refusal| refusal.deinit(alloc),
            .failed => {},
        }
        self.* = undefined;
    }
};

pub const DecideFn = *const fn (
    context: ?*anyopaque,
    alloc: Allocator,
    input: ProviderInput,
    request: Request,
) Allocator.Error!Outcome;

pub const SupportedQuestionTypesFn = *const fn (
    context: ?*anyopaque,
    model: []const u8,
) QuestionTypeSet;

pub const AcceptsModelFn = *const fn (
    context: ?*anyopaque,
    model: []const u8,
) bool;

/// Registered Decision Model provider. Core owns request/response validation;
/// providers in `src/gateway/` and `src/builtins/gateway/` perform transport
/// and wire encoding, selected via `provider_set.Bundle`.
pub const Provider = struct {
    /// When set, context must remain valid until every in-flight `decide` returns.
    context: ?*anyopaque = null,
    decide_fn: DecideFn,
    /// Declares which question types `model` supports on this provider.
    /// When null, every question type is treated as supported.
    supported_question_types_fn: ?SupportedQuestionTypesFn = null,
    /// Whether `model` matches this provider's decision endpoint type.
    /// When null, any non-empty model string is accepted.
    accepts_model_fn: ?AcceptsModelFn = null,

    pub fn acceptsModel(self: Provider, model: []const u8) bool {
        const trimmed = std.mem.trim(u8, model, " \t\r\n");
        if (trimmed.len == 0) return false;
        const accepts = self.accepts_model_fn orelse return true;
        return accepts(self.context, trimmed);
    }

    pub fn supportedQuestionTypes(self: Provider, model: []const u8) QuestionTypeSet {
        const supported = self.supported_question_types_fn orelse return all_question_types;
        return supported(self.context, model);
    }

    pub fn supports(self: Provider, model: []const u8, question_type: QuestionType) bool {
        return self.supportedQuestionTypes(model).contains(question_type);
    }
};

fn unavailableDecide(
    _: ?*anyopaque,
    _: Allocator,
    _: ProviderInput,
    _: Request,
) Allocator.Error!Outcome {
    return .{ .failed = .{ .kind = .unconfigured, .detail = "decision provider unavailable" } };
}

pub const unavailable_provider = Provider{
    .decide_fn = unavailableDecide,
};

test "totalTokens is null unless both counts are known" {
    const unknown_both: Usage = .{};
    try std.testing.expectEqual(@as(?u64, null), totalTokens(unknown_both));

    const input_only: Usage = .{ .input_tokens = 120 };
    try std.testing.expectEqual(@as(?u64, null), totalTokens(input_only));

    const output_only: Usage = .{ .output_tokens = 40 };
    try std.testing.expectEqual(@as(?u64, null), totalTokens(output_only));

    const both: Usage = .{ .input_tokens = 120, .output_tokens = 40 };
    try std.testing.expectEqual(@as(?u64, 160), totalTokens(both));
}

test "ChoiceAnswer.selectedProbability looks up the chosen key" {
    const probs = [_]ChoiceProbability{
        .{ .key = "clear", .probability = 0.92 },
        .{ .key = "caution", .probability = 0.08 },
    };
    const answer: ChoiceAnswer = .{ .choice = "clear", .probabilities = &probs };
    try std.testing.expectApproxEqAbs(@as(f64, 0.92), answer.selectedProbability().?, 1e-9);

    const no_probs: ChoiceAnswer = .{ .choice = "clear" };
    try std.testing.expectEqual(@as(?f64, null), no_probs.selectedProbability());
}
