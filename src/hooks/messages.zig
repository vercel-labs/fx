//! Every message text that fx shows for a hook cause or a hook-file problem.
//! No other file has such a text, so none exists twice.

const std = @import("std");
const answer = @import("answer.zig");
const file = @import("file.zig");
const limits = @import("limits.zig");
const words = @import("words.zig");

const Writer = std.Io.Writer;

/// The last line of a message that stops fx for a bad hook file.
pub const fix_hint = "Fix the file, or turn hooks off: fx config unset experimental.hooks";

/// Writes the cause text of a broken hook, with no final period.
pub fn writeCause(writer: *Writer, cause: answer.Cause) Writer.Error!void {
    switch (cause) {
        .exit_code => |exit| {
            try words.say(writer, "it exited with code {d}", .{exit.code});
            if (answer.firstLine(exit.stderr_first_line).len > 0) {
                try writer.writeAll(": ");
                try writeStderrLine(writer, exit.stderr_first_line);
            }
        },
        .signal => |signal| try words.say(writer, "signal {d} stopped it", .{signal}),
        .timeout => |seconds| {
            try words.say(writer, "it did not finish in {d} second", .{seconds});
            if (seconds != 1) try writer.writeByte('s');
        },
        .not_one_object => try writer.writeAll("its answer is not one JSON object"),
        .empty_answer => try writer.writeAll("its answer is empty"),
        .unknown_key => |key| try words.say(writer, "its answer has an unknown key \"{s}\"", .{key}),
        .missing_decision => try writer.writeAll("its answer has no \"decision\""),
        .not_text => |key| try words.say(writer, "its answer has a \"{s}\" that is not text", .{key}),
        .duplicate_key => |key| try words.say(writer, "its answer has \"{s}\" twice", .{key}),
        .wrong_decision => |decision| try words.say(writer, "its answer cannot be \"{s}\" here", .{decision}),
        .no_reason => try writer.writeAll("its answer has no reason"),
        .not_utf8 => try writer.writeAll("its answer is not UTF-8 text"),
        .too_large => try writer.writeAll("it printed more than 1 MiB"),
        .missing_program => |path| try words.say(writer, "fx cannot find {s}", .{path}),
        .not_executable => |path| try words.say(writer, "{s} is not executable", .{path}),
        .not_a_program => |path| try words.say(writer, "fx cannot start {s}: it needs a first line such as #!/bin/sh", .{path}),
        .missing_interpreter => |path| try words.say(writer, "fx cannot start {s}: the program in its first line does not exist", .{path}),
        .other => |name| try words.say(writer, "fx could not run it ({s})", .{name}),
    }
}

/// C10: a project hook whose id the own file uses too.
pub fn writeSharedId(writer: *Writer, file_name: []const u8, id: []const u8, other_file: []const u8) Writer.Error!void {
    try words.say(writer, "{s}: the id \"{s}\" is also in {s}. These are two hooks. Give one another id to manage them separately.", .{ file_name, id, other_file });
}

/// D09: the trust file cannot be read, with the reason words.
pub fn writeTrustRefused(writer: *Writer, file_name: []const u8, reason: []const u8) Writer.Error!void {
    try words.say(writer, "fx cannot read {s}: {s}", .{ file_name, reason });
}

/// D15: hooks the person wrote into their own file by hand wait for trust.
pub fn writeNewOwnHooks(writer: *Writer, file_name: []const u8, ids: []const []const u8, hint: []const u8) Writer.Error!void {
    try words.say(writer, "{s} has {d} new hook", .{ file_name, ids.len });
    if (ids.len != 1) try writer.writeByte('s');
    try writer.writeAll(" (");
    for (ids, 0..) |id, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(id);
    }
    try writer.writeAll(if (ids.len == 1)
        "). It doesn't run until you trust it. "
    else
        "). They don't run until you trust them. ");
    try writer.writeAll(hint);
}

/// D01: a folder's project hooks wait for the folder's trust.
pub fn writeNewProjectHooks(writer: *Writer, count: usize, file_name: []const u8, suffix: []const u8) Writer.Error!void {
    try words.say(writer, "This folder has {d} hook", .{count});
    if (count != 1) try writer.writeByte('s');
    try words.say(writer, " ({s}). ", .{file_name});
    try writer.writeAll(if (count == 1)
        "It doesn't run until you trust this folder"
    else
        "They don't run until you trust this folder");
    try writer.writeAll(suffix);
}

/// D07: an approved hook that is gone from its file.
pub fn writeGoneHook(writer: *Writer, id: []const u8, file_name: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} is no longer in {s}.", .{ id, file_name });
}
pub fn writeHookBlocked(writer: *Writer, id: []const u8, tool: []const u8, cause: answer.Cause) Writer.Error!void {
    try words.say(writer, "Hook {s} broke, so fx blocked {s}: ", .{ id, tool });
    try writeCause(writer, cause);
    try words.say(writer, ".\nTo continue without it, run: fx hook disable {s}", .{id});
}

/// The message that blocks a prompt because a hook broke.
pub fn writePromptBlocked(writer: *Writer, id: []const u8, cause: answer.Cause) Writer.Error!void {
    try words.say(writer, "Hook {s} broke, so fx blocked your prompt: ", .{id});
    try writeCause(writer, cause);
    try words.say(writer, ".\nTo continue without it, run: fx hook disable {s}", .{id});
}

/// The message for a broken hook that fx continued without.
pub fn writeContinuedWithout(writer: *Writer, id: []const u8, cause: answer.Cause) Writer.Error!void {
    try words.say(writer, "Hook {s} could not run and fx continued without it: ", .{id});
    try writeCause(writer, cause);
}

/// The message that shows a tool blocked by a hook's deny.
pub fn writeDenyTool(writer: *Writer, id: []const u8, tool: []const u8, reason: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} blocked {s}: {s}", .{ id, tool, reason });
}

/// The message that shows a prompt blocked by a hook's deny.
pub fn writeDenyPrompt(writer: *Writer, id: []const u8, reason: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} blocked your prompt: {s}", .{ id, reason });
}

/// The message that blocks a tool because a hook changed since it was trusted.
/// `hint` is `/trust` in the terminal and `fx hook trust` elsewhere.
pub fn writeChangedTool(writer: *Writer, id: []const u8, tool: []const u8, hint: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} changed since you trusted it, so fx blocked {s}.\nRun {s} to review it.", .{ id, tool, hint });
}

/// The message that blocks a prompt because a hook changed since it was trusted.
pub fn writeChangedPrompt(writer: *Writer, id: []const u8, hint: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} changed since you trusted it, so fx blocked your prompt.\nRun {s} to review it.", .{ id, hint });
}

/// The message for a changed hook on an event that cannot be blocked.
pub fn writeChanged(writer: *Writer, id: []const u8, hint: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s} changed since you trusted it. Run {s} to review it.", .{ id, hint });
}

/// The message that says a hook's text was cut to the limit.
pub fn writeCutNotice(writer: *Writer, id: []const u8) Writer.Error!void {
    try words.say(writer, "Hook {s}: its text was cut to ", .{id});
    try writeGrouped(writer, limits.max_text_chars);
    try writer.writeAll(" characters.");
}

/// Writes the message for one problem in a hook file.
pub fn writeProblem(writer: *Writer, file_name: []const u8, problem: file.Problem) Writer.Error!void {
    switch (problem.wrong) {
        .unknown_event => {
            try words.say(writer, "{s}: fx has no event \"{s}\". This hook does not run.", .{ file_name, eventOf(problem.place) });
        },
        .event_not_list => {
            try words.say(writer, "{s}: {s} must be a list. This hook does not run.", .{ file_name, eventOf(problem.place) });
        },
        else => {
            try words.say(writer, "{s}: ", .{file_name});
            try writePlace(writer, problem.place);
            try writer.writeByte(' ');
            try writeWrong(writer, problem.wrong);
            try writer.writeAll(if (problem.hook_runs) ". This hook runs for its other tools only." else ". This hook does not run.");
        },
    }
}

fn eventOf(place: file.Problem.Place) []const u8 {
    return switch (place) {
        .event => |event| event,
        .hook => |hook| hook.event,
    };
}

/// Writes the message for a file that is refused as a whole.
pub fn writeRefusal(writer: *Writer, file_name: []const u8, refused: file.Refusal) Writer.Error!void {
    switch (refused) {
        .invalid_json => |invalid| try words.say(writer, "fx cannot read {s}: line {d} is not valid JSON.", .{ file_name, invalid.line }),
        .duplicate_key => |duplicate| try words.say(writer, "fx cannot read {s}: line {d} has \"{s}\" twice.", .{ file_name, duplicate.line, duplicate.key }),
        .too_many_hooks => |count| try words.say(writer, "fx cannot read {s}: it has {d} hooks, and the limit is {d}.", .{ file_name, count, limits.max_hooks_per_file }),
        .not_an_object => try words.say(writer, "fx cannot read {s}: the file must hold a JSON object.", .{file_name}),
        .no_hooks => try words.say(writer, "fx cannot read {s}: it has no \"hooks\".", .{file_name}),
        .hooks_not_object => try words.say(writer, "fx cannot read {s}: its \"hooks\" is not an object.", .{file_name}),
        .unknown_key => |key| try words.say(writer, "fx cannot read {s}: it has an unknown key \"{s}\".", .{ file_name, key }),
        .is_folder => try words.say(writer, "fx cannot read {s}: it is a folder.", .{file_name}),
        .too_large => try words.say(writer, "fx cannot read {s}: it is larger than 1 MiB.", .{file_name}),
        .no_permission => try words.say(writer, "fx cannot read {s}: fx has no permission to read it.", .{file_name}),
    }
}

/// Writes the message for a file in the old format, with one line for each
/// removed event. It shows no command, because a command can hold a secret
/// and this message appears without a request for it.
pub fn writeOldFormat(
    writer: *Writer,
    file_name: []const u8,
    removed_events: []const []const u8,
) Writer.Error!void {
    try words.say(writer, "fx cannot read {s}: it has the old hook format, which fx does not support any more.", .{file_name});
    try writer.writeAll("\nTo see the same hooks in the new format, run: fx hook list");
    for (removed_events) |event| {
        try words.say(writer, "\nfx has no event \"{s}\", so its hook is not in the new file.", .{event});
    }
}

fn writePlace(writer: *Writer, place: file.Problem.Place) Writer.Error!void {
    switch (place) {
        .event => |event| try words.say(writer, "event \"{s}\"", .{event}),
        .hook => |hook| {
            if (hook.id) |id| {
                try words.say(writer, "hook \"{s}\"", .{id});
            } else {
                try words.say(writer, "hook {d} of {s}", .{ hook.index, hook.event });
            }
        },
    }
}

fn writeWrong(writer: *Writer, wrong: file.Problem.Wrong) Writer.Error!void {
    switch (wrong) {
        .unknown_event => try writer.writeAll("has an unknown event"),
        .unknown_key => |key| try words.say(writer, "has an unknown key \"{s}\"", .{key}),
        .no_id => try writer.writeAll("has no \"id\""),
        .no_command => try writer.writeAll("has no \"command\""),
        .bad_id => |id| try words.say(writer, "has the id \"{s}\", but an id has only letters, digits, \".\", \"_\", and \"-\"", .{id}),
        .nul_byte => |key| try words.say(writer, "has a NUL byte in \"{s}\"", .{key}),
        .bad_timeout => |value| try words.say(writer, "has a \"timeout\" of {s}, but it must be from {d} to {d}", .{ value, limits.min_timeout_seconds, limits.max_timeout_seconds }),
        .invalid_value => |key| try words.say(writer, "has invalid \"{s}\"", .{key}),
        .duplicate_id => |id| try words.say(writer, "has the same id \"{s}\" twice", .{id}),
        .event_not_list => try writer.writeAll("must be a list"),
        .bad_tool_pattern => |pattern| try words.say(writer, "has the tool \"{s}\", but a tool is one name, with a \"*\" only at its end", .{pattern}),
        .tool_name => |names| try words.say(writer, "has the tool \"{s}\", but fx calls it \"{s}\"", .{ names.tool, names.right }),
        .old_matcher_not_supported => |matcher| try words.say(
            writer,
            "has a matcher \"{s}\" that fx cannot convert, so it is not in the new file",
            .{matcher},
        ),
    }
}

fn writeStderrLine(writer: *Writer, text: []const u8) Writer.Error!void {
    const line = answer.firstLine(text);
    var count: usize = 0;
    var index: usize = 0;
    while (index < line.len and count < limits.max_stderr_chars_in_message) : (count += 1) {
        const length = std.unicode.utf8ByteSequenceLength(line[index]) catch 1;
        const step = if (index + length > line.len) 1 else length;
        index += step;
    }
    try writer.writeAll(line[0..index]);
    if (index < line.len) try writer.writeAll("...");
}

fn writeGrouped(writer: *Writer, value: usize) Writer.Error!void {
    var buffer: [words.max_digits]u8 = undefined;
    const text = words.decimal(&buffer, value);
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

test "the loader messages have the exact texts of behaviors.md" {
    const alloc = std.testing.allocator;
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeSharedId(&out.writer, ".fx/hooks.json", "guard", "~/.fx/hooks.json");
    try out.writer.writeByte('\n');
    try writeTrustRefused(&out.writer, "~/.fx/hooks-trust.json", "it is not valid JSON.");
    try out.writer.writeByte('\n');
    try writeNewOwnHooks(&out.writer, "~/.fx/hooks.json", &.{"no-rm"}, "Run fx hook trust.");
    try out.writer.writeByte('\n');
    try writeNewProjectHooks(&out.writer, 1, ".fx/hooks.json", ". Run /trust.");
    try out.writer.writeByte('\n');
    try writeGoneHook(&out.writer, "no-rm", "~/.fx/hooks.json");
    try std.testing.expectEqualStrings(
        ".fx/hooks.json: the id \"guard\" is also in ~/.fx/hooks.json. These are two hooks. Give one another id to manage them separately.\n" ++
            "fx cannot read ~/.fx/hooks-trust.json: it is not valid JSON.\n" ++
            "~/.fx/hooks.json has 1 new hook (no-rm). It doesn't run until you trust it. Run fx hook trust.\n" ++
            "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder. Run /trust.\n" ++
            "Hook no-rm is no longer in ~/.fx/hooks.json.",
        out.written(),
    );
}
