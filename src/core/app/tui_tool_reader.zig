//! The TUI's main agent's tool cards, drawn from its own turn's protocol
//! messages (S14c-2): each `tool_call` and `tool_call_update` the turn sends
//! becomes the lifecycle event, command output or output end the TUI's
//! drawing takes, with its row worded by core's own functions
//! (`agent_tool_presentation` `provisionalRow`, `startRow`, `streamedEndRow`,
//! `outcomeRow`, `subagentPreviewRow`) from the card's facts.
//!
//! What it reads that no message carries is the in-memory note the TUI sets
//! around each hook (`Note`): which drawing event the message stands for, the
//! TUI's own id for the call, and the facts only the leader TUI's own screen
//! shows, with their secrets (`local_target` and the others), which no
//! encoder writes (`tests/tla/acp/AcpTuiClient.tla` LocalStaysLocal).
const std = @import("std");
const types = @import("../../libfx/lib.zig").types;
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const agent_tool_presentation = @import("../../libfx/lib.zig").agent_tool_presentation;

const Allocator = std.mem.Allocator;

/// What the TUI knows about the message it is about to send: the drawing
/// event it stands for, the TUI's own id for the call, and the facts only
/// the leader's own screen shows. Lent for the one hook.
pub const Note = struct {
    kind: Kind,
    id: types.ToolLifecycleId,
    local_target: ?[]const u8 = null,
    local_arguments_json: ?[]const u8 = null,
    local_label_value: ?[]const u8 = null,
    local_display_target: ?[]const u8 = null,
    /// The target of the saved call a `read_tool_result` call reopened, as
    /// the call has it, which the message masks.
    opened_target: ?[]const u8 = null,

    pub const Kind = enum { provisional, started, terminal, preview, output, output_complete, mcp_progress, web_progress };
};

/// Where the reader draws, and what words its rows.
pub const Draw = struct {
    ctx: *anyopaque,
    lifecycle: *const fn (ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void,
    command_output: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, stream: command_output_content.Stream, bytes: []const u8) anyerror!void,
    command_output_complete: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId) anyerror!void,
    words: agent_tool_presentation.RowWords,
    registry: tool_dispatch.Registry,
};

pub const Reader = struct {
    /// How many messages that stood for a drawing event the reader could not read.
    dropped: usize = 0,

    pub fn deinit(self: *Reader, alloc: Allocator) void {
        _ = self;
        _ = alloc;
    }

    /// One message of the turn, as `method` and its JSON `params`, with the
    /// note of the hook that sends it, or null when no hook set one.
    pub fn message(self: *Reader, alloc: Allocator, draw: Draw, note: ?Note, method: []const u8, params: []const u8) void {
        _ = self;
        _ = alloc;
        _ = draw;
        _ = note;
        _ = method;
        _ = params;
    }

    /// The turn ended: every card's state goes.
    pub fn turnEnds(self: *Reader, alloc: Allocator) void {
        _ = self;
        _ = alloc;
    }

    /// How many calls the reader keeps state for.
    pub fn openCards(self: *const Reader) usize {
        _ = self;
        return 0;
    }
};

// Tests. Each message is the bytes the TUI's turn sends for one hook, and
// each event is written as one line, so a test reads what the TUI draws.

const test_builtin_tools = if (@import("builtin").is_test) @import("../../builtins/tools.zig") else struct {};
const test_tools = if (@import("builtin").is_test) [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.shell,
    test_builtin_tools.toolbox,
} else [_]tool_dispatch.Tool{};

const Recorder = struct {
    arena: Allocator,
    lines: std.ArrayList([]const u8) = .empty,

    fn draw(self: *Recorder) Draw {
        return .{
            .ctx = self,
            .lifecycle = lifecycle,
            .command_output = commandOutput,
            .command_output_complete = outputComplete,
            .words = .{ .ctx = self, .describe_active = describeActive, .describe_completed = describeCompleted, .describe_denied = describeDenied },
            .registry = .{ .tools = test_tools[0..] },
        };
    }

    fn of(ctx: *anyopaque) *Recorder {
        return @ptrCast(@alignCast(ctx));
    }

    fn add(self: *Recorder, comptime format: []const u8, args: anytype) !void {
        try self.lines.append(self.arena, try self.arena.print(format, args));
    }

    fn lifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
        const self = of(ctx);
        switch (event) {
            .provisional => |value| try self.add("provisional {d}/{s} {s} {s} group={?d} target={?s} local_target={?s} args={?s} local_args={?s}", .{ value.id.turn_id, value.id.call_id, value.tool_name orelse "", @tagName(value.activity_kind), if (value.presentation_group_id) |group| group.anchor_step_id else null, value.target, value.local_target, value.arguments_json, value.local_arguments_json }),
            .authoritative_started => |value| try self.add("started {d}/{s} {s} {s} replaces={?s} args={?s} target={?s} display={?s} local_display={?s} integrity={s}", .{ value.id.turn_id, value.id.call_id, value.tool_name, @tagName(value.activity_kind), value.reconciles_provisional_call_id, value.arguments_json, value.target, value.display_target, value.local_display_target, @tagName(value.argument_integrity) }),
            .progress => |value| try self.add("progress {s} {s}", .{ value.id.call_id, value.text }),
            .terminal => |value| try self.add("terminal {s} {s} row={s} result={?s} notice={?s} path={?s}", .{ value.id.call_id, @tagName(value.outcome.kind), value.outcome.summary, value.result, if (value.result_memory) |memory| memory.notice else null, value.resolved_path }),
            .turn_finished => try self.add("turn_finished", .{}),
        }
    }

    fn commandOutput(ctx: *anyopaque, id: types.ToolLifecycleId, stream: command_output_content.Stream, bytes: []const u8) anyerror!void {
        try of(ctx).add("output {s} {s} {x}", .{ id.call_id, @tagName(stream), bytes });
    }

    fn outputComplete(ctx: *anyopaque, id: types.ToolLifecycleId) anyerror!void {
        try of(ctx).add("output_complete {s}", .{id.call_id});
    }

    fn describeActive(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: bool) anyerror![]const u8 {
        return arena.print("Starting {s} {s} on {?s}", .{ call.name, call.arguments_json, display_target });
    }

    fn describeCompleted(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: bool) anyerror![]const u8 {
        return arena.print("Done {s} on {?s}", .{ call.name, display_target });
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, label: []const u8, _: bool) anyerror![]const u8 {
        return arena.print("{s} {s} on {?s}", .{ label, call.name, display_target });
    }
};

const update_prefix = "{\"sessionId\":\"tui\",\"update\":";

fn update(arena: Allocator, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ update_prefix, body, "}" });
}

test "a streamed card and its start draw the rows core draws, with the leader's own facts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "c1" };
    const args = "{\"path\":\"keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt\"}";
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .provisional, .id = id, .local_target = "keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt", .local_arguments_json = args }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"read","group":"7-1","target":"keys/[redacted].txt"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = args, .local_display_target = null }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"keys/[redacted].txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","group":"7-1","replaces":"c1","target":"keys/[redacted].txt"}}}
    ));
    var buf: [512]u8 = undefined;
    const metadata = agent_tool_presentation.ProvisionalToolStatuses.preflight(recorder.draw().registry, "read_file").?.eligible;
    const streamed = try agent_tool_presentation.provisionalRow(arena, recorder.draw().registry, .{
        .tool_name = "read_file",
        .activity_kind = metadata.activity_kind,
        .action_label = metadata.action_label,
        .arguments_json = args,
    }, &buf);
    try std.testing.expectEqual(@as(usize, 4), recorder.lines.items.len);
    try std.testing.expectEqualStrings("provisional 7/c1 read_file read group=1 target=keys/[redacted].txt local_target=keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt args=" ++ args ++ " local_args=" ++ args, recorder.lines.items[0]);
    try std.testing.expectEqualStrings(try arena.print("progress c1 {s}", .{streamed.text.?}), recorder.lines.items[1]);
    try std.testing.expectEqualStrings("started 7/c1 read_file read replaces=c1 args={\"path\":\"keys/[redacted].txt\"} target=keys/[redacted].txt display=null local_display=null integrity=valid", recorder.lines.items[2]);
    try std.testing.expectEqualStrings("progress c1 Starting read_file " ++ args ++ " on null", recorder.lines.items[3]);
}

test "a card whose arguments are not valid draws no start row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = .{ .turn_id = 7, .call_id = "bad" }, .local_arguments_json = "{}" }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"bad","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","argumentIntegrity":"malformedJson"}}}
    ));
    try std.testing.expectEqual(@as(usize, 1), recorder.lines.items.len);
    try std.testing.expectEqualStrings("started 7/bad read_file read replaces=null args={} target=null display=null local_display=null integrity=malformed_json", recorder.lines.items[0]);
}

test "a card's outcome draws its end with the row core words, and its state goes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "internal_1" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = "{\"path\":\"notes.md\"}", .local_display_target = "notes.md" }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"notes.md"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","target":"notes.md","displayTarget":"notes.md"}}}
    ));
    try std.testing.expectEqual(@as(usize, 1), reader.openCards());
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = id }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","notice":"one notice","resultText":"hello"},"path":"/w/notes.md"}}}
    ));
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings("terminal internal_1 completed row=Done read_file on notes.md result=hello notice=one notice path=/w/notes.md", recorder.lines.items[2]);
    try std.testing.expectEqual(@as(usize, 0), reader.openCards());
}

test "a command's output updates draw its bytes and its end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "c2" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output, .id = id }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","content":[{"type":"content","content":{"type":"text","text":"caf"}}],"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout"}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output, .id = id }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","content":[{"type":"content","content":{"type":"text","text":"\\xc3"}}],"_meta":{"sh.fx/toolCall":{"output":{"stream":"stderr","rawBase64":"ww=="}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output_complete, .id = id }, "session/update", try update(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","_meta":{"sh.fx/toolCall":{"output":{"complete":true}}}}
    ));
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings("output c2 stdout 636166", recorder.lines.items[0]);
    try std.testing.expectEqualStrings("output c2 stderr c3", recorder.lines.items[1]);
    try std.testing.expectEqualStrings("output_complete c2", recorder.lines.items[2]);
}

test "every card's state goes at the turn's end, however many calls the turn made" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    for (0..200) |index| {
        const call_id = try arena.print("c{d}", .{index});
        reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .provisional, .id = .{ .turn_id = 7, .call_id = call_id }, .local_target = "notes.md", .local_arguments_json = "{\"path\":\"notes.md\"}" }, "session/update", try update(arena, try arena.print(
            \\{{"sessionUpdate":"tool_call","toolCallId":"{s}","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{{"sh.fx/toolCall":{{"internal":false,"provisional":true,"activity":"read","target":"notes.md"}}}}}}
        , .{call_id})));
    }
    try std.testing.expectEqual(@as(usize, 200), reader.openCards());
    reader.turnEnds(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), reader.openCards());
}

test "a message the reader cannot read is counted and draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = .{ .turn_id = 7, .call_id = "c1" } }, "session/update", "{\"sessionId\":\"tui\",\"update\":{");
    try std.testing.expectEqual(@as(usize, 1), reader.dropped);
    try std.testing.expectEqual(@as(usize, 0), recorder.lines.items.len);
}
