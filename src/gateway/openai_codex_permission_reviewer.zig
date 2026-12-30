const std = @import("std");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const openai_codex = @import("openai_codex.zig");
const openai_codex_models = @import("openai_codex_models.zig");
const chatgpt_oauth = @import("../core/auth/chatgpt_oauth.zig");
const responses_reviewer = @import("responses_permission_reviewer.zig");

const Allocator = std.mem.Allocator;

pub const provider = permission_auto_classifier.Provider{
    .review_fn = reviewCodex,
};

fn reviewCodex(
    _: ?*anyopaque,
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    return responses_reviewer.review(alloc, input, request, .{
        .provider = .codex,
        .source = .chatgpt_subscription,
        .model = if (input.reviewer_model.len > 0) input.reviewer_model else openai_codex_models.reviewer_model,
        .validate_fn = validateCredential,
        .build_fn = openai_codex.buildRequest,
        .send_fn = sendPrepared,
    });
}

fn validateCredential(
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
) !void {
    const account_id = try chatgpt_oauth.extractAccountId(alloc, input.credential);
    alloc.free(account_id);
}

fn sendPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) anyerror!stream_provider.Result {
    return openai_codex.streamPrepared(alloc, request, payload);
}

test "Codex reviewer model remains catalog-selected gpt-5.6-luna" {
    try std.testing.expectEqualStrings("gpt-5.6-luna", openai_codex_models.reviewer_model);
}

test "Codex reviewer builds a direct Responses request with gpt-5.6-luna" {
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review the pending action." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "User requested the change." },
        .{
            .role = .assistant,
            .tool_calls = &.{.{
                .id = "call_review",
                .name = "write_file",
                .arguments_json = "{\"path\":\"a.txt\"}",
            }},
        },
    };
    var cancelled = std.atomic.Value(bool).init(false);
    const body = try responses_reviewer.buildPayloadForTest(
        std.testing.allocator,
        openai_codex_models.reviewer_model,
        &instructions,
        &messages,
        "call_review",
        std.Io.Clock.Timestamp.fromNow(@import("../core/shared/io.zig").getIo(), .{
            .clock = .awake,
            .raw = .fromSeconds(5),
        }),
        &cancelled,
        openai_codex.buildRequest,
    );
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gpt-5.6-luna\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_choice\":\"required\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"Review the pending action.\"}]},") != null);
    try std.testing.expect(std.mem.find(u8, body, "ai-gateway") == null);
}

test "openai codex permission reviewer honors reviewer_model override" {
    try std.testing.expectEqualStrings("gpt-5.6-luna", openai_codex_models.reviewer_model);
    var cancelled = std.atomic.Value(bool).init(false);
    const body = try responses_reviewer.buildPayloadForTest(std.testing.allocator, "custom-codex-model", &.{.{ .role = .system, .content = "r" }}, &.{.{ .role = .user, .content = "ok" }}, "c1", std.Io.Clock.Timestamp.fromNow(@import("../core/shared/io.zig").getIo(), .{ .clock = .awake, .raw = .fromSeconds(5) }), &cancelled, openai_codex.buildRequest);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"custom-codex-model\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") == null);
    const debug_trace = @import("../core/shared/debug_trace.zig");
    const io_mod = @import("../core/shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ dir, "codex.log" });
    defer std.testing.allocator.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, path, "permission");
    _ = try reviewCodex(null, std.testing.allocator, .{ .credential = "tok", .credential_source = .host_managed, .reviewer_model = "override-codex", .cancel_flag = &cancelled }, .{ .review_turn = .{ .model = "m", .pending_assistant = .{ .role = .assistant }, .target_call_id = "", .origin = .root }, .targets = &.{}, .action = .{ .command = .{ .command = "ls", .resolved_cwd = "/tmp", .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" } } } });
    debug_trace.shutdown();
    const log = try tmp.dir.readFileAlloc(std.testing.io, "codex.log", std.testing.allocator, .limited(16 * 1024));
    defer std.testing.allocator.free(log);
    try std.testing.expect(std.mem.find(u8, log, "reviewer_model=override-codex ") != null);
}
