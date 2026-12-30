const std = @import("std");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const xai_grok = @import("xai_grok.zig");
const grok_session = @import("../core/auth/grok_session.zig");
const responses_reviewer = @import("responses_permission_reviewer.zig");

const Allocator = std.mem.Allocator;
const reviewer_model = "grok-4.5";

pub const provider = permission_auto_classifier.Provider{
    .review_fn = reviewGrok,
};

fn reviewGrok(
    _: ?*anyopaque,
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    return responses_reviewer.review(alloc, input, request, .{
        .provider = .grok,
        .source = .grok_subscription,
        .model = if (input.reviewer_model.len > 0) input.reviewer_model else reviewer_model,
        .require_account = true,
        .validate_fn = validateCredential,
        .build_fn = xai_grok.buildRequest,
        .send_fn = sendPrepared,
    });
}

fn validateCredential(
    _: Allocator,
    input: permission_auto_classifier.ProviderInput,
) !void {
    if (!grok_session.validAccountId(input.account_id orelse return error.InvalidAccount)) {
        return error.InvalidAccount;
    }
}

fn sendPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) anyerror!stream_provider.Result {
    return xai_grok.streamPrepared(alloc, request, payload);
}

test "Grok reviewer builds a direct Responses request with grok-4.5" {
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
        reviewer_model,
        &instructions,
        &messages,
        "call_review",
        std.Io.Clock.Timestamp.fromNow(@import("../core/shared/io.zig").getIo(), .{
            .clock = .awake,
            .raw = .fromSeconds(5),
        }),
        &cancelled,
        xai_grok.buildRequest,
    );
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"grok-4.5\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_choice\":\"required\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "ai-gateway") == null);
}

test "xai grok permission reviewer keeps grok-4.5 default and single-user bypass" {
    try std.testing.expectEqualStrings("grok-4.5", reviewer_model);
    var cancelled = std.atomic.Value(bool).init(false);
    const body = try responses_reviewer.buildPayloadForTest(std.testing.allocator, "custom-grok-model", &.{.{ .role = .system, .content = "r" }}, &.{.{ .role = .user, .content = "ok" }}, "c1", std.Io.Clock.Timestamp.fromNow(@import("../core/shared/io.zig").getIo(), .{ .clock = .awake, .raw = .fromSeconds(5) }), &cancelled, xai_grok.buildRequest);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"custom-grok-model\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") == null);
    const debug_trace = @import("../core/shared/debug_trace.zig");
    const io_mod = @import("../core/shared/io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ dir, "grok.log" });
    defer std.testing.allocator.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, path, "permission");
    _ = try reviewGrok(null, std.testing.allocator, .{ .credential = "tok", .account_id = "acct-1", .credential_source = .host_managed, .reviewer_model = "override-grok", .cancel_flag = &cancelled }, .{ .review_turn = .{ .model = "m", .pending_assistant = .{ .role = .assistant }, .target_call_id = "", .origin = .root }, .targets = &.{}, .action = .{ .command = .{ .command = "ls", .resolved_cwd = "/tmp", .background = false, .target_os = .linux, .environment = .{ .clean = "/bin/sh" } } } });
    debug_trace.shutdown();
    const log = try tmp.dir.readFileAlloc(std.testing.io, "grok.log", std.testing.allocator, .limited(16 * 1024));
    defer std.testing.allocator.free(log);
    try std.testing.expect(std.mem.find(u8, log, "reviewer_model=override-grok ") != null);
}
