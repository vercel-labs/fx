const std = @import("std");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const list_window = @import("../shared/list_window.zig");
const model_capabilities = @import("model_capabilities.zig");
const packed_words = @import("../shared/packed_words.zig");
const types = @import("../shared/types.zig");

pub const Category = enum {
    all,
    interface,
    agent,
    notifications,
    advanced,

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .all => "All",
            .interface => "Interface",
            .agent => "Agent",
            .notifications => "Notifications",
            .advanced => "Advanced",
        };
    }
};

pub const category_count = @typeInfo(Category).@"enum".field_names.len;

pub const SettingId = enum {
    statusline_context,
    statusline_session,
    statusline_workspace,
    slash_menu_categories,
    collapse_tool_calls,
    message_background,
    session_titles,
    model,
    effort,
    fast_mode,
    ultrafast_mode,
    permission_mode,
    sound_level,
    prompt_history,
    rex_session_rename,
};

/// The ConfigChange source of an effort change, which the TUI and ACP both send.
pub const effort_change_source = "effort";

pub const Spec = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
};

pub const Snapshot = struct {
    model: []const u8 = "",
    effort: []const u8 = "default",
    reasoning_efforts: model_capabilities.ReasoningEffortOptions = .{},
    fast_mode: bool = false,
    supports_fast_mode: bool = false,
    ultrafast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    permission_mode: []const u8 = "ask",
    statusline_context: bool = false,
    statusline_session: bool = false,
    statusline_workspace: bool = false,
    slash_menu_categories: bool = true,
    collapse_tool_calls: bool = false,
    message_background: bool = false,
    session_titles: bool = true,
    prompt_history: bool = true,
    rex_session_rename: bool = true,
    sound_level: []const u8 = "on",

    pub fn value(self: Snapshot, id: SettingId) []const u8 {
        return switch (id) {
            .model => self.model,
            .effort => self.effort,
            .fast_mode => onOff(self.fast_mode),
            .ultrafast_mode => onOff(self.ultrafast_mode),
            .permission_mode => if (std.mem.eql(u8, self.permission_mode, "yolo")) "full access" else self.permission_mode,
            .statusline_context => onOff(self.statusline_context),
            .statusline_session => onOff(self.statusline_session),
            .statusline_workspace => onOff(self.statusline_workspace),
            .slash_menu_categories => onOff(self.slash_menu_categories),
            .collapse_tool_calls => onOff(self.collapse_tool_calls),
            .message_background => onOff(self.message_background),
            .session_titles => onOff(self.session_titles),
            .prompt_history => onOff(self.prompt_history),
            .rex_session_rename => onOff(self.rex_session_rename),
            .sound_level => self.sound_level,
        };
    }
};

pub const Item = struct {
    id: SettingId,
    category: Category,
    label: []const u8,
    description: []const u8,
    value: []const u8,
};

pub const Change = struct {
    setting: SettingId,
    value: []const u8,
};

pub const StatuslineChoice = struct {
    label: []const u8,
    description: []const u8,
    setting: SettingId,

    pub fn isEnabled(self: StatuslineChoice, snapshot: Snapshot) bool {
        return std.mem.eql(u8, snapshot.value(self.setting), "on");
    }

    pub fn toggledChange(self: StatuslineChoice, snapshot: Snapshot) Change {
        return .{
            .setting = self.setting,
            .value = if (self.isEnabled(snapshot)) "off" else "on",
        };
    }
};

const statusline_choices_src = [_]StatuslineChoice{
    .{
        .label = "Context",
        .description = "Show context-window usage",
        .setting = .statusline_context,
    },
    .{
        .label = "Session",
        .description = "Show the current session title",
        .setting = .statusline_session,
    },
    .{
        .label = "Workspace",
        .description = "Show the workspace path and Git branch",
        .setting = .statusline_workspace,
    },
};

const PackedSpan = struct { off: u16, len: u16 };

const PackedSpec = struct {
    id: SettingId,
    category: Category,
    label: PackedSpan,
    description: PackedSpan,
};

const PackedStatuslineChoice = struct {
    label: PackedSpan,
    description: PackedSpan,
    setting: SettingId,
};

const packed_catalog = blk: {
    @setEvalBranchQuota(200_000);
    var total: usize = 0;
    for (specs_src) |s| total += s.label.len + s.description.len;
    for (statusline_choices_src) |c| total += c.label.len + c.description.len;
    var buf: [total]u8 = undefined;
    var used: usize = 0;
    const intern = struct {
        fn add(b: []u8, u: *usize, text: []const u8) PackedSpan {
            if (std.mem.find(u8, b[0..u.*], text)) |pos| {
                return .{ .off = @intCast(pos), .len = @intCast(text.len) };
            }
            const off = u.*;
            @memcpy(b[off..][0..text.len], text);
            u.* = off + text.len;
            return .{ .off = @intCast(off), .len = @intCast(text.len) };
        }
    }.add;

    var packed_specs: [specs_src.len]PackedSpec = undefined;
    for (specs_src, 0..) |s, i| {
        packed_specs[i] = .{
            .id = s.id,
            .category = s.category,
            .label = intern(&buf, &used, s.label),
            .description = intern(&buf, &used, s.description),
        };
    }
    var packed_choices: [statusline_choices_src.len]PackedStatuslineChoice = undefined;
    for (statusline_choices_src, 0..) |c, i| {
        packed_choices[i] = .{
            .label = intern(&buf, &used, c.label),
            .description = intern(&buf, &used, c.description),
            .setting = c.setting,
        };
    }
    const final_blob = buf[0..used].*;
    const final_specs = packed_specs;
    const final_choices = packed_choices;
    break :blk struct {
        const blob = final_blob;
        const specs = final_specs;
        const choices = final_choices;
    };
};

fn catalogText(span: PackedSpan) []const u8 {
    return packed_catalog.blob[span.off..][0..span.len];
}

pub const StatuslineMenu = struct {
    active: bool = false,
    selected_index: usize = 0,

    pub fn open(self: *StatuslineMenu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *StatuslineMenu) void {
        self.* = .{};
    }

    pub fn move(self: *StatuslineMenu, delta: i32) bool {
        const next = moveCompactSelection(self.active, self.selected_index, delta, packed_catalog.choices.len) orelse return false;
        self.selected_index = next;
        return true;
    }

    pub fn selectedChoice(self: *const StatuslineMenu) ?StatuslineChoice {
        if (!self.active) return null;
        return statuslineChoiceAt(self.selected_index % packed_catalog.choices.len);
    }

    pub fn selectedChange(self: *const StatuslineMenu, snapshot: Snapshot) ?Change {
        return (self.selectedChoice() orelse return null).toggledChange(snapshot);
    }

    pub fn changeSelectedOption(self: *const StatuslineMenu, snapshot: *const Snapshot, delta: i32) ?Change {
        if (delta == 0) return null;
        const choice = self.selectedChoice() orelse return null;
        return cycleChange(snapshot, choice.setting, delta);
    }
};

pub fn statuslineChoiceCount() usize {
    return packed_catalog.choices.len;
}

pub fn statuslineChoiceAt(index: usize) ?StatuslineChoice {
    if (index >= packed_catalog.choices.len) return null;
    const c = packed_catalog.choices[index];
    return .{
        .label = catalogText(c.label),
        .description = catalogText(c.description),
        .setting = c.setting,
    };
}

fn moveCompactSelection(active: bool, selected_index: usize, delta: i32, count: usize) ?usize {
    if (!active or delta == 0 or count == 0) return null;
    const count_signed: i32 = @intCast(count);
    var next: i32 = @intCast(selected_index % count);
    next += delta;
    while (next < 0) next += count_signed;
    while (next >= count_signed) next -= count_signed;
    return @intCast(next);
}

pub const Menu = struct {
    active: bool = false,
    category: Category = .all,
    selected_index: usize = 0,
    window_start: usize = 0,

    pub fn open(self: *Menu) void {
        self.* = .{ .active = true };
    }

    pub fn close(self: *Menu) void {
        self.* = .{};
    }

    pub fn resetForQuery(self: *Menu) void {
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn cycleCategory(self: *Menu, delta: i32) bool {
        if (!self.active) return false;
        const count: i32 = @intCast(category_count);
        var next: i32 = @backingInt(self.category) + delta;
        while (next < 0) next += count;
        while (next >= count) next -= count;
        self.category = @fromBackingInt(@intCast(next));
        self.selected_index = 0;
        self.window_start = 0;
        return true;
    }

    pub fn move(self: *Menu, snapshot: *const Snapshot, query: []const u8, delta: i32, visible_items: u16) bool {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return false;
        // The move starts from the rows the terminal draws, which differ
        // from `window_start` after it shrinks.
        list_window.advanceSelectionWithin(&self.selected_index, &self.window_start, item_count, delta, @max(visible_items, 1));
        return true;
    }

    /// Highlights the row of `id` among the rows `query` lists, if it is one.
    pub fn selectItem(self: *Menu, snapshot: *const Snapshot, query: []const u8, id: SettingId) void {
        var display_index: usize = 0;
        while (itemAt(snapshot.*, self.category, query, display_index)) |item| : (display_index += 1) {
            if (item.id != id) continue;
            self.selected_index = display_index;
            self.window_start = @min(self.window_start, display_index);
            return;
        }
    }

    pub fn selectedItem(self: *const Menu, snapshot: *const Snapshot, query: []const u8) ?Item {
        const item_count = filteredCount(snapshot.*, self.category, query);
        if (!self.active or item_count == 0) return null;
        return itemAt(snapshot.*, self.category, query, self.selected_index % item_count);
    }

    pub fn changeSelectedOption(
        self: *const Menu,
        snapshot: *const Snapshot,
        query: []const u8,
        delta: i32,
    ) ?Change {
        if (delta == 0) return null;
        const item = self.selectedItem(snapshot, query) orelse return null;
        return cycleChange(snapshot, item.id, delta);
    }
};

const specs_src = [_]Spec{
    .{ .id = .statusline_context, .category = .interface, .label = "Status line context", .description = "Show context usage in the status line" },
    .{ .id = .statusline_session, .category = .interface, .label = "Status line session", .description = "Show the session title in the status line" },
    .{ .id = .statusline_workspace, .category = .interface, .label = "Status line workspace", .description = "Show the workspace path and Git branch in the status line" },
    .{ .id = .slash_menu_categories, .category = .interface, .label = "Slash menu categories", .description = "Show categories and skill sources in slash-command results" },
    .{ .id = .collapse_tool_calls, .category = .interface, .label = "Collapse tool calls", .description = "Show only a summary for each group of tool calls" },
    .{ .id = .message_background, .category = .interface, .label = "Message background", .description = "Fill the background behind your sent messages" },
    .{ .id = .model, .category = .agent, .label = "Model", .description = "Choose the model used for new turns" },
    .{ .id = .effort, .category = .agent, .label = "Reasoning effort", .description = "Control how much reasoning the model applies" },
    .{ .id = .fast_mode, .category = .agent, .label = "Fast mode", .description = "Use faster inference when the model supports it" },
    .{ .id = .ultrafast_mode, .category = .agent, .label = "Ultrafast mode", .description = "Request the highest-speed mode when the model supports it" },
    .{ .id = .permission_mode, .category = .agent, .label = "Permission mode", .description = "Choose when fx asks before taking actions" },
    .{ .id = .session_titles, .category = .agent, .label = "Session titles", .description = "Generate a short session title from the first prompt" },
    .{ .id = .sound_level, .category = .notifications, .label = "Sound level", .description = "Choose off, on, or max sounds and terminal bells" },
    .{ .id = .prompt_history, .category = .advanced, .label = "Prompt history", .description = "Save accepted prompts and slash commands for composer history" },
    .{ .id = .rex_session_rename, .category = .advanced, .label = "Rex session names", .description = "In a Rex tab, name the Rex session after the chat title when Rex lets agents rename sessions" },
};

const on_off_options = packed_words.pack(.{ "off", "on" });
const permission_options = packed_words.pack(.{ "ask", "auto", "full access" });
const sound_level_options = packed_words.pack(.{ "off", "on", "max" });

pub fn filteredCount(snapshot: Snapshot, category: Category, query: []const u8) usize {
    return settingsFilter(snapshot, category, query).count();
}

pub fn itemAt(snapshot: Snapshot, category: Category, query: []const u8, display_index: usize) ?Item {
    const spec = packed_catalog.specs[settingsFilter(snapshot, category, query).at(display_index) orelse return null];
    return .{
        .id = spec.id,
        .category = spec.category,
        .label = catalogText(spec.label),
        .description = catalogText(spec.description),
        .value = snapshot.value(spec.id),
    };
}

pub fn optionCount(snapshot: *const Snapshot, id: SettingId) usize {
    return switch (id) {
        .effort => if (snapshot.reasoning_efforts.len > 0 or !std.ascii.eqlIgnoreCase(snapshot.effort, "default"))
            snapshot.reasoning_efforts.len + 1
        else
            0,
        .fast_mode => if (snapshot.supports_fast_mode or snapshot.fast_mode) (packed_words.Iter{ .bytes = &on_off_options }).count() else 0,
        .ultrafast_mode => if (snapshot.supports_ultrafast_mode or snapshot.ultrafast_mode) (packed_words.Iter{ .bytes = &on_off_options }).count() else 0,
        else => (packed_words.Iter{ .bytes = staticOptionsFor(id) }).count(),
    };
}

pub fn optionAt(snapshot: *const Snapshot, id: SettingId, index: usize) ?[]const u8 {
    if (id == .effort) {
        if (index >= optionCount(snapshot, id)) return null;
        if (index == 0) return "default";
        return snapshot.reasoning_efforts.values[index - 1].displayLabel();
    }
    if (index >= optionCount(snapshot, id)) return null;
    return (packed_words.Iter{ .bytes = staticOptionsFor(id) }).at(index);
}

fn cycleChange(snapshot: *const Snapshot, id: SettingId, delta: i32) ?Change {
    const count = optionCount(snapshot, id);
    if (count == 0) return null;
    const current: i32 = @intCast(selectedOptionIndex(snapshot, id) orelse 0);
    const count_signed: i32 = @intCast(count);
    var next = current + delta;
    while (next < 0) next += count_signed;
    while (next >= count_signed) next -= count_signed;
    return changeAt(snapshot, id, @intCast(next));
}

pub fn selectedOptionIndex(snapshot: *const Snapshot, id: SettingId) ?usize {
    const current = snapshot.*.value(id);
    var index: usize = 0;
    while (index < optionCount(snapshot, id)) : (index += 1) {
        const option = optionAt(snapshot, id, index).?;
        if (std.ascii.eqlIgnoreCase(option, current)) return index;
    }
    return null;
}

pub fn changeAt(snapshot: *const Snapshot, id: SettingId, option_index: usize) ?Change {
    return .{
        .setting = id,
        .value = optionAt(snapshot, id, option_index) orelse return null,
    };
}

fn staticOptionsFor(id: SettingId) []const u8 {
    return switch (id) {
        .model, .effort => "",
        .fast_mode,
        .ultrafast_mode,
        .statusline_context,
        .statusline_session,
        .statusline_workspace,
        .slash_menu_categories,
        .collapse_tool_calls,
        .message_background,
        .session_titles,
        .prompt_history,
        .rex_session_rename,
        => &on_off_options,
        .sound_level => &sound_level_options,
        .permission_mode => &permission_options,
    };
}

/// The settings in the shown category, in catalog order, kept by
/// `fuzzy_match.Filter`. A setting matches by its label or id, or by the
/// words of its description and current value.
const SettingMatches = struct {
    snapshot: Snapshot,
    category: Category,
    query: []const u8,

    pub fn matchAt(self: SettingMatches, position: usize) ?fuzzy_match.Match {
        const spec = packed_catalog.specs[position];
        if (self.category != .all and spec.category != self.category) return null;
        return fuzzy_match.match(self.query, &.{
            .{ .text = catalogText(spec.label) },
            .{ .text = @tagName(spec.id) },
            .{ .text = catalogText(spec.description), .kind = .text },
            .{ .text = self.snapshot.value(spec.id), .kind = .text },
        });
    }
};

fn settingsFilter(snapshot: Snapshot, category: Category, query: []const u8) fuzzy_match.Filter(SettingMatches) {
    return .init(.{ .snapshot = snapshot, .category = category, .query = query }, packed_catalog.specs.len);
}

fn onOff(value: bool) []const u8 {
    return if (value) "on" else "off";
}

pub fn notificationLevel(turn_end: bool, attention_required: bool, max: bool) []const u8 {
    if (!turn_end and !attention_required) return "off";
    if (turn_end and attention_required) return if (max) "max" else "on";
    return "custom";
}

test "settings catalog projects grouped searchable preferences" {
    const snapshot: Snapshot = .{
        .model = "zai/glm-5.2",
        .effort = "default",
        .fast_mode = true,
        .permission_mode = "ask",
        .statusline_context = true,
        .statusline_workspace = false,
        .prompt_history = true,
        .sound_level = "on",
    };

    try std.testing.expectEqual(@as(usize, 15), filteredCount(snapshot, .all, ""));
    try std.testing.expectEqual(@as(usize, 6), filteredCount(snapshot, .interface, ""));
    try std.testing.expectEqual(@as(usize, 6), filteredCount(snapshot, .agent, ""));
    try std.testing.expectEqual(@as(usize, 1), filteredCount(snapshot, .notifications, ""));
    try std.testing.expectEqual(@as(usize, 2), filteredCount(snapshot, .advanced, ""));

    const current_model = itemAt(snapshot, .all, "glm 5.2", 0).?;
    try std.testing.expectEqual(SettingId.model, current_model.id);
    try std.testing.expectEqualStrings("zai/glm-5.2", current_model.value);

    const history = itemAt(snapshot, .advanced, "", 0).?;
    try std.testing.expectEqual(SettingId.prompt_history, history.id);
    try std.testing.expectEqualStrings("on", history.value);
    const rex = itemAt(snapshot, .advanced, "", 1).?;
    try std.testing.expectEqual(SettingId.rex_session_rename, rex.id);
    try std.testing.expectEqualStrings("on", rex.value);
    try std.testing.expect(itemAt(snapshot, .all, "missing preference", 0) == null);
}

test "settings catalog displays legacy yolo as full access and cycles from it" {
    const snapshot: Snapshot = .{ .permission_mode = "yolo" };
    try std.testing.expectEqualStrings("full access", snapshot.value(.permission_mode));
    try std.testing.expectEqual(@as(usize, 2), selectedOptionIndex(&snapshot, .permission_mode).?);
    try std.testing.expectEqualStrings("ask", cycleChange(&snapshot, .permission_mode, 1).?.value);
    try std.testing.expectEqualStrings("auto", cycleChange(&snapshot, .permission_mode, -1).?.value);
}

test "settings catalog returns typed edit choices without effects" {
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const snapshot: Snapshot = .{
        .model = "zai/glm-5.2",
        .effort = "future-tier",
        .reasoning_efforts = .fromSlice(&efforts),
        .fast_mode = true,
        .supports_fast_mode = true,
        .permission_mode = "ask",
        .statusline_context = true,
        .prompt_history = true,
        .sound_level = "on",
    };

    try std.testing.expect(changeAt(&snapshot, .model, 0) == null);
    try std.testing.expectEqual(@as(usize, 3), optionCount(&snapshot, .permission_mode));
    try std.testing.expectEqualStrings("full access", optionAt(&snapshot, .permission_mode, 2).?);
    try std.testing.expectEqual(@as(usize, 3), optionCount(&snapshot, .effort));
    try std.testing.expectEqualStrings("default", optionAt(&snapshot, .effort, 0).?);
    try std.testing.expectEqualStrings("future-tier", optionAt(&snapshot, .effort, 1).?);
    try std.testing.expectEqualStrings("high", optionAt(&snapshot, .effort, 2).?);
    try std.testing.expectEqual(@as(usize, 1), selectedOptionIndex(&snapshot, .effort).?);
}

test "settings catalog exposes collapse tool calls as an interface toggle" {
    const expanded: Snapshot = .{ .collapse_tool_calls = false };
    const item = itemAt(expanded, .interface, "collapse tool calls", 0).?;

    try std.testing.expectEqual(SettingId.collapse_tool_calls, item.id);
    try std.testing.expectEqualStrings("Collapse tool calls", item.label);
    try std.testing.expectEqualStrings("off", item.value);
    const collapse = changeAt(&expanded, .collapse_tool_calls, 1).?;
    try std.testing.expectEqual(SettingId.collapse_tool_calls, collapse.setting);
    try std.testing.expectEqualStrings("on", collapse.value);
}

test "settings catalog exposes message background as an interface toggle that starts off" {
    const defaults: Snapshot = .{};
    const item = itemAt(defaults, .interface, "message background", 0).?;

    try std.testing.expectEqual(SettingId.message_background, item.id);
    try std.testing.expectEqualStrings("Message background", item.label);
    try std.testing.expectEqualStrings("Fill the background behind your sent messages", item.description);
    try std.testing.expectEqualStrings("off", item.value);
    const turn_on = changeAt(&defaults, .message_background, 1).?;
    try std.testing.expectEqual(SettingId.message_background, turn_on.setting);
    try std.testing.expectEqualStrings("on", turn_on.value);
}

test "settings catalog exposes slash menu categories as an interface toggle" {
    const shown: Snapshot = .{ .slash_menu_categories = true };
    const item = itemAt(shown, .interface, "slash menu categories", 0).?;

    try std.testing.expectEqual(SettingId.slash_menu_categories, item.id);
    try std.testing.expectEqualStrings("Slash menu categories", item.label);
    try std.testing.expectEqualStrings("on", item.value);
    try std.testing.expectEqual(@as(usize, 2), optionCount(&shown, .slash_menu_categories));
    try std.testing.expectEqualStrings("off", optionAt(&shown, .slash_menu_categories, 0).?);
    try std.testing.expectEqualStrings("on", optionAt(&shown, .slash_menu_categories, 1).?);

    const hide = changeAt(&shown, .slash_menu_categories, 0).?;
    try std.testing.expectEqual(SettingId.slash_menu_categories, hide.setting);
    try std.testing.expectEqualStrings("off", hide.value);
}

test "a settings menu move starts from the rows a short terminal draws" {
    const snapshot: Snapshot = .{
        .model = "zai/glm-5.2",
        .effort = "default",
        .fast_mode = true,
        .permission_mode = "ask",
        .statusline_context = true,
        .prompt_history = true,
        .sound_level = "on",
    };
    var menu: Menu = .{};
    menu.open();
    try std.testing.expect(filteredCount(snapshot, menu.category, "") >= 6);

    // Opened on the fifth setting with six rows, the window starts at 0;
    // three rows draw it from the third. Up stays inside the drawn rows.
    menu.selected_index = 4;
    try std.testing.expect(menu.move(&snapshot, "", -1, 3));
    try std.testing.expectEqual(@as(usize, 3), menu.selected_index);
    try std.testing.expectEqual(@as(usize, 2), menu.window_start);
}

test "a settings menu highlights a setting's row among the rows a search lists" {
    const snapshot: Snapshot = .{ .model = "zai/glm-5.2", .effort = "default", .permission_mode = "ask", .sound_level = "on" };
    var menu: Menu = .{};
    menu.open();

    menu.selectItem(&snapshot, "", .model);
    try std.testing.expectEqual(SettingId.model, menu.selectedItem(&snapshot, "").?.id);
    menu.selectItem(&snapshot, "model", .model);
    try std.testing.expectEqual(SettingId.model, menu.selectedItem(&snapshot, "model").?.id);

    // A row the search leaves out keeps the highlight where it was.
    menu.selectItem(&snapshot, "sound", .model);
    try std.testing.expectEqual(SettingId.model, menu.selectedItem(&snapshot, "model").?.id);
}

test "settings menu navigates rows and changes selected values inline" {
    const snapshot: Snapshot = .{
        .model = "zai/glm-5.2",
        .effort = "default",
        .fast_mode = true,
        .permission_mode = "ask",
        .statusline_context = true,
        .prompt_history = true,
        .sound_level = "on",
    };

    var menu: Menu = .{};
    menu.open();
    try std.testing.expect(menu.active);
    try std.testing.expectEqual(Category.all, menu.category);
    try std.testing.expect(menu.move(&snapshot, "", 1, 5));
    try std.testing.expectEqual(SettingId.statusline_session, menu.selectedItem(&snapshot, "").?.id);

    try std.testing.expect(menu.cycleCategory(1));
    try std.testing.expectEqual(Category.interface, menu.category);
    try std.testing.expectEqual(@as(usize, 0), menu.selected_index);

    const previous = menu.changeSelectedOption(&snapshot, "", -1).?;
    try std.testing.expectEqual(SettingId.statusline_context, previous.setting);
    try std.testing.expectEqualStrings("off", previous.value);
    const next = menu.changeSelectedOption(&snapshot, "", 1).?;
    try std.testing.expectEqualStrings("off", next.value);

    menu.category = .agent;
    menu.selected_index = 0;
    try std.testing.expect(menu.changeSelectedOption(&snapshot, "", 1) == null);
}

test "notification level keeps the existing off on and max policy" {
    try std.testing.expectEqualStrings("off", notificationLevel(false, false, false));
    try std.testing.expectEqualStrings("on", notificationLevel(true, true, false));
    try std.testing.expectEqualStrings("max", notificationLevel(true, true, true));
    try std.testing.expectEqualStrings("custom", notificationLevel(true, false, false));
}

test "status line menu describes toggle changes without performing effects" {
    var menu: StatuslineMenu = .{};
    menu.open();

    const disabled: Snapshot = .{
        .statusline_context = false,
        .statusline_workspace = false,
    };
    const enable_context = menu.selectedChange(disabled).?;
    try std.testing.expectEqual(SettingId.statusline_context, enable_context.setting);
    try std.testing.expectEqualStrings("on", enable_context.value);

    const enabled: Snapshot = .{
        .statusline_context = true,
    };
    try std.testing.expectEqualStrings("off", menu.selectedChange(enabled).?.value);

    try std.testing.expect(menu.move(1));
    const enable_session = menu.selectedChange(enabled).?;
    try std.testing.expectEqual(SettingId.statusline_session, enable_session.setting);
    try std.testing.expectEqualStrings("on", enable_session.value);

    try std.testing.expect(menu.move(1));
    const enable_workspace = menu.selectedChange(enabled).?;
    try std.testing.expectEqual(SettingId.statusline_workspace, enable_workspace.setting);
    try std.testing.expectEqualStrings("on", enable_workspace.value);

    menu.close();
    try std.testing.expect(menu.selectedChange(enabled) == null);
}

test "packed settings catalog matches source entries" {
    try std.testing.expectEqual(specs_src.len, packed_catalog.specs.len);
    for (specs_src, packed_catalog.specs) |expected, actual| {
        try std.testing.expectEqual(expected.id, actual.id);
        try std.testing.expectEqual(expected.category, actual.category);
        try std.testing.expectEqualStrings(expected.label, catalogText(actual.label));
        try std.testing.expectEqualStrings(expected.description, catalogText(actual.description));
    }
    try std.testing.expectEqual(statusline_choices_src.len, packed_catalog.choices.len);
    for (statusline_choices_src, 0..) |expected, i| {
        const actual = statuslineChoiceAt(i).?;
        try std.testing.expectEqual(expected.setting, actual.setting);
        try std.testing.expectEqualStrings(expected.label, actual.label);
        try std.testing.expectEqualStrings(expected.description, actual.description);
    }
}
