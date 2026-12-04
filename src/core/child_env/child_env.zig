//! The variables fx gives a program that its agent starts.
//!
//! This file owns every such name and the value each program gets
//! (`RULES.md` R1.8). Each place that starts a program for the agent takes
//! the list from here: a command's environment map through `apply`, and an
//! interactive terminal's shell, which a helper process starts, through the
//! startup text that `shell_resolver.buildBootstrap` writes from `variables`.
//!
//! Outside code imports only this file, and this file imports only `std`
//! (`scripts/check-child-env-boundary.sh`).

const std = @import("std");

/// One variable fx gives a program. Its value replaces any value the program
/// would inherit from fx's own environment.
pub const Variable = struct {
    name: []const u8,
    value: []const u8,
};

/// Tells a program that fx's agent started it. fx reads the same name to tell
/// its own agent from another one (`hooks_host/trust.zig` `refusedForAgent`).
const ai_agent: Variable = .{ .name = "AI_AGENT", .value = "fx" };

/// Every variable a program of fx's agent gets, in the order a shell sets them.
pub fn variables() [1]Variable {
    return .{ai_agent};
}

/// Sets every variable of `variables` in `environment`, over any value it
/// already holds.
pub fn apply(environment: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    for (variables()) |variable| try environment.put(variable.name, variable.value);
}

test "a program's agent marker replaces the one it would inherit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_AGENT", "other-agent");
    try environment.put("PATH", "/usr/bin");

    try apply(&environment);

    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqual(@as(usize, 2), environment.count());
}
