//! Features that ship dark: each one turns on only when the top level of the
//! personal profile's `settings.json` sets `experimental.<name>` to true, so a
//! project's `.fx.json` or a workspace override can't turn one on. No list,
//! schema, or completion names them.
//!
//! fx reads the profile once per process, the first time it asks, and a
//! change takes effect at the next launch. Like the skill symlink
//! authorities, the answer is process-wide because the features it gates are
//! reached from every surface.
//!
//! Unit tests run with every experiment on, the behavior they pin; a test of
//! the dark state turns one off with `forceForTest`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const experiment_build = @import("experiment_build.zig");
const config_runtime = @import("config_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

pub const Experiment = enum {
    /// Images a tool returned, drawn in the transcript by a terminal that
    /// takes Kitty graphics (`src/ui/terminal/inline_images.zig`).
    inline_tool_images,
    /// What a program that fx's agent starts learns about where it runs:
    /// `FX_SESSION_ID`, `FX_AGENT`, `FX_PARENT_SESSION_ID`, and `FX_BIN`
    /// (`src/core/child_env/child_env.zig` `Tell`), and `fx session current`.
    child_cooperation,
    /// The commands that fx's agent runs lose the variables whose names look
    /// like a secret's, but the ones `env_allow` names
    /// (`src/core/config/env_secrets.zig`).
    remove_env_secrets,
    /// Each provider's share of a session's usage, saved beside the session's
    /// token totals (`src/core/session_usage/session_usage.zig`, D121).
    provider_usage,
    /// Live steering v2: a Fast Talker answers a steer while the main agent
    /// keeps working, with the model and effort `fast_talker` sets
    /// (`src/core/config/fast_talker.zig`). Off, fx keeps v1.
    live_steering,
};

const experiment_count = @typeInfo(Experiment).@"enum".field_names.len;

const Answer = enum(u8) { unread, off, on };

var answers: [experiment_count]std.atomic.Value(Answer) = @splat(.init(.unread));
var test_answers: [experiment_count]bool = @splat(true);

/// Whether `experiment` is on for this process.
pub fn on(experiment: Experiment) bool {
    return onWith(experiment, experiment_build.included);
}

fn onWith(experiment: Experiment, comptime include_experiments: bool) bool {
    if (comptime !include_experiments) return false;
    if (builtin.is_test) return test_answers[@backingInt(experiment)];
    // libfx has no profile, so nothing turns an experiment on there.
    if (comptime build_options.libfx) return false;
    const slot = &answers[@backingInt(experiment)];
    switch (slot.load(.acquire)) {
        .on => return true,
        .off => return false,
        .unread => {},
    }
    const enabled = readProfile(experiment);
    // Two threads that both read the profile store the same answer.
    slot.store(if (enabled) .on else .off, .release);
    return enabled;
}

/// Sets `experiment` for the unit tests that follow, until set again.
pub fn forceForTest(experiment: Experiment, enabled: bool) void {
    if (!builtin.is_test) @compileError("forceForTest is for unit tests");
    test_answers[@backingInt(experiment)] = enabled;
}

fn readProfile(experiment: Experiment) bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = (profile_paths.activeRoot(alloc, io_mod.getenv("HOME")) catch return false) orelse return false;
    const path = std.Io.Dir.path.join(alloc, &.{ root, "settings.json" }) catch return false;
    return enabledInFile(alloc, path, experiment);
}

/// Whether the settings file at `path` turns `experiment` on. A missing,
/// unreadable, or malformed file leaves it off.
fn enabledInFile(alloc: std.mem.Allocator, path: []const u8, experiment: Experiment) bool {
    var parsed = (config_runtime.readSettingsFileJson(alloc, path) catch |err| {
        debug_trace.logf("config", "experiment {t} stays off: the profile settings did not load: {t}", .{ experiment, err });
        return false;
    }) orelse return false;
    defer parsed.deinit();
    return enabledInValue(parsed.value, experiment);
}

fn enabledInValue(root: std.json.Value, experiment: Experiment) bool {
    if (root != .object) return false;
    const group = root.object.get("experimental") orelse return false;
    if (group != .object) return false;
    const value = group.object.get(@tagName(experiment)) orelse return false;
    return value == .bool and value.bool;
}

test "each experiment is a secret child of the experimental setting" {
    const settings_keys = @import("settings_keys.zig");
    const experimental = settings_keys.find("experimental").?;
    for (@typeInfo(Experiment).@"enum".field_names) |name| {
        try std.testing.expect(experimental.hasSecretChild(name));
    }
    try std.testing.expectEqual(experiment_count, experimental.extra.?.secret_children.len);
}

fn expectFile(text: []const u8, experiment: Experiment, expected: bool) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "settings.json", .data = text });
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "settings.json");
    defer alloc.free(path);
    try std.testing.expectEqual(expected, enabledInFile(alloc, path, experiment));
}

test "an experiment is on only when the profile's top level sets it to true" {
    try expectFile("{\"experimental\":{\"inline_tool_images\":true}}", .inline_tool_images, true);
    try expectFile("{\"experimental\":{\"inline_tool_images\":false}}", .inline_tool_images, false);
    try expectFile("{\"experimental\":{\"inline_tool_images\":\"true\"}}", .inline_tool_images, false);
    try expectFile("{\"experimental\":true}", .inline_tool_images, false);
    try expectFile("{}", .inline_tool_images, false);
    try expectFile("{not json", .inline_tool_images, false);
}

test "a workspace override in the profile can't turn an experiment on" {
    try expectFile("{\"workspaces\":{\"/w\":{\"experimental\":{\"inline_tool_images\":true}}}}", .inline_tool_images, false);
}

test "a missing profile settings file leaves every experiment off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "settings.json" });
    defer alloc.free(path);
    try std.testing.expect(!enabledInFile(alloc, path, .inline_tool_images));
}

test "stable builds compile every experiment to off" {
    inline for (std.meta.tags(Experiment)) |experiment| {
        try std.testing.expect(!onWith(experiment, false));
    }
}

test "a deeply nested unrelated field leaves remove_env_secrets enabled" {
    const alloc = std.testing.allocator;
    const json_depth = @import("../shared/json_depth.zig");
    const text_utils = @import("../shared/text_utils.zig");
    inline for (.{ json_depth.max_depth, 257 }) |brackets| {
        const text = "{\"experimental\":{\"remove_env_secrets\":true},\"extra\":" ++
            text_utils.repeat("[", brackets) ++ text_utils.repeat("]", brackets) ++ "}";
        try expectFile(text, .remove_env_secrets, true);
    }

    const prefix = "{\"experimental\":{\"remove_env_secrets\":true},\"extra\":";
    const brackets: usize = 30_000;
    const huge = try alloc.alloc(u8, prefix.len + brackets * 2 + 1);
    defer alloc.free(huge);
    @memcpy(huge[0..prefix.len], prefix);
    @memset(huge[prefix.len .. prefix.len + brackets], '[');
    @memset(huge[prefix.len + brackets .. prefix.len + brackets * 2], ']');
    huge[prefix.len + brackets * 2] = '}';
    try expectFile(huge, .remove_env_secrets, true);
}
