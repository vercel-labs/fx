//! The parts of fx that `fx doctor` checks. Help, completion, the usage
//! error, the report, and every text that sends the person to doctor read the
//! areas from here, so a renamed area leaves no old pointer behind.
const std = @import("std");

/// The most saved sessions one `fx doctor sessions` checks, newest first.
pub const sessions_checked_max: usize = 64;

/// The shared deadline for `fx doctor`'s network, server, and session checks,
/// except `--deep`, which has no limit (RULES.md A4, RULES D10).
pub const default_deadline_ms: i64 = 5_000;
pub const default_deadline_s: i64 = @divExact(default_deadline_ms, std.time.ms_per_s);

/// Whole seconds shown for a `ms` deadline, rounded up to at least 1 s.
pub fn deadlineSeconds(ms: i64) i64 {
    return @max(1, @divCeil(ms, std.time.ms_per_s));
}

/// What an area's checks reach beyond the files on this machine, so a person
/// or a model can tell which areas may wait on something outside fx.
pub const Reach = enum {
    local,
    network,
    /// Starts each approved MCP server, which may also reach the network.
    servers,

    pub fn label(reach: Reach) []const u8 {
        return switch (reach) {
            .local => "local",
            .network => "network",
            .servers => "starts servers",
        };
    }
};

/// The report shows one heading for each area, in this order.
pub const Area = enum {
    install,
    config,
    auth,
    mcp,
    sessions,
    git,
    skills,
    themes,

    pub fn heading(area: Area) []const u8 {
        return switch (area) {
            .install => "Install",
            .config => "Config",
            .auth => "Auth and model",
            .mcp => "MCP servers",
            .sessions => "Sessions",
            .git => "Git",
            .skills => "Skills",
            .themes => "Themes",
        };
    }

    /// What the area checks, as help and the usage error list it.
    pub fn summary(area: Area) []const u8 {
        return switch (area) {
            .install => "this fx and any other fx on PATH",
            .config => if (@import("../config/experiment_build.zig").included) "settings, .fx.json, env values, hooks" else "settings, .fx.json, env values",
            .auth => "your credential, and the provider's model list",
            .mcp => "MCP config, and each approved server's tools",
            .sessions => std.fmt.comptimePrint("your {d} newest saved sessions", .{sessions_checked_max}),
            .git => "git, and gh for fx pr and fx issue",
            .skills => "skill files that do not load",
            .themes => "theme files that do not load",
        };
    }

    pub fn reach(area: Area) Reach {
        return switch (area) {
            .install, .config, .sessions, .skills, .themes => .local,
            .auth, .git => .network,
            .mcp => .servers,
        };
    }

    /// `fx doctor <area>`: the command that checks only this area. Inline, so
    /// a text can join it with `++`.
    pub inline fn command(comptime area: Area) []const u8 {
        return "fx doctor " ++ @tagName(area);
    }

    /// The fix text that sends the person back to this area's check.
    pub inline fn again(comptime area: Area) []const u8 {
        return "run " ++ command(area) ++ " again";
    }

    pub fn parse(word: []const u8) ?Area {
        return std.meta.stringToEnum(Area, word);
    }
};

/// The areas one run checks.
pub const Selection = std.EnumSet(Area);

test "each area's command and fix name the area" {
    try std.testing.expectEqualStrings("fx doctor sessions", Area.command(.sessions));
    try std.testing.expectEqualStrings("run fx doctor mcp again", Area.again(.mcp));
    try std.testing.expectEqualStrings("your 64 newest saved sessions", Area.summary(.sessions));
    for (std.enums.values(Area)) |area| try std.testing.expectEqual(area, Area.parse(@tagName(area)).?);
    try std.testing.expect(Area.parse("mpc") == null);
}
