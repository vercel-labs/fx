const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_depth = @import("../shared/json_depth.zig");

pub fn parseToolArgsObject(alloc: std.mem.Allocator, args_json: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, args_json, .{});
    // The returned object map is backed by the parse allocation; callers should
    // use an arena or allocator lifetime that outlives all borrowed values.
    if (parsed.value != .object) return error.InvalidToolArguments;
    return parsed.value.object;
}

/// Some models send an object argument as JSON text. This reads the text back
/// into the object it names, allocated in `alloc`, and leaves any other value
/// as it is. Text that is not an object, or that nests deeper than tool input
/// may (`json_depth.max_depth`), is error.InvalidCompositeArgument.
pub fn normalizeCompositeObjectValue(
    alloc: std.mem.Allocator,
    value: *std.json.Value,
) !void {
    return normalizeCompositeValue(alloc, value, .object);
}

/// The array counterpart of normalizeCompositeObjectValue.
pub fn normalizeCompositeArrayValue(
    alloc: std.mem.Allocator,
    value: *std.json.Value,
) !void {
    return normalizeCompositeValue(alloc, value, .array);
}

fn normalizeCompositeValue(
    alloc: std.mem.Allocator,
    value: *std.json.Value,
    kind: std.meta.Tag(std.json.Value),
) !void {
    if (value.* != .string) return;
    // The gateway's depth check doesn't count brackets inside a string, and
    // std.json.Stringify stops at 256 levels, so text that nests deeper than
    // `json_depth.max_depth` is refused before it is read.
    if (json_depth.exceeds(value.string)) return error.InvalidCompositeArgument;
    const decoded = try std.json.parseFromSliceLeaky(
        std.json.Value,
        alloc,
        value.string,
        .{ .allocate = .alloc_always },
    );
    if (std.meta.activeTag(decoded) != kind) return error.InvalidCompositeArgument;
    value.* = decoded;
}

/// The arguments a call asks with: its `request` wrapper, read from JSON text
/// when the model wrote it as text, or else the arguments themselves. Null
/// when `request` is neither an object nor JSON text of one. Text read from
/// JSON is allocated in `alloc`.
pub fn unwrapRequest(alloc: std.mem.Allocator, args: std.json.ObjectMap) std.mem.Allocator.Error!?std.json.ObjectMap {
    var request = args.get("request") orelse return args;
    normalizeCompositeObjectValue(alloc, &request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (request) {
        .object => |object| object,
        else => null,
    };
}

pub fn requiredStringArg(args: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = args.get(key) orelse return error.InvalidToolArguments;
    if (value != .string) return error.InvalidToolArguments;
    return value.string;
}

pub fn optionalStringArg(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = args.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

/// Tool schemas that require every field tell the model to send null for the
/// fields its selected action does not use. Models routinely serialize that null
/// as the literal text "null", so readers treat it as the absence it expresses.
pub fn isNullPlaceholderText(text: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, &std.ascii.whitespace), "null");
}

/// A known field set to an empty string or false asks for nothing, so for an
/// action that does not take the field it means the same as leaving it out.
/// Some models fill every advertised field this way. Any other value can carry
/// intent, so decoders still check it.
pub fn isEmptyArgumentValue(value: std.json.Value) bool {
    return switch (value) {
        .bool => |flag| !flag,
        .string => |text| text.len == 0,
        else => false,
    };
}

/// Reads an optional string argument from a schema whose unused fields arrive as
/// nulls, so textual null placeholders read as absent instead of as a value.
pub fn nullablePlaceholderStringArg(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const text = optionalStringArg(args, key) orelse return null;
    if (isNullPlaceholderText(text)) return null;
    return text;
}

/// The shell command a monitor start runs, or null when it starts a reminder:
/// no command, a null placeholder such as "null" or " NULL ", or only spaces.
/// The monitor tool runs by this reading, and admission, presentation, and
/// preparation read a start the same way, so none of them can take a reminder
/// for a command. Borrows from `args`.
pub fn monitorStartCommand(args: std.json.ObjectMap) ?[]const u8 {
    return monitorStartCommandText(optionalStringArg(args, "command") orelse return null);
}

/// The same reading of a start's command text, for a caller that holds the
/// text, such as the transcript, which reads arguments without parsing them.
pub fn monitorStartCommandText(command: []const u8) ?[]const u8 {
    if (isNullPlaceholderText(command)) return null;
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return null;
    return command;
}

/// Whether a shell call runs a command, as the shell reads it. An action that
/// is not the string "run", such as JSON null or a number, is refused before
/// anything runs. A call with no action is a run only when it names a command
/// and its `session_id`, `chars`, and `force` ask for nothing: the shell
/// places such a call by its fields (src/tools/shell/shell.zig inferAction),
/// and refuses a command beside a session field, which could start a run or
/// act on the session. Unlike inferAction, this rule does not refuse a field
/// that no action takes. Borrows from `args`.
pub fn shellActionIsRun(args: std.json.ObjectMap) bool {
    if (args.get("action")) |action| return action == .string and std.mem.eql(u8, action.string, "run");
    if (nullablePlaceholderStringArg(args, "command") == null) return false;
    for ([_][]const u8{ "session_id", "chars", "force" }) |key| {
        if (shellFieldAsks(args, key)) return false;
    }
    return true;
}

/// Whether a shell field asks for something, as inferAction reads it: a
/// field of any type does, unless it is absent, JSON null, a null placeholder
/// such as "null", or empty (`isEmptyArgumentValue`).
fn shellFieldAsks(args: std.json.ObjectMap, key: []const u8) bool {
    const value = args.get(key) orelse return false;
    if (value == .null) return false;
    if (value == .string and isNullPlaceholderText(value.string)) return false;
    return !isEmptyArgumentValue(value);
}

/// The input a shell `interact` call sends, as the shell reads it: none for
/// no `chars`, an empty one, or a null placeholder, which the shell drops
/// before it runs (src/tools/shell/shell.zig elideKnownNullFields). Borrows
/// from `args`.
pub fn shellInteractChars(args: std.json.ObjectMap) ?[]const u8 {
    const chars = nullablePlaceholderStringArg(args, "chars") orelse return null;
    return if (chars.len == 0) null else chars;
}

pub fn optionalBoolArg(args: std.json.ObjectMap, key: []const u8) ?bool {
    const value = args.get(key) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

fn optionalIntArg(args: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = args.get(key) orelse return null;
    if (value != .integer) return null;
    return value.integer;
}

/// Reads a built-in tool's JSON arguments. The first problem becomes the
/// failure text the model receives, such as `read_file requires string field
/// "path"`, and the read returns error.InvalidArguments; `takeFailure` hands
/// that text, allocated in `alloc`, to the tool's decode result.
pub const ArgsDecoder = struct {
    /// Owns the failure text, which the decode result keeps. A decode copies
    /// every string it keeps from the parse into this allocator.
    alloc: std.mem.Allocator,
    /// Owns the parse tree, which the caller frees with the Parsed that parse
    /// returns. A decode passes its call's scratch allocator here, so a large
    /// argument does not stay in the turn.
    scratch: std.mem.Allocator,
    tool: []const u8,
    failure: ?[]u8 = null,

    const Error = std.mem.Allocator.Error || error{InvalidArguments};

    /// The parsed arguments, which must be an object; the caller deinits them.
    /// The tree is allocated in `scratch`. A parse error reads as invalid JSON;
    /// running out of memory is error.OutOfMemory.
    pub fn parse(self: *ArgsDecoder, args_json: []const u8) Error!std.json.Parsed(std.json.Value) {
        var parsed = std.json.parseFromSlice(std.json.Value, self.scratch, args_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("{s} arguments must be valid JSON", .{self.tool}),
        };
        errdefer parsed.deinit();
        if (parsed.value != .object) return self.fail("{s} arguments must be an object", .{self.tool});
        return parsed;
    }

    pub fn requiredString(self: *ArgsDecoder, args: std.json.ObjectMap, key: []const u8) Error![]const u8 {
        const value = args.get(key) orelse return self.fail("{s} requires string field \"{s}\"", .{ self.tool, key });
        if (value != .string) return self.stringFailure(key);
        return value.string;
    }

    /// A missing field and JSON null both read as not given.
    pub fn optionalString(self: *ArgsDecoder, args: std.json.ObjectMap, key: []const u8) Error!?[]const u8 {
        const value = args.get(key) orelse return null;
        return switch (value) {
            .null => null,
            .string => |text| text,
            else => self.stringFailure(key),
        };
    }

    /// Refuses a field outside `fields`, the names the tool's schema
    /// advertises, so a misspelled or unknown field never runs as if the
    /// call had left it out. A null asks for nothing and passes. The failure
    /// names every such field.
    pub fn onlyFields(self: *ArgsDecoder, args: std.json.ObjectMap, comptime fields: []const []const u8) Error!void {
        return self.checkFields(args, fields, &.{});
    }

    /// Refuses a call whose fields are wrong and names every problem in one
    /// failure, so the model can fix the call in one attempt: each field
    /// outside `fields`, as `onlyFields` reads them, and each of
    /// `required_strings` that is missing or not a string. A failure with one
    /// problem reads as `onlyFields` and `requiredString` word it alone.
    pub fn checkFields(
        self: *ArgsDecoder,
        args: std.json.ObjectMap,
        comptime fields: []const []const u8,
        comptime required_strings: []const []const u8,
    ) Error!void {
        var problems: FieldProblems = .{ .unknown = unknownFields(args, fields) };
        inline for (required_strings) |key| {
            if (args.get(key)) |value| {
                if (value != .string) problems.not_strings.add(key);
            } else problems.missing.add(key);
        }
        if (problems.none()) return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        problems.write(&out.writer, self.tool, comptime fieldList(fields)) catch return error.OutOfMemory;
        self.failure = try out.toOwnedSlice();
        return error.InvalidArguments;
    }

    fn stringFailure(self: *ArgsDecoder, key: []const u8) Error {
        return self.fail("{s} field \"{s}\" must be a string", .{ self.tool, key });
    }

    /// Records the failure text and returns error.InvalidArguments.
    fn fail(self: *ArgsDecoder, comptime fmt: []const u8, args: anytype) Error {
        self.failure = try self.alloc.print(fmt, args);
        return error.InvalidArguments;
    }

    /// The recorded failure text, owned by the caller, for error.InvalidArguments;
    /// an allocation failure stays an error.
    pub fn takeFailure(self: *ArgsDecoder, err: Error) std.mem.Allocator.Error![]u8 {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidArguments => {
                const failure = self.failure.?;
                self.failure = null;
                return failure;
            },
        };
    }
};

/// The most field names one failure lists in each group; it counts the rest.
const max_named_fields = 8;

/// The field names one group of a failure lists: the first
/// `max_named_fields`, borrowed, and how many there are in all.
pub const FieldNames = struct {
    names: [max_named_fields][]const u8 = undefined,
    count: usize = 0,

    pub fn add(self: *FieldNames, name: []const u8) void {
        if (self.count < max_named_fields) self.names[self.count] = name;
        self.count += 1;
    }

    /// The names a failure lists; it counts the rest with `unnamedCount`.
    pub fn named(self: *const FieldNames) []const []const u8 {
        return self.names[0..@min(self.count, max_named_fields)];
    }

    pub fn unnamedCount(self: *const FieldNames) usize {
        return self.count - self.named().len;
    }

    /// "has no field" or "has no fields", for the names that follow it.
    pub fn hasNoText(self: *const FieldNames) []const u8 {
        return if (self.count == 1) "has no field" else "has no fields";
    }

    /// The names as JSON text, such as `"a", "b", and 3 more`.
    pub fn format(self: FieldNames, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.named(), 0..) |name, index| {
            if (index > 0) try out.writeAll(", ");
            try fmt_rt.print(out, "{f}", .{std.json.fmt(name, .{})});
        }
        if (self.unnamedCount() > 0) try out.print(", and {d} more", .{self.unnamedCount()});
    }
};

/// Every field of `args` outside `fields` that asks for something. A null
/// asks for nothing, so it never counts. Borrows the names from `args`.
pub fn unknownFields(args: std.json.ObjectMap, fields: []const []const u8) FieldNames {
    var unknown: FieldNames = .{};
    var entries = args.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* == .null or isOneOf(entry.key_ptr.*, fields)) continue;
        unknown.add(entry.key_ptr.*);
    }
    return unknown;
}

/// Every field problem of one call, as `ArgsDecoder.checkFields` finds them.
const FieldProblems = struct {
    unknown: FieldNames = .{},
    missing: FieldNames = .{},
    not_strings: FieldNames = .{},

    fn none(self: *const FieldProblems) bool {
        return self.unknown.count + self.missing.count + self.not_strings.count == 0;
    }

    /// Such as `edit_file has no fields "old", "new"; requires string fields
    /// "old_string", "new_string"; its fields are path, old_string, new_string`.
    fn write(self: *const FieldProblems, out: *std.Io.Writer, tool: []const u8, field_list: []const u8) std.Io.Writer.Error!void {
        try out.writeAll(tool);
        var separator: []const u8 = " ";
        if (self.unknown.count > 0) {
            try fmt_rt.print(out, " {s} {f}", .{ self.unknown.hasNoText(), self.unknown });
            separator = "; ";
        }
        if (self.missing.count > 0) {
            try out.writeAll(separator);
            try out.writeAll(if (self.missing.count == 1) "requires string field " else "requires string fields ");
            try self.missing.format(out);
            separator = "; ";
        }
        if (self.not_strings.count > 0) {
            try out.writeAll(separator);
            try out.writeAll(if (self.not_strings.count == 1) "field " else "fields ");
            try self.not_strings.format(out);
            try out.writeAll(if (self.not_strings.count == 1) " must be a string" else " must be strings");
        }
        if (self.unknown.count > 0) try out.print("; its fields are {s}", .{field_list});
    }
};

pub fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// `fields` as the text a refusal lists them in, such as "path, count".
pub fn fieldList(comptime names: []const []const u8) []const u8 {
    var list: []const u8 = "";
    for (names, 0..) |name, index| list = list ++ (if (index == 0) "" else ", ") ++ name;
    return list;
}

test "onlyFields names each field a tool does not take, written as JSON text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args: ArgsDecoder = .{ .alloc = arena, .scratch = arena, .tool = "probe" };
    const fields = [_][]const u8{ "path", "count" };

    var parsed = try args.parse("{\"path\":\"a\",\"count\":1,\"skip\":null}");
    try args.onlyFields(parsed.value.object, &fields);

    parsed = try args.parse("{\"path\":\"a\",\"c\\u001bunt\":1,\"other\":2}");
    try std.testing.expectError(error.InvalidArguments, args.onlyFields(parsed.value.object, &fields));
    try std.testing.expectEqualStrings(
        "probe has no fields \"c\\u001bunt\", \"other\"; its fields are path, count",
        try args.takeFailure(error.InvalidArguments),
    );
}

test "onlyFields names every field a tool does not take, and counts past eight" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args: ArgsDecoder = .{ .alloc = arena, .scratch = arena, .tool = "probe" };
    const fields = [_][]const u8{ "path", "count" };

    var parsed = try args.parse("{\"path\":\"a\",\"cnt\":1,\"skip\":null,\"limit\":2}");
    try std.testing.expectError(error.InvalidArguments, args.onlyFields(parsed.value.object, &fields));
    try std.testing.expectEqualStrings(
        "probe has no fields \"cnt\", \"limit\"; its fields are path, count",
        try args.takeFailure(error.InvalidArguments),
    );

    parsed = try args.parse("{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1,\"i\":1,\"j\":1}");
    try std.testing.expectError(error.InvalidArguments, args.checkFields(parsed.value.object, &fields, &.{"path"}));
    try std.testing.expectEqualStrings(
        "probe has no fields \"a\", \"b\", \"c\", \"d\", \"e\", \"f\", \"g\", \"h\", and 2 more; requires string field \"path\"; its fields are path, count",
        try args.takeFailure(error.InvalidArguments),
    );

    // Eight names fit with nothing counted; the ninth is counted, not named.
    parsed = try args.parse("{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1}");
    try std.testing.expectError(error.InvalidArguments, args.onlyFields(parsed.value.object, &fields));
    try std.testing.expectEqualStrings(
        "probe has no fields \"a\", \"b\", \"c\", \"d\", \"e\", \"f\", \"g\", \"h\"; its fields are path, count",
        try args.takeFailure(error.InvalidArguments),
    );
    parsed = try args.parse("{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1,\"i\":1}");
    try std.testing.expectError(error.InvalidArguments, args.onlyFields(parsed.value.object, &fields));
    try std.testing.expectEqualStrings(
        "probe has no fields \"a\", \"b\", \"c\", \"d\", \"e\", \"f\", \"g\", \"h\", and 1 more; its fields are path, count",
        try args.takeFailure(error.InvalidArguments),
    );
}

fn decodeEveryWrongFieldAllocation(alloc: std.mem.Allocator) !void {
    var decoder: ArgsDecoder = .{ .alloc = alloc, .scratch = alloc, .tool = "demo_tool" };
    var parsed = decoder.parse("{\"pth\":\"a\",\"count\":[],\"x\\u001b\":1,\"skip\":null}") catch |err| {
        alloc.free(try decoder.takeFailure(err));
        return;
    };
    defer parsed.deinit();
    decoder.checkFields(parsed.value.object, &.{ "path", "count", "name" }, &.{ "path", "count", "name" }) catch |err| {
        alloc.free(try decoder.takeFailure(err));
        return;
    };
    return error.TestExpectedFailure;
}

test "checkFields keeps allocation failures as errors and leaks nothing" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, decodeEveryWrongFieldAllocation, .{});
}

test "parseToolArgsObject parses object roots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try parseToolArgsObject(arena, "{\"path\":\"src/main.zig\"}");

    try std.testing.expectEqualStrings("src/main.zig", args.get("path").?.string);
}

test "parseToolArgsObject rejects non-object roots" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.InvalidToolArguments, parseToolArgsObject(arena, "[]"));
}

test "requiredStringArg rejects missing and wrong-type values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try parseToolArgsObject(arena, "{\"path\":\"src/main.zig\",\"count\":3}");

    try std.testing.expectEqualStrings("src/main.zig", try requiredStringArg(args, "path"));
    try std.testing.expectError(error.InvalidToolArguments, requiredStringArg(args, "missing"));
    try std.testing.expectError(error.InvalidToolArguments, requiredStringArg(args, "count"));
}

test "optional typed args return payloads only for matching tags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try parseToolArgsObject(arena, "{\"name\":\"fx\",\"enabled\":true,\"count\":3,\"other\":1.25}");

    try std.testing.expectEqualStrings("fx", optionalStringArg(args, "name").?);
    try std.testing.expect(optionalStringArg(args, "missing") == null);
    try std.testing.expect(optionalStringArg(args, "enabled") == null);

    try std.testing.expectEqual(true, optionalBoolArg(args, "enabled").?);
    try std.testing.expect(optionalBoolArg(args, "missing") == null);
    try std.testing.expect(optionalBoolArg(args, "name") == null);

    try std.testing.expectEqual(@as(i64, 3), optionalIntArg(args, "count").?);
    try std.testing.expect(optionalIntArg(args, "missing") == null);
    try std.testing.expect(optionalIntArg(args, "other") == null);
}

test "null placeholder reads treat textual nulls as absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try parseToolArgsObject(
        arena,
        "{\"cwd\":\"null\",\"profile\":\" NULL \",\"shell\":null,\"command\":\"echo null\",\"dir\":\"nullify\"}",
    );

    try std.testing.expect(nullablePlaceholderStringArg(args, "cwd") == null);
    try std.testing.expect(nullablePlaceholderStringArg(args, "profile") == null);
    try std.testing.expect(nullablePlaceholderStringArg(args, "shell") == null);
    try std.testing.expect(nullablePlaceholderStringArg(args, "missing") == null);
    try std.testing.expectEqualStrings("echo null", nullablePlaceholderStringArg(args, "command").?);
    try std.testing.expectEqualStrings("nullify", nullablePlaceholderStringArg(args, "dir").?);
    try std.testing.expectEqualStrings("null", optionalStringArg(args, "cwd").?);
}

test "a monitor start's command and a shell interact's chars read as their tools read them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "null", " NULL ", "\tnull\n", "", "  ", "\r\n" }) |text| {
        try std.testing.expectEqual(@as(?[]const u8, null), monitorStartCommandText(text));
    }
    // A vertical tab is no space the monitor tool trims, so it is a command.
    try std.testing.expectEqualStrings("\x0b", monitorStartCommandText("\x0b").?);
    try std.testing.expectEqualStrings("echo null", monitorStartCommandText("echo null").?);

    const check = try parseToolArgsObject(arena, "{\"action\":\"interact\",\"chars\":\" null \"}");
    try std.testing.expectEqual(@as(?[]const u8, null), shellInteractChars(check));
    const empty = try parseToolArgsObject(arena, "{\"action\":\"interact\",\"chars\":\"\"}");
    try std.testing.expectEqual(@as(?[]const u8, null), shellInteractChars(empty));
    // The shell trims a placeholder before it compares, so "null\n" sends nothing too.
    const trimmed = try parseToolArgsObject(arena, "{\"action\":\"interact\",\"chars\":\"null\\n\"}");
    try std.testing.expectEqual(@as(?[]const u8, null), shellInteractChars(trimmed));
    const send = try parseToolArgsObject(arena, "{\"action\":\"interact\",\"chars\":\"y\\n\"}");
    try std.testing.expectEqualStrings("y\n", shellInteractChars(send).?);
}

test "a shell call runs a command only with no action or the action run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { json: []const u8, runs: bool };
    for ([_]Case{
        .{ .json = "{\"command\":\"ls\"}", .runs = true },
        .{ .json = "{\"action\":\"run\",\"command\":\"ls\"}", .runs = true },
        .{ .json = "{\"action\":\"stop\",\"command\":\"ls\"}", .runs = false },
        .{ .json = "{\"action\":null,\"command\":\"ls\"}", .runs = false },
        .{ .json = "{\"action\":7,\"command\":\"ls\"}", .runs = false },
        .{ .json = "{\"action\":\"null\",\"command\":\"ls\"}", .runs = false },
        // With no action, the shell places a call by its fields (inferAction):
        // a command beside a session field could start a run or act on the
        // session, so the shell refuses it, and nothing names no action.
        .{ .json = "{\"session_id\":\"shell-1\",\"command\":\"ls\"}", .runs = false },
        .{ .json = "{\"command\":\"ls\",\"force\":true}", .runs = false },
        .{ .json = "{\"command\":\"ls\",\"chars\":\"y\"}", .runs = false },
        // A session field of the wrong type still asks for something, so the shell refuses the call.
        .{ .json = "{\"command\":\"ls\",\"session_id\":7}", .runs = false },
        .{ .json = "{\"command\":\"ls\",\"force\":\"true\"}", .runs = false },
        .{ .json = "{\"command\":\"ls\",\"chars\":5}", .runs = false },
        .{ .json = "{\"command\":\"ls\",\"session_id\":\"\",\"chars\":\"\",\"force\":false}", .runs = true },
        .{ .json = "{\"session_id\":\"shell-1\",\"chars\":\"y\\n\"}", .runs = false },
        .{ .json = "{}", .runs = false },
        .{ .json = "{\"command\":null}", .runs = false },
        // Empty or null placeholder session fields ask for nothing.
        .{ .json = "{\"command\":\"python3\",\"session_id\":null,\"chars\":\"null\",\"force\":false}", .runs = true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.json});
        try std.testing.expectEqual(case.runs, shellActionIsRun(try parseToolArgsObject(arena, case.json)));
    }
}

test "only an empty string or false counts as an empty argument value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const args = try parseToolArgsObject(
        arena_state.allocator(),
        "{\"empty\":\"\",\"off\":false,\"space\":\" \",\"on\":true,\"zero\":0,\"none\":null,\"list\":[],\"object\":{}}",
    );

    try std.testing.expect(isEmptyArgumentValue(args.get("empty").?));
    try std.testing.expect(isEmptyArgumentValue(args.get("off").?));
    for ([_][]const u8{ "space", "on", "zero", "none", "list", "object" }) |name| {
        try std.testing.expect(!isEmptyArgumentValue(args.get(name).?));
    }
}

test "composite object normalization preserves objects and decodes JSON strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var object = std.json.Value{ .object = try parseToolArgsObject(
        arena,
        "{\"kind\":\"executable\",\"path\":\"/bin/bash\"}",
    ) };
    try normalizeCompositeObjectValue(arena, &object);
    try std.testing.expectEqualStrings("/bin/bash", object.object.get("path").?.string);

    var encoded = std.json.Value{ .string = "{\"kind\":\"executable\",\"path\":\"/bin/zsh\"}" };
    try normalizeCompositeObjectValue(arena, &encoded);
    try std.testing.expectEqualStrings("/bin/zsh", encoded.object.get("path").?.string);

    var invalid = std.json.Value{ .string = "[]" };
    try std.testing.expectError(
        error.InvalidCompositeArgument,
        normalizeCompositeObjectValue(arena, &invalid),
    );
}

test "composite array normalization preserves arrays and decodes JSON strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var array = try std.json.parseFromSliceLeaky(std.json.Value, arena, "[1,2]", .{});
    try normalizeCompositeArrayValue(arena, &array);
    try std.testing.expectEqual(@as(usize, 2), array.array.items.len);

    var encoded = std.json.Value{ .string = "[{\"question\":\"Q\"}]" };
    try normalizeCompositeArrayValue(arena, &encoded);
    try std.testing.expectEqualStrings("Q", encoded.array.items[0].object.get("question").?.string);

    var number = std.json.Value{ .integer = 3 };
    try normalizeCompositeArrayValue(arena, &number);
    try std.testing.expectEqual(@as(i64, 3), number.integer);

    var object_text = std.json.Value{ .string = "{}" };
    try std.testing.expectError(
        error.InvalidCompositeArgument,
        normalizeCompositeArrayValue(arena, &object_text),
    );
    var not_json = std.json.Value{ .string = "not json" };
    try std.testing.expectError(
        error.SyntaxError,
        normalizeCompositeArrayValue(arena, &not_json),
    );
}

fn nestedText(arena: std.mem.Allocator, opener: []const u8, inner: []const u8, closer: []const u8, levels: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (0..levels) |_| try out.writer.writeAll(opener);
    try out.writer.writeAll(inner);
    for (0..levels) |_| try out.writer.writeAll(closer);
    return out.written();
}

test "a request wrapper is read as an object or as JSON text of one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = struct {
        fn wrapper(alloc: std.mem.Allocator, args_json: []const u8) !?std.json.ObjectMap {
            const args = try std.json.parseFromSliceLeaky(std.json.Value, alloc, args_json, .{});
            return unwrapRequest(alloc, args.object);
        }
    }.wrapper;

    const flat = (try read(arena, "{\"action\":\"run\"}")).?;
    try std.testing.expectEqualStrings("run", flat.get("action").?.string);
    const object = (try read(arena, "{\"request\":{\"action\":\"run\"}}")).?;
    try std.testing.expectEqualStrings("run", object.get("action").?.string);
    const text = (try read(arena, "{\"request\":\"{\\\"action\\\":\\\"run\\\"}\"}")).?;
    try std.testing.expectEqualStrings("run", text.get("action").?.string);

    // Anything else names no arguments, including an object encoded twice and
    // text nested deeper than tool input may be.
    const twice = try std.json.Stringify.valueAlloc(arena, "{\"action\":\"run\"}", .{});
    const deep = try nestedText(arena, "{\"a\":", "1", "}", json_depth.max_depth + 1);
    for ([_][]const u8{ "[1]", "x", "null", "", twice, deep }) |request_text| {
        const args_json = try std.json.Stringify.valueAlloc(arena, .{ .request = request_text }, .{});
        try std.testing.expect(try read(arena, args_json) == null);
    }
    try std.testing.expect(try read(arena, "{\"request\":[1]}") == null);
    try std.testing.expect(try read(arena, "{\"request\":null}") == null);
}

test "composite normalization refuses text nested deeper than tool input may be" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var deepest_object = std.json.Value{ .string = try nestedText(arena, "{\"a\":", "1", "}", json_depth.max_depth) };
    try normalizeCompositeObjectValue(arena, &deepest_object);
    try std.testing.expect(deepest_object == .object);
    var deepest_array = std.json.Value{ .string = try nestedText(arena, "[", "1", "]", json_depth.max_depth) };
    try normalizeCompositeArrayValue(arena, &deepest_array);
    try std.testing.expect(deepest_array == .array);

    // std.json.Stringify stops at 256 levels, so a deeper value must never be read.
    for ([_]usize{ json_depth.max_depth + 1, 300 }) |levels| {
        var object = std.json.Value{ .string = try nestedText(arena, "{\"a\":", "1", "}", levels) };
        try std.testing.expectError(error.InvalidCompositeArgument, normalizeCompositeObjectValue(arena, &object));
        var array = std.json.Value{ .string = try nestedText(arena, "[", "1", "]", levels) };
        try std.testing.expectError(error.InvalidCompositeArgument, normalizeCompositeArrayValue(arena, &array));
    }
}

fn expectDecoderFailure(expected: []const u8, comptime read: fn (*ArgsDecoder, std.json.ObjectMap) ArgsDecoder.Error!void, args_json: []const u8) !void {
    const alloc = std.testing.allocator;
    var decoder: ArgsDecoder = .{ .alloc = alloc, .scratch = alloc, .tool = "demo_tool" };
    var parsed = decoder.parse(args_json) catch |err| {
        const failure = try decoder.takeFailure(err);
        defer alloc.free(failure);
        return std.testing.expectEqualStrings(expected, failure);
    };
    defer parsed.deinit();
    read(&decoder, parsed.value.object) catch |err| {
        const failure = try decoder.takeFailure(err);
        defer alloc.free(failure);
        try std.testing.expectEqual(null, decoder.failure);
        return std.testing.expectEqualStrings(expected, failure);
    };
    return error.TestExpectedFailure;
}

fn readNothing(_: *ArgsDecoder, _: std.json.ObjectMap) ArgsDecoder.Error!void {
    return error.InvalidArguments;
}

fn readRequiredPath(decoder: *ArgsDecoder, args: std.json.ObjectMap) ArgsDecoder.Error!void {
    _ = try decoder.requiredString(args, "path");
}

fn readOptionalPath(decoder: *ArgsDecoder, args: std.json.ObjectMap) ArgsDecoder.Error!void {
    _ = try decoder.optionalString(args, "path");
}

test "ArgsDecoder reports each argument problem as the tool's failure text" {
    try expectDecoderFailure("demo_tool arguments must be valid JSON", readNothing, "{");
    try expectDecoderFailure("demo_tool arguments must be an object", readNothing, "[1]");
    try expectDecoderFailure("demo_tool requires string field \"path\"", readRequiredPath, "{}");
    try expectDecoderFailure("demo_tool field \"path\" must be a string", readRequiredPath, "{\"path\":7}");
    try expectDecoderFailure("demo_tool field \"path\" must be a string", readRequiredPath, "{\"path\":null}");
    try expectDecoderFailure("demo_tool field \"path\" must be a string", readOptionalPath, "{\"path\":[]}");
}

test "ArgsDecoder reads present strings and treats missing or null optional strings as absent" {
    const alloc = std.testing.allocator;
    var decoder: ArgsDecoder = .{ .alloc = alloc, .scratch = alloc, .tool = "demo_tool" };
    var parsed = try decoder.parse("{\"path\":\"a.txt\",\"mode\":null}");
    defer parsed.deinit();
    const args = parsed.value.object;
    try std.testing.expectEqualStrings("a.txt", try decoder.requiredString(args, "path"));
    try std.testing.expectEqualStrings("a.txt", (try decoder.optionalString(args, "path")).?);
    try std.testing.expectEqual(null, try decoder.optionalString(args, "mode"));
    try std.testing.expectEqual(null, try decoder.optionalString(args, "include"));
    try std.testing.expectEqual(null, decoder.failure);
}

fn decodeRequiredPathAllocation(alloc: std.mem.Allocator) !void {
    var decoder: ArgsDecoder = .{ .alloc = alloc, .scratch = alloc, .tool = "demo_tool" };
    var parsed = decoder.parse("{\"path\":3}") catch |err| {
        alloc.free(try decoder.takeFailure(err));
        return;
    };
    defer parsed.deinit();
    _ = decoder.requiredString(parsed.value.object, "path") catch |err| {
        alloc.free(try decoder.takeFailure(err));
        return;
    };
    return error.TestExpectedFailure;
}

test "ArgsDecoder keeps allocation failures as errors and leaks nothing" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, decodeRequiredPathAllocation, .{});
}

test "ArgsDecoder.parse returns OutOfMemory when the parse runs out of memory, and bad JSON stays invalid" {
    var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = 0 };
    var decoder: ArgsDecoder = .{ .alloc = std.testing.allocator, .scratch = once.allocator(), .tool = "demo_tool" };
    try std.testing.expectError(error.OutOfMemory, decoder.parse("{\"path\":\"a.txt\"}"));
    try std.testing.expect(once.induced);
    try std.testing.expectEqual(null, decoder.failure);

    var bad: ArgsDecoder = .{ .alloc = std.testing.allocator, .scratch = std.testing.allocator, .tool = "demo_tool" };
    try std.testing.expectError(error.InvalidArguments, bad.parse("{"));
    const failure = try bad.takeFailure(error.InvalidArguments);
    defer std.testing.allocator.free(failure);
    try std.testing.expectEqualStrings("demo_tool arguments must be valid JSON", failure);
}
