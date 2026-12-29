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
const mem_utils = @import("../shared/mem_utils.zig");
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
    /// Cross-session discovery and peer messaging between live fx sessions on
    /// the same machine and profile (`src/core/intercom/intercom.zig`).
    walkie_talkie,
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
    const bytes = (config_runtime.readProfileSettings(alloc) catch |err| {
        debug_trace.logf("config", "experiment {t} stays off: the profile settings did not load: {t}", .{ experiment, err });
        return false;
    }) orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| {
        debug_trace.logf("config", "experiment {t} stays off: the profile settings did not load: {t}", .{ experiment, err });
        return false;
    };
    defer mem_utils.deinitParsed(parsed);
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

fn writePrivateSettings(dir: std.Io.Dir, sub_dir: []const u8, text: []const u8) !void {
    const io = io_mod.getIo();
    try dir.createDir(io, sub_dir, .fromMode(0o700));
    const fx_dir = try dir.openDir(io, sub_dir, .{ .iterate = true });
    defer fx_dir.close(io);
    try fx_dir.writeFile(io, .{ .sub_path = "settings.json", .data = text, .flags = .{ .permissions = .fromMode(0o600) } });
}

fn expectFile(text: []const u8, experiment: Experiment, expected: bool) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writePrivateSettings(tmp.dir, ".fx", text);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();
    try std.testing.expectEqual(expected, readProfile(experiment));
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
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();
    try std.testing.expect(!readProfile(.inline_tool_images));
}

test "stable builds compile every experiment to off" {
    inline for (std.meta.tags(Experiment)) |experiment| {
        try std.testing.expect(!onWith(experiment, false));
    }
}

test "walkie_talkie reads only the profile top-level boolean and forceForTest overrides dark state" {
    try expectFile("{\"experimental\":{\"walkie_talkie\":true}}", .walkie_talkie, true);
    try expectFile("{\"experimental\":{\"walkie_talkie\":\"true\"}}", .walkie_talkie, false);
    try expectFile("{\"experimental\":{\"intercom\":true}}", .walkie_talkie, false);
    try expectFile("{\"workspaces\":{\"/w\":{\"experimental\":{\"walkie_talkie\":true}}}}", .walkie_talkie, false);
    const previous = on(.walkie_talkie);
    defer forceForTest(.walkie_talkie, previous);
    try std.testing.expect(previous);
    forceForTest(.walkie_talkie, false);
    try std.testing.expect(!on(.walkie_talkie));
    forceForTest(.walkie_talkie, true);
    try std.testing.expect(on(.walkie_talkie));
}

test "readProfile enforces homeDir, root symlink, and group/other write permission checks" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const enabled_json = "{\"experimental\":{\"walkie_talkie\":true}}";

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    // Empty and relative HOME without FX_HOME stay off.
    for ([_][]const u8{ "", "relative-home" }) |bad_home| {
        var environ = std.process.Environ.Map.init(alloc);
        defer environ.deinit();
        try environ.put("HOME", bad_home);
        io_mod.setEnvironMap(&environ);
        defer io_mod.resetEnvironForTest();
        try std.testing.expect(!readProfile(.walkie_talkie));
    }

    // Unset HOME with a private FX_HOME loads settings from FX_HOME.
    try writePrivateSettings(tmp.dir, "custom-fx", enabled_json);
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "custom-fx");
    defer alloc.free(fx_home);
    {
        var environ = std.process.Environ.Map.init(alloc);
        defer environ.deinit();
        io_mod.setEnvironMap(&environ);
        defer io_mod.resetEnvironForTest();
        try profile_paths.useFxHome(fx_home, null);
        defer profile_paths.resetFxHomeForTest();
        try std.testing.expect(readProfile(.walkie_talkie));
    }

    // A symlinked profile root is rejected.
    try tmp.dir.createDir(io, "home-link", .fromMode(0o700));
    try writePrivateSettings(tmp.dir, "outside", enabled_json);
    tmp.dir.symLink(io, "../outside", "home-link/.fx", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    const home_link = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-link");
    defer alloc.free(home_link);
    {
        var environ = std.process.Environ.Map.init(alloc);
        defer environ.deinit();
        try environ.put("HOME", home_link);
        io_mod.setEnvironMap(&environ);
        defer io_mod.resetEnvironForTest();
        try std.testing.expect(!readProfile(.walkie_talkie));
    }

    // Group/other-writable profile dir or settings.json is rejected without tightening modes.
    try tmp.dir.createDir(io, "home-perm", .fromMode(0o700));
    try writePrivateSettings(tmp.dir, "home-perm/.fx", enabled_json);
    const home_perm = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-perm");
    defer alloc.free(home_perm);
    const root_dir = try tmp.dir.openDir(io, "home-perm/.fx", .{ .iterate = true });
    defer root_dir.close(io);
    defer root_dir.setPermissions(io, .fromMode(0o700)) catch {};

    var perm_env = std.process.Environ.Map.init(alloc);
    defer perm_env.deinit();
    try perm_env.put("HOME", home_perm);
    io_mod.setEnvironMap(&perm_env);
    defer io_mod.resetEnvironForTest();

    inline for (.{ 0o777, 0o775 }) |dir_mode| {
        root_dir.setPermissions(io, .fromMode(dir_mode)) catch return error.SkipZigTest;
        try std.testing.expect(!readProfile(.walkie_talkie));
        try std.testing.expect(io_mod.othersCanWrite((try root_dir.stat(io)).permissions));
    }

    root_dir.setPermissions(io, .fromMode(0o755)) catch return error.SkipZigTest;
    inline for (.{ 0o666, 0o664 }) |file_mode| {
        const file = try root_dir.openFile(io, "settings.json", .{ .mode = .read_write });
        defer file.close(io);
        file.setPermissions(io, .fromMode(file_mode)) catch return error.SkipZigTest;
        try std.testing.expect(!readProfile(.walkie_talkie));
        try std.testing.expect(io_mod.othersCanWrite((try file.stat(io)).permissions));
    }

    {
        const file = try root_dir.openFile(io, "settings.json", .{ .mode = .read_write });
        defer file.close(io);
        file.setPermissions(io, .fromMode(0o600)) catch return error.SkipZigTest;
    }
    root_dir.setPermissions(io, .fromMode(0o700)) catch return error.SkipZigTest;
    try std.testing.expect(readProfile(.walkie_talkie));
}
