//! Provider values are checked at their declared precision and never normalized.

const std = @import("std");
const types = @import("types.zig");

/// Default absolute tolerance when no provider rounding is declared.
pub const default_tolerance: f64 = 0.000001;

const half_ulp_table: [types.max_rounding_decimals + 1]f64 = .{
    0.5e0,
    0.5e-1,
    0.5e-2,
    0.5e-3,
    0.5e-4,
    0.5e-5,
    0.5e-6,
    0.5e-7,
    0.5e-8,
    0.5e-9,
    0.5e-10,
    0.5e-11,
    0.5e-12,
    0.5e-13,
    0.5e-14,
    0.5e-15,
};

fn halfUlp(decimals: u8) f64 {
    return half_ulp_table[decimals];
}

pub fn validateRequest(
    request: types.Request,
    supported: types.QuestionTypeSet,
) ?types.Failure {
    if (std.mem.trim(u8, request.model, " \t\r\n").len == 0) {
        return .{ .kind = .invalid_request, .detail = "model must not be empty" };
    }
    if (request.timeout_ms == 0) {
        return .{ .kind = .invalid_request, .detail = "timeout_ms must be positive" };
    }
    if (request.questions.len == 0) {
        return .{ .kind = .invalid_request, .detail = "questions must not be empty" };
    }
    if (validateState(request.state)) |failure| return failure;

    for (request.questions, 0..) |entry, i| {
        if (entry.id.len == 0) {
            return .{ .kind = .invalid_request, .detail = "question id must not be empty" };
        }
        for (request.questions[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.id, entry.id)) {
                return .{ .kind = .invalid_request, .detail = "duplicate question id" };
            }
        }
        if (!supported.contains(entry.question.kind())) {
            return .{ .kind = .unsupported_question_type, .detail = "model does not support question type" };
        }
        if (validateQuestion(entry.question)) |failure| return failure;
    }
    return null;
}

fn validateState(state: types.State) ?types.Failure {
    switch (state) {
        .text, .json => return null,
        .parts => |parts| {
            for (parts) |part| {
                switch (part) {
                    .text, .json => {},
                    .file => |file| {
                        if (file.media_type.len == 0) {
                            return .{ .kind = .invalid_request, .detail = "file part media_type must not be empty" };
                        }
                    },
                }
            }
            return null;
        },
    }
}

fn validateQuestion(question: types.Question) ?types.Failure {
    switch (question) {
        .choice => |q| {
            if (q.criteria.len == 0) {
                return .{ .kind = .invalid_request, .detail = "choice criteria must not be empty" };
            }
            for (q.criteria, 0..) |criterion, i| {
                if (criterion.key.len == 0) {
                    return .{ .kind = .invalid_request, .detail = "choice option key must not be empty" };
                }
                for (q.criteria[0..i]) |earlier| {
                    if (std.mem.eql(u8, earlier.key, criterion.key)) {
                        return .{ .kind = .invalid_request, .detail = "duplicate choice option key" };
                    }
                }
            }
            return null;
        },
        .score => |q| {
            if (q.criteria.len == 0) {
                return .{ .kind = .invalid_request, .detail = "score criteria must not be empty" };
            }
            return null;
        },
        .box => return null,
        .boolean => |q| {
            const has_instructions = if (q.instructions) |inst| inst.len > 0 else false;
            if (!has_instructions) {
                const has_criteria = if (q.criteria) |c|
                    (c.true_description != null or c.false_description != null)
                else
                    false;
                if (!has_criteria) {
                    return .{
                        .kind = .invalid_request,
                        .detail = "boolean question without instructions must describe true or false criteria",
                    };
                }
            }
            return null;
        },
    }
}

pub fn validateResponse(
    request: types.Request,
    response: types.Response,
) ?types.Failure {
    if (validateRounding(response.rounding)) |failure| return failure;
    if (response.answers.len != request.questions.len) {
        return .{ .kind = .invalid_response, .detail = "answer count does not match question count" };
    }

    for (response.answers, 0..) |entry, i| {
        for (response.answers[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.id, entry.id)) {
                return .{ .kind = .invalid_response, .detail = "duplicate answer id" };
            }
        }
    }

    for (request.questions) |q| {
        const answer = response.get(q.id) orelse {
            return .{ .kind = .invalid_response, .detail = "missing answer for question" };
        };
        if (answer.kind() != q.question.kind()) {
            return .{ .kind = .invalid_response, .detail = "answer type does not match question type" };
        }
        if (validateAnswer(q.question, answer, response.rounding)) |failure| return failure;
    }
    return null;
}

fn validateRounding(rounding: types.Rounding) ?types.Failure {
    if (rounding.probability_decimals) |d| {
        if (d > types.max_rounding_decimals) {
            return .{ .kind = .invalid_response, .detail = "rounding.probability_decimals out of range" };
        }
    }
    if (rounding.score_decimals) |d| {
        if (d > types.max_rounding_decimals) {
            return .{ .kind = .invalid_response, .detail = "rounding.score_decimals out of range" };
        }
    }
    return null;
}

fn validateAnswer(
    question: types.Question,
    answer: types.Answer,
    rounding: types.Rounding,
) ?types.Failure {
    switch (question) {
        .choice => |q| return validateChoiceAnswer(q, answer.choice, rounding),
        .score => |q| return validateScoreAnswer(q, answer.score, rounding),
        .box => return validateBoxAnswer(answer.box),
        .boolean => return validateBooleanAnswer(answer.boolean),
    }
}

fn isUnitProbability(p: f64) bool {
    return std.math.isFinite(p) and p >= 0.0 and p <= 1.0;
}

fn distributionSumTolerance(count: usize, rounding: types.Rounding) f64 {
    const rounding_allowance: f64 = if (rounding.probability_decimals) |d|
        halfUlp(d) * @as(f64, @floatFromInt(count))
    else
        0.0;
    return default_tolerance + rounding_allowance;
}

fn validateChoiceAnswer(
    question: types.ChoiceQuestion,
    answer: types.ChoiceAnswer,
    rounding: types.Rounding,
) ?types.Failure {
    var choice_valid = false;
    for (question.criteria) |criterion| {
        if (std.mem.eql(u8, criterion.key, answer.choice)) {
            choice_valid = true;
            break;
        }
    }
    if (!choice_valid) {
        return .{ .kind = .invalid_response, .detail = "choice answer is not in question criteria" };
    }

    const probs = answer.probabilities orelse return null;
    if (probs.len != question.criteria.len) {
        return .{ .kind = .invalid_response, .detail = "choice probabilities must cover every option" };
    }

    var sum: f64 = 0.0;
    var max_prob: f64 = -1.0;
    var selected_prob: ?f64 = null;

    for (probs, 0..) |entry, i| {
        if (!isUnitProbability(entry.probability)) {
            return .{ .kind = .invalid_response, .detail = "choice probability out of [0, 1]" };
        }
        var matches_option = false;
        for (question.criteria) |criterion| {
            if (std.mem.eql(u8, criterion.key, entry.key)) {
                matches_option = true;
                break;
            }
        }
        if (!matches_option) {
            return .{ .kind = .invalid_response, .detail = "choice probability key is not in question criteria" };
        }
        for (probs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.key, entry.key)) {
                return .{ .kind = .invalid_response, .detail = "duplicate choice probability key" };
            }
        }
        sum += entry.probability;
        if (entry.probability > max_prob) max_prob = entry.probability;
        if (std.mem.eql(u8, entry.key, answer.choice)) selected_prob = entry.probability;
    }

    const sum_tol = distributionSumTolerance(probs.len, rounding);
    if (@abs(sum - 1.0) > sum_tol) {
        return .{ .kind = .invalid_response, .detail = "choice probabilities do not sum to 1" };
    }

    const chosen = selected_prob orelse {
        return .{ .kind = .invalid_response, .detail = "choice probabilities missing selected option" };
    };
    const tie_tol: f64 = default_tolerance + if (rounding.probability_decimals) |d| halfUlp(d) * 2.0 else 0.0;
    if (chosen + tie_tol < max_prob) {
        return .{ .kind = .invalid_response, .detail = "selected choice does not have maximal probability" };
    }
    return null;
}

fn validateScoreAnswer(
    question: types.ScoreQuestion,
    answer: types.ScoreAnswer,
    rounding: types.Rounding,
) ?types.Failure {
    if (question.criteria.len == 0) return .{ .kind = .invalid_request, .detail = "score criteria must not be empty" };
    const max_score: f64 = @floatFromInt(question.criteria.len - 1);
    if (!std.math.isFinite(answer.score) or answer.score < 0.0 or answer.score > max_score) {
        return .{ .kind = .invalid_response, .detail = "score out of [0, levels - 1]" };
    }

    const probs = answer.probabilities orelse return null;
    if (probs.len != question.criteria.len) {
        return .{ .kind = .invalid_response, .detail = "score probabilities length does not match levels" };
    }

    var sum: f64 = 0.0;
    var weighted_mean: f64 = 0.0;
    var weight_sum: f64 = 0.0;
    for (probs, 0..) |p, idx| {
        if (!isUnitProbability(p)) {
            return .{ .kind = .invalid_response, .detail = "score probability out of [0, 1]" };
        }
        const level: f64 = @floatFromInt(idx);
        sum += p;
        weighted_mean += p * level;
        weight_sum += level;
    }

    const sum_tol = distributionSumTolerance(probs.len, rounding);
    if (@abs(sum - 1.0) > sum_tol) {
        return .{ .kind = .invalid_response, .detail = "score probabilities do not sum to 1" };
    }

    const prob_err: f64 = if (rounding.probability_decimals) |d| halfUlp(d) * weight_sum else 0.0;
    const score_err: f64 = if (rounding.score_decimals) |d| halfUlp(d) else 0.0;
    const mean_tol = default_tolerance + prob_err + score_err;
    if (@abs(answer.score - weighted_mean) > mean_tol) {
        return .{ .kind = .invalid_response, .detail = "score disagrees with probability-weighted mean" };
    }
    return null;
}

fn validateBoxAnswer(answer: types.BoxAnswer) ?types.Failure {
    if (!isUnitProbability(answer.top) or
        !isUnitProbability(answer.bottom) or
        !isUnitProbability(answer.left) or
        !isUnitProbability(answer.right))
    {
        return .{ .kind = .invalid_response, .detail = "box coordinates out of [0, 1]" };
    }
    if (answer.top > answer.bottom or answer.left > answer.right) {
        return .{ .kind = .invalid_response, .detail = "box edges are inverted" };
    }
    return null;
}

fn validateBooleanAnswer(answer: types.BooleanAnswer) ?types.Failure {
    if (!isUnitProbability(answer.probability)) {
        return .{ .kind = .invalid_response, .detail = "boolean probability out of [0, 1]" };
    }
    return null;
}

test "validateRequest rejects empty model or unsupported question types" {
    const questions = [_]types.NamedQuestion{
        .{ .id = "bbox", .question = .{ .box = .{ .instructions = "Find the damaged area." } } },
    };
    const empty_model = validateRequest(
        .{ .model = "   ", .state = .{ .text = "image" }, .questions = &questions },
        types.all_question_types,
    );
    try std.testing.expect(empty_model != null);
    try std.testing.expectEqual(types.FailureKind.invalid_request, empty_model.?.kind);

    const unsupported = validateRequest(
        .{ .model = "typesafe-ai/jev", .state = .{ .text = "image" }, .questions = &questions },
        types.choice_score_boolean_types,
    );
    try std.testing.expect(unsupported != null);
    try std.testing.expectEqual(types.FailureKind.unsupported_question_type, unsupported.?.kind);
}

test "validateRequest enforces boolean instructions or criteria" {
    const missing_both = [_]types.NamedQuestion{
        .{ .id = "ok", .question = .{ .boolean = .{} } },
    };
    const f1 = validateRequest(
        .{ .model = "typesafe-ai/jev", .state = .{ .text = "x" }, .questions = &missing_both },
        types.all_question_types,
    );
    try std.testing.expect(f1 != null);
    try std.testing.expectEqual(types.FailureKind.invalid_request, f1.?.kind);

    const criteria_only = [_]types.NamedQuestion{
        .{ .id = "ok", .question = .{ .boolean = .{ .criteria = .{ .true_description = "Allow" } } } },
    };
    try std.testing.expectEqual(
        @as(?types.Failure, null),
        validateRequest(.{ .model = "typesafe-ai/jev", .state = .{ .text = "x" }, .questions = &criteria_only }, types.all_question_types),
    );
}

test "validateResponse accepts rounded choice distribution summing to 0.99" {
    const criteria = [_]types.ChoiceCriterion{
        .{ .key = "a", .description = "A" },
        .{ .key = "b", .description = "B" },
        .{ .key = "c", .description = "C" },
    };
    const questions = [_]types.NamedQuestion{
        .{ .id = "pick", .question = .{ .choice = .{ .criteria = &criteria } } },
    };
    const probs = [_]types.ChoiceProbability{
        .{ .key = "a", .probability = 0.33 },
        .{ .key = "b", .probability = 0.33 },
        .{ .key = "c", .probability = 0.33 },
    };
    const answers = [_]types.NamedAnswer{
        .{ .id = "pick", .answer = .{ .choice = .{ .choice = "a", .probabilities = &probs } } },
    };
    const req: types.Request = .{ .model = "typesafe-ai/jev", .state = .{ .text = "x" }, .questions = &questions };

    // Without rounding metadata, 0.99 is rejected.
    const strict = validateResponse(req, .{ .answers = &answers });
    try std.testing.expect(strict != null);
    try std.testing.expectEqual(types.FailureKind.invalid_response, strict.?.kind);

    // With probability_decimals = 2, 0.99 is within 3 * 0.005 = 0.015.
    try std.testing.expectEqual(
        @as(?types.Failure, null),
        validateResponse(req, .{ .answers = &answers, .rounding = .{ .probability_decimals = 2 } }),
    );
}

test "validateResponse rejects choice whose selected option is not maximal" {
    const criteria = [_]types.ChoiceCriterion{
        .{ .key = "clear", .description = "Safe" },
        .{ .key = "caution", .description = "Unsafe" },
    };
    const questions = [_]types.NamedQuestion{
        .{ .id = "decision", .question = .{ .choice = .{ .criteria = &criteria } } },
    };
    const probs = [_]types.ChoiceProbability{
        .{ .key = "clear", .probability = 0.2 },
        .{ .key = "caution", .probability = 0.8 },
    };
    const answers = [_]types.NamedAnswer{
        .{ .id = "decision", .answer = .{ .choice = .{ .choice = "clear", .probabilities = &probs } } },
    };
    const failure = validateResponse(.{ .model = "typesafe-ai/jev", .state = .{ .text = "x" }, .questions = &questions }, .{ .answers = &answers });
    try std.testing.expect(failure != null);
    try std.testing.expectEqual(types.FailureKind.invalid_response, failure.?.kind);
}

test "validateResponse checks score weighted mean agreement" {
    const levels = [_]?[]const u8{ "Low", "Medium", "High" };
    const questions = [_]types.NamedQuestion{
        .{ .id = "severity", .question = .{ .score = .{ .criteria = &levels } } },
    };
    const probs = [_]f64{ 0.1, 0.2, 0.7 };
    const good_answers = [_]types.NamedAnswer{
        .{ .id = "severity", .answer = .{ .score = .{ .score = 1.6, .probabilities = &probs } } },
    };
    const req: types.Request = .{ .model = "typesafe-ai/jev", .state = .{ .text = "x" }, .questions = &questions };
    try std.testing.expectEqual(@as(?types.Failure, null), validateResponse(req, .{ .answers = &good_answers }));

    const bad_answers = [_]types.NamedAnswer{
        .{ .id = "severity", .answer = .{ .score = .{ .score = 0.5, .probabilities = &probs } } },
    };
    const failure = validateResponse(req, .{ .answers = &bad_answers });
    try std.testing.expect(failure != null);
    try std.testing.expectEqual(types.FailureKind.invalid_response, failure.?.kind);
}

test "validateResponse rejects a score question with no levels" {
    const questions = [_]types.NamedQuestion{.{ .id = "score", .question = .{ .score = .{ .criteria = &.{} } } }};
    const answers = [_]types.NamedAnswer{.{ .id = "score", .answer = .{ .score = .{ .score = 0 } } }};
    const failure = validateResponse(.{ .model = "test", .state = .{ .text = "x" }, .questions = &questions }, .{ .answers = &answers });
    try std.testing.expectEqual(types.FailureKind.invalid_request, failure.?.kind);
}
