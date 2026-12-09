//! The documented `FX_*` variables that override a setting for the whole
//! process, read the way fx reads them, so `fx config list` and `get` can show
//! the value fx uses and where it came from.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config_runtime = @import("config_runtime.zig");
const env_secrets = @import("env_secrets.zig");
const io_mod = @import("../shared/io.zig");
const model_provider = @import("model_provider.zig");
const provider_order = @import("../shared/provider_order.zig");
const themes = @import("../themes/themes.zig");

const Allocator = std.mem.Allocator;

pub const Override = struct {
    /// The variable, such as `FX_MAX_AGENT_STEPS`.
    variable: []const u8,
    /// The dotted setting it overrides, such as `max_agent_steps`.
    key: []const u8,
    /// The value fx uses, in settings-file form.
    value: std.json.Value,
};

/// `FX_SOUND` is a preset for the whole `sound` group.
pub const SoundPreset = enum {
    /// Every sound off.
    off,
    /// Turn-end and attention sounds on, `max` off.
    on,
    /// Every sound on.
    max,
};

/// The preset `FX_SOUND` names: `max`, or `0`, `false`, or `off` for off.
/// Any other non-blank value turns sounds on.
pub fn soundPreset(raw: []const u8) ?SoundPreset {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "max")) return .max;
    const off = std.mem.eql(u8, trimmed, "0") or
        std.ascii.eqlIgnoreCase(trimmed, "false") or
        std.ascii.eqlIgnoreCase(trimmed, "off");
    return if (off) .off else .on;
}

/// True when `FX_AUTO_UPGRADE` turns automatic upgrades off: `0` or `false`.
/// No value turns them on.
pub fn autoUpgradeOff(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "false");
}

/// The preset `FX_SOUND` names, by `io_mod.envOverrideText`, or null when it
/// is unset or blank. Every reader of the variable goes through it.
pub fn soundEnvOverride() ?SoundPreset {
    return soundPreset(io_mod.envOverrideText("FX_SOUND") orelse return null);
}

/// Whether `FX_AUTO_UPGRADE`, by `io_mod.envOverrideText`, turns automatic
/// upgrades off. Every reader of the variable goes through it.
pub fn autoUpgradeEnvOff() bool {
    return autoUpgradeOff(io_mod.envOverrideText("FX_AUTO_UPGRADE") orelse return false);
}

/// True when a test switch such as `FX_TEST_SKIP_ONBOARDING` is set to a
/// non-blank value other than `0` or `false` (any case), after trimming
/// spaces, tabs, CR and LF.
pub fn testSwitchOn(raw: ?[]const u8) bool {
    const value = raw orelse return false;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return false;
    return !std.mem.eql(u8, trimmed, "0") and !std.ascii.eqlIgnoreCase(trimmed, "false");
}

/// Every documented `FX_*` setting override set in this process, in a fixed
/// order, with the value fx uses. A value fx ignores or rejects, such as
/// `FX_MAX_AGENT_STEPS=many`, is left out. `FX_MODEL` overrides the model of
/// `provider`, the provider fx would use without it. Everything, including
/// the returned slice, is allocated with `arena`.
pub fn collect(arena: Allocator, provider: model_provider.ProviderId) ![]Override {
    var list: std.ArrayList(Override) = .empty;

    var model_provider_id = provider;
    if (config_runtime.providerEnvOverride()) |name| {
        if (model_provider.parse(name)) |parsed| {
            model_provider_id = parsed;
            try list.append(arena, .{ .variable = "FX_PROVIDER", .key = "provider", .value = .{ .string = try arena.dupe(u8, parsed.label()) } });
        }
    }
    if (config_runtime.modelEnvOverride()) |model| {
        const key = try std.mem.concat(arena, u8, &.{ "models.", model_provider.NameKey.fromProvider(model_provider_id).label() });
        try list.append(arena, .{ .variable = "FX_MODEL", .key = key, .value = .{ .string = model } });
    }
    switch (config_runtime.ultrafastModeEnvOverride()) {
        .value => |enabled| try list.append(arena, .{ .variable = "FX_ULTRAFAST", .key = "ultrafast_mode", .value = .{ .bool = enabled } }),
        .unset, .invalid => {},
    }
    switch (config_runtime.reviewModelEnvOverride()) {
        .model => |model| try list.append(arena, .{ .variable = "FX_REVIEW_MODEL", .key = "review_model", .value = .{ .string = model } }),
        .unset, .invalid => {},
    }
    if (config_runtime.providerOrderEnvOverride()) |raw| {
        switch (try provider_order.parse(arena, raw)) {
            .list => |order| {
                var array: std.json.Array = .init(arena);
                for (order) |slug| try array.append(.{ .string = slug });
                try list.append(arena, .{ .variable = "FX_PROVIDER_ORDER", .key = "provider_order", .value = .{ .array = array } });
            },
            .unset, .invalid => {},
        }
    }
    switch (config_runtime.providerStrictEnvOverride()) {
        .value => |strict| try list.append(arena, .{ .variable = "FX_PROVIDER_STRICT", .key = "provider_strict", .value = .{ .bool = strict } }),
        .unset, .invalid => {},
    }
    switch (config_runtime.permissionModeEnvOverride()) {
        .mode => |mode| try list.append(arena, .{ .variable = "FX_PERMISSION_MODE", .key = "permission_mode", .value = .{ .string = mode.label() } }),
        .unset, .invalid => {},
    }
    switch (config_runtime.maxAgentStepsEnvOverride()) {
        .value => |steps| {
            // fx accepts any usize, which can exceed a JSON integer.
            const value: std.json.Value = if (std.math.cast(i64, steps)) |fits|
                .{ .integer = fits }
            else
                .{ .number_string = try fmt_rt.allocPrint(arena, "{d}", .{steps}) };
            try list.append(arena, .{ .variable = "FX_MAX_AGENT_STEPS", .key = "max_agent_steps", .value = value });
        },
        .unset, .invalid => {},
    }
    switch (config_runtime.autoCompactPercentEnvOverride()) {
        .value => |percent| try list.append(arena, .{ .variable = "FX_AUTO_COMPACT_PERCENT", .key = "auto_compact_percent", .value = .{ .integer = percent } }),
        .unset, .invalid => {},
    }
    switch (config_runtime.envSecretsRemoveOverride()) {
        .value => |remove| try list.append(arena, .{ .variable = env_secrets.remove_variable, .key = env_secrets.remove_key, .value = .{ .bool = remove } }),
        .unset, .invalid => {},
    }
    if (env_secrets.keepOverrideText()) |text| {
        if (try env_secrets.parseKeepList(arena, text)) |names| {
            var array: std.json.Array = .init(arena);
            for (names) |name| try array.append(.{ .string = name });
            try list.append(arena, .{ .variable = env_secrets.keep_variable, .key = env_secrets.keep_key, .value = .{ .array = array } });
        }
    }
    if (themes.envOverride()) |theme| {
        try list.append(arena, .{ .variable = "FX_THEME", .key = "theme", .value = .{ .string = theme } });
    }
    if (soundEnvOverride()) |preset| {
        const values = [_]struct { key: []const u8, on: bool }{
            .{ .key = "sound.turn_end", .on = preset != .off },
            .{ .key = "sound.attention_required", .on = preset != .off },
            .{ .key = "sound.max", .on = preset == .max },
        };
        for (values) |entry| try list.append(arena, .{ .variable = "FX_SOUND", .key = entry.key, .value = .{ .bool = entry.on } });
    }
    if (autoUpgradeEnvOff()) {
        try list.append(arena, .{ .variable = "FX_AUTO_UPGRADE", .key = "auto_upgrade", .value = .{ .bool = false } });
    }
    return list.toOwnedSlice(arena);
}

test "FX_SOUND presets and FX_AUTO_UPGRADE read the words fx accepts" {
    try std.testing.expectEqual(SoundPreset.max, soundPreset(" MAX\n").?);
    try std.testing.expectEqual(SoundPreset.off, soundPreset("0").?);
    try std.testing.expectEqual(SoundPreset.off, soundPreset("Off").?);
    try std.testing.expectEqual(SoundPreset.on, soundPreset("yes").?);
    try std.testing.expect(soundPreset("  ") == null);
    try std.testing.expect(autoUpgradeOff("0") and autoUpgradeOff("FALSE"));
    try std.testing.expect(!autoUpgradeOff("1") and !autoUpgradeOff("no"));
}

test "FX_SOUND and FX_AUTO_UPGRADE read trimmed, and a blank value is unset" {
    const restore = io_mod.environMap() orelse try emptyTestEnviron();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer io_mod.setEnvironMap(restore);
    try std.testing.expect(soundEnvOverride() == null and !autoUpgradeEnvOff());
    try env.put("FX_SOUND", " \t");
    try env.put("FX_AUTO_UPGRADE", " ");
    try std.testing.expect(soundEnvOverride() == null and !autoUpgradeEnvOff());
    try env.put("FX_SOUND", " off\n");
    try env.put("FX_AUTO_UPGRADE", " 0 ");
    try std.testing.expectEqual(SoundPreset.off, soundEnvOverride().?);
    try std.testing.expect(autoUpgradeEnvOff());
}

test "a test switch is on for any value but blank, 0, or false" {
    try std.testing.expect(!testSwitchOn(null));
    try std.testing.expect(!testSwitchOn(""));
    try std.testing.expect(!testSwitchOn(" \t"));
    try std.testing.expect(!testSwitchOn("0"));
    try std.testing.expect(!testSwitchOn("false"));
    try std.testing.expect(!testSwitchOn("FALSE"));
    try std.testing.expect(testSwitchOn("1"));
    try std.testing.expect(testSwitchOn("yes"));
    try std.testing.expect(testSwitchOn(" 1\n"));
}

var test_empty_environ: ?*std.process.Environ.Map = null;

/// An empty environment that outlives every test, for a test that installs
/// its own to restore afterwards.
pub fn emptyTestEnviron() !*const std.process.Environ.Map {
    if (test_empty_environ) |map| return map;
    const map = try std.heap.page_allocator.create(std.process.Environ.Map);
    map.* = .init(std.heap.page_allocator);
    test_empty_environ = map;
    return map;
}

test "collect shows each set override as the setting fx uses, and skips ignored values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const restore = io_mod.environMap() orelse try emptyTestEnviron();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    for ([_][2][]const u8{
        .{ "FX_PROVIDER", "codex" },
        .{ "FX_MODEL", " gpt-test " },
        .{ "FX_MAX_AGENT_STEPS", "12" },
        // Out of range: startup refuses it, and the list leaves it out.
        .{ "FX_AUTO_COMPACT_PERCENT", "5" },
        .{ "FX_PERMISSION_MODE", "yolo" },
        .{ "FX_ENV_SECRETS_REMOVE", "on" },
        .{ "FX_ENV_SECRETS_KEEP", " NPM_TOKEN, ,STRIPE_SECRET_KEY" },
        // Trimmed, as the screen reads it.
        .{ "FX_THEME", " dark " },
        .{ "FX_SOUND", "max" },
        // Only `0` and `false` mean anything.
        .{ "FX_AUTO_UPGRADE", "1" },
    }) |entry| try env.put(entry[0], entry[1]);
    io_mod.setEnvironMap(&env);
    defer io_mod.setEnvironMap(restore);

    const found = try collect(arena.allocator(), .gateway);
    const expected = [_]struct { variable: []const u8, key: []const u8 }{
        .{ .variable = "FX_PROVIDER", .key = "provider" },
        .{ .variable = "FX_MODEL", .key = "models.codex" },
        .{ .variable = "FX_PERMISSION_MODE", .key = "permission_mode" },
        .{ .variable = "FX_MAX_AGENT_STEPS", .key = "max_agent_steps" },
        .{ .variable = "FX_ENV_SECRETS_REMOVE", .key = "env_secrets.remove" },
        .{ .variable = "FX_ENV_SECRETS_KEEP", .key = "env_secrets.keep" },
        .{ .variable = "FX_THEME", .key = "theme" },
        .{ .variable = "FX_SOUND", .key = "sound.turn_end" },
        .{ .variable = "FX_SOUND", .key = "sound.attention_required" },
        .{ .variable = "FX_SOUND", .key = "sound.max" },
    };
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| {
        try std.testing.expectEqualStrings(want.variable, got.variable);
        try std.testing.expectEqualStrings(want.key, got.key);
    }
    try std.testing.expectEqualStrings("gpt-test", found[1].value.string);
    try std.testing.expectEqualStrings("full-access", found[2].value.string);
    try std.testing.expectEqual(@as(i64, 12), found[3].value.integer);
    try std.testing.expect(found[4].value.bool);
    try std.testing.expectEqual(@as(usize, 2), found[5].value.array.items.len);
    try std.testing.expectEqualStrings("STRIPE_SECRET_KEY", found[5].value.array.items[1].string);
    try std.testing.expectEqualStrings("dark", found[6].value.string);
    try std.testing.expect(found[9].value.bool);
}
