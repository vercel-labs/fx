const ModelPromptOverlayFn = *const fn (model: []const u8) ?[]const u8;

pub const Policy = struct {
    system_prompt: []const u8 = "",
    /// Lazy loader for the base prompt when stored compressed in `cold_blob`.
    /// Takes precedence over `system_prompt` when non-null; callers that
    /// override `system_prompt` directly must also clear `system_prompt_fn`.
    system_prompt_fn: ?*const fn () []const u8 = null,
    /// Lazy builder for hosts that present fx inside another application
    /// instead of a terminal, avoiding a duplicate 6 KiB static copy when only
    /// a few sentences differ from `system_prompt`. Falls back to
    /// `systemPrompt()` when absent.
    embedded_system_prompt_fn: ?*const fn () []const u8 = null,
    model_prompt_overlay_fn: ?ModelPromptOverlayFn = null,

    pub fn systemPrompt(self: Policy) []const u8 {
        if (self.system_prompt_fn) |load_fn| return load_fn();
        return self.system_prompt;
    }

    pub fn systemPromptFor(self: Policy, terminal_ui: bool) []const u8 {
        if (terminal_ui) return self.systemPrompt();
        if (self.embedded_system_prompt_fn) |build_fn| return build_fn();
        return self.systemPrompt();
    }

    pub fn modelPromptOverlay(self: Policy, model: []const u8) ?[]const u8 {
        const overlay_fn = self.model_prompt_overlay_fn orelse return null;
        return overlay_fn(model);
    }
};

test "prompt policy resolves the supplied model overlay" {
    const Fixture = struct {
        fn overlay(model: []const u8) ?[]const u8 {
            return if (model.len > 0) "overlay" else null;
        }
    };
    const policy = Policy{
        .system_prompt = "system",
        .model_prompt_overlay_fn = Fixture.overlay,
    };

    try @import("std").testing.expectEqualStrings("overlay", policy.modelPromptOverlay("model").?);
    try @import("std").testing.expect(policy.modelPromptOverlay("") == null);
}

test "prompt policy resolves lazy system_prompt_fn before literal fallback" {
    const testing = @import("std").testing;
    const Loader = struct {
        fn load() []const u8 {
            return "lazy";
        }
    };
    const empty: Policy = .{};
    try testing.expectEqualStrings("", empty.systemPrompt());
    try testing.expectEqualStrings("", empty.systemPromptFor(true));

    const literal: Policy = .{ .system_prompt = "literal" };
    try testing.expectEqualStrings("literal", literal.systemPrompt());
    try testing.expectEqualStrings("literal", literal.systemPromptFor(false));

    const lazy: Policy = .{ .system_prompt_fn = Loader.load };
    try testing.expectEqualStrings("lazy", lazy.systemPrompt());
    try testing.expectEqualStrings("lazy", lazy.systemPromptFor(true));
    try testing.expectEqualStrings("lazy", lazy.systemPromptFor(false));
}
