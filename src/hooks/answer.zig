//! How one hook process ended and what it answered.

const std = @import("std");
const limits = @import("limits.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Why a hook program could not be started.
pub const NotStarted = union(enum) {
    missing_program: []const u8,
    not_executable: []const u8,
    not_a_program: []const u8,
    missing_interpreter: []const u8,
    other: []const u8,
};

/// How one hook process ended.
pub const Exit = union(enum) {
    /// The process exited normally with this code.
    code: u8,
    /// A signal ended the process.
    signal: u8,
    /// fx stopped the process at its timeout, in seconds.
    timeout: u32,
    /// fx stopped the process because the turn was cancelled.
    stopped,
    /// The program could not be started.
    not_started: NotStarted,
};

/// What one hook process printed. The slices are borrowed from the caller.
pub const Output = struct {
    /// At most limits.max_stdout_bytes.
    stdout: []const u8,
    /// True when the hook printed more than fx keeps, so `stdout` is not whole.
    stdout_over_limit: bool = false,
    /// The first limits.max_stderr_bytes.
    stderr: []const u8 = "",
};

/// Why a hook's answer is broken. Slices are allocated in the answer's arena.
pub const Cause = union(enum) {
    exit_code: struct { code: u8, stderr_first_line: []const u8 = "" },
    signal: u8,
    timeout: u32,
    not_one_object,
    empty_answer,
    unknown_key: []const u8,
    missing_decision,
    not_text: []const u8,
    duplicate_key: []const u8,
    wrong_decision: []const u8,
    no_reason,
    not_utf8,
    too_large,
    missing_program: []const u8,
    not_executable: []const u8,
    not_a_program: []const u8,
    missing_interpreter: []const u8,
    other: []const u8,
};

/// What one hook answered. Every slice is allocated in the answer's arena.
/// The text comes from the hook and is not terminal-safe yet: the host makes
/// it safe before it shows it.
pub const Answer = union(enum) {
    none,
    allow,
    deny: []const u8,
    context: []const u8,
    @"continue": []const u8,
    broken: Cause,
};

/// Reads one hook's exit and output as an answer. `exit` is how the process
/// ended, and `output` is what it printed. fx looks at the exit
/// first, then the size, then UTF-8, then the JSON. A stopped hook has no
/// answer and is not passed here. Every slice in the returned answer is
/// allocated in `arena`; the caller frees them by freeing `arena`. The text
/// comes from the hook and is not terminal-safe yet: the host makes it safe
/// before it shows it.
pub fn readAnswer(
    arena: Allocator,
    tag: types.Tag,
    exit: Exit,
    output: Output,
) Allocator.Error!Answer {
    switch (exit) {
        .stopped => return .none,
        .timeout => |seconds| return .{ .broken = .{ .timeout = seconds } },
        .signal => |signal| return .{ .broken = .{ .signal = signal } },
        .not_started => |started| switch (started) {
            .missing_program => |path| return .{ .broken = .{ .missing_program = try arena.dupe(u8, path) } },
            .not_executable => |path| return .{ .broken = .{ .not_executable = try arena.dupe(u8, path) } },
            .not_a_program => |path| return .{ .broken = .{ .not_a_program = try arena.dupe(u8, path) } },
            .missing_interpreter => |path| return .{ .broken = .{ .missing_interpreter = try arena.dupe(u8, path) } },
            .other => |name| return .{ .broken = .{ .other = try arena.dupe(u8, name) } },
        },
        .code => |code| {
            if (code != 0) {
                const line = try arena.dupe(u8, firstLine(output.stderr));
                return .{ .broken = .{ .exit_code = .{ .code = code, .stderr_first_line = line } } };
            }
        },
    }

    if (output.stdout_over_limit or output.stdout.len > limits.max_stdout_bytes) {
        return .{ .broken = .too_large };
    }
    if (!std.unicode.utf8ValidateSlice(output.stdout)) {
        return .{ .broken = .not_utf8 };
    }
    const trimmed = std.mem.trim(u8, output.stdout, " \t\r\n");
    if (trimmed.len == 0) return .none;
    return parseAnswer(arena, tag, trimmed);
}

const Kind = enum { decision, reason, additional_context };

const Fields = struct {
    decision: Field = .unset,
    reason: Field = .unset,
    additional_context: Field = .unset,
    count: usize = 0,

    const Field = union(enum) {
        unset,
        text: []const u8,
    };

    fn fieldFor(self: *Fields, kind: Kind) *Field {
        return switch (kind) {
            .decision => &self.decision,
            .reason => &self.reason,
            .additional_context => &self.additional_context,
        };
    }

    fn textOf(field: Field) ?[]const u8 {
        return switch (field) {
            .unset => null,
            .text => |value| value,
        };
    }
};

fn parseAnswer(arena: Allocator, tag: types.Tag, text: []const u8) Allocator.Error!Answer {
    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    const first = (try nextToken(arena, &scanner)) orelse return broken(.not_one_object);
    if (first != .object_begin) return broken(.not_one_object);

    var fields = Fields{};
    while (true) {
        const token = (try nextToken(arena, &scanner)) orelse return broken(.not_one_object);
        switch (token) {
            .object_end => break,
            .string, .allocated_string => {
                const key = (try tokenString(arena, token)) orelse return broken(.not_one_object);
                const kind = keyKind(tag, key) orelse return broken(.{ .unknown_key = key });
                fields.count += 1;
                if (try readField(arena, &scanner, fields.fieldFor(kind), key)) |cause| return broken(cause);
            },
            else => return broken(.not_one_object),
        }
    }

    const after = (try nextToken(arena, &scanner)) orelse return broken(.not_one_object);
    if (after != .end_of_document) return broken(.not_one_object);
    if (fields.count == 0) return broken(.empty_answer);
    return decide(tag, Fields.textOf(fields.decision), Fields.textOf(fields.reason), Fields.textOf(fields.additional_context));
}

fn keyKind(tag: types.Tag, key: []const u8) ?Kind {
    const is_decision = std.mem.eql(u8, key, "decision");
    const is_reason = std.mem.eql(u8, key, "reason");
    const is_context = std.mem.eql(u8, key, "additional_context");
    return switch (tag) {
        .pre_tool_use, .stop => if (is_decision) .decision else if (is_reason) .reason else null,
        .user_prompt_submit => if (is_decision) .decision else if (is_reason) .reason else if (is_context) .additional_context else null,
        .post_tool_use, .session_start => if (is_context) .additional_context else null,
        .notification => null,
    };
}

fn readField(arena: Allocator, scanner: *std.json.Scanner, field: *Fields.Field, key: []const u8) Allocator.Error!?Cause {
    if (field.* != .unset) return .{ .duplicate_key = key };
    const token = (try nextToken(arena, scanner)) orelse return .not_one_object;
    const text = (try tokenString(arena, token)) orelse return .{ .not_text = key };
    field.* = .{ .text = text };
    return null;
}

fn decide(tag: types.Tag, decision: ?[]const u8, reason: ?[]const u8, context: ?[]const u8) Answer {
    if (decision) |value| {
        return switch (tag) {
            .pre_tool_use => if (std.mem.eql(u8, value, "allow"))
                .allow
            else if (std.mem.eql(u8, value, "deny"))
                withReason(reason, .deny)
            else
                broken(.{ .wrong_decision = value }),
            .user_prompt_submit => if (std.mem.eql(u8, value, "deny"))
                withReason(reason, .deny)
            else
                broken(.{ .wrong_decision = value }),
            .stop => if (std.mem.eql(u8, value, "continue"))
                withReason(reason, .@"continue")
            else
                broken(.{ .wrong_decision = value }),
            .post_tool_use, .session_start, .notification => broken(.{ .wrong_decision = value }),
        };
    }
    return switch (tag) {
        .pre_tool_use, .stop => broken(.missing_decision),
        .user_prompt_submit => if (context) |value|
            contextAnswer(value)
        else if (reason != null)
            broken(.missing_decision)
        else
            broken(.not_one_object),
        .post_tool_use, .session_start => if (context) |value| contextAnswer(value) else broken(.not_one_object),
        .notification => broken(.not_one_object),
    };
}

fn withReason(reason: ?[]const u8, kind: enum { deny, @"continue" }) Answer {
    const text = reason orelse return broken(.no_reason);
    if (text.len == 0) return broken(.no_reason);
    return switch (kind) {
        .deny => .{ .deny = text },
        .@"continue" => .{ .@"continue" = text },
    };
}

fn contextAnswer(text: []const u8) Answer {
    if (text.len == 0) return .none;
    return .{ .context = text };
}

fn nextToken(arena: Allocator, scanner: *std.json.Scanner) Allocator.Error!?std.json.Token {
    return scanner.nextAlloc(arena, .alloc_always) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn tokenString(arena: Allocator, token: std.json.Token) Allocator.Error!?[]const u8 {
    return switch (token) {
        .allocated_string => |text| text,
        .string => |text| try arena.dupe(u8, text),
        else => null,
    };
}

fn broken(cause: Cause) Answer {
    return .{ .broken = cause };
}

/// The first line of `text`, without the white space around it. Borrows `text`.
pub fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line = trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len];
    return std.mem.trimEnd(u8, line, " \t\r");
}

test "readAnswer reads each event's decisions and contexts" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok: Exit = .{ .code = 0 };

    try expectAnswer(.{ .deny = "no" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"no\"}" }));
    try expectAnswer(.allow, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"allow\"}" }));
    try expectAnswer(.none, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "" }));
    try expectAnswer(.none, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = " \n\t\r\n" }));

    try expectAnswer(.{ .deny = "stop" }, try readAnswer(arena, .user_prompt_submit, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"stop\"}" }));
    try expectAnswer(.{ .context = "ctx" }, try readAnswer(arena, .user_prompt_submit, ok, .{ .stdout = "{\"additional_context\":\"ctx\"}" }));
    try expectAnswer(.{ .context = "ctx" }, try readAnswer(arena, .post_tool_use, ok, .{ .stdout = "{\"additional_context\":\"ctx\"}" }));
    try expectAnswer(.{ .context = "ctx" }, try readAnswer(arena, .session_start, ok, .{ .stdout = "{\"additional_context\":\"ctx\"}" }));
    try expectAnswer(.{ .@"continue" = "more" }, try readAnswer(arena, .stop, ok, .{ .stdout = "{\"decision\":\"continue\",\"reason\":\"more\"}" }));
    try expectAnswer(.none, try readAnswer(arena, .notification, ok, .{ .stdout = "" }));
    try expectAnswer(.none, try readAnswer(arena, .post_tool_use, ok, .{ .stdout = "{\"additional_context\":\"\"}" }));
    try expectAnswer(.none, try readAnswer(arena, .user_prompt_submit, ok, .{ .stdout = "{\"additional_context\":\"\"}" }));
    try expectAnswer(.none, try readAnswer(arena, .session_start, ok, .{ .stdout = "{\"additional_context\":\"\"}" }));
}

test "readAnswer maps each broken cause to the table of behaviors.md" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectCause(.{ .exit_code = .{ .code = 1 } }, try readAnswer(arena, .pre_tool_use, .{ .code = 1 }, .{ .stdout = "{\"decision\":\"allow\"}" }));
    try expectCause(.{ .exit_code = .{ .code = 2, .stderr_first_line = "boom" } }, try readAnswer(arena, .pre_tool_use, .{ .code = 2 }, .{ .stdout = "", .stderr = "boom\nmore\n" }));
    try expectCause(.{ .signal = 9 }, try readAnswer(arena, .pre_tool_use, .{ .signal = 9 }, .{ .stdout = "" }));
    try expectCause(.{ .timeout = 1 }, try readAnswer(arena, .pre_tool_use, .{ .timeout = 1 }, .{ .stdout = "" }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "hello" }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{}{}" }));
    try expectCause(.empty_answer, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{}" }));
    try expectCause(.{ .unknown_key = "foo" }, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{\"foo\":true}" }));
    try expectCause(.{ .wrong_decision = "continue" }, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{\"decision\":\"continue\",\"reason\":\"go\"}" }));
    try expectCause(.no_reason, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{\"decision\":\"deny\"}" }));
    try expectCause(.no_reason, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"\"}" }));
    try expectCause(.not_utf8, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "\xff\xfe" }));
    try expectCause(.too_large, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "", .stdout_over_limit = true }));
    try expectCause(.{ .missing_program = "/missing" }, try readAnswer(arena, .pre_tool_use, .{ .not_started = .{ .missing_program = "/missing" } }, .{ .stdout = "" }));
    try expectCause(.{ .not_executable = "/guard.sh" }, try readAnswer(arena, .pre_tool_use, .{ .not_started = .{ .not_executable = "/guard.sh" } }, .{ .stdout = "" }));
    try expectCause(.{ .not_a_program = "/guard.sh" }, try readAnswer(arena, .pre_tool_use, .{ .not_started = .{ .not_a_program = "/guard.sh" } }, .{ .stdout = "" }));
    try expectCause(.{ .missing_interpreter = "/guard.sh" }, try readAnswer(arena, .pre_tool_use, .{ .not_started = .{ .missing_interpreter = "/guard.sh" } }, .{ .stdout = "" }));
    try expectCause(.{ .other = "TooManyChildren" }, try readAnswer(arena, .pre_tool_use, .{ .not_started = .{ .other = "TooManyChildren" } }, .{ .stdout = "" }));
}

test "readAnswer checks the exit, then the size, then UTF-8, then JSON" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A non-zero exit wins over a huge, non-UTF-8 stdout.
    try expectCause(.{ .exit_code = .{ .code = 3 } }, try readAnswer(arena, .pre_tool_use, .{ .code = 3 }, .{
        .stdout = "\xff",
        .stdout_over_limit = true,
    }));
    // The size wins over UTF-8 and JSON.
    try expectCause(.too_large, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{
        .stdout = "\xff",
        .stdout_over_limit = true,
    }));
    // UTF-8 wins over JSON.
    try expectCause(.not_utf8, try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = "{\"decision\":\"deny\"\xff}" }));
}

test "readAnswer refuses bad JSON shapes with a cause from the table" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok: Exit = .{ .code = 0 };

    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "[]" }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "\"allow\"" }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "null" }));
    try expectCause(.{ .not_text = "decision" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":1}" }));
    try expectCause(.{ .not_text = "decision" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":true}" }));
    try expectCause(.{ .duplicate_key = "decision" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"allow\",\"decision\":\"deny\",\"reason\":\"x\"}" }));
    try expectCause(.missing_decision, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"reason\":\"x\"}" }));
    try expectCause(.missing_decision, try readAnswer(arena, .stop, ok, .{ .stdout = "{\"reason\":\"x\"}" }));
    try expectCause(.missing_decision, try readAnswer(arena, .user_prompt_submit, ok, .{ .stdout = "{\"reason\":\"x\"}" }));
    try expectCause(.{ .not_text = "reason" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":1}" }));
    try expectCause(.{ .not_text = "additional_context" }, try readAnswer(arena, .post_tool_use, ok, .{ .stdout = "{\"additional_context\":[]}" }));
    try expectCause(.{ .unknown_key = "additional_context" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"additional_context\":\"x\"}" }));
    try expectCause(.{ .unknown_key = "decision" }, try readAnswer(arena, .notification, ok, .{ .stdout = "{\"decision\":\"deny\"}" }));
    try expectCause(.{ .wrong_decision = "deny" }, try readAnswer(arena, .stop, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"x\"}" }));
    try expectCause(.{ .wrong_decision = "allow" }, try readAnswer(arena, .user_prompt_submit, ok, .{ .stdout = "{\"decision\":\"allow\"}" }));
    try expectCause(.{ .unknown_key = "decision" }, try readAnswer(arena, .post_tool_use, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"x\"}" }));
    try expectCause(.{ .duplicate_key = "reason" }, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"deny\",\"reason\":\"a\",\"reason\":\"b\"}" }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"allow\",} " }));
    try expectCause(.not_one_object, try readAnswer(arena, .pre_tool_use, ok, .{ .stdout = "{\"decision\":\"allow\"} trailing" }));
}

test "L8: any bytes and any exit code give an answer or broken and never crash" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0008);
    const random = prng.random();
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };
    var bytes: [96]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 2000) : (iteration += 1) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const len = random.uintAtMost(usize, bytes.len);
        random.bytes(bytes[0..len]);
        const exit: Exit = switch (random.uintAtMost(u8, 8)) {
            0 => .{ .code = 0 },
            1 => .{ .code = random.int(u8) },
            2 => .{ .signal = random.int(u8) },
            3 => .{ .timeout = random.uintAtMost(u32, 1000) },
            4 => .stopped,
            5 => .{ .not_started = .{ .missing_program = "/missing" } },
            6 => .{ .not_started = .{ .not_executable = "/guard.sh" } },
            7 => .{ .not_started = .{ .not_a_program = "/guard.sh" } },
            else => if (random.boolean())
                .{ .not_started = .{ .missing_interpreter = "/guard.sh" } }
            else
                .{ .not_started = .{ .other = "TooManyChildren" } },
        };
        const tag = tags[random.uintAtMost(usize, tags.len - 1)];
        const result = try readAnswer(arena, tag, exit, .{
            .stdout = bytes[0..len],
            .stdout_over_limit = random.boolean(),
            .stderr = bytes[0..random.uintAtMost(usize, len)],
        });
        switch (result) {
            .none, .allow => {},
            .deny => |text| try std.testing.expect(text.len <= len),
            .context => |text| try std.testing.expect(text.len <= len),
            .@"continue" => |text| try std.testing.expect(text.len <= len),
            .broken => |cause| switch (cause) {
                .exit_code => |info| try std.testing.expect(info.stderr_first_line.len <= len),
                .signal, .timeout, .not_one_object, .empty_answer, .no_reason, .not_utf8, .too_large => {},
                .unknown_key => |key| try std.testing.expect(key.len <= len),
                .wrong_decision => |value| try std.testing.expect(value.len <= len),
                .not_text => |key| try std.testing.expect(key.len <= len),
                .duplicate_key => |key| try std.testing.expect(key.len <= len),
                .missing_decision => {},
                .missing_program, .not_executable, .not_a_program, .missing_interpreter, .other => {},
            },
        }
    }
}

test "L9: every exit code except 0 is broken, whatever the output says" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0009);
    const random = prng.random();
    const outputs = [_][]const u8{
        "",
        "{\"decision\":\"deny\",\"reason\":\"no\"}",
        "{\"decision\":\"allow\"}",
        "{\"additional_context\":\"ctx\"}",
        "{\"decision\":\"continue\",\"reason\":\"go\"}",
        "hello",
        "\xff\xfe",
    };
    var code: usize = 1;
    while (code < 256) : (code += 1) {
        const output = outputs[random.uintAtMost(usize, outputs.len - 1)];
        const result = try readAnswer(arena_state.allocator(), .pre_tool_use, .{ .code = @intCast(code) }, .{ .stdout = output });
        switch (result) {
            .broken => |cause| switch (cause) {
                .exit_code => |info| try std.testing.expectEqual(@as(u8, @intCast(code)), info.code),
                else => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "L10: exit code 0 with only spaces and line breaks gives none" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0010);
    const random = prng.random();
    const blanks = " \t\r\n";
    var buffer: [64]u8 = undefined;
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };
    var iteration: usize = 0;
    while (iteration < 500) : (iteration += 1) {
        const len = random.uintAtMost(usize, buffer.len);
        for (buffer[0..len]) |*byte| byte.* = blanks[random.uintAtMost(usize, blanks.len - 1)];
        const tag = tags[random.uintAtMost(usize, tags.len - 1)];
        const result = try readAnswer(arena_state.allocator(), tag, .{ .code = 0 }, .{ .stdout = buffer[0..len] });
        try expectAnswer(.none, result);
    }
}

test "L11: spaces around the JSON, and the order of its keys, do not change the answer" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0011);
    const random = prng.random();

    const bodies = [_]struct { tag: types.Tag, fields: []const [2][]const u8 }{
        .{ .tag = .pre_tool_use, .fields = &.{ .{ "decision", "\"deny\"" }, .{ "reason", "\"no\"" } } },
        .{ .tag = .pre_tool_use, .fields = &.{.{ "decision", "\"allow\"" }} },
        .{ .tag = .user_prompt_submit, .fields = &.{ .{ "decision", "\"deny\"" }, .{ "reason", "\"stop\"" } } },
        .{ .tag = .user_prompt_submit, .fields = &.{.{ "additional_context", "\"ctx\"" }} },
        .{ .tag = .post_tool_use, .fields = &.{.{ "additional_context", "\"ctx\"" }} },
        .{ .tag = .stop, .fields = &.{ .{ "decision", "\"continue\"" }, .{ "reason", "\"more\"" } } },
        .{ .tag = .session_start, .fields = &.{.{ "additional_context", "\"ctx\"" }} },
    };

    for (bodies) |body| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const canonical = try readAnswer(arena, body.tag, .{ .code = 0 }, .{ .stdout = try buildJson(&arena_state, body.fields) });
        var iteration: usize = 0;
        while (iteration < 200) : (iteration += 1) {
            const order = try arena.alloc(usize, body.fields.len);
            for (order, 0..) |*slot, index| slot.* = index;
            // Shuffle the order of the keys.
            var i = order.len;
            while (i > 1) {
                i -= 1;
                const j = random.uintAtMost(usize, i);
                const temp = order[i];
                order[i] = order[j];
                order[j] = temp;
            }
            const shuffled = try arena.alloc([2][]const u8, body.fields.len);
            for (order, 0..) |source, target| shuffled[target] = body.fields[source];

            var text: std.ArrayList(u8) = .empty;
            try appendSpaces(&text, arena, random);
            try text.append(arena, '{');
            for (shuffled, 0..) |field, index| {
                if (index > 0) try text.append(arena, ',');
                try appendSpaces(&text, arena, random);
                try text.append(arena, '"');
                try text.appendSlice(arena, field[0]);
                try text.appendSlice(arena, "\":");
                try appendSpaces(&text, arena, random);
                try text.appendSlice(arena, field[1]);
            }
            try appendSpaces(&text, arena, random);
            try text.append(arena, '}');
            try appendSpaces(&text, arena, random);

            const result = try readAnswer(arena, body.tag, .{ .code = 0 }, .{ .stdout = text.items });
            try expectAnswer(canonical, result);
        }
    }
}

fn buildJson(arena_state: *std.heap.ArenaAllocator, fields: []const [2][]const u8) ![]const u8 {
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.append(arena, '{');
    for (fields, 0..) |field, index| {
        if (index > 0) try text.append(arena, ',');
        try text.append(arena, '"');
        try text.appendSlice(arena, field[0]);
        try text.appendSlice(arena, "\":");
        try text.appendSlice(arena, field[1]);
    }
    try text.append(arena, '}');
    return text.items;
}

fn appendSpaces(text: *std.ArrayList(u8), arena: Allocator, random: std.Random) !void {
    const spaces = " \t\r\n";
    const count = random.uintAtMost(usize, 3);
    var index: usize = 0;
    while (index < count) : (index += 1) try text.append(arena, spaces[random.uintAtMost(usize, spaces.len - 1)]);
}

fn expectAnswer(expected: Answer, actual: Answer) !void {
    const same = switch (expected) {
        .none => actual == .none,
        .allow => actual == .allow,
        .deny => |text| switch (actual) {
            .deny => |other| std.mem.eql(u8, text, other),
            else => false,
        },
        .context => |text| switch (actual) {
            .context => |other| std.mem.eql(u8, text, other),
            else => false,
        },
        .@"continue" => |text| switch (actual) {
            .@"continue" => |other| std.mem.eql(u8, text, other),
            else => false,
        },
        .broken => |cause| switch (actual) {
            .broken => |other| causeEql(cause, other),
            else => false,
        },
    };
    if (!same) return error.TestUnexpectedResult;
}

fn expectCause(expected: Cause, actual: Answer) !void {
    try expectAnswer(.{ .broken = expected }, actual);
}

fn causeEql(a: Cause, b: Cause) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .exit_code => |info| info.code == b.exit_code.code and
            std.mem.eql(u8, info.stderr_first_line, b.exit_code.stderr_first_line),
        .signal => |value| value == b.signal,
        .timeout => |value| value == b.timeout,
        .not_one_object, .empty_answer, .no_reason, .not_utf8, .too_large => true,
        .unknown_key => |key| std.mem.eql(u8, key, b.unknown_key),
        .missing_decision => true,
        .not_text => |key| std.mem.eql(u8, key, b.not_text),
        .duplicate_key => |key| std.mem.eql(u8, key, b.duplicate_key),
        .wrong_decision => |value| std.mem.eql(u8, value, b.wrong_decision),
        .missing_program => |path| std.mem.eql(u8, path, b.missing_program),
        .not_executable => |path| std.mem.eql(u8, path, b.not_executable),
        .not_a_program => |path| std.mem.eql(u8, path, b.not_a_program),
        .missing_interpreter => |path| std.mem.eql(u8, path, b.missing_interpreter),
        .other => |name| std.mem.eql(u8, name, b.other),
    };
}

test "answers nested 300, 10000, and 500000 levels are broken without a crash" {
    for ([_]usize{ 300, 10_000, 500_000 }) |depth| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = try arena.alloc(u8, depth * 2);
        @memset(bytes[0..depth], '[');
        @memset(bytes[depth..], ']');
        const answer = try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = bytes });
        try std.testing.expect(answer == .broken);
        const object = try std.mem.concat(arena, u8, &.{ "{\"decision\":\"deny\",\"reason\":", bytes, "}" });
        const answer_with_nested = try readAnswer(arena, .pre_tool_use, .{ .code = 0 }, .{ .stdout = object });
        try std.testing.expect(answer_with_nested == .broken);
    }
}
