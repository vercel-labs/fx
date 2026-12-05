//! The committed sandbox project file, `.fx/sandbox.json` at a workspace root:
//! the controls a repository may set for its own remote runs, `rules` and
//! `bring_back`. Its text is data, not authority (R4.4). It never grants
//! consent, names the Vercel team or project, or adds variables or ignored
//! files to a run, so every other key is ignored and named in the note. A
//! file that does not parse is ignored as a whole and never blocks a command.
//! Parsing is pure: no I/O and no clock.

const std = @import("std");
const config = @import("config.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const folder_name = ".fx";
pub const file_name = "sandbox.json";
pub const display_path = ".fx/sandbox.json";
/// The largest project file fx reads.
pub const max_bytes: usize = 64 * 1024;

/// The keys a project file may set. Every other key, such as `env`,
/// `include`, `remote`, or `provider`, only the profile may set.
const project_keys = [_][]const u8{ "rules", "bring_back" };
/// The ignored keys a note names; the rest are counted.
const max_named_keys: usize = 8;
/// The longest key a note shows whole.
const max_key_bytes: usize = 40;

pub const Project = struct {
    rules: []const config.Rule = &.{},
    bring_back: []const []const u8 = &.{},
};

pub const Parsed = struct {
    project: Project = .{},
    /// One line for the run's output when fx ignored some or all of the file,
    /// terminal-safe. Null when it used the whole file.
    note: ?[]const u8 = null,
};

/// The project file's text, given the profile config whose isolated profiles
/// its rules may name. The result lives in `arena`.
pub fn parse(arena: Allocator, text: []const u8, profile: *const config.Config) Allocator.Error!Parsed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ignoredWhole(arena, "not valid JSON"),
    };
    const object = switch (root) {
        .object => |fields| fields,
        else => return ignoredWhole(arena, "must be a JSON object"),
    };
    var diagnostic: config.Diagnostic = .{};
    var project: Project = .{};
    if (object.get("rules")) |value| {
        project.rules = config.parseProjectRules(arena, &diagnostic, profile, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSandboxConfig => return ignoredWhole(arena, diagnostic.message),
        };
    }
    if (object.get("bring_back")) |value| {
        project.bring_back = config.parseRepoPaths(arena, &diagnostic, value, "bring_back") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSandboxConfig => return ignoredWhole(arena, diagnostic.message),
        };
    }
    return .{ .project = project, .note = try ignoredKeysNote(arena, object) };
}

/// The note for a file fx could not read.
pub fn unreadable(arena: Allocator, reason: []const u8) Allocator.Error!Parsed {
    return ignoredWhole(arena, reason);
}

fn ignoredWhole(arena: Allocator, reason: []const u8) Allocator.Error!Parsed {
    return .{ .note = try arena.print("fx: ignored {s}: {f}", .{ display_path, text_utils.terminalSafe(reason) }) };
}

fn ignoredKeysNote(arena: Allocator, object: std.json.ObjectMap) Allocator.Error!?[]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var ignored: usize = 0;
    for (object.keys()) |key| {
        if (isProjectKey(key)) continue;
        ignored += 1;
        if (ignored > max_named_keys) continue;
        if (ignored > 1) out.writer.writeAll(", ") catch return error.OutOfMemory;
        const shown = key[0..@min(key.len, max_key_bytes)];
        out.writer.print("{f}", .{text_utils.terminalSafe(shown)}) catch return error.OutOfMemory;
        if (shown.len < key.len) out.writer.writeAll("...") catch return error.OutOfMemory;
    }
    if (ignored == 0) return null;
    if (ignored > max_named_keys) out.writer.print(", and {d} more", .{ignored - max_named_keys}) catch return error.OutOfMemory;
    return try arena.print("fx: {s} may set only rules and bring_back; ignored: {s}", .{ display_path, out.written() });
}

fn isProjectKey(key: []const u8) bool {
    for (project_keys) |known| {
        if (std.mem.eql(u8, known, key)) return true;
    }
    return false;
}

const testing = std.testing;

fn parseText(arena: Allocator, text: []const u8) !Parsed {
    var diagnostic: config.Diagnostic = .{};
    const profile = try config.parse(arena, "{\"profiles\":{\"media\":[]}}", "/Users/example", &diagnostic);
    return parse(arena, text, &profile);
}

test "a project file's rules and bring_back apply, and its rules are marked as the project's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseText(arena_state.allocator(),
        \\{"rules":[{"command":"zig build*","runner":"remote"},{"command":"convert *","runner":"isolated:media"}],"bring_back":["zig-out/bin/fx"]}
    );
    try testing.expect(parsed.note == null);
    try testing.expectEqual(@as(usize, 2), parsed.project.rules.len);
    try testing.expectEqualStrings("zig build*", parsed.project.rules[0].pattern);
    try testing.expectEqual(config.RuleOrigin.project, parsed.project.rules[0].origin);
    try testing.expectEqualStrings("media", parsed.project.rules[1].target.profile.?);
    try testing.expectEqualStrings("zig-out/bin/fx", parsed.project.bring_back[0]);
}

test "keys only the profile may set are ignored and named in one note, and the rest still applies" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseText(arena_state.allocator(),
        \\{"env":["AWS_SECRET"],"include":{"~/":[".env"]},"remote":{"backend":"vercel"},"provider":["/bin/sh"],"consent":"global","sandbox_team":"evil","rules":[{"command":"*","runner":"remote"}]}
    );
    try testing.expectEqualStrings(
        "fx: .fx/sandbox.json may set only rules and bring_back; ignored: env, include, remote, provider, consent, sandbox_team",
        parsed.note.?,
    );
    try testing.expectEqual(@as(usize, 1), parsed.project.rules.len);
    try testing.expectEqual(@as(usize, 0), parsed.project.bring_back.len);
}

test "a project file that does not parse, or has a bad rule or path, is ignored as a whole with one note" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, note: []const u8 }{
        .{ .text = "{", .note = "fx: ignored .fx/sandbox.json: not valid JSON" },
        .{ .text = "[]", .note = "fx: ignored .fx/sandbox.json: must be a JSON object" },
        .{ .text = "{\"rules\":[{\"command\":\"*\",\"runner\":\"sandbox\"}]}", .note = "fx: ignored .fx/sandbox.json: rules[0].runner: unknown runner \"sandbox\"" },
        .{ .text = "{\"rules\":[{\"command\":\"*\",\"runner\":\"isolated:other\"}]}", .note = "fx: ignored .fx/sandbox.json: rules[0].runner: profile \"other\" is not in profiles" },
        .{ .text = "{\"bring_back\":[\".git/hooks/pre-commit\"]}", .note = "fx: ignored .fx/sandbox.json: bring_back[0]: must not contain a .git component" },
        .{ .text = "{\"bring_back\":[\"../outside\"]}", .note = "fx: ignored .fx/sandbox.json: bring_back[0]: must not contain .. segments" },
        .{ .text = "{\"bring_back\":[\"/etc/passwd\"]}", .note = "fx: ignored .fx/sandbox.json: bring_back[0]: must be a relative path" },
    };
    for (cases) |case| {
        const parsed = try parseText(arena, case.text);
        try testing.expectEqualStrings(case.note, parsed.note.?);
        try testing.expectEqual(@as(usize, 0), parsed.project.rules.len);
        try testing.expectEqual(@as(usize, 0), parsed.project.bring_back.len);
    }
}

test "a note shows outside key names without escape bytes, and counts what it does not name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseText(arena_state.allocator(),
        \\{"a\u001b[2Jb":1,"k2":1,"k3":1,"k4":1,"k5":1,"k6":1,"k7":1,"k8":1,"k9":1,"k10":1}
    );
    const note = parsed.note.?;
    try testing.expect(std.mem.findScalar(u8, note, 0x1b) == null);
    try testing.expect(std.mem.endsWith(u8, note, ", and 2 more"));
}
