//! The session state an ACP client reads beside its conversation: the session
//! info update (its title and time), the usage update (its context window),
//! and the config options and modes that `session/new`, `session/load` and
//! `session/set_config_option` answer with. The host reads the values from its
//! saved session, its clock and its model catalog (`src/acp/sessions.zig`).
const std = @import("std");
const types = @import("../../libfx/lib.zig").types;
const host_target = @import("../../libfx/lib.zig").host_target;
const model_catalog = @import("../../libfx/lib.zig").model_catalog;
const model_capabilities = @import("../../libfx/lib.zig").model_capabilities;
const model_provider = @import("../../libfx/lib.zig").model_provider;
const configured_provider = @import("../../libfx/lib.zig").configured_provider;
const mode_registry = @import("../../libfx/lib.zig").mode_registry;
const acp_types = @import("../acp/types.zig");
const writeJsonStr = @import("../jsonrpc.zig").writeJsonStr;

const Allocator = std.mem.Allocator;

/// The params of the `session/update` that sends session `session_id`'s title
/// and the time it last changed. The caller frees them.
pub fn sessionInfoParams(alloc: Allocator, session_id: []const u8, title: []const u8, updated_at: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSessionInfoUpdate(&out.writer, title, updated_at);
    try out.writer.writeAll("}");
    return try out.toOwnedSlice();
}

/// The params of the `session/update` that reports `used` of a context window
/// of `context_window` tokens on session `session_id`. The caller frees them.
pub fn usageUpdateParams(alloc: Allocator, session_id: []const u8, used: u64, context_window: u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUsageUpdate(&out.writer, used, context_window);
    try out.writer.writeAll("}");
    return try out.toOwnedSlice();
}

pub fn writeModelConfigOption(
    w: *std.Io.Writer,
    current: []const u8,
    catalog: ?[]const model_catalog.ModelCatalogEntry,
) !void {
    try w.writeAll("{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    const entries = catalog orelse &.{};
    var wrote_current = false;
    for (entries, 0..) |entry, i| {
        const id = entry.id;
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(id, w);
        try w.writeAll("}");
        if (std.mem.eql(u8, id, current)) wrote_current = true;
    }
    if (!wrote_current) {
        if (entries.len > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(current, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(current, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

pub fn writeProviderConfigOption(
    w: *std.Io.Writer,
    current: model_provider.ProviderId,
    definitions: []const configured_provider.Definition,
) !void {
    try w.writeAll("{\"id\":\"provider\",\"name\":\"Provider\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[{\"value\":\"gateway\",\"name\":\"Vercel AI Gateway\"},{\"value\":\"codex\",\"name\":\"Codex subscription\"}");
    if (comptime !host_target.is_wasm) {
        try w.writeAll(",{\"value\":\"grok\",\"name\":\"Grok subscription\"}");
        for (definitions) |definition| {
            try w.writeAll(",{\"value\":");
            try writeJsonStr(definition.id, w);
            try w.writeAll(",\"name\":");
            try writeJsonStr(definition.id, w);
            try w.writeAll("}");
        }
    }
    try w.writeAll("]}");
}

/// `permission_mode_key` adds `sh.fx/permissionMode` to each value, for a
/// client that lists it.
pub fn writeModeConfigOption(
    w: *std.Io.Writer,
    registry: mode_registry.Registry,
    current: []const u8,
    permission_mode_key: bool,
) !void {
    try w.writeAll("{\"id\":\"mode\",\"name\":\"Session Mode\",\"description\":\"Controls how the agent requests permission\",\"category\":\"mode\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        if (permission_mode_key) {
            // ACP leaves extra value fields to `_meta`. The key keeps the
            // original names, including `yolo` for full access, which
            // settings no longer save.
            try w.writeAll(",\"_meta\":{\"sh.fx/permissionMode\":");
            try writeJsonStr(@tagName(mode.permission_mode), w);
            try w.writeAll("}");
        }
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

pub fn writeModesArray(w: *std.Io.Writer, registry: mode_registry.Registry) !void {
    try w.writeAll("[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(mode.name, w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(mode.description, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

pub fn writeFastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"fast\",\"name\":\"Fast Mode\",\"description\":\"Uses the model's fast lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

pub fn writeUltrafastConfigOption(w: *std.Io.Writer, current: bool) !void {
    try w.writeAll("{\"id\":\"ultrafast\",\"name\":\"Ultrafast Mode\",\"description\":\"Uses the model's ultrafast Gateway lane\",\"category\":\"model_config\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(if (current) "true" else "false", w);
    try w.writeAll(",\"options\":[{\"value\":\"false\",\"name\":\"off\"},{\"value\":\"true\",\"name\":\"on\"}]}");
}

pub fn writeEffortConfigOption(
    w: *std.Io.Writer,
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
) !void {
    try w.writeAll("{\"id\":\"effort\",\"name\":\"Reasoning Effort\",\"description\":\"Controls how much the model thinks before responding\",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[{\"value\":\"auto\",\"name\":\"default\"}");
    var current_listed = current == .auto;
    for (efforts.slice()) |effort| {
        if (effort.eql(current)) current_listed = true;
        try w.writeAll(",{\"value\":");
        try writeJsonStr(effort.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(effort.displayLabel(), w);
        try w.writeAll("}");
    }
    // A persisted effort the active model does not advertise still renders, so
    // the select never shows a value outside its own option list.
    if (!current_listed) {
        try w.writeAll(",{\"value\":");
        try writeJsonStr(current.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(current.displayLabel(), w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

test "writeFastConfigOption produces an off/on select with the current value" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeFastConfigOption(&out.writer, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const option = parsed.value.object;
    try std.testing.expectEqualStrings("fast", option.get("id").?.string);
    try std.testing.expectEqualStrings("true", option.get("currentValue").?.string);
    const choices = option.get("options").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), choices.len);
    try std.testing.expectEqualStrings("false", choices[0].object.get("value").?.string);
    try std.testing.expectEqualStrings("true", choices[1].object.get("value").?.string);
}

test "writeEffortConfigOption produces thought_level select with auto first" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    });
    try writeEffortConfigOption(&out.writer, efforts, .literal("high"));
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"effort\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"category\":\"thought_level\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"high\"") != null);
    const auto_index = std.mem.find(u8, items, "\"value\":\"auto\"").?;
    const low_index = std.mem.find(u8, items, "\"value\":\"low\"").?;
    try std.testing.expect(auto_index < low_index);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("select", parsed.value.object.get("type").?.string);
}

test "writeEffortConfigOption appends an unadvertised current effort" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
    });
    try writeEffortConfigOption(&out.writer, efforts, .literal("max"));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const options = parsed.value.object.get("options").?.array;
    try std.testing.expectEqual(@as(usize, 3), options.items.len);
    try std.testing.expectEqualStrings("max", options.items[2].object.get("value").?.string);
}

test "only the model option uses the model config category" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("[");
    try writeProviderConfigOption(&out.writer, .gateway, &.{});
    try out.writer.writeAll(",");
    try writeModelConfigOption(&out.writer, "example/model", null);
    try out.writer.writeAll(",");
    try writeFastConfigOption(&out.writer, true);
    try out.writer.writeAll(",");
    try writeUltrafastConfigOption(&out.writer, false);
    try out.writer.writeAll("]");
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    const expected = [_]struct { id: []const u8, category: []const u8 }{
        .{ .id = "provider", .category = "model_config" },
        .{ .id = "model", .category = "model" },
        .{ .id = "fast", .category = "model_config" },
        .{ .id = "ultrafast", .category = "model_config" },
    };
    try std.testing.expectEqual(expected.len, parsed.value.array.items.len);
    for (expected, parsed.value.array.items) |want, item| {
        try std.testing.expectEqualStrings(want.id, item.object.get("id").?.string);
        try std.testing.expectEqualStrings(want.category, item.object.get("category").?.string);
    }
}

test "writeModelConfigOption produces valid json with single model fallback" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "gpt-4", null);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"id\":\"model\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"gpt-4\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "\"value\":\"gpt-4\"") != null);
}

test "writeModelConfigOption includes all cached model ids" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-opus-4.6"), .model_type = @constCast("language") },
        .{ .id = @constCast("openai/gpt-4o"), .model_type = @constCast("language") },
        .{ .id = @constCast("xai/grok-3"), .model_type = @constCast("language") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "openai/gpt-4o", &entries);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"openai/gpt-4o\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "anthropic/claude-opus-4.6") != null);
    try std.testing.expect(std.mem.find(u8, items, "openai/gpt-4o") != null);
    try std.testing.expect(std.mem.find(u8, items, "xai/grok-3") != null);
}

test "writeModelConfigOption appends current model when not in cached list" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-opus-4.6"), .model_type = @constCast("language") },
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelConfigOption(&out.writer, "custom/my-model", &entries);
    const items = out.writer.buffered();
    try std.testing.expect(std.mem.find(u8, items, "\"currentValue\":\"custom/my-model\"") != null);
    try std.testing.expect(std.mem.find(u8, items, "anthropic/claude-opus-4.6") != null);
    try std.testing.expect(std.mem.find(u8, items, "custom/my-model") != null);
}
