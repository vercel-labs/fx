//! Personal keyboard shortcuts from the profile's top-level `shortcuts` object.
//! Each key is a chord, as the chord module parses it. Each value is one action:
//! a string holding one fx command line, such as "/fast", or an object holding
//! a saved model preset. Parsing never reads the rest of the profile. One bad
//! entry rejects the whole map, so a caller that keeps its last good map never
//! loses shortcuts to a partial edit.

const std = @import("std");
const key_chord = @import("chord.zig");
const model_provider = @import("../config/model_provider.zig");
const durable_model = @import("../shared/durable_model.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

/// The one chord type. Config reads and writes chords only through shortcuts.zig.
pub const Chord = key_chord.Chord;

/// A key fx keeps for itself, with the reason, from the chord module's table.
pub const Reserved = key_chord.Reserved;

pub const max_model_bytes: usize = durable_model.max_bytes;

/// Longest chord text a shortcut key may hold, in bytes. This map owns the
/// limit; the settings store reads it from here.
pub const max_key_bytes: usize = 64;

/// Most shortcuts one profile may hold. A count bound, not a chord count: an
/// entry is about 1.2 KiB inline, and a map exists only when the profile sets
/// shortcuts, so the largest map is a few tens of KiB.
pub const max_entries: usize = 32;

/// Longest `command` text. It is one line typed by the user, so it shares the
/// single-line bound that model ids use.
pub const max_command_bytes: usize = durable_model.max_bytes;

/// What a chord text looks like, for the schema. It follows the chord module's
/// own grammar; the parser is the rule that counts.
pub const key_grammar_description = "A key chord: the modifiers ctrl, alt, shift, and super, each at most once and in any order, joined with +, then one key, such as ctrl+f, Alt+Shift+Left, or ctrl+. A plain key with no modifier is typing, not a chord.";

pub const ParseError = error{
    NotAnObject,
    TooManyShortcuts,
    UnknownChord,
    DuplicateChord,
    InvalidAction,
    UnknownAction,
    UnknownField,
    MissingField,
    InvalidProvider,
    InvalidModel,
    InvalidEffort,
    InvalidFastMode,
    InvalidCommand,
    RefusedCommand,
    ReservedChord,
};

const preset_fields = [_][]const u8{ "provider", "model", "effort", "fast_mode" };

pub const Preset = struct {
    provider: model_provider.ProviderId,
    model_bytes: [max_model_bytes]u8,
    model_len: u16,
    effort: types.ReasoningEffort,
    fast_mode: bool,

    pub fn model(self: *const Preset) []const u8 {
        return self.model_bytes[0..self.model_len];
    }
};

/// One fx slash command and its arguments, as one line. The text goes to fx's
/// command router, never to a shell, so arguments may hold any terminal-safe UTF-8.
pub const Command = struct {
    len: u16 = 0,
    bytes: [max_command_bytes]u8 = undefined,

    /// The command with its leading "/", borrowed from `self`.
    pub fn text(self: *const Command) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// What one shortcut runs: a fx command line, or a saved model preset.
pub const Action = union(enum) {
    command: Command,
    select_model: Preset,
};

pub const Entry = struct {
    chord: Chord,
    action: Action,
};

pub const Map = struct {
    entries_len: usize = 0,
    entries: [max_entries]Entry = undefined,

    pub fn clear(self: *Map) void {
        self.entries_len = 0;
    }

    pub fn items(self: *const Map) []const Entry {
        return self.entries[0..self.entries_len];
    }

    pub fn find(self: *const Map, chord: Chord) ?*const Entry {
        for (self.items()) |*entry| {
            if (entry.chord.eql(chord)) return entry;
        }
        return null;
    }
};

/// Longest explanation a rejected chord carries. Callers size their buffers to it.
pub const max_reason_bytes: usize = 256;

/// Says whether a fx command line may be bound to a key. The caller supplies the
/// rule: the command router and its registry live outside this folder.
pub const CommandRule = *const fn (command: []const u8) bool;

/// Where a rejected `shortcuts` value went wrong. Slices borrow from the
/// parsed JSON, so a caller copies them before that JSON is freed. `reserved`
/// is set when the chord is a key fx keeps for itself; `command` is set when
/// the command is one the rule refuses. Each says why.
pub const Problem = struct {
    chord: []const u8 = "",
    field: []const u8 = "",
    reserved: ?Reserved = null,
    command: ?[]const u8 = null,
};

/// Why the problem's chord is rejected, written into `buffer`. Null when the
/// problem names neither a reserved key nor a refused command.
pub fn problemReason(problem: Problem, buffer: []u8) ?[]const u8 {
    if (problem.reserved) |reserved| return reserved.chord.reservedMessage(buffer) orelse "that key is reserved for fx";
    if (problem.command) |command| {
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print("{s} is not available from shortcuts", .{command}) catch return "this command is not available from shortcuts";
        return writer.buffered();
    }
    return null;
}

/// The reserved table entry a chord text names, in any letter case, or null.
/// The chord module's canonical names are the only spellings compared, so this
/// finds every text `Chord.parseChecked` refuses as reserved.
pub fn reservedEntry(text: []const u8) ?Reserved {
    var buffer: [max_key_bytes]u8 = undefined;
    for (key_chord.reserved) |entry| {
        const name = entry.chord.format(&buffer) orelse continue;
        if (std.ascii.eqlIgnoreCase(text, name)) return entry;
    }
    return null;
}

/// Validates `value` against the `shortcuts` grammar without materializing a `Map`.
pub fn validateJsonObject(value: std.json.Value, rule: CommandRule) ParseError!void {
    var ignored: Problem = .{};
    return parseJsonObjectImpl(value, &ignored, rule, null);
}

/// Like `validateJsonObject`, and records the chord and field that failed.
pub fn validateJsonObjectChecked(value: std.json.Value, problem: *Problem, rule: CommandRule) ParseError!void {
    return parseJsonObjectImpl(value, problem, rule, null);
}

/// Parses `value` into `out` in place. On error, `out` is left unchanged.
pub fn parseJsonObjectInto(value: std.json.Value, rule: CommandRule, out: *Map) ParseError!void {
    var ignored: Problem = .{};
    return parseJsonObjectCheckedInto(value, &ignored, rule, out);
}

/// Like `parseJsonObjectInto`, and records the chord and field that failed.
/// Validates the full object before modifying `out` so a failing entry keeps
/// the caller's previous map intact.
pub fn parseJsonObjectCheckedInto(value: std.json.Value, problem: *Problem, rule: CommandRule, out: *Map) ParseError!void {
    return parseJsonObjectImpl(value, problem, rule, out);
}

fn parseJsonObjectImpl(value: std.json.Value, problem: *Problem, rule: CommandRule, out: ?*Map) ParseError!void {
    if (value != .object) return error.NotAnObject;
    if (value.object.count() > max_entries) return error.TooManyShortcuts;

    var chords: [max_entries]Chord = undefined;
    var count: usize = 0;
    var iterator = value.object.iterator();
    while (iterator.next()) |field| {
        problem.* = .{ .chord = field.key_ptr.* };
        if (field.key_ptr.*.len > max_key_bytes) return error.UnknownChord;
        const chord = Chord.parseChecked(field.key_ptr.*) catch |err| switch (err) {
            error.Malformed => return error.UnknownChord,
            error.Reserved => {
                problem.reserved = reservedEntry(field.key_ptr.*);
                return error.ReservedChord;
            },
        };
        for (chords[0..count]) |seen| {
            if (seen.eql(chord)) return error.DuplicateChord;
        }
        try fillActionChecked(field.value_ptr.*, problem, rule, null);
        chords[count] = chord;
        count += 1;
    }

    const dst = out orelse return;
    dst.entries_len = 0;
    var fill_iter = value.object.iterator();
    var idx: usize = 0;
    while (fill_iter.next()) |field| : (idx += 1) {
        dst.entries[idx].chord = chords[idx];
        var ignored: Problem = .{};
        fillActionChecked(field.value_ptr.*, &ignored, rule, &dst.entries[idx].action) catch unreachable;
    }
    dst.entries_len = count;
}

/// Validates one entry's action without returning a 1 KiB `Action` by value.
pub fn validateAction(value: std.json.Value, rule: CommandRule) ParseError!void {
    var ignored: Problem = .{};
    return fillActionChecked(value, &ignored, rule, null);
}

/// A string is one command line; an object is a model preset. Any other JSON
/// type is refused. The failing field is the chord's own entry, so a command
/// error names `shortcuts.<chord>` and never a field of the value.
fn fillActionChecked(value: std.json.Value, problem: *Problem, rule: CommandRule, out: ?*Action) ParseError!void {
    switch (value) {
        .string => |text| {
            if (out) |dst| {
                dst.* = .{ .command = .{ .len = 0, .bytes = undefined } };
                fillCommand(text, &dst.command) catch |err| return fail(problem, "", err);
            } else {
                fillCommand(text, null) catch |err| return fail(problem, "", err);
            }
            if (!rule(text)) {
                problem.command = text;
                return error.RefusedCommand;
            }
        },
        .object => |object| {
            if (out) |dst| {
                dst.* = .{ .select_model = undefined };
                try fillPreset(object, problem, &dst.select_model);
            } else {
                try fillPreset(object, problem, null);
            }
        },
        else => return fail(problem, "", error.InvalidAction),
    }
}

/// A command is "/name", then optional arguments, all on one line. Its name is
/// lowercase letters, digits, and hyphens, starting with a letter. The arguments
/// may hold any terminal-safe UTF-8.
fn fillCommand(text: []const u8, out: ?*Command) ParseError!void {
    if (text.len < 2 or text.len > max_command_bytes) return error.InvalidCommand;
    if (text[0] != '/' or text[text.len - 1] == ' ' or !text_utils.isTerminalSafe(text)) return error.InvalidCommand;
    const name_end = std.mem.findScalar(u8, text, ' ') orelse text.len;
    const name = text[1..name_end];
    if (name.len == 0 or !std.ascii.isLower(name[0])) return error.InvalidCommand;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-') return error.InvalidCommand;
    }
    if (out) |dst| {
        dst.len = @intCast(text.len);
        @memcpy(dst.bytes[0..text.len], text);
    }
}

/// Records the field that failed, so the caller can name it, and returns `err`.
fn fail(problem: *Problem, field: []const u8, err: ParseError) ParseError {
    problem.field = field;
    return err;
}

fn fillPreset(object: std.json.ObjectMap, problem: *Problem, out: ?*Preset) ParseError!void {
    for (object.keys()) |key| {
        if (!containsField(key)) return fail(problem, key, error.UnknownField);
    }

    const provider_value = object.get("provider") orelse return fail(problem, "provider", error.MissingField);
    if (provider_value != .string) return fail(problem, "provider", error.InvalidProvider);
    const provider = model_provider.parse(provider_value.string) orelse return fail(problem, "provider", error.InvalidProvider);
    if (provider == .configured) return fail(problem, "provider", error.InvalidProvider);

    const model_value = object.get("model") orelse return fail(problem, "model", error.MissingField);
    if (model_value != .string) return fail(problem, "model", error.InvalidModel);

    const effort_value = object.get("effort") orelse return fail(problem, "effort", error.MissingField);
    if (effort_value != .string) return fail(problem, "effort", error.InvalidEffort);
    const effort = types.ReasoningEffort.parse(effort_value.string) orelse return fail(problem, "effort", error.InvalidEffort);

    const fast_value = object.get("fast_mode") orelse return fail(problem, "fast_mode", error.MissingField);
    if (fast_value != .bool) return fail(problem, "fast_mode", error.InvalidFastMode);

    writePreset(provider, model_value.string, effort, fast_value.bool, out) catch |err| return fail(problem, "model", err);
}

/// The one rule for a preset's fields.
fn writePreset(
    provider: model_provider.ProviderId,
    model_text: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    out: ?*Preset,
) ParseError!void {
    if (provider == .configured) return error.InvalidProvider;
    durable_model.validate(model_text) catch return error.InvalidModel;
    if (!text_utils.isTerminalSafe(model_text)) return error.InvalidModel;

    if (out) |dst| {
        dst.provider = provider;
        dst.model_len = @intCast(model_text.len);
        @memcpy(dst.model_bytes[0..model_text.len], model_text);
        dst.effort = effort;
        dst.fast_mode = fast_mode;
    }
}

fn containsField(key: []const u8) bool {
    for (preset_fields) |field| {
        if (std.mem.eql(u8, field, key)) return true;
    }
    return false;
}

fn parseMapText(text: []const u8) !Map {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    var map: Map = .{};
    try parseJsonObjectInto(parsed.value, allowEveryCommand, &map);
    return map;
}

fn chordOf(text: []const u8) Chord {
    return Chord.parse(text).?;
}

const valid_text =
    \\{"ctrl+1":{"provider":"gateway","model":"openai/gpt-5","effort":"high","fast_mode":true},"alt+m":"/model"}
;

test "a chord parses the terminal keys with modifiers, in any case and modifier order" {
    try std.testing.expect(chordOf("ctrl+1").eql(chordOf("CTRL+1")));
    try std.testing.expect(chordOf("ctrl+f").eql(chordOf("Ctrl+F")));
    try std.testing.expect(chordOf("ctrl+.").eql(chordOf("CTRL+.")));
    try std.testing.expect(chordOf("ctrl++").eql(chordOf("ctrl++")));
    try std.testing.expect(chordOf("shift+ctrl+left").eql(chordOf("Ctrl+Shift+Left")));
    try std.testing.expect(Chord.parse("1") == null);
    try std.testing.expect(Chord.parse("f") == null);
    try std.testing.expect(Chord.parse("") == null);
    try std.testing.expect(Chord.parse("ctrl+") == null);
    try std.testing.expect(Chord.parse("ctrl+ab") == null);
    try std.testing.expect(Chord.parse("ctrl+ctrl+a") == null);
    try std.testing.expect(Chord.parse("bogus+a") == null);
}

test "a chord formats to the canonical spelling in modifier order" {
    var buffer: [max_key_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("ctrl+1", chordOf("CTRL+1").format(&buffer).?);
    try std.testing.expectEqualStrings("alt+m", chordOf("Alt+M").format(&buffer).?);
    try std.testing.expectEqualStrings("ctrl+shift+left", chordOf("Shift+Ctrl+Left").format(&buffer).?);
    try std.testing.expectEqualStrings("ctrl+.", chordOf("CTRL+.").format(&buffer).?);
}

test "map reads both action kinds and finds each chord" {
    const map = try parseMapText(valid_text);
    try std.testing.expectEqual(@as(usize, 2), map.items().len);

    const ctrl_one = map.find(chordOf("ctrl+1")).?;
    const preset = ctrl_one.action.select_model;
    try std.testing.expectEqualStrings("openai/gpt-5", preset.model());
    try std.testing.expectEqualStrings("high", preset.effort.label());
    try std.testing.expect(preset.fast_mode);
    try std.testing.expect(preset.provider == .gateway);

    const alt_m = map.find(chordOf("alt+m")).?;
    try std.testing.expectEqualStrings("/model", alt_m.action.command.text());
    try std.testing.expect(map.find(chordOf("ctrl+2")) == null);
}

test "a chord with a dot is a key, and the map keeps it" {
    const map = try parseMapText("{\"ctrl+.\":\"/fast\"}");
    try std.testing.expectEqualStrings("/fast", map.find(chordOf("ctrl+.")).?.action.command.text());
}

test "empty object is an empty map" {
    const map = try parseMapText("{}");
    try std.testing.expectEqual(@as(usize, 0), map.items().len);
}

test "one bad entry rejects the whole map" {
    try std.testing.expectError(error.NotAnObject, parseMapText("[]"));
    try std.testing.expectError(error.UnknownChord, parseMapText(
        \\{"1":"/model"}
    ));
    try std.testing.expectError(error.DuplicateChord, parseMapText(
        \\{"ctrl+1":"/model","CTRL+1":"/model"}
    ));
    try std.testing.expectError(error.InvalidCommand, parseMapText(
        \\{"alt+m":"open_model_picker"}
    ));
    try std.testing.expectError(error.InvalidAction, parseMapText(
        \\{"alt+m":5}
    ));
    try std.testing.expectError(error.UnknownField, parseMapText(
        \\{"alt+m":{"action":"open_model_picker","provider":"gateway"}}
    ));
}

test "a preset needs provider, model, effort, and fast_mode" {
    try std.testing.expectError(error.MissingField, parseMapText(
        \\{"ctrl+1":{"model":"m","effort":"high","fast_mode":true}}
    ));
    try std.testing.expectError(error.MissingField, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","effort":"high","fast_mode":true}}
    ));
    try std.testing.expectError(error.MissingField, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"m","fast_mode":true}}
    ));
    try std.testing.expectError(error.MissingField, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"m","effort":"high"}}
    ));
}

test "a preset rejects unknown fields and bad values" {
    try std.testing.expectError(error.UnknownField, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"m","effort":"high","fast_mode":true,"ultrafast_mode":true}}
    ));
    try std.testing.expectError(error.InvalidProvider, parseMapText(
        \\{"ctrl+1":{"provider":"nope provider","model":"m","effort":"high","fast_mode":true}}
    ));
    try std.testing.expectError(error.InvalidModel, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"","effort":"high","fast_mode":true}}
    ));
    try std.testing.expectError(error.InvalidEffort, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"m","effort":"high level","fast_mode":true}}
    ));
    try std.testing.expectError(error.InvalidFastMode, parseMapText(
        \\{"ctrl+1":{"provider":"gateway","model":"m","effort":"high","fast_mode":"yes"}}
    ));
}

test "the retired action field is refused, so no object is read as an action" {
    try std.testing.expectError(error.UnknownField, parseMapText(
        \\{"ctrl+1":{"action":"select_model","provider":"gateway","model":"m","effort":"high","fast_mode":true}}
    ));
    try std.testing.expectError(error.UnknownField, parseMapText(
        \\{"ctrl+2":{"action":"command","command":"/fast"}}
    ));
}

test "a map holds at most max_entries shortcuts" {
    const text = comptime blk: {
        var built: []const u8 = "{";
        for (0..max_entries + 1) |index| {
            const separator: []const u8 = if (index == 0) "" else ",";
            built = built ++ std.fmt.comptimePrint("{s}\"k{d}\":\"/model\"", .{ separator, index });
        }
        break :blk built ++ "}";
    };
    try std.testing.expectError(error.TooManyShortcuts, parseMapText(text));
}

test "a map holds exactly max_entries distinct chords" {
    const text = comptime blk: {
        var built: []const u8 = "{";
        for (0..max_entries) |index| {
            const separator: []const u8 = if (index == 0) "" else ",";
            const key: []const u8 = if (index < 26)
                &.{'a' + @as(u8, @intCast(index))}
            else
                &.{'0' + @as(u8, @intCast(index - 26))};
            built = built ++ std.fmt.comptimePrint("{s}\"alt+{s}\":\"/model\"", .{ separator, key });
        }
        break :blk built ++ "}";
    };
    const map = try parseMapText(text);
    try std.testing.expectEqual(max_entries, map.items().len);
    try std.testing.expect(map.find(chordOf("alt+a")) != null);
    try std.testing.expect(map.find(chordOf("alt+5")) != null);
}

test "a preset longer than the model limit is rejected" {
    const long_model = @as([durable_model.max_bytes + 1]u8, @splat('m'));
    const text = std.fmt.comptimePrint(
        "{{\"ctrl+1\":{{\"provider\":\"gateway\",\"model\":\"{s}\",\"effort\":\"high\",\"fast_mode\":true}}}}",
        .{long_model[0..]},
    );
    try std.testing.expectError(error.InvalidModel, parseMapText(text));
}

test "an empty map holds no entries" {
    const map: Map = .{};
    try std.testing.expect(map.items().len == 0);
}

test "a fast-mode toggle is the string /fast, and Ctrl+F is a chord in any letter case" {
    const map = try parseMapText("{\"CTRL+F\":\"/fast\"}");
    const entry = map.find(chordOf("ctrl+f")).?;
    try std.testing.expectEqualStrings("/fast", entry.action.command.text());
}

test "a command keeps its arguments whole, with punctuation and UTF-8" {
    const map = try parseMapText(
        \\{"ctrl+2":"/model gpt-5; ! ünïcode | x"}
    );
    const entry = map.find(chordOf("ctrl+2")).?;
    try std.testing.expectEqualStrings("/model gpt-5; ! ünïcode | x", entry.action.command.text());
}

test "a command is one slash line of terminal-safe text" {
    const refused = [_][]const u8{ "", "/", "fast", "/Fast", "/ fast", "/fast ", "/fast\n", "/fast\x1b[2J", "/fast\x7f", "/fast\xc2\x9b", "/fast\xff", "/-fast" };
    for (refused) |text| try std.testing.expectError(error.InvalidCommand, fillCommand(text, null));
    const accepted = [_][]const u8{ "/fast", "/model gpt-5", "/a-1 é ü ; !" };
    for (accepted) |text| {
        var cmd: Command = .{};
        try fillCommand(text, &cmd);
        try std.testing.expectEqualStrings(text, cmd.text());
    }
}

test "a shortcut value is a string or a preset object, nothing else" {
    try std.testing.expectError(error.InvalidAction, parseMapText("{\"ctrl+2\":7}"));
    try std.testing.expectError(error.InvalidAction, parseMapText("{\"ctrl+2\":[\"/fast\"]}"));
    try std.testing.expectError(error.InvalidAction, parseMapText("{\"ctrl+2\":null}"));
    try std.testing.expectError(error.MissingField, parseMapText(
        \\{"ctrl+2":{"provider":"gateway"}}
    ));
}

test "a reserved chord is refused as reserved, and keeps its reason" {
    try std.testing.expectError(error.ReservedChord, parseMapText("{\"ctrl+c\":\"/fast\"}"));
    try std.testing.expectError(error.ReservedChord, parseMapText("{\"CTRL+P\":\"/model\"}"));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"alt+m\":\"/model\",\"Ctrl+C\":\"/fast\"}", .{});
    defer parsed.deinit();
    var problem: Problem = .{};
    var map: Map = .{};
    try std.testing.expectError(error.ReservedChord, parseJsonObjectCheckedInto(parsed.value, &problem, allowEveryCommand, &map));
    try std.testing.expectEqualStrings("Ctrl+C", problem.chord);
    var buffer: [max_reason_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ctrl+c is reserved for fx: interrupts a running turn and exits",
        problem.reserved.?.chord.reservedMessage(&buffer).?,
    );
}

test "reservedEntry finds the reserved table entry in any letter case" {
    try std.testing.expect(reservedEntry("ctrl+c") != null);
    try std.testing.expect(reservedEntry("CTRL+P") != null);
    try std.testing.expect(reservedEntry("ctrl+f") == null);
}

fn allowEveryCommand(_: []const u8) bool {
    return true;
}

fn refusePermissions(command: []const u8) bool {
    return !std.mem.startsWith(u8, command, "/permissions");
}

test "a command the rule refuses fails the whole map and names the command" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"alt+m\":\"/model\",\"ctrl+u\":\"/permissions ask\"}", .{});
    defer parsed.deinit();
    var problem: Problem = .{};
    var map: Map = .{};
    try std.testing.expectError(error.RefusedCommand, parseJsonObjectCheckedInto(parsed.value, &problem, refusePermissions, &map));
    try std.testing.expectEqualStrings("ctrl+u", problem.chord);
    try std.testing.expectEqualStrings("/permissions ask", problem.command.?);
    var buffer: [max_reason_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/permissions ask is not available from shortcuts", problemReason(problem, &buffer).?);
    var small: [8]u8 = undefined;
    try std.testing.expectEqualStrings("this command is not available from shortcuts", problemReason(problem, &small).?);
}

test "shortcut map parses or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzShortcutMap, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            valid_text,
            "{}",
            "[]",
            "{\"alt+m\":\"/model\"}",
            "{\"alt+m\":\"/model\",\"ctrl+u\":\"/permissions ask\"}",
            "{\"ctrl+c\":\"/fast\"}",
            "{\"ctrl+1\":{\"provider\":\"gateway\",\"model\":\"m\",\"effort\":\"high\",\"fast_mode\":true}}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").shortcut_map.*),
    });
}

test "every saved input of the shortcut_map fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").shortcut_map, shortcut_map_buffer_bytes);
}

/// The most bytes of an input that `fuzzShortcutMap` reads. A saved input past it
/// reads as empty.
const shortcut_map_buffer_bytes = 4096;

/// Whatever bytes the profile holds, the map is refused or keeps its laws:
/// each chord is canonical and appears once, and each action keeps its own
/// rules for models and commands.
fn fuzzShortcutMap(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [shortcut_map_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{}) catch return;
    defer parsed.deinit();
    var problem: Problem = .{};
    var map: Map = .{};
    if (parseJsonObjectCheckedInto(parsed.value, &problem, allowEveryCommand, &map)) {
        try expectMapLaws(&map);
    } else |_| {}
    try expectRefusalLaws(parsed.value);
}

/// Under a rule that refuses some commands, the map keeps none of them, and a
/// refused or reserved chord carries a reason that fits its buffer and is safe
/// to draw.
fn expectRefusalLaws(value: std.json.Value) !void {
    var problem: Problem = .{};
    var map: Map = .{};
    parseJsonObjectCheckedInto(value, &problem, refusePermissions, &map) catch |err| {
        var reason_buffer: [max_reason_bytes]u8 = undefined;
        const reason = problemReason(problem, &reason_buffer);
        switch (err) {
            error.RefusedCommand => {
                const command = problem.command orelse return error.TestUnexpectedResult;
                try std.testing.expect(!refusePermissions(command));
                try std.testing.expect(text_utils.isTerminalSafe(reason orelse return error.TestUnexpectedResult));
            },
            error.ReservedChord => try std.testing.expect(text_utils.isTerminalSafe(reason orelse return error.TestUnexpectedResult)),
            else => try std.testing.expect(reason == null),
        }
        return;
    };
    for (map.items()) |entry| switch (entry.action) {
        .command => |command| try std.testing.expect(refusePermissions(command.text())),
        .select_model => {},
    };
}

fn expectMapLaws(map: *const Map) !void {
    try std.testing.expect(map.items().len <= max_entries);
    var buffer: [max_key_bytes]u8 = undefined;
    for (map.items(), 0..) |entry, index| {
        const canonical = entry.chord.format(&buffer) orelse return error.TestUnexpectedResult;
        try std.testing.expect(chordOf(canonical).eql(entry.chord));
        for (map.items()[index + 1 ..]) |other| {
            try std.testing.expect(!other.chord.eql(entry.chord));
        }
        switch (entry.action) {
            .command => |command| {
                try std.testing.expect(command.text().len > 1 and command.text()[0] == '/');
                try std.testing.expect(text_utils.isTerminalSafe(command.text()));
            },
            .select_model => |preset| {
                try std.testing.expect(preset.provider != .configured);
                try std.testing.expect(preset.model().len <= max_model_bytes);
                try durable_model.validate(preset.model());
                try std.testing.expect(text_utils.isTerminalSafe(preset.model()));
            },
        }
    }
}
