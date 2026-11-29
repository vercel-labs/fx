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

/// Returns the field `field_name` of `value`, or `error.MissingField` when it has no such field.
fn findField(value: std.json.Value, field_name: []const u8) error{MissingField}!std.json.Value {
    return field(value, field_name) orelse error.MissingField;
}

/// Like `findField`, and also fails with `error.FieldNotString` when the field is not a string.
fn findStringField(value: std.json.Value, field_name: []const u8) error{ MissingField, FieldNotString }![]const u8 {
    const found = try findField(value, field_name);
    if (found != .string) return error.FieldNotString;
    return found.string;
}

/// Returns the field `field_name` of `value`, which is parsed from `file_name`. A missing field
/// prints both names before the test fails, so the failure says what to fix.
fn requireField(value: std.json.Value, file_name: []const u8, field_name: []const u8) !std.json.Value {
    return findField(value, field_name) catch {
        std.debug.print("{s} is missing field {s}\n", .{ file_name, field_name });
        return error.TestUnexpectedResult;
    };
}

/// Like `requireField`, and also fails when the field is not a string.
fn requireStringField(value: std.json.Value, file_name: []const u8, field_name: []const u8) ![]const u8 {
    return findStringField(value, field_name) catch |err| {
        switch (err) {
            error.MissingField => std.debug.print("{s} is missing field {s}\n", .{ file_name, field_name }),
            error.FieldNotString => std.debug.print("{s} field {s} is not a string\n", .{ file_name, field_name }),
        }
        return error.TestUnexpectedResult;
    };
}

test "findField and findStringField fail on a missing field, a non-object, and a non-string" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"text\": \"x\", \"count\": 1}", .{});
    defer parsed.deinit();
    try std.testing.expect((try findField(parsed.value, "count")) == .integer);
    try std.testing.expectEqualStrings("x", try findStringField(parsed.value, "text"));
    try std.testing.expectError(error.MissingField, findField(parsed.value, "missing"));
    try std.testing.expectError(error.MissingField, findField(.null, "text"));
    try std.testing.expectError(error.FieldNotString, findStringField(parsed.value, "count"));
    try std.testing.expectError(error.MissingField, findStringField(parsed.value, "missing"));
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
        try std.testing.expectEqualStrings("string", try requireStringField(def, fx_schema.path, "type"));
        try std.testing.expectEqualStrings(expected.pattern, try requireStringField(def, fx_schema.path, "pattern"));
    }
}

/// Returns the type in `defs` that a local reference such as `#/$defs/Capability` names, or null.
fn localDef(defs: std.json.Value, ref: []const u8) ?std.json.Value {
    const name = std.mem.cutPrefix(u8, ref, "#/$defs/") orelse return null;
    return field(defs, name);
}

/// Checks one entry of a capability map: a `$ref` to the `Capability` type.
fn expectCapabilityValue(value: std.json.Value) !void {
    try std.testing.expect(value == .object);
    try std.testing.expectEqualStrings("#/$defs/Capability", try requireStringField(value, fx_schema.path, "$ref"));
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
        try std.testing.expectEqualStrings("object", try requireStringField(def, fx_schema.path, "type"));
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
            const ref = try requireStringField(value, fx_schema.path, "$ref");
            const target = localDef(defs, ref) orelse {
                std.debug.print("{s} gives {s} the unknown type \"{s}\"\n", .{ type_name, name, ref });
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqualStrings("object", try requireStringField(target, fx_schema.path, "type"));
        }

        const property_names = try requireField(def, fx_schema.path, "propertyNames");
        const if_pattern = try requireStringField(try requireField(property_names, fx_schema.path, "if"), fx_schema.path, "pattern");
        const then_pattern = try requireStringField(try requireField(property_names, fx_schema.path, "then"), fx_schema.path, "pattern");
        try std.testing.expectEqualStrings("^sh\\.fx/", if_pattern);
        try std.testing.expectEqualStrings(key_name_pattern, then_pattern);

        const pattern_properties = try requireField(def, fx_schema.path, "patternProperties");
        try std.testing.expect(pattern_properties == .object and pattern_properties.object.count() == 1);
        try std.testing.expectEqualStrings("^sh\\.fx/", pattern_properties.object.keys()[0]);
        try expectCapabilityValue(pattern_properties.object.values()[0]);
    }
    const capability = try requireField(defs, fx_schema.path, "Capability");
    try std.testing.expectEqualStrings("object", try requireStringField(capability, fx_schema.path, "type"));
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

/// What the `$ref` check got wrong: the reference that names no type. It points into the parsed JSON.
const RefFailure = struct {
    ref: []const u8 = "",
};

/// Checks that each `$ref` under `value` names a type of sh-fx.schema.json or of ACP's schema, and
/// counts the references in `refs`. It prints nothing: `checkRefs` says why a check failed.
fn scanRefs(
    value: std.json.Value,
    fx_defs: std.json.Value,
    acp_defs: std.json.Value,
    refs: *usize,
    failure: *RefFailure,
) error{NoSuchType}!void {
    switch (value) {
        .object => |object| for (object.keys(), object.values()) |key, child| {
            if (!std.mem.eql(u8, key, "$ref")) {
                try scanRefs(child, fx_defs, acp_defs, refs, failure);
                continue;
            }
            const ref = if (child == .string) child.string else "";
            const found = if (std.mem.cutPrefix(u8, ref, "acp/v1/schema.json#/$defs/")) |name|
                field(acp_defs, name)
            else
                localDef(fx_defs, ref);
            if (found == null) {
                failure.ref = ref;
                return error.NoSuchType;
            }
            refs.* += 1;
        },
        .array => |array| for (array.items) |child| try scanRefs(child, fx_defs, acp_defs, refs, failure),
        else => {},
    }
}

/// Checks that each `$ref` under `value` names a type of sh-fx.schema.json or of ACP's schema, and
/// counts the references in `refs`.
fn checkRefs(
    value: std.json.Value,
    fx_defs: std.json.Value,
    acp_defs: std.json.Value,
    refs: *usize,
) error{TestUnexpectedResult}!void {
    var failure: RefFailure = .{};
    scanRefs(value, fx_defs, acp_defs, refs, &failure) catch {
        std.debug.print("sh-fx.schema.json refers to \"{s}\", which names no type\n", .{failure.ref});
        return error.TestUnexpectedResult;
    };
}

test "every $ref in sh-fx.schema.json names a type that exists" {
    const fx = try parseSpecFile(fx_schema);
    defer fx.deinit();
    const acp = try parseSpecFile(acp_schema);
    defer acp.deinit();
    const fx_defs = field(fx.value, "$defs") orelse return error.TestUnexpectedResult;
    const acp_defs = field(acp.value, "$defs") orelse return error.TestUnexpectedResult;
    var refs: usize = 0;
    try checkRefs(fx.value, fx_defs, acp_defs, &refs);
    try std.testing.expect(refs > 0);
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

/// Returns the text inside one pair of backticks that wraps all of `cell`, or null. The text is null when
/// it is blank or starts or ends with a space or a tab. CommonMark strips one space from each end only
/// when both ends are spaces, and it never strips a tab, so a padded span is not a bare name, and the
/// table check rejects the cell.
fn codeCell(cell: []const u8) ?[]const u8 {
    if (cell.len < 3 or cell[0] != '`' or cell[cell.len - 1] != '`') return null;
    const inner = cell[1 .. cell.len - 1];
    const blank = " \t";
    if (std.mem.trim(u8, inner, blank).len != inner.len) return null;
    return if (std.mem.findScalar(u8, inner, '`') == null) inner else null;
}

/// The most rows the names table in sh-fx.md may have. The test keeps them in fixed arrays.
const max_names_table_rows: usize = 64;

/// The cells in each row of the names table, not counting the empty text outside its bars.
const names_table_cells: usize = 4;

/// The most rows the keys table in sh-fx.md may have. The test keeps them in fixed arrays.
const max_keys_table_rows: usize = 64;

/// The cells in each row of the keys table, not counting the empty text outside its bars.
const keys_table_cells: usize = 5;

/// One row of a table in sh-fx.md: its whole line, for an error message, and its trimmed cells.
fn TableRow(comptime cells_per_row: usize) type {
    return struct {
        line: []const u8,
        cells: [cells_per_row][]const u8,
    };
}

/// Returns the cells of one table row, trimmed of spaces and tabs, or null unless the line has an opening bar, a closing
/// bar, exactly `cells_per_row` cells between them, and no empty cell.
fn tableRowCells(comptime cells_per_row: usize, line: []const u8) ?[cells_per_row][]const u8 {
    var parts = std.mem.splitScalar(u8, line, '|');
    const opening = parts.next() orelse return null;
    const blank = " \t";
    if (std.mem.trim(u8, opening, blank).len != 0) return null;
    var cells: [cells_per_row][]const u8 = undefined;
    for (&cells) |*cell| {
        const part = parts.next() orelse return null;
        cell.* = std.mem.trim(u8, part, blank);
        if (cell.*.len == 0) return null;
    }
    const closing = parts.next() orelse return null;
    if (std.mem.trim(u8, closing, blank).len != 0) return null;
    if (parts.next() != null) return null;
    return cells;
}

/// What a table check got wrong. For every row error, `line` is the row that failed, so the test that
/// calls the check can show it. The checks print nothing themselves.
const TableFailure = struct {
    line: []const u8 = "",
};

/// Splits the rows of a table in sh-fx.md into cells and returns how many rows it has. A line with a bar
/// is checked as a row, except the header and the separator line. A line with no bar is text and is
/// skipped, unless it directly follows a table line: GitHub Markdown reads it as a row, so it fails.
/// A line of only spaces or tabs ends the table.
fn splitTable(
    comptime cells_per_row: usize,
    table: []const u8,
    rows: []TableRow(cells_per_row),
    failure: *TableFailure,
) !usize {
    var count: usize = 0;
    var in_table = false;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) {
            in_table = false;
            continue;
        }
        if (std.mem.findScalar(u8, line, '|') == null) {
            if (!in_table) continue;
            failure.line = line;
            return error.MalformedTableRow;
        }
        in_table = true;
        const row = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, row, "| Today |") or std.mem.startsWith(u8, row, "| --- |")) continue;
        if (count == rows.len) return error.TableTooLong;
        const cells = tableRowCells(cells_per_row, line) orelse {
            failure.line = line;
            return error.MalformedTableRow;
        };
        rows[count] = .{ .line = line, .cells = cells };
        count += 1;
    }
    if (count == 0) return error.TableHasNoRows;
    return count;
}

/// Checks every row of the names table and returns how many rows it has.
fn checkNamesTable(
    table: []const u8,
    agent_methods: std.json.Value,
    client_methods: std.json.Value,
    failure: *TableFailure,
) !usize {
    var rows: [max_names_table_rows]TableRow(names_table_cells) = undefined;
    const count = try splitTable(names_table_cells, table, &rows, failure);
    var olds: [max_names_table_rows][]const u8 = undefined;
    var news: [max_names_table_rows][]const u8 = undefined;
    for (rows[0..count], 0..) |row, index| {
        const old = codeCell(row.cells[0]);
        const new = codeCell(row.cells[2]);
        if (old == null or new == null) {
            failure.line = row.line;
            return error.MalformedTableRow;
        }
        checkNameRow(old.?, new.?, row.cells[1], agent_methods, client_methods, olds[0..index], news[0..index]) catch |err| {
            failure.line = row.line;
            return err;
        };
        olds[index] = old.?;
        news[index] = new.?;
    }
    return count;
}

/// Checks a names table against the method lists in ACP's `meta.json` and returns its row count.
fn checkNamesTableAgainstAcp(table: []const u8, failure: *TableFailure) !usize {
    const meta = try parseSpecFile(acp_meta);
    defer meta.deinit();
    const agent_methods = try requireField(meta.value, acp_meta.path, "agentMethods");
    const client_methods = try requireField(meta.value, acp_meta.path, "clientMethods");
    return checkNamesTable(table, agent_methods, client_methods, failure);
}

/// Expects `checkNamesTableAgainstAcp` to fail with `expected` on `table`. A row error must also name
/// the failing row, which is the last row of each such table in these tests.
fn expectNamesTableError(expected: anyerror, table: []const u8) !void {
    var failure: TableFailure = .{};
    try std.testing.expectError(expected, checkNamesTableAgainstAcp(table, &failure));
    if (expected == error.TableTooLong or expected == error.TableHasNoRows) return;
    try std.testing.expectEqualStrings(lastRow(table), failure.line);
}

/// Returns the last line of `table` that has text, without its line ending.
fn lastRow(table: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, table, " \t\r\n");
    const start = if (std.mem.findScalarLast(u8, trimmed, '\n')) |at| at + 1 else 0;
    return trimmed[start..];
}

/// Prints why a table check failed. The test that calls the check prints it, because the checks print
/// nothing themselves. `max_rows` is the row cap of the table, held by the constant `max_rows_name`.
fn printTableFailure(name: []const u8, max_rows_name: []const u8, max_rows: usize, err: anyerror, failure: TableFailure) void {
    switch (err) {
        error.MalformedTableRow => std.debug.print("sh-fx.md has a malformed row in its {s}: {s}\n", .{ name, failure.line }),
        error.BlankOldName => std.debug.print("sh-fx.md {s} row has a blank old name: {s}\n", .{ name, failure.line }),
        error.UnknownDirection => std.debug.print("sh-fx.md {s} row has an unknown direction, which must be client to fx or fx to client, then request or notification: {s}\n", .{ name, failure.line }),
        error.OldNameIsShFxName => std.debug.print("sh-fx.md {s} row renames a name that is already an sh.fx name: {s}\n", .{ name, failure.line }),
        error.TodayIsShFxKey => std.debug.print("sh-fx.md {s} row renames a key that is already an sh.fx key: {s}\n", .{ name, failure.line }),
        error.NewNameNotValid => std.debug.print("sh-fx.md {s} row's new name is neither an sh.fx method name nor a standard ACP method sent the same way: {s}\n", .{ name, failure.line }),
        error.SameStandardName => std.debug.print("sh-fx.md {s} row renames a standard ACP method to itself: {s}\n", .{ name, failure.line }),
        error.RepeatedOldName => std.debug.print("sh-fx.md {s} row repeats the old name of an earlier row: {s}\n", .{ name, failure.line }),
        error.RepeatedNewName => std.debug.print("sh-fx.md {s} row repeats the new name of an earlier row: {s}\n", .{ name, failure.line }),
        error.TableTooLong => std.debug.print("sh-fx.md {s} has more than {d} rows; raise {s} in schemas.zig to hold more\n", .{ name, max_rows, max_rows_name }),
        error.TableHasNoRows => std.debug.print("sh-fx.md {s} has no rows\n", .{name}),
        error.RemovedKeyNamesNewName, error.NotAnShFxKey, error.RepeatedKeyRow => std.debug.print("sh-fx.md {s} row fails {s}: {s}\n", .{ name, @errorName(err), failure.line }),
        else => {},
    }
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
    var failure: TableFailure = .{};
    _ = checkNamesTableAgainstAcp(table, &failure) catch |err| {
        printTableFailure("names table", "max_names_table_rows", max_names_table_rows, err, failure);
        return err;
    };
}

test "a names table row has both outer bars and exactly four cells" {
    try std.testing.expect(tableRowCells(names_table_cells, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |") != null);
    for ([_][]const u8{
        "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text | extra",
        "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds | text",
        "`libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |",
    }) |line| try std.testing.expect(tableRowCells(names_table_cells, line) == null);
}

test "a table row trims tabs as well as spaces, so a cell of only a tab is empty" {
    try std.testing.expect(tableRowCells(names_table_cells, "| `libfx/steer` | \t | `_sh.fx/session/steer` | Adds text |") == null);
    try std.testing.expect(tableRowCells(names_table_cells, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` |\t|") == null);
    const cells = tableRowCells(names_table_cells, "\t|\t`libfx/steer`\t| client to fx, request | `_sh.fx/session/steer` | Adds text\t|\t");
    try std.testing.expect(cells != null);
    try std.testing.expectEqualStrings("`libfx/steer`", cells.?[0]);
    try std.testing.expectEqualStrings("Adds text", cells.?[3]);
}

test "a names table rejects a row without an opening bar" {
    try expectNamesTableError(error.MalformedTableRow, "`libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |");
}

test "a names table rejects a row without a closing bar" {
    try expectNamesTableError(error.MalformedTableRow, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text");
}

test "a names table rejects a row with an extra cell" {
    try expectNamesTableError(error.MalformedTableRow, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text | extra |");
}

test "a names table rejects a row with an empty cell" {
    try expectNamesTableError(error.MalformedTableRow, "| `libfx/steer` | client to fx, request |  | Adds text |");
}

test "a names table rejects a line with no bar right after a row" {
    try expectNamesTableError(error.MalformedTableRow, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |\nAdds text.");
}

test "a names table with no rows fails" {
    try expectNamesTableError(error.TableHasNoRows, "");
}

test "a names table rejects a repeated old name" {
    try expectNamesTableError(error.RepeatedOldName,
        \\| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |
        \\| `libfx/steer` | client to fx, request | `_sh.fx/session/other` | Adds text |
        \\
    );
}

test "a names table rejects a repeated new name" {
    try expectNamesTableError(error.RepeatedNewName,
        \\| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |
        \\| `libfx/other` | client to fx, request | `_sh.fx/session/steer` | Adds text |
        \\
    );
}

test "a names table rejects an unknown direction" {
    try expectNamesTableError(error.UnknownDirection, "| `libfx/steer` | client to server, request | `_sh.fx/session/steer` | Adds text |");
}

test "a names table rejects an old name that is already an sh.fx name" {
    try expectNamesTableError(error.OldNameIsShFxName, "| `_sh.fx/session/old` | client to fx, request | `_sh.fx/session/new` | Adds text |");
}

test "a names table rejects an invalid new name" {
    try expectNamesTableError(error.NewNameNotValid, "| `libfx/steer` | client to fx, request | `_sh.fx/session/Steer` | Adds text |");
}

test "a names table rejects an agent method as the new name of a fx to client row" {
    try expectNamesTableError(error.NewNameNotValid, "| `libfx/journal_flush` | fx to client, request | `session/delete` | Waits for the host |");
}

test "a names table rejects a client method as the new name of a client to fx row" {
    try expectNamesTableError(error.NewNameNotValid, "| `libfx/steer` | client to fx, request | `session/update` | Adds text |");
}

test "a names table rejects a blank old name" {
    try expectNamesTableError(error.MalformedTableRow, "| `  ` | client to fx, request | `_sh.fx/session/steer` | Adds text |");
}

test "checkNameRow rejects a blank old name made of spaces, tabs, or line endings" {
    for ([_][]const u8{ "  ", "\t", "\r\n", " \t\r\n " }) |old| {
        try std.testing.expectError(error.BlankOldName, checkNameRow(old, "_sh.fx/session/steer", "client to fx, request", .null, .null, &[_][]const u8{}, &[_][]const u8{}));
    }
    try checkNameRow("libfx/steer", "_sh.fx/session/steer", "client to fx, request", .null, .null, &[_][]const u8{}, &[_][]const u8{});
}

test "a names table rejects a standard ACP method renamed to itself" {
    try expectNamesTableError(error.SameStandardName, "| `session/delete` | client to fx, request | `session/delete` | Deletes a session |");
}

test "a names table rejects a code cell that is empty, unquoted, or has text outside its backticks" {
    for ([_][]const u8{
        "| `` | client to fx, request | `_sh.fx/session/steer` | Adds text |",
        "| libfx/steer | client to fx, request | `_sh.fx/session/steer` | Adds text |",
        "| x`libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text |",
        "| `libfx/steer` x | client to fx, request | `_sh.fx/session/steer` | Adds text |",
    }) |line| try expectNamesTableError(error.MalformedTableRow, line);
}

test "a names table rejects an empty What it does cell" {
    try expectNamesTableError(error.MalformedTableRow, "| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` |   |");
}

test "a names table of exactly the row cap passes and one more row fails" {
    var failure: TableFailure = .{};
    const rows = try checkNamesTableAgainstAcp(comptime namesTableWithRows(max_names_table_rows), &failure);
    try std.testing.expectEqual(max_names_table_rows, rows);
    try expectNamesTableError(error.TableTooLong, comptime namesTableWithRows(max_names_table_rows + 1));
}

test "splitTable reports a malformed row past the buffer as malformed, and a valid one as too long" {
    var failure: TableFailure = .{};
    var rows: [1]TableRow(names_table_cells) = undefined;
    try std.testing.expectError(error.MalformedTableRow, splitTable(names_table_cells, "| `a` | x | `b` | y |\n| `c` | x |\n", &rows, &failure));
    try std.testing.expectEqualStrings("| `c` | x |", failure.line);
    try std.testing.expectError(error.TableTooLong, splitTable(names_table_cells, "| `a` | x | `b` | y |\n| `c` | x | `d` | y |\n", &rows, &failure));
}

/// Checks one row of the names table: a known direction, an old name that is not blank and not already
/// an sh.fx name, a new name that is an sh.fx method or a standard ACP method sent the same way, a standard
/// method that is not renamed to itself, and names that no earlier row used. It returns the
/// error for the first cause it finds and prints nothing: `printTableFailure` says why.
fn checkNameRow(
    old: []const u8,
    new: []const u8,
    direction: []const u8,
    agent_methods: std.json.Value,
    client_methods: std.json.Value,
    seen_olds: []const []const u8,
    seen_news: []const []const u8,
) error{
    UnknownDirection,
    BlankOldName,
    OldNameIsShFxName,
    NewNameNotValid,
    SameStandardName,
    RepeatedOldName,
    RepeatedNewName,
}!void {
    const to_fx = std.mem.cutPrefix(u8, direction, "client to fx, ");
    const kind = to_fx orelse std.mem.cutPrefix(u8, direction, "fx to client, ") orelse "";
    if (!std.mem.eql(u8, kind, "request") and !std.mem.eql(u8, kind, "notification")) return error.UnknownDirection;
    if (std.mem.trim(u8, old, " \t\r\n").len == 0) return error.BlankOldName;
    if (isMethodName(old)) return error.OldNameIsShFxName;
    const standard = hasStringValue(if (to_fx != null) agent_methods else client_methods, new);
    if (!isMethodName(new) and !standard) return error.NewNameNotValid;
    if (standard and std.mem.eql(u8, old, new)) return error.SameStandardName;
    for (seen_olds) |seen_old| {
        if (std.mem.eql(u8, seen_old, old)) return error.RepeatedOldName;
    }
    for (seen_news) |seen_new| {
        if (std.mem.eql(u8, seen_new, new)) return error.RepeatedNewName;
    }
}

const KeyKind = enum { meta_key, capability, removed };

fn keyKind(cell: []const u8) ?KeyKind {
    if (std.mem.eql(u8, cell, "`_meta` key")) return .meta_key;
    if (std.mem.eql(u8, cell, "capability")) return .capability;
    if (std.mem.eql(u8, cell, "removed")) return .removed;
    return null;
}

/// Checks every row of the keys table and returns how many rows it has.
fn checkKeysTable(table: []const u8, failure: *TableFailure) !usize {
    var rows: [max_keys_table_rows]TableRow(keys_table_cells) = undefined;
    const count = try splitTable(keys_table_cells, table, &rows, failure);
    const Seen = struct { today: []const u8, where: []const u8, new: []const u8, kind: KeyKind };
    var seen: [max_keys_table_rows]Seen = undefined;
    for (rows[0..count], 0..) |row, index| {
        const cells = row.cells;
        const today = codeCell(cells[0]);
        const kind = keyKind(cells[3]);
        if (today == null or kind == null) {
            failure.line = row.line;
            return error.MalformedTableRow;
        }
        if (isKeyName(today.?)) {
            failure.line = row.line;
            return error.TodayIsShFxKey;
        }
        const new: []const u8 = switch (kind.?) {
            .removed => if (std.mem.eql(u8, cells[2], "-")) "-" else {
                failure.line = row.line;
                return error.RemovedKeyNamesNewName;
            },
            .meta_key, .capability => name: {
                const name = codeCell(cells[2]) orelse "";
                if (!isKeyName(name)) {
                    failure.line = row.line;
                    return error.NotAnShFxKey;
                }
                break :name name;
            },
        };
        for (seen[0..index]) |earlier| {
            const same_place = std.mem.eql(u8, earlier.today, today.?) and std.mem.eql(u8, earlier.where, cells[1]);
            const same_name = kind.? != .removed and earlier.kind == kind.? and std.mem.eql(u8, earlier.new, new);
            if (same_place or same_name) {
                failure.line = row.line;
                return error.RepeatedKeyRow;
            }
        }
        seen[index] = .{ .today = today.?, .where = cells[1], .new = new, .kind = kind.? };
    }
    return count;
}

/// Expects `checkKeysTable` to fail with `expected` on `table`. A row error must also name the failing
/// row, which is the last row of each such table in these tests.
fn expectKeysTableError(expected: anyerror, table: []const u8) !void {
    var failure: TableFailure = .{};
    try std.testing.expectError(expected, checkKeysTable(table, &failure));
    if (expected == error.TableTooLong or expected == error.TableHasNoRows) return;
    try std.testing.expectEqualStrings(lastRow(table), failure.line);
}

/// Returns a keys table of `count` rows, each with its own names, for the row cap.
fn keysTableWithRows(comptime count: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    var table: []const u8 = "";
    for (0..count) |index| {
        table = table ++ std.fmt.comptimePrint(
            "| `_meta.fx.op{d}` | `session/new` params | `sh.fx/op{d}` | `_meta` key | Does one thing |\n",
            .{ index, index },
        );
    }
    return table;
}

test "the table of keys in use today gives each key one valid new name" {
    const table = section(fx_spec.bytes, "Keys in use today") orelse {
        std.debug.print("sh-fx.md has no \"Keys in use today\" section\n", .{});
        return error.TestUnexpectedResult;
    };
    var failure: TableFailure = .{};
    _ = checkKeysTable(table, &failure) catch |err| {
        printTableFailure("keys table", "max_keys_table_rows", max_keys_table_rows, err, failure);
        return err;
    };
}

test "a keys table of exactly the row cap passes and one more row fails" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(comptime keysTableWithRows(max_keys_table_rows), &failure);
    try std.testing.expectEqual(max_keys_table_rows, rows);
    try expectKeysTableError(error.TableTooLong, comptime keysTableWithRows(max_keys_table_rows + 1));
}

test "a keys table rejects a row without an opening bar" {
    try expectKeysTableError(error.MalformedTableRow, "`_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer |");
}

test "a keys table rejects a row without a closing bar" {
    try expectKeysTableError(error.MalformedTableRow, "| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer");
}

test "a keys table rejects a row with an extra cell" {
    try expectKeysTableError(error.MalformedTableRow, "| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer | extra |");
}

test "a keys table rejects a row with an empty cell" {
    try expectKeysTableError(error.MalformedTableRow, "| `_meta.fx.steer` | `session/prompt` params |  | `_meta` key | Makes a prompt a steer |");
}

test "a keys table rejects a row whose Where cell is only a tab" {
    try expectKeysTableError(error.MalformedTableRow, "| `_meta.fx.steer` |\t| `sh.fx/steer` | `_meta` key | Makes a prompt a steer |");
}

test "a keys table rejects a key name that is not an sh.fx key" {
    try expectKeysTableError(error.NotAnShFxKey, "| `_meta.fx.steer` | `session/prompt` params | `sh.fx/journal_seq` | `_meta` key | Makes a prompt a steer |");
}

test "a keys table rejects a kind that is not one of its three kinds" {
    try expectKeysTableError(error.MalformedTableRow, "| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | method | Makes a prompt a steer |");
}

test "a keys table rejects a repeated row" {
    try expectKeysTableError(error.RepeatedKeyRow,
        \\| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer |
        \\| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer2` | `_meta` key | Makes a prompt a steer |
        \\
    );
}

test "a keys table rejects a removed key that names a new key" {
    try expectKeysTableError(error.RemovedKeyNamesNewName, "| `_meta.fx.systemPrompt` | `session/new` params | `sh.fx/systemPrompt` | removed | A copy of systemPrompt |");
}

test "a keys table rejects two distinct rows of one kind with the same new name" {
    try expectKeysTableError(error.RepeatedKeyRow,
        \\| `_meta.fx.a` | `session/new` params | `sh.fx/shared` | `_meta` key | One thing |
        \\| `_meta.fx.b` | `session/new` params | `sh.fx/shared` | `_meta` key | Another thing |
        \\
    );
}

test "a keys table accepts one name as a capability and as a _meta key" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(
        \\| `_meta.fx.hooksVersion` | `session/new` response | `sh.fx/hooks` | capability | That fx supports hooks |
        \\| `_meta.fx.hooks` | `session/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings |
        \\
    , &failure);
    try std.testing.expectEqual(@as(usize, 2), rows);
}

test "a keys table rejects a Today cell that is already an sh.fx key" {
    try expectKeysTableError(error.TodayIsShFxKey, "| `sh.fx/hooks` | `session/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings |");
}

test "a keys table rejects a Today cell of only spaces" {
    try expectKeysTableError(error.MalformedTableRow, "| `  ` | `session/new` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer |");
}

test "codeCell rejects a blank or padded span" {
    try std.testing.expectEqualStrings("sh.fx/steering", codeCell("`sh.fx/steering`").?);
    for ([_][]const u8{ "` `", "`\t`", "` sh.fx/steering `", "` sh.fx/steering`", "`sh.fx/steering\t`", "``" }) |cell| {
        try std.testing.expect(codeCell(cell) == null);
    }
}

test "a keys table rejects a new cell of only spaces" {
    try expectKeysTableError(error.NotAnShFxKey, "| `_meta.fx.steer` | `session/prompt` params | `  ` | `_meta` key | Makes a prompt a steer |");
}

test "a keys table rejects a line with no bar right after a row" {
    try expectKeysTableError(error.MalformedTableRow,
        \\| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer |
        \\The steer row above also needs its bars.
        \\
    );
}

test "a keys table ends at its first empty line" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(
        \\| `_meta.fx.steer` | `session/prompt` params | `sh.fx/steer` | `_meta` key | Makes a prompt a steer |
        \\
        \\Prose after the table is not a row.
        \\
    , &failure);
    try std.testing.expectEqual(@as(usize, 1), rows);
}

test "a keys table ends at a line of only a tab" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(
        "| `_meta.fx.hooks` | `session/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings |\n\t\nText after the table.\n",
        &failure,
    );
    try std.testing.expectEqual(@as(usize, 1), rows);
}

test "a keys table skips its header and separator lines when they are indented" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(
        "  | Today | Where | New | Kind | What it carries |\n | --- | --- | --- | --- | --- |\n| `_meta.fx.hooks` | `session/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings |\n",
        &failure,
    );
    try std.testing.expectEqual(@as(usize, 1), rows);
}

test "a keys table with no rows fails" {
    try expectKeysTableError(error.TableHasNoRows, "");
    try expectKeysTableError(error.TableHasNoRows, "| Today | Where | New | Kind | What it carries |\n| --- | --- | --- | --- | --- |\n");
}

/// What a backticked span of sh-fx.md is, before its name is checked.
const SpecSpanKind = enum { skip, method, key, other };

/// Sorts the shown text of a backticked span of sh-fx.md. The bare prefixes and the `<placeholder>`
/// forms are skipped. Any other span whose text starts with `_sh.fx/` or `sh.fx/`, after any
/// whitespace, is a name to check, even when it ends in `/`. Whitespace that Markdown shows then fails
/// the check, since no name may hold it.
fn specSpanKind(span: []const u8) SpecSpanKind {
    if (std.mem.eql(u8, span, "sh.fx/") or std.mem.eql(u8, span, "_sh.fx/")) return .skip;
    const text = std.mem.trim(u8, span, " \t\r\n");
    if (std.mem.findScalar(u8, text, '<') != null) return .skip;
    if (std.mem.startsWith(u8, text, "_sh.fx/")) return .method;
    if (std.mem.startsWith(u8, text, "sh.fx/")) return .key;
    return .other;
}

/// The text of a code span as Markdown shows it (CommonMark 6.1): line endings count as spaces, and
/// one space is stripped from each end only when both ends are spaces and the text is not all spaces.
/// A line ending stays in the result, since a name with any whitespace breaks the naming rules.
fn codeSpanShown(text: []const u8) []const u8 {
    if (text.len < 2) return text;
    if (!isCodeSpanSpace(text[0]) or !isCodeSpanSpace(text[text.len - 1])) return text;
    for (text) |byte| {
        if (!isCodeSpanSpace(byte)) return text[1 .. text.len - 1];
    }
    return text;
}

fn isCodeSpanSpace(byte: u8) bool {
    return byte == ' ' or byte == '\n' or byte == '\r';
}

/// A code span of sh-fx.md's prose: its text between the backticks, and where the prose goes on after it.
const CodeSpan = struct { text: []const u8, end: usize };

/// Finds the next code span in `prose` at or after `start`, as CommonMark reads one: a run of
/// backticks opens it, and the next run of the same length closes it. Returns null when no backtick
/// is left. A run that is never closed is an error, since the scan would skip names after it.
fn nextCodeSpan(prose: []const u8, start: usize) error{UnmatchedBacktick}!?CodeSpan {
    const open = std.mem.findScalarPos(u8, prose, start, '`') orelse return null;
    const open_end = backtickRunEnd(prose, open);
    var at = open_end;
    while (std.mem.findScalarPos(u8, prose, at, '`')) |close| {
        const close_end = backtickRunEnd(prose, close);
        if (close_end - close == open_end - open) return .{ .text = prose[open_end..close], .end = close_end };
        at = close_end;
    }
    return error.UnmatchedBacktick;
}

fn backtickRunEnd(prose: []const u8, start: usize) usize {
    var end = start;
    while (end < prose.len and prose[end] == '`') end += 1;
    return end;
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

/// What the backticked name scan got wrong. For `BadName`, `span` is a copy of the name that breaks the
/// naming rules, which the caller frees with `deinit`.
const NameScanFailure = struct {
    span: []const u8 = "",

    fn deinit(failure: NameScanFailure, allocator: std.mem.Allocator) void {
        if (failure.span.len > 0) allocator.free(failure.span);
    }
};

/// Checks each sh.fx name in backticks outside the fenced code blocks of `doc`. Returns how many it
/// checked, and prints nothing: `checkBacktickedNames` says why a check failed.
fn scanBacktickedNames(
    allocator: std.mem.Allocator,
    doc: []const u8,
    failure: *NameScanFailure,
) error{ UnclosedFence, UnmatchedBacktick, BadName, OutOfMemory }!usize {
    const prose = try proseOutsideFences(allocator, doc);
    defer allocator.free(prose);
    var names: usize = 0;
    var at: usize = 0;
    while (try nextCodeSpan(prose, at)) |code| {
        at = code.end;
        // The name is checked as Markdown shows it.
        const span = codeSpanShown(code.text);
        const ok = switch (specSpanKind(span)) {
            .skip, .other => continue,
            .method => isMethodName(span),
            .key => isKeyName(span),
        };
        names += 1;
        if (!ok) {
            failure.span = try allocator.dupe(u8, span);
            return error.BadName;
        }
    }
    return names;
}

/// Checks each sh.fx name in backticks outside the fenced code blocks of `doc`. Returns how many it checked.
fn checkBacktickedNames(allocator: std.mem.Allocator, doc: []const u8) !usize {
    var failure: NameScanFailure = .{};
    defer failure.deinit(allocator);
    return scanBacktickedNames(allocator, doc, &failure) catch |err| {
        switch (err) {
            error.OutOfMemory => return err,
            error.UnclosedFence => std.debug.print("sh-fx.md has a fenced block that is never closed\n", .{}),
            error.UnmatchedBacktick => std.debug.print("sh-fx.md has an unmatched backtick outside its fenced blocks\n", .{}),
            error.BadName => std.debug.print("sh-fx.md names {s}, which breaks the naming rules\n", .{failure.span}),
        }
        return error.TestUnexpectedResult;
    };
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

fn expectNameScanError(expected: anyerror, doc: []const u8) !void {
    var failure: NameScanFailure = .{};
    defer failure.deinit(std.testing.allocator);
    try std.testing.expectError(expected, scanBacktickedNames(std.testing.allocator, doc, &failure));
}

test "the backticked name scan skips fenced code blocks but checks prose after them" {
    const backtick_in_fence =
        "Use `sh.fx/steering` here.\n" ++
        "```json\n" ++
        "{ \"sh.fx/example\": \"a`b\" }\n" ++
        "```\n" ++
        "Then `_sh.fx/Bad` breaks the rules.\n";
    try expectNameScanError(error.BadName, backtick_in_fence);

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
    try expectNameScanError(error.UnmatchedBacktick, stray_backtick);

    const indented_fence =
        "   ```\n" ++
        "{ \"a\": \"`\" }\n" ++
        "   ```\n" ++
        "Then `_sh.fx/Bad` breaks the rules.\n";
    try expectNameScanError(error.BadName, indented_fence);
}

test "the backticked name scan checks names after a fenced block that holds one backtick" {
    const one_backtick_in_fence =
        "```json\n" ++
        "{ \"a\": \"`\" }\n" ++
        "```\n" ++
        "Use `sh.fx/steering` and `_sh.fx/session/steer` here.\n";
    try std.testing.expectEqual(@as(usize, 2), try checkBacktickedNames(std.testing.allocator, one_backtick_in_fence));
}

test "the backticked name scan checks a padded span as Markdown shows it, without its spaces" {
    // Markdown drops the space at each end of a code span, so ` sh.fx/BadName ` shows sh.fx/BadName.
    var failure: NameScanFailure = .{};
    defer failure.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.BadName,
        scanBacktickedNames(std.testing.allocator, "Then ` sh.fx/BadName ` breaks the rules.\n", &failure),
    );
    try std.testing.expectEqualStrings("sh.fx/BadName", failure.span);
    try expectNameScanError(error.BadName, "Then `\t_sh.fx/session/Bad\t` breaks the rules.\n");
    try std.testing.expectEqual(
        @as(usize, 2),
        try checkBacktickedNames(std.testing.allocator, "Use ` sh.fx/steering ` and ` _sh.fx/session/steer ` here.\n"),
    );
}

test "the backticked name scan checks whitespace that Markdown keeps in a code span" {
    // Markdown strips one space from each end only when both ends are spaces, so each of these spans
    // shows its whitespace, and a name with whitespace breaks the naming rules.
    for ([_][]const u8{
        "Then `sh.fx/steering ` here.\n",
        "Then `sh.fx/steering\t` here.\n",
        "Then `_sh.fx/session/steer ` here.\n",
        "Then `sh.fx/ ` here.\n",
        "Then ` sh.fx/steering` here.\n",
        "Then `  sh.fx/steering  ` here.\n",
        "Then `\tsh.fx/steering\t` here.\n",
    }) |doc| try expectNameScanError(error.BadName, doc);
}

test "the backticked name scan reads line endings at the ends of a code span as spaces" {
    try expectNameScanError(error.BadName, "Then `\nsh.fx/BadName\n` breaks the rules.\n");
    try std.testing.expectEqual(@as(usize, 1), try checkBacktickedNames(std.testing.allocator, "Use `\nsh.fx/steering\n` here.\n"));
    try std.testing.expectEqual(@as(usize, 0), try checkBacktickedNames(std.testing.allocator, "The prefix ` sh.fx/ ` is skipped.\n"));
}

test "the backticked name scan reads a double-backtick code span as one span" {
    try expectNameScanError(error.BadName, "Then ``sh.fx/BadName`` breaks the rules.\n");
    try std.testing.expectEqual(@as(usize, 1), try checkBacktickedNames(std.testing.allocator, "Use ``a`b`` and `sh.fx/steering` here.\n"));
    try expectNameScanError(error.UnmatchedBacktick, "A stray `` run is never closed.\n");
}

test "a fenced block that is never closed fails the backticked name scan" {
    const unclosed_fence =
        "Use `sh.fx/steering` here.\n" ++
        "```text\n" ++
        "never closed\n" ++
        "Then `_sh.fx/Bad` and a stray ` here.\n";
    try std.testing.expectError(error.UnclosedFence, proseOutsideFences(std.testing.allocator, unclosed_fence));
    try expectNameScanError(error.UnclosedFence, unclosed_fence);
}

/// What the Schema section check got wrong. `name` is the type a row named, and `listed` and `types`
/// are the counts when the check failed on the number of types.
const SchemaFailure = struct {
    name: []const u8 = "",
    listed: usize = 0,
    types: usize = 0,
};

/// Checks the Schema section of sh-fx.md: each row whose first cell is a type name must name a `$defs`
/// entry of sh-fx.schema.json, once, and every type must be listed. Returns how many rows it lists. It
/// prints nothing: the Schema section test says why a check failed.
fn scanSchemaSection(
    table: []const u8,
    defs: std.json.Value,
    listed: [][]const u8,
    failure: *SchemaFailure,
) error{ DefsNotObject, UnknownType, DuplicateType, TooManyTypes, MissingTypes }!usize {
    if (defs != .object) return error.DefsNotObject;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        const row = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, row, "|")) continue;
        var parts = std.mem.splitScalar(u8, row, '|');
        _ = parts.next();
        const cell = std.mem.trim(u8, parts.next() orelse "", " \t");
        if (!std.mem.startsWith(u8, cell, "`")) continue;
        const name = codeCell(cell) orelse "";
        failure.name = name;
        if (field(defs, name) == null) return error.UnknownType;
        for (listed[0..count]) |seen| {
            if (std.mem.eql(u8, seen, name)) return error.DuplicateType;
        }
        if (count == listed.len) return error.TooManyTypes;
        listed[count] = name;
        count += 1;
    }
    failure.listed = count;
    failure.types = defs.object.count();
    if (count != failure.types) return error.MissingTypes;
    return count;
}

test "the Schema section lists each type of sh-fx.schema.json once" {
    const table = section(fx_spec.bytes, "Schema") orelse {
        std.debug.print("sh-fx.md has no \"Schema\" section\n", .{});
        return error.TestUnexpectedResult;
    };
    const parsed = try parseSpecFile(fx_schema);
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [64][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    _ = scanSchemaSection(table, defs, &listed, &failure) catch |err| {
        switch (err) {
            error.UnknownType => std.debug.print("the Schema section lists \"{s}\", which sh-fx.schema.json doesn't define\n", .{failure.name}),
            error.DuplicateType => std.debug.print("the Schema section lists {s} twice\n", .{failure.name}),
            error.TooManyTypes => std.debug.print("the Schema section lists more than {d} types\n", .{listed.len}),
            error.MissingTypes => std.debug.print("the Schema section lists {d} of the {d} types in sh-fx.schema.json\n", .{ failure.listed, failure.types }),
            error.DefsNotObject => std.debug.print("sh-fx.schema.json's $defs is not an object\n", .{}),
        }
        return error.TestUnexpectedResult;
    };
}

test "scanSchemaSection reads a type row indented with a tab" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectEqual(
        @as(usize, 2),
        try scanSchemaSection("| `Alpha` | Meaning |\n\t| `Beta` | Meaning |\n", defs, &listed, &failure),
    );
}

test "scanSchemaSection reads a type name padded with tabs in its first cell" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectEqual(
        @as(usize, 2),
        try scanSchemaSection("| \t`Alpha`\t | Meaning |\n| `Beta` | Meaning |\n", defs, &listed, &failure),
    );
}

test "scanSchemaSection fails with TooManyTypes on a row past its buffer and names that row" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [1][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(
        error.TooManyTypes,
        scanSchemaSection("| `Alpha` | Meaning |\n| `Beta` | Meaning |\n", defs, &listed, &failure),
    );
    try std.testing.expectEqualStrings("Beta", failure.name);
}

test "scanSchemaSection fails with DuplicateType on a repeated name even when its buffer is full" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [2][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(
        error.DuplicateType,
        scanSchemaSection("| `Alpha` | a |\n| `Beta` | b |\n| `Alpha` | again |\n", defs, &listed, &failure),
    );
    try std.testing.expectEqualStrings("Alpha", failure.name);
}

test "scanSchemaSection fails with UnknownType on an unknown name even when its buffer is full" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [2][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(
        error.UnknownType,
        scanSchemaSection("| `Alpha` | a |\n| `Beta` | b |\n| `Zeta` | not defined |\n", defs, &listed, &failure),
    );
    try std.testing.expectEqualStrings("Zeta", failure.name);
}

test "scanSchemaSection reads a type row with no spaces around its cells" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [2][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectEqual(@as(usize, 1), try scanSchemaSection("|`Alpha`|Meaning|\n", defs, &listed, &failure));
}

test "scanSchemaSection fails with DefsNotObject when $defs is not an object, with rows or none" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": []}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(error.DefsNotObject, scanSchemaSection("", defs, &listed, &failure));
    try std.testing.expectError(error.DefsNotObject, scanSchemaSection("| `Alpha` | Meaning |\n", defs, &listed, &failure));

    const text = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": \"x\"}", .{});
    defer text.deinit();
    const text_defs = field(text.value, "$defs") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.DefsNotObject, scanSchemaSection("| `Alpha` | Meaning |\n", text_defs, &listed, &failure));

    const null_value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": null}", .{});
    defer null_value.deinit();
    const null_defs = field(null_value.value, "$defs") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.DefsNotObject, scanSchemaSection("", null_defs, &listed, &failure));
    try std.testing.expectError(error.DefsNotObject, scanSchemaSection("| `Alpha` | Meaning |\n", null_defs, &listed, &failure));
}

test "scanSchemaSection fails with UnknownType on a name that $defs does not define, and names it" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(
        error.UnknownType,
        scanSchemaSection("| `Alpha` | Meaning |\n| `Gamma` | Meaning |\n", defs, &listed, &failure),
    );
    try std.testing.expectEqualStrings("Gamma", failure.name);
}

test "scanSchemaSection fails with DuplicateType on a name listed twice, and names it" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(
        error.DuplicateType,
        scanSchemaSection("| `Alpha` | Meaning |\n| `Beta` | Meaning |\n| `Alpha` | Meaning |\n", defs, &listed, &failure),
    );
    try std.testing.expectEqualStrings("Alpha", failure.name);
}

test "scanSchemaSection fails with MissingTypes when a type has no row, and counts both sides" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$defs\": {\"Alpha\": {}, \"Beta\": {}}}", .{});
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    var listed: [4][]const u8 = undefined;
    var failure: SchemaFailure = .{};
    try std.testing.expectError(error.MissingTypes, scanSchemaSection("| `Alpha` | Meaning |\n", defs, &listed, &failure));
    try std.testing.expectEqual(@as(usize, 1), failure.listed);
    try std.testing.expectEqual(@as(usize, 2), failure.types);
}

/// Returns the quoted values in the first column of the table in `doc` whose header row starts
/// with `header`, without their backticks and quotes. It prints nothing: `tableValues` says why a read failed.
fn scanTableValues(
    doc: []const u8,
    comptime header: []const u8,
    out: [][]const u8,
    failure: *TableFailure,
) error{ NoTable, MalformedRow, TableTooLong }![]const []const u8 {
    const start = std.mem.find(u8, doc, "\n" ++ header) orelse return error.NoTable;
    var lines = std.mem.splitScalar(u8, doc[start + 1 ..], '\n');
    _ = lines.next(); // The header row.
    _ = lines.next(); // The `| --- |` row.
    var count: usize = 0;
    while (lines.next()) |line| {
        const row = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, row, "|")) break;
        var parts = std.mem.splitScalar(u8, row, '|');
        _ = parts.next();
        const cell = codeCell(std.mem.trim(u8, parts.next() orelse "", " \t")) orelse "";
        if (cell.len < 3 or cell[0] != '"' or cell[cell.len - 1] != '"') {
            failure.line = line;
            return error.MalformedRow;
        }
        if (count == out.len) {
            failure.line = line;
            return error.TableTooLong;
        }
        out[count] = cell[1 .. cell.len - 1];
        count += 1;
    }
    return out[0..count];
}

/// Writes the message that `tableValues` prints for a read of `header` that failed with `err` into
/// `buffer`, and returns it. `out_len` is how many values the read could hold, and `line` is the row
/// that failed.
fn tableValuesMessage(
    buffer: []u8,
    err: error{ NoTable, MalformedRow, TableTooLong },
    header: []const u8,
    out_len: usize,
    line: []const u8,
) ![]const u8 {
    return switch (err) {
        error.NoTable => std.mem.print(buffer, "sh-fx.md has no table that starts with {s}\n", .{header}),
        error.MalformedRow => std.mem.print(buffer, "the table under {s} has a malformed row: {s}\n", .{ header, line }),
        error.TableTooLong => std.mem.print(
            buffer,
            "the table under {s} has more rows than its buffer holds ({d}); the first row that does not fit is: {s}\n",
            .{ header, out_len, line },
        ),
    };
}

/// Returns the values that `scanTableValues` reads, and prints why a read failed.
fn tableValues(doc: []const u8, comptime header: []const u8, out: [][]const u8) ![]const []const u8 {
    var failure: TableFailure = .{};
    return scanTableValues(doc, header, out, &failure) catch |err| {
        var buffer: [1024]u8 = undefined;
        const message = tableValuesMessage(&buffer, err, header, out.len, failure.line) catch "sh-fx.md has a table read failure too long to print\n";
        std.debug.print("{s}", .{message});
        return error.TestUnexpectedResult;
    };
}

test "the steering tables give the values of the schema's delivery types" {
    const parsed = try parseSpecFile(fx_schema);
    defer parsed.deinit();
    const defs = field(parsed.value, "$defs") orelse return error.TestUnexpectedResult;
    const tables = .{
        .{ "| `sh.fx/delivery` |", "PromptDelivery" },
        .{ "| `sh.fx/steeringDelivery` |", "SteeringDelivery" },
    };
    inline for (tables) |table| {
        var buffer: [16][]const u8 = undefined;
        const values = try tableValues(fx_spec.bytes, table[0], &buffer);
        const def = field(defs, table[1]) orelse return error.TestUnexpectedResult;
        const want = field(def, "enum") orelse return error.TestUnexpectedResult;
        try std.testing.expect(want == .array);
        if (want.array.items.len != values.len) {
            std.debug.print("the table under {s} gives {d} values, and {s} has {d}\n", .{ table[0], values.len, table[1], want.array.items.len });
            return error.TestUnexpectedResult;
        }
        for (want.array.items, values) |value, got| {
            try std.testing.expect(value == .string);
            try std.testing.expectEqualStrings(value.string, got);
        }
    }
}

test "checkRefs accepts a $ref to a type that exists and counts it" {
    const fx = try parseSpecFile(fx_schema);
    defer fx.deinit();
    const acp = try parseSpecFile(acp_schema);
    defer acp.deinit();
    const fx_defs = field(fx.value, "$defs") orelse return error.TestUnexpectedResult;
    const acp_defs = field(acp.value, "$defs") orelse return error.TestUnexpectedResult;
    const doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"$ref\": \"#/$defs/Capability\"}", .{});
    defer doc.deinit();
    var refs: usize = 0;
    try checkRefs(doc.value, fx_defs, acp_defs, &refs);
    try std.testing.expectEqual(@as(usize, 1), refs);
}

test "scanRefs fails on a $ref to a type that does not exist and names the reference" {
    const fx = try parseSpecFile(fx_schema);
    defer fx.deinit();
    const acp = try parseSpecFile(acp_schema);
    defer acp.deinit();
    const fx_defs = field(fx.value, "$defs") orelse return error.TestUnexpectedResult;
    const acp_defs = field(acp.value, "$defs") orelse return error.TestUnexpectedResult;
    for ([_]struct { bytes: []const u8, ref: []const u8 }{
        .{ .bytes = "{\"$ref\": \"#/$defs/NoSuchType\"}", .ref = "#/$defs/NoSuchType" },
        .{ .bytes = "{\"$ref\": \"acp/v1/schema.json#/$defs/NoSuchType\"}", .ref = "acp/v1/schema.json#/$defs/NoSuchType" },
        .{ .bytes = "{\"properties\": {\"x\": {\"$ref\": \"#/$defs/NoSuchType\"}}}", .ref = "#/$defs/NoSuchType" },
    }) |case| {
        const doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.bytes, .{});
        defer doc.deinit();
        var refs: usize = 0;
        var failure: RefFailure = .{};
        try std.testing.expectError(error.NoSuchType, scanRefs(doc.value, fx_defs, acp_defs, &refs, &failure));
        try std.testing.expectEqualStrings(case.ref, failure.ref);
        try std.testing.expectEqual(@as(usize, 0), refs);
    }
}

test "tableValues reads the quoted first-column values of its table" {
    const doc =
        \\
        \\| `sh.fx/delivery` | Meaning |
        \\| --- | --- |
        \\| `"steer"` | Adds the prompt's text |
        \\| `"queue"` | Holds the prompt |
        \\
        \\Next paragraph.
        \\
    ;
    var buffer: [4][]const u8 = undefined;
    const values = try tableValues(doc, "| `sh.fx/delivery` |", &buffer);
    try std.testing.expectEqual(@as(usize, 2), values.len);
    try std.testing.expectEqualStrings("steer", values[0]);
    try std.testing.expectEqualStrings("queue", values[1]);
}

test "scanTableValues fails when the document has no table with the header" {
    var buffer: [4][]const u8 = undefined;
    var failure: TableFailure = .{};
    try std.testing.expectError(
        error.NoTable,
        scanTableValues("\n| `sh.fx/other` | Meaning |\n| --- | --- |\n| `\"steer\"` | Adds |\n", "| `sh.fx/delivery` |", &buffer, &failure),
    );
}

test "scanTableValues fails on a row whose value is not quoted and names the row" {
    const doc = "\n| `sh.fx/delivery` | Meaning |\n| --- | --- |\n| `steer` | Adds |\n";
    var buffer: [4][]const u8 = undefined;
    var failure: TableFailure = .{};
    try std.testing.expectError(error.MalformedRow, scanTableValues(doc, "| `sh.fx/delivery` |", &buffer, &failure));
    try std.testing.expectEqualStrings("| `steer` | Adds |", failure.line);
}

test "scanTableValues fails when the table has more rows than its buffer and names the extra row" {
    const doc = "\n| `sh.fx/delivery` | Meaning |\n| --- | --- |\n| `\"steer\"` | Adds |\n| `\"queue\"` | Holds |\n";
    var buffer: [1][]const u8 = undefined;
    var failure: TableFailure = .{};
    try std.testing.expectError(error.TableTooLong, scanTableValues(doc, "| `sh.fx/delivery` |", &buffer, &failure));
    try std.testing.expectEqualStrings("| `\"queue\"` | Holds |", failure.line);
}

test "tableValuesMessage names a malformed row and a table that is missing" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "the table under | `h` | has a malformed row: | `x` |\n",
        try tableValuesMessage(&buffer, error.MalformedRow, "| `h` |", 4, "| `x` |"),
    );
    try std.testing.expectEqualStrings(
        "sh-fx.md has no table that starts with | `h` |\n",
        try tableValuesMessage(&buffer, error.NoTable, "| `h` |", 4, ""),
    );
}

test "tableValuesMessage says a table has more rows than its buffer and names the first row that does not fit" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "the table under | `h` | has more rows than its buffer holds (1); the first row that does not fit is: | `\"b\"` | y |\n",
        try tableValuesMessage(&buffer, error.TableTooLong, "| `h` |", 1, "| `\"b\"` | y |"),
    );
}

test "scanTableValues reads a row indented with a tab" {
    const doc = "\n| `sh.fx/delivery` | Meaning |\n| --- | --- |\n| `\"steer\"` | Adds |\n\t| `\"queue\"` | Holds |\n";
    var buffer: [4][]const u8 = undefined;
    var failure: TableFailure = .{};
    const values = try scanTableValues(doc, "| `sh.fx/delivery` |", &buffer, &failure);
    try std.testing.expectEqual(@as(usize, 2), values.len);
    try std.testing.expectEqualStrings("queue", values[1]);
}

test "scanTableValues reads a first cell padded with tabs" {
    const doc = "\n| `sh.fx/delivery` | Meaning |\n| --- | --- |\n| \t`\"steer\"`\t | Adds |\n";
    var buffer: [4][]const u8 = undefined;
    var failure: TableFailure = .{};
    const values = try scanTableValues(doc, "| `sh.fx/delivery` |", &buffer, &failure);
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqualStrings("steer", values[0]);
}

test "codeSpanShown returns an all-space span as it is" {
    try std.testing.expectEqualStrings("  ", codeSpanShown("  "));
    try std.testing.expectEqualStrings(" \n ", codeSpanShown(" \n "));
}

/// Checks that the backticked name scan fails on `doc` with a name, and that the name is `span`.
fn expectBadNameSpan(doc: []const u8, span: []const u8) !void {
    var failure: NameScanFailure = .{};
    defer failure.deinit(std.testing.allocator);
    try std.testing.expectError(error.BadName, scanBacktickedNames(std.testing.allocator, doc, &failure));
    try std.testing.expectEqualStrings(span, failure.span);
}

test "the backticked name scan skips an all-space span and rejects padded bare prefixes" {
    try std.testing.expectEqual(@as(usize, 0), try checkBacktickedNames(std.testing.allocator, "Use `  ` and ` \n ` here.\n"));
    // CommonMark strips one space from each end of `  sh.fx/  ` only, so it shows " sh.fx/ " with spaces.
    try expectBadNameSpan("Then `  sh.fx/  ` breaks the rules.\n", " sh.fx/ ");
    // Only one end has a space, so Markdown keeps it: `_sh.fx/ ` shows "_sh.fx/ ".
    try expectBadNameSpan("Then `_sh.fx/ ` breaks the rules.\n", "_sh.fx/ ");
}

test "a keys table skips a header and separator line indented with a tab" {
    var failure: TableFailure = .{};
    const rows = try checkKeysTable(
        "\t| Today | Where | New | Kind | What it carries |\n\t| --- | --- | --- | --- | --- |\n| `_meta.fx.hooks` | `session/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings |\n",
        &failure,
    );
    try std.testing.expectEqual(@as(usize, 1), rows);
}
