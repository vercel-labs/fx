//! Fuzz targets for the hook engine's decoders and the host's file decoders.
//! The engine in `src/hooks/` imports only the standard library and its own
//! files, so the targets that feed it bytes live here, with the host, and reach
//! it through the front door. The host's trust file and run-log decoders live
//! here too, since they are not part of the engine.

const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const hook_verbs = @import("../cli/hook_verbs.zig");
const user_hooks = @import("../agent/runtime/user_hooks.zig");
const libfx_hooks = @import("../../acp/libfx_hooks.zig");
const json_depth = @import("../shared/json_depth.zig");
const regex = @import("../regex/regex.zig");

const config = hooks.config;
const match = hooks.match;
const protocol = hooks.protocol;
const event = hooks.event;
const limits = hooks.limits;
const testing = std.testing;

test "a hook file parses into owned hooks and diagnostics for fuzzed bytes" {
    try testing.fuzz({}, fuzzParseHookFile, .{
        .corpus = &(@import("fuzz_seed").slices(.{""}) ++ @import("fuzz_corpus").hook_file_parse.*),
    });
}

test "every saved input of the hook_file_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_file_parse, hook_file_parse_buffer_bytes);
}

/// The most bytes of an input that `fuzzParseHookFile` reads. A saved input past it
/// reads as empty.
const hook_file_parse_buffer_bytes = 8192;

fn fuzzParseHookFile(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var buffer: [hook_file_parse_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var file = try config.parse(alloc, bytes, .{ .layer = .profile, .workspace_root = "/Users/example/workspace" });
    defer file.deinit(alloc);

    // Whatever the bytes, each hook keeps the bounds its limits set: a timeout from 1 ms up to the longest one a
    // hook may ask for, an id and a matcher within their sizes, and no more hooks than one file may hold.
    try testing.expect(file.hooks.len <= limits.hooks_per_file);
    for (file.hooks) |hook| {
        try testing.expect(hook.timeout_ms >= 1 and hook.timeout_ms <= limits.max_timeout_ms);
        try testing.expect(hook.id.len >= 1 and hook.id.len <= limits.hook_id_bytes);
        try testing.expect(hook.matcher_text.len <= limits.matcher_bytes);
        _ = hook.matcher.matchesTool("shell");
    }
}

test "a hook matcher compiles or is refused, and a compiled matcher answers any name for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    // Each pattern with an empty name, a name in a list, and a tool name a pattern can match.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .bytes = "Edit" }}, &.{.{ .bytes = "mcp__fs__write" }} };
    // `(a|b-ac|d)c` holds a plain name inside a group. A split that ignored groups would spell out `b-ac`, which
    // the pattern finds inside it (`ac`) but does not match whole.
    const seeds = fuzz_seed.slicesThen(.{ "", "Bash|Edit", "mcp__.*__write", "(a|b-ac|d)c", "Read|my-tool" }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzCompile, &seeds);
    try testing.fuzz({}, fuzzCompile, .{ .corpus = &(seeds ++ @import("fuzz_corpus").hook_matcher_compile.*) });
}

test "every saved input of the hook_matcher_compile fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_matcher_compile, hook_matcher_compile_buffer_bytes);
}

/// The most bytes of an input that `fuzzCompile` reads. A saved input past it
/// reads as empty.
const hook_matcher_compile_buffer_bytes = 1536;

fn fuzzCompile(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var pattern_buffer: [hook_matcher_compile_buffer_bytes]u8 = undefined;
    var name_buffer: [256]u8 = undefined;
    const pattern = pattern_buffer[0..@intCast(smith.slice(&pattern_buffer))];
    const name = name_buffer[0..@intCast(smith.slice(&name_buffer))];

    var matcher = match.compile(alloc, pattern) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidMatcher, error.MatcherTooLong => return,
    };
    defer matcher.deinit(alloc);

    // Any name answers without a panic. A name list answers true exactly when some non-empty part is the whole name.
    _ = matcher.matches(name);
    _ = matcher.matchesTool(name);
    switch (matcher.kind) {
        .all => try testing.expect(matcher.matches(name)),
        .names => {
            var expected = false;
            var parts = std.mem.splitScalar(u8, pattern, '|');
            while (parts.next()) |part| {
                if (part.len > 0 and std.mem.eql(u8, part, name)) expected = true;
            }
            try testing.expectEqual(expected, matcher.matches(name));
        },
        .regex => {},
    }
    // Each name the matcher spells out whole it also matches, so a hook that runs for a name an older fx gave a
    // tool names that name itself.
    for (matcher.spelledNames()) |spelled| {
        try testing.expect(spelled.len > 0);
        try testing.expect(matcher.matches(spelled));
    }
    // A regular expression searches anywhere in a value, so the check above passes for any piece of its own text.
    // A spelled name is a whole alternative at the top of the pattern, so the pattern anchored at both ends matches
    // it whole too.
    if (matcher.spelledNames().len == 0) return;
    const anchored = try std.mem.concat(alloc, u8, &.{ "^(", pattern, ")$" });
    defer alloc.free(anchored);
    var whole = regex.compile(alloc, anchored) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Four more bytes or one more group can pass the regular expression's limits, and an empty part of a name
        // list is no regular expression; the checks above still hold.
        error.InvalidPattern, error.PatternTooLong => return,
    };
    defer whole.deinit(alloc);
    for (matcher.spelledNames()) |spelled| try testing.expect(whole.matches(spelled));
}

test "a hook's stdout and exit code read as one answer or failure, borrowing from the output for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    // Each stdout with no stderr and the first of each choice, then with stderr, a block on failure,
    // exit code 2 and the engine's default limit, then with empty stderr, a Stop and the larger limit.
    const tails: []const []const fuzz_seed.Read = comptime &.{ &.{}, &.{ .{ .bytes = "oops\nmore" }, fuzz_seed.value(u8, 0), fuzz_seed.value(u8, 1), fuzz_seed.value(u8, 2), fuzz_seed.value(u8, 1) }, &.{ .{ .bytes = "" }, fuzz_seed.value(u8, 1), fuzz_seed.value(u8, 0), fuzz_seed.value(u8, 0), fuzz_seed.value(u8, 2) } };
    const seeds = fuzz_seed.slicesThen(.{ "", "{\"decision\":\"block\",\"reason\":\"no\"}", "plain context" }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzReadOutput, &seeds);
    try testing.fuzz({}, fuzzReadOutput, .{ .corpus = &(seeds ++ @import("fuzz_corpus").hook_output_read.*) });
}

test "every saved input of the hook_output_read fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_output_read, hook_output_read_buffer_bytes);
}

/// The most bytes of an input that `fuzzReadOutput` reads. A saved input past it
/// reads as empty.
const hook_output_read_buffer_bytes = 4096;

fn fuzzReadOutput(_: void, smith: *testing.Smith) !void {
    var stdout_buffer: [hook_output_read_buffer_bytes]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    const stdout = stdout_buffer[0..@intCast(smith.slice(&stdout_buffer))];
    const stderr = stderr_buffer[0..@intCast(smith.slice(&stderr_buffer))];
    const names = std.enums.values(event.EventName);
    const name = names[smith.value(u8) % names.len];
    // Consume the former on_failure byte so inline seeds and saved corpus inputs stay aligned.
    _ = smith.value(u8);
    const code = smith.value(u8);
    // The caller's limit: one level less than the engine's default, the default, or a larger one that the engine must clamp.
    const depth_limits = [_]usize{ 63, 64, 100 };
    const updated_input_max_depth = depth_limits[smith.value(u8) % depth_limits.len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try protocol.readOutput(arena_state.allocator(), name, updated_input_max_depth, .{
        .code = code,
        .stdout = stdout,
        .stderr = stderr,
    });

    switch (result) {
        // An exit-code failure names the code it saw, and its detail is the first line of stderr.
        .failure => |failure| if (failure.kind == .exit_code) {
            try testing.expectEqual(@as(?u8, code), failure.exit_code);
            try expectWithin(stderr, failure.detail);
        },
        // Plain stdout becomes context only when it is not JSON and the exit was 0, and then it borrows from stdout.
        .answer => |value| if (value.additional_context) |context| {
            const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
            const looks_json = trimmed.len > 0 and trimmed[0] == '{';
            if (code == 0 and !looks_json) try expectWithin(stdout, context);
        },
        // readOutput only reads a process's output, so it never reports a hook that did not start.
        .changed => return error.TestUnexpectedResult,
    }
}

fn expectWithin(input: []const u8, borrowed: []const u8) !void {
    if (borrowed.len == 0) return;
    const start = @intFromPtr(input.ptr);
    const borrowed_start = @intFromPtr(borrowed.ptr);
    try testing.expect(borrowed_start >= start);
    try testing.expect(borrowed_start + borrowed.len <= start + input.len);
}

test "a trust file loads into folders, approvals, and disabled hooks, or is refused, for fuzzed bytes" {
    try testing.fuzz({}, fuzzTrustLoad, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":2}",
            "{\"version\":2,\"trusted\":[],\"folders\":[\"/work/app\"],\"approved\":[{\"path\":\"/work/app/.fx/hooks.json\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}],\"disabled\":[]}",
            "{\"version\":2,\"approved\":[{\"path\":\"/p/hooks.json\",\"workspace\":\"/w\",\"hooks_sha256\":\"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB\"}]}",
            "{\"version\":2,\"folders\":[\"/a\",\"/a\"],\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"},{\"path\":\"/a\",\"hooks_sha256\":\"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd\"}]}",
            "{\"version\":2,\"trusted\":[{\"digest\":\"abababababababababababababababababababababababababababababababab\",\"label\":\"x\",\"by\":\"agent\"}],\"folders\":[\"\"]}",
        }) ++ @import("fuzz_corpus").hook_trust_load.*),
    });
}

test "every saved input of the hook_trust_load fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_trust_load, hook_trust_load_buffer_bytes);
}

/// The most bytes of an input that `fuzzTrustLoad` reads. A saved input past it
/// reads as empty.
const hook_trust_load_buffer_bytes = 8192;

/// A trust file is outside bytes: anyone with the person's account can edit it. Its bytes parse into a store within
/// the caps or are refused, and a store that parsed writes back as text that parses into the same text again.
fn fuzzTrustLoad(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var buffer: [hook_trust_load_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];

    var store = trust.parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.TrustFileInvalid => return,
    };
    defer store.deinit(alloc);
    try expectWithinTrustInput(&store, bytes.len);

    const once = try trust.render(alloc, &store);
    defer alloc.free(once);
    var again = try trust.parse(alloc, once);
    defer again.deinit(alloc);
    const twice = try trust.render(alloc, &again);
    defer alloc.free(twice);
    try testing.expectEqualStrings(once, twice);
}

/// A parsed store holds at most the entries the parser allows, no two equal folders or approvals, and no text longer
/// than the bytes it came from.
fn expectWithinTrustInput(store: *const trust.Store, input_len: usize) !void {
    try testing.expect(store.folders.items.len <= trust.max_entries);
    try testing.expect(store.approved.items.len <= trust.max_entries);
    try testing.expect(store.disabled.items.len <= trust.max_entries);
    for (store.folders.items, 0..) |folder, index| {
        try testing.expect(folder.len > 0 and folder.len <= input_len);
        for (store.folders.items[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, folder, other));
    }
    for (store.approved.items) |approval| {
        try testing.expect(approval.path.len > 0 and approval.path.len <= input_len);
        for (approval.hooks_sha256) |c| try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
    for (store.disabled.items) |item| {
        try testing.expect(item.workspace.len <= input_len);
        try testing.expect(item.id.len <= input_len);
    }
}

test "a run-log line is read as one run, or skipped, for fuzzed bytes" {
    try testing.fuzz({}, fuzzHookLogLine, .{
        .corpus = &(@import("fuzz_seed").slices(.{""}) ++ @import("fuzz_corpus").hook_log_line.*),
    });
}

test "every saved input of the hook_log_line fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_log_line, hook_log_line_buffer_bytes);
}

/// The most bytes of an input that `fuzzHookLogLine` reads. A saved input past it
/// reads as empty.
const hook_log_line_buffer_bytes = 4096;

fn fuzzHookLogLine(_: void, smith: *testing.Smith) !void {
    var buffer: [hook_log_line_buffer_bytes]u8 = undefined;
    const line = buffer[0..@intCast(smith.slice(&buffer))];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entry = (try hook_verbs.parseHookLogLine(arena, line)) orelse return;

    // A line that is read as a run has every field the log writes, with the kind the read expects. A second
    // decode of the same bytes must agree with what was read.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    try testing.expect(parsed == .object);
    const object = parsed.object;
    try testing.expectEqual(entry.time_ms, object.get("time_ms").?.integer);
    try testing.expectEqualStrings(entry.event, object.get("event").?.string);
    try testing.expectEqualStrings(entry.surface, object.get("surface").?.string);
    try testing.expectEqualStrings(entry.decision, object.get("decision").?.string);
    try testing.expectEqual(@as(i64, @intCast(entry.ran)), object.get("ran").?.integer);
    try testing.expectEqual(@as(i64, @intCast(entry.notices)), object.get("notices").?.integer);
    try expectOptionalLogText(entry.match, object, "match");
    try expectOptionalLogText(entry.session_id, object, "session_id");
    try expectOptionalLogText(entry.decided_by, object, "decided_by");
    try expectOptionalLogText(entry.reason, object, "reason");
}

/// An optional field of a run line is present, and is null or a string equal to what was read.
fn expectOptionalLogText(value: ?[]const u8, object: std.json.ObjectMap, key: []const u8) !void {
    const json_value = object.get(key) orelse return error.TestUnexpectedResult;
    switch (json_value) {
        .null => try testing.expect(value == null),
        .string => |text| {
            try testing.expect(value != null);
            try testing.expectEqualStrings(text, value.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a hook test input JSON object parses into bounded raw-JSON fields or is refused for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = fuzz_seed.slices(.{
        "",
        "{}",
        "{\"tool_name\":\"shell\",\"tool_input\":{\"command\":\"ls\"}}",
        "[1,2,3]",
    });
    try fuzz_seed.expectSeedsReadWhole({}, fuzzHookInputParse, &seeds);
    try testing.fuzz({}, fuzzHookInputParse, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").hook_input_parse.*),
    });
}

test "every saved input of the hook_input_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_input_parse, hook_input_parse_buffer_bytes);
}

/// The most bytes of an input that `fuzzHookInputParse` reads. A saved input past it
/// reads as empty.
const hook_input_parse_buffer_bytes = 4096;

fn fuzzHookInputParse(_: void, smith: *testing.Smith) !void {
    var buffer: [hook_input_parse_buffer_bytes]u8 = undefined;
    const text = buffer[0..@intCast(smith.slice(&buffer))];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = hook_verbs.parseHookInputForTest(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidHookInput => return,
        error.HookInputTooDeep => {
            try testing.expect(json_depth.exceedsDepth(text, json_depth.stringify_max_depth));
            return;
        },
        else => return err,
    };

    try testing.expect(!json_depth.exceedsDepth(text, json_depth.stringify_max_depth));
    for (fields) |field| {
        const raw = switch (field.value) {
            .json => |json| json,
            else => return error.TestUnexpectedResult,
        };
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    }
}

test "a toolbox hook argument rewrite returns bounded JSON with object arguments or null for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const tails: []const []const fuzz_seed.Read = comptime &.{
        &.{},
        &.{.{ .bytes = "{\"command\":\"pwd\"}" }},
        &.{.{ .bytes = "[1,2]" }},
    };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "{\"run\":\"shell\",\"arguments\":{\"command\":\"ls\"}}",
        "{\"run\":\"shell\",\"arguments\":\"{}\"}",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzHookToolboxRewrite, &seeds);
    try testing.fuzz({}, fuzzHookToolboxRewrite, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").hook_toolbox_rewrite.*),
    });
}

test "every saved input of the hook_toolbox_rewrite fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_toolbox_rewrite, hook_toolbox_rewrite_buffer_bytes);
}

/// The most bytes per JSON slice that `fuzzHookToolboxRewrite` reads. A saved input past it
/// reads as empty.
const hook_toolbox_rewrite_buffer_bytes = 4096;

fn fuzzHookToolboxRewrite(_: void, smith: *testing.Smith) !void {
    var outer_buffer: [hook_toolbox_rewrite_buffer_bytes]u8 = undefined;
    var updated_buffer: [hook_toolbox_rewrite_buffer_bytes]u8 = undefined;
    const outer_json = outer_buffer[0..@intCast(smith.slice(&outer_buffer))];
    const updated = updated_buffer[0..@intCast(smith.slice(&updated_buffer))];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rewritten = (try user_hooks.toolboxWithArgumentsForTest(arena, outer_json, updated)) orelse return;
    try testing.expect(!json_depth.exceeds(rewritten));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, rewritten, .{});
    try testing.expect(parsed == .object);
    const args = parsed.object.get("arguments") orelse return error.TestUnexpectedResult;
    try testing.expect(args == .object);
}

test "a libfx hooks config parses into a capture flag, none, or an error without leaking for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    try testing.expectEqual(@as(?libfx_hooks.Config, null), try libfx_hooks.parseConfig(testing.allocator, null));
    const seeds = fuzz_seed.slices(.{
        "",
        "{}",
        "{\"hooks\":{}}",
        "{\"hooks\":{\"captureContent\":true}}",
        "{\"_meta\":{\"fx\":{\"hooks\":{\"captureContent\":false}}}}",
    });
    try fuzz_seed.expectSeedsReadWhole({}, fuzzLibfxHooksConfig, &seeds);
    try testing.fuzz({}, fuzzLibfxHooksConfig, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").libfx_hooks_config.*),
    });
}

test "every saved input of the libfx_hooks_config fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").libfx_hooks_config, libfx_hooks_config_buffer_bytes);
}

/// The most bytes of an input that `fuzzLibfxHooksConfig` reads. A saved input past it
/// reads as empty.
const libfx_hooks_config_buffer_bytes = 4096;

fn fuzzLibfxHooksConfig(_: void, smith: *testing.Smith) !void {
    var buffer: [libfx_hooks_config_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    _ = libfx_hooks.parseConfig(testing.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
}

test "hooks JSON depth limit and scanner match shared json_depth across depths 0 through 100" {
    const max_parity_depth: usize = 100;
    try testing.expectEqual(@as(usize, 64), limits.max_json_depth);
    try testing.expectEqual(@as(usize, json_depth.max_depth), limits.max_json_depth);

    var nested: [max_parity_depth * 2]u8 = undefined;
    for (0..max_parity_depth + 1) |depth| {
        @memset(nested[0..depth], '[');
        @memset(nested[depth .. depth * 2], ']');
        const text = nested[0 .. depth * 2];
        for (0..max_parity_depth + 1) |max| {
            try testing.expectEqual(json_depth.exceedsDepth(text, max), limits.exceedsJsonDepth(text, max));
        }
    }

    const cases = [_][]const u8{
        "",
        "{}",
        "[]",
        "\"[{\"",
        "{\"a\":\"\\\"[[[\\\"\"}",
        "\"\\\\\"[[",
        "\"\\\"[[\"",
        "\"unterminated [[[[",
        "]}]}[]",
        "{}{}{}{}",
        "{\"a\":[{\"b\":[{\"c\":1}]}]}",
    };
    for (cases) |text| {
        for (0..8) |max| {
            try testing.expectEqual(json_depth.exceedsDepth(text, max), limits.exceedsJsonDepth(text, max));
        }
    }
}

test "parsed hook fingerprints agree on normalized equivalents and separate distinct definitions" {
    const alloc = testing.allocator;
    const parseHash = struct {
        fn one(a: std.mem.Allocator, raw: []const u8) ![std.crypto.hash.sha2.Sha256.digest_length]u8 {
            var file = try config.parse(a, raw, .{ .layer = .profile, .workspace_root = "/Users/example/workspace" });
            defer file.deinit(a);
            try testing.expectEqual(@as(usize, 1), file.hooks.len);
            return file.hooks[0].hash;
        }
    }.one;

    // A command string with args normalizes to the same argv array as command: [...].
    const split_args = try parseHash(alloc, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo\",\"args\":[\"a\",\"b\"]}]}]}}");
    const argv_form = try parseHash(alloc, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":[\"echo\",\"a\",\"b\"]}]}]}}");
    try testing.expectEqualSlices(u8, &split_args, &argv_form);

    // Distinct boundaries, command forms, matchers, events, timeouts, and failure modes produce distinct hashes.
    const distinct = [_][]const u8{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":[\"echo\",\"a\",\"b\"]}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":[\"echo\",\"ab\"]}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":[\"echoa\",\"b\"]}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo a b\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"read_file\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo a b\"}]}]}}",
        "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo a b\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo a b\",\"timeout\":10}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo a b\",\"on_failure\":\"block\"}]}]}}",
    };
    var hashes: [distinct.len][std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    for (distinct, 0..) |raw, i| hashes[i] = try parseHash(alloc, raw);
    for (hashes, 0..) |lhs, i| {
        for (hashes[i + 1 ..]) |rhs| {
            try testing.expect(!std.mem.eql(u8, &lhs, &rhs));
        }
    }
}
