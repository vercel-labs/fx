//! The terminal's `--effort` launch flag meets the model's levels before the
//! session's first prompt goes out, as fx ask's and fx acp's `--effort` do
//! before their first request (`model_capabilities.chosenEffortRejection`).
//! It waits for that prompt, not for the launch, because the model catalog
//! loads after the first frame; a launch that waited for it would start
//! slower.
const std = @import("std");
const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");

/// What happens to the prompt the person just submitted.
pub const Outcome = enum {
    /// It goes out.
    send,
    /// It stays in the composer, and nothing is sent.
    keep,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Checks `agent`'s launch `--effort` against `model`'s levels once,
        /// before its first prompt. An effort the model does not list is
        /// dropped for the session's own, and a notice says which one the next
        /// prompt uses; a catalog that has not loaded yet keeps the prompt
        /// until it has. A catalog that cannot be read cannot name the levels,
        /// so the flag stands.
        pub fn beforePrompt(app: *App, agent: anytype, model: []const u8) !Outcome {
            const persistence = &agent.session_persistence;
            const effort = persistence.process_effort_override orelse return .send;
            if (persistence.process_effort_checked) return .send;
            if (!app.isModelCacheReady()) {
                // A turn that runs already, such as a resumed one, took its
                // effort when it started, so text typed into it goes on as
                // steering; the check waits for the next prompt that starts
                // a turn.
                if (agent.worker.isProcessing()) return .send;
                if (app.isModelCacheFailed()) {
                    persistence.process_effort_checked = true;
                    return .send;
                }
                app.ensureModelCache();
                try app.writeDomainNotice(.{
                    .topic = "effort",
                    .tone = .neutral,
                    .body = "fx is still reading the model's effort levels for --effort; send the prompt again in a moment.",
                }, true);
                return .keep;
            }
            persistence.process_effort_checked = true;
            const capabilities = app.resolvedModelCapabilitiesOf(agent, model);
            const rejection = try model_capabilities.chosenEffortRejection(app.alloc, capabilities, effort, model) orelse return .send;
            defer app.alloc.free(rejection);
            const own: types.ReasoningEffort = if (persistence.session_preferences) |preferences| preferences.effort else .auto;
            persistence.process_effort_override = null;
            agent.effort = own;
            agent.worker.syncQueuedPromptEffort(own);
            const body = try refusalText(app.alloc, rejection, own);
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "effort", .tone = .warning, .body = body }, true);
            app.shell.render_requests.request(.footer);
            return .keep;
        }
    };
}

/// The refusal, and the effort the next prompt uses instead. Caller owns it.
fn refusalText(alloc: std.mem.Allocator, rejection: []const u8, own: types.ReasoningEffort) ![]u8 {
    if (own.isDefault()) return alloc.print("{s}. The next prompt uses the model's default effort.", .{rejection});
    return alloc.print("{s}. The next prompt uses {s}.", .{ rejection, own.displayLabel() });
}

test "a refused launch effort names the effort the next prompt uses" {
    const alloc = std.testing.allocator;
    const named = try refusalText(alloc, "Reasoning effort \"xhigh\" is not available for model \"m\" (available: low, high)", .literal("high"));
    defer alloc.free(named);
    try std.testing.expectEqualStrings("Reasoning effort \"xhigh\" is not available for model \"m\" (available: low, high). The next prompt uses high.", named);
    const default = try refusalText(alloc, "Reasoning effort is unavailable for the active model", .auto);
    defer alloc.free(default);
    try std.testing.expectEqualStrings("Reasoning effort is unavailable for the active model. The next prompt uses the model's default effort.", default);
}
