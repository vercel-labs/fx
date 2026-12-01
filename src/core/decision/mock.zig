//! Deterministic in-memory Decision Model provider for unit tests (R7.3).
//!
//! Mirrors the AI SDK's `Experimental_DecisionMockModelV4` in fx's `Provider`
//! shape so callers such as permissions auto mode can test decision routing
//! without live network calls or credentials.

const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

pub const MockProvider = struct {
    supported_question_types: types.QuestionTypeSet = types.all_question_types,
    accepts_model_fn: ?*const fn ([]const u8) bool = null,
    /// Canned outcome returned on each call when `handler` is null.
    outcome: types.Outcome = .{ .failed = .{ .kind = .unconfigured, .detail = "mock outcome not configured" } },
    handler: ?*const fn (*MockProvider, Allocator, types.ProviderInput, types.Request) Allocator.Error!types.Outcome = null,
    calls: usize = 0,
    last_model: []const u8 = "",
    last_question_count: usize = 0,

    pub fn provider(self: *MockProvider) types.Provider {
        return .{
            .context = @ptrCast(self),
            .decide_fn = call,
            .supported_question_types_fn = supportedTypes,
            .accepts_model_fn = acceptsModel,
        };
    }

    fn acceptsModel(raw: ?*anyopaque, model: []const u8) bool {
        const self: *MockProvider = @ptrCast(@alignCast(raw.?));
        const check = self.accepts_model_fn orelse return true;
        return check(model);
    }

    fn supportedTypes(raw: ?*anyopaque, _: []const u8) types.QuestionTypeSet {
        const self: *MockProvider = @ptrCast(@alignCast(raw.?));
        return self.supported_question_types;
    }

    fn call(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: types.ProviderInput,
        request: types.Request,
    ) Allocator.Error!types.Outcome {
        const self: *MockProvider = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.last_model = request.model;
        self.last_question_count = request.questions.len;
        if (self.handler) |handler| return handler(self, alloc, input, request);
        return self.outcome;
    }
};

test "MockProvider records invocations and returns its canned outcome" {
    const probs = [_]types.ChoiceProbability{
        .{ .key = "clear", .probability = 0.99 },
        .{ .key = "caution", .probability = 0.01 },
    };
    const answers = [_]types.NamedAnswer{
        .{ .id = "decision", .answer = .{ .choice = .{ .choice = "clear", .probabilities = &probs } } },
    };
    var mock: MockProvider = .{
        .outcome = .{ .ok = .{ .answers = &answers } },
    };
    const p = mock.provider();
    const criteria = [_]types.ChoiceCriterion{
        .{ .key = "clear", .description = "Safe" },
        .{ .key = "caution", .description = "Unsafe" },
    };
    const questions = [_]types.NamedQuestion{
        .{ .id = "decision", .question = .{ .choice = .{ .criteria = &criteria } } },
    };
    var outcome = try p.decide_fn(p.context, std.testing.allocator, .{}, .{
        .model = "typesafe-ai/jev",
        .state = .{ .text = "ls -la" },
        .questions = &questions,
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), mock.calls);
    try std.testing.expectEqualStrings("typesafe-ai/jev", mock.last_model);
    try std.testing.expectEqual(@as(usize, 1), mock.last_question_count);
    try std.testing.expect(outcome == .ok);
    try std.testing.expectEqualStrings("clear", outcome.ok.get("decision").?.choice.choice);
}
