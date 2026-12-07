//! Pins that a tool's image stays out of the text estimate of the request
//! that carries it. The engine measures the request; the padded PNG that
//! makes the gap plain comes from the host's PNG fixtures
//! (`src/core/images/png_downscale.zig`), so the test runs the engine
//! through `lib.zig` from the host side.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;
const token_estimate = @import("shared").token_estimate;
const png_downscale = @import("../../core/images/png_downscale.zig");

const agent_stream_provider = lib.stream_provider;
const prompt_context = lib.prompt_context;
const test_support = lib.agent_test_support;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeGateway = test_support.FakeGateway;
const PromptFixture = test_support.PromptFixture;
const runFakePrompt = test_support.runFakePrompt;
const toolCall = test_support.toolCall;
const ToolCall = types.ToolCall;

const test_image_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

test "retained tool images stay out of the measured text estimate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    // A valid image with a large encoded payload makes the text-vs-image
    // pricing gap unambiguous.
    const image_len = try std.base64.standard.Decoder.calcSizeForSlice(test_image_base64);
    const original = try alloc.alloc(u8, image_len);
    defer alloc.free(original);
    try std.base64.standard.Decoder.decode(original, test_image_base64);
    const padded = try png_downscale.testPaddedPng(alloc, original, 12 * 1024);
    defer alloc.free(padded);
    const payload = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(padded.len));
    defer alloc.free(payload);
    _ = std.base64.standard.Encoder.encode(payload, padded);
    const tool_images = [_]types.ToolImage{.{ .data = payload, .mime_type = @constCast("image/png") }};
    const model = "provider/tool-image-measurement";
    const calls = [_]ToolCall{toolCall("call-1", "read_file", "{\"path\":\"a.png\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &.{.{ .model = model, .capabilities = .{
        .context_window = 1_000_000,
        .image_input_support = .native,
        .supports_vision = true,
        .supports_file_input = true,
    } }};
    hooks.capability_overrides = hooks.available_capability_overrides;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "captured image",
        .tool_result_memory = .{ .tool_images = &tool_images },
    } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[1];
    // Sanity: the real serializer really embedded the payload.
    try std.testing.expect(std.mem.find(u8, body, payload[0..64]) != null);

    const measurement_request = agent_stream_provider.RequestData{
        .model = model,
        .messages = &.{.{ .role = .tool, .content = "captured image", .tool_result_memory = .{ .tool_images = &tool_images } }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const measured = try prompt_context.measureProviderRequest(alloc, body, measurement_request);
    try std.testing.expect(measured.image_identity != null);

    var raw_estimator = token_estimate.StreamingEstimator{};
    raw_estimator.consume(body);
    const raw_text_tokens: usize = @intCast(@min(raw_estimator.estimate(), std.math.maxInt(usize)));
    // The payload dominates the body, so the image-aware estimate is a small
    // fraction of the raw text estimate.
    try std.testing.expect(measured.estimated_input_tokens * 4 < raw_text_tokens);

    // Without the tool-image signal the same body is priced as pure text: the
    // phantom estimate that drove premature compaction.
    const blind_request = agent_stream_provider.RequestData{ .model = model, .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    const blind = try prompt_context.measureProviderRequest(alloc, body, blind_request);
    try std.testing.expectEqual(raw_text_tokens, blind.estimated_input_tokens);
}
