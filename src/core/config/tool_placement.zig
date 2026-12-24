//! Where each of fx's built-in tools is offered: in every request
//! (`always`), or found by the agent when it needs it (`on_demand`), which
//! fx does by listing the tool in toolbox's menu. The `tool_placement`
//! setting and the launch-wide `--tool-placement` flag set it. fx resolves
//! it once at startup, so a conversation's tools never change while it runs.
//!
//! `toolbox` and `direct` are the older words for `on_demand` and `always`.
//! A settings file may keep them forever (RULES.md R3.5); the command line
//! takes them with a warning until the release its caller names.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const experiment_build = @import("experiment_build.zig");
const text_utils = @import("../shared/text_utils.zig");
const toolbox = @import("../tooling/toolbox.zig");

pub const Placement = enum {
    on_demand,
    always,

    /// The word fx used for this placement before, which it still reads.
    pub fn olderWord(self: Placement) []const u8 {
        return switch (self) {
            .on_demand => "toolbox",
            .always => "direct",
        };
    }

    /// `on_demand`, `always`, or an older word, in any case.
    pub fn parse(text: []const u8) ?Placement {
        return (read(text) orelse return null).placement;
    }
};

/// A placement read from text, and whether the text used its older word.
pub const Read = struct {
    placement: Placement,
    older: bool = false,
};

/// Reads `on_demand`, `always`, or an older word (`toolbox`, `direct`), in
/// any case.
pub fn read(text: []const u8) ?Read {
    for (std.enums.values(Placement)) |placement| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(placement))) return .{ .placement = placement };
        if (std.ascii.eqlIgnoreCase(text, placement.olderWord())) return .{ .placement = placement, .older = true };
    }
    return null;
}

const placement_count = @typeInfo(Placement).@"enum".field_names.len;

/// The older words some text used, so that one warning names each with its
/// new word.
pub const OlderWords = struct {
    used: [placement_count]bool = @splat(false),

    pub fn note(self: *OlderWords, placement: Placement) void {
        self.used[@backingInt(placement)] = true;
    }

    pub fn merge(self: *OlderWords, other: OlderWords) void {
        for (&self.used, other.used) |*used, more| used.* = used.* or more;
    }

    pub fn count(self: OlderWords) usize {
        var total: usize = 0;
        for (self.used) |used| total += @intFromBool(used);
        return total;
    }

    /// "toolbox is now on_demand, and direct is now always".
    fn writeChanges(self: OlderWords, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var written: usize = 0;
        for (std.enums.values(Placement)) |placement| {
            if (!self.used[@backingInt(placement)]) continue;
            if (written > 0) try writer.writeAll(", and ");
            try fmt_rt.print(writer, "{s} is now {s}", .{ placement.olderWord(), @tagName(placement) });
            written += 1;
        }
    }
};

/// The warning for older words typed on the command line: what each is now,
/// and the release that stops taking them, such as "toolbox is now
/// on_demand; fx 0.0.24 stops taking the older word".
pub fn writeCommandLineWarning(writer: *std.Io.Writer, words: OlderWords, removal: []const u8) std.Io.Writer.Error!void {
    try words.writeChanges(writer);
    try fmt_rt.print(writer, "; fx {s} stops taking the older word{s}", .{ removal, if (words.count() == 1) "" else "s" });
}

/// The built-in tools whose placement can change. Three kinds keep theirs:
/// toolbox itself; the tools it replaces (`toolbox.replaced`); and vision,
/// which fx calls by name while attached images wait.
pub const Tool = enum {
    glob_files,
    grep_files,
    read_file,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    shell,
    monitor,
    install_skill,
    subagent,
    ask_user_question,
    read_tool_result,

    pub fn parse(name: []const u8) ?Tool {
        if (disabled(name)) return null;
        return std.meta.stringToEnum(Tool, name);
    }
};

pub fn disabled(name: []const u8) bool {
    return !experiment_build.included and std.mem.eql(u8, name, "monitor");
}

pub const tool_count = @typeInfo(Tool).@"enum".field_names.len;

/// The tools that can move, comma-separated, for messages.
pub const movable_list = blk: {
    var out: []const u8 = "";
    for (@typeInfo(Tool).@"enum".field_names, 0..) |name, index| {
        if (disabled(name)) continue;
        out = out ++ (if (index > 0) ", " else "") ++ name;
    }
    break :blk out;
};

/// Each tool's setting key, such as `tool_placement.web_search`.
pub const setting_keys = blk: {
    var keys: [tool_count][]const u8 = undefined;
    var count = 0;
    for (@typeInfo(Tool).@"enum".field_names) |name| {
        if (disabled(name)) continue;
        keys[count] = "tool_placement." ++ name;
        count += 1;
    }
    break :blk keys[0..count].*;
};

/// The tool a `tool_placement.<tool>` key names, or null for any other key.
pub fn toolOfKey(key: []const u8) ?Tool {
    const prefix = "tool_placement.";
    if (!std.mem.startsWith(u8, key, prefix)) return null;
    return Tool.parse(key[prefix.len..]);
}

/// Where `tool` goes: what `settings` says, or its default.
pub fn placementOf(settings: Overrides, tool: Tool) Placement {
    if (settings.get(tool)) |placement| return placement;
    for (toolbox.default_behind) |name| {
        if (std.mem.eql(u8, name, @tagName(tool))) return .on_demand;
    }
    return .always;
}

/// One `--tool-placement <tool>=<on_demand|always>`.
pub const Override = struct {
    tool: Tool,
    placement: Placement,
    /// The value was an older word, such as `toolbox`.
    older: bool = false,
};

/// What a settings layer says, by tool; null where it says nothing.
pub const Overrides = struct {
    placements: [tool_count]?Placement = @splat(null),

    pub fn set(self: *Overrides, tool: Tool, placement: Placement) void {
        self.placements[@backingInt(tool)] = placement;
    }

    pub fn get(self: Overrides, tool: Tool) ?Placement {
        return self.placements[@backingInt(tool)];
    }

    /// A later layer, such as this folder's entry over the profile, wins for
    /// each tool it names.
    pub fn merge(self: *Overrides, incoming: Overrides) void {
        for (&self.placements, incoming.placements) |*current, value| {
            if (value) |placement| current.* = placement;
        }
    }
};

pub const ParseError = error{
    InvalidToolPlacementOverride,
    UnknownToolPlacementTool,
    InvalidToolPlacementValue,
    InvalidToolPlacementType,
};

/// Parses `<tool>=<on_demand|always>`, or an older word, as
/// `--tool-placement` takes it.
pub fn parseOverride(raw: []const u8) ParseError!Override {
    const separator = std.mem.findScalar(u8, raw, '=') orelse return error.InvalidToolPlacementOverride;
    const name = std.mem.trim(u8, raw[0..separator], " \t\r\n");
    const value = std.mem.trim(u8, raw[separator + 1 ..], " \t\r\n");
    if (name.len == 0 or value.len == 0) return error.InvalidToolPlacementOverride;
    const tool = Tool.parse(name) orelse return error.UnknownToolPlacementTool;
    const placement = read(value) orelse return error.InvalidToolPlacementValue;
    return .{ .tool = tool, .placement = placement.placement, .older = placement.older };
}

/// The older words in `overrides`, for one warning.
pub fn olderWordsOf(overrides: []const Override) OlderWords {
    var words: OlderWords = .{};
    for (overrides) |override| {
        if (override.older) words.note(override.placement);
    }
    return words;
}

/// Parses the `tool_placement` object of a settings file.
pub fn parseJsonObject(value: std.json.Value) ParseError!Overrides {
    if (value != .object) return error.InvalidToolPlacementType;
    var result: Overrides = .{};
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (disabled(entry.key_ptr.*)) continue;
        const tool = Tool.parse(entry.key_ptr.*) orelse return error.UnknownToolPlacementTool;
        if (entry.value_ptr.* != .string) return error.InvalidToolPlacementValue;
        result.set(tool, Placement.parse(entry.value_ptr.string) orelse return error.InvalidToolPlacementValue);
    }
    return result;
}

/// Where in a settings file a `tool_placement` object is.
pub const Scope = enum {
    /// The file's top level.
    top_level,
    /// This folder's entry of the profile, under `workspaces`.
    folder_entry,
};

/// One entry of a settings file's `tool_placement` that uses an older word.
const OlderEntry = struct {
    tool: Tool,
    placement: Placement,
    scope: Scope,
};

/// The entries of one settings file that use an older word: its top level,
/// then this folder's entry.
pub const OlderEntries = struct {
    items: [2 * tool_count]OlderEntry = undefined,
    len: usize = 0,

    fn slice(self: *const OlderEntries) []const OlderEntry {
        return self.items[0..self.len];
    }

    /// Adds the entries of a `tool_placement` object that use an older word.
    /// It adds nothing for an object fx refuses, since fx then ignores the
    /// file and says why.
    pub fn collect(self: *OlderEntries, value: std.json.Value, scope: Scope) void {
        _ = parseJsonObject(value) catch return;
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            if (disabled(entry.key_ptr.*)) continue;
            const placement = read(entry.value_ptr.string).?;
            if (!placement.older or self.len == self.items.len) continue;
            self.items[self.len] = .{
                .tool = Tool.parse(entry.key_ptr.*).?,
                .placement = placement.placement,
                .scope = scope,
            };
            self.len += 1;
        }
    }

    /// "web_search is toolbox, now called on_demand; shell in this folder's
    /// entry is direct, now called always".
    pub fn format(self: *const OlderEntries, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.slice(), 0..) |entry, index| {
            if (index > 0) try writer.writeAll("; ");
            try fmt_rt.print(writer, "{s}{s} is {s}, now called {s}", .{
                @tagName(entry.tool),
                switch (entry.scope) {
                    .top_level => "",
                    .folder_entry => " in this folder's entry",
                },
                entry.placement.olderWord(),
                @tagName(entry.placement),
            });
        }
    }
};

/// The built-in tools offered through toolbox, in `Tool` order.
pub const Behind = struct {
    names: [tool_count][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Behind) []const []const u8 {
        return self.names[0..self.len];
    }
};

/// The tools behind toolbox: `toolbox.default_behind`, then `settings` (the
/// profile with this folder's entry merged over it), then `command_line`,
/// whose last value for a tool wins.
pub fn behindToolbox(settings: Overrides, command_line: []const Override) Behind {
    var placements = settings;
    for (command_line) |override| placements.set(override.tool, override.placement);
    var behind: Behind = .{};
    inline for (@typeInfo(Tool).@"enum".field_names) |name| {
        if (placementOf(placements, @field(Tool, name)) == .on_demand) {
            behind.names[behind.len] = name;
            behind.len += 1;
        }
    }
    return behind;
}

test "the defaults offer monitor and install_skill on demand and the rest always" {
    const behind = behindToolbox(.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), behind.len);
    try std.testing.expectEqualStrings("monitor", behind.slice()[0]);
    try std.testing.expectEqualStrings("install_skill", behind.slice()[1]);
    try std.testing.expectEqual(Placement.on_demand, placementOf(.{}, .monitor));
    var always: Overrides = .{};
    always.set(.monitor, .always);
    try std.testing.expectEqual(Placement.always, placementOf(always, .monitor));
}

test "settings move tools either way, and the command line wins over them" {
    var settings: Overrides = .{};
    settings.set(.web_search, .on_demand);
    settings.set(.monitor, .always);
    settings.set(.install_skill, .always);
    var behind = behindToolbox(settings, &.{});
    try std.testing.expectEqual(@as(usize, 1), behind.len);
    try std.testing.expectEqualStrings("web_search", behind.slice()[0]);

    behind = behindToolbox(settings, &.{
        .{ .tool = .web_search, .placement = .always },
        .{ .tool = .shell, .placement = .on_demand },
        .{ .tool = .shell, .placement = .always },
        .{ .tool = .glob_files, .placement = .on_demand },
    });
    try std.testing.expectEqual(@as(usize, 1), behind.len);
    try std.testing.expectEqualStrings("glob_files", behind.slice()[0]);
}

test "setting keys name each movable tool" {
    try std.testing.expectEqual(Tool.web_search, toolOfKey("tool_placement.web_search").?);
    try std.testing.expectEqual(@as(?Tool, null), toolOfKey("tool_placement.vision"));
    try std.testing.expectEqual(@as(?Tool, null), toolOfKey("context_limits.web_search"));
    try std.testing.expectEqualStrings("tool_placement.glob_files", setting_keys[0]);
    try std.testing.expect(std.mem.startsWith(u8, movable_list, "glob_files, grep_files, "));
    try std.testing.expectEqual(Placement.on_demand, placementOf(.{}, .install_skill));
    try std.testing.expectEqual(Placement.always, placementOf(.{}, .shell));
}

test "a folder's entry wins over the profile for the tools it names" {
    var profile: Overrides = .{};
    profile.set(.web_fetch, .on_demand);
    profile.set(.web_search, .on_demand);
    var folder: Overrides = .{};
    folder.set(.web_search, .always);
    profile.merge(folder);
    try std.testing.expectEqual(Placement.on_demand, profile.get(.web_fetch).?);
    try std.testing.expectEqual(Placement.always, profile.get(.web_search).?);
}

test "overrides and settings name a movable tool and a placement" {
    try std.testing.expectEqual(Override{ .tool = .web_search, .placement = .on_demand }, try parseOverride(" web_search = On_Demand "));
    try std.testing.expectEqual(Override{ .tool = .install_skill, .placement = .always }, try parseOverride("install_skill=always"));
    try std.testing.expectError(error.InvalidToolPlacementOverride, parseOverride("web_search"));
    try std.testing.expectError(error.InvalidToolPlacementOverride, parseOverride("=on_demand"));
    try std.testing.expectError(error.UnknownToolPlacementTool, parseOverride("toolbox=always"));
    try std.testing.expectError(error.UnknownToolPlacementTool, parseOverride("vision=on_demand"));
    try std.testing.expectError(error.UnknownToolPlacementTool, parseOverride("capability_search=on_demand"));
    try std.testing.expectError(error.InvalidToolPlacementValue, parseOverride("shell=hidden"));
    try std.testing.expectError(error.InvalidToolPlacementValue, parseOverride("shell=on-demand"));

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"web_fetch\":\"on_demand\",\"install_skill\":\"ALWAYS\"}", .{});
    defer parsed.deinit();
    const overrides = try parseJsonObject(parsed.value);
    try std.testing.expectEqual(Placement.on_demand, overrides.get(.web_fetch).?);
    try std.testing.expectEqual(Placement.always, overrides.get(.install_skill).?);
    try std.testing.expectEqual(@as(?Placement, null), overrides.get(.shell));

    const wrong = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"shell\":true}", .{});
    defer wrong.deinit();
    try std.testing.expectError(error.InvalidToolPlacementValue, parseJsonObject(wrong.value));
}

test "the older words toolbox and direct still read as on_demand and always, and say they are older" {
    try std.testing.expectEqual(Read{ .placement = .on_demand, .older = true }, read("Toolbox").?);
    try std.testing.expectEqual(Read{ .placement = .always, .older = true }, read("direct").?);
    try std.testing.expectEqual(Read{ .placement = .on_demand }, read("on_demand").?);
    try std.testing.expectEqual(@as(?Read, null), read("toolboxx"));
    try std.testing.expectEqual(Override{ .tool = .web_search, .placement = .on_demand, .older = true }, try parseOverride(" web_search = Toolbox "));
    try std.testing.expectEqual(Override{ .tool = .install_skill, .placement = .always, .older = true }, try parseOverride("install_skill=direct"));

    // A settings file may keep the older words forever (RULES.md R3.5).
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"web_fetch\":\"toolbox\",\"install_skill\":\"DIRECT\"}", .{});
    defer parsed.deinit();
    const overrides = try parseJsonObject(parsed.value);
    try std.testing.expectEqual(Placement.on_demand, overrides.get(.web_fetch).?);
    try std.testing.expectEqual(Placement.always, overrides.get(.install_skill).?);
}

test "one warning names each older word typed with its new word and the release that stops taking them" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const one = [_]Override{ .{ .tool = .web_search, .placement = .on_demand, .older = true }, .{ .tool = .shell, .placement = .always } };
    try writeCommandLineWarning(&out.writer, olderWordsOf(&one), "0.0.24");
    try std.testing.expectEqualStrings("toolbox is now on_demand; fx 0.0.24 stops taking the older word", out.written());

    out.clearRetainingCapacity();
    const both = [_]Override{
        .{ .tool = .shell, .placement = .always, .older = true },
        .{ .tool = .web_search, .placement = .on_demand, .older = true },
        .{ .tool = .web_fetch, .placement = .on_demand, .older = true },
    };
    try writeCommandLineWarning(&out.writer, olderWordsOf(&both), "0.0.24");
    try std.testing.expectEqualStrings("toolbox is now on_demand, and direct is now always; fx 0.0.24 stops taking the older words", out.written());
    try std.testing.expectEqual(@as(usize, 0), olderWordsOf(&.{.{ .tool = .shell, .placement = .always }}).count());
}

test "a settings file's entries with older words are named, at the top and in this folder's entry" {
    const top = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"web_search\":\"toolbox\",\"shell\":\"always\",\"monitor\":\"Direct\"}", .{});
    defer top.deinit();
    const folder = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"shell\":\"direct\"}", .{});
    defer folder.deinit();
    const refused = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"web_fetch\":\"toolbox\",\"shell\":\"hidden\"}", .{});
    defer refused.deinit();
    var entries: OlderEntries = .{};
    entries.collect(top.value, .top_level);
    entries.collect(folder.value, .folder_entry);
    entries.collect(refused.value, .top_level);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}", .{&entries});
    try std.testing.expectEqualStrings(
        "web_search is toolbox, now called on_demand; monitor is direct, now called always; shell in this folder's entry is direct, now called always",
        out.written(),
    );
}

const fuzz_names = [_][]const u8{ "shell", "install_skill", "read_tool_result", " web_search\t", "Shell", "toolbox", "skill", "vision", "mcp_x", "" };
const fuzz_values = [_][]const u8{ "on_demand", "always", "toolbox", "direct", "ALWAYS", " On_Demand\n", "DIRECT", " Toolbox\n", "toolboxx", "on-demand", "", "\"always\"", "true" };
const fuzz_separators = [_][]const u8{ "=", " = ", "==", "" };

/// The most bytes of an input that `fuzzParse` reads. A saved input past it
/// reads as empty.
const tool_placement_parse_buffer_bytes = 48;

/// Byte triples pick a tool name, a separator, and a value, built into one
/// `--tool-placement` value and a settings object; a first byte of 0xff
/// takes the rest as both texts.
fn fuzzParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [tool_placement_parse_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var flag: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer flag.deinit();
    var object: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer object.deinit();
    if (bytes.len > 0 and bytes[0] == 0xff) {
        try flag.writer.writeAll(bytes[1..]);
        try object.writer.writeAll(bytes[1..]);
    } else {
        try object.writer.writeByte('{');
        var index: usize = 0;
        while (index + 2 < bytes.len) : (index += 3) {
            const name = fuzz_names[bytes[index] % fuzz_names.len];
            const value = fuzz_values[bytes[index + 2] % fuzz_values.len];
            if (index == 0) try flag.writer.print("{s}{s}{s}", .{ name, fuzz_separators[bytes[index + 1] % fuzz_separators.len], value });
            if (index > 0) try object.writer.writeByte(',');
            try text_utils.writeJsonCompact(name, &object.writer);
            try object.writer.writeByte(':');
            if (bytes[index + 1] % 2 == 0) try text_utils.writeJsonCompact(value, &object.writer) else try object.writer.writeAll(value);
        }
        try object.writer.writeByte('}');
    }

    // A flag value reads as a tool and placement only when both parts name
    // one. Its new word and its older word both read back to the same tool
    // and placement, and only the older word says it is older.
    if (parseOverride(flag.written())) |override| {
        var text: [64]u8 = undefined;
        const current = try parseOverride(try std.mem.print(&text, "{s}={s}", .{ @tagName(override.tool), @tagName(override.placement) }));
        try std.testing.expectEqual(Override{ .tool = override.tool, .placement = override.placement }, current);
        const older = try parseOverride(try std.mem.print(&text, "{s}={s}", .{ @tagName(override.tool), override.placement.olderWord() }));
        try std.testing.expectEqual(Override{ .tool = override.tool, .placement = override.placement, .older = true }, older);
    } else |_| {}

    // A settings object reads only when every entry names a movable tool and
    // a placement, and then each tool's placement is its entry's, whichever
    // word the entry uses.
    const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, object.written(), .{}) catch return;
    defer parsed.deinit();
    const overrides = parseJsonObject(parsed.value) catch return;
    var entries = parsed.value.object.iterator();
    while (entries.next()) |entry| {
        const tool = Tool.parse(entry.key_ptr.*) orelse return error.TestExpectedEqual;
        const placement = Placement.parse(entry.value_ptr.string) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(placement, overrides.get(tool));
        try std.testing.expectEqual(placement, Placement.parse(@tagName(placement)).?);
        try std.testing.expectEqual(placement, Placement.parse(placement.olderWord()).?);
    }
}

test "tool placement parsing reads a placement or an error from any text" {
    try std.testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00\x00\x00",
            "\x01\x01\x01\x02\x00\x03",
            "\xff{\"shell\":\"toolbox\",\"shell\":\"direct\"}",
            "\xff{\"shell\":\"on_demand\",\"web_search\":\"always\"}",
            "\xffweb_search=always",
        }) ++ @import("fuzz_corpus").tool_placement_parse.*),
    });
}

test "every saved input of the tool_placement_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tool_placement_parse, tool_placement_parse_buffer_bytes);
}
