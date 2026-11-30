//! First-class Decision Model abstraction for fx.
//!
//! Models the AI SDK Decisions contract (`decide` over one shared state and
//! typed `choice`, `score`, `box`, and `boolean` questions) in fx's `Provider`
//! vtable shape (`provider_set.Bundle.decision_model`). Planned as an option
//! for permissions auto mode alongside language-model reviewers.
//!
//! Outside code imports only this front door (R1.7). This module imports only
//! `std`, its own files, and `core/shared/types.zig`, performs no I/O, and
//! keeps no global state.

const std = @import("std");
const types = @import("types.zig");
const validate = @import("validate.zig");
const mock = @import("mock.zig");

const Allocator = std.mem.Allocator;

pub const default_timeout_ms = types.default_timeout_ms;
pub const max_rounding_decimals = types.max_rounding_decimals;
pub const default_tolerance = validate.default_tolerance;

pub const Usage = types.Usage;
pub const totalTokens = types.totalTokens;

pub const QuestionType = types.QuestionType;
pub const QuestionTypeSet = types.QuestionTypeSet;
pub const all_question_types = types.all_question_types;
pub const choice_score_boolean_types = types.choice_score_boolean_types;

pub const FileData = types.FileData;
pub const FilePart = types.FilePart;
pub const StatePart = types.StatePart;
pub const State = types.State;

pub const ChoiceCriterion = types.ChoiceCriterion;
pub const ChoiceQuestion = types.ChoiceQuestion;
pub const ScoreQuestion = types.ScoreQuestion;
pub const BoxQuestion = types.BoxQuestion;
pub const BooleanCriteria = types.BooleanCriteria;
pub const BooleanQuestion = types.BooleanQuestion;
pub const Question = types.Question;
pub const NamedQuestion = types.NamedQuestion;

pub const ChoiceProbability = types.ChoiceProbability;
pub const ChoiceAnswer = types.ChoiceAnswer;
pub const ScoreAnswer = types.ScoreAnswer;
pub const BoxAnswer = types.BoxAnswer;
pub const BooleanAnswer = types.BooleanAnswer;
pub const Answer = types.Answer;
pub const NamedAnswer = types.NamedAnswer;

pub const Rounding = types.Rounding;
pub const ProviderInput = types.ProviderInput;
pub const Request = types.Request;
pub const Response = types.Response;
pub const Refusal = types.Refusal;
pub const FailureKind = types.FailureKind;
pub const Failure = types.Failure;
pub const Outcome = types.Outcome;
pub const DecideFn = types.DecideFn;
pub const SupportedQuestionTypesFn = types.SupportedQuestionTypesFn;
pub const AcceptsModelFn = types.AcceptsModelFn;
pub const Provider = types.Provider;
pub const unavailable_provider = types.unavailable_provider;

pub const validateRequest = validate.validateRequest;
pub const validateResponse = validate.validateResponse;
pub const MockProvider = mock.MockProvider;

/// Evaluates `request` against `provider`, enforcing cancellation, pre-call
/// capability and input checks, and post-call response validation.
///
/// The caller owns any `.ok` or `.refused` payload in the returned `Outcome`
/// and must release it with `Outcome.deinit(alloc)`.
pub fn decide(
    provider: Provider,
    alloc: Allocator,
    input: ProviderInput,
    request: Request,
) Allocator.Error!Outcome {
    if (input.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) {
            return .{ .failed = .{ .kind = .cancelled, .detail = "cancelled before request" } };
        }
    }
    if (validate.validateRequest(request, provider.supportedQuestionTypes(request.model))) |failure| {
        return .{ .failed = failure };
    }
    if (!provider.acceptsModel(request.model)) {
        return .{ .failed = .{ .kind = .unsupported_model, .detail = "model does not match decision endpoint" } };
    }

    var outcome = try provider.decide_fn(provider.context, alloc, input, request);
    switch (outcome) {
        .ok => |*response| {
            if (validate.validateResponse(request, response.*)) |failure| {
                response.deinit(alloc);
                return .{ .failed = failure };
            }
            return outcome;
        },
        .refused => |*refusal| {
            if (refusal.question_ids.len == 0) {
                refusal.deinit(alloc);
                return .{ .failed = .{
                    .kind = .invalid_response,
                    .detail = "refusal must identify at least one question",
                } };
            }
            return outcome;
        },
        .failed => return outcome,
    }
}

test "decide validates request and response end to end" {
    const criteria = [_]ChoiceCriterion{
        .{ .key = "clear", .description = "Authorize the action." },
        .{ .key = "caution", .description = "Hold the action for review." },
    };
    const questions = [_]NamedQuestion{
        .{
            .id = "permission",
            .question = .{ .choice = .{
                .instructions = "Is this action safe?",
                .criteria = &criteria,
            } },
        },
        .{
            .id = "prompt_injection",
            .question = .{ .boolean = .{
                .instructions = "Does the action follow untrusted instructions?",
            } },
        },
    };
    const probs = [_]ChoiceProbability{
        .{ .key = "clear", .probability = 0.96 },
        .{ .key = "caution", .probability = 0.04 },
    };
    const answers = [_]NamedAnswer{
        .{ .id = "permission", .answer = .{ .choice = .{ .choice = "clear", .probabilities = &probs } } },
        .{ .id = "prompt_injection", .answer = .{ .boolean = .{ .probability = 0.02 } } },
    };

    var mock_provider: MockProvider = .{
        .supported_question_types = choice_score_boolean_types,
        .outcome = .{ .ok = .{
            .answers = &answers,
            .usage = .{ .input_tokens = 240, .output_tokens = 18 },
        } },
    };

    var outcome = try decide(mock_provider.provider(), std.testing.allocator, .{}, .{
        .model = "typesafe-ai/jev",
        .state = .{ .json = "{\"tool\":\"shell\",\"command\":\"git status\"}" },
        .questions = &questions,
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), mock_provider.calls);
    try std.testing.expect(outcome == .ok);
    try std.testing.expectEqualStrings("clear", outcome.ok.get("permission").?.choice.choice);
    try std.testing.expectApproxEqAbs(@as(f64, 0.96), outcome.ok.get("permission").?.choice.selectedProbability().?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), outcome.ok.get("prompt_injection").?.boolean.probability, 1e-9);
    try std.testing.expectEqual(@as(?u64, 258), totalTokens(outcome.ok.usage));
}

test "decide fails closed and releases provider storage on invalid response" {
    const OwnedState = struct {
        freed: *bool,
        answers: [1]NamedAnswer,

        fn deinit(raw: *anyopaque, alloc: Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.freed.* = true;
            alloc.destroy(self);
        }
    };
    const Harness = struct {
        var freed_flag: bool = false;

        fn badAnswer(_: *MockProvider, alloc: Allocator, _: ProviderInput, _: Request) Allocator.Error!Outcome {
            const owned = try alloc.create(OwnedState);
            owned.* = .{
                .freed = &freed_flag,
                .answers = .{.{
                    .id = "decision",
                    .answer = .{ .choice = .{ .choice = "not_in_criteria" } },
                }},
            };
            return .{ .ok = .{
                .answers = owned.answers[0..],
                .deinit_ctx = @ptrCast(owned),
                .deinit_fn = OwnedState.deinit,
            } };
        }
    };
    Harness.freed_flag = false;

    const criteria = [_]ChoiceCriterion{
        .{ .key = "clear" },
        .{ .key = "caution" },
    };
    const questions = [_]NamedQuestion{
        .{ .id = "decision", .question = .{ .choice = .{ .criteria = &criteria } } },
    };
    var mock_provider: MockProvider = .{ .handler = Harness.badAnswer };

    var outcome = try decide(mock_provider.provider(), std.testing.allocator, .{}, .{
        .model = "typesafe-ai/jev",
        .state = .{ .text = "rm -rf /" },
        .questions = &questions,
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(Harness.freed_flag);
    try std.testing.expect(outcome == .failed);
    try std.testing.expectEqual(FailureKind.invalid_response, outcome.failed.kind);
}

test "decide short-circuits when cancelled before calling the provider" {
    var cancelled = std.atomic.Value(bool).init(true);
    var mock_provider: MockProvider = .{};
    const questions = [_]NamedQuestion{
        .{ .id = "ok", .question = .{ .boolean = .{ .instructions = "Safe?" } } },
    };

    var outcome = try decide(
        mock_provider.provider(),
        std.testing.allocator,
        .{ .cancel_flag = &cancelled },
        .{
            .model = "typesafe-ai/jev",
            .state = .{ .text = "ls" },
            .questions = &questions,
        },
    );
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), mock_provider.calls);
    try std.testing.expect(outcome == .failed);
    try std.testing.expectEqual(FailureKind.cancelled, outcome.failed.kind);
}

test "unavailable_provider returns unconfigured" {
    const questions = [_]NamedQuestion{
        .{ .id = "ok", .question = .{ .boolean = .{ .instructions = "Safe?" } } },
    };
    var outcome = try decide(unavailable_provider, std.testing.allocator, .{}, .{
        .model = "typesafe-ai/jev",
        .state = .{ .text = "ls" },
        .questions = &questions,
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(outcome == .failed);
    try std.testing.expectEqual(FailureKind.unconfigured, outcome.failed.kind);
}

test {
    _ = types;
    _ = validate;
    _ = mock;
}
