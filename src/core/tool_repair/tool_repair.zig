//! Validate, then repair, a model's tool call. The call is checked as sent,
//! and a call that passes is never changed. Only a call that fails is
//! repaired, and only at the fields the check named, with the repairs in a
//! fixed order. The repaired call is checked again: it is used only when it
//! passes, and otherwise the call stays as sent so the tool's own error
//! reaches the model.
//!
//! The module performs no I/O, reads no clock, and keeps no state. Every
//! result is allocated in the caller's arena.

const std = @import("std");
const json_depth = @import("../shared/json_depth.zig");
const json_number = @import("../mcp/json_number.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The largest arguments text the layer reads. Larger calls are left as sent.
pub const max_argument_bytes: usize = 1024 * 1024;
/// Deeper arguments are left as sent, so a parse never costs many times its bytes.
pub const max_argument_depth: usize = 64;

pub const Expected = enum {
    string,
    integer,
    number,
    boolean,
    object,
    array,
    /// An array of strings, which a bare string can stand for.
    string_array,
    /// A file system path, which is never a markdown link of itself.
    path,
};

/// One field of a tool's advertised input.
pub const Field = struct {
    name: []const u8,
    expected: Expected,
    required: bool = false,
};

/// What a tool's input must be, as its advertised schema says.
pub const Contract = struct {
    fields: []const Field,
    /// A field that the contract does not list is a problem.
    closed: bool = false,

    fn field(self: Contract, name: []const u8) ?Field {
        for (self.fields) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }
};

pub const Problem = struct {
    field: []const u8,
    /// What the field must hold, or null when the call must leave it out.
    expected: ?Expected,
    required: bool = false,
};

/// The repairs, in the order they are tried at a failing field.
pub const Kind = enum {
    null_for_optional,
    text_as_type,
    empty_object_for_array,
    bare_string_for_array,
    markdown_autolink_path,
    /// A repair that only the tool's own rules know.
    tool_rule,
};

pub const Applied = struct {
    field: []const u8,
    kind: Kind,
};

/// A tool's own rules, beyond what its contract can say. Every function is
/// optional and gets `context` back.
pub const ToolRules = struct {
    context: ?*const anyopaque = null,
    /// The tool's exact check. With it, a call is valid only when the tool
    /// accepts it, and the contract only names where to repair.
    accepts_fn: ?*const fn (context: ?*const anyopaque, scratch: Allocator, arguments_json: []const u8) Allocator.Error!bool = null,
    /// Adds the problems that only the tool's rules find, such as a field
    /// that another action of the tool takes.
    problems_fn: ?*const fn (context: ?*const anyopaque, arena: Allocator, object: std.json.ObjectMap, problems: *std.ArrayList(Problem)) Allocator.Error!void = null,
    /// A repair only this tool knows, tried after the shared ones. Returns
    /// the field it changed, or null.
    repair_fn: ?*const fn (context: ?*const anyopaque, arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 = null,
};

pub const Repaired = struct {
    arguments_json: []const u8,
    applied: []const Applied,
};

pub const Outcome = union(enum) {
    /// The call passed as sent and stays as it is.
    valid,
    repaired: Repaired,
    /// The call fails and no repair made it pass. It stays as sent.
    invalid,
};

/// Checks `arguments_json` as sent and repairs it only when it fails.
/// Arguments that are not one bounded JSON object are `invalid`: the paths
/// that read malformed calls own them.
pub fn validateThenRepair(
    arena: Allocator,
    contract: Contract,
    rules: ToolRules,
    arguments_json: []const u8,
) Allocator.Error!Outcome {
    if (arguments_json.len > max_argument_bytes) return .invalid;
    if (json_depth.exceedsDepth(arguments_json, max_argument_depth)) return .invalid;
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{
        .parse_numbers = false,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };
    if (value != .object) return .invalid;
    if (try accepts(arena, contract, rules, arguments_json, value.object)) return .valid;

    var applied: std.ArrayList(Applied) = .empty;
    for (0..max_repair_rounds) |_| {
        const before = applied.items.len;
        var problems: std.ArrayList(Problem) = .empty;
        try findProblems(arena, contract, rules, value.object, &problems);
        for (problems.items) |problem| {
            const kind = try repairAt(arena, &value.object, problem) orelse continue;
            try applied.append(arena, .{ .field = problem.field, .kind = kind });
        }
        if (rules.repair_fn) |repair| {
            if (try repair(rules.context, arena, &value.object)) |name| {
                try applied.append(arena, .{ .field = name, .kind = .tool_rule });
            }
        }
        if (applied.items.len == before) return .invalid;

        var out: std.Io.Writer.Allocating = .init(arena);
        text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
        const repaired_json = out.written();
        if (try accepts(arena, contract, rules, repaired_json, value.object)) {
            return .{ .repaired = .{ .arguments_json = repaired_json, .applied = applied.items } };
        }
    }
    return .invalid;
}

/// A tool's own repair can uncover a problem at another field, such as a
/// placeholder the new action does not take, so the shared repairs get one
/// more round after it.
const max_repair_rounds = 2;

fn accepts(
    arena: Allocator,
    contract: Contract,
    rules: ToolRules,
    arguments_json: []const u8,
    object: std.json.ObjectMap,
) Allocator.Error!bool {
    // A tool reads a path as any string, so its own check passes a path
    // that is a link to itself; the contract says what a path is.
    if (!pathsHold(contract, object)) return false;
    if (rules.accepts_fn) |check| return check(rules.context, arena, arguments_json);
    var problems: std.ArrayList(Problem) = .empty;
    try findProblems(arena, contract, rules, object, &problems);
    return problems.items.len == 0;
}

fn pathsHold(contract: Contract, object: std.json.ObjectMap) bool {
    for (contract.fields) |field| {
        if (field.expected != .path) continue;
        const value = object.get(field.name) orelse continue;
        if (value == .string and !holds(value, .path)) return false;
    }
    return true;
}

fn findProblems(
    arena: Allocator,
    contract: Contract,
    rules: ToolRules,
    object: std.json.ObjectMap,
    problems: *std.ArrayList(Problem),
) Allocator.Error!void {
    var entries = object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const field = contract.field(name) orelse {
            if (contract.closed) try problems.append(arena, .{ .field = name, .expected = null });
            continue;
        };
        if (!holds(entry.value_ptr.*, field.expected)) {
            try problems.append(arena, .{ .field = name, .expected = field.expected, .required = field.required });
        }
    }
    for (contract.fields) |field| {
        if (field.required and !object.contains(field.name)) {
            try problems.append(arena, .{ .field = field.name, .expected = field.expected, .required = true });
        }
    }
    if (rules.problems_fn) |find| try find(rules.context, arena, object, problems);
}

fn holds(value: std.json.Value, expected: Expected) bool {
    return switch (expected) {
        .string => value == .string,
        .path => value == .string and selfLinkAt(value.string, 0) == null,
        .integer => value == .integer or (value == .number_string and isIntegerText(value.number_string)),
        .number => value == .integer or value == .float or value == .number_string,
        .boolean => value == .bool,
        .object => value == .object,
        .array => value == .array,
        .string_array => value == .array and allStrings(value.array.items),
    };
}

fn allStrings(items: []const std.json.Value) bool {
    for (items) |item| {
        if (item != .string) return false;
    }
    return true;
}

fn isIntegerText(text: []const u8) bool {
    return std.mem.findAny(u8, text, ".eE") == null;
}

/// Tries each repair in order at one failing field, and returns the first
/// that applied. A missing field has nothing to repair.
fn repairAt(arena: Allocator, object: *std.json.ObjectMap, problem: Problem) Allocator.Error!?Kind {
    const value = object.getPtr(problem.field) orelse return null;
    if (!problem.required and isAbsentPlaceholder(value.*)) {
        _ = object.orderedRemove(problem.field);
        return .null_for_optional;
    }
    const expected = problem.expected orelse return null;
    if (value.* == .string) {
        if (try textAsType(arena, value.string, expected)) |decoded| {
            value.* = decoded;
            return .text_as_type;
        }
    }
    if ((expected == .array or expected == .string_array) and value.* == .object and value.object.count() == 0) {
        value.* = .{ .array = .init(arena) };
        return .empty_object_for_array;
    }
    if (expected == .string_array and value.* == .string) {
        var items: std.json.Array = .init(arena);
        try items.append(value.*);
        value.* = .{ .array = items };
        return .bare_string_for_array;
    }
    if (expected == .path and value.* == .string) {
        if (try unwrapSelfLinks(arena, value.string)) |path| {
            value.* = .{ .string = path };
            return .markdown_autolink_path;
        }
    }
    return null;
}

/// Moves `alias` to `field` when the call has no `field`, for a tool's
/// `repair_fn`, and returns `alias`, the field it changed. A call that sends
/// both is left as sent: which one it meant would be a guess.
pub fn moveAlias(arena: Allocator, object: *std.json.ObjectMap, alias: []const u8, field: []const u8) Allocator.Error!?[]const u8 {
    if (object.contains(field)) return null;
    const value = object.get(alias) orelse return null;
    _ = object.orderedRemove(alias);
    try object.put(arena, field, value);
    return alias;
}

/// A null, or text a model writes to mean no value.
pub fn isAbsentPlaceholder(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |text| blk: {
            const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
            break :blk std.ascii.eqlIgnoreCase(trimmed, "null") or std.ascii.eqlIgnoreCase(trimmed, "none");
        },
        else => false,
    };
}

/// `text` as a value of `expected`, when it is exactly one written as JSON
/// text, such as `"40"` for an integer or `"[\"a\"]"` for an array. Numbers
/// keep their text. Null for any other text and for a string type.
pub fn textAsType(arena: Allocator, text: []const u8, expected: Expected) Allocator.Error!?std.json.Value {
    switch (expected) {
        .string, .path => return null,
        .number, .integer => {
            const number = json_number.Number.parse(arena, text, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            if (expected == .integer and !number.isInteger()) return null;
            return .{ .number_string = text };
        },
        .boolean => {
            if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
            return null;
        },
        .array, .string_array, .object => {
            if (json_depth.exceedsDepth(text, max_argument_depth)) return null;
            const decoded = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
                .parse_numbers = false,
                .allocate = .alloc_always,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            const wanted: std.meta.Tag(std.json.Value) = if (expected == .object) .object else .array;
            if (std.meta.activeTag(decoded) != wanted) return null;
            if (expected == .string_array and !allStrings(decoded.array.items)) return null;
            return decoded;
        },
    }
}

const SelfLink = struct { start: usize, end: usize, label: []const u8 };

/// The first `[name](http://name)` or `[name](https://name)` at or after
/// `from`, the link a chat reply makes of a file name. A link whose text and
/// address differ is a real link and is not one.
fn selfLinkAt(text: []const u8, from: usize) ?SelfLink {
    var start = from;
    while (std.mem.findScalarPos(u8, text, start, '[')) |open| : (start = open + 1) {
        const close = std.mem.findScalarPos(u8, text, open + 1, ']') orelse return null;
        const label = text[open + 1 .. close];
        if (label.len == 0 or std.mem.findScalar(u8, label, '[') != null) continue;
        const rest = text[close + 1 ..];
        inline for (.{ "(http://", "(https://" }) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix) and
                std.mem.startsWith(u8, rest[prefix.len..], label) and
                rest.len > prefix.len + label.len and rest[prefix.len + label.len] == ')')
            {
                return .{ .start = open, .end = close + 1 + prefix.len + label.len + 1, .label = label };
            }
        }
    }
    return null;
}

/// `text` with each self link replaced by its name, or null when it has none.
fn unwrapSelfLinks(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var link = selfLinkAt(text, 0) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    while (true) {
        try out.appendSlice(arena, text[copied..link.start]);
        try out.appendSlice(arena, link.label);
        copied = link.end;
        link = selfLinkAt(text, copied) orelse break;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

const test_contract: Contract = .{
    .closed = true,
    .fields = &.{
        .{ .name = "path", .expected = .path, .required = true },
        .{ .name = "limit", .expected = .integer },
        .{ .name = "patterns", .expected = .string_array },
        .{ .name = "items", .expected = .array },
        .{ .name = "verbose", .expected = .boolean },
        .{ .name = "content", .expected = .string },
    },
};

fn expectOutcome(arguments: []const u8, expected: ?[]const u8, kinds: []const Kind) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const outcome = try validateThenRepair(arena_state.allocator(), test_contract, .{}, arguments);
    const wanted = expected orelse return std.testing.expect(outcome == .invalid);
    if (std.mem.eql(u8, wanted, arguments)) return std.testing.expect(outcome == .valid);
    try std.testing.expect(outcome == .repaired);
    try std.testing.expectEqualStrings(wanted, outcome.repaired.arguments_json);
    try std.testing.expectEqual(kinds.len, outcome.repaired.applied.len);
    for (kinds, outcome.repaired.applied) |kind, applied| try std.testing.expectEqual(kind, applied.kind);
}

test "a valid call is never changed, even when its text looks repairable" {
    // A string field keeps JSON-shaped text, a placeholder word, and a link.
    try expectOutcome("{\"path\":\"a.md\",\"content\":\"[\\\"a\\\",\\\"b\\\"]\"}", "{\"path\":\"a.md\",\"content\":\"[\\\"a\\\",\\\"b\\\"]\"}", &.{});
    try expectOutcome("{\"path\":\"a.md\",\"content\":\"null\"}", "{\"path\":\"a.md\",\"content\":\"null\"}", &.{});
    try expectOutcome("{\"path\":\"a.md\",\"content\":\"[a.md](http://a.md)\"}", "{\"path\":\"a.md\",\"content\":\"[a.md](http://a.md)\"}", &.{});
    try expectOutcome("{\"path\":\"[docs](https://example.com)\"}", "{\"path\":\"[docs](https://example.com)\"}", &.{});
}

test "each repair applies only at the field the check named" {
    try expectOutcome("{\"path\":\"a\",\"limit\":null}", "{\"path\":\"a\"}", &.{.null_for_optional});
    try expectOutcome("{\"path\":\"a\",\"limit\":\"None\"}", "{\"path\":\"a\"}", &.{.null_for_optional});
    try expectOutcome("{\"path\":\"a\",\"limit\":\"40\"}", "{\"path\":\"a\",\"limit\":40}", &.{.text_as_type});
    try expectOutcome("{\"path\":\"a\",\"verbose\":\"false\"}", "{\"path\":\"a\",\"verbose\":false}", &.{.text_as_type});
    try expectOutcome("{\"path\":\"a\",\"items\":{}}", "{\"path\":\"a\",\"items\":[]}", &.{.empty_object_for_array});
    try expectOutcome("{\"path\":\"a\",\"patterns\":\"*.zig\"}", "{\"path\":\"a\",\"patterns\":[\"*.zig\"]}", &.{.bare_string_for_array});
    try expectOutcome("{\"path\":\"/w/[notes.md](http://notes.md)\"}", "{\"path\":\"/w/notes.md\"}", &.{.markdown_autolink_path});
    try expectOutcome("{\"path\":\"[a](https://a)/[b.md](http://b.md)\"}", "{\"path\":\"a/b.md\"}", &.{.markdown_autolink_path});
    // A field the contract does not take is left out only when it holds no value.
    try expectOutcome("{\"path\":\"a\",\"other\":null}", "{\"path\":\"a\"}", &.{.null_for_optional});
}

test "a string array holds only strings" {
    try expectOutcome("{\"path\":\"a\",\"patterns\":[1]}", null, &.{});
    try expectOutcome("{\"path\":\"a\",\"patterns\":\"[0]\"}", "{\"path\":\"a\",\"patterns\":[\"[0]\"]}", &.{.bare_string_for_array});
}

test "an array written as JSON text is parsed before a bare string is wrapped" {
    try expectOutcome("{\"path\":\"a\",\"patterns\":\"[\\\"a\\\",\\\"b\\\"]\"}", "{\"path\":\"a\",\"patterns\":[\"a\",\"b\"]}", &.{.text_as_type});
}

test "a call no repair can fix stays as sent" {
    try expectOutcome("{\"limit\":3}", null, &.{});
    try expectOutcome("{\"path\":null}", null, &.{});
    try expectOutcome("{\"path\":\"a\",\"limit\":\"many\"}", null, &.{});
    try expectOutcome("{\"path\":\"a\",\"other\":\"x\"}", null, &.{});
    try expectOutcome("[1]", null, &.{});
    try expectOutcome("{\"path\":", null, &.{});
    try expectOutcome("{\"path\":" ++ text_utils.repeat("[", 70) ++ text_utils.repeat("]", 70) ++ "}", null, &.{});
}

const RulesProbe = struct {
    fn acceptsOnlyRun(_: ?*const anyopaque, _: Allocator, arguments_json: []const u8) Allocator.Error!bool {
        return std.mem.eql(u8, arguments_json, "{\"action\":\"run\",\"command\":\"ls -la\"}");
    }
    fn moveCommand(_: ?*const anyopaque, arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 {
        const action = object.get("action") orelse return null;
        if (action != .string or std.mem.eql(u8, action.string, "run")) return null;
        try object.put(arena, "command", action);
        try object.put(arena, "action", .{ .string = "run" });
        return "action";
    }
};

test "a tool's own check decides validity, and its own repair runs after the shared ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const contract: Contract = .{ .fields = &.{ .{ .name = "action", .expected = .string, .required = true }, .{ .name = "command", .expected = .string } } };
    const rules: ToolRules = .{ .accepts_fn = RulesProbe.acceptsOnlyRun, .repair_fn = RulesProbe.moveCommand };
    try std.testing.expect(try validateThenRepair(arena, contract, rules, "{\"action\":\"run\",\"command\":\"ls -la\"}") == .valid);
    const outcome = try validateThenRepair(arena, contract, rules, "{\"action\":\"ls -la\"}");
    try std.testing.expectEqualStrings("{\"action\":\"run\",\"command\":\"ls -la\"}", outcome.repaired.arguments_json);
    try std.testing.expectEqual(Kind.tool_rule, outcome.repaired.applied[0].kind);
    // A repair the tool's check still refuses leaves the call as sent.
    try std.testing.expect(try validateThenRepair(arena, contract, rules, "{\"action\":\"pwd\"}") == .invalid);
}

test "moveAlias renames an alias only when the call lacks its field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const contract: Contract = .{ .closed = true, .fields = &.{ .{ .name = "path", .expected = .path, .required = true }, .{ .name = "count", .expected = .integer } } };
    const Alias = struct {
        fn repair(_: ?*const anyopaque, repair_arena: Allocator, object: *std.json.ObjectMap) Allocator.Error!?[]const u8 {
            return moveAlias(repair_arena, object, "limit", "count");
        }
    };
    const rules: ToolRules = .{ .repair_fn = Alias.repair };
    const moved = try validateThenRepair(arena, contract, rules, "{\"limit\":\"2\",\"path\":\"a\"}");
    try std.testing.expectEqualStrings("{\"path\":\"a\",\"count\":2}", moved.repaired.arguments_json);
    try std.testing.expectEqual(Kind.tool_rule, moved.repaired.applied[0].kind);
    try std.testing.expectEqualStrings("limit", moved.repaired.applied[0].field);
    try std.testing.expect(try validateThenRepair(arena, contract, rules, "{\"path\":\"a\",\"count\":1,\"limit\":2}") == .invalid);
    try std.testing.expect(try validateThenRepair(arena, contract, rules, "{\"path\":\"a\",\"limt\":2}") == .invalid);
}

/// The most bytes of arguments text that `fuzzValidateThenRepair` reads.
const tool_input_repair_buffer_bytes = 4096;

/// Fuzzed arguments text never aborts, and a repaired call passes the check
/// it was repaired for.
fn fuzzValidateThenRepair(_: void, smith: *std.testing.Smith) !void {
    var buffer: [tool_input_repair_buffer_bytes]u8 = undefined;
    const arguments = buffer[0..smith.slice(&buffer)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try validateThenRepair(arena, test_contract, .{}, arguments)) {
        .valid, .invalid => {},
        .repaired => |result| {
            try std.testing.expect(result.applied.len > 0);
            try std.testing.expect(try validateThenRepair(arena, test_contract, .{}, result.arguments_json) == .valid);
        },
    }
}

test "fuzzed arguments are repaired only into a call that passes its check" {
    try std.testing.fuzz({}, fuzzValidateThenRepair, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"path\":\"a\",\"limit\":null}",
            "{\"path\":\"/w/[notes.md](http://notes.md)\",\"patterns\":\"[\\\"a\\\"]\"}",
            "{\"path\":\"a\",\"items\":{},\"verbose\":\"true\",\"other\":\"none\"}",
            "{\"path\":\"[[a](http://a)](http://[a](http://a))\"}",
        }) ++ @import("fuzz_corpus").tool_input_repair.*),
    });
}

test "every saved input of the tool_input_repair fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tool_input_repair, tool_input_repair_buffer_bytes);
}
