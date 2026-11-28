//! Tests for the files of the `sh.fx` specification in this folder. The copy of ACP's version 1
//! schema in `acp/v1/` must match agent-client-protocol commit `7ec5185c18ca` byte for byte, and
//! every schema file must parse as a JSON object. `sh-fx.schema.json` must use the JSON Schema
//! draft of ACP's schema and state the naming rules of `sh-fx.md`, and the names and JSON
//! examples in `sh-fx.md` must follow those rules and parse. `README.md` in this folder says how
//! to move the ACP copy to a newer commit.

const std = @import("std");

const SpecFile = struct {
    path: []const u8,
    bytes: []const u8,
};

fn specFile(comptime path: []const u8) SpecFile {
    return .{ .path = path, .bytes = @embedFile(path) };
}

const acp_license = specFile("acp/v1/LICENSE");
const acp_meta = specFile("acp/v1/meta.json");
const acp_meta_unstable = specFile("acp/v1/meta.unstable.json");
const acp_schema = specFile("acp/v1/schema.json");
const acp_schema_unstable = specFile("acp/v1/schema.unstable.json");
const fx_schema = specFile("sh-fx.schema.json");
const fx_spec = specFile("sh-fx.md");

const PinnedFile = struct {
    file: SpecFile,
    /// The lowercase hex SHA-256 of the file at the pinned ACP commit.
    sha256: *const [64]u8,
};

const pinned_files = [_]PinnedFile{
    .{
        .file = acp_license,
        .sha256 = "f250d08cee4549b22b3b4aaaf3a743473336fd280316df5d0340717e5127a221",
    },
    .{
        .file = acp_meta,
        .sha256 = "061edb6efa8fb2aa2792459a86ec7268de5fe665bba48b2ffe7939df01481f88",
    },
    .{
        .file = acp_meta_unstable,
        .sha256 = "dc99f7006087ad5d32e40c019326854b379eaa95963a6497c366f2a371966f0d",
    },
    .{
        .file = acp_schema,
        .sha256 = "e747a7bec3c02708b70885bf3cccac5c72fa421390dd7e85758fd61e33b1ae21",
    },
    .{
        .file = acp_schema_unstable,
        .sha256 = "cff9aa6f463eccfff38c0918fc57ada6efd1952a2b7868baba432b5dc8aaeb59",
    },
};

const json_files = [_]SpecFile{ acp_meta, acp_meta_unstable, acp_schema, acp_schema_unstable, fx_schema };

/// Returns the field `name` of `value`, or null when `value` is not an object or has no such field.
fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

/// Returns the field `field_name` of `value`, which is parsed from `file_name`. A missing field
/// prints both names before the test fails, so the failure says what to fix.
fn requireField(value: std.json.Value, file_name: []const u8, field_name: []const u8) !std.json.Value {
    return field(value, field_name) orelse {
        std.debug.print("{s} is missing field {s}\n", .{ file_name, field_name });
        return error.TestUnexpectedResult;
    };
}

/// Like `requireField`, and also fails when the field is not a string.
fn requireStringField(value: std.json.Value, file_name: []const u8, field_name: []const u8) ![]const u8 {
    const found = try requireField(value, file_name, field_name);
    if (found != .string) {
        std.debug.print("{s} field {s} is not a string\n", .{ file_name, field_name });
        return error.TestUnexpectedResult;
    }
    return found.string;
}

test "requireField and requireStringField fail on a missing field, a non-object, and a non-string" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"text\": \"x\", \"count\": 1}", .{});
    defer parsed.deinit();
    try std.testing.expect((try requireField(parsed.value, "test.json", "count")) == .integer);
    try std.testing.expectEqualStrings("x", try requireStringField(parsed.value, "test.json", "text"));
    try std.testing.expectError(error.TestUnexpectedResult, requireField(parsed.value, "test.json", "missing"));
    try std.testing.expectError(error.TestUnexpectedResult, requireField(.null, "test.json", "text"));
    try std.testing.expectError(error.TestUnexpectedResult, requireStringField(parsed.value, "test.json", "count"));
    try std.testing.expectError(error.TestUnexpectedResult, requireStringField(parsed.value, "test.json", "missing"));
}

/// Reports whether `values` is an object with `want` among its string values. ACP's `meta.json`
/// lists methods this way, keyed by a Rust identifier, such as `"session_prompt": "session/prompt"`.
fn hasStringValue(values: std.json.Value, want: []const u8) bool {
    if (values != .object) return false;
    for (values.object.values()) |value| {
        if (value == .string and std.mem.eql(u8, value.string, want)) return true;
    }
    return false;
}

/// The regular expressions that `sh-fx.schema.json` gives for sh.fx names. Zig has no regular
/// expression engine, so `isMethodName` and `isKeyName` check the same forms by hand.
const method_name_pattern = "^_sh\\.fx/[a-z][a-z0-9_]*/[a-z][a-z0-9_]*$";
const key_name_pattern = "^sh\\.fx/[a-z][A-Za-z0-9]*$";

/// Reports whether `name` is `_sh.fx/` followed by an `<area>/<action>` pair of snake_case segments.
fn isMethodName(name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, name, "_sh.fx/") orelse return false;
    var segments = std.mem.splitScalar(u8, rest, '/');
    var count: usize = 0;
    while (segments.next()) |segment| : (count += 1) {
        if (segment.len == 0 or !std.ascii.isLower(segment[0])) return false;
        for (segment[1..]) |c| {
            if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
        }
    }
    return count == 2;
}

/// Reports whether `name` is `sh.fx/` followed by one camelCase segment, the form of capability
/// names and `_meta` keys.
fn isKeyName(name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, name, "sh.fx/") orelse return false;
    if (rest.len == 0 or !std.ascii.isLower(rest[0])) return false;
    for (rest[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn parseSpecFile(file: SpecFile) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, file.bytes, .{}) catch |err| {
        std.debug.print("{s} does not parse as JSON\n", .{file.path});
        return err;
    };
}

test "the ACP copy matches the files of the pinned commit" {
    for (pinned_files) |pinned| {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pinned.file.bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        std.testing.expectEqualStrings(pinned.sha256, &hex) catch |err| {
            std.debug.print("{s} differs from the pinned ACP commit\n", .{pinned.file.path});
            return err;
        };
    }
}

test "every schema file parses as a JSON object" {
    for (json_files) |file| {
        const parsed = try parseSpecFile(file);
        defer parsed.deinit();
        if (parsed.value != .object) {
            std.debug.print("{s} is not a JSON object\n", .{file.path});
            return error.TestUnexpectedResult;
        }
    }
}

test "ACP's method lists are version 1 and the unstable list includes every stable method" {
    const stable = try parseSpecFile(acp_meta);
    defer stable.deinit();
    const unstable = try parseSpecFile(acp_meta_unstable);
    defer unstable.deinit();

    const stable_version = try requireField(stable.value, acp_meta.path, "version");
    try std.testing.expect(stable_version == .integer and stable_version.integer == 1);
    const unstable_version = try requireField(unstable.value, acp_meta_unstable.path, "version");
    try std.testing.expect(unstable_version == .integer and unstable_version.integer == 1);
    try std.testing.expect(hasStringValue(try requireField(stable.value, acp_meta.path, "agentMethods"), "session/prompt"));
    try std.testing.expect(hasStringValue(try requireField(stable.value, acp_meta.path, "clientMethods"), "session/update"));

    for ([_][]const u8{ "agentMethods", "clientMethods", "protocolMethods" }) |list| {
        const stable_list = try requireField(stable.value, acp_meta.path, list);
        const unstable_list = try requireField(unstable.value, acp_meta_unstable.path, list);
        try std.testing.expect(stable_list == .object);
        try std.testing.expect(unstable_list == .object);
        for (stable_list.object.values()) |method| {
            try std.testing.expect(method == .string);
            if (!hasStringValue(unstable_list, method.string)) {
                std.debug.print("{s} is stable but missing from the unstable {s}\n", .{ method.string, list });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "the unstable ACP schema includes every stable type" {
    const stable = try parseSpecFile(acp_schema);
    defer stable.deinit();
    const unstable = try parseSpecFile(acp_schema_unstable);
    defer unstable.deinit();

    const stable_defs = try requireField(stable.value, acp_schema.path, "$defs");
    const unstable_defs = try requireField(unstable.value, acp_schema_unstable.path, "$defs");
    try std.testing.expect(stable_defs == .object and unstable_defs == .object);
    try std.testing.expect(stable_defs.object.count() > 0);
    for (stable_defs.object.keys()) |name| {
        if (!unstable_defs.object.contains(name)) {
            std.debug.print("{s} is a stable type but missing from the unstable schema\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "sh-fx.schema.json uses the JSON Schema draft of ACP's schema" {
    const acp = try parseSpecFile(acp_schema);
    defer acp.deinit();
    const fx = try parseSpecFile(fx_schema);
    defer fx.deinit();

    const acp_draft = try requireStringField(acp.value, acp_schema.path, "$schema");
    const fx_draft = try requireStringField(fx.value, fx_schema.path, "$schema");
    try std.testing.expectEqualStrings(acp_draft, fx_draft);

    const fx_defs = try requireField(fx.value, fx_schema.path, "$defs");
    try std.testing.expect(fx_defs == .object);
}

test "isMethodName accepts the documented method names and rejects others" {
    for ([_][]const u8{
        "_sh.fx/session/steer",
        "_sh.fx/session/follow_up",
        "_sh.fx/session/steer2",
        "_sh.fx/journal/append",
    }) |name| try std.testing.expect(isMethodName(name));
    for ([_][]const u8{
        "_sh.fx/steer",
        "sh.fx/session/steer",
        "_sh.fx/Session/steer",
        "_sh.fx/session/followUp",
        "_sh.fx/session/",
        "_sh.fx//steer",
        "_sh.fx/session/steer/",
        "_sh.fx/session/2steer",
        "_sh.fx/a/b/c",
        "",
        "_sh.fx/s\u{e9}ssion/steer",
        "_sh.fx/session/steer\n",
    }) |name| try std.testing.expect(!isMethodName(name));
}

test "isKeyName accepts the documented key names and rejects others" {
    for ([_][]const u8{ "sh.fx/steering", "sh.fx/journalSeq", "sh.fx/steering2" }) |name| {
        try std.testing.expect(isKeyName(name));
    }
    for ([_][]const u8{
        "sh.fx/journal_seq",
        "sh.fx/JournalSeq",
        "_sh.fx/steering",
        "sh.fx/",
        "sh.fx/a/b",
        "fx/steering",
        "sh.fx/2steering",
        "",
        "sh.fx/st\u{e9}ering",
        "sh.fx/steering\n",
    }) |name| try std.testing.expect(!isKeyName(name));
}

test "the name patterns in sh-fx.schema.json equal this file's pattern constants" {
    const parsed = try parseSpecFile(fx_schema);
    defer parsed.deinit();
    const defs = try requireField(parsed.value, fx_schema.path, "$defs");

    for ([_]struct { type_name: []const u8, pattern: []const u8 }{
        .{ .type_name = "MethodName", .pattern = method_name_pattern },
        .{ .type_name = "CapabilityName", .pattern = key_name_pattern },
        .{ .type_name = "MetaKey", .pattern = key_name_pattern },
    }) |expected| {
        const def = field(defs, expected.type_name) orelse {
            std.debug.print("sh-fx.schema.json has no {s} type\n", .{expected.type_name});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings("string", stringField(def, "type") orelse "");
        try std.testing.expectEqualStrings(expected.pattern, stringField(def, "pattern") orelse "");
    }
}

/// Checks one entry of a capability map: a `$ref` to the `Capability` type.
fn expectCapabilityValue(value: std.json.Value) !void {
    try std.testing.expect(value == .object);
    try std.testing.expectEqualStrings("#/$defs/Capability", stringField(value, "$ref") orelse "");
}

/// Reports whether a schema object closes its keys to every name it does not list: `additionalProperties`
/// is `false`. An absent value, `true`, or a schema object leaves the other keys open.
fn closesOtherKeys(schema: std.json.Value) bool {
    const additional = field(schema, "additionalProperties") orelse return false;
    return additional == .bool and !additional.bool;
}

test "the capability maps in sh-fx.schema.json check sh.fx keys and leave other keys open" {
    const parsed = try parseSpecFile(fx_schema);
    defer parsed.deinit();
    const defs = try requireField(parsed.value, fx_schema.path, "$defs");

    for ([_][]const u8{ "AgentCapabilitiesMeta", "ClientCapabilitiesMeta" }) |type_name| {
        const def = try requireField(defs, fx_schema.path, type_name);
        try std.testing.expectEqualStrings("object", stringField(def, "type") orelse "");
        if (closesOtherKeys(def)) {
            std.debug.print("{s} sets additionalProperties to false, which rejects other vendors' keys\n", .{type_name});
            return error.TestUnexpectedResult;
        }
        const properties = try requireField(def, fx_schema.path, "properties");
        try std.testing.expect(properties == .object);
        for (properties.object.keys(), properties.object.values()) |name, value| {
            if (!isKeyName(name)) {
                std.debug.print("{s} lists {s}, which is not an sh.fx capability name\n", .{ type_name, name });
                return error.TestUnexpectedResult;
            }
            try expectCapabilityValue(value);
        }

        const property_names = try requireField(def, fx_schema.path, "propertyNames");
        const if_pattern = stringField(field(property_names, "if") orelse .null, "pattern") orelse "";
        const then_pattern = stringField(field(property_names, "then") orelse .null, "pattern") orelse "";
        try std.testing.expectEqualStrings("^sh\\.fx/", if_pattern);
        try std.testing.expectEqualStrings(key_name_pattern, then_pattern);

        const pattern_properties = try requireField(def, fx_schema.path, "patternProperties");
        try std.testing.expect(pattern_properties == .object and pattern_properties.object.count() == 1);
        try std.testing.expectEqualStrings("^sh\\.fx/", pattern_properties.object.keys()[0]);
        try expectCapabilityValue(pattern_properties.object.values()[0]);
    }
    const capability = try requireField(defs, fx_schema.path, "Capability");
    try std.testing.expectEqualStrings("object", stringField(capability, "type") orelse "");
    if (closesOtherKeys(capability)) {
        std.debug.print("Capability sets additionalProperties to false, which rejects the optional fields a capability may grow\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "closesOtherKeys is true only when additionalProperties is false" {
    const cases = [_]struct { json: []const u8, closes: bool }{
        .{ .json = "{}", .closes = false },
        .{ .json = "{\"additionalProperties\": true}", .closes = false },
        .{ .json = "{\"additionalProperties\": false}", .closes = true },
        .{ .json = "{\"additionalProperties\": {\"type\": \"string\"}}", .closes = false },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.closes, closesOtherKeys(parsed.value));
    }
}

/// Fails on the first key of a `_meta` object under `value` that is not an sh.fx key name.
fn expectMetaKeyNames(value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            for (object.keys(), object.values()) |key, child| {
                if (std.mem.eql(u8, key, "_meta")) try expectMetaObjectKeys(child);
                try expectMetaKeyNames(child);
            }
        },
        .array => |array| for (array.items) |child| try expectMetaKeyNames(child),
        else => {},
    }
}

fn expectMetaObjectKeys(meta: std.json.Value) !void {
    if (meta != .object) {
        std.debug.print("sh-fx.md has a _meta value that is not a JSON object\n", .{});
        return error.TestUnexpectedResult;
    }
    for (meta.object.keys()) |key| {
        if (!isKeyName(key)) {
            std.debug.print("sh-fx.md has the _meta key {s}, which is not an sh.fx key name\n", .{key});
            return error.TestUnexpectedResult;
        }
    }
}

test "every JSON example in sh-fx.md parses as a JSON object with sh.fx _meta keys" {
    const fence = "```json\n";
    var examples: usize = 0;
    var rest = fx_spec.bytes;
    while (std.mem.find(u8, rest, fence)) |start| {
        const body = rest[start + fence.len ..];
        const end = std.mem.find(u8, body, "\n```") orelse {
            std.debug.print("sh-fx.md has a JSON example that never closes\n", .{});
            return error.TestUnexpectedResult;
        };
        examples += 1;
        const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, body[0..end], .{}) catch |err| {
            std.debug.print("JSON example {d} in sh-fx.md does not parse\n", .{examples});
            return err;
        };
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        try expectMetaKeyNames(parsed.value);
        rest = body[end..];
    }
    try std.testing.expect(examples > 0);
}

/// Returns the text of the `## ` section of `doc` titled `title`, up to the next `## ` heading.
fn section(doc: []const u8, comptime title: []const u8) ?[]const u8 {
    const heading = "\n## " ++ title ++ "\n";
    const start = (std.mem.find(u8, doc, heading) orelse return null) + heading.len;
    const end = if (std.mem.find(u8, doc[start..], "\n## ")) |offset| start + offset else doc.len;
    return doc[start..end];
}

/// Returns the text inside one pair of backticks that wraps all of `cell`, or null.
fn codeCell(cell: []const u8) ?[]const u8 {
    if (cell.len < 3 or cell[0] != '`' or cell[cell.len - 1] != '`') return null;
    const inner = cell[1 .. cell.len - 1];
    return if (std.mem.findScalar(u8, inner, '`') == null) inner else null;
}

/// The most rows the names table in sh-fx.md may have. The test keeps them in fixed arrays.
const max_names_table_rows: usize = 64;

/// The parts of a names-table row split on `|`: the empty text before the first bar, the four
/// cells, and the empty text after the last bar.
const names_row_parts: usize = 6;

/// Returns the trimmed parts of a names-table row, or null when the row has a different number of
/// parts or lacks the bar at its start or its end.
fn namesRowCells(line: []const u8) ?[names_row_parts][]const u8 {
    var cells: [names_row_parts][]const u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, line, '|');
    while (count < cells.len) : (count += 1) {
        const part = parts.next() orelse return null;
        cells[count] = std.mem.trim(u8, part, " ");
    }
    if (parts.next() != null) return null;
    if (cells[0].len != 0 or cells[names_row_parts - 1].len != 0) return null;
    return cells;
}

/// What a names table check got wrong. For `error.MalformedNamesRow`, `line` is the row, so the test
/// that calls the check can show it. The checks print nothing themselves.
const NamesTableFailure = struct {
    line: []const u8 = "",
};

/// Checks every row of a names table and returns how many rows it has. Any line with a bar is a
/// row, so a row that lacks an outer bar is checked too and not skipped.
fn checkNamesTable(
    table: []const u8,
    agent_methods: std.json.Value,
    client_methods: std.json.Value,
    failure: *NamesTableFailure,
) !usize {
    var olds: [max_names_table_rows][]const u8 = undefined;
    var news: [max_names_table_rows][]const u8 = undefined;
    var rows: usize = 0;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        if (std.mem.findScalar(u8, line, '|') == null) continue;
        if (std.mem.startsWith(u8, line, "| Today |") or std.mem.startsWith(u8, line, "| --- |")) continue;
        if (rows == max_names_table_rows) return error.NamesTableTooLong;
        const cells = namesRowCells(line);
        const old = if (cells) |row| codeCell(row[1]) else null;
        const new = if (cells) |row| codeCell(row[3]) else null;
        if (old == null or new == null) {
            failure.line = line;
            return error.MalformedNamesRow;
        }
        try checkNameRow(old.?, new.?, cells.?[2], agent_methods, client_methods, olds[0..rows], news[0..rows]);
        olds[rows] = old.?;
        news[rows] = new.?;
        rows += 1;
    }
    return rows;
}

/// Checks a names table against the method lists in ACP's `meta.json` and returns its row count.
fn checkNamesTableAgainstAcp(table: []const u8, failure: *NamesTableFailure) !usize {
    const meta = try parseSpecFile(acp_meta);
    defer meta.deinit();
    const agent_methods = field(meta.value, "agentMethods") orelse return error.TestUnexpectedResult;
    const client_methods = field(meta.value, "clientMethods") orelse return error.TestUnexpectedResult;
    return checkNamesTable(table, agent_methods, client_methods, failure);
}

/// Expects `checkNamesTableAgainstAcp` to fail with `expected` on `table`.
fn expectNamesTableError(expected: anyerror, table: []const u8) !void {
    var failure: NamesTableFailure = .{};
    try std.testing.expectError(expected, checkNamesTableAgainstAcp(table, &failure));
}

/// Returns a names table of `count` rows, each with its own names, for the row cap.
fn namesTableWithRows(comptime count: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    var table: []const u8 = "";
    for (0..count) |index| {
        table = table ++ std.fmt.comptimePrint(
            "| `libfx/op{d}` | client to fx, request | `_sh.fx/session/op{d}` | Does one thing |\n",
            .{ index, index },
        );
    }
    return table;
}

test "the table of names in use today gives each name one valid new name" {
    const table = section(fx_spec.bytes, "Names in use today") orelse {
        std.debug.print("sh-fx.md has no \"Names in use today\" section\n", .{});
        return error.TestUnexpectedResult;
    };
    var failure: NamesTableFailure = .{};
    const rows = checkNamesTableAgainstAcp(table, &failure) catch |err| {
        switch (err) {
            error.MalformedNamesRow => std.debug.print("sh-fx.md has a malformed row in its names table: {s}\n", .{failure.line}),
            error.NamesTableTooLong => std.debug.print("sh-fx.md names table has more than {d} rows, which is more than this test holds\n", .{max_names_table_rows}),
            else => {},
        }
        return err;
    };
    try std.testing.expect(rows > 0);
}

test "a names table row has both outer bars and exactly four cells" {
    try std.testing.expect(namesRowCells("| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |") != null);
    for ([_][]const u8{
        "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text | extra",
        "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds | text",
        "`libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |",
    }) |line| try std.testing.expect(namesRowCells(line) == null);
}

test "a names table rejects a row without an opening bar" {
    try expectNamesTableError(error.MalformedNamesRow, "`libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |");
}

test "a names table rejects a repeated name" {
    try expectNamesTableError(error.TestUnexpectedResult,
        \\| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |
        \\| `libfx/steer` | client to fx, request | `_sh.fx/session/other` | Adds text |
        \\
    );
}

test "a names table rejects an unknown direction" {
    try expectNamesTableError(error.TestUnexpectedResult, "| `libfx/steer` | client to server, request | `_sh.fx/session/steer` | Adds text |");
}

test "a names table of exactly the row cap passes and one more row fails" {
    var failure: NamesTableFailure = .{};
    const rows = try checkNamesTableAgainstAcp(comptime namesTableWithRows(max_names_table_rows), &failure);
    try std.testing.expectEqual(max_names_table_rows, rows);
    try expectNamesTableError(error.NamesTableTooLong, comptime namesTableWithRows(max_names_table_rows + 1));
}

/// Checks one row of the names table: a known direction, an old name that is not already an sh.fx
/// name, a new name that is an sh.fx method or a standard ACP method sent the same way, and names
/// that no earlier row used.
fn checkNameRow(
    old: []const u8,
    new: []const u8,
    direction: []const u8,
    agent_methods: std.json.Value,
    client_methods: std.json.Value,
    seen_olds: []const []const u8,
    seen_news: []const []const u8,
) !void {
    const to_fx = std.mem.cutPrefix(u8, direction, "client to fx, ");
    const kind = to_fx orelse std.mem.cutPrefix(u8, direction, "fx to client, ") orelse "";
    if (!std.mem.eql(u8, kind, "request") and !std.mem.eql(u8, kind, "notification")) {
        std.debug.print("{s} has the unknown direction \"{s}\"\n", .{ old, direction });
        return error.TestUnexpectedResult;
    }
    const standard = hasStringValue(if (to_fx != null) agent_methods else client_methods, new);
    if (isMethodName(old) or !(isMethodName(new) or standard)) {
        std.debug.print("{s} maps to {s}, which is not a valid new name\n", .{ old, new });
        return error.TestUnexpectedResult;
    }
    for (seen_olds, seen_news) |seen_old, seen_new| {
        if (std.mem.eql(u8, seen_old, old) or std.mem.eql(u8, seen_new, new)) {
            std.debug.print("{s} or {s} appears twice in the names table\n", .{ old, new });
            return error.TestUnexpectedResult;
        }
    }
}

/// What a backticked span of sh-fx.md is, before its name is checked.
const SpecSpanKind = enum { skip, method, key, other };

/// Sorts a backticked span of sh-fx.md. The bare prefixes and the `<placeholder>` forms are skipped.
/// Any other span that starts with `_sh.fx/` or `sh.fx/` is a name to check, even when it ends in `/`.
fn specSpanKind(span: []const u8) SpecSpanKind {
    if (std.mem.eql(u8, span, "sh.fx/") or std.mem.eql(u8, span, "_sh.fx/")) return .skip;
    if (std.mem.findScalar(u8, span, '<') != null) return .skip;
    if (std.mem.startsWith(u8, span, "_sh.fx/")) return .method;
    if (std.mem.startsWith(u8, span, "sh.fx/")) return .key;
    return .other;
}

/// Returns the lines of `doc` outside its fenced code blocks, each followed by a newline. A line that
/// starts with ``` opens or closes a block, and a block still open at the end is an error, since the
/// lines after its opening would go unchecked. The caller frees the result.
fn proseOutsideFences(allocator: std.mem.Allocator, doc: []const u8) ![]u8 {
    var prose: std.ArrayList(u8) = .empty;
    errdefer prose.deinit(allocator);
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;
        try prose.appendSlice(allocator, line);
        try prose.append(allocator, '\n');
    }
    if (in_fence) return error.UnclosedFence;
    return prose.toOwnedSlice(allocator);
}

/// Checks each sh.fx name in backticks outside the fenced code blocks of `doc`. Returns how many it checked.
fn checkBacktickedNames(allocator: std.mem.Allocator, doc: []const u8) !usize {
    const prose = proseOutsideFences(allocator, doc) catch |err| switch (err) {
        error.UnclosedFence => {
            std.debug.print("sh-fx.md has a fenced block that is never closed\n", .{});
            return error.TestUnexpectedResult;
        },
        else => return err,
    };
    defer allocator.free(prose);
    // An unmatched backtick would flip which spans count as code for the rest of the file and skip
    // names without a word, so it fails the scan instead.
    if (std.mem.count(u8, prose, "`") % 2 != 0) {
        std.debug.print("sh-fx.md has an unmatched backtick outside its fenced blocks\n", .{});
        return error.TestUnexpectedResult;
    }
    var names: usize = 0;
    var spans = std.mem.splitScalar(u8, prose, '`');
    var inside = false;
    while (spans.next()) |span| : (inside = !inside) {
        if (!inside) continue;
        const ok = switch (specSpanKind(span)) {
            .skip, .other => continue,
            .method => isMethodName(span),
            .key => isKeyName(span),
        };
        names += 1;
        if (!ok) {
            std.debug.print("sh-fx.md names {s}, which breaks the naming rules\n", .{span});
            return error.TestUnexpectedResult;
        }
    }
    return names;
}

test "every sh.fx name in sh-fx.md follows the naming rules" {
    const names = try checkBacktickedNames(std.testing.allocator, fx_spec.bytes);
    try std.testing.expect(names > 0);
}

test "specSpanKind sorts the backticked spans of sh-fx.md" {
    try std.testing.expectEqual(SpecSpanKind.method, specSpanKind("_sh.fx/session/steer"));
    try std.testing.expectEqual(SpecSpanKind.method, specSpanKind("_sh.fx/session/steer/"));
    try std.testing.expectEqual(SpecSpanKind.key, specSpanKind("sh.fx/steering"));
    try std.testing.expectEqual(SpecSpanKind.key, specSpanKind("sh.fx/steering/"));
    try std.testing.expectEqual(SpecSpanKind.skip, specSpanKind("sh.fx/"));
    try std.testing.expectEqual(SpecSpanKind.skip, specSpanKind("_sh.fx/"));
    try std.testing.expectEqual(SpecSpanKind.skip, specSpanKind("sh.fx/<name>"));
    try std.testing.expectEqual(SpecSpanKind.other, specSpanKind("session"));
}

test "the backticked name scan skips fenced code blocks but checks prose after them" {
    const backtick_in_fence =
        "Use `sh.fx/steering` here.\n" ++
        "```json\n" ++
        "{ \"sh.fx/example\": \"a`b\" }\n" ++
        "```\n" ++
        "Then `_sh.fx/Bad` breaks the rules.\n";
    try std.testing.expectError(
        error.TestUnexpectedResult,
        checkBacktickedNames(std.testing.allocator, backtick_in_fence),
    );

    const bad_name_in_fence =
        "```\n" ++
        "`_sh.fx/Bad`\n" ++
        "```\n" ++
        "Use `sh.fx/steering` here.\n";
    try std.testing.expectEqual(@as(usize, 1), try checkBacktickedNames(std.testing.allocator, bad_name_in_fence));
}

test "the backticked name scan fails on an unmatched backtick instead of skipping names" {
    const stray_backtick =
        "A stray ` here.\n" ++
        "Then `_sh.fx/Bad` breaks the rules.\n";
    try std.testing.expectError(
        error.TestUnexpectedResult,
        checkBacktickedNames(std.testing.allocator, stray_backtick),
    );

    const indented_fence =
        "   ```\n" ++
        "{ \"a\": \"`\" }\n" ++
        "   ```\n" ++
        "Then `_sh.fx/Bad` breaks the rules.\n";
    try std.testing.expectError(
        error.TestUnexpectedResult,
        checkBacktickedNames(std.testing.allocator, indented_fence),
    );
}

test "the backticked name scan checks names after a fenced block that holds one backtick" {
    const one_backtick_in_fence =
        "```json\n" ++
        "{ \"a\": \"`\" }\n" ++
        "```\n" ++
        "Use `sh.fx/steering` and `_sh.fx/session/steer` here.\n";
    try std.testing.expectEqual(@as(usize, 2), try checkBacktickedNames(std.testing.allocator, one_backtick_in_fence));
}

test "a fenced block that is never closed fails the backticked name scan" {
    const unclosed_fence =
        "Use `sh.fx/steering` here.\n" ++
        "```text\n" ++
        "never closed\n" ++
        "Then `_sh.fx/Bad` and a stray ` here.\n";
    try std.testing.expectError(error.UnclosedFence, proseOutsideFences(std.testing.allocator, unclosed_fence));
    try std.testing.expectError(
        error.TestUnexpectedResult,
        checkBacktickedNames(std.testing.allocator, unclosed_fence),
    );
}
