//! `fx theme schema`: a JSON Schema for a theme file in fx's own format,
//! built from the slot lists the parser reads, so editors and agents can
//! complete and check a theme without the docs. fx.sh serves a copy at
//! `url`.

const std = @import("std");
const shared_theme = @import("../shared/theme.zig");

const url = "https://fx.sh/schemas/theme.json";

const SlotDoc = struct { name: []const u8, about: []const u8 };

/// What each `colors` slot colors. The build fails when a slot has no line
/// here, or a line names no slot.
const color_slot_docs = [_]SlotDoc{
    .{ .name = "divider", .about = "Rules and separators in menus and review screens." },
    .{ .name = "hint", .about = "Hint text, such as the welcome message and the note after a cancelled tool call." },
    .{ .name = "statusline", .about = "The status line and detail rows in approval panels." },
    .{ .name = "tag", .about = "Titles in approval panels. Bold by default." },
    .{ .name = "subtitle", .about = "Subtitles in menus. Bold by default." },
    .{ .name = "system_notice_label", .about = "The label of an information or neutral system notice, which notices draw without bold, and labels in menu and info panel rows. Bold by default." },
    .{ .name = "system_notice_text", .about = "The text of a system notice." },
    .{ .name = "dim", .about = "Secondary text, such as unchanged lines in a diff." },
    .{ .name = "shortcut_key", .about = "Key labels in menu shortcut hints. Left out, they use the terminal foreground." },
    .{ .name = "warning", .about = "Warnings, and cancelled or deferred tool calls." },
    .{ .name = "green", .about = "Success notices." },
    .{ .name = "red", .about = "Error notices." },
    .{ .name = "diff_added", .about = "The text of added lines in a diff." },
    .{ .name = "diff_removed", .about = "The text of removed lines in a diff." },
    .{ .name = "diff_added_word", .about = "The changed part of an added line that pairs with a removed one. Left out, the whole line keeps its diff color." },
    .{ .name = "diff_removed_word", .about = "The changed part of a removed line that pairs with an added one. Left out, the whole line keeps its diff color." },
    .{ .name = "approval_button_inactive", .about = "The highlight behind the selected row in pickers, such as the @ file finder." },
    .{ .name = "selected_completion", .about = "The selected entry in a menu. Bold by default." },
    .{ .name = "permission_auto", .about = "The auto permission mode in the status line." },
    .{ .name = "accent", .about = "The activity marker while fx works. Follows permission_auto when a theme sets that slot and not this one." },
    .{ .name = "user_card_marker", .about = "The rail beside your prompts in the transcript." },
    .{ .name = "user_card_accent", .about = "Accents in your prompt cards." },
    .{ .name = "inline_code", .about = "Inline code in replies." },
    .{ .name = "task_completed", .about = "The marker on completed task-list items in replies." },
    .{ .name = "heading", .about = "Markdown headings in replies. Left out, headings keep the text color in bold." },
    .{ .name = "quote", .about = "The rail of a quote in replies." },
    .{ .name = "list_marker", .about = "List markers in replies." },
    .{ .name = "rule", .about = "Horizontal rules in replies." },
    .{ .name = "tool_stdout", .about = "Standard output lines in expanded command output." },
    .{ .name = "tool_stderr", .about = "Standard error lines in expanded command output." },
    .{ .name = "link", .about = "Links in replies." },
    .{ .name = "agent_1", .about = "The first of six colors that tell agents apart, picked by agent name." },
    .{ .name = "agent_2", .about = "The second of six agent colors." },
    .{ .name = "agent_3", .about = "The third of six agent colors." },
    .{ .name = "agent_4", .about = "The fourth of six agent colors." },
    .{ .name = "agent_5", .about = "The fifth of six agent colors." },
    .{ .name = "agent_6", .about = "The sixth of six agent colors." },
    .{ .name = "diff_added_marker", .about = "The line numbers and signs of added lines. One hex color, with no bg, bold, or italic. Shown only when a theme is selected." },
    .{ .name = "diff_removed_marker", .about = "The line numbers and signs of removed lines. One hex color, with no bg, bold, or italic. Shown only when a theme is selected." },
    .{ .name = "foreground", .about = "The terminal's default text color while the theme shows: reply text and all else fx writes with no color of its own. One hex color." },
};

/// What each `syntax` slot colors, checked as `color_slot_docs` is.
const syntax_slot_docs = [_]SlotDoc{
    .{ .name = "keyword", .about = "Language keywords." },
    .{ .name = "string", .about = "Strings." },
    .{ .name = "number", .about = "Numbers." },
    .{ .name = "comment", .about = "Comments." },
    .{ .name = "function", .about = "Command names in shell commands, and names called in code." },
    .{ .name = "variable", .about = "$VAR, ${VAR}, and ~ in shell commands." },
    .{ .name = "operator", .about = "&&, redirects, pipes, and glob stars in shell commands." },
    .{ .name = "constant", .about = "Literals such as true, null, and None. Follows number when the theme sets that and not this." },
    .{ .name = "type", .about = "PascalCase names in code, which most languages use for types." },
    .{ .name = "punctuation", .about = "Brackets, commas, semicolons, dots, and colons in code." },
};

comptime {
    if (docsProblem(shared_theme.color_slot_names, &color_slot_docs)) |problem| @compileError(problem);
    if (docsProblem(&shared_theme.syntax_slot_names, &syntax_slot_docs)) |problem| @compileError(problem);
}

/// Why `docs` do not describe `names` one line each, naming the slot, or
/// null when they do.
fn docsProblem(comptime names: []const []const u8, comptime docs: []const SlotDoc) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    for (names) |name| {
        var found: usize = 0;
        for (docs) |doc| {
            if (!std.mem.eql(u8, doc.name, name)) continue;
            found += 1;
            if (doc.about.len == 0) return "theme slot " ++ name ++ " has an empty line in schema.zig";
        }
        if (found == 0) return "theme slot " ++ name ++ " has no line in schema.zig";
        if (found > 1) return "theme slot " ++ name ++ " has more than one line in schema.zig";
    }
    for (docs) |doc| {
        for (names) |name| {
            if (std.mem.eql(u8, doc.name, name)) break;
        } else return "schema.zig has a line for " ++ doc.name ++ ", which is not a theme slot";
    }
    return null;
}

test "the build names the theme slot whose schema line is missing, empty, doubled, or stray" {
    const names = [_][]const u8{ "hint", "dim" };
    comptime {
        if (docsProblem(&names, &.{ .{ .name = "hint", .about = "Hints." }, .{ .name = "dim", .about = "Dim." } }) != null) unreachable;
    }
    try std.testing.expectEqualStrings("theme slot dim has no line in schema.zig", comptime docsProblem(&names, &.{.{ .name = "hint", .about = "Hints." }}).?);
    try std.testing.expectEqualStrings("theme slot dim has an empty line in schema.zig", comptime docsProblem(&names, &.{ .{ .name = "hint", .about = "Hints." }, .{ .name = "dim", .about = "" } }).?);
    try std.testing.expectEqualStrings("theme slot hint has more than one line in schema.zig", comptime docsProblem(&names, &.{ .{ .name = "hint", .about = "A." }, .{ .name = "hint", .about = "B." }, .{ .name = "dim", .about = "Dim." } }).?);
    try std.testing.expectEqualStrings("schema.zig has a line for gone, which is not a theme slot", comptime docsProblem(&names, &.{ .{ .name = "hint", .about = "A." }, .{ .name = "dim", .about = "B." }, .{ .name = "gone", .about = "C." } }).?);
}

fn isSingleColor(name: []const u8) bool {
    for (shared_theme.single_color_slots) |single| {
        if (std.mem.eql(u8, name, single)) return true;
    }
    return false;
}

/// Writes the schema as indented JSON with a trailing newline.
pub fn write(writer: *std.Io.Writer) !void {
    var jw: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try field(&jw, "$schema", "https://json-schema.org/draft/2020-12/schema");
    try field(&jw, "$id", url);
    try field(&jw, "title", "fx theme");
    try field(&jw, "description", "A theme file in fx's own format, such as ~/.fx/themes/<name>.json. Every key is optional: a slot the file leaves out keeps the built-in color for its type. fx loads a file with keys it does not read, and fx theme check lists them. Generated by fx theme schema.");
    try field(&jw, "type", "object");
    try jw.objectField("properties");
    try jw.beginObject();
    // fx never reads the value, so any value loads.
    try jw.objectField("$schema");
    try jw.beginObject();
    try field(&jw, "description", "The schema this file follows: " ++ url ++ ". fx does not read it.");
    try jw.endObject();
    try jw.objectField("type");
    try jw.beginObject();
    try field(&jw, "description", "The mode the theme is for, dark or light in any case, and the built-in theme that gives the slots the file leaves out. Default: dark.");
    try field(&jw, "type", "string");
    try field(&jw, "pattern", "^([Dd][Aa][Rr][Kk]|[Ll][Ii][Gg][Hh][Tt])$");
    try jw.endObject();
    try jw.objectField("name");
    try jw.beginObject();
    try field(&jw, "description", "A name for the theme. The file's name is the one /theme and the theme setting take.");
    try field(&jw, "type", "string");
    try jw.objectField("minLength");
    try jw.write(1);
    try jw.endObject();
    try jw.objectField("background");
    try jw.beginObject();
    try field(&jw, "description", "The terminal's background while the theme shows. fx gives the terminal its own back when it quits, suspends, or switches to a theme without one. A theme with a background shows in a terminal of either mode, and its type is the mode fx and its programs use.");
    try field(&jw, "$ref", "#/$defs/color");
    try jw.endObject();
    try jw.objectField("colors");
    try slotObject(&jw, "Colors for fx's own text, by slot.", &color_slot_docs);
    try jw.objectField("syntax");
    try jw.beginObject();
    try field(&jw, "description", "Colors for code blocks in replies and shell commands in tool calls, or false to turn syntax highlighting off (true keeps it on).");
    try jw.objectField("oneOf");
    try jw.beginArray();
    try slotObject(&jw, "Colors for code, by slot.", &syntax_slot_docs);
    try jw.beginObject();
    try field(&jw, "type", "boolean");
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
    try additionalProperties(&jw);
    try jw.objectField("$defs");
    try writeDefs(&jw);
    try jw.endObject();
    try writer.writeByte('\n');
}

fn slotObject(jw: *std.json.Stringify, description: []const u8, docs: []const SlotDoc) !void {
    try jw.beginObject();
    try field(jw, "description", description);
    try field(jw, "type", "object");
    try jw.objectField("properties");
    try jw.beginObject();
    for (docs) |doc| {
        try jw.objectField(doc.name);
        try jw.beginObject();
        try field(jw, "description", doc.about);
        try field(jw, "$ref", if (isSingleColor(doc.name)) "#/$defs/single" else "#/$defs/style");
        try jw.endObject();
    }
    try jw.endObject();
    try additionalProperties(jw);
    try jw.endObject();
}

fn writeDefs(jw: *std.json.Stringify) !void {
    try jw.beginObject();
    try jw.objectField("color");
    try jw.beginObject();
    try field(jw, "description", "A hex color: #RGB or #RRGGBB. #RRGGBBFF, fully opaque, is the same color; fx takes no other alpha.");
    try field(jw, "type", "string");
    try field(jw, "pattern", "^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{6}[Ff]{2})$");
    try jw.endObject();
    try jw.objectField("single");
    try jw.beginObject();
    try field(jw, "description", "One hex color, or an object with fg alone. No bg, bold, or italic.");
    try jw.objectField("oneOf");
    try jw.beginArray();
    try jw.beginObject();
    try field(jw, "$ref", "#/$defs/color");
    try jw.endObject();
    try jw.beginObject();
    try field(jw, "type", "object");
    try jw.objectField("properties");
    try jw.beginObject();
    try jw.objectField("fg");
    try describedRef(jw, "The color.");
    for ([_][]const u8{ "bold", "italic" }) |name| {
        try jw.objectField(name);
        try jw.beginObject();
        try field(jw, "const", false);
        try jw.endObject();
    }
    try jw.endObject();
    try jw.objectField("required");
    try jw.write(&[_][]const u8{"fg"});
    try additionalProperties(jw);
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try jw.objectField("style");
    try jw.beginObject();
    try field(jw, "description", "A hex color for the text, or an object with fg, bg, bold, and italic. An object needs fg or bg. A plain color drops a slot's built-in bold.");
    try jw.objectField("oneOf");
    try jw.beginArray();
    try jw.beginObject();
    try field(jw, "$ref", "#/$defs/color");
    try jw.endObject();
    try jw.beginObject();
    try field(jw, "type", "object");
    try jw.objectField("properties");
    try jw.beginObject();
    try jw.objectField("fg");
    try describedRef(jw, "The text color.");
    try jw.objectField("bg");
    try describedRef(jw, "The background color behind the text.");
    try jw.objectField("bold");
    try describedType(jw, "boolean", "Bold text.");
    try jw.objectField("italic");
    try describedType(jw, "boolean", "Italic text.");
    try jw.endObject();
    try jw.objectField("anyOf");
    try jw.beginArray();
    for ([_][]const u8{ "fg", "bg" }) |name| {
        try jw.beginObject();
        try jw.objectField("required");
        try jw.write(&[_][]const u8{name});
        try jw.endObject();
    }
    try jw.endArray();
    try additionalProperties(jw);
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
}

fn describedRef(jw: *std.json.Stringify, description: []const u8) !void {
    try jw.beginObject();
    try field(jw, "description", description);
    try field(jw, "$ref", "#/$defs/color");
    try jw.endObject();
}

fn describedType(jw: *std.json.Stringify, json_type: []const u8, description: []const u8) !void {
    try jw.beginObject();
    try field(jw, "description", description);
    try field(jw, "type", json_type);
    try jw.endObject();
}

/// Editors mark a key fx does not read, as `fx theme check` warns of it.
fn additionalProperties(jw: *std.json.Stringify) !void {
    try jw.objectField("additionalProperties");
    try jw.write(false);
}

fn field(jw: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try jw.objectField(name);
    try jw.write(value);
}

test "the theme schema names every slot the parser reads, and no other" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const properties = parsed.value.object.get("properties").?.object;
    for (shared_theme.top_level_keys) |key| try std.testing.expect(properties.get(key) != null);
    try std.testing.expectEqual(shared_theme.top_level_keys.len, properties.count());
    const colors = properties.get("colors").?.object.get("properties").?.object;
    try std.testing.expectEqual(shared_theme.color_slot_names.len, colors.count());
    for (shared_theme.color_slot_names) |name| try std.testing.expect(colors.get(name) != null);
    try std.testing.expectEqualStrings("#/$defs/single", colors.get("foreground").?.object.get("$ref").?.string);
    try std.testing.expectEqualStrings("#/$defs/style", colors.get("statusline").?.object.get("$ref").?.string);
    try std.testing.expectEqualStrings("#/$defs/color", properties.get("background").?.object.get("$ref").?.string);
    const syntax = properties.get("syntax").?.object.get("oneOf").?.array.items[0].object.get("properties").?.object;
    try std.testing.expectEqual(shared_theme.syntax_slot_names.len, syntax.count());
}

test "the schema's single-color slots are the parser's" {
    for (shared_theme.single_color_slots) |name| try std.testing.expect(isSingleColor(name));
    try std.testing.expect(!isSingleColor("hint"));
}
