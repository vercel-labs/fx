//! Fuzz targets for the hook engine's decoders and the host's file decoders.
//! The engine in `src/hooks/` imports only the standard library and its own
//! files, so the targets that feed it bytes live here, with the host, and reach
//! it through the front door. The host's trust file and run-log decoders live
//! here too, since they are not part of the engine.

const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const hook_verbs = @import("../cli/hook_verbs.zig");
const regex = @import("../regex/regex.zig");
const hooks_v2 = @import("libfx_hooks");

const config = hooks.config;
const match = hooks.match;
const protocol = hooks.protocol;
const event = hooks.event;
const answer = hooks.answer;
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
    const tails = comptime &[_][]const fuzz_seed.Read{ &.{}, &.{.{ .bytes = "Edit" }}, &.{.{ .bytes = "mcp__fs__write" }} };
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
    const names = [_]event.EventName{ .pre_tool_use, .stop, .user_prompt_submit, .post_tool_use };
    const name = names[smith.value(u8) % names.len];
    const on_failure: answer.OnFailure = if ((smith.value(u8) & 1) == 0) .proceed else .block;
    const code = smith.value(u8);
    // The caller's limit: one level less than the engine's default, the default, or a larger one that the engine must clamp.
    const depth_limits = [_]usize{ 255, 256, 300 };
    const updated_input_max_depth = depth_limits[smith.value(u8) % depth_limits.len];

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const result = try protocol.readOutput(arena_state.allocator(), name, on_failure, updated_input_max_depth, .{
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
            const looks_json = trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}';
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

test "a hook's exit code and output read as one answer or broken for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const tails = comptime &[_][]const fuzz_seed.Read{
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(0, 0, 0, 0, 0, true, false) }, .{ .bytes = "/missing" } },
        &.{ .{ .bytes = "boom\nmore" }, .{ .int = answerReadConfig(2, 0, 1, 0, 0, true, false) }, .{ .bytes = "/missing" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(3, 2, 0, 0, 5, true, false) }, .{ .bytes = "" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(4, 4, 0, 0, 0, false, false) }, .{ .bytes = "/guard.sh" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(0, 0, 0, 0, 0, true, true) }, .{ .bytes = "" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(1, 1, 0, 9, 0, true, false) }, .{ .bytes = "" } },
    };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "{\"decision\":\"allow\"}",
        "{\"decision\":\"deny\",\"reason\":\"no\"}",
        "{\"additional_context\":\"ctx\"}",
        "hello",
        "{}",
        "{\"foo\":true}",
        "\xff\xfe",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzAnswerRead, &seeds);
    try testing.fuzz({}, fuzzAnswerRead, .{ .corpus = &(seeds ++ @import("fuzz_corpus").hook_answer_read.*) });
}

test "every saved input of the hook_answer_read fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_answer_read, hook_answer_read_buffer_bytes);
}

/// The most bytes of an input that `fuzzAnswerRead` reads. A saved input past it
/// reads as empty.
const hook_answer_read_buffer_bytes = 4096;

fn answerReadConfig(tag_index: u64, kind: u64, code: u64, signal: u64, timeout: u64, missing: bool, over_limit: bool) u64 {
    return (tag_index & 7) |
        ((kind & 7) << 3) |
        ((code & 0xff) << 6) |
        ((signal & 0xff) << 14) |
        ((timeout & 0xff) << 22) |
        (@as(u64, @intFromBool(missing)) << 30) |
        (@as(u64, @intFromBool(over_limit)) << 31);
}

fn fuzzAnswerRead(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var stdout_buffer: [hook_answer_read_buffer_bytes]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var path_buffer: [256]u8 = undefined;
    const stdout = stdout_buffer[0..@intCast(smith.slice(&stdout_buffer))];
    const stderr = stderr_buffer[0..@intCast(smith.slice(&stderr_buffer))];
    const answer_config = smith.value(u64);
    const path = path_buffer[0..@intCast(smith.slice(&path_buffer))];

    const tags = [_]hooks_v2.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };
    const tag = tags[@intCast((answer_config & 7) % tags.len)];
    const kind: u8 = @intCast((answer_config >> 3) & 7);
    const code: u8 = @intCast((answer_config >> 6) & 0xff);
    const signal: u8 = @intCast((answer_config >> 14) & 0xff);
    const timeout: u8 = @intCast((answer_config >> 22) & 0xff);
    const missing = ((answer_config >> 30) & 1) == 1;
    const over_limit = ((answer_config >> 31) & 1) == 1;
    const exit: hooks_v2.Exit = switch (kind % 5) {
        0 => .{ .code = code },
        1 => .{ .signal = signal },
        2 => .{ .timeout = timeout },
        3 => .stopped,
        else => if (missing)
            .{ .not_started = .{ .missing_program = path } }
        else
            .{ .not_started = .{ .not_executable = path } },
    };
    const result = try hooks_v2.readAnswer(arena, tag, exit, .{
        .stdout = stdout,
        .stderr = stderr,
        .stdout_over_limit = over_limit,
    });

    switch (exit) {
        .code => |exit_code| if (exit_code != 0) {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .exit_code => |info| try testing.expectEqual(exit_code, info.code),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .signal => |number| {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .signal => |value| try testing.expectEqual(number, value),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .timeout => |seconds| {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .timeout => |value| try testing.expectEqual(@as(u32, seconds), value),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .stopped => {
            try testing.expect(result == .none);
            return;
        },
        .not_started => |started| {
            switch (result) {
                .broken => |cause| switch (started) {
                    .missing_program => |program| switch (cause) {
                        .missing_program => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .not_executable => |program| switch (cause) {
                        .not_executable => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .not_a_program => |program| switch (cause) {
                        .not_a_program => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .missing_interpreter => |program| switch (cause) {
                        .missing_interpreter => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .other => |name| switch (cause) {
                        .other => |got| try testing.expectEqualStrings(name, got),
                        else => return error.TestUnexpectedResult,
                    },
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
    }

    if (over_limit or stdout.len > hooks_v2.limits.max_stdout_bytes) {
        switch (result) {
            .broken => |cause| try testing.expect(cause == .too_large),
            else => return error.TestUnexpectedResult,
        }
        return;
    }
    if (!std.unicode.utf8ValidateSlice(stdout)) {
        switch (result) {
            .broken => |cause| try testing.expect(cause == .not_utf8),
            else => return error.TestUnexpectedResult,
        }
        return;
    }
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0) {
        try testing.expect(result == .none);
        return;
    }
    switch (result) {
        .none, .allow => {},
        .deny => |text| {
            try testing.expect(tag == .pre_tool_use or tag == .user_prompt_submit);
            try testing.expect(text.len <= stdout.len);
        },
        .context => |text| {
            try testing.expect(tag == .post_tool_use or tag == .session_start or tag == .user_prompt_submit);
            try testing.expect(text.len <= stdout.len);
        },
        .@"continue" => |text| {
            try testing.expect(tag == .stop);
            try testing.expect(text.len <= stdout.len);
        },
        .broken => |cause| switch (cause) {
            .exit_code, .signal, .timeout, .missing_program, .not_executable, .not_a_program, .missing_interpreter, .other, .not_utf8, .too_large => return error.TestUnexpectedResult,
            .unknown_key, .not_text, .duplicate_key, .wrong_decision => |text| try testing.expect(text.len <= stdout.len),
            .not_one_object, .empty_answer, .no_reason, .missing_decision => {},
        },
    }
}

test "a trust file loads into folders, approvals, and disabled hooks, or is refused, for fuzzed bytes" {
    try testing.fuzz({}, fuzzTrustLoad, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1}",
            "{\"version\":1,\"trusted\":[],\"folders\":[\"/work/app\"],\"approved\":[{\"path\":\"/work/app/.fx/hooks.json\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}],\"disabled\":[]}",
            "{\"version\":1,\"approved\":[{\"path\":\"/p/hooks.json\",\"workspace\":\"/w\",\"hooks_sha256\":\"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB\"}]}",
            "{\"version\":1,\"folders\":[\"/a\",\"/a\"],\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"},{\"path\":\"/a\",\"hooks_sha256\":\"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd\"}]}",
            "{\"version\":1,\"trusted\":[{\"digest\":\"abababababababababababababababababababababababababababababababab\",\"label\":\"x\",\"by\":\"agent\"}],\"folders\":[\"\"]}",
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
    try testing.expect(store.legacy.items.len <= trust.max_entries);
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
