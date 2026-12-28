//! Every message text that fx shows for a hook cause or a hook-file problem.
//! No other file has such a text, so none exists twice.

const std = @import("std");
const answer = @import("answer.zig");
const file = @import("file.zig");
const limits = @import("limits.zig");

const Writer = std.Io.Writer;

/// The last line of a message that stops fx for a bad hook file.
pub const fix_hint = "Fix the file, or turn hooks off: fx config unset experimental.hooks";

/// Writes the cause text of a broken hook, with no final period.
pub fn writeCause(writer: *Writer, cause: answer.Cause) Writer.Error!void {
    switch (cause) {
        .exit_code => |exit| {
            try writer.print("it exited with code {d}", .{exit.code});
            if (answer.firstLine(exit.stderr_first_line).len > 0) {
                try writer.writeAll(": ");
                try writeStderrLine(writer, exit.stderr_first_line);
            }
        },
        .signal => |signal| try writer.print("signal {d} stopped it", .{signal}),
        .timeout => |seconds| {
            try writer.print("it did not finish in {d} second", .{seconds});
            if (seconds != 1) try writer.writeByte('s');
        },
        .not_one_object => try writer.writeAll("its answer is not one JSON object"),
        .empty_answer => try writer.writeAll("its answer is empty"),
        .unknown_key => |key| try writer.print("its answer has an unknown key \"{s}\"", .{key}),
        .missing_decision => try writer.writeAll("its answer has no \"decision\""),
        .not_text => |key| try writer.print("its answer has a \"{s}\" that is not text", .{key}),
        .duplicate_key => |key| try writer.print("its answer has \"{s}\" twice", .{key}),
        .wrong_decision => |decision| try writer.print("its answer cannot be \"{s}\" here", .{decision}),
        .no_reason => try writer.writeAll("its answer has no reason"),
        .not_utf8 => try writer.writeAll("its answer is not UTF-8 text"),
        .too_large => try writer.writeAll("it printed more than 1 MiB"),
        .missing_program => |path| try writer.print("fx cannot find {s}", .{path}),
        .not_executable => |path| try writer.print("{s} is not executable", .{path}),
        .not_a_program => |path| try writer.print("fx cannot start {s}: it needs a first line such as #!/bin/sh", .{path}),
        .missing_interpreter => |path| try writer.print("fx cannot start {s}: the program in its first line does not exist", .{path}),
        .other => |name| try writer.print("fx could not run it ({s})", .{name}),
    }
}

/// The message that blocks a tool because a hook broke.
pub fn writeHookBlocked(writer: *Writer, id: []const u8, tool: []const u8, cause: answer.Cause) Writer.Error!void {
    try writer.print("Hook {s} broke, so fx blocked {s}: ", .{ id, tool });
    try writeCause(writer, cause);
    try writer.print(".\nTo continue without it, run: fx hook disable {s}", .{id});
}

/// The message that blocks a prompt because a hook broke.
pub fn writePromptBlocked(writer: *Writer, id: []const u8, cause: answer.Cause) Writer.Error!void {
    try writer.print("Hook {s} broke, so fx blocked your prompt: ", .{id});
    try writeCause(writer, cause);
    try writer.print(".\nTo continue without it, run: fx hook disable {s}", .{id});
}

/// The message for a broken hook that fx continued without.
pub fn writeContinuedWithout(writer: *Writer, id: []const u8, cause: answer.Cause) Writer.Error!void {
    try writer.print("Hook {s} could not run and fx continued without it: ", .{id});
    try writeCause(writer, cause);
}

/// The message that shows a tool blocked by a hook's deny.
pub fn writeDenyTool(writer: *Writer, id: []const u8, tool: []const u8, reason: []const u8) Writer.Error!void {
    try writer.print("Hook {s} blocked {s}: {s}", .{ id, tool, reason });
}

/// The message that shows a prompt blocked by a hook's deny.
pub fn writeDenyPrompt(writer: *Writer, id: []const u8, reason: []const u8) Writer.Error!void {
    try writer.print("Hook {s} blocked your prompt: {s}", .{ id, reason });
}

/// The message that blocks a tool because a hook changed since it was trusted.
/// `hint` is `/trust` in the terminal and `fx hook trust` elsewhere.
pub fn writeChangedTool(writer: *Writer, id: []const u8, tool: []const u8, hint: []const u8) Writer.Error!void {
    try writer.print("Hook {s} changed since you trusted it, so fx blocked {s}.\nRun {s} to review it.", .{ id, tool, hint });
}

/// The message that blocks a prompt because a hook changed since it was trusted.
pub fn writeChangedPrompt(writer: *Writer, id: []const u8, hint: []const u8) Writer.Error!void {
    try writer.print("Hook {s} changed since you trusted it, so fx blocked your prompt.\nRun {s} to review it.", .{ id, hint });
}

/// The message for a changed hook on an event that cannot be blocked.
pub fn writeChanged(writer: *Writer, id: []const u8, hint: []const u8) Writer.Error!void {
    try writer.print("Hook {s} changed since you trusted it. Run {s} to review it.", .{ id, hint });
}

/// The message that says a hook's text was cut to the limit.
pub fn writeCutNotice(writer: *Writer, id: []const u8) Writer.Error!void {
    try writer.print("Hook {s}: its text was cut to ", .{id});
    try writeGrouped(writer, limits.max_text_chars);
    try writer.writeAll(" characters.");
}

/// Writes the message for one problem in a hook file.
pub fn writeProblem(writer: *Writer, file_name: []const u8, problem: file.Problem) Writer.Error!void {
    switch (problem.wrong) {
        .unknown_event => {
            try writer.print("{s}: fx has no event \"{s}\". This hook does not run.", .{ file_name, eventOf(problem.place) });
        },
        .event_not_list => {
            try writer.print("{s}: {s} must be a list. This hook does not run.", .{ file_name, eventOf(problem.place) });
        },
        else => {
            try writer.print("{s}: ", .{file_name});
            try writePlace(writer, problem.place);
            try writer.writeByte(' ');
            try writeWrong(writer, problem.wrong);
            try writer.writeAll(". This hook does not run.");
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
        .invalid_json => |invalid| try writer.print("fx cannot read {s}: line {d} is not valid JSON.", .{ file_name, invalid.line }),
        .duplicate_key => |duplicate| try writer.print("fx cannot read {s}: line {d} has \"{s}\" twice.", .{ file_name, duplicate.line, duplicate.key }),
        .too_many_hooks => |count| try writer.print("fx cannot read {s}: it has {d} hooks, and the limit is {d}.", .{ file_name, count, limits.max_hooks_per_file }),
        .not_an_object => try writer.print("fx cannot read {s}: the file must hold a JSON object.", .{file_name}),
        .no_hooks => try writer.print("fx cannot read {s}: it has no \"hooks\".", .{file_name}),
        .hooks_not_object => try writer.print("fx cannot read {s}: its \"hooks\" is not an object.", .{file_name}),
        .unknown_key => |key| try writer.print("fx cannot read {s}: it has an unknown key \"{s}\".", .{ file_name, key }),
        .is_folder => try writer.print("fx cannot read {s}: it is a folder.", .{file_name}),
        .too_large => try writer.print("fx cannot read {s}: it is larger than 1 MiB.", .{file_name}),
        .no_permission => try writer.print("fx cannot read {s}: fx has no permission to read it.", .{file_name}),
    }
}

/// Writes the message for a file in the old format, including the new file
/// text and one line for each removed event.
pub fn writeOldFormat(
    writer: *Writer,
    file_name: []const u8,
    new_text: []const u8,
    removed_events: []const []const u8,
) Writer.Error!void {
    try writer.print("fx cannot read {s}: it has the old hook format, which fx does not support any more.", .{file_name});
    try writer.writeAll("\nThe same hooks in the new format:\n");
    try writer.writeAll(new_text);
    for (removed_events) |event| {
        try writer.print("\nfx has no event \"{s}\", so its hook is not in the new file.", .{event});
    }
}

fn writePlace(writer: *Writer, place: file.Problem.Place) Writer.Error!void {
    switch (place) {
        .event => |event| try writer.print("event \"{s}\"", .{event}),
        .hook => |hook| {
            if (hook.id) |id| {
                try writer.print("hook \"{s}\"", .{id});
            } else {
                try writer.print("hook {d} of {s}", .{ hook.index, hook.event });
            }
        },
    }
}

fn writeWrong(writer: *Writer, wrong: file.Problem.Wrong) Writer.Error!void {
    switch (wrong) {
        .unknown_event => try writer.writeAll("has an unknown event"),
        .unknown_key => |key| try writer.print("has an unknown key \"{s}\"", .{key}),
        .no_id => try writer.writeAll("has no \"id\""),
        .no_command => try writer.writeAll("has no \"command\""),
        .bad_id => |id| try writer.print("has the id \"{s}\", but an id has only letters, digits, \".\", \"_\", and \"-\"", .{id}),
        .nul_byte => |key| try writer.print("has a NUL byte in \"{s}\"", .{key}),
        .bad_timeout => |value| try writer.print("has a \"timeout\" of {s}, but it must be from {d} to {d}", .{ value, limits.min_timeout_seconds, limits.max_timeout_seconds }),
        .invalid_value => |key| try writer.print("has invalid \"{s}\"", .{key}),
        .duplicate_id => |id| try writer.print("has the same id \"{s}\" twice", .{id}),
        .event_not_list => try writer.writeAll("must be a list"),
        .tool_name => |names| try writer.print("has the tool \"{s}\", but fx calls it \"{s}\"", .{ names.tool, names.right }),
        .old_matcher_not_supported => |matcher| try writer.print(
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
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}
