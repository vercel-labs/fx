const std = @import("std");
const types = @import("../shared/types.zig");
const durable_model = @import("../shared/durable_model.zig");
const text_utils = @import("../shared/text_utils.zig");

/// The model AI Gateway routed the agent's latest completed turn call to,
/// kept with the provider and model that call asked for, so only that pair
/// names it.
pub const RoutedModel = struct {
    provider_buf: [types.model_call_text_max_bytes]u8 = undefined,
    provider_len: usize = 0,
    requested_buf: [durable_model.max_bytes]u8 = undefined,
    requested_len: usize = 0,
    routed_buf: [types.model_call_text_max_bytes]u8 = undefined,
    routed_len: usize = 0,

    pub fn note(self: *RoutedModel, record: types.ModelCallRecord) void {
        if (record.purpose != .turn or record.outcome != .completed) return;
        const routed = record.routed_model orelse return self.clear();
        if (record.provider.len > self.provider_buf.len or record.model.len > self.requested_buf.len or
            routed.len == 0 or routed.len > self.routed_buf.len) return self.clear();
        @memcpy(self.provider_buf[0..record.provider.len], record.provider);
        self.provider_len = record.provider.len;
        @memcpy(self.requested_buf[0..record.model.len], record.model);
        self.requested_len = record.model.len;
        @memcpy(self.routed_buf[0..routed.len], routed);
        self.routed_len = routed.len;
    }

    /// `provider` is the provider's label, as a call record names it.
    pub fn routedFor(self: *const RoutedModel, provider: []const u8, model: []const u8) ?[]const u8 {
        if (self.routed_len == 0) return null;
        if (!std.mem.eql(u8, self.provider_buf[0..self.provider_len], provider)) return null;
        if (!std.mem.eql(u8, self.requested_buf[0..self.requested_len], model)) return null;
        return self.routed_buf[0..self.routed_len];
    }

    fn clear(self: *RoutedModel) void {
        self.provider_len = 0;
        self.requested_len = 0;
        self.routed_len = 0;
    }
};

test "the latest completed turn call names the routed model, for the model it asked for only" {
    var routed: RoutedModel = .{};
    try std.testing.expect(routed.routedFor("gateway", "vmc/team-alias") == null);

    routed.note(.{ .at_ms = 1, .provider = "gateway", .model = "vmc/team-alias", .routed_model = "anthropic/claude-sonnet-4.5" });
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", routed.routedFor("gateway", "vmc/team-alias").?);
    try std.testing.expect(routed.routedFor("gateway", "openai/gpt-5") == null);

    routed.note(.{ .at_ms = 2, .purpose = .compaction, .provider = "gateway", .model = "vmc/team-alias", .routed_model = "openai/gpt-5" });
    routed.note(.{ .at_ms = 3, .outcome = .failed, .provider = "gateway", .model = "vmc/team-alias" });
    routed.note(.{ .at_ms = 4, .outcome = .cancelled, .provider = "gateway", .model = "vmc/team-alias" });
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", routed.routedFor("gateway", "vmc/team-alias").?);

    routed.note(.{ .at_ms = 5, .provider = "gateway", .model = "router/coding", .routed_model = "openai/gpt-5" });
    try std.testing.expect(routed.routedFor("gateway", "vmc/team-alias") == null);
    try std.testing.expectEqualStrings("openai/gpt-5", routed.routedFor("gateway", "router/coding").?);

    routed.note(.{ .at_ms = 6, .provider = "gateway", .model = "router/coding" });
    try std.testing.expect(routed.routedFor("gateway", "router/coding") == null);
}

test "another provider with the same model id names no routed model" {
    var routed: RoutedModel = .{};
    routed.note(.{ .at_ms = 1, .provider = "gateway", .model = "router/coding", .routed_model = "openai/gpt-5" });
    try std.testing.expect(routed.routedFor("myproxy", "router/coding") == null);
    try std.testing.expectEqualStrings("openai/gpt-5", routed.routedFor("gateway", "router/coding").?);
}

test "a routed model longer than a call record keeps is dropped, not cut" {
    var routed: RoutedModel = .{};
    routed.note(.{ .at_ms = 1, .provider = "gateway", .model = "vmc/team-alias", .routed_model = "openai/gpt-5" });
    const long = text_utils.repeat("m", types.model_call_text_max_bytes + 1);
    routed.note(.{ .at_ms = 2, .provider = "gateway", .model = "vmc/team-alias", .routed_model = long });
    try std.testing.expect(routed.routedFor("gateway", "vmc/team-alias") == null);
}
